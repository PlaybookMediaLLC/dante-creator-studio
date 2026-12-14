// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"strings"
	"time"

	"github.com/gorilla/mux"
)

// MaxBillingBodyBytes caps billing API and webhook request bodies at 64 KiB.
const MaxBillingBodyBytes = 64 * 1024

// PrincipalInfo carries authenticated caller metadata without coupling billing to internal/auth.
type PrincipalInfo struct {
	UserID string
	OrgID  string
	Role   string
	Email  string
}

// PrincipalExtractor resolves the authenticated PrincipalInfo from an HTTP request.
type PrincipalExtractor func(*http.Request) (PrincipalInfo, bool)

// Handlers exposes HTTP handlers for Stripe webhooks, StoreKit 2 notifications, billing status, and 14-day refunds.
type Handlers struct {
	service          *Service
	extractPrincipal PrincipalExtractor
}

// NewHandlers constructs HTTP handlers backed by svc and extractPrincipal.
func NewHandlers(svc *Service, extractPrincipal PrincipalExtractor) *Handlers {
	return &Handlers{
		service:          svc,
		extractPrincipal: extractPrincipal,
	}
}

// RegisterRoutes mounts the billing endpoints on r with 64 KiB body caps and strict security headers.
func RegisterRoutes(r *mux.Router, svc *Service, extractPrincipal PrincipalExtractor) *Handlers {
	h := NewHandlers(svc, extractPrincipal)
	r.HandleFunc("/v1/billing/webhooks/stripe", h.HandleStripeWebhook).Methods(http.MethodPost)
	r.HandleFunc("/v1/billing/webhooks/apple", h.HandleAppleWebhook).Methods(http.MethodPost)
	r.HandleFunc("/v1/billing/status", h.HandleGetStatus).Methods(http.MethodGet)
	r.HandleFunc("/v1/billing/refunds", h.HandleRequestRefund).Methods(http.MethodPost)
	r.HandleFunc("/v1/billing/checkout", h.HandleCreateCheckout).Methods(http.MethodPost)
	r.HandleFunc("/v1/billing/portal", h.HandleCreatePortal).Methods(http.MethodPost)
	r.HandleFunc("/v1/billing/cancel", h.HandleCancel).Methods(http.MethodPost)
	return h
}

// HandleStripeWebhook verifies Stripe-Signature HMAC and processes idempotent Stripe billing webhooks.
func (h *Handlers) HandleStripeWebhook(w http.ResponseWriter, r *http.Request) {
	body, ok := readCappedBody(w, r, MaxBillingBodyBytes)
	if !ok {
		return
	}

	sigHeader := r.Header.Get("Stripe-Signature")
	res, err := h.service.ProcessStripeWebhook(r.Context(), body, sigHeader, h.service.nowFn())
	if err != nil {
		switch {
		case errors.Is(err, ErrMissingWebhookSecret):
			writeBillingError(w, http.StatusServiceUnavailable, "Stripe webhook verification is not configured.")
		case errors.Is(err, ErrInvalidSignatureHeader),
			errors.Is(err, ErrSignatureTimestampExpired),
			errors.Is(err, ErrSignatureMismatch):
			writeBillingError(w, http.StatusUnauthorized, "Stripe webhook signature verification failed.")
		case errors.Is(err, ErrOrgNotFound):
			writeBillingError(w, http.StatusNotFound, "Organization not found for Stripe event.")
		case errors.Is(err, ErrInvalidWebhookPayload):
			writeBillingError(w, http.StatusBadRequest, "Invalid Stripe webhook payload.")
		default:
			writeBillingError(w, http.StatusInternalServerError, "Failed to process Stripe webhook.")
		}
		return
	}

	writeBillingJSON(w, http.StatusOK, res)
}

type appleWebhookRequest struct {
	SignedPayload string `json:"signedPayload"`
}

// HandleAppleWebhook verifies App Store Server Notifications v2 JWS payloads and syncs org entitlements.
func (h *Handlers) HandleAppleWebhook(w http.ResponseWriter, r *http.Request) {
	body, ok := readCappedBody(w, r, MaxBillingBodyBytes)
	if !ok {
		return
	}

	var req appleWebhookRequest
	if err := json.Unmarshal(body, &req); err != nil || strings.TrimSpace(req.SignedPayload) == "" {
		writeBillingError(w, http.StatusBadRequest, "Missing signedPayload in Apple webhook body.")
		return
	}

	res, err := h.service.ProcessAppleNotification(r.Context(), req.SignedPayload, h.service.nowFn())
	if err != nil {
		switch {
		case errors.Is(err, ErrAppleVerifierNotConfigured):
			writeBillingError(w, http.StatusServiceUnavailable, "Apple StoreKit 2 verifier is not configured.")
		case errors.Is(err, ErrInvalidAppleJWS), errors.Is(err, ErrUntrustedAppleCertChain):
			writeBillingError(w, http.StatusUnauthorized, "Apple StoreKit 2 JWS verification failed.")
		case errors.Is(err, ErrOrgNotFound):
			writeBillingError(w, http.StatusNotFound, "Organization not found for Apple transaction.")
		case errors.Is(err, ErrInvalidWebhookPayload):
			writeBillingError(w, http.StatusBadRequest, "Invalid Apple notification payload.")
		default:
			writeBillingError(w, http.StatusInternalServerError, "Failed to process Apple notification.")
		}
		return
	}

	writeBillingJSON(w, http.StatusOK, res)
}

// HandleGetStatus returns the caller organization's current billing state and recorded charges (creator+ role).
func (h *Handlers) HandleGetStatus(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	role := strings.ToLower(strings.TrimSpace(principal.Role))
	if role != "owner" && role != "admin" && role != "creator" {
		writeBillingError(w, http.StatusForbidden, "Creator role or higher is required to view billing status.")
		return
	}

	state, err := h.service.store.GetOrgBilling(r.Context(), principal.OrgID)
	if err != nil {
		writeBillingError(w, http.StatusInternalServerError, "Failed to load billing status.")
		return
	}
	if state == nil {
		state = &OrgBillingState{
			OrgID:         principal.OrgID,
			PlanTier:      TierFree,
			SeatLimit:     SeatLimitForTier(TierFree),
			BillingStatus: StatusActive,
			BillingCycle:  CycleNone,
			UpdatedAt:     time.Now().UTC(),
		}
	}

	charges, err := h.service.store.ListChargesByOrg(r.Context(), principal.OrgID)
	if err != nil {
		writeBillingError(w, http.StatusInternalServerError, "Failed to load billing charges.")
		return
	}

	writeBillingJSON(w, http.StatusOK, map[string]any{
		"billing": state,
		"charges": charges,
	})
}

type refundAPIRequest struct {
	ChargeID string `json:"charge_id"`
	Reason   string `json:"reason"`
}

// HandleRequestRefund processes an authenticated 1-click self-serve 14-day renewal refund request (owner-only).
func (h *Handlers) HandleRequestRefund(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	role := strings.ToLower(strings.TrimSpace(principal.Role))
	if role != "owner" {
		writeBillingError(w, http.StatusForbidden, "Only organization owners may request refunds.")
		return
	}

	body, ok := readCappedBody(w, r, MaxBillingBodyBytes)
	if !ok {
		return
	}

	var req refundAPIRequest
	if len(bytes.TrimSpace(body)) > 0 {
		if err := decodeStrictJSON(body, &req); err != nil {
			writeBillingError(w, http.StatusBadRequest, "Request body must be valid JSON.")
			return
		}
	}

	receipt, err := h.service.RequestRenewalRefund(r.Context(), principal.OrgID, req.ChargeID, req.Reason, h.service.nowFn())
	if err != nil {
		switch {
		case errors.Is(err, ErrRefunderNotConfigured):
			writeBillingError(w, http.StatusServiceUnavailable, "Refund processor is not configured.")
		case errors.Is(err, ErrChargeNotFound):
			writeBillingError(w, http.StatusNotFound, "Billing charge not found.")
		case errors.Is(err, ErrAlreadyRefunded):
			writeBillingError(w, http.StatusConflict, "This renewal charge has already been refunded.")
		case errors.Is(err, ErrNotRenewalCharge):
			writeBillingError(w, http.StatusUnprocessableEntity, "Only automatic subscription renewal charges are eligible for self-serve refund.")
		case errors.Is(err, ErrRefundWindowExpired):
			writeBillingError(w, http.StatusUnprocessableEntity, "The 14-day self-serve renewal refund window has expired.")
		default:
			writeBillingError(w, http.StatusBadGateway, "Unable to execute refund with payment processor.")
		}
		return
	}

	writeBillingJSON(w, http.StatusOK, receipt)
}

type checkoutAPIRequest struct {
	PlanTier     string `json:"plan_tier"`
	BillingCycle string `json:"billing_cycle"`
}

// HandleCreateCheckout creates an authenticated Stripe Checkout subscription session (admin+ role).
func (h *Handlers) HandleCreateCheckout(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	role := strings.ToLower(strings.TrimSpace(principal.Role))
	if role != "owner" && role != "admin" {
		writeBillingError(w, http.StatusForbidden, "Only organization owners or admins may manage subscriptions.")
		return
	}

	body, ok := readCappedBody(w, r, MaxBillingBodyBytes)
	if !ok {
		return
	}

	var req checkoutAPIRequest
	if err := decodeStrictJSON(body, &req); err != nil || strings.TrimSpace(req.PlanTier) == "" {
		writeBillingError(w, http.StatusBadRequest, "Request body must contain a valid plan_tier.")
		return
	}

	cycle := CycleMonthly
	if rawCycle := strings.TrimSpace(req.BillingCycle); rawCycle != "" {
		parsed := parseBillingCycle(rawCycle)
		if parsed != CycleMonthly && parsed != CycleAnnual {
			writeBillingError(w, http.StatusBadRequest, "billing_cycle must be 'monthly' or 'annual'.")
			return
		}
		cycle = parsed
	}

	resp, err := h.service.CreateCheckoutSession(r.Context(), principal.OrgID, principal.Email, PlanTier(req.PlanTier), cycle)
	if err != nil {
		switch {
		case errors.Is(err, ErrCheckoutNotConfigured):
			writeBillingError(w, http.StatusServiceUnavailable, "Stripe checkout is not configured.")
		case errors.Is(err, ErrInvalidPlanTier), errors.Is(err, ErrInvalidReturnURL):
			writeBillingError(w, http.StatusBadRequest, "Invalid plan tier or billing checkout configuration.")
		default:
			writeBillingError(w, http.StatusBadGateway, "Unable to create checkout session with payment processor.")
		}
		return
	}

	writeBillingJSON(w, http.StatusOK, resp)
}

// HandleCreatePortal creates an authenticated Stripe Billing Portal session (admin+ role).
func (h *Handlers) HandleCreatePortal(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	role := strings.ToLower(strings.TrimSpace(principal.Role))
	if role != "owner" && role != "admin" {
		writeBillingError(w, http.StatusForbidden, "Only organization owners or admins may access the billing portal.")
		return
	}

	if r.Body != nil {
		body, ok := readCappedBody(w, r, MaxBillingBodyBytes)
		if !ok {
			return
		}
		if len(bytes.TrimSpace(body)) > 0 {
			var empty struct{}
			if err := decodeStrictJSON(body, &empty); err != nil {
				writeBillingError(w, http.StatusBadRequest, "Request body must be valid JSON with no unknown fields.")
				return
			}
		}
	}

	resp, err := h.service.CreatePortalSession(r.Context(), principal.OrgID)
	if err != nil {
		switch {
		case errors.Is(err, ErrPortalNotConfigured):
			writeBillingError(w, http.StatusServiceUnavailable, "Stripe billing portal is not configured.")
		case errors.Is(err, ErrNoStripeCustomer):
			writeBillingError(w, http.StatusNotFound, "Organization has no active Stripe customer account.")
		case errors.Is(err, ErrInvalidReturnURL):
			writeBillingError(w, http.StatusBadRequest, "Invalid billing portal return URL configuration.")
		default:
			writeBillingError(w, http.StatusBadGateway, "Unable to create billing portal session with payment processor.")
		}
		return
	}

	writeBillingJSON(w, http.StatusOK, resp)
}

// HandleCancel schedules an authenticated 1-click subscription cancellation at period end (admin+ role).
func (h *Handlers) HandleCancel(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	role := strings.ToLower(strings.TrimSpace(principal.Role))
	if role != "owner" && role != "admin" {
		writeBillingError(w, http.StatusForbidden, "Only organization owners or admins may cancel subscriptions.")
		return
	}

	if r.Body != nil {
		body, ok := readCappedBody(w, r, MaxBillingBodyBytes)
		if !ok {
			return
		}
		if len(bytes.TrimSpace(body)) > 0 {
			var empty struct{}
			if err := decodeStrictJSON(body, &empty); err != nil {
				writeBillingError(w, http.StatusBadRequest, "Request body must be valid JSON with no unknown fields.")
				return
			}
		}
	}

	state, err := h.service.CancelSubscription(r.Context(), principal.OrgID)
	if err != nil {
		switch {
		case errors.Is(err, ErrCancelNotConfigured):
			writeBillingError(w, http.StatusServiceUnavailable, "Stripe subscription cancellation is not configured.")
		case errors.Is(err, ErrNoActiveSubscription), errors.Is(err, ErrOrgNotFound):
			writeBillingError(w, http.StatusNotFound, "Organization has no active Stripe subscription.")
		default:
			writeBillingError(w, http.StatusBadGateway, "Unable to schedule subscription cancellation with payment processor.")
		}
		return
	}

	writeBillingJSON(w, http.StatusOK, map[string]any{
		"billing":              state,
		"cancel_at_period_end": state.CancelAtPeriodEnd,
	})
}

func (h *Handlers) authenticate(w http.ResponseWriter, r *http.Request) (PrincipalInfo, bool) {
	if h.extractPrincipal == nil {
		writeBillingError(w, http.StatusUnauthorized, "Authentication required.")
		return PrincipalInfo{}, false
	}
	principal, ok := h.extractPrincipal(r)
	if !ok || strings.TrimSpace(principal.OrgID) == "" {
		writeBillingError(w, http.StatusUnauthorized, "Authentication required.")
		return PrincipalInfo{}, false
	}
	return principal, true
}

func decodeStrictJSON(body []byte, dst any) error {
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		return err
	}
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		return errors.New("trailing data after JSON object")
	}
	return nil
}

func readCappedBody(w http.ResponseWriter, r *http.Request, limit int64) ([]byte, bool) {
	if r.Body == nil {
		writeBillingError(w, http.StatusBadRequest, "Request body is required.")
		return nil, false
	}
	limited := http.MaxBytesReader(w, r.Body, limit)
	body, err := io.ReadAll(limited)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeBillingError(w, http.StatusRequestEntityTooLarge, "Request payload exceeds 64 KiB limit.")
			return nil, false
		}
		writeBillingError(w, http.StatusBadRequest, "Could not read request body.")
		return nil, false
	}
	return body, true
}

func setBillingSecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Referrer-Policy", "no-referrer")
}

func writeBillingJSON(w http.ResponseWriter, status int, payload any) {
	setBillingSecurityHeaders(w)
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeBillingError(w http.ResponseWriter, status int, msg string) {
	writeBillingJSON(w, status, map[string]any{
		"error": map[string]any{
			"code":    status,
			"message": msg,
		},
	})
}

// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package org

import (
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strconv"
	"strings"

	"github.com/gorilla/mux"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
)

// MaxRequestBodyBytes caps POST/PATCH JSON request bodies at 64 KiB (CWE-400).
const MaxRequestBodyBytes int64 = 64 << 10

// Handler exposes HTTP endpoints for organization management, RBAC, invites,
// brand kits, Enterprise NDA security policies, and append-only audit logs.
type Handler struct {
	svc *Service
}

// NewHandler creates an HTTP Handler backed by svc.
func NewHandler(svc *Service) *Handler {
	return &Handler{svc: svc}
}

// RegisterRoutes mounts all /v1/orgs routes onto a subrouter of r, applying any
// provided authentication middlewares and enforcing security response headers.
func (h *Handler) RegisterRoutes(r *mux.Router, authMW ...mux.MiddlewareFunc) {
	sub := r.NewRoute().Subrouter()
	sub.Use(securityHeadersMiddleware)
	for _, mw := range authMW {
		if mw != nil {
			sub.Use(mw)
		}
	}

	sub.HandleFunc("/v1/orgs", h.handleListOrgs).Methods(http.MethodGet)
	sub.HandleFunc("/v1/orgs", h.handleCreateOrg).Methods(http.MethodPost)

	sub.HandleFunc("/v1/orgs/{orgId}/security", h.handleGetSecurity).Methods(http.MethodGet)
	sub.HandleFunc("/v1/orgs/{orgId}/security", h.handlePatchSecurity).Methods(http.MethodPatch)

	sub.HandleFunc("/v1/orgs/{orgId}/members", h.handleListMembers).Methods(http.MethodGet)
	sub.HandleFunc("/v1/orgs/{orgId}/members", h.handleUpsertMember).Methods(http.MethodPost)
	sub.HandleFunc("/v1/orgs/{orgId}/members", h.handleDeleteMember).Methods(http.MethodDelete)
	sub.HandleFunc("/v1/orgs/{orgId}/members/{userId}", h.handleDeleteMember).Methods(http.MethodDelete)

	sub.HandleFunc("/v1/orgs/{orgId}/invites", h.handleCreateInvite).Methods(http.MethodPost)

	sub.HandleFunc("/v1/orgs/{orgId}/brand-kits", h.handleListBrandKits).Methods(http.MethodGet)
	sub.HandleFunc("/v1/orgs/{orgId}/brand-kits", h.handleCreateBrandKit).Methods(http.MethodPost)

	sub.HandleFunc("/v1/orgs/{orgId}/audit-logs", h.handleListAuditLogs).Methods(http.MethodGet)
}

func securityHeadersMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Cache-Control", "no-store")
		next.ServeHTTP(w, r)
	})
}

func (h *Handler) handleListOrgs(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	orgs, err := h.svc.ListOrgs(r.Context(), actor)
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"orgs": orgs})
}

func (h *Handler) handleCreateOrg(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	var req CreateOrgRequest
	if !decodeJSONBody(w, r, &req) {
		return
	}
	created, err := h.svc.CreateOrg(r.Context(), actor, req, hashClientIP(r))
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (h *Handler) handleGetSecurity(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	policy, err := h.svc.GetSecurityPolicy(r.Context(), actor, orgID)
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, policy)
}

func (h *Handler) handlePatchSecurity(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	var req UpdateSecurityPolicyRequest
	if !decodeJSONBody(w, r, &req) {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	policy, err := h.svc.UpdateSecurityPolicy(r.Context(), actor, orgID, req, hashClientIP(r))
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, policy)
}

func (h *Handler) handleListMembers(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	members, err := h.svc.ListMembers(r.Context(), actor, orgID)
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"members": members})
}

func (h *Handler) handleUpsertMember(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	var req UpsertMemberRequest
	if !decodeJSONBody(w, r, &req) {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	member, err := h.svc.UpsertMember(r.Context(), actor, orgID, req, hashClientIP(r))
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, member)
}

type deleteMemberRequest struct {
	UserID string `json:"user_id"`
}

func (h *Handler) handleDeleteMember(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	vars := mux.Vars(r)
	orgID := vars["orgId"]
	targetUserID := strings.TrimSpace(vars["userId"])
	if targetUserID == "" {
		targetUserID = strings.TrimSpace(r.URL.Query().Get("user_id"))
	}
	if targetUserID == "" && r.Body != nil && r.ContentLength != 0 {
		var req deleteMemberRequest
		if !decodeJSONBody(w, r, &req) {
			return
		}
		targetUserID = strings.TrimSpace(req.UserID)
	}
	if targetUserID == "" {
		writeError(w, http.StatusBadRequest, "user_id is required")
		return
	}
	if err := h.svc.RemoveMember(r.Context(), actor, orgID, targetUserID, hashClientIP(r)); err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]string{"status": "removed", "user_id": targetUserID})
}

func (h *Handler) handleCreateInvite(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	var req CreateInviteRequest
	if !decodeJSONBody(w, r, &req) {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	created, err := h.svc.CreateInvite(r.Context(), actor, orgID, req, hashClientIP(r))
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (h *Handler) handleListBrandKits(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	kits, err := h.svc.ListBrandKits(r.Context(), actor, orgID)
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"brand_kits": kits})
}

func (h *Handler) handleCreateBrandKit(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	var req CreateBrandKitRequest
	if !decodeJSONBody(w, r, &req) {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	created, err := h.svc.CreateBrandKit(r.Context(), actor, orgID, req, hashClientIP(r))
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusCreated, created)
}

func (h *Handler) handleListAuditLogs(w http.ResponseWriter, r *http.Request) {
	actor, ok := requirePrincipal(w, r)
	if !ok {
		return
	}
	orgID := mux.Vars(r)["orgId"]
	limit := DefaultAuditLogLimit
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed <= 0 {
			writeError(w, http.StatusBadRequest, "invalid limit query parameter")
			return
		}
		limit = parsed
	}
	events, err := h.svc.ListAuditEvents(r.Context(), actor, orgID, limit)
	if err != nil {
		writeServiceError(w, err)
		return
	}
	writeJSON(w, http.StatusOK, map[string]any{"audit_logs": events})
}

func requirePrincipal(w http.ResponseWriter, r *http.Request) (auth.Principal, bool) {
	p, ok := auth.PrincipalFromContext(r.Context())
	if !ok || strings.TrimSpace(p.UserID) == "" {
		writeError(w, http.StatusUnauthorized, "authentication required")
		return auth.Principal{}, false
	}
	return p, true
}

func decodeJSONBody(w http.ResponseWriter, r *http.Request, dst any) bool {
	if r.Body == nil {
		writeError(w, http.StatusBadRequest, "request body is required")
		return false
	}
	r.Body = http.MaxBytesReader(w, r.Body, MaxRequestBodyBytes)
	defer func() { _ = r.Body.Close() }()

	dec := json.NewDecoder(r.Body)
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		var maxBytesErr *http.MaxBytesError
		if errors.As(err, &maxBytesErr) {
			writeError(w, http.StatusRequestEntityTooLarge, "request body exceeds 64 KiB limit")
			return false
		}
		writeError(w, http.StatusBadRequest, "invalid json request body")
		return false
	}
	// Reject trailing garbage after the first JSON value.
	if err := dec.Decode(&struct{}{}); !errors.Is(err, io.EOF) {
		writeError(w, http.StatusBadRequest, "request body must contain a single json object")
		return false
	}
	return true
}

func writeServiceError(w http.ResponseWriter, err error) {
	switch {
	case errors.Is(err, ErrMFARequired):
		writeError(w, http.StatusForbidden, "mfa_required")
	case errors.Is(err, ErrSSORequired):
		writeError(w, http.StatusForbidden, "sso_required")
	case errors.Is(err, ErrForbidden):
		writeError(w, http.StatusForbidden, "forbidden")
	case errors.Is(err, ErrNotFound):
		writeError(w, http.StatusNotFound, "not found")
	case errors.Is(err, ErrSecretDetected):
		writeError(w, http.StatusBadRequest, ErrSecretDetected.Error())
	case errors.Is(err, ErrInvalidInput):
		writeError(w, http.StatusBadRequest, err.Error())
	case errors.Is(err, ErrBrandKitLimitReached):
		writeError(w, http.StatusConflict, ErrBrandKitLimitReached.Error())
	case errors.Is(err, ErrSeatLimitReached):
		writeError(w, http.StatusConflict, ErrSeatLimitReached.Error())
	case errors.Is(err, ErrLastOwnerProtected):
		writeError(w, http.StatusConflict, ErrLastOwnerProtected.Error())
	case errors.Is(err, ErrInviteExpired):
		writeError(w, http.StatusConflict, ErrInviteExpired.Error())
	case errors.Is(err, ErrConflict):
		writeError(w, http.StatusConflict, "resource conflict")
	default:
		writeError(w, http.StatusInternalServerError, "internal server error")
	}
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeError(w http.ResponseWriter, status int, msg string) {
	writeJSON(w, status, map[string]string{"error": msg})
}

func hashClientIP(r *http.Request) string {
	if r == nil {
		return ""
	}
	if trustedHash := auth.ClientIPHashFromContext(r.Context()); trustedHash != "" {
		return trustedHash
	}
	ip := ""
	if r.RemoteAddr != "" {
		host, _, err := net.SplitHostPort(r.RemoteAddr)
		if err == nil {
			ip = host
		} else {
			ip = r.RemoteAddr
		}
	}
	ip = strings.TrimSpace(ip)
	if ip == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(ip))
	return hex.EncodeToString(sum[:16])
}

// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"net/url"
	"strconv"
	"strings"
	"time"
)

const (
	// DefaultStripeAPIBaseURL is the canonical Stripe REST API origin.
	DefaultStripeAPIBaseURL = "https://api.stripe.com"
	// stripeHTTPTimeout caps every outbound Stripe API request.
	stripeHTTPTimeout = 15 * time.Second
	// maxStripeResponseBytes caps outbound Stripe response reads at 1 MiB.
	maxStripeResponseBytes = 1 << 20
)

var (
	// ErrCheckoutNotConfigured indicates no CheckoutCreator implementation is attached.
	ErrCheckoutNotConfigured = errors.New("stripe checkout is not configured")
	// ErrPortalNotConfigured indicates no PortalCreator implementation is attached.
	ErrPortalNotConfigured = errors.New("stripe billing portal is not configured")
	// ErrCancelNotConfigured indicates no SubscriptionCanceler implementation is attached.
	ErrCancelNotConfigured = errors.New("stripe subscription cancellation is not configured")
	// ErrInvalidPlanTier indicates an unsupported or unconfigured paid plan tier.
	ErrInvalidPlanTier = errors.New("invalid or unconfigured plan tier")
	// ErrNoStripeCustomer indicates the organization does not yet have a Stripe customer ID.
	ErrNoStripeCustomer = errors.New("organization has no Stripe customer")
	// ErrNoActiveSubscription indicates the organization has no active Stripe subscription to cancel.
	ErrNoActiveSubscription = errors.New("organization has no active Stripe subscription")
	// ErrInvalidReturnURL indicates a non-HTTPS or malformed checkout/portal redirect URL.
	ErrInvalidReturnURL = errors.New("return URL must be a valid HTTPS URL")
)

// CheckoutSessionRequest carries validated inputs for creating a Stripe Checkout subscription session.
type CheckoutSessionRequest struct {
	OrgID            string
	PlanTier         PlanTier
	BillingCycle     BillingCycle
	StripeCustomerID string
	CustomerEmail    string
	SuccessURL       string
	CancelURL        string
	IdempotencyKey   string
}

// CheckoutSessionResponse returns the created Stripe Checkout Session ID and hosted URL.
type CheckoutSessionResponse struct {
	SessionID string `json:"session_id"`
	URL       string `json:"url"`
}

// CheckoutCreator abstracts creating a hosted Stripe Checkout session.
type CheckoutCreator interface {
	CreateCheckoutSession(ctx context.Context, req CheckoutSessionRequest) (*CheckoutSessionResponse, error)
}

// PortalSessionRequest carries validated inputs for creating a Stripe Billing Portal session.
type PortalSessionRequest struct {
	OrgID            string
	StripeCustomerID string
	ReturnURL        string
	IdempotencyKey   string
}

// PortalSessionResponse returns the hosted Stripe Billing Portal URL.
type PortalSessionResponse struct {
	URL string `json:"url"`
}

// PortalCreator abstracts creating a hosted Stripe Billing Portal session.
type PortalCreator interface {
	CreatePortalSession(ctx context.Context, req PortalSessionRequest) (*PortalSessionResponse, error)
}

// CancelSubscriptionResponse returns the updated Stripe subscription cancellation state.
type CancelSubscriptionResponse struct {
	SubscriptionID    string     `json:"subscription_id"`
	CancelAtPeriodEnd bool       `json:"cancel_at_period_end"`
	CurrentPeriodEnd  *time.Time `json:"current_period_end,omitempty"`
	Status            string     `json:"status,omitempty"`
}

// SubscriptionCanceler abstracts scheduling a Stripe subscription to cancel at period end.
type SubscriptionCanceler interface {
	CancelSubscription(ctx context.Context, subscriptionID string) (*CancelSubscriptionResponse, error)
}

// StripeHTTPClientConfig configures the pure-Go HTTPS Stripe REST client.
type StripeHTTPClientConfig struct {
	SecretKey      string
	BaseURL        string
	PriceIDs       map[PlanTier]string
	AnnualPriceIDs map[PlanTier]string
	HTTPClient     *http.Client
}

// StripeHTTPClient implements StripeRefunder, CheckoutCreator, and PortalCreator using
// pure-Go net/http with TLS 1.2+, blocked redirects, idempotency keys, and 1 MiB response caps.
type StripeHTTPClient struct {
	secretKey      string
	baseURL        string
	priceIDs       map[PlanTier]string
	annualPriceIDs map[PlanTier]string
	httpClient     *http.Client
}

var (
	_ StripeRefunder       = (*StripeHTTPClient)(nil)
	_ CheckoutCreator      = (*StripeHTTPClient)(nil)
	_ PortalCreator        = (*StripeHTTPClient)(nil)
	_ SubscriptionCanceler = (*StripeHTTPClient)(nil)
)

// NewStripeHTTPClient constructs a hardened StripeHTTPClient.
func NewStripeHTTPClient(cfg StripeHTTPClientConfig) (*StripeHTTPClient, error) {
	secretKey := strings.TrimSpace(cfg.SecretKey)
	if secretKey == "" {
		return nil, errors.New("stripe secret key is required")
	}

	baseURL := strings.TrimSpace(cfg.BaseURL)
	if baseURL == "" {
		baseURL = DefaultStripeAPIBaseURL
	}
	if err := validateHTTPSURL(baseURL); err != nil {
		return nil, fmt.Errorf("invalid stripe base URL: %w", err)
	}
	baseURL = strings.TrimRight(baseURL, "/")

	priceIDs := make(map[PlanTier]string, 3)
	for tier, pid := range cfg.PriceIDs {
		normTier := normalizeCheckoutTier(tier)
		if normTier != "" && strings.TrimSpace(pid) != "" {
			priceIDs[normTier] = strings.TrimSpace(pid)
		}
	}
	annualPriceIDs := make(map[PlanTier]string, 3)
	for tier, pid := range cfg.AnnualPriceIDs {
		normTier := normalizeCheckoutTier(tier)
		if normTier != "" && strings.TrimSpace(pid) != "" {
			annualPriceIDs[normTier] = strings.TrimSpace(pid)
		}
	}

	httpClient := hardenOutboundHTTPClient(cfg.HTTPClient, stripeHTTPTimeout)

	return &StripeHTTPClient{
		secretKey:      secretKey,
		baseURL:        baseURL,
		priceIDs:       priceIDs,
		annualPriceIDs: annualPriceIDs,
		httpClient:     httpClient,
	}, nil
}

// CreateRefund issues POST /v1/refunds with form-encoded parameters and Idempotency-Key.
func (c *StripeHTTPClient) CreateRefund(ctx context.Context, req RefundRequest) (*RefundReceipt, error) {
	chargeID := strings.TrimSpace(req.ChargeID)
	if chargeID == "" {
		return nil, errors.New("stripe refund requires charge_id")
	}

	form := url.Values{}
	if strings.HasPrefix(chargeID, "pi_") {
		form.Set("payment_intent", chargeID)
	} else {
		form.Set("charge", chargeID)
	}
	if req.AmountCents > 0 {
		form.Set("amount", strconv.FormatInt(req.AmountCents, 10))
	}
	form.Set("reason", "requested_by_customer")
	if strings.TrimSpace(req.OrgID) != "" {
		form.Set("metadata[org_id]", strings.TrimSpace(req.OrgID))
	}
	// Fixed canonical metadata ensures concurrent retries across pods with varying user-entered
	// reasons always send byte-identical Stripe form parameters under the same Idempotency-Key.
	form.Set("metadata[dante_reason]", "self_serve_14_day_renewal_refund")

	idempKey := strings.TrimSpace(req.IdempotencyKey)
	if idempKey == "" {
		idempKey = fmt.Sprintf("refund:%s:%s", strings.TrimSpace(req.OrgID), chargeID)
	}

	var resp struct {
		ID       string `json:"id"`
		Charge   string `json:"charge"`
		Amount   int64  `json:"amount"`
		Currency string `json:"currency"`
		Created  int64  `json:"created"`
	}
	if err := c.postForm(ctx, "/v1/refunds", form, idempKey, &resp); err != nil {
		return nil, err
	}

	refundedAt := time.Now().UTC()
	if resp.Created > 0 {
		refundedAt = time.Unix(resp.Created, 0).UTC()
	}
	amount := resp.Amount
	if amount <= 0 {
		amount = req.AmountCents
	}
	currency := strings.ToLower(strings.TrimSpace(resp.Currency))
	if currency == "" {
		currency = strings.ToLower(strings.TrimSpace(req.Currency))
	}
	if currency == "" {
		currency = "usd"
	}

	return &RefundReceipt{
		RefundID:    resp.ID,
		ChargeID:    chargeID,
		OrgID:       strings.TrimSpace(req.OrgID),
		AmountCents: amount,
		Currency:    currency,
		Reason:      strings.TrimSpace(req.Reason),
		RefundedAt:  refundedAt,
	}, nil
}

// CreateCheckoutSession issues POST /v1/checkout/sessions for an allowlisted paid plan tier.
func (c *StripeHTTPClient) CreateCheckoutSession(ctx context.Context, req CheckoutSessionRequest) (*CheckoutSessionResponse, error) {
	orgID := strings.TrimSpace(req.OrgID)
	if orgID == "" {
		return nil, errors.New("checkout session requires org_id")
	}

	tier := normalizeCheckoutTier(req.PlanTier)
	if tier == "" {
		return nil, ErrInvalidPlanTier
	}

	cycle := req.BillingCycle
	if cycle == "" || cycle == CycleNone {
		cycle = CycleMonthly
	}
	if cycle != CycleMonthly && cycle != CycleAnnual {
		return nil, fmt.Errorf("%w: unsupported billing cycle %q", ErrInvalidPlanTier, cycle)
	}

	priceID := c.resolvePriceID(tier, cycle)
	if priceID == "" {
		return nil, fmt.Errorf("%w: no Stripe price configured for tier %q", ErrInvalidPlanTier, tier)
	}

	if err := validateHTTPSURL(req.SuccessURL); err != nil {
		return nil, fmt.Errorf("%w: success_url: %v", ErrInvalidReturnURL, err)
	}
	if err := validateHTTPSURL(req.CancelURL); err != nil {
		return nil, fmt.Errorf("%w: cancel_url: %v", ErrInvalidReturnURL, err)
	}

	form := url.Values{}
	form.Set("mode", "subscription")
	form.Set("client_reference_id", orgID)
	form.Set("metadata[org_id]", orgID)
	form.Set("metadata[plan_tier]", string(tier))
	form.Set("metadata[billing_cycle]", string(cycle))
	form.Set("subscription_data[metadata][org_id]", orgID)
	form.Set("subscription_data[metadata][plan_tier]", string(tier))
	form.Set("subscription_data[metadata][billing_cycle]", string(cycle))
	form.Set("line_items[0][price]", priceID)
	form.Set("line_items[0][quantity]", "1")
	form.Set("success_url", strings.TrimSpace(req.SuccessURL))
	form.Set("cancel_url", strings.TrimSpace(req.CancelURL))
	if custID := strings.TrimSpace(req.StripeCustomerID); custID != "" {
		form.Set("customer", custID)
	} else if email := strings.TrimSpace(req.CustomerEmail); email != "" {
		form.Set("customer_email", email)
	}

	var resp struct {
		ID  string `json:"id"`
		URL string `json:"url"`
	}
	if err := c.postForm(ctx, "/v1/checkout/sessions", form, strings.TrimSpace(req.IdempotencyKey), &resp); err != nil {
		return nil, err
	}
	if strings.TrimSpace(resp.URL) == "" || strings.TrimSpace(resp.ID) == "" {
		return nil, errors.New("stripe checkout session response missing id or url")
	}

	return &CheckoutSessionResponse{
		SessionID: resp.ID,
		URL:       resp.URL,
	}, nil
}

// CreatePortalSession issues POST /v1/billing_portal/sessions for an existing Stripe customer.
func (c *StripeHTTPClient) CreatePortalSession(ctx context.Context, req PortalSessionRequest) (*PortalSessionResponse, error) {
	customerID := strings.TrimSpace(req.StripeCustomerID)
	if customerID == "" {
		return nil, ErrNoStripeCustomer
	}
	if err := validateHTTPSURL(req.ReturnURL); err != nil {
		return nil, fmt.Errorf("%w: return_url: %v", ErrInvalidReturnURL, err)
	}

	form := url.Values{}
	form.Set("customer", customerID)
	form.Set("return_url", strings.TrimSpace(req.ReturnURL))

	var resp struct {
		URL string `json:"url"`
	}
	if err := c.postForm(ctx, "/v1/billing_portal/sessions", form, strings.TrimSpace(req.IdempotencyKey), &resp); err != nil {
		return nil, err
	}
	if strings.TrimSpace(resp.URL) == "" {
		return nil, errors.New("stripe billing portal response missing url")
	}

	return &PortalSessionResponse{URL: resp.URL}, nil
}

// CancelSubscription issues POST /v1/subscriptions/{id} with cancel_at_period_end=true.
func (c *StripeHTTPClient) CancelSubscription(ctx context.Context, subscriptionID string) (*CancelSubscriptionResponse, error) {
	subID := strings.TrimSpace(subscriptionID)
	if subID == "" || strings.ContainsAny(subID, "/?#\r\n\t ") {
		return nil, ErrNoActiveSubscription
	}

	form := url.Values{}
	form.Set("cancel_at_period_end", "true")

	var resp struct {
		ID                string `json:"id"`
		Status            string `json:"status"`
		CancelAtPeriodEnd bool   `json:"cancel_at_period_end"`
		CurrentPeriodEnd  int64  `json:"current_period_end"`
	}
	path := "/v1/subscriptions/" + url.PathEscape(subID)
	if err := c.postForm(ctx, path, form, "cancel:"+subID, &resp); err != nil {
		return nil, err
	}

	out := &CancelSubscriptionResponse{
		SubscriptionID:    resp.ID,
		CancelAtPeriodEnd: resp.CancelAtPeriodEnd,
		Status:            resp.Status,
	}
	if out.SubscriptionID == "" {
		out.SubscriptionID = subID
	}
	if resp.CurrentPeriodEnd > 0 {
		t := time.Unix(resp.CurrentPeriodEnd, 0).UTC()
		out.CurrentPeriodEnd = &t
	}
	return out, nil
}

func (c *StripeHTTPClient) resolvePriceID(tier PlanTier, cycle BillingCycle) string {
	if cycle == CycleAnnual {
		// Fail closed: never silently fall back to a monthly price when annual billing was requested.
		return strings.TrimSpace(c.annualPriceIDs[tier])
	}
	return strings.TrimSpace(c.priceIDs[tier])
}

func (c *StripeHTTPClient) postForm(ctx context.Context, path string, form url.Values, idempotencyKey string, dst any) error {
	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.baseURL+path, strings.NewReader(form.Encode()))
	if err != nil {
		return fmt.Errorf("build stripe request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+c.secretKey)
	req.Header.Set("Content-Type", "application/x-www-form-urlencoded")
	req.Header.Set("Accept", "application/json")
	if idempotencyKey != "" {
		req.Header.Set("Idempotency-Key", idempotencyKey)
	}

	res, err := c.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("stripe request %s failed: %w", path, err)
	}
	defer func() { _ = res.Body.Close() }()

	body, err := io.ReadAll(io.LimitReader(res.Body, maxStripeResponseBytes+1))
	if err != nil {
		return fmt.Errorf("read stripe response %s: %w", path, err)
	}
	if len(body) > maxStripeResponseBytes {
		return fmt.Errorf("stripe response %s exceeded 1 MiB cap", path)
	}

	if res.StatusCode < 200 || res.StatusCode >= 300 {
		var errEnv struct {
			Error struct {
				Type    string `json:"type"`
				Code    string `json:"code"`
				Message string `json:"message"`
			} `json:"error"`
		}
		if jsonErr := json.Unmarshal(body, &errEnv); jsonErr == nil && errEnv.Error.Message != "" {
			return fmt.Errorf("stripe API error (%d %s): %s", res.StatusCode, errEnv.Error.Code, errEnv.Error.Message)
		}
		return fmt.Errorf("stripe API %s returned HTTP %d", path, res.StatusCode)
	}

	if dst != nil {
		if err := json.Unmarshal(body, dst); err != nil {
			return fmt.Errorf("decode stripe response %s: %w", path, err)
		}
	}
	return nil
}

func normalizeCheckoutTier(tier PlanTier) PlanTier {
	switch parsePlanTier(string(tier)) {
	case TierCreatorPro:
		return TierCreatorPro
	case TierStudio:
		return TierStudio
	case TierEnterprise:
		return TierEnterprise
	default:
		return ""
	}
}

func validateHTTPSURL(raw string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || strings.ContainsAny(trimmed, "\r\n\t ") {
		return errors.New("URL must be a non-empty HTTPS URL without whitespace")
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return err
	}
	if !strings.EqualFold(u.Scheme, "https") {
		return fmt.Errorf("scheme %q is not https", u.Scheme)
	}
	if strings.TrimSpace(u.Host) == "" {
		return errors.New("missing host")
	}
	if u.User != nil {
		return errors.New("embedded credentials are not permitted")
	}
	return nil
}

func hardenOutboundHTTPClient(base *http.Client, timeout time.Duration) *http.Client {
	var cloned http.Client
	if base != nil {
		cloned = *base
	}
	if cloned.Timeout <= 0 || cloned.Timeout > timeout {
		cloned.Timeout = timeout
	}
	if cloned.Transport == nil {
		if defTr, ok := http.DefaultTransport.(*http.Transport); ok && defTr != nil {
			cloned.Transport = defTr.Clone()
		} else {
			cloned.Transport = &http.Transport{}
		}
	}
	if tr, ok := cloned.Transport.(*http.Transport); ok && tr != nil {
		trCopy := tr.Clone()
		if trCopy.TLSClientConfig == nil {
			trCopy.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
		} else {
			tlsCopy := trCopy.TLSClientConfig.Clone()
			if tlsCopy.MinVersion < tls.VersionTLS12 {
				tlsCopy.MinVersion = tls.VersionTLS12
			}
			trCopy.TLSClientConfig = tlsCopy
		}
		cloned.Transport = trCopy
	}
	cloned.CheckRedirect = blockRedirects
	return &cloned
}

func blockRedirects(_ *http.Request, _ []*http.Request) error {
	return errors.New("outbound HTTP redirects are blocked")
}

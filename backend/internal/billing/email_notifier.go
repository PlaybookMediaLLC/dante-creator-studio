// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"net/http"
	"net/url"
	"strings"
	"time"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// DefaultResendAPIBaseURL is the canonical Resend transactional email API origin.
	DefaultResendAPIBaseURL = "https://api.resend.com"
	// DefaultBillingEmailFrom is the default sender address for Dante billing notifications.
	DefaultBillingEmailFrom = "Dante for Creators <billing@usedante.app>"
	// DefaultBillingAppOrigin is the default web origin for 1-click cancel and 14-day refund links.
	DefaultBillingAppOrigin = "https://creators.usedante.app"
	// resendHTTPTimeout caps every outbound Resend email API request.
	resendHTTPTimeout = 10 * time.Second
	// maxResendResponseBytes caps Resend API response reads at 1 MiB.
	maxResendResponseBytes = 1 << 20
	// maxResendErrorBodyBytes caps error snippets surfaced in logs/errors at 512 bytes.
	maxResendErrorBodyBytes = 512
)

// ResendRenewalNotifierConfig configures ResendRenewalNotifier.
type ResendRenewalNotifierConfig struct {
	APIKey     string
	From       string
	BaseURL    string
	AppOrigin  string
	HTTPClient *http.Client
}

// ResendRenewalNotifier delivers anti-dark-pattern 7-day annual renewal reminders via Resend's
// HTTPS API with 1-click cancel and 14-day self-serve refund links.
type ResendRenewalNotifier struct {
	apiKey     string
	from       string
	baseURL    string
	appOrigin  string
	httpClient *http.Client
}

var _ Notifier = (*ResendRenewalNotifier)(nil)

// NewResendRenewalNotifier constructs a hardened ResendRenewalNotifier.
func NewResendRenewalNotifier(cfg ResendRenewalNotifierConfig) (*ResendRenewalNotifier, error) {
	apiKey := strings.TrimSpace(cfg.APIKey)
	if apiKey == "" {
		return nil, errors.New("resend API key is required")
	}

	from := strings.TrimSpace(cfg.From)
	if from == "" {
		from = DefaultBillingEmailFrom
	}

	baseURL := strings.TrimSpace(cfg.BaseURL)
	if baseURL == "" {
		baseURL = DefaultResendAPIBaseURL
	}
	if err := validateHTTPSURL(baseURL); err != nil {
		return nil, fmt.Errorf("invalid resend base URL: %w", err)
	}
	baseURL = strings.TrimRight(baseURL, "/")

	appOrigin := strings.TrimSpace(cfg.AppOrigin)
	if appOrigin == "" {
		appOrigin = DefaultBillingAppOrigin
	}
	if err := validateHTTPSURL(appOrigin); err != nil {
		return nil, fmt.Errorf("invalid billing app origin: %w", err)
	}
	appOrigin = strings.TrimRight(appOrigin, "/")

	return &ResendRenewalNotifier{
		apiKey:     apiKey,
		from:       from,
		baseURL:    baseURL,
		appOrigin:  appOrigin,
		httpClient: hardenOutboundHTTPClient(cfg.HTTPClient, resendHTTPTimeout),
	}, nil
}

// SendAnnualRenewalReminder sends an HTML-escaped 7-day annual renewal reminder via Resend.
func (n *ResendRenewalNotifier) SendAnnualRenewalReminder(ctx context.Context, notice RenewalNotice) error {
	toEmail := strings.TrimSpace(notice.BillingEmail)
	if toEmail == "" {
		return fmt.Errorf("cannot send annual renewal reminder for org %s: missing billing_email", notice.OrgID)
	}

	renewalDate := notice.CurrentPeriodEnd.UTC().Format("January 2, 2006")
	tierLabel := formatPlanTierLabel(notice.PlanTier)
	orgID := strings.TrimSpace(notice.OrgID)
	orgQuery := url.QueryEscape(orgID)
	cancelURL := fmt.Sprintf("%s/app/billing?action=cancel&org=%s", n.appOrigin, orgQuery)
	refundURL := fmt.Sprintf("%s/app/billing?action=refund&org=%s", n.appOrigin, orgQuery)

	subject := fmt.Sprintf("Upcoming annual renewal for Dante %s on %s", tierLabel, renewalDate)
	htmlBody := fmt.Sprintf(
		`<!doctype html><html><body style="font-family:-apple-system,BlinkMacSystemFont,sans-serif;line-height:1.5;color:#111">`+
			`<h2>Your Dante for Creators %s plan renews on %s</h2>`+
			`<p>Hi there,</p>`+
			`<p>This is your 7-day heads-up that your annual <strong>%s</strong> subscription for organization <code>%s</code> is scheduled to renew on <strong>%s</strong>.</p>`+
			`<p>No dark patterns, ever:</p>`+
			`<ul>`+
			`<li><a href="%s">Cancel in 1 click before renewal</a> (your scripts and exports stay accessible on the Free tier).</li>`+
			`<li><a href="%s">Request a 14-day self-serve renewal refund</a> anytime within 14 days after an automatic renewal charge.</li>`+
			`</ul>`+
			`<p>— Dante for Creators Billing</p>`+
			`</body></html>`,
		html.EscapeString(tierLabel),
		html.EscapeString(renewalDate),
		html.EscapeString(tierLabel),
		html.EscapeString(strings.TrimSpace(notice.OrgID)),
		html.EscapeString(renewalDate),
		html.EscapeString(cancelURL),
		html.EscapeString(refundURL),
	)
	textBody := fmt.Sprintf(
		"Your Dante for Creators %s annual plan for org %s renews on %s.\n\n"+
			"Cancel in 1 click: %s\n"+
			"14-day self-serve renewal refund: %s\n",
		tierLabel,
		strings.TrimSpace(notice.OrgID),
		renewalDate,
		cancelURL,
		refundURL,
	)

	payload := map[string]any{
		"from":    n.from,
		"to":      []string{toEmail},
		"subject": subject,
		"html":    htmlBody,
		"text":    textBody,
	}
	rawBody, err := json.Marshal(payload)
	if err != nil {
		return fmt.Errorf("marshal resend payload: %w", err)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, n.baseURL+"/emails", bytes.NewReader(rawBody))
	if err != nil {
		return fmt.Errorf("build resend request: %w", err)
	}
	req.Header.Set("Authorization", "Bearer "+n.apiKey)
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Idempotency-Key", fmt.Sprintf("renewal:%s:%d", orgID, notice.CurrentPeriodEnd.UTC().Unix()))

	res, err := n.httpClient.Do(req)
	if err != nil {
		return fmt.Errorf("resend API request failed: %w", err)
	}
	defer func() { _ = res.Body.Close() }()

	respBody, err := io.ReadAll(io.LimitReader(res.Body, maxResendResponseBytes+1))
	if err != nil {
		return fmt.Errorf("read resend response: %w", err)
	}
	if len(respBody) > maxResendResponseBytes {
		return errors.New("resend response exceeded 1 MiB cap")
	}

	if res.StatusCode < 200 || res.StatusCode >= 300 {
		snippet := strings.TrimSpace(string(respBody))
		if len(snippet) > maxResendErrorBodyBytes {
			snippet = snippet[:maxResendErrorBodyBytes]
		}
		return fmt.Errorf("resend API returned HTTP %d: %s", res.StatusCode, security.RedactSecrets(snippet))
	}
	return nil
}

func formatPlanTierLabel(tier PlanTier) string {
	switch tier {
	case TierCreatorPro, TierPro:
		return "Creator Pro"
	case TierStudio:
		return "Studio"
	case TierEnterprise:
		return "Enterprise"
	case TierLocalPro:
		return "Local Pro"
	default:
		return "Free"
	}
}

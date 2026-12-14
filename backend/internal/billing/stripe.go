// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"time"
)

// DefaultStripeTolerance is the strict replay window enforced on Stripe webhook signatures.
const DefaultStripeTolerance = 300 * time.Second

var (
	// ErrMissingWebhookSecret indicates the Stripe webhook signing secret is not configured.
	ErrMissingWebhookSecret = errors.New("stripe webhook signing secret is not configured")
	// ErrInvalidSignatureHeader indicates the Stripe-Signature header is missing or malformed.
	ErrInvalidSignatureHeader = errors.New("invalid Stripe-Signature header")
	// ErrSignatureTimestampExpired indicates the Stripe webhook timestamp is outside the replay window.
	ErrSignatureTimestampExpired = errors.New("stripe webhook timestamp outside allowed replay window")
	// ErrSignatureMismatch indicates none of the v1 signatures matched the computed HMAC-SHA256.
	ErrSignatureMismatch = errors.New("stripe webhook signature verification failed")
)

// StripeEvent represents the subset of a Stripe webhook event consumed by Dante billing.
type StripeEvent struct {
	ID      string          `json:"id"`
	Type    string          `json:"type"`
	Created int64           `json:"created"`
	Data    StripeEventData `json:"data"`
}

// StripeEventData holds the raw JSON object payload inside a Stripe event.
type StripeEventData struct {
	Object json.RawMessage `json:"object"`
}

// StripeCheckoutSession captures fields from checkout.session.completed.
type StripeCheckoutSession struct {
	ID                string            `json:"id"`
	ClientReferenceID string            `json:"client_reference_id"`
	Customer          string            `json:"customer"`
	CustomerEmail     string            `json:"customer_email"`
	Subscription      string            `json:"subscription"`
	PaymentStatus     string            `json:"payment_status"`
	Metadata          map[string]string `json:"metadata"`
}

// StripeSubscription captures fields from customer.subscription.updated and deleted.
type StripeSubscription struct {
	ID                string            `json:"id"`
	Customer          string            `json:"customer"`
	Status            string            `json:"status"`
	CancelAtPeriodEnd bool              `json:"cancel_at_period_end"`
	CurrentPeriodEnd  int64             `json:"current_period_end"`
	Metadata          map[string]string `json:"metadata"`
	Items            struct {
		Data []struct {
			Price struct {
				ID        string `json:"id"`
				LookupKey string `json:"lookup_key"`
				Recurring struct {
					Interval string `json:"interval"`
				} `json:"recurring"`
			} `json:"price"`
		} `json:"data"`
	} `json:"items"`
}

// StripeInvoice captures fields from invoice.payment_succeeded.
type StripeInvoice struct {
	ID            string            `json:"id"`
	Charge        string            `json:"charge"`
	PaymentIntent string            `json:"payment_intent"`
	Customer      string            `json:"customer"`
	CustomerEmail string            `json:"customer_email"`
	Subscription  string            `json:"subscription"`
	BillingReason string            `json:"billing_reason"`
	AmountPaid    int64             `json:"amount_paid"`
	Currency      string            `json:"currency"`
	Created       int64             `json:"created"`
	PeriodEnd     int64             `json:"period_end"`
	Metadata      map[string]string `json:"metadata"`
	Lines         struct {
		Data []struct {
			Period struct {
				End int64 `json:"end"`
			} `json:"period"`
		} `json:"data"`
	} `json:"lines"`
}

// StripeCharge captures fields from charge.refunded.
type StripeCharge struct {
	ID             string            `json:"id"`
	Customer       string            `json:"customer"`
	AmountRefunded int64             `json:"amount_refunded"`
	Refunded       bool              `json:"refunded"`
	Metadata       map[string]string `json:"metadata"`
	Refunds        struct {
		Data []struct {
			ID     string `json:"id"`
			Reason string `json:"reason"`
		} `json:"data"`
	} `json:"refunds"`
}

// VerifyStripeSignature verifies a Stripe-Signature header against payload using DefaultStripeTolerance and time.Now().
func VerifyStripeSignature(payload []byte, header, secret string) error {
	return VerifyStripeSignatureAt(payload, header, secret, time.Now().UTC(), DefaultStripeTolerance)
}

// VerifyStripeSignatureAt verifies a Stripe-Signature header (`t=<unix>,v1=<hex>`) using pure Go HMAC-SHA256,
// enforcing a strict symmetric replay window around now and constant-time hmac.Equal comparison.
func VerifyStripeSignatureAt(payload []byte, header, secret string, now time.Time, tolerance time.Duration) error {
	secret = strings.TrimSpace(secret)
	if secret == "" {
		return ErrMissingWebhookSecret
	}
	if tolerance <= 0 {
		tolerance = DefaultStripeTolerance
	}

	tsStr, v1Sigs, err := parseStripeSignatureHeader(header)
	if err != nil {
		return err
	}

	tsUnix, err := strconv.ParseInt(tsStr, 10, 64)
	if err != nil || tsUnix <= 0 {
		return ErrInvalidSignatureHeader
	}

	sigTime := time.Unix(tsUnix, 0).UTC()
	delta := now.UTC().Sub(sigTime)
	if delta < 0 {
		delta = -delta
	}
	if delta > tolerance {
		return ErrSignatureTimestampExpired
	}

	expectedMAC := computeStripeMAC(tsStr, payload, secret)
	for _, hexSig := range v1Sigs {
		decoded, decErr := hex.DecodeString(hexSig)
		if decErr != nil {
			continue
		}
		if hmac.Equal(expectedMAC, decoded) {
			return nil
		}
	}

	return ErrSignatureMismatch
}

// SignStripePayload generates a valid Stripe-Signature header value (`t=<unix>,v1=<hex>`) for payload at ts.
func SignStripePayload(payload []byte, secret string, ts time.Time) string {
	tsStr := strconv.FormatInt(ts.UTC().Unix(), 10)
	mac := computeStripeMAC(tsStr, payload, secret)
	return fmt.Sprintf("t=%s,v1=%s", tsStr, hex.EncodeToString(mac))
}

func computeStripeMAC(tsStr string, payload []byte, secret string) []byte {
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte(tsStr))
	_, _ = mac.Write([]byte("."))
	_, _ = mac.Write(payload)
	return mac.Sum(nil)
}

func parseStripeSignatureHeader(header string) (string, []string, error) {
	header = strings.TrimSpace(header)
	if header == "" {
		return "", nil, ErrInvalidSignatureHeader
	}

	var ts string
	var v1Sigs []string
	parts := strings.Split(header, ",")
	for _, rawPart := range parts {
		part := strings.TrimSpace(rawPart)
		if part == "" {
			continue
		}
		k, v, ok := strings.Cut(part, "=")
		if !ok {
			return "", nil, ErrInvalidSignatureHeader
		}
		k = strings.TrimSpace(k)
		v = strings.TrimSpace(v)
		switch k {
		case "t":
			if ts != "" || v == "" {
				return "", nil, ErrInvalidSignatureHeader
			}
			ts = v
		case "v1":
			if v != "" {
				v1Sigs = append(v1Sigs, v)
			}
		}
	}

	if ts == "" || len(v1Sigs) == 0 {
		return "", nil, ErrInvalidSignatureHeader
	}
	return ts, v1Sigs, nil
}

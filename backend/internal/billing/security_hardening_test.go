// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"testing/fstest"
	"time"

	"github.com/gorilla/mux"
)

func TestPinnedAppleRootCAG3AndSyntheticRejection(t *testing.T) {
	now := time.Date(2026, 8, 1, 12, 0, 0, 0, time.UTC)

	// 1. NewAppleStoreKitVerifier with rootCAs == nil loads pinned Apple Root CA G3.
	cfg, err := NewAppleStoreKitVerifier("Production", 123456, "com.playbookmedia.dante", nil)
	if err != nil {
		t.Fatalf("NewAppleStoreKitVerifier with pinned roots failed: %v", err)
	}
	if cfg.RootCAs == nil {
		t.Fatal("expected non-nil pinned Apple Root CA pool")
	}

	// 2. A synthetic non-Apple certificate chain (even with valid Apple StoreKit OIDs)
	// MUST be rejected when verified against the pinned Apple Root CA pool.
	syntheticPool, leafKey, x5cDER := generateTestAppleCertChain(t, now)
	innerTx, err := SignAppleJWS(AppleTransactionInfo{
		TransactionID:         "tx_synth_1",
		OriginalTransactionID: "orig_synth_1",
		ProductID:             "com.playbookmedia.dante.studio.annual",
		BundleID:              "com.playbookmedia.dante",
		AppAccountToken:       "org-synth",
		ExpiresDate:           now.Add(365 * 24 * time.Hour).UnixMilli(),
		Environment:           "Production",
	}, leafKey, x5cDER)
	if err != nil {
		t.Fatalf("SignAppleJWS inner: %v", err)
	}
	outerNotif, err := SignAppleJWS(AppleNotificationPayload{
		NotificationType: "SUBSCRIBED",
		NotificationUUID: "uuid-synth-1",
		Data: AppleNotificationV2Data{
			AppAppleID:            123456,
			BundleID:              "com.playbookmedia.dante",
			Environment:           "Production",
			SignedTransactionInfo: innerTx,
		},
	}, leafKey, x5cDER)
	if err != nil {
		t.Fatalf("SignAppleJWS outer: %v", err)
	}

	if _, err := VerifyAppleNotification(outerNotif, cfg, now); !errors.Is(err, ErrUntrustedAppleCertChain) {
		t.Fatalf("expected ErrUntrustedAppleCertChain for synthetic cert chain against pinned Apple roots, got %v", err)
	}

	// 3. Explicit rootCAs != nil override still verifies synthetic test chains cleanly.
	testCfg, err := NewAppleStoreKitVerifier("Production", 123456, "com.playbookmedia.dante", syntheticPool)
	if err != nil {
		t.Fatalf("NewAppleStoreKitVerifier with explicit pool: %v", err)
	}
	verified, err := VerifyAppleNotification(outerNotif, testCfg, now)
	if err != nil {
		t.Fatalf("expected explicit test rootCAs override to verify synthetic chain, got %v", err)
	}
	if verified.Transaction.OriginalTransactionID != "orig_synth_1" {
		t.Fatalf("unexpected verified transaction: %+v", verified.Transaction)
	}

	// 4. Empty cert FS fails closed with ErrAppleVerifierNotConfigured.
	if _, err := loadPinnedAppleRootCAs(fstest.MapFS{}); !errors.Is(err, ErrAppleVerifierNotConfigured) {
		t.Fatalf("expected ErrAppleVerifierNotConfigured on empty cert FS, got %v", err)
	}
}

func TestStripeAnnualPriceFailClosedAndHardenClientTransport(t *testing.T) {
	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		_, _ = w.Write([]byte(`{"id":"cs_1","url":"https://checkout.stripe.com/c/pay/cs_1"}`))
	}))
	defer ts.Close()

	client, err := NewStripeHTTPClient(StripeHTTPClientConfig{
		SecretKey: "stripe_unit_test_secret",
		BaseURL:   ts.URL,
		PriceIDs: map[PlanTier]string{
			TierCreatorPro: "price_pro_monthly",
			TierStudio:     "price_studio_monthly",
		},
		// AnnualPriceIDs intentionally omits TierStudio!
		AnnualPriceIDs: map[PlanTier]string{
			TierCreatorPro: "price_pro_annual",
		},
		HTTPClient: ts.Client(),
	})
	if err != nil {
		t.Fatalf("NewStripeHTTPClient: %v", err)
	}

	// Annual checkout for TierStudio MUST fail closed, never silently falling back to monthly.
	if _, err := client.CreateCheckoutSession(context.Background(), CheckoutSessionRequest{
		OrgID:        "org-annual-fail",
		PlanTier:     TierStudio,
		BillingCycle: CycleAnnual,
		SuccessURL:   "https://creators.usedante.app/app/billing?checkout=success",
		CancelURL:    "https://creators.usedante.app/app/billing?checkout=canceled",
	}); !errors.Is(err, ErrInvalidPlanTier) {
		t.Fatalf("expected ErrInvalidPlanTier when annual price is missing, got %v", err)
	}

	// Annual checkout for configured TierCreatorPro succeeds.
	if _, err := client.CreateCheckoutSession(context.Background(), CheckoutSessionRequest{
		OrgID:        "org-annual-ok",
		PlanTier:     TierCreatorPro,
		BillingCycle: CycleAnnual,
		SuccessURL:   "https://creators.usedante.app/app/billing?checkout=success",
		CancelURL:    "https://creators.usedante.app/app/billing?checkout=canceled",
	}); err != nil {
		t.Fatalf("expected configured annual price to succeed, got %v", err)
	}

	// hardenOutboundHTTPClient clones DefaultTransport with TLS 1.2+ when base or base.Transport is nil.
	for _, base := range []*http.Client{nil, {Timeout: 60 * time.Second}} {
		hardened := hardenOutboundHTTPClient(base, 15*time.Second)
		tr, ok := hardened.Transport.(*http.Transport)
		if !ok || tr == nil {
			t.Fatalf("expected cloned *http.Transport, got %T", hardened.Transport)
		}
		if tr == http.DefaultTransport {
			t.Fatal("hardenOutboundHTTPClient must clone http.DefaultTransport, not mutate it in place")
		}
		if tr.TLSClientConfig == nil || tr.TLSClientConfig.MinVersion < tls.VersionTLS12 {
			t.Fatalf("expected TLS MinVersion >= 1.2, got %+v", tr.TLSClientConfig)
		}
		if hardened.Timeout != 15*time.Second {
			t.Fatalf("expected timeout clamped to 15s, got %v", hardened.Timeout)
		}
	}
}

func TestStripePaymentStatusStaleSubAndAppleCrossProviderGuards(t *testing.T) {
	now := time.Date(2026, 8, 10, 12, 0, 0, 0, time.UTC)
	applePool, leafKey, x5cDER := generateTestAppleCertChain(t, now)
	appleCfg, err := NewAppleStoreKitVerifier("Production", 0, "com.playbookmedia.dante", applePool)
	if err != nil {
		t.Fatalf("NewAppleStoreKitVerifier: %v", err)
	}

	secret := "whsec_guards_secret"
	store := NewMemoryStore()
	svc := NewService(ServiceConfig{
		StripeWebhookSecret: secret,
		AppleVerifier:       appleCfg,
		Store:               store,
		Now:                 func() time.Time { return now },
	})

	sendStripe := func(ev map[string]any) *WebhookResult {
		t.Helper()
		raw, _ := json.Marshal(ev)
		sig := SignStripePayload(raw, secret, now)
		res, err := svc.ProcessStripeWebhook(context.Background(), raw, sig, now)
		if err != nil {
			t.Fatalf("ProcessStripeWebhook %v: %v", ev["id"], err)
		}
		return res
	}

	// 1. Unpaid checkout.session.completed MUST NOT activate a paid tier.
	sendStripe(map[string]any{
		"id":   "evt_unpaid_1",
		"type": "checkout.session.completed",
		"data": map[string]any{
			"object": map[string]any{
				"id":                  "cs_unpaid",
				"client_reference_id": "org_guard",
				"customer":            "cus_guard",
				"subscription":        "sub_unpaid",
				"payment_status":      "unpaid",
				"metadata":            map[string]string{"plan_tier": "studio", "billing_cycle": "annual"},
			},
		},
	})
	st, _ := store.GetOrgBilling(context.Background(), "org_guard")
	if st != nil && st.PlanTier != TierFree {
		t.Fatalf("unpaid checkout session must NOT activate paid tier, got %+v", st)
	}

	// 2. Paid checkout activates sub_new on Studio annual.
	sendStripe(map[string]any{
		"id":   "evt_paid_new",
		"type": "checkout.session.completed",
		"data": map[string]any{
			"object": map[string]any{
				"id":                  "cs_paid",
				"client_reference_id": "org_guard",
				"customer":            "cus_guard",
				"subscription":        "sub_new",
				"payment_status":      "paid",
				"metadata":            map[string]string{"plan_tier": "studio", "billing_cycle": "annual"},
			},
		},
	})
	periodEnd := now.Add(365 * 24 * time.Hour).UTC()
	sendStripe(map[string]any{
		"id":   "evt_sub_new_upd",
		"type": "customer.subscription.updated",
		"data": map[string]any{
			"object": map[string]any{
				"id":                 "sub_new",
				"customer":           "cus_guard",
				"status":             "active",
				"current_period_end": periodEnd.Unix(),
				"metadata":           map[string]string{"org_id": "org_guard", "plan_tier": "studio", "billing_cycle": "annual"},
			},
		},
	})

	// 3. Stale customer.subscription.deleted for sub_old MUST NOT downgrade active sub_new.
	sendStripe(map[string]any{
		"id":   "evt_stale_del",
		"type": "customer.subscription.deleted",
		"data": map[string]any{
			"object": map[string]any{
				"id":       "sub_old",
				"customer": "cus_guard",
				"status":   "canceled",
				"metadata": map[string]string{"org_id": "org_guard"},
			},
		},
	})
	// 4. Stale customer.subscription.updated (canceled) for sub_old MUST NOT downgrade active sub_new.
	sendStripe(map[string]any{
		"id":   "evt_stale_upd",
		"type": "customer.subscription.updated",
		"data": map[string]any{
			"object": map[string]any{
				"id":       "sub_old",
				"customer": "cus_guard",
				"status":   "canceled",
				"metadata": map[string]string{"org_id": "org_guard"},
			},
		},
	})
	// 5. Out-of-order invoice.payment_succeeded for sub_old records charge without clobbering tier or period_end.
	sendStripe(map[string]any{
		"id":   "evt_old_inv",
		"type": "invoice.payment_succeeded",
		"data": map[string]any{
			"object": map[string]any{
				"id":             "in_old",
				"charge":         "ch_old_sub",
				"customer":       "cus_guard",
				"subscription":   "sub_old",
				"billing_reason": "subscription_cycle",
				"amount_paid":    9900,
				"currency":       "usd",
				"created":        now.Add(-48 * time.Hour).Unix(),
				"period_end":     now.Add(10 * 24 * time.Hour).Unix(),
				"metadata":       map[string]string{"org_id": "org_guard"},
			},
		},
	})

	st, _ = store.GetOrgBilling(context.Background(), "org_guard")
	if st == nil || st.PlanTier != TierStudio || st.StripeSubscriptionID != "sub_new" || st.BillingStatus != StatusActive ||
		st.CurrentPeriodEnd == nil || !st.CurrentPeriodEnd.Equal(periodEnd) {
		t.Fatalf("stale events corrupted active sub_new state: %+v", st)
	}
	if ch, _ := store.GetCharge(context.Background(), "ch_old_sub"); ch == nil {
		t.Fatal("expected out-of-order invoice charge to still be recorded for refund eligibility")
	}

	// 6. Apple EXPIRED / REFUND MUST NOT downgrade an org with an active Stripe subscription.
	for idx, ntype := range []string{"EXPIRED", "REFUND"} {
		innerTx, err := SignAppleJWS(AppleTransactionInfo{
			TransactionID:         fmt.Sprintf("tx_apple_%d", idx),
			OriginalTransactionID: "orig_apple_old",
			ProductID:             "com.playbookmedia.dante.creator_pro.monthly",
			BundleID:              "com.playbookmedia.dante",
			AppAccountToken:       "org_guard",
			Environment:           "Production",
		}, leafKey, x5cDER)
		if err != nil {
			t.Fatalf("SignAppleJWS inner: %v", err)
		}
		outer, err := SignAppleJWS(AppleNotificationPayload{
			NotificationType: ntype,
			NotificationUUID: fmt.Sprintf("uuid-apple-%d", idx),
			Data: AppleNotificationV2Data{
				BundleID:              "com.playbookmedia.dante",
				Environment:           "Production",
				SignedTransactionInfo: innerTx,
			},
		}, leafKey, x5cDER)
		if err != nil {
			t.Fatalf("SignAppleJWS outer: %v", err)
		}
		if _, err := svc.ProcessAppleNotification(context.Background(), outer, now); err != nil {
			t.Fatalf("ProcessAppleNotification %s: %v", ntype, err)
		}
	}
	st, _ = store.GetOrgBilling(context.Background(), "org_guard")
	if st.PlanTier != TierStudio || st.BillingStatus != StatusActive || st.Provider != ProviderStripe {
		t.Fatalf("Apple EXPIRED/REFUND downgraded active Stripe subscription: %+v", st)
	}
}

func TestCancelSubscriptionEndpointAndIdempotency(t *testing.T) {
	var cancelCalls atomic.Int32
	periodEnd := time.Date(2026, 9, 15, 0, 0, 0, 0, time.UTC)

	stripeTS := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Method != http.MethodPost || r.URL.Path != "/v1/subscriptions/sub_cancel_1" {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		_ = r.ParseForm()
		if r.Form.Get("cancel_at_period_end") != "true" {
			http.Error(w, "missing cancel_at_period_end=true", http.StatusBadRequest)
			return
		}
		cancelCalls.Add(1)
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(map[string]any{
			"id":                   "sub_cancel_1",
			"status":               "active",
			"cancel_at_period_end": true,
			"current_period_end":   periodEnd.Unix(),
		})
	}))
	defer stripeTS.Close()

	stripeClient, err := NewStripeHTTPClient(StripeHTTPClientConfig{
		SecretKey:  "stripe_unit_test_secret",
		BaseURL:    stripeTS.URL,
		HTTPClient: stripeTS.Client(),
	})
	if err != nil {
		t.Fatalf("NewStripeHTTPClient: %v", err)
	}

	store := NewMemoryStore()
	_ = store.UpsertOrgBilling(context.Background(), &OrgBillingState{
		OrgID:                "org_cancel",
		PlanTier:             TierCreatorPro,
		SeatLimit:            3,
		Provider:             ProviderStripe,
		StripeCustomerID:     "cus_cancel_1",
		StripeSubscriptionID: "sub_cancel_1",
		BillingStatus:        StatusActive,
		BillingCycle:         CycleMonthly,
		CurrentPeriodEnd:     &periodEnd,
		UpdatedAt:            time.Now().UTC(),
	})

	svc := NewService(ServiceConfig{
		Store:                store,
		SubscriptionCanceler: stripeClient,
	})
	router := mux.NewRouter()
	RegisterRoutes(router, svc, func(r *http.Request) (PrincipalInfo, bool) {
		return PrincipalInfo{
			UserID: "u-1",
			OrgID:  r.Header.Get("X-Org"),
			Role:   r.Header.Get("X-Role"),
		}, r.Header.Get("X-Org") != ""
	})

	// Creator role is rejected with 403.
	req403 := httptest.NewRequest(http.MethodPost, "/v1/billing/cancel", nil)
	req403.Header.Set("X-Org", "org_cancel")
	req403.Header.Set("X-Role", "creator")
	rec403 := httptest.NewRecorder()
	router.ServeHTTP(rec403, req403)
	if rec403.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for creator on /v1/billing/cancel, got %d", rec403.Code)
	}

	// Admin succeeds and sets cancel_at_period_end = true.
	for attempt := 1; attempt <= 2; attempt++ {
		req := httptest.NewRequest(http.MethodPost, "/v1/billing/cancel", nil)
		req.Header.Set("X-Org", "org_cancel")
		req.Header.Set("X-Role", "admin")
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("attempt %d: expected 200 on /v1/billing/cancel, got %d: %s", attempt, rec.Code, rec.Body.String())
		}
		var body struct {
			CancelAtPeriodEnd bool            `json:"cancel_at_period_end"`
			Billing           OrgBillingState `json:"billing"`
		}
		if err := json.Unmarshal(rec.Body.Bytes(), &body); err != nil {
			t.Fatalf("decode cancel response: %v", err)
		}
		if !body.CancelAtPeriodEnd || !body.Billing.CancelAtPeriodEnd {
			t.Fatalf("expected cancel_at_period_end=true, got %+v", body)
		}
	}
	if cancelCalls.Load() != 1 {
		t.Fatalf("expected idempotent cancel to hit Stripe exactly once, got %d", cancelCalls.Load())
	}
}

func TestResendNotifierIdempotencyKeyAppBillingURLAndRedactedErrors(t *testing.T) {
	var mu sync.Mutex
	var gotIdemp string
	var gotPayload map[string]any
	returnError := false

	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		mu.Lock()
		gotIdemp = r.Header.Get("Idempotency-Key")
		errMode := returnError
		mu.Unlock()

		if errMode {
			w.WriteHeader(http.StatusBadGateway)
			// Oversized (>512 bytes) response embedding a fake Stripe secret token.
			leaked := "upstream failed " + "sk_" + "live_1234567890abcdef1234567890 " + strings.Repeat("x", 1024)
			_, _ = w.Write([]byte(leaked))
			return
		}
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		mu.Lock()
		gotPayload = payload
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"id":"email_idemp_1"}`))
	}))
	defer ts.Close()

	notifier, err := NewResendRenewalNotifier(ResendRenewalNotifierConfig{
		APIKey:     "resend_test_key",
		BaseURL:    ts.URL,
		AppOrigin:  "https://creators.usedante.app",
		HTTPClient: ts.Client(),
	})
	if err != nil {
		t.Fatalf("NewResendRenewalNotifier: %v", err)
	}

	periodEnd := time.Date(2026, 12, 20, 0, 0, 0, 0, time.UTC)
	notice := RenewalNotice{
		OrgID:            "org_resend_1",
		BillingEmail:     "billing@example.com",
		PlanTier:         TierStudio,
		CurrentPeriodEnd: periodEnd,
		SentAt:           periodEnd.Add(-7 * 24 * time.Hour),
	}
	if err := notifier.SendAnnualRenewalReminder(context.Background(), notice); err != nil {
		t.Fatalf("SendAnnualRenewalReminder: %v", err)
	}

	mu.Lock()
	expectedKey := fmt.Sprintf("renewal:org_resend_1:%d", periodEnd.Unix())
	if gotIdemp != expectedKey {
		mu.Unlock()
		t.Fatalf("expected Idempotency-Key %q, got %q", expectedKey, gotIdemp)
	}
	htmlBody, _ := gotPayload["html"].(string)
	if !strings.Contains(htmlBody, "https://creators.usedante.app/app/billing?action=cancel") ||
		!strings.Contains(htmlBody, "https://creators.usedante.app/app/billing?action=refund") {
		mu.Unlock()
		t.Fatalf("expected /app/billing cancel & refund URLs, got: %s", htmlBody)
	}
	returnError = true
	mu.Unlock()

	err = notifier.SendAnnualRenewalReminder(context.Background(), notice)
	if err == nil {
		t.Fatal("expected error on 502 Resend response")
	}
	if strings.Contains(err.Error(), "sk_live_1234567890") {
		t.Fatalf("Resend error must redact secrets, got: %v", err)
	}
	if len(err.Error()) > 600 {
		t.Fatalf("Resend error body should be capped at 512 bytes, got len=%d", len(err.Error()))
	}
}

func TestMemoryStoreRecordChargePreservesRefundAndBlocksCrossOrg(t *testing.T) {
	store := NewMemoryStore()
	now := time.Now().UTC()
	ctx := context.Background()

	if err := store.RecordCharge(ctx, &BillingCharge{
		ChargeID:      "ch_preserve_1",
		OrgID:         "org_a",
		BillingReason: "subscription_cycle",
		AmountCents:   19900,
		Currency:      "usd",
		ChargedAt:     now.Add(-time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge initial: %v", err)
	}
	if err := store.MarkChargeRefunded(ctx, "ch_preserve_1", now, "self_serve"); err != nil {
		t.Fatalf("MarkChargeRefunded: %v", err)
	}
	// Duplicate MarkChargeRefunded MUST fail with ErrAlreadyRefunded.
	if err := store.MarkChargeRefunded(ctx, "ch_preserve_1", now, "dup"); !errors.Is(err, ErrAlreadyRefunded) {
		t.Fatalf("expected ErrAlreadyRefunded, got %v", err)
	}
	// Re-recording charge with nil RefundedAt MUST preserve existing RefundedAt/RefundReason.
	if err := store.RecordCharge(ctx, &BillingCharge{
		ChargeID:      "ch_preserve_1",
		OrgID:         "org_a",
		BillingReason: "subscription_cycle",
		AmountCents:   19900,
		Currency:      "usd",
		ChargedAt:     now.Add(-time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge update: %v", err)
	}
	got, _ := store.GetCharge(ctx, "ch_preserve_1")
	if got == nil || got.RefundedAt == nil || got.RefundReason != "self_serve" {
		t.Fatalf("RecordCharge wiped existing refund metadata: %+v", got)
	}
	// Cross-org overwrite MUST fail closed.
	if err := store.RecordCharge(ctx, &BillingCharge{
		ChargeID:    "ch_preserve_1",
		OrgID:       "org_b",
		AmountCents: 19900,
		ChargedAt:   now,
	}); !errors.Is(err, ErrChargeNotFound) {
		t.Fatalf("expected ErrChargeNotFound on cross-org RecordCharge, got %v", err)
	}
	// Verify unused import bytes isn't triggered by checking JSON marshaling of BillingCharge.
	raw, _ := json.Marshal(got)
	if !bytes.Contains(raw, []byte(`"refund_reason":"self_serve"`)) {
		t.Fatalf("unexpected marshaled charge: %s", raw)
	}
}

func TestBillingRound2RBACAndDisallowUnknownFields(t *testing.T) {
	store := NewMemoryStore()
	svc := NewService(ServiceConfig{Store: store})
	router := mux.NewRouter()
	RegisterRoutes(router, svc, func(r *http.Request) (PrincipalInfo, bool) {
		return PrincipalInfo{
			UserID: "u-billing",
			OrgID:  "org_r2_billing",
			Role:   r.Header.Get("X-Role"),
			Email:  "owner@studio.test",
		}, true
	})

	doBilling := func(method, path, role, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("X-Role", role)
		req.Header.Set("Content-Type", "application/json")
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, req)
		return rec
	}

	// 1. GET /v1/billing/status: editor -> 403, creator -> 200.
	if rec := doBilling(http.MethodGet, "/v1/billing/status", "editor", ""); rec.Code != http.StatusForbidden {
		t.Fatalf("GET /v1/billing/status as editor = %d, want 403", rec.Code)
	}
	if rec := doBilling(http.MethodGet, "/v1/billing/status", "creator", ""); rec.Code != http.StatusOK {
		t.Fatalf("GET /v1/billing/status as creator = %d, want 200", rec.Code)
	}

	// 2. POST /v1/billing/refunds: admin, creator, editor -> 403; owner passes RBAC (503 unconfigured refunder).
	for _, role := range []string{"admin", "creator", "editor"} {
		if rec := doBilling(http.MethodPost, "/v1/billing/refunds", role, `{}`); rec.Code != http.StatusForbidden {
			t.Fatalf("POST /v1/billing/refunds as %s = %d, want 403", role, rec.Code)
		}
	}
	if rec := doBilling(http.MethodPost, "/v1/billing/refunds", "owner", `{}`); rec.Code != http.StatusServiceUnavailable {
		t.Fatalf("POST /v1/billing/refunds as owner = %d, want 503 (passed RBAC)", rec.Code)
	}

	// 3. DisallowUnknownFields rejects unknown JSON keys with 400 on refunds, checkout, portal, cancel.
	for _, tc := range []struct {
		path string
		body string
	}{
		{"/v1/billing/refunds", `{"charge_id":"ch_1","unexpected":true}`},
		{"/v1/billing/checkout", `{"plan_tier":"studio","unexpected":true}`},
		{"/v1/billing/portal", `{"unexpected":true}`},
		{"/v1/billing/cancel", `{"unexpected":true}`},
	} {
		rec := doBilling(http.MethodPost, tc.path, "owner", tc.body)
		if rec.Code != http.StatusBadRequest {
			t.Fatalf("POST %s with unknown field = %d, want 400 (body=%s)", tc.path, rec.Code, rec.Body.String())
		}
	}
}

type hookCanceler struct {
	fn func(ctx context.Context, subID string) (*CancelSubscriptionResponse, error)
}

func (h hookCanceler) CancelSubscription(ctx context.Context, subID string) (*CancelSubscriptionResponse, error) {
	return h.fn(ctx, subID)
}

type hookRefunder struct {
	fn func(ctx context.Context, req RefundRequest) (*RefundReceipt, error)
}

func (h hookRefunder) CreateRefund(ctx context.Context, req RefundRequest) (*RefundReceipt, error) {
	return h.fn(ctx, req)
}

type contextCheckingBillingStore struct {
	*MemoryStore
	onUpdate               func(ctx context.Context) error
	deleteSawCanceledCtx   atomic.Bool
	deleteCalled           atomic.Int32
	markSawCanceledCtx     atomic.Bool
	updateSawCanceledCtx   atomic.Bool
}

func (c *contextCheckingBillingStore) UpdateOrgBilling(ctx context.Context, orgID string, mutate func(current *OrgBillingState) (bool, error)) (*OrgBillingState, error) {
	if ctx.Err() != nil {
		c.updateSawCanceledCtx.Store(true)
	}
	if c.onUpdate != nil {
		if err := c.onUpdate(ctx); err != nil {
			return nil, err
		}
	}
	return c.MemoryStore.UpdateOrgBilling(ctx, orgID, mutate)
}

func (c *contextCheckingBillingStore) DeleteWebhookEvent(ctx context.Context, provider, eventID string) error {
	c.deleteCalled.Add(1)
	if ctx.Err() != nil {
		c.deleteSawCanceledCtx.Store(true)
		return ctx.Err()
	}
	return c.MemoryStore.DeleteWebhookEvent(ctx, provider, eventID)
}

func (c *contextCheckingBillingStore) MarkChargeRefundedWithID(ctx context.Context, chargeID, refundID string, refundedAt time.Time, reason string) error {
	if ctx.Err() != nil {
		c.markSawCanceledCtx.Store(true)
		return ctx.Err()
	}
	return c.MemoryStore.MarkChargeRefundedWithID(ctx, chargeID, refundID, refundedAt, reason)
}

func TestRound3BillingConcurrencyRefundRaceCancelGuardAndWithoutCancel(t *testing.T) {
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	periodEnd := now.Add(5 * 24 * time.Hour).UTC()
	secret := "whsec_round3_billing"

	// 1. P0-1: CancelSubscription MUST NOT resurrect a subscription deleted while Stripe cancel was in flight.
	t.Run("CancelSubscriptionDoesNotResurrectConcurrentDelete", func(t *testing.T) {
		store := NewMemoryStore()
		_ = store.UpsertOrgBilling(context.Background(), &OrgBillingState{
			OrgID:                "org_cancel_race",
			PlanTier:             TierStudio,
			SeatLimit:            10,
			Provider:             ProviderStripe,
			StripeCustomerID:     "cus_cancel_race",
			StripeSubscriptionID: "sub_cancel_race",
			BillingStatus:        StatusActive,
			BillingCycle:         CycleAnnual,
			CurrentPeriodEnd:     &periodEnd,
			UpdatedAt:            now,
		})

		var svc *Service
		svc = NewService(ServiceConfig{
			StripeWebhookSecret: secret,
			Store:               store,
			Now:                 func() time.Time { return now },
			SubscriptionCanceler: hookCanceler{fn: func(ctx context.Context, subID string) (*CancelSubscriptionResponse, error) {
				// Simulate concurrent customer.subscription.deleted webhook landing before Stripe returns.
				delPayload, _ := json.Marshal(map[string]any{
					"id":   "evt_del_during_cancel",
					"type": "customer.subscription.deleted",
					"data": map[string]any{
						"object": map[string]any{
							"id":       subID,
							"customer": "cus_cancel_race",
							"status":   "canceled",
							"metadata": map[string]string{"org_id": "org_cancel_race"},
						},
					},
				})
				if _, err := svc.ProcessStripeWebhook(ctx, delPayload, SignStripePayload(delPayload, secret, now), now); err != nil {
					return nil, err
				}
				return &CancelSubscriptionResponse{
					SubscriptionID:    subID,
					CancelAtPeriodEnd: true,
					CurrentPeriodEnd:  &periodEnd,
					Status:            "active",
				}, nil
			}},
		})

		got, err := svc.CancelSubscription(context.Background(), "org_cancel_race")
		if err != nil {
			t.Fatalf("CancelSubscription: %v", err)
		}
		if got.BillingStatus != StatusCanceled || got.PlanTier != TierFree || got.CancelAtPeriodEnd {
			t.Fatalf("CancelSubscription resurrected deleted subscription: %+v", got)
		}
	})

	// 2. P0-2: StripeHTTPClient.CreateRefund uses canonical metadata[dante_reason] regardless of caller reason.
	t.Run("CreateRefundCanonicalMetadata", func(t *testing.T) {
		var mu sync.Mutex
		var seenReasons []string
		var seenIdemp []string
		ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			_ = r.ParseForm()
			mu.Lock()
			seenReasons = append(seenReasons, r.Form.Get("metadata[dante_reason]"))
			seenIdemp = append(seenIdemp, r.Header.Get("Idempotency-Key"))
			mu.Unlock()
			w.Header().Set("Content-Type", "application/json")
			_, _ = w.Write([]byte(`{"id":"re_canon_1","charge":"ch_canon_1","amount":29900,"currency":"usd","created":1770000000}`))
		}))
		defer ts.Close()

		client, err := NewStripeHTTPClient(StripeHTTPClientConfig{
			SecretKey:  "sk_test_canon",
			BaseURL:    ts.URL,
			HTTPClient: ts.Client(),
		})
		if err != nil {
			t.Fatalf("NewStripeHTTPClient: %v", err)
		}
		for _, userReason := range []string{"forgot to cancel", "switched plans", ""} {
			if _, err := client.CreateRefund(context.Background(), RefundRequest{
				OrgID:       "org_canon",
				ChargeID:    "ch_canon_1",
				AmountCents: 29900,
				Reason:      userReason,
			}); err != nil {
				t.Fatalf("CreateRefund(%q): %v", userReason, err)
			}
		}
		mu.Lock()
		defer mu.Unlock()
		for i, r := range seenReasons {
			if r != "self_serve_14_day_renewal_refund" {
				t.Fatalf("call %d: expected canonical metadata[dante_reason]=self_serve_14_day_renewal_refund, got %q", i, r)
			}
			if seenIdemp[i] != "refund:org_canon:ch_canon_1" {
				t.Fatalf("call %d: unexpected Idempotency-Key %q", i, seenIdemp[i])
			}
		}
	})

	// 3. P0-2: RequestRenewalRefund persists via context.WithoutCancel after Stripe returns,
	//    and handles concurrent charge.refunded webhook with matching refundID idempotently.
	t.Run("RequestRenewalRefundWithoutCancelAndWebhookRace", func(t *testing.T) {
		ctxStore := &contextCheckingBillingStore{MemoryStore: NewMemoryStore()}
		_ = ctxStore.UpsertOrgBilling(context.Background(), &OrgBillingState{
			OrgID:         "org_ref_cancel",
			PlanTier:      TierStudio,
			SeatLimit:     10,
			BillingStatus: StatusActive,
			BillingCycle:  CycleAnnual,
			UpdatedAt:     now,
		})
		_ = ctxStore.RecordCharge(context.Background(), &BillingCharge{
			ChargeID:      "ch_ref_cancel",
			OrgID:         "org_ref_cancel",
			BillingReason: "subscription_cycle",
			AmountCents:   29900,
			Currency:      "usd",
			ChargedAt:     now.Add(-24 * time.Hour),
		})

		reqCtx, cancelReq := context.WithCancel(context.Background())
		var planDowngraded atomic.Bool
		svc := NewService(ServiceConfig{
			Store: ctxStore,
			Now:   func() time.Time { return now },
			OnPlanChange: func(ctx context.Context, orgID, tier string, seats int) error {
				if ctx.Err() != nil {
					return ctx.Err()
				}
				if orgID == "org_ref_cancel" && tier == "free" && seats == 1 {
					planDowngraded.Store(true)
				}
				return nil
			},
			Refunder: hookRefunder{fn: func(_ context.Context, req RefundRequest) (*RefundReceipt, error) {
				// Client disconnects right as Stripe returns the refund ID.
				cancelReq()
				return &RefundReceipt{
					RefundID:    "re_without_cancel_1",
					ChargeID:    req.ChargeID,
					OrgID:       req.OrgID,
					AmountCents: req.AmountCents,
					Currency:    req.Currency,
					Reason:      req.Reason,
					RefundedAt:  now,
				}, nil
			}},
		})

		rec, err := svc.RequestRenewalRefund(reqCtx, "org_ref_cancel", "ch_ref_cancel", "cancel", now)
		if err != nil {
			t.Fatalf("RequestRenewalRefund with canceled caller ctx after Stripe: %v", err)
		}
		if rec.RefundID != "re_without_cancel_1" {
			t.Fatalf("unexpected receipt: %+v", rec)
		}
		if ctxStore.markSawCanceledCtx.Load() || ctxStore.updateSawCanceledCtx.Load() {
			t.Fatal("expected persistence after Stripe refund to use context.WithoutCancel")
		}
		if !planDowngraded.Load() {
			t.Fatal("expected OnPlanChange downgrade to succeed under WithoutCancel")
		}
		ch, _ := ctxStore.GetCharge(context.Background(), "ch_ref_cancel")
		if ch == nil || ch.RefundID != "re_without_cancel_1" {
			t.Fatalf("expected persisted refund_id, got %+v", ch)
		}

		// Now test race with charge.refunded webhook carrying the SAME refundID -> idempotent 200 instead of 409.
		raceStore := NewMemoryStore()
		_ = raceStore.UpsertOrgBilling(context.Background(), &OrgBillingState{
			OrgID:            "org_wh_race",
			PlanTier:         TierStudio,
			SeatLimit:        10,
			StripeCustomerID: "cus_wh_race",
			BillingStatus:    StatusActive,
			BillingCycle:     CycleAnnual,
			UpdatedAt:        now,
		})
		_ = raceStore.RecordCharge(context.Background(), &BillingCharge{
			ChargeID:      "ch_wh_race",
			OrgID:         "org_wh_race",
			BillingReason: "subscription_cycle",
			AmountCents:   29900,
			Currency:      "usd",
			ChargedAt:     now.Add(-24 * time.Hour),
		})
		var racePlanChanges atomic.Int32
		raceSvc := NewService(ServiceConfig{
			StripeWebhookSecret: secret,
			Store:               raceStore,
			Now:                 func() time.Time { return now },
			OnPlanChange: func(_ context.Context, orgID, tier string, seats int) error {
				if orgID == "org_wh_race" && tier == "free" && seats == 1 {
					racePlanChanges.Add(1)
				}
				return nil
			},
			Refunder: hookRefunder{fn: func(_ context.Context, req RefundRequest) (*RefundReceipt, error) {
				// Simulate charge.refunded webhook stamping the SAME refundID first (before API response returns).
				if err := raceStore.MarkChargeRefundedWithID(context.Background(), req.ChargeID, "re_same_race_99", now, "stripe_webhook_refunded"); err != nil {
					return nil, err
				}
				return &RefundReceipt{
					RefundID:    "re_same_race_99",
					ChargeID:    req.ChargeID,
					OrgID:       req.OrgID,
					AmountCents: req.AmountCents,
					Currency:    req.Currency,
					Reason:      req.Reason,
					RefundedAt:  now,
				}, nil
			}},
		})
		raceReceipt, err := raceSvc.RequestRenewalRefund(context.Background(), "org_wh_race", "ch_wh_race", "user clicked refund", now)
		if err != nil {
			t.Fatalf("expected idempotent success on same-refundID webhook race, got %v", err)
		}
		if raceReceipt.RefundID != "re_same_race_99" {
			t.Fatalf("unexpected receipt: %+v", raceReceipt)
		}
		st, _ := raceStore.GetOrgBilling(context.Background(), "org_wh_race")
		if st.PlanTier != TierFree || st.BillingStatus != StatusRefunded || racePlanChanges.Load() < 1 {
			t.Fatalf("expected org downgraded on same-refundID race, got state=%+v planChanges=%d", st, racePlanChanges.Load())
		}

		// Different refundID stamped during race MUST still return ErrAlreadyRefunded (409).
		_ = raceStore.RecordCharge(context.Background(), &BillingCharge{
			ChargeID:      "ch_wh_diff",
			OrgID:         "org_wh_race",
			BillingReason: "subscription_cycle",
			AmountCents:   29900,
			Currency:      "usd",
			ChargedAt:     now.Add(-24 * time.Hour),
		})
		diffSvc := NewService(ServiceConfig{
			Store: raceStore,
			Now:   func() time.Time { return now },
			Refunder: hookRefunder{fn: func(_ context.Context, req RefundRequest) (*RefundReceipt, error) {
				_ = raceStore.MarkChargeRefundedWithID(context.Background(), req.ChargeID, "re_other_id", now, "other")
				return &RefundReceipt{RefundID: "re_mine_id", ChargeID: req.ChargeID, OrgID: req.OrgID, RefundedAt: now}, nil
			}},
		})
		if _, err := diffSvc.RequestRenewalRefund(context.Background(), "org_wh_race", "ch_wh_diff", "cancel", now); !errors.Is(err, ErrAlreadyRefunded) {
			t.Fatalf("expected ErrAlreadyRefunded for mismatched refundID, got %v", err)
		}
	})

	// 4. P1-4: Webhook dedup releaseEvent uses context.WithoutCancel so canceled request ctx never poisons webhook_events.
	t.Run("WebhookReleaseEventOnCanceledContext", func(t *testing.T) {
		ctxStore := &contextCheckingBillingStore{MemoryStore: NewMemoryStore()}
		reqCtx, cancelReq := context.WithCancel(context.Background())
		var shouldFail atomic.Bool
		shouldFail.Store(true)
		ctxStore.onUpdate = func(_ context.Context) error {
			if shouldFail.CompareAndSwap(true, false) {
				cancelReq()
				return context.Canceled
			}
			return nil
		}

		svc := NewService(ServiceConfig{
			StripeWebhookSecret: secret,
			Store:               ctxStore,
			Now:                 func() time.Time { return now },
		})

		payload, _ := json.Marshal(map[string]any{
			"id":   "evt_cancel_release_1",
			"type": "checkout.session.completed",
			"data": map[string]any{
				"object": map[string]any{
					"id":                  "cs_cancel_rel",
					"client_reference_id": "org_cancel_rel",
					"customer":            "cus_cancel_rel",
					"subscription":        "sub_cancel_rel",
					"payment_status":      "paid",
					"metadata":            map[string]string{"plan_tier": "studio", "billing_cycle": "annual"},
				},
			},
		})
		sig := SignStripePayload(payload, secret, now)
		if _, err := svc.ProcessStripeWebhook(reqCtx, payload, sig, now); !errors.Is(err, context.Canceled) {
			t.Fatalf("expected context.Canceled on first attempt, got %v", err)
		}
		if ctxStore.deleteCalled.Load() != 1 || ctxStore.deleteSawCanceledCtx.Load() {
			t.Fatalf("expected DeleteWebhookEvent called once with non-canceled ctx, called=%d sawCanceled=%v",
				ctxStore.deleteCalled.Load(), ctxStore.deleteSawCanceledCtx.Load())
		}
		// Retry MUST succeed (not stuck as duplicate!).
		res, err := svc.ProcessStripeWebhook(context.Background(), payload, sig, now)
		if err != nil || res.Duplicate || !res.Handled {
			t.Fatalf("expected retry after canceled failure to succeed freshly, res=%+v err=%v", res, err)
		}
	})

	// 5. P2-12: ListAnnualOrgsDueForRenewalReminder excludes CancelAtPeriodEnd == true.
	t.Run("RenewalReminderExcludesCanceledAtPeriodEnd", func(t *testing.T) {
		store := NewMemoryStore()
		_ = store.UpsertOrgBilling(context.Background(), &OrgBillingState{
			OrgID:             "org_annual_active",
			PlanTier:          TierStudio,
			SeatLimit:         10,
			BillingStatus:     StatusActive,
			BillingCycle:      CycleAnnual,
			BillingEmail:      "active@studio.test",
			CancelAtPeriodEnd: false,
			CurrentPeriodEnd:  &periodEnd,
			UpdatedAt:         now,
		})
		_ = store.UpsertOrgBilling(context.Background(), &OrgBillingState{
			OrgID:             "org_annual_canceling",
			PlanTier:          TierStudio,
			SeatLimit:         10,
			BillingStatus:     StatusActive,
			BillingCycle:      CycleAnnual,
			BillingEmail:      "canceling@studio.test",
			CancelAtPeriodEnd: true,
			CurrentPeriodEnd:  &periodEnd,
			UpdatedAt:         now,
		})
		due, err := store.ListAnnualOrgsDueForRenewalReminder(context.Background(), now, AnnualRenewalReminderWindow)
		if err != nil {
			t.Fatalf("ListAnnualOrgsDueForRenewalReminder: %v", err)
		}
		if len(due) != 1 || due[0].OrgID != "org_annual_active" {
			t.Fatalf("expected only non-canceling annual org due for reminder, got %+v", due)
		}
	})
}

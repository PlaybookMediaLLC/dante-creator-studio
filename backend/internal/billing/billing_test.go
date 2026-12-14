// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/x509"
	"crypto/x509/pkix"
	"encoding/asn1"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math/big"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/mux"
)

type recordingNotifier struct {
	mu      sync.Mutex
	notices []RenewalNotice
	failFor map[string]error
}

func (n *recordingNotifier) SendAnnualRenewalReminder(_ context.Context, notice RenewalNotice) error {
	n.mu.Lock()
	defer n.mu.Unlock()
	if err, ok := n.failFor[notice.OrgID]; ok {
		return err
	}
	n.notices = append(n.notices, notice)
	return nil
}

type recordingRefunder struct {
	calls atomic.Int64
	mu    sync.Mutex
	reqs  []RefundRequest
	err   error
}

func (r *recordingRefunder) CreateRefund(_ context.Context, req RefundRequest) (*RefundReceipt, error) {
	n := r.calls.Add(1)
	r.mu.Lock()
	r.reqs = append(r.reqs, req)
	err := r.err
	r.mu.Unlock()
	if err != nil {
		return nil, err
	}
	return &RefundReceipt{
		RefundID:    fmt.Sprintf("re_test_%d", n),
		ChargeID:    req.ChargeID,
		OrgID:       req.OrgID,
		AmountCents: req.AmountCents,
		Currency:    req.Currency,
		Reason:      req.Reason,
		RefundedAt:  time.Now().UTC(),
	}, nil
}

func generateTestAppleCertChain(t *testing.T, now time.Time) (*x509.CertPool, *ecdsa.PrivateKey, [][]byte) {
	t.Helper()

	rootKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate root key: %v", err)
	}
	rootTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(1),
		Subject:               pkix.Name{CommonName: "Test Apple Root CA"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
	}
	rootDER, err := x509.CreateCertificate(rand.Reader, rootTmpl, rootTmpl, &rootKey.PublicKey, rootKey)
	if err != nil {
		t.Fatalf("create root cert: %v", err)
	}
	rootCert, err := x509.ParseCertificate(rootDER)
	if err != nil {
		t.Fatalf("parse root cert: %v", err)
	}

	interKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate intermediate key: %v", err)
	}
	interTmpl := &x509.Certificate{
		SerialNumber:          big.NewInt(2),
		Subject:               pkix.Name{CommonName: "Test Apple Worldwide Developer Relations CA"},
		NotBefore:             now.Add(-time.Hour),
		NotAfter:              now.Add(24 * time.Hour),
		KeyUsage:              x509.KeyUsageCertSign | x509.KeyUsageCRLSign,
		BasicConstraintsValid: true,
		IsCA:                  true,
		ExtraExtensions: []pkix.Extension{
			{Id: asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 6, 2, 1}, Value: []byte{0x05, 0x00}},
		},
	}
	interDER, err := x509.CreateCertificate(rand.Reader, interTmpl, rootCert, &interKey.PublicKey, rootKey)
	if err != nil {
		t.Fatalf("create intermediate cert: %v", err)
	}
	interCert, err := x509.ParseCertificate(interDER)
	if err != nil {
		t.Fatalf("parse intermediate cert: %v", err)
	}

	leafKey, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate leaf key: %v", err)
	}
	leafTmpl := &x509.Certificate{
		SerialNumber: big.NewInt(3),
		Subject:      pkix.Name{CommonName: "Test Apple StoreKit Leaf Signer"},
		NotBefore:    now.Add(-time.Hour),
		NotAfter:     now.Add(24 * time.Hour),
		KeyUsage:     x509.KeyUsageDigitalSignature,
		ExtKeyUsage:  []x509.ExtKeyUsage{x509.ExtKeyUsageAny},
		ExtraExtensions: []pkix.Extension{
			{Id: asn1.ObjectIdentifier{1, 2, 840, 113635, 100, 6, 11, 1}, Value: []byte{0x05, 0x00}},
		},
	}
	leafDER, err := x509.CreateCertificate(rand.Reader, leafTmpl, interCert, &leafKey.PublicKey, interKey)
	if err != nil {
		t.Fatalf("create leaf cert: %v", err)
	}

	pool := x509.NewCertPool()
	pool.AddCert(rootCert)
	return pool, leafKey, [][]byte{leafDER, interDER, rootDER}
}

func TestVerifyStripeSignatureAt(t *testing.T) {
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	payload := []byte(`{"id":"evt_1","type":"checkout.session.completed"}`)
	secret := "whsec_test_super_secret"

	validHeader := SignStripePayload(payload, secret, now)
	if err := VerifyStripeSignatureAt(payload, validHeader, secret, now, DefaultStripeTolerance); err != nil {
		t.Fatalf("expected valid signature to pass, got %v", err)
	}

	// Multiple v1 signatures (secret rotation): second v1 matches.
	rotatedHeader := fmt.Sprintf("t=%d,v1=deadbeef,v1=%s", now.Unix(), strings.Split(validHeader, "v1=")[1])
	if err := VerifyStripeSignatureAt(payload, rotatedHeader, secret, now, DefaultStripeTolerance); err != nil {
		t.Fatalf("expected rotated multi-v1 header to pass, got %v", err)
	}

	// Boundary: exactly 300s old succeeds; 301s old fails replay window.
	at300 := SignStripePayload(payload, secret, now.Add(-300*time.Second))
	if err := VerifyStripeSignatureAt(payload, at300, secret, now, DefaultStripeTolerance); err != nil {
		t.Fatalf("expected 300s boundary to pass, got %v", err)
	}
	at301 := SignStripePayload(payload, secret, now.Add(-301*time.Second))
	if err := VerifyStripeSignatureAt(payload, at301, secret, now, DefaultStripeTolerance); !errors.Is(err, ErrSignatureTimestampExpired) {
		t.Fatalf("expected ErrSignatureTimestampExpired for 301s old timestamp, got %v", err)
	}
	future301 := SignStripePayload(payload, secret, now.Add(301*time.Second))
	if err := VerifyStripeSignatureAt(payload, future301, secret, now, DefaultStripeTolerance); !errors.Is(err, ErrSignatureTimestampExpired) {
		t.Fatalf("expected ErrSignatureTimestampExpired for +301s future timestamp, got %v", err)
	}

	// Tampered body must fail HMAC check.
	tampered := []byte(`{"id":"evt_1","type":"checkout.session.completed","tampered":true}`)
	if err := VerifyStripeSignatureAt(tampered, validHeader, secret, now, DefaultStripeTolerance); !errors.Is(err, ErrSignatureMismatch) {
		t.Fatalf("expected ErrSignatureMismatch on tampered payload, got %v", err)
	}

	// Missing secret fails closed.
	if err := VerifyStripeSignatureAt(payload, validHeader, "", now, DefaultStripeTolerance); !errors.Is(err, ErrMissingWebhookSecret) {
		t.Fatalf("expected ErrMissingWebhookSecret, got %v", err)
	}

	// Malformed headers.
	for _, bad := range []string{"", "t=12345", "v1=abcd", "t=notanumber,v1=abcd", "garbage"} {
		if err := VerifyStripeSignatureAt(payload, bad, secret, now, DefaultStripeTolerance); !errors.Is(err, ErrInvalidSignatureHeader) {
			t.Fatalf("header %q: expected ErrInvalidSignatureHeader, got %v", bad, err)
		}
	}
}

func TestStripeWebhookLifecycleAndIdempotency(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	secret := "whsec_lifecycle_secret"
	store := NewMemoryStore()
	svc := NewService(ServiceConfig{
		StripeWebhookSecret: secret,
		Store:               store,
		Now:                 func() time.Time { return now },
	})

	sendEvent := func(ev map[string]any) *WebhookResult {
		t.Helper()
		raw, err := json.Marshal(ev)
		if err != nil {
			t.Fatalf("marshal event: %v", err)
		}
		sig := SignStripePayload(raw, secret, now)
		res, err := svc.ProcessStripeWebhook(ctx, raw, sig, now)
		if err != nil {
			t.Fatalf("ProcessStripeWebhook(%v): %v", ev["type"], err)
		}
		return res
	}

	// 1. checkout.session.completed upgrades org to pro/annual.
	res := sendEvent(map[string]any{
		"id":   "evt_checkout_1",
		"type": "checkout.session.completed",
		"data": map[string]any{
			"object": map[string]any{
				"id":                  "cs_1",
				"client_reference_id": "org_alpha",
				"customer":            "cus_alpha",
				"customer_email":      "founder@alpha.studio",
				"subscription":        "sub_alpha",
				"payment_status":      "paid",
				"metadata": map[string]string{
					"plan_tier":     "pro",
					"billing_cycle": "annual",
				},
			},
		},
	})
	if res.Duplicate || !res.Handled || res.OrgID != "org_alpha" {
		t.Fatalf("unexpected checkout result: %+v", res)
	}

	// 2. Duplicate replay of evt_checkout_1 is deduplicated cleanly.
	dup := sendEvent(map[string]any{
		"id":   "evt_checkout_1",
		"type": "checkout.session.completed",
		"data": map[string]any{
			"object": map[string]any{
				"client_reference_id": "org_alpha",
				"metadata":            map[string]string{"plan_tier": "free"},
			},
		},
	})
	if !dup.Duplicate || dup.Handled {
		t.Fatalf("expected duplicate event to be ignored, got %+v", dup)
	}

	// 3. customer.subscription.updated upgrades to studio and sets period end.
	periodEnd := now.Add(365 * 24 * time.Hour).Unix()
	sendEvent(map[string]any{
		"id":   "evt_sub_upd_1",
		"type": "customer.subscription.updated",
		"data": map[string]any{
			"object": map[string]any{
				"id":                 "sub_alpha",
				"customer":           "cus_alpha",
				"status":             "active",
				"current_period_end": periodEnd,
				"metadata":           map[string]string{"plan_tier": "studio", "billing_cycle": "annual"},
			},
		},
	})
	state, err := store.GetOrgBilling(ctx, "org_alpha")
	if err != nil || state == nil {
		t.Fatalf("GetOrgBilling: %v", err)
	}
	if state.PlanTier != TierStudio || state.SeatLimit != 10 || state.BillingCycle != CycleAnnual {
		t.Fatalf("unexpected org state after upgrade: %+v", state)
	}

	// 4. invoice.payment_succeeded records billing_charges for 14d self-serve refund.
	sendEvent(map[string]any{
		"id":   "evt_inv_1",
		"type": "invoice.payment_succeeded",
		"data": map[string]any{
			"object": map[string]any{
				"id":             "in_1",
				"charge":         "ch_renewal_1",
				"customer":       "cus_alpha",
				"subscription":   "sub_alpha",
				"billing_reason": "subscription_cycle",
				"amount_paid":    29900,
				"currency":       "usd",
				"created":        now.Unix(),
			},
		},
	})
	ch, err := store.GetCharge(ctx, "ch_renewal_1")
	if err != nil || ch == nil {
		t.Fatalf("expected recorded charge, got ch=%v err=%v", ch, err)
	}
	if ch.OrgID != "org_alpha" || ch.BillingReason != "subscription_cycle" || ch.AmountCents != 29900 {
		t.Fatalf("unexpected charge fields: %+v", ch)
	}

	// 5. charge.refunded marks charge refunded AND downgrades org to free.
	sendEvent(map[string]any{
		"id":   "evt_ref_1",
		"type": "charge.refunded",
		"data": map[string]any{
			"object": map[string]any{
				"id":       "ch_renewal_1",
				"customer": "cus_alpha",
				"refunded": true,
			},
		},
	})
	ch, _ = store.GetCharge(ctx, "ch_renewal_1")
	if ch.RefundedAt == nil {
		t.Fatalf("expected charge to be marked refunded")
	}
	state, _ = store.GetOrgBilling(ctx, "org_alpha")
	if state.PlanTier != TierFree || state.BillingStatus != StatusRefunded {
		t.Fatalf("expected charge.refunded to downgrade org to free/refunded, got %+v", state)
	}

	// 6. customer.subscription.deleted executes Zero-Hostage downgrade to free.
	sendEvent(map[string]any{
		"id":   "evt_sub_del_1",
		"type": "customer.subscription.deleted",
		"data": map[string]any{
			"object": map[string]any{
				"id":       "sub_alpha",
				"customer": "cus_alpha",
				"status":   "canceled",
			},
		},
	})
	state, _ = store.GetOrgBilling(ctx, "org_alpha")
	if state.PlanTier != TierFree || state.BillingStatus != StatusCanceled || state.BillingCycle != CycleNone || state.StripeSubscriptionID != "" {
		t.Fatalf("expected Zero-Hostage downgrade to free, got %+v", state)
	}
}

func TestStoreKit2JWSVerificationAndLifecycle(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	rootPool, leafKey, x5cDER := generateTestAppleCertChain(t, now)

	cfg := AppleJWSVerifierConfig{
		RootCAs:        rootPool,
		ExpectedBundle: "app.usedante.ios",
	}
	store := NewMemoryStore()
	svc := NewService(ServiceConfig{
		AppleVerifier: cfg,
		Store:         store,
		Now:           func() time.Time { return now },
	})

	makeSignedNotification := func(uuid, notifType, productID string, expires time.Time, key *ecdsa.PrivateKey, chain [][]byte) string {
		t.Helper()
		txJWS, err := SignAppleJWS(AppleTransactionInfo{
			TransactionID:         "tx_" + uuid,
			OriginalTransactionID: "orig_tx_1001",
			ProductID:             productID,
			BundleID:              "app.usedante.ios",
			AppAccountToken:       "org_ios_1",
			ExpiresDate:           expires.UnixMilli(),
			Environment:           "Production",
		}, key, chain)
		if err != nil {
			t.Fatalf("SignAppleJWS tx: %v", err)
		}
		notifJWS, err := SignAppleJWS(AppleNotificationPayload{
			NotificationType: notifType,
			NotificationUUID: uuid,
			Version:          "2.0",
			Data: AppleNotificationV2Data{
				BundleID:              "app.usedante.ios",
				Environment:           "Production",
				SignedTransactionInfo: txJWS,
			},
		}, key, chain)
		if err != nil {
			t.Fatalf("SignAppleJWS notif: %v", err)
		}
		return notifJWS
	}

	// 1. SUBSCRIBED activates studio annual.
	firstEnd := now.Add(365 * 24 * time.Hour)
	subPayload := makeSignedNotification("uuid-1", "SUBSCRIBED", "app.usedante.studio.annual", firstEnd, leafKey, x5cDER)
	res, err := svc.ProcessAppleNotification(ctx, subPayload, now)
	if err != nil {
		t.Fatalf("ProcessAppleNotification(SUBSCRIBED): %v", err)
	}
	if res.OrgID != "org_ios_1" || !res.Handled || res.Duplicate {
		t.Fatalf("unexpected SUBSCRIBED result: %+v", res)
	}
	state, _ := store.GetOrgBilling(ctx, "org_ios_1")
	if state.PlanTier != TierStudio || state.BillingCycle != CycleAnnual || state.AppleOriginalTxID != "orig_tx_1001" {
		t.Fatalf("unexpected state after SUBSCRIBED: %+v", state)
	}

	// Duplicate UUID is deduplicated.
	dupRes, err := svc.ProcessAppleNotification(ctx, subPayload, now)
	if err != nil || !dupRes.Duplicate {
		t.Fatalf("expected duplicate Apple notification, got res=%+v err=%v", dupRes, err)
	}

	// 2. DID_RENEW advances expiration and clears renewal reminder timestamp.
	remSent := now.Add(360 * 24 * time.Hour)
	_ = store.MarkRenewalReminderSent(ctx, "org_ios_1", remSent)
	secondEnd := firstEnd.Add(365 * 24 * time.Hour)
	renewPayload := makeSignedNotification("uuid-2", "DID_RENEW", "app.usedante.studio.annual", secondEnd, leafKey, x5cDER)
	if _, err := svc.ProcessAppleNotification(ctx, renewPayload, now); err != nil {
		t.Fatalf("ProcessAppleNotification(DID_RENEW): %v", err)
	}
	state, _ = store.GetOrgBilling(ctx, "org_ios_1")
	if state.RenewalReminderSentAt != nil || !state.CurrentPeriodEnd.Equal(secondEnd) {
		t.Fatalf("expected DID_RENEW to advance period and reset reminder, got %+v", state)
	}

	// 3. EXPIRED triggers Zero-Hostage downgrade to free.
	expiredPayload := makeSignedNotification("uuid-3", "EXPIRED", "app.usedante.studio.annual", secondEnd, leafKey, x5cDER)
	if _, err := svc.ProcessAppleNotification(ctx, expiredPayload, now); err != nil {
		t.Fatalf("ProcessAppleNotification(EXPIRED): %v", err)
	}
	state, _ = store.GetOrgBilling(ctx, "org_ios_1")
	if state.PlanTier != TierFree || state.BillingStatus != StatusCanceled {
		t.Fatalf("expected EXPIRED downgrade to free/canceled, got %+v", state)
	}

	// 4. REFUND sets refunded status and free tier.
	refundPayload := makeSignedNotification("uuid-4", "REFUND", "app.usedante.studio.annual", secondEnd, leafKey, x5cDER)
	if _, err := svc.ProcessAppleNotification(ctx, refundPayload, now); err != nil {
		t.Fatalf("ProcessAppleNotification(REFUND): %v", err)
	}
	state, _ = store.GetOrgBilling(ctx, "org_ios_1")
	if state.PlanTier != TierFree || state.BillingStatus != StatusRefunded {
		t.Fatalf("expected REFUND downgrade to free/refunded, got %+v", state)
	}

	// 5. Untrusted CA chain MUST be rejected.
	_, rogueKey, rogueChain := generateTestAppleCertChain(t, now)
	roguePayload := makeSignedNotification("uuid-5", "SUBSCRIBED", "app.usedante.studio.annual", secondEnd, rogueKey, rogueChain)
	if _, err := svc.ProcessAppleNotification(ctx, roguePayload, now); !errors.Is(err, ErrUntrustedAppleCertChain) {
		t.Fatalf("expected ErrUntrustedAppleCertChain for rogue x5c, got %v", err)
	}

	// 6. alg: "none" token MUST be rejected.
	noneHeader := base64.RawURLEncoding.EncodeToString([]byte(`{"alg":"none"}`))
	nonePayload := base64.RawURLEncoding.EncodeToString([]byte(`{"notificationUUID":"u6"}`))
	noneToken := noneHeader + "." + nonePayload + "." + base64.RawURLEncoding.EncodeToString(make([]byte, 64))
	var out AppleNotificationPayload
	if err := VerifyAppleJWS(noneToken, cfg, now, &out); !errors.Is(err, ErrInvalidAppleJWS) {
		t.Fatalf("expected ErrInvalidAppleJWS for alg=none, got %v", err)
	}
}

func TestSweepUpcomingRenewals(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	store := NewMemoryStore()
	notifier := &recordingNotifier{
		failFor: map[string]error{"org_fail": errors.New("smtp unavailable")},
	}
	svc := NewService(ServiceConfig{
		Store:    store,
		Notifier: notifier,
		Now:      func() time.Time { return now },
	})

	in5d := now.Add(5 * 24 * time.Hour)
	in10d := now.Add(10 * 24 * time.Hour)
	in3d := now.Add(3 * 24 * time.Hour)
	alreadySent := now.Add(-24 * time.Hour)

	orgs := []*OrgBillingState{
		{OrgID: "org_due", PlanTier: TierStudio, BillingStatus: StatusActive, BillingCycle: CycleAnnual, BillingEmail: "due@ex.com", CurrentPeriodEnd: &in5d},
		{OrgID: "org_fail", PlanTier: TierPro, BillingStatus: StatusActive, BillingCycle: CycleAnnual, BillingEmail: "fail@ex.com", CurrentPeriodEnd: &in3d},
		{OrgID: "org_far", PlanTier: TierPro, BillingStatus: StatusActive, BillingCycle: CycleAnnual, BillingEmail: "far@ex.com", CurrentPeriodEnd: &in10d},
		{OrgID: "org_monthly", PlanTier: TierPro, BillingStatus: StatusActive, BillingCycle: CycleMonthly, BillingEmail: "m@ex.com", CurrentPeriodEnd: &in3d},
		{OrgID: "org_reminded", PlanTier: TierPro, BillingStatus: StatusActive, BillingCycle: CycleAnnual, BillingEmail: "r@ex.com", CurrentPeriodEnd: &in3d, RenewalReminderSentAt: &alreadySent},
		{OrgID: "org_canceled", PlanTier: TierFree, BillingStatus: StatusCanceled, BillingCycle: CycleAnnual, BillingEmail: "c@ex.com", CurrentPeriodEnd: &in3d},
	}
	for _, o := range orgs {
		if err := store.UpsertOrgBilling(ctx, o); err != nil {
			t.Fatalf("UpsertOrgBilling: %v", err)
		}
	}

	sent, err := svc.SweepUpcomingRenewals(ctx, now)
	if err == nil {
		t.Fatalf("expected partial error for org_fail")
	}
	if sent != 1 {
		t.Fatalf("expected 1 reminder sent, got %d", sent)
	}

	dueState, _ := store.GetOrgBilling(ctx, "org_due")
	if dueState.RenewalReminderSentAt == nil {
		t.Fatalf("expected org_due RenewalReminderSentAt to be stamped")
	}
	failState, _ := store.GetOrgBilling(ctx, "org_fail")
	if failState.RenewalReminderSentAt != nil {
		t.Fatalf("expected org_fail RenewalReminderSentAt to remain nil after notifier failure")
	}

	// Clear transient failure and re-sweep: org_due must NOT be re-notified; org_fail succeeds now.
	delete(notifier.failFor, "org_fail")
	sent2, err := svc.SweepUpcomingRenewals(ctx, now)
	if err != nil {
		t.Fatalf("second sweep failed: %v", err)
	}
	if sent2 != 1 {
		t.Fatalf("expected 1 reminder on second sweep (org_fail only), got %d", sent2)
	}

	// Third sweep sends 0.
	sent3, err := svc.SweepUpcomingRenewals(ctx, now)
	if err != nil || sent3 != 0 {
		t.Fatalf("expected 0 reminders on third sweep, got sent=%d err=%v", sent3, err)
	}
}

func TestRequestRenewalRefundPolicyAndConcurrency(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	store := NewMemoryStore()
	refunder := &recordingRefunder{}
	svc := NewService(ServiceConfig{
		Store:    store,
		Refunder: refunder,
		Now:      func() time.Time { return now },
	})

	charges := []*BillingCharge{
		{ChargeID: "ch_ok", OrgID: "org_1", BillingReason: "subscription_cycle", AmountCents: 19900, Currency: "usd", ChargedAt: now.Add(-5 * 24 * time.Hour)},
		{ChargeID: "ch_boundary_ok", OrgID: "org_1", BillingReason: "subscription_cycle", AmountCents: 19900, Currency: "usd", ChargedAt: now.Add(-14 * 24 * time.Hour)},
		{ChargeID: "ch_expired", OrgID: "org_1", BillingReason: "subscription_cycle", AmountCents: 19900, Currency: "usd", ChargedAt: now.Add(-(14*24*time.Hour + time.Second))},
		{ChargeID: "ch_initial", OrgID: "org_1", BillingReason: "subscription_create", AmountCents: 19900, Currency: "usd", ChargedAt: now.Add(-2 * 24 * time.Hour)},
		{ChargeID: "ch_race", OrgID: "org_1", BillingReason: "subscription_cycle", AmountCents: 29900, Currency: "usd", ChargedAt: now.Add(-1 * time.Hour)},
	}
	for _, c := range charges {
		if err := store.RecordCharge(ctx, c); err != nil {
			t.Fatalf("RecordCharge: %v", err)
		}
	}

	// Cross-tenant attempt rejected.
	if _, err := svc.RequestRenewalRefund(ctx, "org_other", "ch_ok", "want refund", now); !errors.Is(err, ErrChargeNotFound) {
		t.Fatalf("expected ErrChargeNotFound for cross-tenant refund, got %v", err)
	}

	// Non-renewal charge rejected.
	if _, err := svc.RequestRenewalRefund(ctx, "org_1", "ch_initial", "changed mind", now); !errors.Is(err, ErrNotRenewalCharge) {
		t.Fatalf("expected ErrNotRenewalCharge, got %v", err)
	}

	// Expired (>14d) rejected.
	if _, err := svc.RequestRenewalRefund(ctx, "org_1", "ch_expired", "too late", now); !errors.Is(err, ErrRefundWindowExpired) {
		t.Fatalf("expected ErrRefundWindowExpired, got %v", err)
	}

	// Exact 14d boundary succeeds.
	if _, err := svc.RequestRenewalRefund(ctx, "org_1", "ch_boundary_ok", "boundary", now); err != nil {
		t.Fatalf("expected exact 14d boundary refund to succeed, got %v", err)
	}

	// Valid renewal refund succeeds and marks refunded_at.
	receipt, err := svc.RequestRenewalRefund(ctx, "org_1", "ch_ok", "forgot to cancel", now)
	if err != nil {
		t.Fatalf("expected ch_ok refund to succeed, got %v", err)
	}
	if receipt.ChargeID != "ch_ok" || receipt.AmountCents != 19900 {
		t.Fatalf("unexpected receipt: %+v", receipt)
	}
	ch, _ := store.GetCharge(ctx, "ch_ok")
	if ch.RefundedAt == nil || ch.RefundReason != "forgot to cancel" {
		t.Fatalf("expected charge marked refunded, got %+v", ch)
	}

	// Repeat refund fails with ErrAlreadyRefunded.
	if _, err := svc.RequestRenewalRefund(ctx, "org_1", "ch_ok", "again", now); !errors.Is(err, ErrAlreadyRefunded) {
		t.Fatalf("expected ErrAlreadyRefunded, got %v", err)
	}

	// Concurrent race on ch_race: exactly 1 succeeds, 9 get ErrAlreadyRefunded.
	beforeCalls := refunder.calls.Load()
	const goroutines = 10
	var wg sync.WaitGroup
	var succeeded atomic.Int32
	var alreadyRefunded atomic.Int32
	for range goroutines {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, rErr := svc.RequestRenewalRefund(ctx, "org_1", "ch_race", "race test", now)
			switch {
			case rErr == nil:
				succeeded.Add(1)
			case errors.Is(rErr, ErrAlreadyRefunded):
				alreadyRefunded.Add(1)
			default:
				t.Errorf("unexpected concurrent refund error: %v", rErr)
			}
		}()
	}
	wg.Wait()

	if succeeded.Load() != 1 || alreadyRefunded.Load() != goroutines-1 {
		t.Fatalf("expected 1 success and %d already_refunded, got success=%d already=%d", goroutines-1, succeeded.Load(), alreadyRefunded.Load())
	}
	if delta := refunder.calls.Load() - beforeCalls; delta != 1 {
		t.Fatalf("expected StripeRefunder to be called exactly once during race, got %d", delta)
	}
}

func TestHandlersRoutesBodyCapAndSecurityHeaders(t *testing.T) {
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	secret := "whsec_http_secret"
	rootPool, leafKey, x5cDER := generateTestAppleCertChain(t, now)
	store := NewMemoryStore()
	refunder := &recordingRefunder{}

	_ = store.RecordCharge(context.Background(), &BillingCharge{
		ChargeID:      "ch_http_1",
		OrgID:         "org_http",
		BillingReason: "subscription_cycle",
		AmountCents:   14900,
		Currency:      "usd",
		ChargedAt:     now.Add(-24 * time.Hour),
	})

	svc := NewService(ServiceConfig{
		StripeWebhookSecret: secret,
		AppleVerifier:       AppleJWSVerifierConfig{RootCAs: rootPool, ExpectedBundle: "app.usedante.ios"},
		Store:               store,
		Refunder:            refunder,
		Now:                 func() time.Time { return now },
	})

	extractor := func(r *http.Request) (PrincipalInfo, bool) {
		org := r.Header.Get("X-Test-Org")
		if org == "" {
			return PrincipalInfo{}, false
		}
		return PrincipalInfo{
			UserID: "user_1",
			OrgID:  org,
			Role:   r.Header.Get("X-Test-Role"),
		}, true
	}

	router := mux.NewRouter()
	RegisterRoutes(router, svc, extractor)

	// 1. 64 KiB body cap enforced -> 413 with security headers.
	oversized := bytes.Repeat([]byte("a"), MaxBillingBodyBytes+10)
	req := httptest.NewRequest(http.MethodPost, "/v1/billing/webhooks/stripe", bytes.NewReader(oversized))
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	if rec.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >64KiB webhook body, got %d", rec.Code)
	}
	if rec.Header().Get("Cache-Control") != "no-store" || rec.Header().Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("missing security headers: %+v", rec.Header())
	}

	// 2. Stripe webhook bad signature -> 401.
	badStripeReq := httptest.NewRequest(http.MethodPost, "/v1/billing/webhooks/stripe", strings.NewReader(`{"id":"evt_x","type":"charge.refunded"}`))
	badStripeReq.Header.Set("Stripe-Signature", "t=1,v1=0000")
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, badStripeReq)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for bad stripe signature, got %d", rec.Code)
	}

	// 3. Valid Apple StoreKit 2 webhook -> 200.
	txJWS, _ := SignAppleJWS(AppleTransactionInfo{
		TransactionID:         "tx_h1",
		OriginalTransactionID: "orig_h1",
		ProductID:             "app.usedante.pro.monthly",
		BundleID:              "app.usedante.ios",
		AppAccountToken:       "org_http",
		ExpiresDate:           now.Add(30 * 24 * time.Hour).UnixMilli(),
		Environment:           "Production",
	}, leafKey, x5cDER)
	notifJWS, _ := SignAppleJWS(AppleNotificationPayload{
		NotificationType: "SUBSCRIBED",
		NotificationUUID: "uuid-http-1",
		Data: AppleNotificationV2Data{
			BundleID:              "app.usedante.ios",
			Environment:           "Production",
			SignedTransactionInfo: txJWS,
		},
	}, leafKey, x5cDER)
	appleBody, _ := json.Marshal(map[string]string{"signedPayload": notifJWS})
	appleReq := httptest.NewRequest(http.MethodPost, "/v1/billing/webhooks/apple", bytes.NewReader(appleBody))
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, appleReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for valid Apple webhook, got %d: %s", rec.Code, rec.Body.String())
	}

	// 4. GET /v1/billing/status requires auth.
	unauthReq := httptest.NewRequest(http.MethodGet, "/v1/billing/status", nil)
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, unauthReq)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated billing status, got %d", rec.Code)
	}

	authReq := httptest.NewRequest(http.MethodGet, "/v1/billing/status", nil)
	authReq.Header.Set("X-Test-Org", "org_http")
	authReq.Header.Set("X-Test-Role", "owner")
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, authReq)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for authenticated billing status, got %d", rec.Code)
	}

	// 5. POST /v1/billing/refunds: creator forbidden (403), owner succeeds (200), repeat fails (409).
	creatorRefund := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(`{"charge_id":"ch_http_1"}`))
	creatorRefund.Header.Set("X-Test-Org", "org_http")
	creatorRefund.Header.Set("X-Test-Role", "creator")
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, creatorRefund)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for creator role refund, got %d", rec.Code)
	}

	ownerRefund := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(`{"charge_id":"ch_http_1","reason":"annual surprise"}`))
	ownerRefund.Header.Set("X-Test-Org", "org_http")
	ownerRefund.Header.Set("X-Test-Role", "owner")
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, ownerRefund)
	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200 for owner refund, got %d: %s", rec.Code, rec.Body.String())
	}

	dupRefund := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(`{"charge_id":"ch_http_1"}`))
	dupRefund.Header.Set("X-Test-Org", "org_http")
	dupRefund.Header.Set("X-Test-Role", "owner")
	rec = httptest.NewRecorder()
	router.ServeHTTP(rec, dupRefund)
	if rec.Code != http.StatusConflict {
		t.Fatalf("expected 409 for already refunded charge, got %d", rec.Code)
	}
}

func TestHandleRequestRefundAutoSelectLatestEligibleRenewalCharge(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	store := NewMemoryStore()
	refunder := &recordingRefunder{}
	svc := NewService(ServiceConfig{
		Store:    store,
		Refunder: refunder,
		Now:      func() time.Time { return now },
	})

	refundedAt := now.Add(-12 * time.Hour)
	for _, ch := range []*BillingCharge{
		// Ineligible: initial subscription charge (not a renewal).
		{ChargeID: "ch_initial_new", OrgID: "org_auto", BillingReason: "subscription_create", AmountCents: 29900, Currency: "usd", ChargedAt: now.Add(-1 * time.Hour)},
		// Ineligible: renewal older than 14 days.
		{ChargeID: "ch_expired_renew", OrgID: "org_auto", BillingReason: "subscription_cycle", AmountCents: 29900, Currency: "usd", ChargedAt: now.Add(-20 * 24 * time.Hour)},
		// Ineligible: already refunded renewal.
		{ChargeID: "ch_already_refunded", OrgID: "org_auto", BillingReason: "subscription_cycle", AmountCents: 29900, Currency: "usd", ChargedAt: now.Add(-6 * time.Hour), RefundedAt: &refundedAt, RefundReason: "prior"},
		// Eligible older renewal (5 days ago).
		{ChargeID: "ch_renew_older", OrgID: "org_auto", BillingReason: "subscription_cycle", AmountCents: 29900, Currency: "usd", ChargedAt: now.Add(-5 * 24 * time.Hour)},
		// Eligible latest renewal (2 days ago) -> MUST be selected first.
		{ChargeID: "ch_renew_latest", OrgID: "org_auto", BillingReason: "subscription_cycle", AmountCents: 49900, Currency: "usd", ChargedAt: now.Add(-2 * 24 * time.Hour)},
		// Other org's newer renewal -> MUST NEVER be selected.
		{ChargeID: "ch_other_org", OrgID: "org_foreign", BillingReason: "subscription_cycle", AmountCents: 99900, Currency: "usd", ChargedAt: now.Add(-30 * time.Minute)},
	} {
		if err := store.RecordCharge(ctx, ch); err != nil {
			t.Fatalf("RecordCharge %s: %v", ch.ChargeID, err)
		}
	}

	router := mux.NewRouter()
	RegisterRoutes(router, svc, func(r *http.Request) (PrincipalInfo, bool) {
		return PrincipalInfo{UserID: "u_owner", OrgID: "org_auto", Role: "owner"}, true
	})

	// 1. Omitted charge_id auto-selects ch_renew_latest.
	req1 := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(`{"reason":"self_serve_14_day_renewal_refund"}`))
	rec1 := httptest.NewRecorder()
	router.ServeHTTP(rec1, req1)
	if rec1.Code != http.StatusOK {
		t.Fatalf("expected 200 auto-select refund #1, got %d: %s", rec1.Code, rec1.Body.String())
	}
	var receipt1 RefundReceipt
	if err := json.Unmarshal(rec1.Body.Bytes(), &receipt1); err != nil {
		t.Fatalf("decode receipt1: %v", err)
	}
	if receipt1.ChargeID != "ch_renew_latest" || receipt1.AmountCents != 49900 {
		t.Fatalf("expected ch_renew_latest refunded first, got %+v", receipt1)
	}

	// 2. Second omitted charge_id auto-selects remaining eligible renewal ch_renew_older.
	req2 := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(`{}`))
	rec2 := httptest.NewRecorder()
	router.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("expected 200 auto-select refund #2, got %d: %s", rec2.Code, rec2.Body.String())
	}
	var receipt2 RefundReceipt
	if err := json.Unmarshal(rec2.Body.Bytes(), &receipt2); err != nil {
		t.Fatalf("decode receipt2: %v", err)
	}
	if receipt2.ChargeID != "ch_renew_older" {
		t.Fatalf("expected ch_renew_older refunded second, got %+v", receipt2)
	}

	// 3. No eligible renewal charge remaining -> 404 ErrChargeNotFound.
	req3 := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(""))
	rec3 := httptest.NewRecorder()
	router.ServeHTTP(rec3, req3)
	if rec3.Code != http.StatusNotFound {
		t.Fatalf("expected 404 when no eligible renewal charge exists, got %d: %s", rec3.Code, rec3.Body.String())
	}

	// 4. Malformed JSON body still rejected with 400.
	badReq := httptest.NewRequest(http.MethodPost, "/v1/billing/refunds", strings.NewReader(`{not-json`))
	badRec := httptest.NewRecorder()
	router.ServeHTTP(badRec, badReq)
	if badRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for malformed JSON body, got %d", badRec.Code)
	}
}

type failingUpsertStore struct {
	*MemoryStore
	failNextUpsert atomic.Bool
}

func (f *failingUpsertStore) UpsertOrgBilling(ctx context.Context, state *OrgBillingState) error {
	if f.failNextUpsert.CompareAndSwap(true, false) {
		return errors.New("transient postgres timeout")
	}
	return f.MemoryStore.UpsertOrgBilling(ctx, state)
}

func (f *failingUpsertStore) UpdateOrgBilling(ctx context.Context, orgID string, mutate func(current *OrgBillingState) (changed bool, err error)) (*OrgBillingState, error) {
	if f.failNextUpsert.CompareAndSwap(true, false) {
		return nil, errors.New("transient postgres timeout")
	}
	return f.MemoryStore.UpdateOrgBilling(ctx, orgID, mutate)
}

func TestBillingHardeningSandboxX5CIdempotencyPoisoningAndRefundDowngrade(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	rootPool, leafKey, x5cDER := generateTestAppleCertChain(t, now)

	// 1. Sandbox notification MUST be rejected when verifier defaults to Production.
	prodCfg := AppleJWSVerifierConfig{
		RootCAs:            rootPool,
		ExpectedBundle:     "app.usedante.ios",
		ExpectedAppAppleID: 123456789,
	}
	makeAppleNotif := func(uuid, notifType, env, productID string, appID int64, expires, revoked time.Time, chain [][]byte) string {
		var expMs, revMs int64
		if !expires.IsZero() {
			expMs = expires.UnixMilli()
		}
		if !revoked.IsZero() {
			revMs = revoked.UnixMilli()
		}
		txJWS, _ := SignAppleJWS(AppleTransactionInfo{
			TransactionID:         "tx_" + uuid,
			OriginalTransactionID: "orig_" + uuid,
			ProductID:             productID,
			BundleID:              "app.usedante.ios",
			AppAccountToken:       "org_sec",
			ExpiresDate:           expMs,
			RevocationDate:        revMs,
			Environment:           env,
		}, leafKey, chain)
		notifJWS, _ := SignAppleJWS(AppleNotificationPayload{
			NotificationType: notifType,
			NotificationUUID: uuid,
			Data: AppleNotificationV2Data{
				AppAppleID:            appID,
				BundleID:              "app.usedante.ios",
				Environment:           env,
				SignedTransactionInfo: txJWS,
			},
		}, leafKey, chain)
		return notifJWS
	}

	sandboxNotif := makeAppleNotif("u-sbx", "SUBSCRIBED", "Sandbox", "app.usedante.studio.annual", 123456789, now.Add(time.Hour), time.Time{}, x5cDER)
	if _, err := VerifyAppleNotification(sandboxNotif, prodCfg, now); !errors.Is(err, ErrInvalidAppleJWS) {
		t.Fatalf("expected Sandbox payload rejected on Production verifier, got %v", err)
	}

	// Accepted ONLY when ExpectedEnvironment == "Sandbox".
	sbxCfg := prodCfg
	sbxCfg.ExpectedEnvironment = "Sandbox"
	if _, err := VerifyAppleNotification(sandboxNotif, sbxCfg, now); err != nil {
		t.Fatalf("expected Sandbox payload accepted on Sandbox verifier, got %v", err)
	}

	// Mismatched AppAppleID rejected.
	wrongAppNotif := makeAppleNotif("u-appid", "SUBSCRIBED", "Production", "app.usedante.studio.annual", 999999, now.Add(time.Hour), time.Time{}, x5cDER)
	if _, err := VerifyAppleNotification(wrongAppNotif, prodCfg, now); !errors.Is(err, ErrInvalidAppleJWS) {
		t.Fatalf("expected AppAppleID mismatch rejected, got %v", err)
	}

	// 2-cert x5c chain MUST be rejected (strict len == 3).
	twoCertNotif := makeAppleNotif("u-2cert", "SUBSCRIBED", "Production", "app.usedante.studio.annual", 123456789, now.Add(time.Hour), time.Time{}, [][]byte{x5cDER[0], x5cDER[2]})
	if _, err := VerifyAppleNotification(twoCertNotif, prodCfg, now); !errors.Is(err, ErrUntrustedAppleCertChain) {
		t.Fatalf("expected 2-cert x5c rejected, got %v", err)
	}

	// Revoked or expired transaction on SUBSCRIBED / DID_RENEW MUST be rejected.
	store := &failingUpsertStore{MemoryStore: NewMemoryStore()}
	refunder := &recordingRefunder{}
	secret := "whsec_retry_test"
	svc := NewService(ServiceConfig{
		StripeWebhookSecret: secret,
		AppleVerifier:       prodCfg,
		Store:               store,
		Refunder:            refunder,
		Now:                 func() time.Time { return now },
	})

	revokedNotif := makeAppleNotif("u-rev", "SUBSCRIBED", "Production", "app.usedante.studio.annual", 123456789, now.Add(time.Hour), now.Add(-time.Minute), x5cDER)
	if _, err := svc.ProcessAppleNotification(ctx, revokedNotif, now); !errors.Is(err, ErrInvalidWebhookPayload) {
		t.Fatalf("expected revoked SUBSCRIBED rejected, got %v", err)
	}
	expiredSubNotif := makeAppleNotif("u-exp", "DID_RENEW", "Production", "app.usedante.studio.annual", 123456789, now.Add(-time.Minute), time.Time{}, x5cDER)
	if _, err := svc.ProcessAppleNotification(ctx, expiredSubNotif, now); !errors.Is(err, ErrInvalidWebhookPayload) {
		t.Fatalf("expected expired DID_RENEW rejected, got %v", err)
	}
	unknownProdNotif := makeAppleNotif("u-unk", "SUBSCRIBED", "Production", "com.evil.mystery.sku", 123456789, now.Add(time.Hour), time.Time{}, x5cDER)
	if _, err := svc.ProcessAppleNotification(ctx, unknownProdNotif, now); !errors.Is(err, ErrInvalidWebhookPayload) {
		t.Fatalf("expected unknown Apple product ID rejected fail-closed, got %v", err)
	}

	// 2. Webhook idempotency poisoning: transient store error returns 500 AND releases event ID so retry succeeds!
	router := mux.NewRouter()
	RegisterRoutes(router, svc, nil)
	evBytes, _ := json.Marshal(map[string]any{
		"id":   "evt_transient_1",
		"type": "checkout.session.completed",
		"data": map[string]any{
			"object": map[string]any{
				"id":                  "cs_retry",
				"client_reference_id": "org_retry",
				"customer":            "cus_retry",
				"subscription":        "sub_retry",
				"payment_status":      "paid",
				"metadata":            map[string]string{"plan_tier": "creator_pro", "billing_cycle": "annual"},
			},
		},
	})
	sig := SignStripePayload(evBytes, secret, now)

	store.failNextUpsert.Store(true)
	req1 := httptest.NewRequest(http.MethodPost, "/v1/billing/webhooks/stripe", bytes.NewReader(evBytes))
	req1.Header.Set("Stripe-Signature", sig)
	rec1 := httptest.NewRecorder()
	router.ServeHTTP(rec1, req1)
	if rec1.Code != http.StatusInternalServerError {
		t.Fatalf("expected 500 on transient store failure, got %d: %s", rec1.Code, rec1.Body.String())
	}

	// Retry same event ID MUST succeed (not poisoned as duplicate!).
	req2 := httptest.NewRequest(http.MethodPost, "/v1/billing/webhooks/stripe", bytes.NewReader(evBytes))
	req2.Header.Set("Stripe-Signature", sig)
	rec2 := httptest.NewRecorder()
	router.ServeHTTP(rec2, req2)
	if rec2.Code != http.StatusOK {
		t.Fatalf("expected 200 on retry after transient failure, got %d: %s", rec2.Code, rec2.Body.String())
	}
	var retryRes WebhookResult
	_ = json.Unmarshal(rec2.Body.Bytes(), &retryRes)
	if retryRes.Duplicate || !retryRes.Handled {
		t.Fatalf("expected retry to be freshly handled, got %+v", retryRes)
	}
	st, _ := store.GetOrgBilling(ctx, "org_retry")
	if st == nil || st.PlanTier != TierCreatorPro || st.SeatLimit != 3 {
		t.Fatalf("expected creator_pro with 3 seats, got %+v", st)
	}

	// 3. Stripe "paused" and unknown statuses fail closed (never active).
	pausedBytes, _ := json.Marshal(map[string]any{
		"id":   "evt_paused_1",
		"type": "customer.subscription.updated",
		"data": map[string]any{
			"object": map[string]any{
				"id":       "sub_retry",
				"customer": "cus_retry",
				"status":   "paused",
			},
		},
	})
	if _, err := svc.ProcessStripeWebhook(ctx, pausedBytes, SignStripePayload(pausedBytes, secret, now), now); err != nil {
		t.Fatalf("paused webhook: %v", err)
	}
	st, _ = store.GetOrgBilling(ctx, "org_retry")
	if st.PlanTier != TierFree || st.BillingStatus != StatusPaused {
		t.Fatalf("expected paused subscription to fail closed to free/paused, got %+v", st)
	}

	// 4. RequestRenewalRefund passes deterministic idempotency key AND downgrades org to free.
	_ = store.UpsertOrgBilling(ctx, &OrgBillingState{
		OrgID:         "org_ref_down",
		PlanTier:      TierStudio,
		SeatLimit:     10,
		BillingStatus: StatusActive,
		BillingCycle:  CycleAnnual,
	})
	_ = store.RecordCharge(ctx, &BillingCharge{
		ChargeID:      "ch_ref_down",
		OrgID:         "org_ref_down",
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-24 * time.Hour),
	})
	if _, err := svc.RequestRenewalRefund(ctx, "org_ref_down", "ch_ref_down", "cancel", now); err != nil {
		t.Fatalf("RequestRenewalRefund: %v", err)
	}
	refunder.mu.Lock()
	gotKey := refunder.reqs[len(refunder.reqs)-1].IdempotencyKey
	refunder.mu.Unlock()
	if gotKey != "refund:org_ref_down:ch_ref_down" {
		t.Fatalf("expected deterministic refund idempotency key, got %q", gotKey)
	}
	downState, _ := store.GetOrgBilling(ctx, "org_ref_down")
	if downState.PlanTier != TierFree || downState.BillingStatus != StatusRefunded {
		t.Fatalf("expected org downgraded to free/refunded after renewal refund, got %+v", downState)
	}
}

func TestStripeHTTPClientRefundCheckoutPortalAndSecurity(t *testing.T) {
	var mu sync.Mutex
	var gotAuth, gotIdemp, gotPath string
	var gotForm url.Values

	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		raw, _ := io.ReadAll(r.Body)
		vals, _ := url.ParseQuery(string(raw))

		mu.Lock()
		gotAuth = r.Header.Get("Authorization")
		gotIdemp = r.Header.Get("Idempotency-Key")
		gotPath = r.URL.Path
		gotForm = vals
		mu.Unlock()

		switch r.URL.Path {
		case "/v1/refunds":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":       "re_live_1",
				"charge":   vals.Get("charge"),
				"amount":   29900,
				"currency": "usd",
				"created":  1770000000,
			})
		case "/v1/checkout/sessions":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":  "cs_test_123",
				"url": "https://checkout.stripe.com/c/pay/cs_test_123",
			})
		case "/v1/billing_portal/sessions":
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(map[string]any{
				"url": "https://billing.stripe.com/p/session/bps_123",
			})
		case "/redirect":
			http.Redirect(w, r, "https://evil.example/steal", http.StatusFound)
		default:
			http.Error(w, `{"error":{"code":"not_found","message":"unknown path"}}`, http.StatusNotFound)
		}
	}))
	defer ts.Close()

	client, err := NewStripeHTTPClient(StripeHTTPClientConfig{
		SecretKey: "stripe_unit_test_secret",
		BaseURL:   ts.URL,
		PriceIDs: map[PlanTier]string{
			TierCreatorPro: "price_creator_pro_1",
			TierStudio:     "price_studio_1",
			TierEnterprise: "price_enterprise_1",
		},
		AnnualPriceIDs: map[PlanTier]string{
			TierStudio: "price_studio_annual_1",
		},
		HTTPClient: ts.Client(),
	})
	if err != nil {
		t.Fatalf("NewStripeHTTPClient: %v", err)
	}

	// 1. CreateRefund with charge ID + Idempotency-Key.
	receipt, err := client.CreateRefund(context.Background(), RefundRequest{
		OrgID:          "org_1",
		ChargeID:       "ch_abc123",
		AmountCents:    29900,
		Currency:       "usd",
		Reason:         "self_serve_14d_renewal_refund",
		IdempotencyKey: "refund:org_1:ch_abc123",
	})
	if err != nil {
		t.Fatalf("CreateRefund charge: %v", err)
	}
	if receipt.RefundID != "re_live_1" || receipt.AmountCents != 29900 || receipt.ChargeID != "ch_abc123" {
		t.Fatalf("unexpected refund receipt: %+v", receipt)
	}
	mu.Lock()
	if gotAuth != "Bearer stripe_unit_test_secret" || gotIdemp != "refund:org_1:ch_abc123" || gotPath != "/v1/refunds" || gotForm.Get("charge") != "ch_abc123" {
		mu.Unlock()
		t.Fatalf("unexpected refund HTTP request: auth=%q idemp=%q path=%q form=%v", gotAuth, gotIdemp, gotPath, gotForm)
	}
	mu.Unlock()

	// 2. CreateRefund routes payment_intent prefix correctly.
	if _, err := client.CreateRefund(context.Background(), RefundRequest{
		OrgID:       "org_1",
		ChargeID:    "pi_intent999",
		AmountCents: 19900,
	}); err != nil {
		t.Fatalf("CreateRefund payment_intent: %v", err)
	}
	mu.Lock()
	if gotForm.Get("payment_intent") != "pi_intent999" || gotForm.Get("charge") != "" {
		mu.Unlock()
		t.Fatalf("expected payment_intent parameter for pi_ prefix, got form=%v", gotForm)
	}
	mu.Unlock()

	// 3. CreateCheckoutSession sets mode=subscription, allowlisted price, org metadata.
	cs, err := client.CreateCheckoutSession(context.Background(), CheckoutSessionRequest{
		OrgID:          "org_studio",
		PlanTier:       TierStudio,
		BillingCycle:   CycleAnnual,
		CustomerEmail:  "owner@studio.example",
		SuccessURL:     "https://creators.usedante.app/settings/billing?checkout=success",
		CancelURL:      "https://creators.usedante.app/settings/billing?checkout=canceled",
		IdempotencyKey: "checkout:org_studio:1",
	})
	if err != nil {
		t.Fatalf("CreateCheckoutSession: %v", err)
	}
	if cs.SessionID != "cs_test_123" || cs.URL != "https://checkout.stripe.com/c/pay/cs_test_123" {
		t.Fatalf("unexpected checkout response: %+v", cs)
	}
	mu.Lock()
	if gotPath != "/v1/checkout/sessions" ||
		gotForm.Get("mode") != "subscription" ||
		gotForm.Get("client_reference_id") != "org_studio" ||
		gotForm.Get("metadata[org_id]") != "org_studio" ||
		gotForm.Get("metadata[plan_tier]") != "studio" ||
		gotForm.Get("line_items[0][price]") != "price_studio_annual_1" {
		mu.Unlock()
		t.Fatalf("unexpected checkout form: %v", gotForm)
	}
	mu.Unlock()

	// 4. Reject non-HTTPS success_url and disallow unconfigured/free tier.
	if _, err := client.CreateCheckoutSession(context.Background(), CheckoutSessionRequest{
		OrgID:      "org_studio",
		PlanTier:   TierStudio,
		SuccessURL: "http://insecure.example/ok",
		CancelURL:  "https://creators.usedante.app/cancel",
	}); !errors.Is(err, ErrInvalidReturnURL) {
		t.Fatalf("expected ErrInvalidReturnURL for http:// success_url, got %v", err)
	}
	if _, err := client.CreateCheckoutSession(context.Background(), CheckoutSessionRequest{
		OrgID:      "org_studio",
		PlanTier:   TierFree,
		SuccessURL: "https://creators.usedante.app/ok",
		CancelURL:  "https://creators.usedante.app/cancel",
	}); !errors.Is(err, ErrInvalidPlanTier) {
		t.Fatalf("expected ErrInvalidPlanTier for free tier, got %v", err)
	}

	// 5. CreatePortalSession works and rejects non-HTTPS return_url.
	ps, err := client.CreatePortalSession(context.Background(), PortalSessionRequest{
		OrgID:            "org_studio",
		StripeCustomerID: "cus_studio_1",
		ReturnURL:        "https://creators.usedante.app/settings/billing",
	})
	if err != nil {
		t.Fatalf("CreatePortalSession: %v", err)
	}
	if ps.URL != "https://billing.stripe.com/p/session/bps_123" {
		t.Fatalf("unexpected portal URL: %+v", ps)
	}
	if _, err := client.CreatePortalSession(context.Background(), PortalSessionRequest{
		OrgID:            "org_studio",
		StripeCustomerID: "cus_studio_1",
		ReturnURL:        "javascript:alert(1)",
	}); !errors.Is(err, ErrInvalidReturnURL) {
		t.Fatalf("expected ErrInvalidReturnURL for javascript: URL, got %v", err)
	}

	// 6. Redirects are strictly blocked on outbound Stripe client.
	if err := client.postForm(context.Background(), "/redirect", url.Values{}, "", nil); err == nil || !strings.Contains(err.Error(), "redirect") {
		t.Fatalf("expected redirect to be blocked, got %v", err)
	}
}

func TestResendRenewalNotifier(t *testing.T) {
	var mu sync.Mutex
	var gotAuth string
	var gotPayload map[string]any

	ts := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/emails" || r.Method != http.MethodPost {
			http.Error(w, "not found", http.StatusNotFound)
			return
		}
		var payload map[string]any
		_ = json.NewDecoder(r.Body).Decode(&payload)
		mu.Lock()
		gotAuth = r.Header.Get("Authorization")
		gotPayload = payload
		mu.Unlock()
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write([]byte(`{"id":"email_123"}`))
	}))
	defer ts.Close()

	notifier, err := NewResendRenewalNotifier(ResendRenewalNotifierConfig{
		APIKey:     "resend_unit_test_key",
		From:       DefaultBillingEmailFrom,
		BaseURL:    ts.URL,
		AppOrigin:  "https://creators.usedante.app",
		HTTPClient: ts.Client(),
	})
	if err != nil {
		t.Fatalf("NewResendRenewalNotifier: %v", err)
	}

	notice := RenewalNotice{
		OrgID:            `org_<script>alert(1)</script>`,
		BillingEmail:     "creator@example.com",
		PlanTier:         TierStudio,
		CurrentPeriodEnd: time.Date(2026, 12, 20, 0, 0, 0, 0, time.UTC),
		SentAt:           time.Date(2026, 12, 13, 0, 0, 0, 0, time.UTC),
	}
	if err := notifier.SendAnnualRenewalReminder(context.Background(), notice); err != nil {
		t.Fatalf("SendAnnualRenewalReminder: %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if gotAuth != "Bearer resend_unit_test_key" {
		t.Fatalf("unexpected Resend auth header: %q", gotAuth)
	}
	htmlBody, _ := gotPayload["html"].(string)
	if strings.Contains(htmlBody, "<script>") {
		t.Fatalf("HTML email body must escape org ID, got: %s", htmlBody)
	}
	if !strings.Contains(htmlBody, "action=cancel") || !strings.Contains(htmlBody, "action=refund") {
		t.Fatalf("expected 1-click cancel and 14-day refund links in HTML email, got: %s", htmlBody)
	}

	// Missing billing email fails cleanly.
	if err := notifier.SendAnnualRenewalReminder(context.Background(), RenewalNotice{OrgID: "org_no_email"}); err == nil {
		t.Fatal("expected error when billing_email is empty")
	}
}

func TestOnPlanChangeAndCheckoutPortalHTTPHandlers(t *testing.T) {
	stripeTS := httptest.NewTLSServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		switch r.URL.Path {
		case "/v1/checkout/sessions":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":  "cs_http_1",
				"url": "https://checkout.stripe.com/c/pay/cs_http_1",
			})
		case "/v1/billing_portal/sessions":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"url": "https://billing.stripe.com/p/session/bps_http_1",
			})
		case "/v1/refunds":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"id":       "re_http_1",
				"amount":   29900,
				"currency": "usd",
				"created":  1770000000,
			})
		default:
			http.Error(w, "unknown", http.StatusNotFound)
		}
	}))
	defer stripeTS.Close()

	stripeClient, err := NewStripeHTTPClient(StripeHTTPClientConfig{
		SecretKey: "stripe_unit_test_secret",
		BaseURL:   stripeTS.URL,
		PriceIDs: map[PlanTier]string{
			TierCreatorPro: "price_pro",
			TierStudio:     "price_studio",
			TierEnterprise: "price_ent",
		},
		AnnualPriceIDs: map[PlanTier]string{
			TierCreatorPro: "price_pro_annual",
			TierStudio:     "price_studio_annual",
			TierEnterprise: "price_ent_annual",
		},
		HTTPClient: stripeTS.Client(),
	})
	if err != nil {
		t.Fatalf("NewStripeHTTPClient: %v", err)
	}

	type planChangeEvent struct {
		orgID string
		tier  string
		seats int
	}
	var pcMu sync.Mutex
	var changes []planChangeEvent

	now := time.Date(2026, 7, 1, 10, 0, 0, 0, time.UTC)
	store := NewMemoryStore()
	secret := "whsec_on_plan_change"
	svc := NewService(ServiceConfig{
		StripeWebhookSecret: secret,
		Store:               store,
		Refunder:            stripeClient,
		CheckoutCreator:     stripeClient,
		PortalCreator:       stripeClient,
		ReturnURL:           "https://creators.usedante.app/settings/billing",
		Now:                 func() time.Time { return now },
		OnPlanChange: func(_ context.Context, orgID, planTier string, seatLimit int) error {
			pcMu.Lock()
			changes = append(changes, planChangeEvent{orgID: orgID, tier: planTier, seats: seatLimit})
			pcMu.Unlock()
			return nil
		},
	})

	router := mux.NewRouter()
	RegisterRoutes(router, svc, func(r *http.Request) (PrincipalInfo, bool) {
		role := r.Header.Get("X-Test-Role")
		orgID := r.Header.Get("X-Test-Org")
		if role == "" || orgID == "" {
			return PrincipalInfo{}, false
		}
		return PrincipalInfo{UserID: "u-1", OrgID: orgID, Role: role, Email: "admin@dante.example"}, true
	})

	// 1. Creator role gets 403 on POST /v1/billing/checkout and POST /v1/billing/portal.
	for _, path := range []string{"/v1/billing/checkout", "/v1/billing/portal"} {
		req := httptest.NewRequest(http.MethodPost, path, strings.NewReader(`{"plan_tier":"studio"}`))
		req.Header.Set("X-Test-Org", "org_http_1")
		req.Header.Set("X-Test-Role", "creator")
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, req)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("expected 403 for creator on %s, got %d", path, rec.Code)
		}
	}

	// 2. Admin role succeeds on POST /v1/billing/checkout.
	reqCheckout := httptest.NewRequest(http.MethodPost, "/v1/billing/checkout", strings.NewReader(`{"plan_tier":"studio","billing_cycle":"annual"}`))
	reqCheckout.Header.Set("X-Test-Org", "org_http_1")
	reqCheckout.Header.Set("X-Test-Role", "admin")
	recCheckout := httptest.NewRecorder()
	router.ServeHTTP(recCheckout, reqCheckout)
	if recCheckout.Code != http.StatusOK {
		t.Fatalf("expected 200 on checkout, got %d: %s", recCheckout.Code, recCheckout.Body.String())
	}
	var csResp CheckoutSessionResponse
	if err := json.Unmarshal(recCheckout.Body.Bytes(), &csResp); err != nil {
		t.Fatalf("decode checkout response: %v", err)
	}
	if csResp.SessionID != "cs_http_1" || csResp.URL != "https://checkout.stripe.com/c/pay/cs_http_1" {
		t.Fatalf("unexpected checkout response: %+v", csResp)
	}

	// 3. Portal returns 404 before customer exists.
	reqPortalMissing := httptest.NewRequest(http.MethodPost, "/v1/billing/portal", nil)
	reqPortalMissing.Header.Set("X-Test-Org", "org_http_1")
	reqPortalMissing.Header.Set("X-Test-Role", "admin")
	recPortalMissing := httptest.NewRecorder()
	router.ServeHTTP(recPortalMissing, reqPortalMissing)
	if recPortalMissing.Code != http.StatusNotFound {
		t.Fatalf("expected 404 on portal before Stripe customer exists, got %d", recPortalMissing.Code)
	}

	// 4. Stripe checkout.session.completed webhook fires OnPlanChange AND populates StripeCustomerID.
	whPayload := []byte(`{"id":"evt_co_1","type":"checkout.session.completed","data":{"object":{"id":"cs_http_1","client_reference_id":"org_http_1","customer":"cus_http_1","subscription":"sub_http_1","customer_email":"admin@dante.example","payment_status":"paid","metadata":{"plan_tier":"studio","billing_cycle":"annual"}}}}`)
	sig := SignStripePayload(whPayload, secret, now)
	reqWH := httptest.NewRequest(http.MethodPost, "/v1/billing/webhooks/stripe", bytes.NewReader(whPayload))
	reqWH.Header.Set("Stripe-Signature", sig)
	recWH := httptest.NewRecorder()
	router.ServeHTTP(recWH, reqWH)
	if recWH.Code != http.StatusOK {
		t.Fatalf("expected 200 on stripe webhook, got %d: %s", recWH.Code, recWH.Body.String())
	}

	// 5. Portal now succeeds for admin.
	reqPortalOK := httptest.NewRequest(http.MethodPost, "/v1/billing/portal", nil)
	reqPortalOK.Header.Set("X-Test-Org", "org_http_1")
	reqPortalOK.Header.Set("X-Test-Role", "admin")
	recPortalOK := httptest.NewRecorder()
	router.ServeHTTP(recPortalOK, reqPortalOK)
	if recPortalOK.Code != http.StatusOK {
		t.Fatalf("expected 200 on portal after checkout, got %d: %s", recPortalOK.Code, recPortalOK.Body.String())
	}
	var psResp PortalSessionResponse
	if err := json.Unmarshal(recPortalOK.Body.Bytes(), &psResp); err != nil {
		t.Fatalf("decode portal response: %v", err)
	}
	if psResp.URL != "https://billing.stripe.com/p/session/bps_http_1" {
		t.Fatalf("unexpected portal response: %+v", psResp)
	}

	// 6. Renewal charge + self-serve refund fires OnPlanChange downgrade back to free/1.
	_ = store.RecordCharge(context.Background(), &BillingCharge{
		ChargeID:      "ch_http_renew",
		OrgID:         "org_http_1",
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-24 * time.Hour),
	})
	if _, err := svc.RequestRenewalRefund(context.Background(), "org_http_1", "ch_http_renew", "cancel", now); err != nil {
		t.Fatalf("RequestRenewalRefund: %v", err)
	}

	pcMu.Lock()
	defer pcMu.Unlock()
	if len(changes) != 2 {
		t.Fatalf("expected 2 OnPlanChange events, got %+v", changes)
	}
	if changes[0] != (planChangeEvent{orgID: "org_http_1", tier: "studio", seats: 10}) {
		t.Fatalf("unexpected first plan change: %+v", changes[0])
	}
	if changes[1] != (planChangeEvent{orgID: "org_http_1", tier: "free", seats: 1}) {
		t.Fatalf("unexpected second plan change (downgrade): %+v", changes[1])
	}
}

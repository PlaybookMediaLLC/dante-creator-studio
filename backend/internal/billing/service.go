// SPDX-License-Identifier: Apache-2.0

package billing

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/url"
	"strings"
	"sync"
	"time"
)

// PlanTier enumerates Dante workspace subscription tiers.
type PlanTier string

const (
	// TierFree is the baseline free workspace tier (and Zero-Hostage downgrade target).
	TierFree PlanTier = "free"
	// TierLocalPro is the local-only pro tier.
	TierLocalPro PlanTier = "local_pro"
	// TierCreatorPro is the canonical Creator Pro tier.
	TierCreatorPro PlanTier = "creator_pro"
	// TierPro is a legacy alias for Creator Pro.
	TierPro PlanTier = "pro"
	// TierStudio is the multi-seat Studio tier.
	TierStudio PlanTier = "studio"
	// TierEnterprise is the Enterprise NDA tier.
	TierEnterprise PlanTier = "enterprise"
)

// BillingStatus describes the lifecycle status of an organization's subscription.
type BillingStatus string

const (
	// StatusActive indicates an active subscription.
	StatusActive BillingStatus = "active"
	// StatusTrialing indicates an active trial period.
	StatusTrialing BillingStatus = "trialing"
	// StatusPastDue indicates a failed payment pending retry.
	StatusPastDue BillingStatus = "past_due"
	// StatusPaused indicates a paused subscription (non-active).
	StatusPaused BillingStatus = "paused"
	// StatusCanceled indicates a canceled or expired subscription.
	StatusCanceled BillingStatus = "canceled"
	// StatusRefunded indicates a refunded subscription.
	StatusRefunded BillingStatus = "refunded"
)

// BillingCycle describes the recurring billing cadence.
type BillingCycle string

const (
	// CycleNone indicates no recurring subscription.
	CycleNone BillingCycle = "none"
	// CycleMonthly indicates monthly billing.
	CycleMonthly BillingCycle = "monthly"
	// CycleAnnual indicates annual billing (subject to 7-day renewal notices).
	CycleAnnual BillingCycle = "annual"
)

// BillingProvider identifies the active subscription payment provider.
type BillingProvider string

const (
	// ProviderNone indicates no active external subscription provider.
	ProviderNone BillingProvider = ""
	// ProviderStripe indicates a Stripe-managed web subscription.
	ProviderStripe BillingProvider = "stripe"
	// ProviderApple indicates an Apple App Store StoreKit 2 subscription.
	ProviderApple BillingProvider = "apple"
)

const (
	// AnnualRenewalReminderWindow is the mandatory 7-day pre-renewal reminder window.
	AnnualRenewalReminderWindow = 7 * 24 * time.Hour
	// RenewalRefundWindow is the self-serve 14-day renewal refund window.
	RenewalRefundWindow = 14 * 24 * time.Hour
)

var (
	// ErrOrgNotFound indicates no billing record exists for the organization.
	ErrOrgNotFound = errors.New("organization billing state not found")
	// ErrChargeNotFound indicates the charge does not exist or does not belong to the requesting org.
	ErrChargeNotFound = errors.New("billing charge not found")
	// ErrNotRenewalCharge indicates the charge is not an automatic renewal (`subscription_cycle`).
	ErrNotRenewalCharge = errors.New("self-serve refund is only eligible for automatic renewal charges")
	// ErrRefundWindowExpired indicates the charge is older than the 14-day self-serve refund window.
	ErrRefundWindowExpired = errors.New("14-day self-serve renewal refund window has expired")
	// ErrAlreadyRefunded indicates the charge was already refunded.
	ErrAlreadyRefunded = errors.New("billing charge has already been refunded")
	// ErrRefunderNotConfigured indicates no StripeRefunder implementation is attached.
	ErrRefunderNotConfigured = errors.New("stripe refunder is not configured")
	// ErrNotifierNotConfigured indicates no Notifier implementation is attached.
	ErrNotifierNotConfigured = errors.New("renewal notifier is not configured")
	// ErrInvalidWebhookPayload indicates a malformed or semantically invalid Stripe/Apple webhook payload.
	ErrInvalidWebhookPayload = errors.New("invalid webhook payload")
)

// OrgBillingState tracks unified Stripe and Apple StoreKit 2 billing state for an organization.
type OrgBillingState struct {
	OrgID                 string          `json:"org_id"`
	PlanTier              PlanTier        `json:"plan_tier"`
	SeatLimit             int             `json:"seat_limit"`
	Provider              BillingProvider `json:"provider,omitempty"`
	StripeCustomerID      string          `json:"stripe_customer_id,omitempty"`
	StripeSubscriptionID  string          `json:"stripe_subscription_id,omitempty"`
	AppleOriginalTxID     string          `json:"apple_original_tx_id,omitempty"`
	BillingStatus         BillingStatus   `json:"billing_status"`
	BillingCycle          BillingCycle    `json:"billing_cycle"`
	BillingEmail          string          `json:"billing_email,omitempty"`
	CancelAtPeriodEnd     bool            `json:"cancel_at_period_end"`
	CurrentPeriodEnd      *time.Time      `json:"current_period_end,omitempty"`
	RenewalReminderSentAt *time.Time      `json:"renewal_reminder_sent_at,omitempty"`
	UpdatedAt             time.Time       `json:"updated_at"`
}

// BillingCharge records a settled invoice charge for self-serve 14-day renewal refunds.
type BillingCharge struct {
	ChargeID      string     `json:"charge_id"`
	OrgID         string     `json:"org_id"`
	BillingReason string     `json:"billing_reason"`
	AmountCents   int64      `json:"amount_cents"`
	Currency      string     `json:"currency"`
	ChargedAt     time.Time  `json:"charged_at"`
	RefundedAt    *time.Time `json:"refunded_at,omitempty"`
	RefundID      string     `json:"refund_id,omitempty"`
	RefundReason  string     `json:"refund_reason,omitempty"`
}

// WebhookEventRecord represents an idempotency record in stripe_webhook_events.
type WebhookEventRecord struct {
	EventID     string    `json:"event_id"`
	EventType   string    `json:"event_type"`
	OrgID       string    `json:"org_id,omitempty"`
	ProcessedAt time.Time `json:"processed_at"`
}

// WebhookResult summarizes the outcome of processing a Stripe or Apple webhook.
type WebhookResult struct {
	EventID   string `json:"event_id"`
	EventType string `json:"event_type"`
	OrgID     string `json:"org_id,omitempty"`
	Duplicate bool   `json:"duplicate"`
	Handled   bool   `json:"handled"`
}

// RenewalNotice carries the details delivered to an org 7 days before an annual renewal.
type RenewalNotice struct {
	OrgID            string
	BillingEmail     string
	PlanTier         PlanTier
	CurrentPeriodEnd time.Time
	SentAt           time.Time
}

// Notifier delivers anti-dark-pattern 7-day annual renewal notices.
type Notifier interface {
	SendAnnualRenewalReminder(ctx context.Context, notice RenewalNotice) error
}

// RefundRequest is passed to StripeRefunder when executing a self-serve 14-day renewal refund.
type RefundRequest struct {
	OrgID          string
	ChargeID       string
	AmountCents    int64
	Currency       string
	Reason         string
	IdempotencyKey string
}

// RefundReceipt captures the refund provider's confirmation.
type RefundReceipt struct {
	RefundID    string    `json:"refund_id"`
	ChargeID    string    `json:"charge_id"`
	OrgID       string    `json:"org_id"`
	AmountCents int64     `json:"amount_cents"`
	Currency    string    `json:"currency"`
	Reason      string    `json:"reason"`
	RefundedAt  time.Time `json:"refunded_at"`
}

// StripeRefunder abstracts executing a refund against Stripe's API.
type StripeRefunder interface {
	CreateRefund(ctx context.Context, req RefundRequest) (*RefundReceipt, error)
}

// Store defines the persistence contract for billing state, webhook idempotency, and charges.
type Store interface {
	RecordWebhookEventIfNew(ctx context.Context, rec WebhookEventRecord) (bool, error)
	DeleteWebhookEvent(ctx context.Context, provider, eventID string) error
	GetOrgBilling(ctx context.Context, orgID string) (*OrgBillingState, error)
	FindOrgByStripeCustomer(ctx context.Context, customerID string) (*OrgBillingState, error)
	FindOrgByStripeSubscription(ctx context.Context, subscriptionID string) (*OrgBillingState, error)
	FindOrgByAppleOriginalTx(ctx context.Context, originalTxID string) (*OrgBillingState, error)
	UpsertOrgBilling(ctx context.Context, state *OrgBillingState) error
	UpdateOrgBilling(ctx context.Context, orgID string, mutate func(current *OrgBillingState) (changed bool, err error)) (*OrgBillingState, error)
	RecordCharge(ctx context.Context, charge *BillingCharge) error
	GetCharge(ctx context.Context, chargeID string) (*BillingCharge, error)
	ListChargesByOrg(ctx context.Context, orgID string) ([]BillingCharge, error)
	MarkChargeRefunded(ctx context.Context, chargeID string, refundedAt time.Time, reason string) error
	MarkChargeRefundedWithID(ctx context.Context, chargeID, refundID string, refundedAt time.Time, reason string) error
	ListAnnualOrgsDueForRenewalReminder(ctx context.Context, now time.Time, window time.Duration) ([]OrgBillingState, error)
	MarkRenewalReminderSent(ctx context.Context, orgID string, sentAt time.Time) error
}

// SeatLimitForTier returns the canonical included seat limit for a plan tier.
func SeatLimitForTier(tier PlanTier) int {
	switch tier {
	case TierFree, TierLocalPro:
		return 1
	case TierCreatorPro, TierPro:
		return 3
	case TierStudio:
		return 10
	case TierEnterprise:
		return 50
	default:
		return 1
	}
}

// ServiceConfig configures the billing Service.
type ServiceConfig struct {
	StripeWebhookSecret  string
	StripeTolerance      time.Duration
	AppleVerifier        AppleJWSVerifierConfig
	Store                Store
	Notifier             Notifier
	Refunder             StripeRefunder
	CheckoutCreator      CheckoutCreator
	PortalCreator        PortalCreator
	SubscriptionCanceler SubscriptionCanceler
	ReturnURL            string
	OnPlanChange         func(ctx context.Context, orgID, planTier string, seatLimit int) error
	Now                  func() time.Time
}

type keyedLockEntry struct {
	mu   sync.Mutex
	refs int
}

type keyedMutex struct {
	mu      sync.Mutex
	entries map[string]*keyedLockEntry
}

func newKeyedMutex() *keyedMutex {
	return &keyedMutex{entries: make(map[string]*keyedLockEntry)}
}

func (k *keyedMutex) Lock(key string) func() {
	k.mu.Lock()
	entry, ok := k.entries[key]
	if !ok {
		entry = &keyedLockEntry{}
		k.entries[key] = entry
	}
	entry.refs++
	k.mu.Unlock()

	entry.mu.Lock()
	return func() {
		entry.mu.Unlock()
		k.mu.Lock()
		entry.refs--
		if entry.refs == 0 {
			delete(k.entries, key)
		}
		k.mu.Unlock()
	}
}

// Service coordinates Stripe webhooks, StoreKit 2 notifications, 7-day renewal notices, and 14-day refunds.
type Service struct {
	stripeSecret         string
	stripeTolerance      time.Duration
	appleVerifier        AppleJWSVerifierConfig
	store                Store
	notifier             Notifier
	refunder             StripeRefunder
	checkoutCreator      CheckoutCreator
	portalCreator        PortalCreator
	subscriptionCanceler SubscriptionCanceler
	returnURL            string
	onPlanChange         func(ctx context.Context, orgID, planTier string, seatLimit int) error
	nowFn                func() time.Time
	chargeLocks          *keyedMutex
	orgLocks             *keyedMutex
}

// NewService constructs a Service with safe defaults.
func NewService(cfg ServiceConfig) *Service {
	tol := cfg.StripeTolerance
	if tol <= 0 {
		tol = DefaultStripeTolerance
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = func() time.Time { return time.Now().UTC() }
	}
	store := cfg.Store
	if store == nil {
		store = NewMemoryStore()
	}
	returnURL := strings.TrimSpace(cfg.ReturnURL)
	if returnURL == "" {
		returnURL = DefaultBillingAppOrigin + "/app/billing"
	}
	return &Service{
		stripeSecret:         cfg.StripeWebhookSecret,
		stripeTolerance:      tol,
		appleVerifier:        cfg.AppleVerifier,
		store:                store,
		notifier:             cfg.Notifier,
		refunder:             cfg.Refunder,
		checkoutCreator:      cfg.CheckoutCreator,
		portalCreator:        cfg.PortalCreator,
		subscriptionCanceler: cfg.SubscriptionCanceler,
		returnURL:            returnURL,
		onPlanChange:         cfg.OnPlanChange,
		nowFn:                nowFn,
		chargeLocks:          newKeyedMutex(),
		orgLocks:             newKeyedMutex(),
	}
}

// Store returns the backing billing store.
func (s *Service) Store() Store {
	return s.store
}

// ProcessStripeWebhook verifies the Stripe-Signature header, deduplicates the event ID,
// and applies the corresponding subscription or charge transition.
func (s *Service) ProcessStripeWebhook(ctx context.Context, rawBody []byte, sigHeader string, now time.Time) (*WebhookResult, error) {
	if now.IsZero() {
		now = s.nowFn()
	}
	if err := VerifyStripeSignatureAt(rawBody, sigHeader, s.stripeSecret, now, s.stripeTolerance); err != nil {
		return nil, err
	}

	var event StripeEvent
	if err := json.Unmarshal(rawBody, &event); err != nil {
		return nil, fmt.Errorf("%w: invalid stripe event json: %w", ErrInvalidWebhookPayload, err)
	}
	if strings.TrimSpace(event.ID) == "" || strings.TrimSpace(event.Type) == "" {
		return nil, fmt.Errorf("%w: stripe event missing id or type", ErrInvalidWebhookPayload)
	}

	inserted, err := s.store.RecordWebhookEventIfNew(ctx, WebhookEventRecord{
		EventID:     event.ID,
		EventType:   event.Type,
		ProcessedAt: now.UTC(),
	})
	if err != nil {
		return nil, err
	}
	if !inserted {
		return &WebhookResult{
			EventID:   event.ID,
			EventType: event.Type,
			Duplicate: true,
			Handled:   false,
		}, nil
	}

	releaseEvent := func() {
		rCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = s.store.DeleteWebhookEvent(rCtx, "stripe", event.ID)
	}

	res := &WebhookResult{
		EventID:   event.ID,
		EventType: event.Type,
		Handled:   true,
	}

	switch event.Type {
	case "checkout.session.completed":
		orgID, err := s.handleCheckoutCompleted(ctx, event.Data.Object, now)
		if err != nil {
			releaseEvent()
			return nil, err
		}
		res.OrgID = orgID
	case "customer.subscription.updated":
		orgID, err := s.handleSubscriptionUpdated(ctx, event.Data.Object, now)
		if err != nil {
			releaseEvent()
			return nil, err
		}
		res.OrgID = orgID
	case "customer.subscription.deleted":
		orgID, err := s.handleSubscriptionDeleted(ctx, event.Data.Object, now)
		if err != nil {
			releaseEvent()
			return nil, err
		}
		res.OrgID = orgID
	case "invoice.payment_succeeded":
		orgID, err := s.handleInvoicePaymentSucceeded(ctx, event.Data.Object, now)
		if err != nil {
			releaseEvent()
			return nil, err
		}
		res.OrgID = orgID
	case "charge.refunded":
		orgID, err := s.handleChargeRefunded(ctx, event.Data.Object, now)
		if err != nil {
			releaseEvent()
			return nil, err
		}
		res.OrgID = orgID
	default:
		res.Handled = false
	}

	return res, nil
}

// ProcessAppleNotification verifies a StoreKit 2 App Store Server Notification v2 signedPayload,
// deduplicates by notificationUUID, and keeps org entitlements unified with Stripe.
func (s *Service) ProcessAppleNotification(ctx context.Context, signedPayload string, now time.Time) (*WebhookResult, error) {
	if now.IsZero() {
		now = s.nowFn()
	}

	verified, err := VerifyAppleNotification(signedPayload, s.appleVerifier, now)
	if err != nil {
		return nil, err
	}

	notif := verified.Notification
	tx := verified.Transaction
	eventID := "apple:" + notif.NotificationUUID

	inserted, err := s.store.RecordWebhookEventIfNew(ctx, WebhookEventRecord{
		EventID:     eventID,
		EventType:   notif.NotificationType,
		OrgID:       tx.AppAccountToken,
		ProcessedAt: now.UTC(),
	})
	if err != nil {
		return nil, err
	}
	if !inserted {
		return &WebhookResult{
			EventID:   eventID,
			EventType: notif.NotificationType,
			OrgID:     tx.AppAccountToken,
			Duplicate: true,
			Handled:   false,
		}, nil
	}

	releaseEvent := func() {
		rCtx, cancel := context.WithTimeout(context.WithoutCancel(ctx), 5*time.Second)
		defer cancel()
		_ = s.store.DeleteWebhookEvent(rCtx, "apple", eventID)
	}

	resolved, err := s.resolveOrgForAppleTx(ctx, tx, now)
	if err != nil {
		releaseEvent()
		return nil, err
	}

	tier, cycle, err := parseAppleProductID(tx.ProductID)
	if err != nil {
		releaseEvent()
		return nil, err
	}
	var periodEnd *time.Time
	if tx.ExpiresDate > 0 {
		t := time.UnixMilli(tx.ExpiresDate).UTC()
		periodEnd = &t
	}

	hasActiveStripe := func(st *OrgBillingState) bool {
		if st == nil {
			return false
		}
		isStripe := st.Provider == ProviderStripe || (st.Provider == ProviderNone && strings.TrimSpace(st.StripeSubscriptionID) != "")
		return isStripe && (st.BillingStatus == StatusActive || st.BillingStatus == StatusTrialing)
	}

	notifType := strings.ToUpper(strings.TrimSpace(notif.NotificationType))
	if notifType == "SUBSCRIBED" || notifType == "DID_RENEW" {
		if tx.RevocationDate > 0 {
			releaseEvent()
			return nil, fmt.Errorf("%w: revoked Apple transaction cannot activate subscription", ErrInvalidWebhookPayload)
		}
		if tx.ExpiresDate > 0 && time.UnixMilli(tx.ExpiresDate).UTC().Before(now.UTC()) {
			releaseEvent()
			return nil, fmt.Errorf("%w: expired Apple transaction cannot activate subscription", ErrInvalidWebhookPayload)
		}
	}

	unlockOrg := s.orgLocks.Lock(resolved.OrgID)
	defer unlockOrg()

	handled := false
	updatedState, err := s.store.UpdateOrgBilling(ctx, resolved.OrgID, func(state *OrgBillingState) (bool, error) {
		switch notifType {
		case "SUBSCRIBED", "DID_RENEW":
			state.PlanTier = tier
			state.SeatLimit = SeatLimitForTier(tier)
			state.Provider = ProviderApple
			state.AppleOriginalTxID = tx.OriginalTransactionID
			state.BillingStatus = StatusActive
			state.BillingCycle = cycle
			state.CancelAtPeriodEnd = false
			state.CurrentPeriodEnd = periodEnd
			state.RenewalReminderSentAt = nil
			state.UpdatedAt = now.UTC()
			handled = true
			return true, nil
		case "EXPIRED":
			if hasActiveStripe(state) {
				handled = false
				return false, nil
			}
			applyZeroHostageDowngrade(state, StatusCanceled)
			state.UpdatedAt = now.UTC()
			handled = true
			return true, nil
		case "REFUND":
			if hasActiveStripe(state) {
				handled = false
				return false, nil
			}
			applyZeroHostageDowngrade(state, StatusRefunded)
			state.UpdatedAt = now.UTC()
			handled = true
			return true, nil
		default:
			handled = false
			return false, nil
		}
	})
	if err != nil {
		releaseEvent()
		return nil, err
	}
	if handled {
		if err := s.notifyPlanChange(ctx, updatedState); err != nil {
			releaseEvent()
			return nil, err
		}
	}

	return &WebhookResult{
		EventID:   eventID,
		EventType: notif.NotificationType,
		OrgID:     resolved.OrgID,
		Handled:   handled,
	}, nil
}

// SweepUpcomingRenewals finds active annual organizations renewing within 7 days that have not yet
// received a renewal notice, invokes Notifier, and marks RenewalReminderSentAt on success.
func (s *Service) SweepUpcomingRenewals(ctx context.Context, now time.Time) (int, error) {
	if s.notifier == nil {
		return 0, ErrNotifierNotConfigured
	}
	if now.IsZero() {
		now = s.nowFn()
	}
	now = now.UTC()

	candidates, err := s.store.ListAnnualOrgsDueForRenewalReminder(ctx, now, AnnualRenewalReminderWindow)
	if err != nil {
		return 0, err
	}

	sent := 0
	var errs []error
	for _, org := range candidates {
		if org.CurrentPeriodEnd == nil || org.RenewalReminderSentAt != nil || org.CancelAtPeriodEnd {
			continue
		}
		notice := RenewalNotice{
			OrgID:            org.OrgID,
			BillingEmail:     org.BillingEmail,
			PlanTier:         org.PlanTier,
			CurrentPeriodEnd: org.CurrentPeriodEnd.UTC(),
			SentAt:           now,
		}
		if err := s.notifier.SendAnnualRenewalReminder(ctx, notice); err != nil {
			errs = append(errs, fmt.Errorf("notify org %s: %w", org.OrgID, err))
			continue
		}
		if err := s.store.MarkRenewalReminderSent(ctx, org.OrgID, now); err != nil {
			errs = append(errs, fmt.Errorf("mark reminder sent for org %s: %w", org.OrgID, err))
			continue
		}
		sent++
	}

	return sent, errors.Join(errs...)
}

// RequestRenewalRefund enforces Dante's self-serve 14-day renewal refund policy:
// strictly requires billing_reason == "subscription_cycle", charge age <= 14 days,
// and refunded_at == nil, executes StripeRefunder, and marks the charge refunded.
// If chargeID is empty, it automatically selects the most recent eligible unrefunded
// renewal charge within the 14-day window for orgID (returning ErrChargeNotFound if none exists).
func (s *Service) RequestRenewalRefund(ctx context.Context, orgID, chargeID, reason string, now time.Time) (*RefundReceipt, error) {
	if s.refunder == nil {
		return nil, ErrRefunderNotConfigured
	}
	if now.IsZero() {
		now = s.nowFn()
	}
	now = now.UTC()
	orgID = strings.TrimSpace(orgID)
	chargeID = strings.TrimSpace(chargeID)
	reason = strings.TrimSpace(reason)
	if reason == "" {
		reason = "self_serve_14d_renewal_refund"
	}

	if chargeID == "" {
		resolvedID, err := s.findLatestEligibleRenewalChargeID(ctx, orgID, now)
		if err != nil {
			return nil, err
		}
		chargeID = resolvedID
	}

	unlockCharge := s.chargeLocks.Lock(chargeID)
	defer unlockCharge()

	charge, err := s.store.GetCharge(ctx, chargeID)
	if err != nil {
		return nil, err
	}
	if charge == nil || charge.OrgID != orgID {
		return nil, ErrChargeNotFound
	}
	if charge.BillingReason != "subscription_cycle" {
		return nil, ErrNotRenewalCharge
	}
	if charge.RefundedAt != nil {
		return nil, ErrAlreadyRefunded
	}
	age := now.Sub(charge.ChargedAt.UTC())
	if age < 0 || age > RenewalRefundWindow {
		return nil, ErrRefundWindowExpired
	}

	receipt, err := s.refunder.CreateRefund(ctx, RefundRequest{
		OrgID:          orgID,
		ChargeID:       charge.ChargeID,
		AmountCents:    charge.AmountCents,
		Currency:       charge.Currency,
		Reason:         reason,
		IdempotencyKey: fmt.Sprintf("refund:%s:%s", orgID, charge.ChargeID),
	})
	if err != nil {
		return nil, err
	}
	if receipt == nil {
		receipt = &RefundReceipt{
			ChargeID:    charge.ChargeID,
			OrgID:       orgID,
			AmountCents: charge.AmountCents,
			Currency:    charge.Currency,
			Reason:      reason,
			RefundedAt:  now,
		}
	}
	if receipt.RefundedAt.IsZero() {
		receipt.RefundedAt = now
	}

	// Once Stripe accepts the refund, decouple local persistence and Zero-Hostage downgrade
	// from the caller's request context so client disconnects cannot leave DB state diverged.
	ctxPersist, cancelPersist := context.WithTimeout(context.WithoutCancel(ctx), 15*time.Second)
	defer cancelPersist()

	refundID := strings.TrimSpace(receipt.RefundID)
	if markErr := s.store.MarkChargeRefundedWithID(ctxPersist, charge.ChargeID, refundID, receipt.RefundedAt, reason); markErr != nil {
		if errors.Is(markErr, ErrAlreadyRefunded) && refundID != "" {
			existing, getErr := s.store.GetCharge(ctxPersist, charge.ChargeID)
			if getErr != nil {
				return nil, getErr
			}
			// If a concurrent charge.refunded webhook already stamped the exact same Stripe
			// refund ID, ensure the org downgrade ran and return an idempotent success receipt.
			if existing != nil && existing.RefundID != "" && existing.RefundID == refundID {
				if err := s.downgradeOrgOnRefund(ctxPersist, orgID, now); err != nil {
					return nil, err
				}
				return receipt, nil
			}
		}
		return nil, markErr
	}

	// Downgrade organization back to free tier on full renewal refund (Zero-Hostage).
	if err := s.downgradeOrgOnRefund(ctxPersist, orgID, now); err != nil {
		return nil, err
	}

	return receipt, nil
}

func (s *Service) downgradeOrgOnRefund(ctx context.Context, orgID string, now time.Time) error {
	unlockOrg := s.orgLocks.Lock(orgID)
	defer unlockOrg()

	existing, err := s.store.GetOrgBilling(ctx, orgID)
	if err != nil {
		return err
	}
	if existing == nil {
		return nil
	}

	updated, err := s.store.UpdateOrgBilling(ctx, orgID, func(state *OrgBillingState) (bool, error) {
		if state.PlanTier == TierFree &&
			state.SeatLimit == SeatLimitForTier(TierFree) &&
			state.BillingStatus == StatusRefunded &&
			state.BillingCycle == CycleNone &&
			!state.CancelAtPeriodEnd &&
			state.RenewalReminderSentAt == nil {
			return false, nil
		}
		applyZeroHostageDowngrade(state, StatusRefunded)
		state.UpdatedAt = now.UTC()
		return true, nil
	})
	if err != nil {
		return err
	}
	return s.notifyPlanChange(ctx, updated)
}

func (s *Service) findLatestEligibleRenewalChargeID(ctx context.Context, orgID string, now time.Time) (string, error) {
	if orgID == "" {
		return "", ErrChargeNotFound
	}
	charges, err := s.store.ListChargesByOrg(ctx, orgID)
	if err != nil {
		return "", err
	}
	var best *BillingCharge
	for i := range charges {
		ch := &charges[i]
		if ch.OrgID != orgID || ch.BillingReason != "subscription_cycle" || ch.RefundedAt != nil {
			continue
		}
		age := now.Sub(ch.ChargedAt.UTC())
		if age < 0 || age > RenewalRefundWindow {
			continue
		}
		if best == nil ||
			ch.ChargedAt.UTC().After(best.ChargedAt.UTC()) ||
			(ch.ChargedAt.UTC().Equal(best.ChargedAt.UTC()) && ch.ChargeID > best.ChargeID) {
			best = ch
		}
	}
	if best == nil || strings.TrimSpace(best.ChargeID) == "" {
		return "", ErrChargeNotFound
	}
	return best.ChargeID, nil
}

// CancelSubscription schedules an organization's active Stripe subscription to cancel at the end
// of its current billing period (1-click anti-dark-pattern cancel, idempotent).
func (s *Service) CancelSubscription(ctx context.Context, orgID string) (*OrgBillingState, error) {
	orgID = strings.TrimSpace(orgID)
	if orgID == "" {
		return nil, ErrOrgNotFound
	}

	state, err := s.store.GetOrgBilling(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if state == nil || strings.TrimSpace(state.StripeSubscriptionID) == "" {
		return nil, ErrNoActiveSubscription
	}
	if state.BillingStatus == StatusCanceled || state.BillingStatus == StatusRefunded || state.CancelAtPeriodEnd {
		return state, nil
	}
	if s.subscriptionCanceler == nil {
		return nil, ErrCancelNotConfigured
	}

	subID := state.StripeSubscriptionID
	resp, err := s.subscriptionCanceler.CancelSubscription(ctx, subID)
	if err != nil {
		return nil, err
	}

	unlockOrg := s.orgLocks.Lock(orgID)
	defer unlockOrg()

	updated, err := s.store.UpdateOrgBilling(ctx, orgID, func(cur *OrgBillingState) (bool, error) {
		// Re-verify inside the locked transaction so a concurrent subscription.deleted or
		// charge.refunded downgrade is NEVER resurrected back to active/cancel_at_period_end.
		if cur.BillingStatus != StatusActive || cur.StripeSubscriptionID != subID {
			return false, nil
		}
		cur.CancelAtPeriodEnd = true
		if resp != nil && resp.CurrentPeriodEnd != nil {
			t := resp.CurrentPeriodEnd.UTC()
			cur.CurrentPeriodEnd = &t
		}
		cur.UpdatedAt = s.nowFn().UTC()
		return true, nil
	})
	if err != nil {
		return nil, err
	}
	return updated, nil
}

// CreateCheckoutSession creates a hosted Stripe Checkout subscription session for orgID.
func (s *Service) CreateCheckoutSession(
	ctx context.Context,
	orgID, email string,
	tier PlanTier,
	cycle BillingCycle,
) (*CheckoutSessionResponse, error) {
	if s.checkoutCreator == nil {
		return nil, ErrCheckoutNotConfigured
	}
	orgID = strings.TrimSpace(orgID)
	if orgID == "" {
		return nil, ErrOrgNotFound
	}
	normTier := normalizeCheckoutTier(tier)
	if normTier == "" {
		return nil, ErrInvalidPlanTier
	}
	if cycle == "" || cycle == CycleNone {
		cycle = CycleMonthly
	}
	if cycle != CycleMonthly && cycle != CycleAnnual {
		return nil, ErrInvalidPlanTier
	}

	var customerID string
	if existing, err := s.store.GetOrgBilling(ctx, orgID); err != nil {
		return nil, err
	} else if existing != nil {
		customerID = strings.TrimSpace(existing.StripeCustomerID)
		if strings.TrimSpace(email) == "" {
			email = existing.BillingEmail
		}
	}

	successURL, err := appendQueryParam(s.returnURL, "checkout", "success")
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidReturnURL, err)
	}
	cancelURL, err := appendQueryParam(s.returnURL, "checkout", "canceled")
	if err != nil {
		return nil, fmt.Errorf("%w: %v", ErrInvalidReturnURL, err)
	}

	return s.checkoutCreator.CreateCheckoutSession(ctx, CheckoutSessionRequest{
		OrgID:            orgID,
		PlanTier:         normTier,
		BillingCycle:     cycle,
		StripeCustomerID: customerID,
		CustomerEmail:    strings.TrimSpace(email),
		SuccessURL:       successURL,
		CancelURL:        cancelURL,
	})
}

// CreatePortalSession creates a hosted Stripe Billing Portal session for an existing Stripe customer.
func (s *Service) CreatePortalSession(ctx context.Context, orgID string) (*PortalSessionResponse, error) {
	if s.portalCreator == nil {
		return nil, ErrPortalNotConfigured
	}
	orgID = strings.TrimSpace(orgID)
	if orgID == "" {
		return nil, ErrOrgNotFound
	}
	state, err := s.store.GetOrgBilling(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if state == nil || strings.TrimSpace(state.StripeCustomerID) == "" {
		return nil, ErrNoStripeCustomer
	}
	return s.portalCreator.CreatePortalSession(ctx, PortalSessionRequest{
		OrgID:            orgID,
		StripeCustomerID: strings.TrimSpace(state.StripeCustomerID),
		ReturnURL:        s.returnURL,
	})
}

func (s *Service) notifyPlanChange(ctx context.Context, state *OrgBillingState) error {
	if s.onPlanChange == nil || state == nil {
		return nil
	}
	return s.onPlanChange(ctx, state.OrgID, string(state.PlanTier), state.SeatLimit)
}

func appendQueryParam(rawURL, key, val string) (string, error) {
	if err := validateHTTPSURL(rawURL); err != nil {
		return "", err
	}
	u, err := url.Parse(strings.TrimSpace(rawURL))
	if err != nil {
		return "", err
	}
	q := u.Query()
	q.Set(key, val)
	u.RawQuery = q.Encode()
	return u.String(), nil
}

func (s *Service) handleCheckoutCompleted(ctx context.Context, raw json.RawMessage, now time.Time) (string, error) {
	var sess StripeCheckoutSession
	if err := json.Unmarshal(raw, &sess); err != nil {
		return "", fmt.Errorf("%w: decode checkout.session.completed: %w", ErrInvalidWebhookPayload, err)
	}

	orgID := strings.TrimSpace(sess.ClientReferenceID)
	if orgID == "" {
		orgID = strings.TrimSpace(sess.Metadata["org_id"])
	}
	if orgID == "" {
		return "", fmt.Errorf("%w: checkout.session.completed missing org_id", ErrInvalidWebhookPayload)
	}

	paymentStatus := strings.ToLower(strings.TrimSpace(sess.PaymentStatus))
	isPaid := paymentStatus == "paid" || paymentStatus == "no_payment_required"

	unlockOrg := s.orgLocks.Lock(orgID)
	defer unlockOrg()

	updatedState, err := s.store.UpdateOrgBilling(ctx, orgID, func(state *OrgBillingState) (bool, error) {
		if !isPaid {
			// Async/unpaid checkout sessions must not activate paid tiers before payment settles.
			if sess.Customer != "" && state.StripeCustomerID == "" {
				state.StripeCustomerID = sess.Customer
				if sess.CustomerEmail != "" && state.BillingEmail == "" {
					state.BillingEmail = sess.CustomerEmail
				}
				state.UpdatedAt = now.UTC()
				return true, nil
			}
			return false, nil
		}

		tier := parsePlanTier(sess.Metadata["plan_tier"])
		if tier == "" {
			tier = TierCreatorPro
		}
		cycle := parseBillingCycle(sess.Metadata["billing_cycle"])
		if cycle == "" {
			cycle = CycleMonthly
		}

		state.PlanTier = tier
		state.SeatLimit = SeatLimitForTier(tier)
		state.Provider = ProviderStripe
		if sess.Customer != "" {
			state.StripeCustomerID = sess.Customer
		}
		if sess.Subscription != "" {
			state.StripeSubscriptionID = sess.Subscription
		}
		if sess.CustomerEmail != "" {
			state.BillingEmail = sess.CustomerEmail
		}
		state.BillingStatus = StatusActive
		state.BillingCycle = cycle
		state.CancelAtPeriodEnd = false
		state.RenewalReminderSentAt = nil
		state.UpdatedAt = now.UTC()
		return true, nil
	})
	if err != nil {
		return "", err
	}
	if isPaid {
		if err := s.notifyPlanChange(ctx, updatedState); err != nil {
			return "", err
		}
	}
	return orgID, nil
}

func (s *Service) handleSubscriptionUpdated(ctx context.Context, raw json.RawMessage, now time.Time) (string, error) {
	var sub StripeSubscription
	if err := json.Unmarshal(raw, &sub); err != nil {
		return "", fmt.Errorf("%w: decode customer.subscription.updated: %w", ErrInvalidWebhookPayload, err)
	}

	resolved, err := s.resolveOrgForStripe(ctx, sub.Metadata["org_id"], sub.Customer, sub.ID, now)
	if err != nil {
		return "", err
	}

	status := parseStripeStatus(sub.Status)

	unlockOrg := s.orgLocks.Lock(resolved.OrgID)
	defer unlockOrg()

	var mutated bool
	updatedState, err := s.store.UpdateOrgBilling(ctx, resolved.OrgID, func(state *OrgBillingState) (bool, error) {
		// Guard against stale webhooks for a superseded Stripe subscription ID clobbering or
		// downgrading the organization's newer active subscription.
		if state.StripeSubscriptionID != "" && sub.ID != "" && state.StripeSubscriptionID != sub.ID {
			if status == StatusCanceled || status == StatusPaused || state.BillingStatus == StatusActive || state.BillingStatus == StatusTrialing {
				return false, nil
			}
		}

		if sub.Customer != "" {
			state.StripeCustomerID = sub.Customer
		}
		if sub.ID != "" {
			state.StripeSubscriptionID = sub.ID
		}

		if status == StatusCanceled || status == StatusPaused {
			applyZeroHostageDowngrade(state, status)
		} else {
			tier := parsePlanTier(sub.Metadata["plan_tier"])
			if tier == "" && len(sub.Items.Data) > 0 {
				tier = parsePlanTier(sub.Items.Data[0].Price.LookupKey)
			}
			if tier != "" {
				state.PlanTier = tier
				state.SeatLimit = SeatLimitForTier(tier)
			}

			cycle := parseBillingCycle(sub.Metadata["billing_cycle"])
			if cycle == "" && len(sub.Items.Data) > 0 {
				cycle = parseBillingCycle(sub.Items.Data[0].Price.Recurring.Interval)
			}
			if cycle != "" {
				state.BillingCycle = cycle
			}
			state.Provider = ProviderStripe
			state.BillingStatus = status
			state.CancelAtPeriodEnd = sub.CancelAtPeriodEnd
			if sub.CurrentPeriodEnd > 0 {
				newEnd := time.Unix(sub.CurrentPeriodEnd, 0).UTC()
				if state.CurrentPeriodEnd == nil || newEnd.After(*state.CurrentPeriodEnd) {
					state.RenewalReminderSentAt = nil
				}
				state.CurrentPeriodEnd = &newEnd
			}
		}

		state.UpdatedAt = now.UTC()
		mutated = true
		return true, nil
	})
	if err != nil {
		return "", err
	}
	if mutated {
		if err := s.notifyPlanChange(ctx, updatedState); err != nil {
			return "", err
		}
	}
	return resolved.OrgID, nil
}

func (s *Service) handleSubscriptionDeleted(ctx context.Context, raw json.RawMessage, now time.Time) (string, error) {
	var sub StripeSubscription
	if err := json.Unmarshal(raw, &sub); err != nil {
		return "", fmt.Errorf("%w: decode customer.subscription.deleted: %w", ErrInvalidWebhookPayload, err)
	}

	resolved, err := s.resolveOrgForStripe(ctx, sub.Metadata["org_id"], sub.Customer, sub.ID, now)
	if err != nil {
		return "", err
	}

	unlockOrg := s.orgLocks.Lock(resolved.OrgID)
	defer unlockOrg()

	var mutated bool
	updatedState, err := s.store.UpdateOrgBilling(ctx, resolved.OrgID, func(state *OrgBillingState) (bool, error) {
		// Never downgrade an organization when a stale deletion event arrives for a superseded subscription.
		if state.StripeSubscriptionID != "" && sub.ID != "" && state.StripeSubscriptionID != sub.ID {
			return false, nil
		}

		// Zero-Hostage downgrade: always preserve org/scripts/exports and cleanly drop to free tier.
		applyZeroHostageDowngrade(state, StatusCanceled)
		state.StripeSubscriptionID = ""
		state.UpdatedAt = now.UTC()
		mutated = true
		return true, nil
	})
	if err != nil {
		return "", err
	}
	if mutated {
		if err := s.notifyPlanChange(ctx, updatedState); err != nil {
			return "", err
		}
	}
	return resolved.OrgID, nil
}

func (s *Service) handleInvoicePaymentSucceeded(ctx context.Context, raw json.RawMessage, now time.Time) (string, error) {
	var inv StripeInvoice
	if err := json.Unmarshal(raw, &inv); err != nil {
		return "", fmt.Errorf("%w: decode invoice.payment_succeeded: %w", ErrInvalidWebhookPayload, err)
	}

	resolved, err := s.resolveOrgForStripe(ctx, inv.Metadata["org_id"], inv.Customer, inv.Subscription, now)
	if err != nil {
		return "", err
	}

	chargeID := strings.TrimSpace(inv.Charge)
	if chargeID == "" {
		chargeID = strings.TrimSpace(inv.PaymentIntent)
	}
	if chargeID == "" {
		chargeID = strings.TrimSpace(inv.ID)
	}
	if chargeID == "" {
		return "", fmt.Errorf("%w: invoice.payment_succeeded missing charge/invoice identifier", ErrInvalidWebhookPayload)
	}

	chargedAt := now.UTC()
	if inv.Created > 0 {
		chargedAt = time.Unix(inv.Created, 0).UTC()
	}
	currency := strings.ToLower(strings.TrimSpace(inv.Currency))
	if currency == "" {
		currency = "usd"
	}

	unlockOrg := s.orgLocks.Lock(resolved.OrgID)
	defer unlockOrg()

	if err := s.store.RecordCharge(ctx, &BillingCharge{
		ChargeID:      chargeID,
		OrgID:         resolved.OrgID,
		BillingReason: strings.TrimSpace(inv.BillingReason),
		AmountCents:   inv.AmountPaid,
		Currency:      currency,
		ChargedAt:     chargedAt,
	}); err != nil {
		return "", err
	}

	periodEndUnix := inv.PeriodEnd
	if len(inv.Lines.Data) > 0 && inv.Lines.Data[0].Period.End > periodEndUnix {
		periodEndUnix = inv.Lines.Data[0].Period.End
	}

	if _, err := s.store.UpdateOrgBilling(ctx, resolved.OrgID, func(state *OrgBillingState) (bool, error) {
		// Out-of-order invoice events for an older/different subscription must record the charge
		// (for 14-day refund eligibility) without clobbering the active subscription tier or period end.
		if inv.Subscription != "" && state.StripeSubscriptionID != "" && state.StripeSubscriptionID != inv.Subscription {
			return false, nil
		}

		stateChanged := false
		if periodEndUnix > 0 {
			newEnd := time.Unix(periodEndUnix, 0).UTC()
			if state.CurrentPeriodEnd == nil || newEnd.After(*state.CurrentPeriodEnd) {
				state.RenewalReminderSentAt = nil
				state.CurrentPeriodEnd = &newEnd
				stateChanged = true
			}
		}
		if inv.CustomerEmail != "" && state.BillingEmail == "" {
			state.BillingEmail = inv.CustomerEmail
			stateChanged = true
		}
		if inv.Customer != "" && state.StripeCustomerID == "" {
			state.StripeCustomerID = inv.Customer
			stateChanged = true
		}
		if inv.Subscription != "" && state.StripeSubscriptionID == "" {
			state.StripeSubscriptionID = inv.Subscription
			stateChanged = true
		}
		if stateChanged {
			state.UpdatedAt = now.UTC()
		}
		return stateChanged, nil
	}); err != nil {
		return "", err
	}

	return resolved.OrgID, nil
}

func (s *Service) handleChargeRefunded(ctx context.Context, raw json.RawMessage, now time.Time) (string, error) {
	var ch StripeCharge
	if err := json.Unmarshal(raw, &ch); err != nil {
		return "", fmt.Errorf("%w: decode charge.refunded: %w", ErrInvalidWebhookPayload, err)
	}
	if strings.TrimSpace(ch.ID) == "" {
		return "", fmt.Errorf("%w: charge.refunded missing charge id", ErrInvalidWebhookPayload)
	}

	existing, err := s.store.GetCharge(ctx, ch.ID)
	if err != nil {
		return "", err
	}

	var refundID string
	if len(ch.Refunds.Data) > 0 {
		refundID = strings.TrimSpace(ch.Refunds.Data[0].ID)
	}
	if refundID == "" {
		refundID = strings.TrimSpace(ch.Metadata["refund_id"])
	}

	orgID := strings.TrimSpace(ch.Metadata["org_id"])
	if existing != nil {
		orgID = existing.OrgID
		reason := strings.TrimSpace(ch.Metadata["refund_reason"])
		if reason == "" {
			reason = "stripe_webhook_refunded"
		}
		if existing.RefundedAt == nil {
			if err := s.store.MarkChargeRefundedWithID(ctx, ch.ID, refundID, now.UTC(), reason); err != nil && !errors.Is(err, ErrAlreadyRefunded) {
				return "", err
			}
		}
	}

	isFullRefund := ch.Refunded || (existing != nil && existing.AmountCents > 0 && ch.AmountRefunded >= existing.AmountCents)
	if isFullRefund {
		var resolved *OrgBillingState
		if orgID != "" {
			resolved, err = s.store.GetOrgBilling(ctx, orgID)
			if err != nil {
				return "", err
			}
		}
		if resolved == nil && strings.TrimSpace(ch.Customer) != "" {
			resolved, err = s.store.FindOrgByStripeCustomer(ctx, ch.Customer)
			if err != nil {
				return "", err
			}
		}
		if resolved != nil {
			orgID = resolved.OrgID
			unlockOrg := s.orgLocks.Lock(orgID)
			defer unlockOrg()

			updatedState, err := s.store.UpdateOrgBilling(ctx, orgID, func(state *OrgBillingState) (bool, error) {
				applyZeroHostageDowngrade(state, StatusRefunded)
				state.UpdatedAt = now.UTC()
				return true, nil
			})
			if err != nil {
				return "", err
			}
			if err := s.notifyPlanChange(ctx, updatedState); err != nil {
				return "", err
			}
		}
	}

	return orgID, nil
}

func (s *Service) resolveOrgForStripe(ctx context.Context, metaOrgID, customerID, subscriptionID string, now time.Time) (*OrgBillingState, error) {
	if subscriptionID != "" {
		if state, err := s.store.FindOrgByStripeSubscription(ctx, subscriptionID); err != nil {
			return nil, err
		} else if state != nil {
			return state, nil
		}
	}
	if customerID != "" {
		if state, err := s.store.FindOrgByStripeCustomer(ctx, customerID); err != nil {
			return nil, err
		} else if state != nil {
			return state, nil
		}
	}
	metaOrgID = strings.TrimSpace(metaOrgID)
	if metaOrgID == "" {
		return nil, ErrOrgNotFound
	}
	return s.getOrInitOrg(ctx, metaOrgID, now)
}

func (s *Service) resolveOrgForAppleTx(ctx context.Context, tx AppleTransactionInfo, now time.Time) (*OrgBillingState, error) {
	if tx.OriginalTransactionID != "" {
		if state, err := s.store.FindOrgByAppleOriginalTx(ctx, tx.OriginalTransactionID); err != nil {
			return nil, err
		} else if state != nil {
			return state, nil
		}
	}
	orgID := strings.TrimSpace(tx.AppAccountToken)
	if orgID == "" {
		return nil, ErrOrgNotFound
	}
	return s.getOrInitOrg(ctx, orgID, now)
}

func (s *Service) getOrInitOrg(ctx context.Context, orgID string, now time.Time) (*OrgBillingState, error) {
	state, err := s.store.GetOrgBilling(ctx, orgID)
	if err != nil {
		return nil, err
	}
	if state != nil {
		return state, nil
	}
	return &OrgBillingState{
		OrgID:         orgID,
		PlanTier:      TierFree,
		SeatLimit:     SeatLimitForTier(TierFree),
		BillingStatus: StatusActive,
		BillingCycle:  CycleNone,
		UpdatedAt:     now.UTC(),
	}, nil
}

func applyZeroHostageDowngrade(state *OrgBillingState, status BillingStatus) {
	state.PlanTier = TierFree
	state.SeatLimit = SeatLimitForTier(TierFree)
	state.BillingStatus = status
	state.BillingCycle = CycleNone
	state.CancelAtPeriodEnd = false
	state.RenewalReminderSentAt = nil
}

func parsePlanTier(raw string) PlanTier {
	lower := strings.ToLower(strings.TrimSpace(raw))
	switch {
	case lower == string(TierEnterprise) || strings.Contains(lower, "enterprise"):
		return TierEnterprise
	case lower == string(TierStudio) || strings.Contains(lower, "studio"):
		return TierStudio
	case lower == string(TierLocalPro) || strings.Contains(lower, "local_pro") || strings.Contains(lower, "local-pro"):
		return TierLocalPro
	case lower == string(TierCreatorPro) || lower == string(TierPro) || strings.Contains(lower, "creator_pro") || strings.Contains(lower, "creator-pro") || strings.Contains(lower, "pro"):
		return TierCreatorPro
	case lower == string(TierFree) || strings.Contains(lower, "free"):
		return TierFree
	default:
		return ""
	}
}

func parseBillingCycle(raw string) BillingCycle {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "year", "yearly", "annual":
		return CycleAnnual
	case "month", "monthly":
		return CycleMonthly
	case "none":
		return CycleNone
	default:
		return ""
	}
}

func parseStripeStatus(raw string) BillingStatus {
	switch strings.ToLower(strings.TrimSpace(raw)) {
	case "active":
		return StatusActive
	case "trialing":
		return StatusTrialing
	case "past_due", "incomplete", "incomplete_expired":
		return StatusPastDue
	case "paused":
		return StatusPaused
	case "canceled", "unpaid":
		return StatusCanceled
	default:
		// Fail closed on unrecognized Stripe statuses (never grant active access).
		return StatusCanceled
	}
}

func parseAppleProductID(productID string) (PlanTier, BillingCycle, error) {
	lower := strings.ToLower(strings.TrimSpace(productID))
	tier := parsePlanTier(lower)
	if tier == "" {
		return "", "", fmt.Errorf("%w: unknown Apple productId %q", ErrInvalidWebhookPayload, productID)
	}
	cycle := CycleMonthly
	if strings.Contains(lower, "annual") || strings.Contains(lower, "year") {
		cycle = CycleAnnual
	}
	return tier, cycle, nil
}

// MemoryStore is a thread-safe in-memory Store implementation for unit tests and local development.
type MemoryStore struct {
	mu      sync.RWMutex
	orgs    map[string]*OrgBillingState
	events  map[string]WebhookEventRecord
	charges map[string]*BillingCharge
}

// NewMemoryStore initializes an empty thread-safe MemoryStore.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		orgs:    make(map[string]*OrgBillingState),
		events:  make(map[string]WebhookEventRecord),
		charges: make(map[string]*BillingCharge),
	}
}

// RecordWebhookEventIfNew atomically inserts a webhook event record if its ID has not been seen before.
func (m *MemoryStore) RecordWebhookEventIfNew(_ context.Context, rec WebhookEventRecord) (bool, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, exists := m.events[rec.EventID]; exists {
		return false, nil
	}
	m.events[rec.EventID] = rec
	return true, nil
}

// DeleteWebhookEvent removes a previously recorded webhook event ID so failed deliveries can be retried.
func (m *MemoryStore) DeleteWebhookEvent(_ context.Context, provider, eventID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	key := eventID
	if provider == "apple" && !strings.HasPrefix(key, "apple:") {
		key = "apple:" + key
	}
	delete(m.events, key)
	return nil
}

// GetOrgBilling returns a defensive copy of the organization's billing state, or nil if absent.
func (m *MemoryStore) GetOrgBilling(_ context.Context, orgID string) (*OrgBillingState, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	state, ok := m.orgs[orgID]
	if !ok {
		return nil, nil
	}
	return cloneOrgBillingState(state), nil
}

// FindOrgByStripeCustomer looks up an organization by Stripe customer ID.
func (m *MemoryStore) FindOrgByStripeCustomer(_ context.Context, customerID string) (*OrgBillingState, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	for _, state := range m.orgs {
		if state.StripeCustomerID == customerID {
			return cloneOrgBillingState(state), nil
		}
	}
	return nil, nil
}

// FindOrgByStripeSubscription looks up an organization by Stripe subscription ID.
func (m *MemoryStore) FindOrgByStripeSubscription(_ context.Context, subscriptionID string) (*OrgBillingState, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	for _, state := range m.orgs {
		if state.StripeSubscriptionID == subscriptionID {
			return cloneOrgBillingState(state), nil
		}
	}
	return nil, nil
}

// FindOrgByAppleOriginalTx looks up an organization by Apple StoreKit 2 originalTransactionId.
func (m *MemoryStore) FindOrgByAppleOriginalTx(_ context.Context, originalTxID string) (*OrgBillingState, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	for _, state := range m.orgs {
		if state.AppleOriginalTxID == originalTxID {
			return cloneOrgBillingState(state), nil
		}
	}
	return nil, nil
}

// UpsertOrgBilling stores a defensive copy of the organization's billing state.
func (m *MemoryStore) UpsertOrgBilling(_ context.Context, state *OrgBillingState) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	m.orgs[state.OrgID] = cloneOrgBillingState(state)
	return nil
}

// UpdateOrgBilling executes mutate atomically against the latest stored OrgBillingState for orgID.
func (m *MemoryStore) UpdateOrgBilling(_ context.Context, orgID string, mutate func(current *OrgBillingState) (changed bool, err error)) (*OrgBillingState, error) {
	orgID = strings.TrimSpace(orgID)
	if orgID == "" {
		return nil, ErrOrgNotFound
	}
	if mutate == nil {
		return nil, errors.New("billing mutate callback is required")
	}

	m.mu.Lock()
	defer m.mu.Unlock()

	existing, ok := m.orgs[orgID]
	var working *OrgBillingState
	if ok {
		working = cloneOrgBillingState(existing)
	} else {
		working = &OrgBillingState{
			OrgID:         orgID,
			PlanTier:      TierFree,
			SeatLimit:     SeatLimitForTier(TierFree),
			BillingStatus: StatusActive,
			BillingCycle:  CycleNone,
			UpdatedAt:     time.Now().UTC(),
		}
	}

	changed, err := mutate(working)
	if err != nil {
		return nil, err
	}
	if !changed {
		if ok {
			return cloneOrgBillingState(existing), nil
		}
		return cloneOrgBillingState(working), nil
	}

	working.OrgID = orgID
	m.orgs[orgID] = cloneOrgBillingState(working)
	return cloneOrgBillingState(working), nil
}

// RecordCharge persists a settled billing charge, rejecting cross-org hijacks and
// preserving any existing refund metadata.
func (m *MemoryStore) RecordCharge(_ context.Context, charge *BillingCharge) error {
	if charge == nil {
		return ErrChargeNotFound
	}
	m.mu.Lock()
	defer m.mu.Unlock()

	cp := cloneBillingCharge(charge)
	if existing, ok := m.charges[charge.ChargeID]; ok {
		if existing.OrgID != charge.OrgID {
			return fmt.Errorf("%w: charge belongs to a different organization", ErrChargeNotFound)
		}
		if existing.RefundedAt != nil {
			t := *existing.RefundedAt
			cp.RefundedAt = &t
			cp.RefundID = existing.RefundID
			cp.RefundReason = existing.RefundReason
		}
	}
	m.charges[charge.ChargeID] = cp
	return nil
}

// GetCharge returns a defensive copy of a charge by ID, or nil if absent.
func (m *MemoryStore) GetCharge(_ context.Context, chargeID string) (*BillingCharge, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	ch, ok := m.charges[chargeID]
	if !ok {
		return nil, nil
	}
	return cloneBillingCharge(ch), nil
}

// ListChargesByOrg returns all charges belonging to orgID.
func (m *MemoryStore) ListChargesByOrg(_ context.Context, orgID string) ([]BillingCharge, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	var out []BillingCharge
	for _, ch := range m.charges {
		if ch.OrgID == orgID {
			out = append(out, *cloneBillingCharge(ch))
		}
	}
	return out, nil
}

// MarkChargeRefunded atomically marks a charge as refunded, rejecting already-refunded charges.
func (m *MemoryStore) MarkChargeRefunded(ctx context.Context, chargeID string, refundedAt time.Time, reason string) error {
	return m.MarkChargeRefundedWithID(ctx, chargeID, "", refundedAt, reason)
}

// MarkChargeRefundedWithID atomically marks a charge as refunded and stores its Stripe refund ID,
// rejecting already-refunded charges.
func (m *MemoryStore) MarkChargeRefundedWithID(_ context.Context, chargeID, refundID string, refundedAt time.Time, reason string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	ch, ok := m.charges[chargeID]
	if !ok {
		return ErrChargeNotFound
	}
	if ch.RefundedAt != nil {
		return ErrAlreadyRefunded
	}
	ts := refundedAt.UTC()
	ch.RefundedAt = &ts
	ch.RefundID = strings.TrimSpace(refundID)
	ch.RefundReason = reason
	return nil
}

// ListAnnualOrgsDueForRenewalReminder returns active annual orgs whose current_period_end is within window
// from now, are not scheduled to cancel at period end, and have not yet received a renewal reminder.
func (m *MemoryStore) ListAnnualOrgsDueForRenewalReminder(_ context.Context, now time.Time, window time.Duration) ([]OrgBillingState, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	nowUTC := now.UTC()
	horizon := nowUTC.Add(window)
	var out []OrgBillingState
	for _, state := range m.orgs {
		if state.BillingCycle != CycleAnnual || state.BillingStatus != StatusActive || state.CancelAtPeriodEnd {
			continue
		}
		if state.CurrentPeriodEnd == nil || state.RenewalReminderSentAt != nil {
			continue
		}
		end := state.CurrentPeriodEnd.UTC()
		if end.After(nowUTC) && !end.After(horizon) {
			out = append(out, *cloneOrgBillingState(state))
		}
	}
	return out, nil
}

// MarkRenewalReminderSent stamps RenewalReminderSentAt on the organization's billing state.
func (m *MemoryStore) MarkRenewalReminderSent(_ context.Context, orgID string, sentAt time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	state, ok := m.orgs[orgID]
	if !ok {
		return ErrOrgNotFound
	}
	ts := sentAt.UTC()
	state.RenewalReminderSentAt = &ts
	return nil
}

func cloneOrgBillingState(in *OrgBillingState) *OrgBillingState {
	if in == nil {
		return nil
	}
	cp := *in
	if in.CurrentPeriodEnd != nil {
		t := *in.CurrentPeriodEnd
		cp.CurrentPeriodEnd = &t
	}
	if in.RenewalReminderSentAt != nil {
		t := *in.RenewalReminderSentAt
		cp.RenewalReminderSentAt = &t
	}
	return &cp
}

func cloneBillingCharge(in *BillingCharge) *BillingCharge {
	if in == nil {
		return nil
	}
	cp := *in
	if in.RefundedAt != nil {
		t := *in.RefundedAt
		cp.RefundedAt = &t
	}
	return &cp
}

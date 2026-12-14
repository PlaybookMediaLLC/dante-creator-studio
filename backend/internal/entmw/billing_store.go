// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"fmt"
	"strings"
	"sync"
	"time"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/billingaccount"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/billingcharge"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/predicate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/webhookevent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
)

// Compile-time check that EntBillingStore satisfies billing.Store.
var _ billing.Store = (*EntBillingStore)(nil)

// EntBillingStore implements billing.Store backed by an Ent client (SQLite or Postgres).
type EntBillingStore struct {
	client *ent.Client
	mu     sync.Mutex
}

// NewEntBillingStore constructs an EntBillingStore backed by client.
func NewEntBillingStore(client *ent.Client) *EntBillingStore {
	return &EntBillingStore{client: client}
}

// billingSystemContext is used strictly for verified server-side webhook and background worker
// operations where no user Principal is present. AutoAuditTrailHook remains active (never SkipAuditLog).
func billingSystemContext(ctx context.Context) context.Context {
	return AllowBillingPlanMutation(SkipRBAC(SkipTenantIsolation(SkipQueryLimit(ctx))))
}

// billingScopedContext keeps TenantIsolation and AutoAuditTrailHook active when an authenticated
// Principal is present in ctx, and falls back to billingSystemContext for verified server-side
// webhooks and background workers.
func billingScopedContext(ctx context.Context) context.Context {
	if p, ok := PrincipalFromContext(ctx); ok && strings.TrimSpace(p.OrgID) != "" {
		return AllowBillingPlanMutation(SkipQueryLimit(ctx))
	}
	return billingSystemContext(ctx)
}

func forUpdateBillingAccount() predicate.BillingAccount {
	return predicate.BillingAccount(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

func forUpdateBillingCharge() predicate.BillingCharge {
	return predicate.BillingCharge(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

func webhookProviderAndID(provider, eventID string) (string, string) {
	id := strings.TrimSpace(eventID)
	prov := strings.ToLower(strings.TrimSpace(provider))
	if prov == "" {
		if strings.HasPrefix(id, "apple:") {
			prov = "apple"
		} else {
			prov = "stripe"
		}
	}
	if prov == "apple" && !strings.HasPrefix(id, "apple:") {
		id = "apple:" + id
	}
	return prov, id
}

// RecordWebhookEventIfNew atomically inserts a webhook event idempotency record if unseen.
func (s *EntBillingStore) RecordWebhookEventIfNew(ctx context.Context, rec billing.WebhookEventRecord) (bool, error) {
	sctx := billingSystemContext(ctx)
	provider, eventID := webhookProviderAndID("", rec.EventID)
	processedAt := rec.ProcessedAt.UTC()
	if processedAt.IsZero() {
		processedAt = time.Now().UTC()
	}

	_, err := s.client.WebhookEvent.Create().
		SetProvider(provider).
		SetEventID(eventID).
		SetEventType(strings.TrimSpace(rec.EventType)).
		SetOrgID(strings.TrimSpace(rec.OrgID)).
		SetProcessedAt(processedAt).
		Save(sctx)
	if err != nil {
		if isUniqueConstraintErr(err) {
			return false, nil
		}
		return false, err
	}
	return true, nil
}

// DeleteWebhookEvent removes a previously recorded webhook event ID so failed deliveries can be retried.
func (s *EntBillingStore) DeleteWebhookEvent(ctx context.Context, provider, eventID string) error {
	sctx := billingSystemContext(ctx)
	prov, normID := webhookProviderAndID(provider, eventID)
	_, err := s.client.WebhookEvent.Delete().
		Where(
			webhookevent.ProviderEQ(prov),
			webhookevent.EventIDEQ(normID),
		).
		Exec(sctx)
	return err
}

// GetOrgBilling retrieves the billing state for orgID, or nil if no record exists.
func (s *EntBillingStore) GetOrgBilling(ctx context.Context, orgID string) (*billing.OrgBillingState, error) {
	sctx := billingScopedContext(ctx)
	row, err := s.client.BillingAccount.Query().
		Where(billingaccount.OrgIDEQ(strings.TrimSpace(orgID))).
		Only(sctx)
	if err != nil {
		if ent.IsNotFound(err) {
			return nil, nil
		}
		return nil, err
	}
	return mapEntBillingAccount(row), nil
}

// FindOrgByStripeCustomer looks up an organization's billing state by Stripe customer ID.
func (s *EntBillingStore) FindOrgByStripeCustomer(ctx context.Context, customerID string) (*billing.OrgBillingState, error) {
	customerID = strings.TrimSpace(customerID)
	if customerID == "" {
		return nil, nil
	}
	sctx := billingSystemContext(ctx)
	row, err := s.client.BillingAccount.Query().
		Where(billingaccount.StripeCustomerIDEQ(customerID)).
		First(sctx)
	if err != nil {
		if ent.IsNotFound(err) {
			return nil, nil
		}
		return nil, err
	}
	return mapEntBillingAccount(row), nil
}

// FindOrgByStripeSubscription looks up an organization's billing state by Stripe subscription ID.
func (s *EntBillingStore) FindOrgByStripeSubscription(ctx context.Context, subscriptionID string) (*billing.OrgBillingState, error) {
	subscriptionID = strings.TrimSpace(subscriptionID)
	if subscriptionID == "" {
		return nil, nil
	}
	sctx := billingSystemContext(ctx)
	row, err := s.client.BillingAccount.Query().
		Where(billingaccount.Or(
			billingaccount.StripeSubscriptionIDEQ(subscriptionID),
			billingaccount.And(
				billingaccount.ProviderEQ("stripe"),
				billingaccount.ExternalSubIDEQ(subscriptionID),
			),
		)).
		First(sctx)
	if err != nil {
		if ent.IsNotFound(err) {
			return nil, nil
		}
		return nil, err
	}
	return mapEntBillingAccount(row), nil
}

// FindOrgByAppleOriginalTx looks up an organization's billing state by Apple StoreKit 2 originalTransactionId.
func (s *EntBillingStore) FindOrgByAppleOriginalTx(ctx context.Context, originalTxID string) (*billing.OrgBillingState, error) {
	originalTxID = strings.TrimSpace(originalTxID)
	if originalTxID == "" {
		return nil, nil
	}
	sctx := billingSystemContext(ctx)
	row, err := s.client.BillingAccount.Query().
		Where(billingaccount.Or(
			billingaccount.AppleOriginalTxIDEQ(originalTxID),
			billingaccount.And(
				billingaccount.ProviderEQ("apple"),
				billingaccount.ExternalSubIDEQ(originalTxID),
			),
		)).
		First(sctx)
	if err != nil {
		if ent.IsNotFound(err) {
			return nil, nil
		}
		return nil, err
	}
	return mapEntBillingAccount(row), nil
}

// UpdateOrgBilling atomically loads the locked BillingAccount for orgID, invokes mutate on a
// defensive copy (or default free-tier state if none exists), and persists merged fields when
// changed == true. Serializes per-org transitions via Postgres pg_advisory_xact_lock (or store
// mutex on SQLite) and retries cleanly on concurrent first-insert unique violations (23505).
func (s *EntBillingStore) UpdateOrgBilling(
	ctx context.Context,
	orgID string,
	mutate func(current *billing.OrgBillingState) (changed bool, err error),
) (*billing.OrgBillingState, error) {
	orgID = strings.TrimSpace(orgID)
	if orgID == "" {
		return nil, billing.ErrOrgNotFound
	}
	if mutate == nil {
		return nil, fmt.Errorf("billing mutate callback is required")
	}

	sctx := billingScopedContext(ctx)
	isPG := isPostgresClient(sctx, s.client)
	if !isPG {
		s.mu.Lock()
		defer s.mu.Unlock()
	}

	var result *billing.OrgBillingState
	attempt := func() error {
		return WithTx(sctx, s.client, func(tx *ent.Tx) error {
			if isPG {
				if _, err := tx.ExecContext(sctx, "SELECT pg_advisory_xact_lock(hashtext('billing:' || $1))", orgID); err != nil {
					return err
				}
			}

			existing, err := tx.BillingAccount.Query().
				Where(billingaccount.OrgIDEQ(orgID), forUpdateBillingAccount()).
				Only(sctx)
			if err != nil && !ent.IsNotFound(err) {
				return err
			}

			var working *billing.OrgBillingState
			if existing != nil {
				working = mapEntBillingAccount(existing)
			} else {
				working = &billing.OrgBillingState{
					OrgID:         orgID,
					PlanTier:      billing.TierFree,
					SeatLimit:     billing.SeatLimitForTier(billing.TierFree),
					BillingStatus: billing.StatusActive,
					BillingCycle:  billing.CycleNone,
					UpdatedAt:     time.Now().UTC(),
				}
			}
			var beforeReminder *time.Time
			if working.RenewalReminderSentAt != nil {
				t := working.RenewalReminderSentAt.UTC()
				beforeReminder = &t
			}

			changed, err := mutate(working)
			if err != nil {
				return err
			}
			if !changed {
				if existing != nil {
					result = mapEntBillingAccount(existing)
				} else {
					result = working
				}
				return nil
			}

			working.OrgID = orgID
			seatLimit, planTier, status, cycle, provider, externalSubID, updatedAt := normalizeBillingAccountFields(working)

			if existing == nil {
				create := tx.BillingAccount.Create().
					SetOrgID(orgID).
					SetPlanTier(planTier).
					SetStatus(status).
					SetSeatLimit(seatLimit).
					SetProvider(provider).
					SetExternalSubID(externalSubID).
					SetStripeCustomerID(strings.TrimSpace(working.StripeCustomerID)).
					SetStripeSubscriptionID(strings.TrimSpace(working.StripeSubscriptionID)).
					SetAppleOriginalTxID(strings.TrimSpace(working.AppleOriginalTxID)).
					SetBillingCycle(cycle).
					SetBillingEmail(strings.TrimSpace(working.BillingEmail)).
					SetCancelAtPeriodEnd(working.CancelAtPeriodEnd).
					SetUpdatedAt(updatedAt)
				if working.CurrentPeriodEnd != nil {
					t := working.CurrentPeriodEnd.UTC()
					create.SetCurrentPeriodEnd(t)
				}
				if working.RenewalReminderSentAt != nil {
					t := working.RenewalReminderSentAt.UTC()
					create.SetRenewalNotifiedAt(t)
				}
				savedRow, saveErr := create.Save(sctx)
				if saveErr != nil {
					return saveErr
				}
				result = mapEntBillingAccount(savedRow)
				return nil
			}

			upd := tx.BillingAccount.UpdateOneID(existing.ID).
				SetPlanTier(planTier).
				SetStatus(status).
				SetSeatLimit(seatLimit).
				SetProvider(provider).
				SetExternalSubID(externalSubID).
				SetStripeCustomerID(strings.TrimSpace(working.StripeCustomerID)).
				SetStripeSubscriptionID(strings.TrimSpace(working.StripeSubscriptionID)).
				SetAppleOriginalTxID(strings.TrimSpace(working.AppleOriginalTxID)).
				SetBillingCycle(cycle).
				SetBillingEmail(strings.TrimSpace(working.BillingEmail)).
				SetCancelAtPeriodEnd(working.CancelAtPeriodEnd).
				SetUpdatedAt(updatedAt)
			if working.CurrentPeriodEnd != nil {
				t := working.CurrentPeriodEnd.UTC()
				upd.SetCurrentPeriodEnd(t)
			} else {
				upd.ClearCurrentPeriodEnd()
			}
			// Only mutate renewal_notified_at when mutate explicitly changed or cleared it.
			if !sameTimePtr(beforeReminder, working.RenewalReminderSentAt) {
				if working.RenewalReminderSentAt != nil {
					t := working.RenewalReminderSentAt.UTC()
					upd.SetRenewalNotifiedAt(t)
				} else {
					upd.ClearRenewalNotifiedAt()
				}
			}
			savedRow, saveErr := upd.Save(sctx)
			if saveErr != nil {
				return saveErr
			}
			result = mapEntBillingAccount(savedRow)
			return nil
		})
	}

	err := attempt()
	if err != nil && isUniqueConstraintErr(err) {
		err = attempt()
	}
	if err != nil {
		return nil, err
	}
	return result, nil
}

func normalizeBillingAccountFields(state *billing.OrgBillingState) (seatLimit int, planTier, status, cycle, provider, externalSubID string, updatedAt time.Time) {
	seatLimit = state.SeatLimit
	if seatLimit <= 0 {
		seatLimit = billing.SeatLimitForTier(state.PlanTier)
	}
	planTier = string(state.PlanTier)
	if planTier == "" {
		planTier = string(billing.TierFree)
	}
	status = string(state.BillingStatus)
	if status == "" {
		status = string(billing.StatusActive)
	}
	cycle = string(state.BillingCycle)
	if cycle == "" {
		cycle = string(billing.CycleNone)
	}
	provider = string(state.Provider)
	externalSubID = strings.TrimSpace(state.StripeSubscriptionID)
	if provider == "" {
		provider = "stripe"
		if externalSubID == "" && strings.TrimSpace(state.AppleOriginalTxID) != "" {
			provider = "apple"
			externalSubID = strings.TrimSpace(state.AppleOriginalTxID)
		}
	} else if provider == string(billing.ProviderApple) && strings.TrimSpace(state.AppleOriginalTxID) != "" {
		externalSubID = strings.TrimSpace(state.AppleOriginalTxID)
	}
	updatedAt = state.UpdatedAt.UTC()
	if updatedAt.IsZero() {
		updatedAt = time.Now().UTC()
	}
	return
}

func sameTimePtr(a, b *time.Time) bool {
	if a == nil && b == nil {
		return true
	}
	if a == nil || b == nil {
		return false
	}
	return a.UTC().Equal(b.UTC())
}

// UpsertOrgBilling inserts or atomically updates an organization's billing account.
// Serializes per-org transitions via Postgres pg_advisory_xact_lock (or store mutex on SQLite)
// and retries cleanly on concurrent first-insert unique violations (SQLSTATE 23505).
func (s *EntBillingStore) UpsertOrgBilling(ctx context.Context, state *billing.OrgBillingState) error {
	if state == nil {
		return billing.ErrOrgNotFound
	}
	sctx := billingScopedContext(ctx)
	orgID := strings.TrimSpace(state.OrgID)
	seatLimit, planTier, status, cycle, provider, externalSubID, updatedAt := normalizeBillingAccountFields(state)

	isPG := isPostgresClient(sctx, s.client)
	if !isPG {
		s.mu.Lock()
		defer s.mu.Unlock()
	}

	attempt := func() error {
		return WithTx(sctx, s.client, func(tx *ent.Tx) error {
			if isPG {
				if _, err := tx.ExecContext(sctx, "SELECT pg_advisory_xact_lock(hashtext('billing:' || $1))", orgID); err != nil {
					return err
				}
			}

			existing, err := tx.BillingAccount.Query().
				Where(billingaccount.OrgIDEQ(orgID), forUpdateBillingAccount()).
				Only(sctx)
			if err != nil && !ent.IsNotFound(err) {
				return err
			}

			if existing == nil {
				create := tx.BillingAccount.Create().
					SetOrgID(orgID).
					SetPlanTier(planTier).
					SetStatus(status).
					SetSeatLimit(seatLimit).
					SetProvider(provider).
					SetExternalSubID(externalSubID).
					SetStripeCustomerID(strings.TrimSpace(state.StripeCustomerID)).
					SetStripeSubscriptionID(strings.TrimSpace(state.StripeSubscriptionID)).
					SetAppleOriginalTxID(strings.TrimSpace(state.AppleOriginalTxID)).
					SetBillingCycle(cycle).
					SetBillingEmail(strings.TrimSpace(state.BillingEmail)).
					SetCancelAtPeriodEnd(state.CancelAtPeriodEnd).
					SetUpdatedAt(updatedAt)
				if state.CurrentPeriodEnd != nil {
					t := state.CurrentPeriodEnd.UTC()
					create.SetCurrentPeriodEnd(t)
				}
				if state.RenewalReminderSentAt != nil {
					t := state.RenewalReminderSentAt.UTC()
					create.SetRenewalNotifiedAt(t)
				}
				_, err = create.Save(sctx)
				return err
			}

			upd := tx.BillingAccount.UpdateOneID(existing.ID).
				SetPlanTier(planTier).
				SetStatus(status).
				SetSeatLimit(seatLimit).
				SetProvider(provider).
				SetExternalSubID(externalSubID).
				SetStripeCustomerID(strings.TrimSpace(state.StripeCustomerID)).
				SetStripeSubscriptionID(strings.TrimSpace(state.StripeSubscriptionID)).
				SetAppleOriginalTxID(strings.TrimSpace(state.AppleOriginalTxID)).
				SetBillingCycle(cycle).
				SetBillingEmail(strings.TrimSpace(state.BillingEmail)).
				SetCancelAtPeriodEnd(state.CancelAtPeriodEnd).
				SetUpdatedAt(updatedAt)
			if state.CurrentPeriodEnd != nil {
				t := state.CurrentPeriodEnd.UTC()
				upd.SetCurrentPeriodEnd(t)
			} else {
				upd.ClearCurrentPeriodEnd()
			}
			if state.RenewalReminderSentAt != nil {
				t := state.RenewalReminderSentAt.UTC()
				upd.SetRenewalNotifiedAt(t)
			} else {
				upd.ClearRenewalNotifiedAt()
			}
			_, err = upd.Save(sctx)
			return err
		})
	}

	err := attempt()
	if err != nil && isUniqueConstraintErr(err) {
		return attempt()
	}
	return err
}

// RecordCharge persists or updates a settled billing charge for self-serve 14-day renewal refunds.
// Rejects cross-org charge overwrites and NEVER clears existing refund metadata.
func (s *EntBillingStore) RecordCharge(ctx context.Context, charge *billing.BillingCharge) error {
	if charge == nil {
		return billing.ErrChargeNotFound
	}
	sctx := billingScopedContext(ctx)
	chargeID := strings.TrimSpace(charge.ChargeID)
	orgID := strings.TrimSpace(charge.OrgID)
	currency := strings.ToLower(strings.TrimSpace(charge.Currency))
	if currency == "" {
		currency = "usd"
	}
	chargedAt := charge.ChargedAt.UTC()
	if chargedAt.IsZero() {
		chargedAt = time.Now().UTC()
	}
	billingReason := strings.TrimSpace(charge.BillingReason)
	isRenewal := billingReason == "subscription_cycle"

	isPG := isPostgresClient(sctx, s.client)
	if !isPG {
		s.mu.Lock()
		defer s.mu.Unlock()
	}

	attempt := func() error {
		return WithTx(sctx, s.client, func(tx *ent.Tx) error {
			if isPG {
				if _, err := tx.ExecContext(sctx, "SELECT pg_advisory_xact_lock(hashtext('billing:' || $1))", orgID); err != nil {
					return err
				}
			}

			// Look up across tenants so a foreign org attempting to overwrite an existing
			// external_charge_id is explicitly rejected instead of hitting an ambiguous error.
			existing, err := tx.BillingCharge.Query().
				Where(billingcharge.ExternalChargeIDEQ(chargeID), forUpdateBillingCharge()).
				Only(SkipTenantIsolation(sctx))
			if err != nil && !ent.IsNotFound(err) {
				return err
			}

			if existing == nil {
				create := tx.BillingCharge.Create().
					SetOrgID(orgID).
					SetProvider("stripe").
					SetExternalChargeID(chargeID).
					SetAmountCents(charge.AmountCents).
					SetCurrency(currency).
					SetIsRenewal(isRenewal).
					SetBillingReason(billingReason).
					SetChargedAt(chargedAt).
					SetRefundID(strings.TrimSpace(charge.RefundID)).
					SetRefundReason(strings.TrimSpace(charge.RefundReason))
				if charge.RefundedAt != nil {
					t := charge.RefundedAt.UTC()
					create.SetRefundedAt(t)
				}
				_, err = create.Save(sctx)
				return err
			}

			if existing.OrgID != orgID {
				return fmt.Errorf("%w: charge belongs to a different organization", billing.ErrChargeNotFound)
			}

			upd := tx.BillingCharge.UpdateOneID(existing.ID).
				SetAmountCents(charge.AmountCents).
				SetCurrency(currency).
				SetIsRenewal(isRenewal).
				SetBillingReason(billingReason).
				SetChargedAt(chargedAt)
			// Preserve existing RefundedAt / RefundID / RefundReason if the charge was already refunded.
			if existing.RefundedAt == nil && charge.RefundedAt != nil {
				t := charge.RefundedAt.UTC()
				upd.SetRefundedAt(t).
					SetRefundID(strings.TrimSpace(charge.RefundID)).
					SetRefundReason(strings.TrimSpace(charge.RefundReason))
			}
			_, err = upd.Save(sctx)
			return err
		})
	}

	err := attempt()
	if err != nil && isUniqueConstraintErr(err) {
		return attempt()
	}
	return err
}

// GetCharge retrieves a billing charge by its external charge ID, or nil if absent.
func (s *EntBillingStore) GetCharge(ctx context.Context, chargeID string) (*billing.BillingCharge, error) {
	sctx := billingScopedContext(ctx)
	row, err := s.client.BillingCharge.Query().
		Where(billingcharge.ExternalChargeIDEQ(strings.TrimSpace(chargeID))).
		Only(sctx)
	if err != nil {
		if ent.IsNotFound(err) {
			return nil, nil
		}
		return nil, err
	}
	return mapEntBillingCharge(row), nil
}

// ListChargesByOrg returns all recorded charges belonging to orgID ordered newest-first.
func (s *EntBillingStore) ListChargesByOrg(ctx context.Context, orgID string) ([]billing.BillingCharge, error) {
	sctx := billingScopedContext(ctx)
	rows, err := s.client.BillingCharge.Query().
		Where(billingcharge.OrgIDEQ(strings.TrimSpace(orgID))).
		Order(ent.Desc(billingcharge.FieldChargedAt), ent.Asc(billingcharge.FieldExternalChargeID)).
		All(sctx)
	if err != nil {
		return nil, err
	}
	out := make([]billing.BillingCharge, 0, len(rows))
	for _, row := range rows {
		out = append(out, *mapEntBillingCharge(row))
	}
	return out, nil
}

// MarkChargeRefunded atomically stamps refunded_at and refund_reason on an existing charge,
// returning billing.ErrAlreadyRefunded if it was already refunded.
func (s *EntBillingStore) MarkChargeRefunded(ctx context.Context, chargeID string, refundedAt time.Time, reason string) error {
	return s.MarkChargeRefundedWithID(ctx, chargeID, "", refundedAt, reason)
}

// MarkChargeRefundedWithID atomically stamps refunded_at, refund_id, and refund_reason on an
// existing charge, returning billing.ErrAlreadyRefunded if it was already refunded.
func (s *EntBillingStore) MarkChargeRefundedWithID(ctx context.Context, chargeID, refundID string, refundedAt time.Time, reason string) error {
	sctx := billingScopedContext(ctx)
	chargeID = strings.TrimSpace(chargeID)
	refundID = strings.TrimSpace(refundID)
	ts := refundedAt.UTC()
	if ts.IsZero() {
		ts = time.Now().UTC()
	}

	isPG := isPostgresClient(sctx, s.client)
	if !isPG {
		s.mu.Lock()
		defer s.mu.Unlock()
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		row, err := tx.BillingCharge.Query().
			Where(billingcharge.ExternalChargeIDEQ(chargeID), forUpdateBillingCharge()).
			Only(sctx)
		if err != nil {
			if ent.IsNotFound(err) {
				return billing.ErrChargeNotFound
			}
			return err
		}
		if row.RefundedAt != nil {
			return billing.ErrAlreadyRefunded
		}
		upd := tx.BillingCharge.UpdateOneID(row.ID).
			SetRefundedAt(ts).
			SetRefundReason(strings.TrimSpace(reason))
		if refundID != "" {
			upd.SetRefundID(refundID)
		}
		_, err = upd.Save(sctx)
		return err
	})
}

// ListAnnualOrgsDueForRenewalReminder returns active annual orgs whose current_period_end is
// within (now, now+window], are not scheduled to cancel at period end, and have not yet received a renewal notice.
func (s *EntBillingStore) ListAnnualOrgsDueForRenewalReminder(ctx context.Context, now time.Time, window time.Duration) ([]billing.OrgBillingState, error) {
	sctx := billingSystemContext(ctx)
	nowUTC := now.UTC()
	horizon := nowUTC.Add(window)

	rows, err := s.client.BillingAccount.Query().
		Where(
			billingaccount.BillingCycleEQ(string(billing.CycleAnnual)),
			billingaccount.StatusEQ(string(billing.StatusActive)),
			billingaccount.CancelAtPeriodEndEQ(false),
			billingaccount.RenewalNotifiedAtIsNil(),
			billingaccount.CurrentPeriodEndGT(nowUTC),
			billingaccount.CurrentPeriodEndLTE(horizon),
		).
		Order(ent.Asc(billingaccount.FieldCurrentPeriodEnd), ent.Asc(billingaccount.FieldOrgID)).
		All(sctx)
	if err != nil {
		return nil, err
	}
	out := make([]billing.OrgBillingState, 0, len(rows))
	for _, row := range rows {
		out = append(out, *mapEntBillingAccount(row))
	}
	return out, nil
}

// MarkRenewalReminderSent stamps renewal_notified_at on the organization's billing account.
func (s *EntBillingStore) MarkRenewalReminderSent(ctx context.Context, orgID string, sentAt time.Time) error {
	sctx := billingSystemContext(ctx)
	orgID = strings.TrimSpace(orgID)
	ts := sentAt.UTC()
	if ts.IsZero() {
		ts = time.Now().UTC()
	}

	isPG := isPostgresClient(sctx, s.client)
	if !isPG {
		s.mu.Lock()
		defer s.mu.Unlock()
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if isPG {
			if _, err := tx.ExecContext(sctx, "SELECT pg_advisory_xact_lock(hashtext('billing:' || $1))", orgID); err != nil {
				return err
			}
		}
		row, err := tx.BillingAccount.Query().
			Where(billingaccount.OrgIDEQ(orgID), forUpdateBillingAccount()).
			Only(sctx)
		if err != nil {
			if ent.IsNotFound(err) {
				return billing.ErrOrgNotFound
			}
			return err
		}
		_, err = tx.BillingAccount.UpdateOneID(row.ID).
			SetRenewalNotifiedAt(ts).
			Save(sctx)
		return err
	})
}

// ListOrgsDueForRenewalNotice aliases ListAnnualOrgsDueForRenewalReminder for callers using
// the shorter operational name.
func (s *EntBillingStore) ListOrgsDueForRenewalNotice(ctx context.Context, now time.Time, window time.Duration) ([]billing.OrgBillingState, error) {
	return s.ListAnnualOrgsDueForRenewalReminder(ctx, now, window)
}

// MarkRenewalNotified aliases MarkRenewalReminderSent for callers using the shorter operational name.
func (s *EntBillingStore) MarkRenewalNotified(ctx context.Context, orgID string, sentAt time.Time) error {
	return s.MarkRenewalReminderSent(ctx, orgID, sentAt)
}

func mapEntBillingAccount(row *ent.BillingAccount) *billing.OrgBillingState {
	if row == nil {
		return nil
	}
	stripeSub := row.StripeSubscriptionID
	if stripeSub == "" && row.Provider == "stripe" {
		stripeSub = row.ExternalSubID
	}
	appleTx := row.AppleOriginalTxID
	if appleTx == "" && row.Provider == "apple" {
		appleTx = row.ExternalSubID
	}
	out := &billing.OrgBillingState{
		OrgID:                row.OrgID,
		PlanTier:             billing.PlanTier(row.PlanTier),
		SeatLimit:            row.SeatLimit,
		Provider:             billing.BillingProvider(row.Provider),
		StripeCustomerID:     row.StripeCustomerID,
		StripeSubscriptionID: stripeSub,
		AppleOriginalTxID:    appleTx,
		BillingStatus:        billing.BillingStatus(row.Status),
		BillingCycle:         billing.BillingCycle(row.BillingCycle),
		BillingEmail:         row.BillingEmail,
		CancelAtPeriodEnd:    row.CancelAtPeriodEnd,
		UpdatedAt:            row.UpdatedAt.UTC(),
	}
	if row.CurrentPeriodEnd != nil {
		t := row.CurrentPeriodEnd.UTC()
		out.CurrentPeriodEnd = &t
	}
	if row.RenewalNotifiedAt != nil {
		t := row.RenewalNotifiedAt.UTC()
		out.RenewalReminderSentAt = &t
	}
	return out
}

func mapEntBillingCharge(row *ent.BillingCharge) *billing.BillingCharge {
	if row == nil {
		return nil
	}
	reason := row.BillingReason
	if reason == "" && row.IsRenewal {
		reason = "subscription_cycle"
	}
	out := &billing.BillingCharge{
		ChargeID:      row.ExternalChargeID,
		OrgID:         row.OrgID,
		BillingReason: reason,
		AmountCents:   row.AmountCents,
		Currency:      row.Currency,
		ChargedAt:     row.ChargedAt.UTC(),
		RefundID:      row.RefundID,
		RefundReason:  row.RefundReason,
	}
	if row.RefundedAt != nil {
		t := row.RefundedAt.UTC()
		out.RefundedAt = &t
	}
	return out
}

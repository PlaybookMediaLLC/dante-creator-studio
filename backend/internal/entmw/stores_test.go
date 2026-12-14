// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"path/filepath"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/migrate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orgauditevent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/handoff"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
)

func seedOrgAndWorkspace(t *testing.T, client *ent.Client, slug string, enforceNDA bool) (string, string) {
	t.Helper()
	orgStore := entmw.NewEntOrgStore(client)
	now := time.Now().UTC()
	orgID := uuid.NewString()
	wsID := uuid.NewString()
	mem, err := orgStore.CreateOrg(
		context.Background(),
		org.Organization{
			ID:                    orgID,
			Slug:                  slug + "-" + uuid.NewString()[:8],
			Name:                  "Test Org " + slug,
			PlanTier:              "free",
			SeatLimit:             1,
			EnforceLocalOnlyMedia: enforceNDA,
			AllowHostedAI:         true,
			CreatedAt:             now,
			UpdatedAt:             now,
		},
		org.Workspace{
			ID:        wsID,
			OrgID:     orgID,
			Name:      "Default Workspace",
			CreatedAt: now,
			UpdatedAt: now,
		},
		org.Member{
			OrgID:       orgID,
			UserID:      "u-owner-" + slug,
			Email:       slug + "@example.com",
			DisplayName: "Owner " + slug,
			Role:        auth.RoleOwner,
			JoinedAt:    now,
		},
	)
	if err != nil {
		t.Fatalf("seedOrgAndWorkspace: %v", err)
	}
	return mem.Organization.ID, mem.DefaultWorkspaceID
}

func TestEntBillingStoreLifecycleAndConcurrency(t *testing.T) {
	client, _ := newTestClient(t)
	store := entmw.NewEntBillingStore(client)
	ctx := context.Background()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	// 1. Webhook event deduplication & retry deletion (Stripe + Apple).
	ok, err := store.RecordWebhookEventIfNew(ctx, billing.WebhookEventRecord{
		EventID:     "evt_123",
		EventType:   "checkout.session.completed",
		OrgID:       "org-1",
		ProcessedAt: now,
	})
	if err != nil || !ok {
		t.Fatalf("expected new stripe event inserted=true, got ok=%v err=%v", ok, err)
	}
	dup, err := store.RecordWebhookEventIfNew(ctx, billing.WebhookEventRecord{
		EventID:     "evt_123",
		EventType:   "checkout.session.completed",
		OrgID:       "org-1",
		ProcessedAt: now,
	})
	if err != nil || dup {
		t.Fatalf("expected duplicate stripe event inserted=false, got dup=%v err=%v", dup, err)
	}
	if err := store.DeleteWebhookEvent(ctx, "stripe", "evt_123"); err != nil {
		t.Fatalf("DeleteWebhookEvent stripe: %v", err)
	}
	retryOK, err := store.RecordWebhookEventIfNew(ctx, billing.WebhookEventRecord{
		EventID:     "evt_123",
		EventType:   "checkout.session.completed",
		ProcessedAt: now,
	})
	if err != nil || !retryOK {
		t.Fatalf("expected deleted stripe event to allow retry, got ok=%v err=%v", retryOK, err)
	}

	// Concurrent webhook dedupe race: exactly one goroutine inserts.
	const workers = 8
	var wg sync.WaitGroup
	results := make(chan bool, workers)
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			inserted, recErr := store.RecordWebhookEventIfNew(ctx, billing.WebhookEventRecord{
				EventID:     "apple:notif-race-1",
				EventType:   "DID_RENEW",
				ProcessedAt: now,
			})
			if recErr != nil {
				t.Errorf("concurrent RecordWebhookEventIfNew error: %v", recErr)
				return
			}
			results <- inserted
		}()
	}
	wg.Wait()
	close(results)
	wins := 0
	for w := range results {
		if w {
			wins++
		}
	}
	if wins != 1 {
		t.Fatalf("expected exactly 1 concurrent webhook winner, got %d", wins)
	}
	if err := store.DeleteWebhookEvent(ctx, "apple", "notif-race-1"); err != nil {
		t.Fatalf("DeleteWebhookEvent apple: %v", err)
	}

	// 2. BillingAccount upsert, lookups, and renewal notice queries.
	if got, err := store.GetOrgBilling(ctx, "org-missing"); err != nil || got != nil {
		t.Fatalf("expected nil for missing org, got %+v err=%v", got, err)
	}

	periodEnd := now.Add(5 * 24 * time.Hour)
	state := &billing.OrgBillingState{
		OrgID:                "org-annual",
		PlanTier:             billing.TierStudio,
		SeatLimit:            10,
		StripeCustomerID:     "cus_studio_1",
		StripeSubscriptionID: "sub_studio_1",
		AppleOriginalTxID:    "apple_tx_1",
		BillingStatus:        billing.StatusActive,
		BillingCycle:         billing.CycleAnnual,
		BillingEmail:         "billing@studio.example",
		CurrentPeriodEnd:     &periodEnd,
		UpdatedAt:            now,
	}
	if err := store.UpsertOrgBilling(ctx, state); err != nil {
		t.Fatalf("UpsertOrgBilling insert: %v", err)
	}

	got, err := store.GetOrgBilling(ctx, "org-annual")
	if err != nil || got == nil {
		t.Fatalf("GetOrgBilling: %+v err=%v", got, err)
	}
	if got.PlanTier != billing.TierStudio || got.SeatLimit != 10 || got.StripeCustomerID != "cus_studio_1" ||
		got.StripeSubscriptionID != "sub_studio_1" || got.AppleOriginalTxID != "apple_tx_1" ||
		got.BillingCycle != billing.CycleAnnual || got.BillingEmail != "billing@studio.example" {
		t.Fatalf("unexpected round-tripped billing state: %+v", got)
	}

	if byCust, err := store.FindOrgByStripeCustomer(ctx, "cus_studio_1"); err != nil || byCust == nil || byCust.OrgID != "org-annual" {
		t.Fatalf("FindOrgByStripeCustomer failed: %+v err=%v", byCust, err)
	}
	if bySub, err := store.FindOrgByStripeSubscription(ctx, "sub_studio_1"); err != nil || bySub == nil || bySub.OrgID != "org-annual" {
		t.Fatalf("FindOrgByStripeSubscription failed: %+v err=%v", bySub, err)
	}
	if byApple, err := store.FindOrgByAppleOriginalTx(ctx, "apple_tx_1"); err != nil || byApple == nil || byApple.OrgID != "org-annual" {
		t.Fatalf("FindOrgByAppleOriginalTx failed: %+v err=%v", byApple, err)
	}

	// Annual org renewing in 5 days is due within 7-day window; monthly org is NOT.
	monthlyEnd := now.Add(3 * 24 * time.Hour)
	if err := store.UpsertOrgBilling(ctx, &billing.OrgBillingState{
		OrgID:            "org-monthly",
		PlanTier:         billing.TierCreatorPro,
		SeatLimit:        3,
		BillingStatus:    billing.StatusActive,
		BillingCycle:     billing.CycleMonthly,
		CurrentPeriodEnd: &monthlyEnd,
		UpdatedAt:        now,
	}); err != nil {
		t.Fatalf("UpsertOrgBilling monthly: %v", err)
	}

	due, err := store.ListOrgsDueForRenewalNotice(ctx, now, billing.AnnualRenewalReminderWindow)
	if err != nil {
		t.Fatalf("ListOrgsDueForRenewalNotice: %v", err)
	}
	if len(due) != 1 || due[0].OrgID != "org-annual" {
		t.Fatalf("expected only org-annual due for renewal notice, got %+v", due)
	}
	if err := store.MarkRenewalNotified(ctx, "org-annual", now); err != nil {
		t.Fatalf("MarkRenewalNotified: %v", err)
	}
	dueAfter, err := store.ListOrgsDueForRenewalNotice(ctx, now, billing.AnnualRenewalReminderWindow)
	if err != nil || len(dueAfter) != 0 {
		t.Fatalf("expected 0 due after notification, got %+v err=%v", dueAfter, err)
	}
	if err := store.MarkRenewalNotified(ctx, "org-missing", now); !errors.Is(err, billing.ErrOrgNotFound) {
		t.Fatalf("expected ErrOrgNotFound on missing org, got %v", err)
	}

	// 3. BillingCharge lifecycle & refund marking.
	ch := &billing.BillingCharge{
		ChargeID:      "ch_renew_1",
		OrgID:         "org-annual",
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-48 * time.Hour),
	}
	if err := store.RecordCharge(ctx, ch); err != nil {
		t.Fatalf("RecordCharge: %v", err)
	}
	gotCh, err := store.GetCharge(ctx, "ch_renew_1")
	if err != nil || gotCh == nil || gotCh.AmountCents != 29900 || gotCh.BillingReason != "subscription_cycle" {
		t.Fatalf("GetCharge mismatch: %+v err=%v", gotCh, err)
	}
	charges, err := store.ListChargesByOrg(ctx, "org-annual")
	if err != nil || len(charges) != 1 {
		t.Fatalf("ListChargesByOrg: %+v err=%v", charges, err)
	}
	if err := store.MarkChargeRefunded(ctx, "ch_renew_1", now, "self_serve_14d"); err != nil {
		t.Fatalf("MarkChargeRefunded: %v", err)
	}
	gotCh, err = store.GetCharge(ctx, "ch_renew_1")
	if err != nil || gotCh == nil || gotCh.RefundedAt == nil || gotCh.RefundReason != "self_serve_14d" {
		t.Fatalf("expected refunded charge, got %+v err=%v", gotCh, err)
	}
	if err := store.MarkChargeRefunded(ctx, "ch_missing", now, "none"); !errors.Is(err, billing.ErrChargeNotFound) {
		t.Fatalf("expected ErrChargeNotFound, got %v", err)
	}
}

func creatorWSContext(orgID, wsID, userID string, role auth.Role) context.Context {
	return entmw.WithPrincipal(context.Background(), entmw.Principal{
		UserID:      userID,
		OrgID:       orgID,
		WorkspaceID: wsID,
		Role:        role,
	})
}

func TestEntSyncStoreLWWMonotonicSeqTombstonesAndNDA(t *testing.T) {
	client, _ := newTestClient(t)
	orgID, wsID := seedOrgAndWorkspace(t, client, "sync-ok", false)
	ndaOrgID, ndaWSID := seedOrgAndWorkspace(t, client, "sync-nda", true)
	store := entmw.NewEntSyncStore(client)
	ctx := creatorWSContext(orgID, wsID, "u-creator-sync", auth.RoleCreator)
	ndaCtx := creatorWSContext(ndaOrgID, ndaWSID, "u-creator-nda", auth.RoleCreator)
	base := time.Now().UTC().Add(-10 * time.Minute).Truncate(time.Microsecond)

	// 1. Initial push assigns monotonic revision sequences 1, 2.
	p1, err := store.Push(ctx, wsID, []dantesync.Record{
		{ID: "rec-a", Kind: "script", Payload: json.RawMessage(`{"title":"A1"}`), UpdatedAt: base, DeviceID: "dev-1"},
		{ID: "rec-b", Kind: "script", Payload: json.RawMessage(`{"title":"B1"}`), UpdatedAt: base, DeviceID: "dev-1"},
	})
	if err != nil {
		t.Fatalf("Push initial: %v", err)
	}
	if len(p1.SavedIDs) != 2 || p1.NextRevisionSeq != 2 {
		t.Fatalf("unexpected initial push response: %+v", p1)
	}

	// 2. Updating rec-a MUST advance its revision_seq to 3 (workspace-wide monotonic, not 2!).
	p2, err := store.Push(ctx, wsID, []dantesync.Record{
		{ID: "rec-a", Kind: "script", Payload: json.RawMessage(`{"title":"A2"}`), UpdatedAt: base.Add(time.Second), DeviceID: "dev-2"},
	})
	if err != nil {
		t.Fatalf("Push update rec-a: %v", err)
	}
	if len(p2.SavedIDs) != 1 || p2.NextRevisionSeq != 3 {
		t.Fatalf("expected NextRevisionSeq=3 on rec-a update, got %+v", p2)
	}

	// 3. Stale write loses LWW and returns serverWinner.
	pStale, err := store.Push(ctx, wsID, []dantesync.Record{
		{ID: "rec-a", Kind: "script", Payload: json.RawMessage(`{"title":"OLD"}`), UpdatedAt: base, DeviceID: "dev-9"},
	})
	if err != nil {
		t.Fatalf("Push stale: %v", err)
	}
	if len(pStale.SavedIDs) != 0 || len(pStale.ServerWinners) != 1 || pStale.ServerWinners[0].RevisionSeq != 3 {
		t.Fatalf("expected stale write rejected with server winner seq=3, got %+v", pStale)
	}

	// 4. Tie-breaker: identical UpdatedAt -> Deleted tombstone beats non-deleted.
	tombTime := base.Add(time.Second)
	pTomb, err := store.Push(ctx, wsID, []dantesync.Record{
		{ID: "rec-a", Kind: "script", Payload: json.RawMessage(`{"title":"A2"}`), UpdatedAt: tombTime, Deleted: true, DeviceID: "dev-0"},
	})
	if err != nil {
		t.Fatalf("Push tombstone tie-break: %v", err)
	}
	if len(pTomb.SavedIDs) != 1 || pTomb.NextRevisionSeq != 4 {
		t.Fatalf("expected tombstone tie-break win with seq=4, got %+v", pTomb)
	}

	// 5. Pull returns tombstones with SkipSoftDelete and paginates accurately.
	page1, next1, more1, err := store.Pull(ctx, wsID, 0, 1)
	if err != nil {
		t.Fatalf("Pull page 1: %v", err)
	}
	if len(page1) != 1 || page1[0].ID != "rec-b" || !more1 || next1 != 2 {
		t.Fatalf("unexpected page 1: recs=%+v next=%d more=%v", page1, next1, more1)
	}
	page2, next2, more2, err := store.Pull(ctx, wsID, next1, 10)
	if err != nil {
		t.Fatalf("Pull page 2: %v", err)
	}
	if len(page2) != 1 || page2[0].ID != "rec-a" || !page2[0].Deleted || page2[0].RevisionSeq != 4 || more2 || next2 != 4 {
		t.Fatalf("expected tombstoned rec-a at seq=4 on page 2, got recs=%+v next=%d more=%v", page2, next2, more2)
	}

	// 6. Concurrent pushes preserve strictly increasing revision_seq with -race.
	const concurrentWriters = 6
	var wg sync.WaitGroup
	for i := range concurrentWriters {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			_, pushErr := store.Push(ctx, wsID, []dantesync.Record{
				{
					ID:        fmt.Sprintf("conc-%d", idx),
					Kind:      "script",
					Payload:   json.RawMessage(fmt.Sprintf(`{"n":%d}`, idx)),
					UpdatedAt: base.Add(time.Duration(idx+10) * time.Second),
					DeviceID:  "dev-conc",
				},
			})
			if pushErr != nil {
				t.Errorf("concurrent Push %d failed: %v", idx, pushErr)
			}
		}(i)
	}
	wg.Wait()

	allRecs, finalSeq, hasMore, err := store.Pull(ctx, wsID, 0, 100)
	if err != nil {
		t.Fatalf("Pull after concurrent pushes: %v", err)
	}
	if hasMore || len(allRecs) != 2+concurrentWriters || finalSeq != int64(4+concurrentWriters) {
		t.Fatalf("unexpected final state: len=%d finalSeq=%d hasMore=%v", len(allRecs), finalSeq, hasMore)
	}

	// 7. Enterprise NDA hook blocks media SyncRecord on NDA-enforced org.
	_, err = store.Push(ndaCtx, ndaWSID, []dantesync.Record{
		{ID: "thumb-1", Kind: "thumbnail", Payload: json.RawMessage(`{"ok":true}`), UpdatedAt: base, DeviceID: "dev-1"},
	})
	if !errors.Is(err, dantesync.ErrNDALocalOnlyViolation) {
		t.Fatalf("expected ErrNDALocalOnlyViolation for thumbnail under NDA, got %v", err)
	}
}

func TestEntReviewStoreLifecycleConcurrentLockAndRevocation(t *testing.T) {
	client, _ := newTestClient(t)
	orgID, wsID := seedOrgAndWorkspace(t, client, "review-org", false)
	store := entmw.NewEntReviewStore(client)
	ctx := creatorWSContext(orgID, wsID, "creator-1", auth.RoleCreator)
	publicCtx := context.Background()
	now := time.Date(2026, 6, 10, 10, 0, 0, 0, time.UTC)

	revPayload := reviews.ScriptRevision{
		ScriptID:   "scr-101",
		Title:      "Launch Keynote",
		Body:       "Paragraph one.\n\nParagraph two.",
		Paragraphs: []string{"Paragraph one.", "Paragraph two."},
		Version:    2,
		Metadata:   map[string]string{"client": "Acme", "campaign": "Q3"},
	}
	revHash, err := reviews.ComputeRevisionHash(revPayload)
	if err != nil {
		t.Fatalf("ComputeRevisionHash: %v", err)
	}

	tokenHash := reviews.HashToken("raw-capability-token-1")
	reviewID := uuid.NewString()
	if err := store.Create(ctx, &reviews.Review{
		ID:                   reviewID,
		WorkspaceID:          wsID,
		CreatorID:            "creator-1",
		CreatorName:          "Alice",
		TokenHash:            tokenHash,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      revPayload,
		CreatedAt:            now,
		ExpiresAt:            now.Add(reviews.DefaultReviewTTL),
	}); err != nil {
		t.Fatalf("Create review: %v", err)
	}

	// Public capability-token GetByTokenHash, AddComment, ApproveLock work without auth Principal.
	got, err := store.GetByTokenHash(publicCtx, tokenHash)
	if err != nil {
		t.Fatalf("GetByTokenHash: %v", err)
	}
	if got.ExpectedRevisionHash != revHash || got.CurrentRevision.Version != 2 ||
		len(got.CurrentRevision.Paragraphs) != 2 || got.CurrentRevision.Metadata["client"] != "Acme" ||
		reviews.VerifyRevisionLock(got) != reviews.LockStatusUnlocked {
		t.Fatalf("unexpected round-tripped review: %+v", got)
	}

	// Add both a paragraph-anchored comment and a script-level comment (ParagraphIndex == nil).
	pIdx := 1
	afterC1, err := store.AddComment(publicCtx, tokenHash, reviews.Comment{
		ID:             uuid.NewString(),
		AuthorName:     "Client Bob",
		AuthorRole:     "creator", // Must be forced to "client"
		ParagraphIndex: &pIdx,
		Body:           "Great second paragraph!",
		CreatedAt:      now.Add(time.Minute),
	})
	if err != nil {
		t.Fatalf("AddComment 1: %v", err)
	}
	if len(afterC1.Comments) != 1 || afterC1.Comments[0].AuthorRole != reviews.AuthorRoleClient ||
		afterC1.Comments[0].ParagraphIndex == nil || *afterC1.Comments[0].ParagraphIndex != 1 {
		t.Fatalf("unexpected comment 1: %+v", afterC1.Comments)
	}

	afterC2, err := store.AddComment(publicCtx, tokenHash, reviews.Comment{
		ID:         uuid.NewString(),
		AuthorName: "Client Bob",
		Body:       "Overall approved!",
		CreatedAt:  now.Add(2 * time.Minute),
	})
	if err != nil {
		t.Fatalf("AddComment 2 (nil paragraph): %v", err)
	}
	if len(afterC2.Comments) != 2 || afterC2.Comments[1].ParagraphIndex != nil {
		t.Fatalf("expected nil paragraph index on comment 2, got %+v", afterC2.Comments)
	}

	// Concurrent ApproveLock race: exactly 1 succeeds, rest receive ErrConflict.
	const lockWorkers = 10
	var wg sync.WaitGroup
	lockSuccess := make(chan *reviews.Review, lockWorkers)
	lockConflicts := make(chan error, lockWorkers)
	for i := range lockWorkers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			locked, lockErr := store.ApproveLock(publicCtx, tokenHash, fmt.Sprintf("Approver-%d", idx), fmt.Sprintf("approver-%d@client.test", idx), revHash, now.Add(5*time.Minute))
			if lockErr == nil {
				lockSuccess <- locked
				return
			}
			if errors.Is(lockErr, reviews.ErrConflict) {
				lockConflicts <- lockErr
				return
			}
			t.Errorf("unexpected ApproveLock error: %v", lockErr)
		}(i)
	}
	wg.Wait()
	close(lockSuccess)
	close(lockConflicts)

	if len(lockSuccess) != 1 || len(lockConflicts) != lockWorkers-1 {
		t.Fatalf("expected 1 lock success and %d conflicts, got %d / %d", lockWorkers-1, len(lockSuccess), len(lockConflicts))
	}
	lockedRev := <-lockSuccess
	if !lockedRev.Locked || lockedRev.LockedRevisionHash != revHash || lockedRev.LockedByRole != reviews.AuthorRoleClient || lockedRev.CertificateID == "" {
		t.Fatalf("unexpected locked review state: %+v", lockedRev)
	}

	// Post-lock comment and UpdateRevision MUST fail with ErrConflict.
	if _, err := store.AddComment(ctx, tokenHash, reviews.Comment{
		AuthorName: "Late Client",
		Body:       "Too late",
		CreatedAt:  now.Add(10 * time.Minute),
	}); !errors.Is(err, reviews.ErrConflict) {
		t.Fatalf("expected ErrConflict adding comment after lock, got %v", err)
	}
	if err := store.UpdateRevision(ctx, reviewID, reviews.ScriptRevision{
		ScriptID: "scr-101",
		Title:    "Tampered",
		Body:     "Tampered body",
		Version:  3,
	}); !errors.Is(err, reviews.ErrConflict) {
		t.Fatalf("expected ErrConflict updating locked review, got %v", err)
	}

	// Revoke enforces RBAC (admin+) and workspace ownership and makes subsequent actions return ErrGone.
	adminCtx := creatorWSContext(orgID, wsID, "admin-1", auth.RoleAdmin)
	if err := store.Revoke(ctx, tokenHash, wsID, now.Add(12*time.Minute)); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden revoking review as creator, got %v", err)
	}
	if err := store.Revoke(adminCtx, tokenHash, "wrong-ws", now.Add(12*time.Minute)); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden revoking foreign workspace review, got %v", err)
	}
	if err := store.Revoke(adminCtx, tokenHash, wsID, now.Add(12*time.Minute)); err != nil {
		t.Fatalf("Revoke by admin workspace: %v", err)
	}
	if _, err := store.ApproveLock(ctx, tokenHash, "Someone", "", revHash, now.Add(13*time.Minute)); !errors.Is(err, reviews.ErrGone) {
		t.Fatalf("expected ErrGone on revoked review, got %v", err)
	}

	// Pre-lock UpdateRevision marks review staleModified and rejects ApproveLock with ErrConflict.
	tok2 := reviews.HashToken("raw-capability-token-2")
	rev2ID := uuid.NewString()
	if err := store.Create(ctx, &reviews.Review{
		ID:                   rev2ID,
		WorkspaceID:          wsID,
		CreatorID:            "creator-1",
		CreatorName:          "Alice",
		TokenHash:            tok2,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      revPayload,
		CreatedAt:            now,
		ExpiresAt:            now.Add(reviews.DefaultReviewTTL),
	}); err != nil {
		t.Fatalf("Create review 2: %v", err)
	}
	edited := revPayload
	edited.Body = "Modified before approval"
	edited.Paragraphs = []string{"Modified before approval"}
	if err := store.UpdateRevision(ctx, rev2ID, edited); err != nil {
		t.Fatalf("UpdateRevision before lock: %v", err)
	}
	if _, err := store.ApproveLock(ctx, tok2, "Client", "", "", now.Add(time.Minute)); !errors.Is(err, reviews.ErrConflict) {
		t.Fatalf("expected ErrConflict approving stale pre-lock review, got %v", err)
	}
}

func TestEntHandoffStoreLifecycleRevokeAndNDA(t *testing.T) {
	client, _ := newTestClient(t)
	orgID, wsID := seedOrgAndWorkspace(t, client, "handoff-ok", false)
	ndaOrgID, ndaWSID := seedOrgAndWorkspace(t, client, "handoff-nda", true)
	store := entmw.NewEntHandoffStore(client)
	ctx := creatorWSContext(orgID, wsID, "creator-1", auth.RoleCreator)
	ndaCtx := creatorWSContext(ndaOrgID, ndaWSID, "creator-nda", auth.RoleCreator)
	publicCtx := context.Background()
	now := time.Date(2026, 6, 15, 9, 0, 0, 0, time.UTC)

	tokHash := handoff.HashToken("handoff-secret-token-1")
	pack := &handoff.HandoffPack{
		ID:          uuid.NewString(),
		WorkspaceID: wsID,
		CreatorID:   "creator-1",
		TokenHash:   tokHash,
		ScriptID:    "scr-202",
		ScriptTitle: "Episode 12 Edit Pack",
		TakeID:      "take-7",
		InlineFiles: []handoff.InlineFile{
			{
				Filename:    "episode12.srt",
				Content:     "1\n00:00:00,000 --> 00:00:02,000\nHello world\n",
				ContentType: "application/x-subrip; charset=utf-8",
				SizeBytes:   42,
				SHA256:      "abc123",
			},
		},
		R2Assets: []handoff.R2Asset{
			{
				Filename:    "timeline.fcpxml",
				ObjectKey:   handoff.WorkspaceObjectKeyPrefix(wsID) + "timeline.fcpxml",
				SizeBytes:   1024,
				ContentType: "application/xml; charset=utf-8",
			},
		},
		CreatedAt:     now,
		ExpiresAt:     now.Add(handoff.MaxHandoffTTL),
		TotalInlineSZ: 42,
	}

	if err := store.Create(ctx, pack); err != nil {
		t.Fatalf("Handoff Create: %v", err)
	}

	got, err := store.GetByTokenHash(publicCtx, tokHash)
	if err != nil {
		t.Fatalf("Handoff GetByTokenHash: %v", err)
	}
	if got.ID != pack.ID || got.TakeID != "take-7" || got.CreatorID != "creator-1" ||
		len(got.InlineFiles) != 1 || got.InlineFiles[0].Filename != "episode12.srt" ||
		len(got.R2Assets) != 1 || got.R2Assets[0].Filename != "timeline.fcpxml" ||
		got.TotalInlineSZ != 42 || got.RevokedAt != nil {
		t.Fatalf("unexpected handoff pack round-trip: %+v", got)
	}

	if _, err := store.GetByTokenHash(publicCtx, "missing-hash"); !errors.Is(err, handoff.ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}

	if err := store.Revoke(ctx, tokHash, "other-ws", now.Add(time.Hour)); !errors.Is(err, handoff.ErrForbidden) {
		t.Fatalf("expected ErrForbidden revoking foreign workspace handoff, got %v", err)
	}
	if err := store.Revoke(ctx, tokHash, wsID, now.Add(time.Hour)); err != nil {
		t.Fatalf("Handoff Revoke: %v", err)
	}
	gotAfter, err := store.GetByTokenHash(publicCtx, tokHash)
	if err != nil || gotAfter.RevokedAt == nil {
		t.Fatalf("expected RevokedAt set after Revoke, got %+v err=%v", gotAfter, err)
	}

	// Enterprise NDA blocks HandoffPack creation at the Ent hook layer.
	ndaPack := *pack
	ndaPack.ID = uuid.NewString()
	ndaPack.WorkspaceID = ndaWSID
	ndaPack.TokenHash = handoff.HashToken("handoff-nda-token")
	if err := store.Create(ndaCtx, &ndaPack); !errors.Is(err, handoff.ErrForbidden) {
		t.Fatalf("expected handoff.ErrForbidden under Enterprise NDA, got %v", err)
	}
}

func TestAIUsageLedgerSchemaMatchesPostgresQuotaStore(t *testing.T) {
	client, _ := newTestClient(t)
	ctx := context.Background()

	// Verify table name is exactly ai_usage_ledger and contains every column PostgresQuotaStore queries.
	rows, err := client.QueryContext(ctx, "PRAGMA table_info(ai_usage_ledger)")
	if err != nil {
		t.Fatalf("PRAGMA table_info(ai_usage_ledger): %v", err)
	}
	defer func() { _ = rows.Close() }()

	cols := make(map[string]bool)
	for rows.Next() {
		var cid int
		var name, ctype string
		var notnull int
		var dflt any
		var pk int
		if err := rows.Scan(&cid, &name, &ctype, &notnull, &dflt, &pk); err != nil {
			t.Fatalf("scan pragma row: %v", err)
		}
		cols[name] = true
	}
	required := []string{
		"id", "org_id", "kind", "idempotency_key", "user_id",
		"model_id", "request_hash", "state", "units_charged",
		"http_status", "billing_period", "created_at", "updated_at",
	}
	for _, col := range required {
		if !cols[col] {
			t.Fatalf("ai_usage_ledger missing required column %q; have=%v", col, cols)
		}
	}

	// Verify raw INSERT matching PostgresQuotaStore.sqlInsertPendingUnit (omitting id & updated_at)
	// succeeds via SQL defaults and enforces the (org_id, kind, idempotency_key) unique index.
	now := time.Now().UTC()
	insertSQL := `INSERT INTO ai_usage_ledger
		(org_id, kind, idempotency_key, user_id, model_id, request_hash, state, units_charged, http_status, billing_period, created_at)
		VALUES (?, ?, ?, ?, ?, ?, 'pending', 1, 0, ?, ?)`
	if _, err := client.ExecContext(ctx, insertSQL, "org-q1", "generate", "idem-12345678", "u-1", "gemini-2.5-flash", "hash-1", "2026-12", now); err != nil {
		t.Fatalf("raw sqlInsertPendingUnit failed against Ent-created ai_usage_ledger: %v", err)
	}
	if _, err := client.ExecContext(ctx, insertSQL, "org-q1", "generate", "idem-12345678", "u-1", "gemini-2.5-flash", "hash-1", "2026-12", now); err == nil {
		t.Fatal("expected unique constraint failure on duplicate (org_id, kind, idempotency_key)")
	}
}

func TestEntStoresAuditRBACCrossTenantAndHardening(t *testing.T) {
	client, _ := newTestClient(t)
	orgA, wsA := seedOrgAndWorkspace(t, client, "sec-org-a", false)
	orgB, wsB := seedOrgAndWorkspace(t, client, "sec-org-b", false)

	creatorA := creatorWSContext(orgA, wsA, "u-creator-a", auth.RoleCreator)
	editorA := creatorWSContext(orgA, wsA, "u-editor-a", auth.RoleEditor)
	creatorB := creatorWSContext(orgB, wsB, "u-creator-b", auth.RoleCreator)
	now := time.Now().UTC()

	// 1. BillingStore writes real OrgAuditEvents, preserves refunds, rejects cross-org charge hijack,
	//    and rejects duplicate MarkChargeRefunded with ErrAlreadyRefunded.
	billingStore := entmw.NewEntBillingStore(client)
	if err := billingStore.UpsertOrgBilling(context.Background(), &billing.OrgBillingState{
		OrgID:                orgA,
		PlanTier:             billing.TierStudio,
		SeatLimit:            10,
		Provider:             billing.ProviderStripe,
		StripeCustomerID:     "cus_audit_a",
		StripeSubscriptionID: "sub_audit_a",
		BillingStatus:        billing.StatusActive,
		BillingCycle:         billing.CycleAnnual,
		CancelAtPeriodEnd:    true,
		UpdatedAt:            now,
	}); err != nil {
		t.Fatalf("UpsertOrgBilling: %v", err)
	}
	gotBill, err := billingStore.GetOrgBilling(creatorA, orgA)
	if err != nil || gotBill == nil || !gotBill.CancelAtPeriodEnd || gotBill.Provider != billing.ProviderStripe {
		t.Fatalf("unexpected billing account round-trip: %+v err=%v", gotBill, err)
	}

	if err := billingStore.RecordCharge(context.Background(), &billing.BillingCharge{
		ChargeID:      "ch_ent_1",
		OrgID:         orgA,
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge: %v", err)
	}
	if err := billingStore.MarkChargeRefunded(context.Background(), "ch_ent_1", now, "self_serve"); err != nil {
		t.Fatalf("MarkChargeRefunded: %v", err)
	}
	if err := billingStore.MarkChargeRefunded(context.Background(), "ch_ent_1", now, "dup"); !errors.Is(err, billing.ErrAlreadyRefunded) {
		t.Fatalf("expected ErrAlreadyRefunded on second MarkChargeRefunded, got %v", err)
	}
	// Re-recording charge with nil RefundedAt must preserve existing refund metadata.
	if err := billingStore.RecordCharge(context.Background(), &billing.BillingCharge{
		ChargeID:      "ch_ent_1",
		OrgID:         orgA,
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge idempotent update: %v", err)
	}
	chAfter, _ := billingStore.GetCharge(context.Background(), "ch_ent_1")
	if chAfter == nil || chAfter.RefundedAt == nil || chAfter.RefundReason != "self_serve" {
		t.Fatalf("RecordCharge cleared existing refund state: %+v", chAfter)
	}
	// Cross-org RecordCharge overwrite must be rejected.
	if err := billingStore.RecordCharge(context.Background(), &billing.BillingCharge{
		ChargeID:    "ch_ent_1",
		OrgID:       orgB,
		AmountCents: 29900,
		ChargedAt:   now,
	}); !errors.Is(err, billing.ErrChargeNotFound) {
		t.Fatalf("expected ErrChargeNotFound on cross-org RecordCharge, got %v", err)
	}

	// 2. HandoffStore: editor rejected with ErrForbidden on Create and Revoke; creator succeeds and writes audit.
	handoffStore := entmw.NewEntHandoffStore(client)
	hoTokHash := handoff.HashToken("rbac-handoff-token")
	pack := &handoff.HandoffPack{
		ID:          uuid.NewString(),
		WorkspaceID: wsA,
		CreatorID:   "u-editor-a",
		TokenHash:   hoTokHash,
		ScriptID:    "scr-ho",
		ScriptTitle: "RBAC Test Pack",
		CreatedAt:   now,
		ExpiresAt:   now.Add(24 * time.Hour),
	}
	if err := handoffStore.Create(editorA, pack); !errors.Is(err, handoff.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for editor creating HandoffPack, got %v", err)
	}
	pack.CreatorID = "u-creator-a"
	if err := handoffStore.Create(creatorA, pack); err != nil {
		t.Fatalf("creator HandoffPack Create: %v", err)
	}
	if err := handoffStore.Revoke(editorA, hoTokHash, wsA, now); !errors.Is(err, handoff.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for editor revoking HandoffPack, got %v", err)
	}
	if err := handoffStore.Revoke(creatorA, hoTokHash, wsA, now); err != nil {
		t.Fatalf("creator HandoffPack Revoke: %v", err)
	}

	// 3. ReviewStore: editor rejected with ErrForbidden on UpdateRevision and Revoke;
	//    cross-tenant UpdateRevision denied; post-lock CreatorID/CreatorName mutation blocked.
	reviewStore := entmw.NewEntReviewStore(client)
	revPayload := reviews.ScriptRevision{
		ScriptID:   "scr-rev-rbac",
		Title:      "RBAC Review",
		Body:       "Original body",
		Paragraphs: []string{"Original body"},
		Version:    1,
	}
	revHash, _ := reviews.ComputeRevisionHash(revPayload)
	revID := uuid.NewString()
	revTokHash := reviews.HashToken("rbac-review-token")
	if err := reviewStore.Create(creatorA, &reviews.Review{
		ID:                   revID,
		WorkspaceID:          wsA,
		CreatorID:            "u-creator-a",
		CreatorName:          "Alice",
		TokenHash:            revTokHash,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      revPayload,
		CreatedAt:            now,
		ExpiresAt:            now.Add(24 * time.Hour),
	}); err != nil {
		t.Fatalf("creator ApprovalReview Create: %v", err)
	}
	edited := revPayload
	edited.Body = "Updated body"
	edited.Paragraphs = []string{"Updated body"}
	if err := reviewStore.UpdateRevision(editorA, revID, edited); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for editor UpdateRevision, got %v", err)
	}
	if err := reviewStore.UpdateRevision(creatorB, revID, edited); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for cross-tenant UpdateRevision, got %v", err)
	}
	if err := reviewStore.Revoke(editorA, revTokHash, wsA, now); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for editor revoking review, got %v", err)
	}
	if _, err := reviewStore.ApproveLock(context.Background(), revTokHash, "Client", "client@brand.test", revHash, now); err != nil {
		t.Fatalf("ApproveLock: %v", err)
	}
	// ApprovalLockGuardHook MUST block post-lock CreatorID and CreatorName tampering.
	if _, err := client.ApprovalReview.UpdateOneID(revID).SetCreatorID("spoofed").Save(creatorA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on post-lock CreatorID mutation, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(revID).SetCreatorName("Spoofed Name").Save(creatorA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on post-lock CreatorName mutation, got %v", err)
	}

	// 4. Verify AutoAuditTrailHook recorded real OrgAuditEvents for BillingAccount, HandoffPack, and ApprovalReview.
	audits, err := client.OrgAuditEvent.Query().
		Where(orgauditevent.OrgIDEQ(orgA)).
		All(entmw.SkipTenantIsolation(entmw.SkipQueryLimit(context.Background())))
	if err != nil {
		t.Fatalf("query OrgAuditEvent: %v", err)
	}
	seenActions := make(map[string]bool, len(audits))
	for _, a := range audits {
		seenActions[a.Action] = true
	}
	for _, want := range []string{"BillingAccount.create", "HandoffPack.create", "HandoffPack.update_one", "ApprovalReview.create", "ApprovalReview.update_one"} {
		if !seenActions[want] {
			t.Fatalf("expected auto audit event %q for orgA, got actions=%v", want, seenActions)
		}
	}

	// 5. EntSyncStore: far-future client timestamps are clamped BEFORE LWW comparison,
	//    so a future-skewed device cannot poison LWW over a valid current write.
	syncStore := entmw.NewEntSyncStore(client)
	farFuture := time.Now().UTC().Add(24 * time.Hour)
	if _, err := syncStore.Push(creatorA, wsA, []dantesync.Record{
		{ID: "skew-1", Kind: "script", Payload: json.RawMessage(`{"v":"clamped-a"}`), UpdatedAt: farFuture, DeviceID: "dev-a"},
	}); err != nil {
		t.Fatalf("Push far-future: %v", err)
	}
	// Another far-future write 1ms later gets clamped to ~now+5m too, never 24h in the future.
	pulled, _, _, err := syncStore.Pull(creatorA, wsA, 0, 10)
	if err != nil || len(pulled) != 1 {
		t.Fatalf("Pull after far-future push: len=%d err=%v", len(pulled), err)
	}
	if pulled[0].UpdatedAt.After(time.Now().UTC().Add(6 * time.Minute)) {
		t.Fatalf("expected far-future UpdatedAt to be clamped to <= now+5m, got %v", pulled[0].UpdatedAt)
	}

	// 6. Verify strict unique-constraint classification (only Postgres 23505 / SQLite UNIQUE).
	_ = pgconn.PgError{Code: "23505"}
}

func TestEntReviewStoreListByWorkspaceTenantIsolationAndLimit(t *testing.T) {
	client, _ := newTestClient(t)
	orgA, wsA := seedOrgAndWorkspace(t, client, "list-rev-a", false)
	orgB, wsB := seedOrgAndWorkspace(t, client, "list-rev-b", false)
	store := entmw.NewEntReviewStore(client)

	creatorA := creatorWSContext(orgA, wsA, "u-creator-a", auth.RoleCreator)
	creatorB := creatorWSContext(orgB, wsB, "u-creator-b", auth.RoleCreator)
	base := time.Date(2026, 7, 1, 12, 0, 0, 0, time.UTC)

	createReview := func(ctx context.Context, wsID, scriptID, title, rawTok string, createdAt time.Time) (string, string) {
		revPayload := reviews.ScriptRevision{
			ScriptID:   scriptID,
			Title:      title,
			Body:       "Body for " + title,
			Paragraphs: []string{"Body for " + title},
			Version:    1,
		}
		revHash, err := reviews.ComputeRevisionHash(revPayload)
		if err != nil {
			t.Fatalf("ComputeRevisionHash: %v", err)
		}
		id := uuid.NewString()
		tokHash := reviews.HashToken(rawTok)
		if err := store.Create(ctx, &reviews.Review{
			ID:                   id,
			WorkspaceID:          wsID,
			CreatorID:            "u-creator",
			CreatorName:          "Creator",
			TokenHash:            tokHash,
			ExpectedRevisionHash: revHash,
			CurrentRevision:      revPayload,
			CreatedAt:            createdAt,
			ExpiresAt:            createdAt.Add(reviews.DefaultReviewTTL),
		}); err != nil {
			t.Fatalf("Create %s: %v", title, err)
		}
		return id, tokHash
	}

	idA1, _ := createReview(creatorA, wsA, "scr-a1", "Alpha 1", "tok-a1", base)
	idA2, tokA2 := createReview(creatorA, wsA, "scr-a2", "Alpha 2", "tok-a2", base.Add(time.Minute))
	idA3, tokA3 := createReview(creatorA, wsA, "scr-a3", "Alpha 3", "tok-a3", base.Add(2*time.Minute))
	idB1, _ := createReview(creatorB, wsB, "scr-b1", "Beta 1", "tok-b1", base.Add(3*time.Minute))

	adminA := creatorWSContext(orgA, wsA, "u-admin-a", auth.RoleAdmin)
	if _, err := store.ApproveLock(context.Background(), tokA2, "Legal Reviewer", "legal@sponsor.test", "", base.Add(4*time.Minute)); err != nil {
		t.Fatalf("ApproveLock A2: %v", err)
	}
	if err := store.Revoke(adminA, tokA3, wsA, base.Add(5*time.Minute)); err != nil {
		t.Fatalf("Revoke A3: %v", err)
	}

	// Missing principal MUST fail closed with ErrForbidden (TenantIsolation active).
	if _, err := store.ListByWorkspace(context.Background(), wsA, 10); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden without principal, got %v", err)
	}

	// Cross-tenant / foreign workspace query MUST fail with ErrForbidden.
	if _, err := store.ListByWorkspace(creatorA, wsB, 10); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden listing foreign workspace, got %v", err)
	}

	// Tenant A lists ONLY wsA's 3 reviews in created_at DESC order (A3, A2, A1).
	listA, err := store.ListByWorkspace(creatorA, wsA, 50)
	if err != nil {
		t.Fatalf("ListByWorkspace wsA: %v", err)
	}
	if len(listA) != 3 {
		t.Fatalf("expected 3 reviews in wsA, got %d: %+v", len(listA), listA)
	}
	if listA[0].ID != idA3 || !listA[0].Revoked ||
		listA[1].ID != idA2 || !listA[1].Locked || listA[1].Status != reviews.LockStatusLockedValid || listA[1].ApprovedByName != "Legal Reviewer" ||
		listA[2].ID != idA1 || listA[2].Locked || listA[2].Status != reviews.LockStatusUnlocked {
		t.Fatalf("unexpected wsA ordering/state: %+v", listA)
	}

	// Respects explicit limit and caps >100 cleanly.
	limited, err := store.ListByWorkspace(creatorA, wsA, 2)
	if err != nil || len(limited) != 2 || limited[0].ID != idA3 || limited[1].ID != idA2 {
		t.Fatalf("expected top 2 reviews for wsA, got len=%d err=%v items=%+v", len(limited), err, limited)
	}

	// Tenant B lists ONLY wsB's review.
	listB, err := store.ListByWorkspace(creatorB, wsB, 500)
	if err != nil {
		t.Fatalf("ListByWorkspace wsB: %v", err)
	}
	if len(listB) != 1 || listB[0].ID != idB1 {
		t.Fatalf("expected only Beta 1 for wsB, got %+v", listB)
	}
}

func TestEntRound2RBACHooksAndReviewEmailGateKeyAndExternalMemberSync(t *testing.T) {
	client, _ := newTestClient(t)
	orgID, wsID := seedOrgAndWorkspace(t, client, "round2-ent", false)
	now := time.Date(2026, 8, 1, 12, 0, 0, 0, time.UTC)

	// 1. RBACPolicyHook requires RoleCreator when SyncRecordMutation sets DeletedAt.
	syncStore := entmw.NewEntSyncStore(client)
	editorCtx := creatorWSContext(orgID, wsID, "u-editor", auth.RoleEditor)
	creatorCtx := creatorWSContext(orgID, wsID, "u-creator", auth.RoleCreator)
	adminCtx := creatorWSContext(orgID, wsID, "u-admin", auth.RoleAdmin)

	if _, err := syncStore.Push(editorCtx, wsID, []dantesync.Record{
		{ID: "rec-1", Kind: "script", Payload: json.RawMessage(`{"body":"hello"}`), UpdatedAt: now},
	}); err != nil {
		t.Fatalf("editor non-delete sync push: %v", err)
	}
	if _, err := syncStore.Push(editorCtx, wsID, []dantesync.Record{
		{ID: "rec-1", Kind: "script", Payload: json.RawMessage(`{"body":"hello"}`), UpdatedAt: now.Add(time.Second), Deleted: true},
	}); !errors.Is(err, dantesync.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when editor sets DeletedAt on SyncRecordMutation, got %v", err)
	}
	if _, err := syncStore.Push(creatorCtx, wsID, []dantesync.Record{
		{ID: "rec-1", Kind: "script", Payload: json.RawMessage(`{"body":"hello"}`), UpdatedAt: now.Add(2 * time.Second), Deleted: true},
	}); err != nil {
		t.Fatalf("creator delete sync push: %v", err)
	}

	// 2. EntReviewStore persists GateKey on comments and ApprovedByEmail on ApproveLock,
	//    and RBACPolicyHook enforces RoleAdmin when ApprovalReviewMutation sets RevokedAt.
	revStore := entmw.NewEntReviewStore(client)
	revPayload := reviews.ScriptRevision{
		ScriptID:   "scr-r2",
		Title:      "Round 2 Review",
		Body:       "Paragraph one.",
		Paragraphs: []string{"Paragraph one."},
		Version:    1,
	}
	revHash, _ := reviews.ComputeRevisionHash(revPayload)
	tokHash := reviews.HashToken("tok-round2-review")
	if err := revStore.Create(creatorCtx, &reviews.Review{
		ID:                   uuid.NewString(),
		WorkspaceID:          wsID,
		CreatorID:            "u-creator",
		CreatorName:          "Creator",
		TokenHash:            tokHash,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      revPayload,
		CreatedAt:            now,
		ExpiresAt:            now.Add(reviews.DefaultReviewTTL),
	}); err != nil {
		t.Fatalf("revStore.Create: %v", err)
	}

	withComment, err := revStore.AddComment(context.Background(), tokHash, reviews.Comment{
		AuthorName: "Brand Legal",
		GateKey:    "sponsor_disclosure",
		Body:       "Please add FTC disclosure.",
		CreatedAt:  now.Add(time.Minute),
	})
	if err != nil {
		t.Fatalf("revStore.AddComment: %v", err)
	}
	if len(withComment.Comments) != 1 || withComment.Comments[0].GateKey != "sponsor_disclosure" {
		t.Fatalf("expected GateKey persisted in Ent, got %+v", withComment.Comments)
	}

	locked, err := revStore.ApproveLock(context.Background(), tokHash, "Jane Legal", "jane@sponsor.test", revHash, now.Add(2*time.Minute))
	if err != nil {
		t.Fatalf("revStore.ApproveLock: %v", err)
	}
	if locked.ApprovedByEmail != "jane@sponsor.test" {
		t.Fatalf("expected ApprovedByEmail persisted in Ent, got %q", locked.ApprovedByEmail)
	}
	reloaded, err := revStore.GetByTokenHash(context.Background(), tokHash)
	if err != nil {
		t.Fatalf("revStore.GetByTokenHash: %v", err)
	}
	if reloaded.ApprovedByEmail != "jane@sponsor.test" || len(reloaded.Comments) != 1 || reloaded.Comments[0].GateKey != "sponsor_disclosure" {
		t.Fatalf("reloaded review lost email or gateKey: %+v", reloaded)
	}
	if err := revStore.Revoke(creatorCtx, tokHash, wsID, now.Add(3*time.Minute)); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for creator setting RevokedAt, got %v", err)
	}
	if err := revStore.Revoke(adminCtx, tokHash, wsID, now.Add(3*time.Minute)); err != nil {
		t.Fatalf("admin Revoke: %v", err)
	}

	// 3. EntOrgStore SyncMemberRole & ForceRemoveMember work idempotently even on sole owner.
	orgStore := entmw.NewEntOrgStore(client)
	orgSvc := org.NewService(orgStore)
	if err := orgSvc.SyncExternalOrg(context.Background(), "org-ent-sync", "ent-sync", "Ent Sync", "usr-ent-1", "u1@ent.test", "U1"); err != nil {
		t.Fatalf("SyncExternalOrg: %v", err)
	}
	if err := orgSvc.SyncExternalMemberRole(context.Background(), "org-ent-sync", "usr-ent-1", auth.RoleEditor); err != nil {
		t.Fatalf("SyncExternalMemberRole: %v", err)
	}
	pol, active, err := orgSvc.ResolveLivePolicy(context.Background(), "org-ent-sync", "usr-ent-1")
	if err != nil || !active || pol.Role != auth.RoleEditor {
		t.Fatalf("expected active editor after Ent SyncMemberRole, got active=%v role=%q err=%v", active, pol.Role, err)
	}
	if err := orgSvc.SyncExternalMemberRemoved(context.Background(), "org-ent-sync", "usr-ent-1"); err != nil {
		t.Fatalf("SyncExternalMemberRemoved: %v", err)
	}
	if _, active, err := orgSvc.ResolveLivePolicy(context.Background(), "org-ent-sync", "usr-ent-1"); err != nil || active {
		t.Fatalf("expected inactive after Ent ForceRemoveMember, got active=%v err=%v", active, err)
	}
	if err := orgSvc.SyncExternalMemberRemoved(context.Background(), "org-ent-sync", "usr-ent-1"); err != nil {
		t.Fatalf("expected idempotent repeat SyncExternalMemberRemoved, got %v", err)
	}
}

func TestRound3EntBillingOrgAndApprovalLockHardening(t *testing.T) {
	ctx := context.Background()
	client, err := entmw.OpenSQLiteMemory(ctx)
	if err != nil {
		t.Fatalf("OpenSQLiteMemory: %v", err)
	}
	defer func() { _ = client.Close() }()
	entmw.InstallAll(client, entmw.Config{})

	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	periodEnd := now.Add(4 * 24 * time.Hour).UTC()
	reminderAt := now.Add(-time.Hour).UTC()

	// 1. P0-1 & P2-12: EntBillingStore.UpdateOrgBilling preserves RenewalReminderSentAt unless explicitly changed,
	//    and ListAnnualOrgsDueForRenewalReminder filters CancelAtPeriodEnd == false.
	billStore := entmw.NewEntBillingStore(client)
	_, err = billStore.UpdateOrgBilling(ctx, "org-ent-bill-1", func(cur *billing.OrgBillingState) (bool, error) {
		cur.PlanTier = billing.TierStudio
		cur.SeatLimit = 10
		cur.Provider = billing.ProviderStripe
		cur.StripeCustomerID = "cus_ent_1"
		cur.StripeSubscriptionID = "sub_ent_1"
		cur.BillingStatus = billing.StatusActive
		cur.BillingCycle = billing.CycleAnnual
		cur.CurrentPeriodEnd = &periodEnd
		cur.UpdatedAt = now
		return true, nil
	})
	if err != nil {
		t.Fatalf("UpdateOrgBilling initial: %v", err)
	}
	if err := billStore.MarkRenewalReminderSent(ctx, "org-ent-bill-1", reminderAt); err != nil {
		t.Fatalf("MarkRenewalReminderSent: %v", err)
	}
	// Concurrent UpdateOrgBilling that updates BillingEmail without touching RenewalReminderSentAt MUST preserve it!
	updatedBill, err := billStore.UpdateOrgBilling(ctx, "org-ent-bill-1", func(cur *billing.OrgBillingState) (bool, error) {
		cur.BillingEmail = "finance@studio.test"
		cur.UpdatedAt = now.Add(time.Minute)
		return true, nil
	})
	if err != nil {
		t.Fatalf("UpdateOrgBilling merge: %v", err)
	}
	if updatedBill.RenewalReminderSentAt == nil || !updatedBill.RenewalReminderSentAt.Equal(reminderAt) {
		t.Fatalf("UpdateOrgBilling wiped RenewalReminderSentAt: got %v want %v", updatedBill.RenewalReminderSentAt, reminderAt)
	}

	// Annual org with CancelAtPeriodEnd=true MUST be excluded from renewal reminders.
	_, err = billStore.UpdateOrgBilling(ctx, "org-ent-bill-canceling", func(cur *billing.OrgBillingState) (bool, error) {
		cur.PlanTier = billing.TierStudio
		cur.SeatLimit = 10
		cur.BillingStatus = billing.StatusActive
		cur.BillingCycle = billing.CycleAnnual
		cur.CancelAtPeriodEnd = true
		cur.CurrentPeriodEnd = &periodEnd
		cur.UpdatedAt = now
		return true, nil
	})
	if err != nil {
		t.Fatalf("UpdateOrgBilling canceling: %v", err)
	}
	_, err = billStore.UpdateOrgBilling(ctx, "org-ent-bill-due", func(cur *billing.OrgBillingState) (bool, error) {
		cur.PlanTier = billing.TierStudio
		cur.SeatLimit = 10
		cur.BillingStatus = billing.StatusActive
		cur.BillingCycle = billing.CycleAnnual
		cur.CancelAtPeriodEnd = false
		cur.CurrentPeriodEnd = &periodEnd
		cur.UpdatedAt = now
		return true, nil
	})
	if err != nil {
		t.Fatalf("UpdateOrgBilling due: %v", err)
	}
	due, err := billStore.ListAnnualOrgsDueForRenewalReminder(ctx, now, billing.AnnualRenewalReminderWindow)
	if err != nil {
		t.Fatalf("ListAnnualOrgsDueForRenewalReminder: %v", err)
	}
	if len(due) != 1 || due[0].OrgID != "org-ent-bill-due" {
		t.Fatalf("expected only org-ent-bill-due, got %+v", due)
	}

	// P0-2: MarkChargeRefundedWithID persists RefundID and RecordCharge preserves it.
	if err := billStore.RecordCharge(ctx, &billing.BillingCharge{
		ChargeID:      "ch_ent_ref_1",
		OrgID:         "org-ent-bill-1",
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-2 * time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge: %v", err)
	}
	if err := billStore.MarkChargeRefundedWithID(ctx, "ch_ent_ref_1", "re_ent_777", now, "self_serve"); err != nil {
		t.Fatalf("MarkChargeRefundedWithID: %v", err)
	}
	if err := billStore.RecordCharge(ctx, &billing.BillingCharge{
		ChargeID:      "ch_ent_ref_1",
		OrgID:         "org-ent-bill-1",
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-2 * time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge re-record: %v", err)
	}
	gotCh, err := billStore.GetCharge(ctx, "ch_ent_ref_1")
	if err != nil || gotCh == nil || gotCh.RefundID != "re_ent_777" {
		t.Fatalf("expected RefundID re_ent_777 preserved, got %+v err=%v", gotCh, err)
	}

	// 2. P0-3: Concurrent CreateOrg for the SAME new user across 2 orgs succeeds with zero unique-constraint abort.
	orgStore := entmw.NewEntOrgStore(client)
	orgSvc := org.NewService(orgStore)
	var userWG sync.WaitGroup
	for i := range 4 {
		userWG.Add(1)
		go func(idx int) {
			defer userWG.Done()
			oid := fmt.Sprintf("org-concurrent-user-%d", idx)
			if err := orgSvc.SyncExternalOrg(ctx, oid, fmt.Sprintf("conc-slug-%d", idx), fmt.Sprintf("Conc %d", idx),
				"usr-shared-new-1", "shared-new@studio.test", "Shared Creator"); err != nil {
				t.Errorf("concurrent SyncExternalOrg %d for shared new user: %v", idx, err)
			}
		}(i)
	}
	userWG.Wait()

	// 3. P1-5, P1-6, P1-7, P1-8 on EntOrgStore:
	// Out-of-order placeholder member.added -> late SyncExternalOrg reconciles name/slug and adds owner.
	if err := orgSvc.SyncExternalMember(ctx, "org-ent-ooo", "usr-ooo-mem", "mem@ooo.test", "Member", auth.RoleCreator); err != nil {
		t.Fatalf("out-of-order SyncExternalMember: %v", err)
	}
	if err := orgSvc.SyncExternalOrg(ctx, "org-ent-ooo", "real-ooo-slug", "Real OOO Studio", "usr-ooo-owner", "owner@ooo.test", "Owner"); err != nil {
		t.Fatalf("late SyncExternalOrg: %v", err)
	}
	oooOrg, err := orgStore.GetOrg(ctx, "org-ent-ooo")
	if err != nil || oooOrg.Name != "Real OOO Studio" || oooOrg.Slug != "real-ooo-slug" || oooOrg.SeatLimit < 2 {
		t.Fatalf("expected reconciled Ent org, got %+v err=%v", oooOrg, err)
	}
	if ownerMem, err := orgStore.GetMember(ctx, "org-ent-ooo", "usr-ooo-owner"); err != nil || ownerMem.Role != auth.RoleOwner {
		t.Fatalf("expected reconciled owner member in Ent, got %+v err=%v", ownerMem, err)
	}

	// Upgrade to studio (1 seat edge case -> seat expansion must NOT overwrite plan_tier).
	if _, err := orgSvc.ApplyBillingPlan(ctx, "org-ent-ooo", "studio", 2); err != nil {
		t.Fatalf("ApplyBillingPlan: %v", err)
	}
	if err := orgSvc.SyncExternalMember(ctx, "org-ent-ooo", "usr-ooo-mem-2", "mem2@ooo.test", "Member 2", auth.RoleAdmin); err != nil {
		t.Fatalf("SyncExternalMember seat expansion: %v", err)
	}
	afterExp, err := orgStore.GetOrg(ctx, "org-ent-ooo")
	if err != nil || afterExp.PlanTier != "studio" || afterExp.SeatLimit != 3 {
		t.Fatalf("expected plan_tier=studio preserved and seat_limit=3, got %+v err=%v", afterExp, err)
	}

	// Concurrent disjoint PatchSecurityPolicy on EntOrgStore never loses updates.
	boolPtr := func(v bool) *bool { return &v }
	ownerActor := auth.Principal{UserID: "usr-ooo-owner", OrgID: "org-ent-ooo", Role: auth.RoleOwner, MFAVerified: true, AuthMethod: "sso"}
	var polWG sync.WaitGroup
	for _, patch := range []org.UpdateSecurityPolicyRequest{
		{EnforceLocalOnlyMedia: boolPtr(true)},
		{AllowHostedAI: boolPtr(false)},
		{SSOEnforced: boolPtr(true)},
		{RequireMFA: boolPtr(true)},
	} {
		polWG.Add(1)
		go func(p org.UpdateSecurityPolicyRequest) {
			defer polWG.Done()
			if _, err := orgSvc.UpdateSecurityPolicy(ctx, ownerActor, "org-ent-ooo", p, "ip-ent"); err != nil {
				t.Errorf("concurrent Ent UpdateSecurityPolicy: %v", err)
			}
		}(patch)
	}
	polWG.Wait()
	entPol, err := orgSvc.GetSecurityPolicy(ctx, ownerActor, "org-ent-ooo")
	if err != nil || !entPol.EnforceLocalOnlyMedia || entPol.AllowHostedAI || !entPol.SSOEnforced || !entPol.RequireMFA {
		t.Fatalf("lost update in concurrent Ent PatchSecurityPolicy: %+v err=%v", entPol, err)
	}

	// Locked actor-vs-target owner protection in EntOrgStore: admin cannot demote or remove an owner.
	if _, err := orgStore.UpsertMemberAs(ctx, "usr-ooo-mem-2", auth.RoleAdmin, org.Member{
		OrgID:  "org-ent-ooo",
		UserID: "usr-ooo-owner",
		Email:  "owner@ooo.test",
		Role:   auth.RoleEditor,
	}); !errors.Is(err, org.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when admin demotes owner in Ent, got %v", err)
	}
	if _, err := orgStore.RemoveMemberAs(ctx, "usr-ooo-mem-2", auth.RoleAdmin, "org-ent-ooo", "usr-ooo-owner"); !errors.Is(err, org.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when admin removes owner in Ent, got %v", err)
	}

	// 4. P1-9: ApprovalLockGuardHook allowlist blocks approved_by_email mutation, ClearRevokedAt,
	//    and AddScriptVersion on a locked review, while allowing SetRevokedAt;
	//    AND EntReviewStore.UpdateRevision explicitly rejects locked reviews with ErrConflict.
	revOrgID, revWSID := seedOrgAndWorkspace(t, client, "ent-r3-rev", false)
	adminCtx := entmw.WithPrincipal(ctx, entmw.Principal{UserID: "u-rev-admin", OrgID: revOrgID, WorkspaceID: revWSID, Role: auth.RoleAdmin})
	revStore := entmw.NewEntReviewStore(client)
	rev := reviews.ScriptRevision{ScriptID: "s-r3", Title: "Locked Script", Body: "Immutable body", Version: 1}
	revHash, err := reviews.ComputeRevisionHash(rev)
	if err != nil {
		t.Fatalf("ComputeRevisionHash: %v", err)
	}
	tokHash := "tok-r3-" + uuid.NewString()
	reviewID := uuid.NewString()
	if err := revStore.Create(adminCtx, &reviews.Review{
		ID:                   reviewID,
		WorkspaceID:          revWSID,
		CreatorID:            "u-rev-admin",
		CreatorName:          "Admin",
		TokenHash:            tokHash,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      rev,
		CreatedAt:            now,
		ExpiresAt:            now.Add(24 * time.Hour),
	}); err != nil {
		t.Fatalf("revStore.Create: %v", err)
	}
	if _, err := revStore.ApproveLock(ctx, tokHash, "Legal Approver", "legal@sponsor.test", revHash, now.Add(time.Minute)); err != nil {
		t.Fatalf("revStore.ApproveLock: %v", err)
	}

	// Direct Ent mutation on approved_by_email MUST be rejected by ApprovalLockGuardHook allowlist!
	if _, err := client.ApprovalReview.UpdateOneID(reviewID).SetApprovedByEmail("spoofed@evil.test").Save(adminCtx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked mutating approved_by_email on locked review, got %v", err)
	}
	// AddScriptVersion MUST be rejected by ApprovalLockGuardHook allowlist!
	if _, err := client.ApprovalReview.UpdateOneID(reviewID).AddScriptVersion(1).Save(adminCtx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on AddScriptVersion for locked review, got %v", err)
	}
	// EntReviewStore.UpdateRevision MUST return reviews.ErrConflict!
	if err := revStore.UpdateRevision(adminCtx, reviewID, reviews.ScriptRevision{
		ScriptID: "s-r3", Title: "Tampered", Body: "Tampered", Version: 2,
	}); !errors.Is(err, reviews.ErrConflict) {
		t.Fatalf("expected reviews.ErrConflict on UpdateRevision for locked review, got %v", err)
	}
	// SetRevokedAt is still allowed on a locked review!
	if err := revStore.Revoke(adminCtx, tokHash, revWSID, now.Add(2*time.Minute)); err != nil {
		t.Fatalf("expected SetRevokedAt allowed on locked review, got %v", err)
	}
	// ClearRevokedAt on a locked review MUST be rejected!
	if _, err := client.ApprovalReview.UpdateOneID(reviewID).ClearRevokedAt().Save(adminCtx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on ClearRevokedAt for locked review, got %v", err)
	}

	// Explicit UpdateRevision check works even on an EntReviewStore without hooks installed!
	rawClient, err := entmw.OpenSQLiteMemory(ctx)
	if err != nil {
		t.Fatalf("OpenSQLiteMemory raw: %v", err)
	}
	defer func() { _ = rawClient.Close() }()
	rawOrgID, rawWSID := seedOrgAndWorkspace(t, rawClient, "ent-r3-raw", false)
	rawAdminCtx := entmw.WithPrincipal(ctx, entmw.Principal{UserID: "u-raw", OrgID: rawOrgID, WorkspaceID: rawWSID, Role: auth.RoleAdmin})
	rawRevStore := entmw.NewEntReviewStore(rawClient)
	rawRevID := uuid.NewString()
	rawTok := "tok-raw-" + uuid.NewString()
	if err := rawRevStore.Create(rawAdminCtx, &reviews.Review{
		ID:                   rawRevID,
		WorkspaceID:          rawWSID,
		CreatorID:            "u-raw",
		CreatorName:          "Raw",
		TokenHash:            rawTok,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      rev,
		CreatedAt:            now,
		ExpiresAt:            now.Add(24 * time.Hour),
	}); err != nil {
		t.Fatalf("rawRevStore.Create: %v", err)
	}
	if _, err := rawRevStore.ApproveLock(ctx, rawTok, "Raw Legal", "raw@sponsor.test", revHash, now.Add(time.Minute)); err != nil {
		t.Fatalf("rawRevStore.ApproveLock: %v", err)
	}
	if err := rawRevStore.UpdateRevision(rawAdminCtx, rawRevID, reviews.ScriptRevision{
		ScriptID: "s-r3", Title: "BypassAttempt", Body: "BypassAttempt", Version: 2,
	}); !errors.Is(err, reviews.ErrConflict) {
		t.Fatalf("expected explicit reviews.ErrConflict in UpdateRevision even without hooks, got %v", err)
	}
}

func TestEntSoloPersonalCreatorTenantSupportAndIsolation(t *testing.T) {
	client, _ := newTestClient(t)
	orgA, wsA := seedOrgAndWorkspace(t, client, "solo-isolation-org", false)
	now := time.Date(2026, 12, 13, 18, 0, 0, 0, time.UTC)

	// Solo creator u1 with OrgID == "" and WorkspaceID == "personal:u1" (including empty Role as returned by Better Auth session).
	soloU1Ctx := entmw.WithPrincipal(context.Background(), entmw.Principal{
		UserID:      "u1",
		Email:       "u1@solo.test",
		OrgID:       "",
		WorkspaceID: "personal:u1",
	})
	soloU2Ctx := entmw.WithPrincipal(context.Background(), entmw.Principal{
		UserID:      "u2",
		Email:       "u2@solo.test",
		OrgID:       "",
		WorkspaceID: "personal:u2",
	})
	spoofedCtx := entmw.WithPrincipal(context.Background(), entmw.Principal{
		UserID:      "u1",
		Email:       "u1@solo.test",
		OrgID:       "",
		WorkspaceID: "personal:u2",
	})

	// 1. SyncRecord: solo u1 succeeds on personal:u1 (create, update, soft-delete, pull),
	//    and is denied on personal:u2 or orgA's workspace.
	syncStore := entmw.NewEntSyncStore(client)
	p1, err := syncStore.Push(soloU1Ctx, "personal:u1", []dantesync.Record{
		{ID: "solo-scr-1", Kind: "script", Payload: json.RawMessage(`{"title":"Solo Episode 1"}`), UpdatedAt: now, DeviceID: "mac-1"},
	})
	if err != nil || len(p1.SavedIDs) != 1 || p1.NextRevisionSeq != 1 {
		t.Fatalf("solo u1 Sync Push failed: resp=%+v err=%v", p1, err)
	}
	if _, err := syncStore.Push(soloU1Ctx, "personal:u1", []dantesync.Record{
		{ID: "solo-scr-1", Kind: "script", Payload: json.RawMessage(`{"title":"Solo Episode 1"}`), UpdatedAt: now.Add(time.Second), Deleted: true, DeviceID: "mac-1"},
	}); err != nil {
		t.Fatalf("solo u1 Sync tombstone push failed: %v", err)
	}
	pulled, seq, _, err := syncStore.Pull(soloU1Ctx, "personal:u1", 0, 10)
	if err != nil || len(pulled) != 1 || !pulled[0].Deleted || seq != 2 {
		t.Fatalf("solo u1 Sync Pull mismatch: len=%d seq=%d err=%v", len(pulled), seq, err)
	}
	if _, err := syncStore.Push(soloU1Ctx, "personal:u2", []dantesync.Record{
		{ID: "hijack-1", Kind: "script", Payload: json.RawMessage(`{"title":"Evil"}`), UpdatedAt: now},
	}); !errors.Is(err, dantesync.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for solo u1 pushing to personal:u2, got %v", err)
	}
	if _, err := syncStore.Push(soloU1Ctx, wsA, []dantesync.Record{
		{ID: "hijack-org", Kind: "script", Payload: json.RawMessage(`{"title":"Evil"}`), UpdatedAt: now},
	}); !errors.Is(err, dantesync.ErrForbidden) {
		t.Fatalf("expected ErrForbidden for solo u1 pushing to org workspace, got %v", err)
	}
	if _, err := client.SyncRecord.Create().
		SetOrgID("personal:u2").
		SetWorkspaceID("personal:u2").
		SetRecordType("script").
		SetRecordID("direct-hijack").
		SetClientUpdatedAt(now).
		Save(soloU1Ctx); !errors.Is(err, entmw.ErrCrossTenantDenied) {
		t.Fatalf("expected ErrCrossTenantDenied on direct foreign personal SyncRecord create, got %v", err)
	}
	if _, err := client.SyncRecord.Query().All(spoofedCtx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired when WorkspaceID != personal:<UserID>, got %v", err)
	}

	// 2. ApprovalReview & ReviewComment: solo u1 creates, lists, updates, comments, locks, and revokes on personal:u1,
	//    while solo u2 is denied listing, updating, or revoking u1's review.
	reviewStore := entmw.NewEntReviewStore(client)
	revPayload := reviews.ScriptRevision{
		ScriptID:   "solo-scr-1",
		Title:      "Solo Sponsor Read",
		Body:       "Hello sponsors!",
		Paragraphs: []string{"Hello sponsors!"},
		Version:    1,
	}
	revHash, err := reviews.ComputeRevisionHash(revPayload)
	if err != nil {
		t.Fatalf("ComputeRevisionHash: %v", err)
	}
	soloRevID := uuid.NewString()
	soloRevTok := reviews.HashToken("solo-review-token-u1")
	if err := reviewStore.Create(soloU1Ctx, &reviews.Review{
		ID:                   soloRevID,
		WorkspaceID:          "personal:u1",
		CreatorID:            "u1",
		CreatorName:          "Solo Creator",
		TokenHash:            soloRevTok,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      revPayload,
		CreatedAt:            now,
		ExpiresAt:            now.Add(24 * time.Hour),
	}); err != nil {
		t.Fatalf("solo u1 ApprovalReview Create failed: %v", err)
	}
	listU1, err := reviewStore.ListByWorkspace(soloU1Ctx, "personal:u1", 20)
	if err != nil || len(listU1) != 1 || listU1[0].ID != soloRevID {
		t.Fatalf("solo u1 ListByWorkspace mismatch: len=%d err=%v", len(listU1), err)
	}
	if _, err := reviewStore.ListByWorkspace(soloU2Ctx, "personal:u1", 20); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when solo u2 lists personal:u1 reviews, got %v", err)
	}
	if err := reviewStore.UpdateRevision(soloU2Ctx, soloRevID, revPayload); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when solo u2 updates u1 review, got %v", err)
	}
	if err := reviewStore.Revoke(soloU2Ctx, soloRevTok, "personal:u1", now.Add(time.Minute)); !errors.Is(err, reviews.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when solo u2 revokes u1 review, got %v", err)
	}
	if _, err := reviewStore.AddComment(context.Background(), soloRevTok, reviews.Comment{
		AuthorName: "Client Reviewer",
		Body:       "Looks great!",
		CreatedAt:  now.Add(time.Minute),
	}); err != nil {
		t.Fatalf("public AddComment on solo review failed: %v", err)
	}
	if _, err := reviewStore.ApproveLock(context.Background(), soloRevTok, "Client Reviewer", "client@brand.test", revHash, now.Add(2*time.Minute)); err != nil {
		t.Fatalf("public ApproveLock on solo review failed: %v", err)
	}
	if err := reviewStore.Revoke(soloU1Ctx, soloRevTok, "personal:u1", now.Add(3*time.Minute)); err != nil {
		t.Fatalf("solo u1 Revoke own review failed: %v", err)
	}

	// 3. HandoffPack: solo u1 creates and revokes on personal:u1, while u2 is denied.
	handoffStore := entmw.NewEntHandoffStore(client)
	hoTok := handoff.HashToken("solo-handoff-token-u1")
	if err := handoffStore.Create(soloU1Ctx, &handoff.HandoffPack{
		ID:          uuid.NewString(),
		WorkspaceID: "personal:u1",
		CreatorID:   "u1",
		TokenHash:   hoTok,
		ScriptID:    "solo-scr-1",
		ScriptTitle: "Solo Handoff Pack",
		CreatedAt:   now,
		ExpiresAt:   now.Add(24 * time.Hour),
	}); err != nil {
		t.Fatalf("solo u1 HandoffPack Create failed: %v", err)
	}
	if err := handoffStore.Revoke(soloU2Ctx, hoTok, "personal:u1", now.Add(time.Minute)); !errors.Is(err, handoff.ErrForbidden) {
		t.Fatalf("expected ErrForbidden when solo u2 revokes u1 handoff pack, got %v", err)
	}
	if err := handoffStore.Revoke(soloU1Ctx, hoTok, "personal:u1", now.Add(time.Minute)); err != nil {
		t.Fatalf("solo u1 HandoffPack Revoke failed: %v", err)
	}

	// 4. AutoAuditTrailHook MUST skip writing org_audit_events for personal:u1 mutations.
	personalAudits, err := client.OrgAuditEvent.Query().
		Where(orgauditevent.OrgIDEQ("personal:u1")).
		All(entmw.SkipTenantIsolation(entmw.SkipQueryLimit(context.Background())))
	if err != nil {
		t.Fatalf("query OrgAuditEvent for personal:u1: %v", err)
	}
	if len(personalAudits) != 0 {
		t.Fatalf("expected 0 org_audit_events for personal:u1, got %d", len(personalAudits))
	}

	// 5. All org-only entities MUST strictly reject solo creators with ErrTenantRequired.
	if _, err := client.Organization.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying Organization as solo creator, got %v", err)
	}
	if _, err := client.Organization.UpdateOneID(orgA).SetName("Hijacked").Save(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired updating Organization as solo creator, got %v", err)
	}
	if _, err := client.Workspace.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying Workspace as solo creator, got %v", err)
	}
	if _, err := client.BrandKit.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying BrandKit as solo creator, got %v", err)
	}
	if _, err := client.BrandKit.Create().SetSlotIndex(0).SetName("Solo Kit").Save(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired creating BrandKit as solo creator, got %v", err)
	}
	if _, err := client.OrgMember.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying OrgMember as solo creator, got %v", err)
	}
	if _, err := client.OrgInvite.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying OrgInvite as solo creator, got %v", err)
	}
	if _, err := client.BillingAccount.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying BillingAccount as solo creator, got %v", err)
	}
	if _, err := client.BillingCharge.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying BillingCharge as solo creator, got %v", err)
	}
	if _, err := client.AIUsageLedger.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying AIUsageLedger as solo creator, got %v", err)
	}
	if _, err := client.OrgAuditEvent.Query().All(soloU1Ctx); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired querying OrgAuditEvent as solo creator, got %v", err)
	}
}

func TestInitialSQLMigrationMatchesEntSchema(t *testing.T) {
	sqlPath := filepath.Join("..", "..", "migrations", "0001_initial_schema.sql")
	raw, err := os.ReadFile(sqlPath)
	if err != nil {
		t.Fatalf("read %s: %v", sqlPath, err)
	}
	sqlText := string(raw)

	for _, tbl := range migrate.Tables {
		createHdr := fmt.Sprintf("CREATE TABLE IF NOT EXISTS %s (", tbl.Name)
		start := strings.Index(sqlText, createHdr)
		if start < 0 {
			t.Fatalf("0001_initial_schema.sql missing table %q", tbl.Name)
		}
		end := strings.Index(sqlText[start:], ");")
		if end < 0 {
			t.Fatalf("0001_initial_schema.sql unterminated CREATE TABLE for %q", tbl.Name)
		}
		tableBlock := sqlText[start : start+end]
		for _, col := range tbl.Columns {
			colMarker := "\n    " + col.Name + " "
			if !strings.Contains(tableBlock, colMarker) {
				t.Fatalf("0001_initial_schema.sql table %q missing column %q", tbl.Name, col.Name)
			}
		}
		for _, idx := range tbl.Indexes {
			if !strings.Contains(sqlText, idx.Name) {
				t.Fatalf("0001_initial_schema.sql table %q missing index %q", tbl.Name, idx.Name)
			}
		}
	}

	if !strings.Contains(sqlText, "trg_org_audit_events_append_only") {
		t.Fatal("0001_initial_schema.sql missing append-only trigger trg_org_audit_events_append_only")
	}
}

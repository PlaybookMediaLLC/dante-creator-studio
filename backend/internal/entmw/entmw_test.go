// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw_test

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/prometheus/client_golang/prometheus"
	"go.uber.org/zap"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/aiusageledger"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/approvalreview"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/organization"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orgauditevent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orginvite"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orgmember"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/syncrecord"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/workspace"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
)

func newTestClient(t *testing.T, cfg ...entmw.Config) (*ent.Client, *prometheus.Registry) {
	t.Helper()
	ctx := context.Background()
	client, err := entmw.OpenSQLiteMemory(ctx)
	if err != nil {
		t.Fatalf("OpenSQLiteMemory: %v", err)
	}
	t.Cleanup(func() { _ = client.Close() })

	reg := prometheus.NewRegistry()
	c := entmw.Config{
		Logger:             zap.NewNop(),
		SlowQueryThreshold: 50 * time.Millisecond,
		DefaultQueryLimit:  10,
		MaxQueryLimit:      25,
		MetricsRegistry:    reg,
	}
	if len(cfg) > 0 {
		c = cfg[0]
		if c.MetricsRegistry == nil {
			c.MetricsRegistry = reg
		}
	}

	installed := entmw.InstallAll(client, c)
	if len(installed) != 19 {
		t.Fatalf("expected 19 installed Ent middlewares, got %d: %v", len(installed), installed)
	}
	return client, reg
}

func seedOrg(t *testing.T, client *ent.Client, slug string, enforceNDA bool) *ent.Organization {
	t.Helper()
	ctx := entmw.SkipAuditLog(entmw.SkipRBAC(entmw.SkipTenantIsolation(context.Background())))
	o, err := client.Organization.Create().
		SetSlug(slug).
		SetName("Org " + slug).
		SetEnforceLocalOnlyMedia(enforceNDA).
		Save(ctx)
	if err != nil {
		t.Fatalf("seedOrg(%s): %v", slug, err)
	}
	return o
}

func ownerCtx(orgID, userID string) context.Context {
	return entmw.WithPrincipal(entmw.WithRequestID(context.Background(), "req-"+orgID), entmw.Principal{
		UserID:    userID,
		Email:     userID + "@studio.test",
		OrgID:     orgID,
		Role:      auth.RoleOwner,
		RequestID: "req-" + orgID,
		IPHash:    "deadbeef",
	})
}

func roleCtx(orgID, userID string, role auth.Role) context.Context {
	return entmw.WithPrincipal(context.Background(), entmw.Principal{
		UserID: userID,
		Email:  userID + "@studio.test",
		OrgID:  orgID,
		Role:   role,
		IPHash: "cafebabe",
	})
}

func TestInstallAllCanonicalCountAndHTTPPrincipalMiddleware(t *testing.T) {
	client, _ := newTestClient(t)
	_ = client

	var gotPrincipal entmw.Principal
	var gotOK bool
	var gotReqID string

	h := entmw.HTTPPrincipalMiddleware(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		gotPrincipal, gotOK = entmw.PrincipalFromContext(r.Context())
		gotReqID = entmw.RequestIDFromContext(r.Context())
		w.WriteHeader(http.StatusOK)
	}))

	req := httptest.NewRequest(http.MethodGet, "/v1/workspaces", nil)
	req.RemoteAddr = "203.0.113.42:54321"
	req.Header.Set("X-Request-ID", "req-http-123")
	req = req.WithContext(auth.WithPrincipal(req.Context(), auth.Principal{
		UserID:      "usr-1",
		Email:       "host@studio.test",
		OrgID:       "org-1",
		WorkspaceID: "ws-1",
		Role:        auth.RoleAdmin,
	}))

	rr := httptest.NewRecorder()
	h.ServeHTTP(rr, req)

	if rr.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", rr.Code)
	}
	if !gotOK {
		t.Fatalf("expected entmw.Principal in context")
	}
	if gotPrincipal.UserID != "usr-1" || gotPrincipal.OrgID != "org-1" || gotPrincipal.Role != auth.RoleAdmin {
		t.Fatalf("unexpected principal: %+v", gotPrincipal)
	}
	if gotReqID != "req-http-123" || gotPrincipal.RequestID != "req-http-123" {
		t.Fatalf("expected request ID req-http-123, got %q / %q", gotReqID, gotPrincipal.RequestID)
	}
	if len(gotPrincipal.IPHash) != 64 {
		t.Fatalf("expected SHA-256 hex IP hash, got %q", gotPrincipal.IPHash)
	}
}

func TestTenantIsolationReadsAndWrites(t *testing.T) {
	client, _ := newTestClient(t)
	orgA := seedOrg(t, client, "tenant-a", false)
	orgB := seedOrg(t, client, "tenant-b", false)

	// 1. Missing principal blocks tenant-scoped write and read.
	if _, err := client.Workspace.Create().SetName("No Auth").SetSlug("no-auth").Save(context.Background()); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired on create without principal, got %v", err)
	}
	if _, err := client.Workspace.Query().All(context.Background()); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired on query without principal, got %v", err)
	}

	// 2. Auto-fills org_id on create when caller omits it.
	ctxA := ownerCtx(orgA.ID, "user-a")
	ctxB := ownerCtx(orgB.ID, "user-b")

	wsA, err := client.Workspace.Create().SetName("Alpha Studio").SetSlug("alpha").Save(ctxA)
	if err != nil {
		t.Fatalf("create workspace A: %v", err)
	}
	if wsA.OrgID != orgA.ID {
		t.Fatalf("expected auto-filled org_id %s, got %s", orgA.ID, wsA.OrgID)
	}

	wsB, err := client.Workspace.Create().SetName("Beta Studio").SetSlug("beta").Save(ctxB)
	if err != nil {
		t.Fatalf("create workspace B: %v", err)
	}

	// 3. Rejects explicit cross-tenant org_id on Create.
	if _, err := client.Workspace.Create().
		SetOrgID(orgB.ID).
		SetName("Sneaky").
		SetSlug("sneaky").
		Save(ctxA); !errors.Is(err, entmw.ErrCrossTenantDenied) {
		t.Fatalf("expected ErrCrossTenantDenied when org A creates for org B, got %v", err)
	}

	// 4. Tenant B cannot read Tenant A's workspace.
	listB, err := client.Workspace.Query().All(ctxB)
	if err != nil {
		t.Fatalf("query B: %v", err)
	}
	if len(listB) != 1 || listB[0].ID != wsB.ID {
		t.Fatalf("expected only org B workspace, got %d rows", len(listB))
	}
	if _, err := client.Workspace.Get(ctxB, wsA.ID); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound when org B gets org A workspace, got %v", err)
	}

	// 5. Tenant B cannot update or delete Tenant A's workspace.
	if _, err := client.Workspace.UpdateOneID(wsA.ID).SetName("Hijacked").Save(ctxB); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound when org B updates org A workspace, got %v", err)
	}
	if err := client.Workspace.DeleteOneID(wsA.ID).Exec(ctxB); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound when org B deletes org A workspace, got %v", err)
	}

	// Verify wsA remained intact.
	checkA, err := client.Workspace.Get(ctxA, wsA.ID)
	if err != nil || checkA.Name != "Alpha Studio" {
		t.Fatalf("org A workspace should be untouched: %+v, err=%v", checkA, err)
	}
}

func TestRBACPolicyHierarchy(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "rbac-org", false)

	ctxOwner := roleCtx(o.ID, "u-owner", auth.RoleOwner)
	ctxAdmin := roleCtx(o.ID, "u-admin", auth.RoleAdmin)
	ctxCreator := roleCtx(o.ID, "u-creator", auth.RoleCreator)
	ctxEditor := roleCtx(o.ID, "u-editor", auth.RoleEditor)

	ws, err := client.Workspace.Create().SetName("Main").SetSlug("main").Save(ctxOwner)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	// Editor cannot create BrandKit or delete Workspace.
	if _, err := client.BrandKit.Create().SetSlotIndex(0).SetName("Kit 0").Save(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor creating BrandKit, got %v", err)
	}
	if err := client.Workspace.DeleteOneID(ws.ID).Exec(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor deleting Workspace, got %v", err)
	}

	// Creator cannot create BrandKit (requires admin+), but CAN delete SyncRecord.
	if _, err := client.BrandKit.Create().SetSlotIndex(0).SetName("Kit 0").Save(ctxCreator); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for creator creating BrandKit, got %v", err)
	}
	sr, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("script").
		SetRecordID("scr-1").
		SetPayloadJSON(`{"title":"Intro"}`).
		Save(ctxEditor)
	if err != nil {
		t.Fatalf("create sync record: %v", err)
	}
	if err := client.SyncRecord.DeleteOneID(sr.ID).Exec(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor deleting SyncRecord, got %v", err)
	}
	if err := client.SyncRecord.DeleteOneID(sr.ID).Exec(ctxCreator); err != nil {
		t.Fatalf("expected creator to delete SyncRecord, got %v", err)
	}

	// Admin can create BrandKit and update Organization, but CANNOT delete Organization or mutate BillingAccount.
	if _, err := client.BrandKit.Create().SetSlotIndex(0).SetName("Studio Kit").Save(ctxAdmin); err != nil {
		t.Fatalf("expected admin to create BrandKit, got %v", err)
	}
	if _, err := client.Organization.UpdateOneID(o.ID).SetName("Renamed Studio").Save(ctxAdmin); err != nil {
		t.Fatalf("expected admin to update Organization, got %v", err)
	}
	if _, err := client.BillingAccount.Create().SetPlanTier("studio").SetSeatLimit(10).Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for admin creating BillingAccount, got %v", err)
	}
	// Verified webhook path (AllowBillingPlanMutation) allows billing writes even without owner role.
	if _, err := client.BillingAccount.Create().SetPlanTier("studio").SetSeatLimit(10).Save(entmw.AllowBillingPlanMutation(ctxAdmin)); err != nil {
		t.Fatalf("expected AllowBillingPlanMutation to permit BillingAccount create, got %v", err)
	}
	if err := client.Organization.DeleteOneID(o.ID).Exec(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for admin deleting Organization, got %v", err)
	}

	// Owner can create BillingCharge and delete Organization.
	if _, err := client.BillingCharge.Create().
		SetProvider("stripe").
		SetExternalChargeID("ch_123").
		SetAmountCents(2900).
		SetChargedAt(time.Now().UTC()).
		Save(ctxOwner); err != nil {
		t.Fatalf("expected owner to create BillingCharge, got %v", err)
	}
	if err := client.Organization.DeleteOneID(o.ID).Exec(ctxOwner); err != nil {
		t.Fatalf("expected owner to delete Organization, got %v", err)
	}
}

func TestSecretFirewallINV17(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "secret-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("Main").SetSlug("main").Save(ctx)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	googleKey := "AIza" + "SyDummySecretKeyValue1234567890"
	stripeKey := "sk_live_" + "51NtestSecretKeyValue99999"
	danteKey := "dante_" + "prod_secret_token_9876543210"
	pemSecret := "-----BEGIN " + "RSA PRIVATE KEY-----\nMIIEpAIBAAKCAQEAt\n-----END " + "RSA PRIVATE KEY-----"

	// 1. SyncRecord payload_json with Google API key.
	if _, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("script").
		SetRecordID("s-google").
		SetPayloadJSON(`{"apiKey":"` + googleKey + `"}`).
		Save(ctx); !errors.Is(err, entmw.ErrSecretFirewallBlocked) {
		t.Fatalf("expected ErrSecretFirewallBlocked on SyncRecord Google key, got %v", err)
	}

	// 2. ApprovalReview script_body with Stripe secret key.
	if _, err := client.ApprovalReview.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-1").
		SetScriptTitle("Episode 1").
		SetScriptBody("Use key " + stripeKey).
		SetScriptSha256("abc123").
		SetTokenHash("tok-stripe").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx); !errors.Is(err, entmw.ErrSecretFirewallBlocked) {
		t.Fatalf("expected ErrSecretFirewallBlocked on ApprovalReview Stripe key, got %v", err)
	}

	// 3. ReviewComment body with Dante token.
	rev, err := client.ApprovalReview.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-clean").
		SetScriptTitle("Clean Script").
		SetScriptBody("Hello creators!").
		SetScriptSha256("sha-clean").
		SetTokenHash("tok-clean").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx)
	if err != nil {
		t.Fatalf("create clean review: %v", err)
	}
	if _, err := client.ReviewComment.Create().
		SetReviewID(rev.ID).
		SetAuthorName("Client").
		SetParagraphIndex(0).
		SetBody("Here is my token " + danteKey).
		Save(ctx); !errors.Is(err, entmw.ErrSecretFirewallBlocked) {
		t.Fatalf("expected ErrSecretFirewallBlocked on ReviewComment dante token, got %v", err)
	}

	// 4. HandoffPack r2_assets_json with split PEM private key.
	if _, err := client.HandoffPack.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-clean").
		SetTitle("Editor Pack").
		SetTokenHash("handoff-tok-1").
		SetFilesJSON(`["episode1.srt"]`).
		SetR2AssetsJSON(`{"cert":"` + strings.ReplaceAll(pemSecret, "\n", `\n`) + `"}`).
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx); !errors.Is(err, entmw.ErrSecretFirewallBlocked) {
		t.Fatalf("expected ErrSecretFirewallBlocked on HandoffPack PEM key, got %v", err)
	}

	// 5. BrandKit payload_json with Stripe key.
	if _, err := client.BrandKit.Create().
		SetSlotIndex(1).
		SetName("Main Channel").
		SetPayloadJSON(`{"notes":"` + stripeKey + `"}`).
		Save(ctx); !errors.Is(err, entmw.ErrSecretFirewallBlocked) {
		t.Fatalf("expected ErrSecretFirewallBlocked on BrandKit secret, got %v", err)
	}

	// 6. OrgAuditEvent metadata_json with Google API key.
	if _, err := client.OrgAuditEvent.Create().
		SetAction("test.leak").
		SetResourceType("test").
		SetMetadataJSON(`{"key":"` + googleKey + `"}`).
		Save(ctx); !errors.Is(err, entmw.ErrSecretFirewallBlocked) {
		t.Fatalf("expected ErrSecretFirewallBlocked on OrgAuditEvent secret, got %v", err)
	}
}

func TestEnterpriseNDALivePolicy(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "nda-org", true)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("Confidential").SetSlug("confidential").Save(ctx)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	// 1. HandoffPack create blocked under NDA.
	if _, err := client.HandoffPack.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-1").
		SetTitle("Pack").
		SetTokenHash("tok-nda-1").
		SetFilesJSON(`["script.srt"]`).
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx); !errors.Is(err, entmw.ErrNDALocalOnlyBlocked) {
		t.Fatalf("expected ErrNDALocalOnlyBlocked on HandoffPack under NDA, got %v", err)
	}

	// 2. Media record_type blocked under NDA.
	for _, mediaType := range []string{"thumbnail", "media", "audio", "video"} {
		if _, err := client.SyncRecord.Create().
			SetWorkspaceID(ws.ID).
			SetRecordType(mediaType).
			SetRecordID("id-" + mediaType).
			SetPayloadJSON(`{"label":"clip"}`).
			Save(ctx); !errors.Is(err, entmw.ErrNDALocalOnlyBlocked) {
			t.Fatalf("expected ErrNDALocalOnlyBlocked on SyncRecord record_type=%s, got %v", mediaType, err)
		}
	}

	// 3. Nested media payload key inside text script blocked under NDA.
	if _, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("script").
		SetRecordID("scr-nested-media").
		SetPayloadJSON(`{"title":"Launch","attachments":{"preview":{"thumbnailBase64":"AAAA"}}}`).
		Save(ctx); !errors.Is(err, entmw.ErrNDALocalOnlyBlocked) {
		t.Fatalf("expected ErrNDALocalOnlyBlocked on nested thumbnailBase64 payload, got %v", err)
	}

	// 4. Plain text script SyncRecord IS allowed under NDA.
	cleanRec, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("script").
		SetRecordID("scr-text-only").
		SetPayloadJSON(`{"title":"Keynote","body":"Welcome everyone."}`).
		Save(ctx)
	if err != nil {
		t.Fatalf("expected text script SyncRecord to succeed under NDA, got %v", err)
	}

	// 5. Updating clean text script to inject nested audioBase64 is ALSO blocked.
	if _, err := client.SyncRecord.UpdateOneID(cleanRec.ID).
		SetPayloadJSON(`{"title":"Keynote","nested":{"audioBase64":"UklGR"}}`).
		Save(ctx); !errors.Is(err, entmw.ErrNDALocalOnlyBlocked) {
		t.Fatalf("expected ErrNDALocalOnlyBlocked on SyncRecord update with audioBase64, got %v", err)
	}
}

func TestAppendOnlyAuditGuardAndAutoAuditTrail(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "audit-org", false)
	ctx := ownerCtx(o.ID, "u-auditor")

	ws, err := client.Workspace.Create().SetName("Main").SetSlug("main").Save(ctx)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	// AutoAuditTrailHook creates OrgAuditEvent rows on BrandKit and ApprovalReview mutations.
	kit, err := client.BrandKit.Create().SetSlotIndex(0).SetName("Audited Kit").Save(ctx)
	if err != nil {
		t.Fatalf("create brand kit: %v", err)
	}
	rev, err := client.ApprovalReview.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-audit").
		SetScriptTitle("Audit Script").
		SetScriptBody("Body").
		SetScriptSha256("sha-audit").
		SetTokenHash("tok-audit").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx)
	if err != nil {
		t.Fatalf("create approval review: %v", err)
	}

	events, err := client.OrgAuditEvent.Query().
		Order(ent.Asc(orgauditevent.FieldCreatedAt)).
		All(ctx)
	if err != nil {
		t.Fatalf("query audit events: %v", err)
	}
	if len(events) != 2 {
		t.Fatalf("expected 2 auto audit events, got %d", len(events))
	}
	if events[0].Action != "BrandKit.create" || events[0].ResourceID != kit.ID || events[0].ActorUserID != "u-auditor" {
		t.Fatalf("unexpected first audit event: %+v", events[0])
	}
	if events[1].Action != "ApprovalReview.create" || events[1].ResourceID != rev.ID {
		t.Fatalf("unexpected second audit event: %+v", events[1])
	}

	// AppendOnlyAuditGuardHook blocks Update and Delete on OrgAuditEvent.
	if _, err := client.OrgAuditEvent.UpdateOneID(events[0].ID).Save(ctx); !errors.Is(err, entmw.ErrAuditImmutable) {
		t.Fatalf("expected ErrAuditImmutable on OrgAuditEvent UpdateOne, got %v", err)
	}
	if _, err := client.OrgAuditEvent.Update().Where(orgauditevent.ID(events[0].ID)).Save(ctx); !errors.Is(err, entmw.ErrAuditImmutable) {
		t.Fatalf("expected ErrAuditImmutable on OrgAuditEvent Update, got %v", err)
	}
	if err := client.OrgAuditEvent.DeleteOneID(events[0].ID).Exec(ctx); !errors.Is(err, entmw.ErrAuditImmutable) {
		t.Fatalf("expected ErrAuditImmutable on OrgAuditEvent DeleteOne, got %v", err)
	}
	if _, err := client.OrgAuditEvent.Delete().Where(orgauditevent.ID(events[0].ID)).Exec(ctx); !errors.Is(err, entmw.ErrAuditImmutable) {
		t.Fatalf("expected ErrAuditImmutable on OrgAuditEvent Delete, got %v", err)
	}
}

func TestApprovalLockGuard(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "lock-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("Main").SetSlug("main").Save(ctx)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	rev, err := client.ApprovalReview.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-lock").
		SetScriptTitle("Draft 1").
		SetScriptBody("Initial body").
		SetScriptSha256("sha-v1").
		SetTokenHash("tok-lock-1").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx)
	if err != nil {
		t.Fatalf("create review: %v", err)
	}

	// Commenting before lock succeeds.
	if _, err := client.ReviewComment.Create().
		SetReviewID(rev.ID).
		SetAuthorName("Client").
		SetParagraphIndex(0).
		SetBody("Looks good!").
		Save(ctx); err != nil {
		t.Fatalf("comment before lock: %v", err)
	}

	// Lock the review.
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).
		SetLocked(true).
		SetApprovedBy("Client").
		SetApprovedAt(time.Now().UTC()).
		Save(ctx); err != nil {
		t.Fatalf("lock review: %v", err)
	}

	// Mutating script_sha256, script_body, script_title, or unlocking is blocked.
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetScriptSha256("sha-tampered").Save(ctx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on script_sha256 change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetScriptBody("Tampered").Save(ctx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on script_body change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetScriptTitle("Tampered").Save(ctx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on script_title change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetLocked(false).Save(ctx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on unlock attempt, got %v", err)
	}

	// Commenting after lock is blocked.
	if _, err := client.ReviewComment.Create().
		SetReviewID(rev.ID).
		SetAuthorName("Late Client").
		SetParagraphIndex(1).
		SetBody("One more change!").
		Save(ctx); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on ReviewComment after lock, got %v", err)
	}
}

func TestSoftDeleteHookAndInterceptor(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "softdel-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("Ephemeral").SetSlug("ephemeral").Save(ctx)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	if err := client.Workspace.DeleteOneID(ws.ID).Exec(ctx); err != nil {
		t.Fatalf("soft delete workspace: %v", err)
	}

	// Normal queries hide soft-deleted row.
	if _, err := client.Workspace.Get(ctx, ws.ID); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound for soft-deleted workspace, got %v", err)
	}
	rows, err := client.Workspace.Query().All(ctx)
	if err != nil || len(rows) != 0 {
		t.Fatalf("expected 0 visible workspaces, got %d (err=%v)", len(rows), err)
	}

	// SkipSoftDelete reveals the row with deleted_at != nil.
	deletedRow, err := client.Workspace.Get(entmw.SkipSoftDelete(ctx), ws.ID)
	if err != nil {
		t.Fatalf("expected SkipSoftDelete to see soft-deleted row, got %v", err)
	}
	if deletedRow.DeletedAt == nil {
		t.Fatalf("expected deleted_at to be populated")
	}

	// Hard delete with SkipSoftDelete permanently removes the row.
	if err := client.Workspace.DeleteOneID(ws.ID).Exec(entmw.SkipSoftDelete(ctx)); err != nil {
		t.Fatalf("hard delete with SkipSoftDelete: %v", err)
	}
	if _, err := client.Workspace.Get(entmw.SkipSoftDelete(ctx), ws.ID); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound after hard delete, got %v", err)
	}
}

func TestQueryLimitGuard(t *testing.T) {
	client, _ := newTestClient(t, entmw.Config{
		Logger:            zap.NewNop(),
		DefaultQueryLimit: 5,
		MaxQueryLimit:     8,
	})
	o := seedOrg(t, client, "limit-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	for i := range 12 {
		if _, err := client.Workspace.Create().
			SetName(fmt.Sprintf("WS %02d", i)).
			SetSlug(fmt.Sprintf("ws-%02d", i)).
			Save(ctx); err != nil {
			t.Fatalf("create ws %d: %v", i, err)
		}
	}

	// Unbounded query capped to defaultLimit (5).
	defaultRows, err := client.Workspace.Query().Order(ent.Asc(workspace.FieldSlug)).All(ctx)
	if err != nil {
		t.Fatalf("unbounded query: %v", err)
	}
	if len(defaultRows) != 5 {
		t.Fatalf("expected defaultLimit=5 rows, got %d", len(defaultRows))
	}

	// Over-limit query clamped to maxLimit (8).
	clampedRows, err := client.Workspace.Query().Limit(500).All(ctx)
	if err != nil {
		t.Fatalf("over-limit query: %v", err)
	}
	if len(clampedRows) != 8 {
		t.Fatalf("expected maxLimit=8 rows, got %d", len(clampedRows))
	}

	// Count is NOT capped by query limit guard.
	total, err := client.Workspace.Query().Count(ctx)
	if err != nil {
		t.Fatalf("count query: %v", err)
	}
	if total != 12 {
		t.Fatalf("expected full count 12, got %d", total)
	}
}

func TestRevisionAndClockSkewGuard(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "skew-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("Main").SetSlug("main").Save(ctx)
	if err != nil {
		t.Fatalf("create workspace: %v", err)
	}

	year2099 := time.Date(2099, 1, 1, 0, 0, 0, 0, time.UTC)
	rec, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("script").
		SetRecordID("scr-skew").
		SetPayloadJSON(`{"v":1}`).
		SetClientUpdatedAt(year2099).
		Save(ctx)
	if err != nil {
		t.Fatalf("create sync record: %v", err)
	}

	maxExpected := time.Now().UTC().Add(6 * time.Minute)
	if !rec.ClientUpdatedAt.Before(maxExpected) {
		t.Fatalf("expected year-2099 client_updated_at to be clamped <= now+5m, got %s", rec.ClientUpdatedAt)
	}
	if rec.RevisionSeq != 1 {
		t.Fatalf("expected initial revision_seq=1, got %d", rec.RevisionSeq)
	}

	// Update without bumping revision_seq should auto-increment to 2.
	updated, err := client.SyncRecord.UpdateOneID(rec.ID).
		SetPayloadJSON(`{"v":2}`).
		SetClientUpdatedAt(year2099).
		Save(ctx)
	if err != nil {
		t.Fatalf("update sync record: %v", err)
	}
	if updated.RevisionSeq != 2 {
		t.Fatalf("expected revision_seq bumped to 2, got %d", updated.RevisionSeq)
	}
	if !updated.ClientUpdatedAt.Before(time.Now().UTC().Add(6 * time.Minute)) {
		t.Fatalf("expected update client_updated_at to be clamped, got %s", updated.ClientUpdatedAt)
	}

	// Update attempting to regress revision_seq back to 1 should bump to 3.
	updated2, err := client.SyncRecord.UpdateOneID(rec.ID).
		SetRevisionSeq(1).
		SetPayloadJSON(`{"v":3}`).
		Save(ctx)
	if err != nil {
		t.Fatalf("second update sync record: %v", err)
	}
	if updated2.RevisionSeq != 3 {
		t.Fatalf("expected stale revision_seq to bump to 3, got %d", updated2.RevisionSeq)
	}
}

func TestInputSanitizationAndQuotaGuard(t *testing.T) {
	client, _ := newTestClient(t)

	// 1. User email normalization.
	u, err := client.User.Create().
		SetEmail("  Alice.Creator@Example.COM  ").
		SetDisplayName("Alice").
		Save(context.Background())
	if err != nil {
		t.Fatalf("create user: %v", err)
	}
	if u.Email != "alice.creator@example.com" {
		t.Fatalf("expected lowercased trimmed email, got %q", u.Email)
	}

	// 2. Organization self-grant of enterprise plan or >1 seat is blocked.
	if _, err := client.Organization.Create().
		SetSlug("self-grant-tier").
		SetName("Sneaky Enterprise").
		SetPlanTier("enterprise").
		Save(context.Background()); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation on self-granted enterprise tier, got %v", err)
	}
	if _, err := client.Organization.Create().
		SetSlug("self-grant-seats").
		SetName("Sneaky Seats").
		SetSeatLimit(999).
		Save(context.Background()); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation on self-granted 999 seats, got %v", err)
	}

	// 3. OrgInvite email normalization & HandoffPack path traversal filename rejection.
	o := seedOrg(t, client, "sanitize-org", false)
	ctx := ownerCtx(o.ID, "u-owner")
	ws, err := client.Workspace.Create().SetName("Main").SetSlug("main").Save(ctx)
	if err != nil {
		t.Fatalf("create ws: %v", err)
	}

	inv, err := client.OrgInvite.Create().
		SetEmail("  EDITOR@Studio.IO ").
		SetTokenHash("tok-norm-1").
		SetInvitedBy("u-owner").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx)
	if err != nil {
		t.Fatalf("create invite: %v", err)
	}
	if inv.Email != "editor@studio.io" {
		t.Fatalf("expected normalized invite email, got %q", inv.Email)
	}

	if _, err := client.HandoffPack.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-1").
		SetTitle("Bad Pack").
		SetTokenHash("tok-traversal").
		SetFilesJSON(`["../../etc/passwd"]`).
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation for path-traversal handoff filename, got %v", err)
	}

	// BrandKit slot_index bounds 0..15.
	if _, err := client.BrandKit.Create().SetSlotIndex(16).SetName("Overflow Kit").Save(ctx); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation for BrandKit slot_index=16, got %v", err)
	}
	if _, err := client.BrandKit.Create().SetSlotIndex(-1).SetName("Negative Kit").Save(ctx); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation for BrandKit slot_index=-1, got %v", err)
	}
}

func TestPrometheusMetricsAndPanicRecovery(t *testing.T) {
	client, reg := newTestClient(t)
	o := seedOrg(t, client, "metrics-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	// Register an inner hook that intentionally panics on a sentinel workspace slug.
	client.Workspace.Use(func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if wm, ok := m.(*ent.WorkspaceMutation); ok {
				if slug, ok := wm.Slug(); ok && slug == "trigger-panic" {
					panic("boom with secret AIzaSyDummySecretValue1234567890")
				}
			}
			return next.Mutate(ctx, m)
		})
	})

	if _, err := client.Workspace.Create().SetName("Good").SetSlug("good").Save(ctx); err != nil {
		t.Fatalf("create workspace: %v", err)
	}
	if _, err := client.Workspace.Query().All(ctx); err != nil {
		t.Fatalf("query workspaces: %v", err)
	}
	if _, err := client.Workspace.Create().SetName("Panic").SetSlug("trigger-panic").Save(ctx); err == nil {
		t.Fatalf("expected recovered panic error")
	} else if strings.Contains(err.Error(), "AIza") {
		t.Fatalf("panic error must redact secrets, got %q", err.Error())
	}

	families, err := reg.Gather()
	if err != nil {
		t.Fatalf("gather metrics: %v", err)
	}

	var sawOps, sawCreateError, sawDuration, sawPanics bool
	for _, mf := range families {
		switch mf.GetName() {
		case "dante_ent_operations_total":
			if len(mf.GetMetric()) > 0 {
				sawOps = true
			}
			for _, m := range mf.GetMetric() {
				labels := map[string]string{}
				for _, lp := range m.GetLabel() {
					labels[lp.GetName()] = lp.GetValue()
				}
				if labels["entity"] == ent.TypeWorkspace && labels["op"] == "create" && labels["status"] == "error" && m.GetCounter().GetValue() >= 1 {
					sawCreateError = true
				}
			}
		case "dante_ent_operation_duration_seconds":
			if len(mf.GetMetric()) > 0 {
				sawDuration = true
			}
		case "dante_ent_panics_total":
			if len(mf.GetMetric()) > 0 && mf.GetMetric()[0].GetCounter().GetValue() >= 1 {
				sawPanics = true
			}
		}
	}
	if !sawOps || !sawCreateError || !sawDuration || !sawPanics {
		t.Fatalf("expected ops=%v createError=%v duration=%v panics=%v all true", sawOps, sawCreateError, sawDuration, sawPanics)
	}
}

func TestWithTxCommitAndRollback(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "tx-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	// 1. Commit succeeds.
	if err := entmw.WithTx(ctx, client, func(tx *ent.Tx) error {
		_, err := tx.Workspace.Create().SetName("Committed WS").SetSlug("committed").Save(ctx)
		return err
	}); err != nil {
		t.Fatalf("WithTx commit: %v", err)
	}
	count, err := client.Workspace.Query().Count(ctx)
	if err != nil || count != 1 {
		t.Fatalf("expected 1 committed workspace, got %d (err=%v)", count, err)
	}

	// 2. Rollback on error leaves DB untouched.
	boom := errors.New("intentional rollback")
	err = entmw.WithTx(ctx, client, func(tx *ent.Tx) error {
		if _, err := tx.Workspace.Create().SetName("Rolled Back WS").SetSlug("rolled-back").Save(ctx); err != nil {
			return err
		}
		return boom
	})
	if !errors.Is(err, boom) {
		t.Fatalf("expected boom error, got %v", err)
	}

	// 3. Panic inside WithTx rolls back cleanly and re-panics.
	didPanic := false
	func() {
		defer func() {
			if recover() != nil {
				didPanic = true
			}
		}()
		_ = entmw.WithTx(ctx, client, func(tx *ent.Tx) error {
			if _, err := tx.Workspace.Create().SetName("Panicked WS").SetSlug("panicked").Save(ctx); err != nil {
				return err
			}
			panic("tx panic")
		})
	}()
	if !didPanic {
		t.Fatalf("expected WithTx to re-panic after rollback")
	}

	count, err = client.Workspace.Query().Count(ctx)
	if err != nil || count != 1 {
		t.Fatalf("expected count still 1 after error + panic rollbacks, got %d (err=%v)", count, err)
	}
}

func TestEntOrgStoreFullCRUDAndLastOwnerProtection(t *testing.T) {
	client, _ := newTestClient(t)
	store := entmw.NewEntOrgStore(client)
	svc := org.NewService(store)

	ctx := context.Background()
	owner := auth.Principal{UserID: "usr-owner-1", Email: "owner@studio.test"}
	editor := auth.Principal{UserID: "usr-editor-1", Email: "editor@studio.test"}

	// CreateOrg via org.Service.
	created, err := svc.CreateOrg(ctx, owner, org.CreateOrgRequest{
		Name: "Playbook Studio",
		Slug: "playbook-studio",
	}, "iphash-1")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	orgID := created.Organization.ID
	wsID := created.DefaultWorkspaceID
	if orgID == "" || wsID == "" || created.Role != auth.RoleOwner {
		t.Fatalf("unexpected CreateOrg result: %+v", created)
	}

	// GetOrgByWorkspaceID resolves owning organization.
	resolvedOrg, err := store.GetOrgByWorkspaceID(ctx, wsID)
	if err != nil {
		t.Fatalf("GetOrgByWorkspaceID: %v", err)
	}
	if resolvedOrg.ID != orgID || resolvedOrg.Slug != "playbook-studio" {
		t.Fatalf("unexpected org from GetOrgByWorkspaceID: %+v", resolvedOrg)
	}

	// ListOrgsForUser.
	orgs, err := svc.ListOrgs(ctx, owner)
	if err != nil || len(orgs) != 1 || orgs[0].Organization.ID != orgID {
		t.Fatalf("ListOrgs: %+v, err=%v", orgs, err)
	}

	// Last-owner protection: cannot demote or remove sole owner.
	if _, err := svc.UpsertMember(ctx, owner, orgID, org.UpsertMemberRequest{
		UserID: owner.UserID,
		Email:  owner.Email,
		Role:   auth.RoleAdmin,
	}, "iphash-1"); !errors.Is(err, org.ErrLastOwnerProtected) {
		t.Fatalf("expected ErrLastOwnerProtected on sole owner demotion, got %v", err)
	}
	if err := svc.RemoveMember(ctx, owner, orgID, owner.UserID, "iphash-1"); !errors.Is(err, org.ErrLastOwnerProtected) {
		t.Fatalf("expected ErrLastOwnerProtected on sole owner removal, got %v", err)
	}

	// Seat limit on free tier (1 seat) blocks adding a second member until billing upgrades plan.
	if _, err := svc.UpsertMember(ctx, owner, orgID, org.UpsertMemberRequest{
		UserID: editor.UserID,
		Email:  editor.Email,
		Role:   auth.RoleEditor,
	}, "iphash-1"); !errors.Is(err, org.ErrSeatLimitReached) {
		t.Fatalf("expected ErrSeatLimitReached on free tier, got %v", err)
	}

	// Upgrade plan via ApplyBillingPlan -> 10 seats.
	upgraded, err := svc.ApplyBillingPlan(ctx, orgID, "studio", 10)
	if err != nil || upgraded.PlanTier != "studio" || upgraded.SeatLimit != 10 {
		t.Fatalf("ApplyBillingPlan: %+v, err=%v", upgraded, err)
	}

	// Invite + AcceptInvite flow.
	invCreated, err := svc.CreateInvite(ctx, owner, orgID, org.CreateInviteRequest{
		Email: editor.Email,
		Role:  auth.RoleCreator,
	}, "iphash-1")
	if err != nil {
		t.Fatalf("CreateInvite: %v", err)
	}
	accepted, err := svc.AcceptInvite(ctx, editor, invCreated.Token, "iphash-2")
	if err != nil || accepted.Role != auth.RoleCreator || accepted.UserID != editor.UserID {
		t.Fatalf("AcceptInvite: %+v, err=%v", accepted, err)
	}

	// UpdateSecurityPolicy (Enterprise NDA + SSO + MFA toggles) + verify via IsLocalOnlyNDAEnabledForWorkspace & GetSecurityPolicy.
	enabled := true
	pol, err := svc.UpdateSecurityPolicy(ctx, owner, orgID, org.UpdateSecurityPolicyRequest{
		EnforceLocalOnlyMedia: &enabled,
		SSOEnforced:           &enabled,
		RequireMFA:            &enabled,
	}, "iphash-1")
	if err != nil || !pol.EnforceLocalOnlyMedia || !pol.SSOEnforced || !pol.RequireMFA {
		t.Fatalf("UpdateSecurityPolicy: %+v, err=%v", pol, err)
	}
	// Once RequireMFA + SSOEnforced are active, caller without MFA/SSO must be rejected.
	if _, err := svc.GetSecurityPolicy(ctx, owner, orgID); !errors.Is(err, org.ErrMFARequired) {
		t.Fatalf("expected ErrMFARequired without MFA, got %v", err)
	}
	owner.MFAVerified = true
	if _, err := svc.GetSecurityPolicy(ctx, owner, orgID); !errors.Is(err, org.ErrSSORequired) {
		t.Fatalf("expected ErrSSORequired without SSO, got %v", err)
	}
	owner.AuthMethod = "sso"
	gotPol, err := svc.GetSecurityPolicy(ctx, owner, orgID)
	if err != nil || !gotPol.SSOEnforced || !gotPol.RequireMFA {
		t.Fatalf("GetSecurityPolicy round-trip: %+v, err=%v", gotPol, err)
	}
	ndaOn, err := svc.IsLocalOnlyNDAEnabledForWorkspace(ctx, wsID)
	if err != nil || !ndaOn {
		t.Fatalf("expected NDA enabled via workspace lookup, got %v (err=%v)", ndaOn, err)
	}

	// BrandKit create + list.
	kit, err := svc.CreateBrandKit(ctx, owner, orgID, org.CreateBrandKitRequest{
		Name:            "Main YouTube",
		ChannelHandle:   "@playbook",
		PrimaryColorHex: "#111827",
		AccentColorHex:  "#F97316",
		ReferenceAssets: []string{"intro.png"},
	}, "iphash-1")
	if err != nil || kit.SlotIndex != 0 || kit.ChannelHandle != "@playbook" {
		t.Fatalf("CreateBrandKit: %+v, err=%v", kit, err)
	}
	kits, err := svc.ListBrandKits(ctx, owner, orgID)
	if err != nil || len(kits) != 1 || kits[0].ID != kit.ID {
		t.Fatalf("ListBrandKits: %+v, err=%v", kits, err)
	}

	// Audit events recorded and retrievable.
	events, err := svc.ListAuditEvents(ctx, owner, orgID, 20)
	if err != nil || len(events) < 4 {
		t.Fatalf("expected >=4 audit events, got %d (err=%v)", len(events), err)
	}

	// Remove non-owner member succeeds.
	if err := svc.RemoveMember(ctx, owner, orgID, editor.UserID, "iphash-1"); err != nil {
		t.Fatalf("RemoveMember: %v", err)
	}
	members, err := svc.ListMembers(ctx, owner, orgID)
	if err != nil || len(members) != 1 {
		t.Fatalf("expected 1 remaining member, got %d (err=%v)", len(members), err)
	}
}

func TestConcurrentRaceSafety(t *testing.T) {
	client, _ := newTestClient(t)
	orgA := seedOrg(t, client, "race-a", false)
	orgB := seedOrg(t, client, "race-b", false)

	var wg sync.WaitGroup
	errs := make(chan error, 16)
	for i := range 8 {
		wg.Add(2)
		go func(n int) {
			defer wg.Done()
			ctx := ownerCtx(orgA.ID, fmt.Sprintf("ua-%d", n))
			if _, err := client.Workspace.Create().
				SetName(fmt.Sprintf("A-%d", n)).
				SetSlug(fmt.Sprintf("a-%d", n)).
				Save(ctx); err != nil {
				errs <- err
				return
			}
			if _, err := client.Workspace.Query().All(ctx); err != nil {
				errs <- err
			}
		}(i)
		go func(n int) {
			defer wg.Done()
			ctx := ownerCtx(orgB.ID, fmt.Sprintf("ub-%d", n))
			if _, err := client.Workspace.Create().
				SetName(fmt.Sprintf("B-%d", n)).
				SetSlug(fmt.Sprintf("b-%d", n)).
				Save(ctx); err != nil {
				errs <- err
				return
			}
			if _, err := client.Workspace.Query().All(ctx); err != nil {
				errs <- err
			}
		}(i)
	}
	wg.Wait()
	close(errs)
	for err := range errs {
		t.Fatalf("concurrent race error: %v", err)
	}
}

func TestOrganizationCrossTenantIsolation(t *testing.T) {
	client, _ := newTestClient(t)
	orgA := seedOrg(t, client, "iso-org-a", false)
	orgB := seedOrg(t, client, "iso-org-b", false)

	ctxA := ownerCtx(orgA.ID, "u-owner-a")
	ctxB := ownerCtx(orgB.ID, "u-owner-b")

	// Missing principal blocked for read, update, and delete on Organization.
	if _, err := client.Organization.Query().All(context.Background()); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired on unauthenticated Organization query, got %v", err)
	}
	if _, err := client.Organization.UpdateOneID(orgA.ID).SetName("NoAuth").Save(context.Background()); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired on unauthenticated Organization update, got %v", err)
	}
	if err := client.Organization.DeleteOneID(orgA.ID).Exec(context.Background()); !errors.Is(err, entmw.ErrTenantRequired) {
		t.Fatalf("expected ErrTenantRequired on unauthenticated Organization delete, got %v", err)
	}

	// Org B query only sees Org B, never Org A.
	orgsForB, err := client.Organization.Query().All(ctxB)
	if err != nil {
		t.Fatalf("Org B query organizations: %v", err)
	}
	if len(orgsForB) != 1 || orgsForB[0].ID != orgB.ID {
		t.Fatalf("expected Org B to see only orgB (%s), got %d rows", orgB.ID, len(orgsForB))
	}
	if _, err := client.Organization.Get(ctxB, orgA.ID); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound when Org B reads Org A, got %v", err)
	}

	// Org B UpdateOneID / DeleteOneID targeting Org A is denied with ErrCrossTenantDenied.
	if _, err := client.Organization.UpdateOneID(orgA.ID).SetName("Hijacked").Save(ctxB); !errors.Is(err, entmw.ErrCrossTenantDenied) {
		t.Fatalf("expected ErrCrossTenantDenied on cross-tenant Organization UpdateOneID, got %v", err)
	}
	if err := client.Organization.DeleteOneID(orgA.ID).Exec(ctxB); !errors.Is(err, entmw.ErrCrossTenantDenied) {
		t.Fatalf("expected ErrCrossTenantDenied on cross-tenant Organization DeleteOneID, got %v", err)
	}

	// Bulk Update / Delete targeting Org A from Org B affects 0 rows.
	updatedCount, err := client.Organization.Update().Where(organization.IDEQ(orgA.ID)).SetName("BulkHijack").Save(ctxB)
	if err != nil || updatedCount != 0 {
		t.Fatalf("expected 0 rows on cross-tenant bulk Organization update, got %d (err=%v)", updatedCount, err)
	}
	deletedCount, err := client.Organization.Delete().Where(organization.IDEQ(orgA.ID)).Exec(ctxB)
	if err != nil || deletedCount != 0 {
		t.Fatalf("expected 0 rows on cross-tenant bulk Organization delete, got %d (err=%v)", deletedCount, err)
	}

	// Verify Org A remains intact.
	checkA, err := client.Organization.Get(ctxA, orgA.ID)
	if err != nil || checkA.Name != "Org iso-org-a" {
		t.Fatalf("Org A should remain untouched: %+v (err=%v)", checkA, err)
	}
}

func TestOrganizationBillingSelfUpgradeBlocked(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "billing-guard-org", false)
	ctxAdmin := roleCtx(o.ID, "u-admin", auth.RoleAdmin)
	ctxOwner := roleCtx(o.ID, "u-owner", auth.RoleOwner)

	// Admin and Owner cannot self-upgrade plan_tier, seat_limit, AddSeatLimit, or stripe_customer_id.
	if _, err := client.Organization.UpdateOneID(o.ID).SetPlanTier("enterprise").Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied on admin SetPlanTier, got %v", err)
	}
	if _, err := client.Organization.UpdateOneID(o.ID).SetSeatLimit(100).Save(ctxOwner); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied on owner SetSeatLimit, got %v", err)
	}
	if _, err := client.Organization.UpdateOneID(o.ID).AddSeatLimit(5).Save(ctxOwner); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied on owner AddSeatLimit, got %v", err)
	}
	if _, err := client.Organization.UpdateOneID(o.ID).SetStripeCustomerID("cus_fake123").Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied on admin SetStripeCustomerID, got %v", err)
	}
	if _, err := client.Organization.Update().Where(organization.IDEQ(o.ID)).SetPlanTier("enterprise").Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied on bulk SetPlanTier, got %v", err)
	}

	// Verified billing mutation context IS permitted to update plan_tier, seat_limit, and stripe_customer_id.
	upgraded, err := client.Organization.UpdateOneID(o.ID).
		SetPlanTier("enterprise").
		SetSeatLimit(50).
		SetStripeCustomerID("cus_verified_123").
		Save(entmw.AllowBillingPlanMutation(ctxAdmin))
	if err != nil {
		t.Fatalf("expected AllowBillingPlanMutation update to succeed, got %v", err)
	}
	if upgraded.PlanTier != "enterprise" || upgraded.SeatLimit != 50 || upgraded.StripeCustomerID != "cus_verified_123" {
		t.Fatalf("unexpected upgraded org: %+v", upgraded)
	}
}

func TestRBACOwnerEscalationAndEntityCoverage(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "rbac-escalation-org", false)

	ctxOwner := roleCtx(o.ID, "u-owner", auth.RoleOwner)
	ctxAdmin := roleCtx(o.ID, "u-admin", auth.RoleAdmin)
	ctxCreator := roleCtx(o.ID, "u-creator", auth.RoleCreator)
	ctxEditor := roleCtx(o.ID, "u-editor", auth.RoleEditor)

	// Seed an owner member and an admin member as Owner.
	ownerMem, err := client.OrgMember.Create().
		SetUserID("u-owner").
		SetRole(orgmember.RoleOwner).
		Save(ctxOwner)
	if err != nil {
		t.Fatalf("create owner member: %v", err)
	}
	adminMem, err := client.OrgMember.Create().
		SetUserID("u-admin").
		SetRole(orgmember.RoleAdmin).
		Save(ctxOwner)
	if err != nil {
		t.Fatalf("create admin member: %v", err)
	}
	ownerInv, err := client.OrgInvite.Create().
		SetEmail("next-owner@studio.test").
		SetRole(orginvite.RoleOwner).
		SetTokenHash("tok-owner-inv-1").
		SetInvitedBy("u-owner").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctxOwner)
	if err != nil {
		t.Fatalf("create owner invite: %v", err)
	}

	// Admin cannot create owner member, promote self to owner, demote owner, or delete owner.
	if _, err := client.OrgMember.Create().
		SetUserID("u-sneaky").
		SetRole(orgmember.RoleOwner).
		Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin creates owner member, got %v", err)
	}
	if _, err := client.OrgMember.UpdateOneID(adminMem.ID).
		SetRole(orgmember.RoleOwner).
		Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin promotes self to owner, got %v", err)
	}
	if _, err := client.OrgMember.UpdateOneID(ownerMem.ID).
		SetRole(orgmember.RoleEditor).
		Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin demotes owner, got %v", err)
	}
	if err := client.OrgMember.DeleteOneID(ownerMem.ID).Exec(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin deletes owner, got %v", err)
	}

	// Admin cannot invite an owner, or modify/delete an existing owner invite.
	if _, err := client.OrgInvite.Create().
		SetEmail("admin-invited-owner@studio.test").
		SetRole(orginvite.RoleOwner).
		SetTokenHash("tok-admin-owner").
		SetInvitedBy("u-admin").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin creates owner invite, got %v", err)
	}
	if _, err := client.OrgInvite.UpdateOneID(ownerInv.ID).
		SetRole(orginvite.RoleEditor).
		Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin modifies owner invite, got %v", err)
	}
	if err := client.OrgInvite.DeleteOneID(ownerInv.ID).Exec(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied when admin deletes owner invite, got %v", err)
	}

	// Workspace: editor blocked on create/update; creator allowed.
	if _, err := client.Workspace.Create().SetName("Editor WS").SetSlug("ed-ws").Save(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor creating Workspace, got %v", err)
	}
	ws, err := client.Workspace.Create().SetName("Creator WS").SetSlug("cr-ws").Save(ctxCreator)
	if err != nil {
		t.Fatalf("expected creator to create Workspace, got %v", err)
	}
	if _, err := client.Workspace.UpdateOneID(ws.ID).SetName("Editor Rename").Save(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor updating Workspace, got %v", err)
	}

	// HandoffPack: editor blocked on create/update/delete; creator allowed.
	if _, err := client.HandoffPack.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-1").
		SetTitle("Pack").
		SetTokenHash("tok-ed-pack").
		SetFilesJSON(`["script.srt"]`).
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor creating HandoffPack, got %v", err)
	}
	pack, err := client.HandoffPack.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-1").
		SetTitle("Creator Pack").
		SetTokenHash("tok-cr-pack").
		SetFilesJSON(`["script.srt"]`).
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctxCreator)
	if err != nil {
		t.Fatalf("expected creator to create HandoffPack, got %v", err)
	}
	if _, err := client.HandoffPack.UpdateOneID(pack.ID).SetTitle("Nope").Save(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor updating HandoffPack, got %v", err)
	}
	if err := client.HandoffPack.DeleteOneID(pack.ID).Exec(ctxEditor); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for editor deleting HandoffPack, got %v", err)
	}

	// ApprovalReview delete requires admin+.
	rev, err := client.ApprovalReview.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-del").
		SetScriptTitle("Deletable").
		SetScriptBody("Body").
		SetScriptSha256("sha-del").
		SetTokenHash("tok-del-rev").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctxCreator)
	if err != nil {
		t.Fatalf("create approval review: %v", err)
	}
	if err := client.ApprovalReview.DeleteOneID(rev.ID).Exec(ctxCreator); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for creator deleting ApprovalReview, got %v", err)
	}
	if err := client.ApprovalReview.DeleteOneID(rev.ID).Exec(ctxAdmin); err != nil {
		t.Fatalf("expected admin to delete unlocked ApprovalReview, got %v", err)
	}

	// AIUsageLedger update/delete requires owner (unless AllowBillingPlanMutation).
	ledger, err := client.AIUsageLedger.Create().
		SetUserID("u-creator").
		SetKind(aiusageledger.KindGenerate).
		SetBillingPeriod("2026-12").
		SetIdempotencyKey("idem-1").
		SetRequestHash("req-hash-1").
		SetModelID("gemini-2.5-flash").
		SetUnitsCharged(1).
		SetHTTPStatus(200).
		Save(ctxCreator)
	if err != nil {
		t.Fatalf("create AIUsageLedger: %v", err)
	}
	if _, err := client.AIUsageLedger.UpdateOneID(ledger.ID).SetUnitsCharged(0).Save(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for admin updating AIUsageLedger, got %v", err)
	}
	if err := client.AIUsageLedger.DeleteOneID(ledger.ID).Exec(ctxAdmin); !errors.Is(err, entmw.ErrRBACDenied) {
		t.Fatalf("expected ErrRBACDenied for admin deleting AIUsageLedger, got %v", err)
	}
	if _, err := client.AIUsageLedger.UpdateOneID(ledger.ID).SetUnitsCharged(2).Save(entmw.AllowBillingPlanMutation(ctxAdmin)); err != nil {
		t.Fatalf("expected AllowBillingPlanMutation to allow AIUsageLedger update, got %v", err)
	}
	if err := client.AIUsageLedger.DeleteOneID(ledger.ID).Exec(ctxOwner); err != nil {
		t.Fatalf("expected owner to delete AIUsageLedger, got %v", err)
	}
}

func TestApprovalLockHardeningAndCrossTenantComments(t *testing.T) {
	client, _ := newTestClient(t)
	orgA := seedOrg(t, client, "lock-hard-a", false)
	orgB := seedOrg(t, client, "lock-hard-b", false)
	ctxA := ownerCtx(orgA.ID, "u-owner-a")
	ctxB := ownerCtx(orgB.ID, "u-owner-b")

	wsA, err := client.Workspace.Create().SetName("WS A").SetSlug("ws-a").Save(ctxA)
	if err != nil {
		t.Fatalf("create wsA: %v", err)
	}

	rev, err := client.ApprovalReview.Create().
		SetWorkspaceID(wsA.ID).
		SetScriptID("scr-1").
		SetScriptTitle("Final Script").
		SetScriptBody("Approved content").
		SetScriptSha256("sha-final").
		SetTokenHash("tok-lock-hard-1").
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctxA)
	if err != nil {
		t.Fatalf("create review: %v", err)
	}

	// Cross-tenant ReviewComment from Org B on Org A's UNLOCKED review is rejected.
	if _, err := client.ReviewComment.Create().
		SetReviewID(rev.ID).
		SetAuthorName("Intruder").
		SetParagraphIndex(0).
		SetBody("Cross-tenant comment").
		Save(ctxB); !errors.Is(err, entmw.ErrCrossTenantDenied) {
		t.Fatalf("expected ErrCrossTenantDenied for cross-tenant ReviewComment on unlocked review, got %v", err)
	}

	// Lock the review.
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).
		SetLocked(true).
		SetApprovedBy("Client Exec").
		SetApprovedAt(time.Now().UTC()).
		Save(ctxA); err != nil {
		t.Fatalf("lock review: %v", err)
	}

	// Cross-tenant ReviewComment on LOCKED review must still return ErrCrossTenantDenied (not leak ErrApprovalLocked).
	if _, err := client.ReviewComment.Create().
		SetReviewID(rev.ID).
		SetAuthorName("Intruder").
		SetParagraphIndex(0).
		SetBody("Probe lock").
		Save(ctxB); !errors.Is(err, entmw.ErrCrossTenantDenied) || errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrCrossTenantDenied without lock oracle, got %v", err)
	}

	// Cross-tenant update/delete on locked review must NOT leak ErrApprovalLocked.
	if err := client.ApprovalReview.DeleteOneID(rev.ID).Exec(ctxB); !ent.IsNotFound(err) || errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected NotFound (no lock oracle) when Org B deletes Org A locked review, got %v", err)
	}

	// Same-tenant locked review cannot be deleted (DeleteOneID or bulk Delete).
	if err := client.ApprovalReview.DeleteOneID(rev.ID).Exec(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on locked ApprovalReview DeleteOneID, got %v", err)
	}
	if _, err := client.ApprovalReview.Delete().Where(approvalreview.IDEQ(rev.ID)).Exec(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on locked ApprovalReview bulk Delete, got %v", err)
	}

	// Locked review forbids mutating script_id, approved_by, approved_at, ClearApprovedAt, token_hash, expires_at.
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetScriptID("scr-tampered").Save(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on script_id change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetApprovedBy("Spoofed").Save(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on approved_by change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetApprovedAt(time.Now().UTC().Add(time.Minute)).Save(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on approved_at change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).ClearApprovedAt().Save(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on ClearApprovedAt, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetTokenHash("tok-tampered").Save(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on token_hash change, got %v", err)
	}
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetExpiresAt(time.Now().UTC().Add(24 * time.Hour)).Save(ctxA); !errors.Is(err, entmw.ErrApprovalLocked) {
		t.Fatalf("expected ErrApprovalLocked on expires_at change, got %v", err)
	}

	// Revoking share link (revoked_at) on locked review remains allowed.
	if _, err := client.ApprovalReview.UpdateOneID(rev.ID).SetRevokedAt(time.Now().UTC()).Save(ctxA); err != nil {
		t.Fatalf("expected revoking share link on locked review to succeed, got %v", err)
	}
}

func TestEnterpriseNDABulkUpdateAndSnakeCaseKeys(t *testing.T) {
	client, _ := newTestClient(t)
	// Start with NDA disabled so a legacy media SyncRecord exists.
	o := seedOrg(t, client, "nda-bulk-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("Studio").SetSlug("studio").Save(ctx)
	if err != nil {
		t.Fatalf("create ws: %v", err)
	}

	mediaRec, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("thumbnail").
		SetRecordID("thumb-1").
		SetPayloadJSON(`{"label":"old"}`).
		Save(ctx)
	if err != nil {
		t.Fatalf("create pre-NDA thumbnail record: %v", err)
	}

	// Enable Enterprise NDA.
	if _, err := client.Organization.UpdateOneID(o.ID).SetEnforceLocalOnlyMedia(true).Save(ctx); err != nil {
		t.Fatalf("enable NDA: %v", err)
	}

	// Bulk SyncRecord.Update() matching a blocked record_type must be rejected under NDA.
	if _, err := client.SyncRecord.Update().
		Where(syncrecord.IDEQ(mediaRec.ID)).
		SetPayloadJSON(`{"label":"updated"}`).
		Save(ctx); !errors.Is(err, entmw.ErrNDALocalOnlyBlocked) {
		t.Fatalf("expected ErrNDALocalOnlyBlocked on bulk SyncRecord update of thumbnail record, got %v", err)
	}

	// snake_case and kebab-case media payload keys must be blocked under NDA.
	for _, payload := range []string{
		`{"thumbnail_base64":"AAAA"}`,
		`{"nested":{"audio_base64":"UklGR"}}`,
		`{"clips":[{"video_data":"001122"}]}`,
		`{"media-bytes":"deadbeef"}`,
		`{"raw_video":"frame0"}`,
	} {
		if _, err := client.SyncRecord.Create().
			SetWorkspaceID(ws.ID).
			SetRecordType("script").
			SetRecordID("scr-" + uuid.NewString()).
			SetPayloadJSON(payload).
			Save(ctx); !errors.Is(err, entmw.ErrNDALocalOnlyBlocked) {
			t.Fatalf("expected ErrNDALocalOnlyBlocked for payload %s, got %v", payload, err)
		}
	}
}

func TestRevisionSeqAtomicAndRegressionGuard(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "rev-atomic-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("WS").SetSlug("ws").Save(ctx)
	if err != nil {
		t.Fatalf("create ws: %v", err)
	}

	rec, err := client.SyncRecord.Create().
		SetWorkspaceID(ws.ID).
		SetRecordType("script").
		SetRecordID("scr-rev-1").
		SetPayloadJSON(`{"v":1}`).
		Save(ctx)
	if err != nil {
		t.Fatalf("create sync record: %v", err)
	}
	if rec.RevisionSeq != 1 {
		t.Fatalf("expected initial revision_seq=1, got %d", rec.RevisionSeq)
	}

	// Negative AddRevisionSeq(-5) on UpdateOne must be overridden to +1 (never regress).
	u1, err := client.SyncRecord.UpdateOneID(rec.ID).
		AddRevisionSeq(-5).
		SetPayloadJSON(`{"v":2}`).
		Save(ctx)
	if err != nil {
		t.Fatalf("update with AddRevisionSeq(-5): %v", err)
	}
	if u1.RevisionSeq != 2 {
		t.Fatalf("expected AddRevisionSeq(-5) overridden to 2, got %d", u1.RevisionSeq)
	}

	// Bulk Update with explicit SetRevisionSeq(1) must be overridden to atomic +1 (never regress).
	if _, err := client.SyncRecord.Update().
		Where(syncrecord.IDEQ(rec.ID)).
		SetRevisionSeq(1).
		SetPayloadJSON(`{"v":3}`).
		Save(ctx); err != nil {
		t.Fatalf("bulk update with SetRevisionSeq(1): %v", err)
	}
	afterBulk1, err := client.SyncRecord.Get(ctx, rec.ID)
	if err != nil || afterBulk1.RevisionSeq != 3 {
		t.Fatalf("expected bulk SetRevisionSeq(1) overridden to 3, got %+v (err=%v)", afterBulk1, err)
	}

	// Bulk Update with AddRevisionSeq(-10) must be overridden to atomic +1.
	if _, err := client.SyncRecord.Update().
		Where(syncrecord.IDEQ(rec.ID)).
		AddRevisionSeq(-10).
		SetPayloadJSON(`{"v":4}`).
		Save(ctx); err != nil {
		t.Fatalf("bulk update with AddRevisionSeq(-10): %v", err)
	}
	afterBulk2, err := client.SyncRecord.Get(ctx, rec.ID)
	if err != nil || afterBulk2.RevisionSeq != 4 {
		t.Fatalf("expected bulk AddRevisionSeq(-10) overridden to 4, got %+v (err=%v)", afterBulk2, err)
	}

	// Explicit positive AddRevisionSeq(3) increments atomically by 3.
	uPos, err := client.SyncRecord.UpdateOneID(rec.ID).
		AddRevisionSeq(3).
		Save(ctx)
	if err != nil || uPos.RevisionSeq != 7 {
		t.Fatalf("expected positive AddRevisionSeq(3) -> 7, got %+v (err=%v)", uPos, err)
	}
}

func TestHandoffPackUpdateAndDeepJSONValidation(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "handoff-deep-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	ws, err := client.Workspace.Create().SetName("WS").SetSlug("ws").Save(ctx)
	if err != nil {
		t.Fatalf("create ws: %v", err)
	}

	// Valid nested files_json and r2_assets_json on Create succeed.
	pack, err := client.HandoffPack.Create().
		SetWorkspaceID(ws.ID).
		SetScriptID("scr-1").
		SetTitle("Good Pack").
		SetTokenHash("tok-deep-good").
		SetFilesJSON(`{"files":[{"filename":"episode1.srt"}]}`).
		SetR2AssetsJSON(`{"assets":[{"filename":"episode1.srt","object_key":"workspaces/ws1/episode1.srt"}]}`).
		SetExpiresAt(time.Now().UTC().Add(time.Hour)).
		Save(ctx)
	if err != nil {
		t.Fatalf("expected valid nested HandoffPack to succeed, got %v", err)
	}

	// Nested traversal inside files_json on UpdateOneID is rejected.
	if _, err := client.HandoffPack.UpdateOneID(pack.ID).
		SetFilesJSON(`{"files":[{"filename":"../../etc/passwd"}]}`).
		Save(ctx); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation on HandoffPack UpdateOneID nested files_json traversal, got %v", err)
	}

	// Nested traversal inside r2_assets_json object_key / objectKey on UpdateOneID is rejected.
	if _, err := client.HandoffPack.UpdateOneID(pack.ID).
		SetR2AssetsJSON(`{"assets":[{"object_key":"workspaces/ws1/../../etc/passwd"}]}`).
		Save(ctx); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation on HandoffPack UpdateOneID r2_assets_json traversal, got %v", err)
	}
	if _, err := client.HandoffPack.UpdateOneID(pack.ID).
		SetR2AssetsJSON(`{"nested":{"items":[{"objectKey":"/etc/shadow"}]}}`).
		Save(ctx); !errors.Is(err, entmw.ErrInvalidMutation) {
		t.Fatalf("expected ErrInvalidMutation on HandoffPack UpdateOneID absolute objectKey, got %v", err)
	}
}

func TestAutoAuditZeroRowSuppressionAndOrgDelete(t *testing.T) {
	client, _ := newTestClient(t)
	o := seedOrg(t, client, "audit-zero-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	// Deleting nonexistent BrandKit returns NotFound and emits 0 audit events.
	if err := client.BrandKit.DeleteOneID("nonexistent-kit-id").Exec(ctx); !ent.IsNotFound(err) {
		t.Fatalf("expected NotFound deleting nonexistent BrandKit, got %v", err)
	}
	// Bulk update matching 0 ApprovalReviews emits 0 audit events.
	n, err := client.ApprovalReview.Update().
		Where(approvalreview.IDEQ("nonexistent-rev")).
		SetScriptTitle("Ghost").
		Save(ctx)
	if err != nil || n != 0 {
		t.Fatalf("expected 0 rows updated, got %d (err=%v)", n, err)
	}

	events, err := client.OrgAuditEvent.Query().All(ctx)
	if err != nil {
		t.Fatalf("query audit events: %v", err)
	}
	if len(events) != 0 {
		t.Fatalf("expected 0 audit events for zero-row ops, got %d: %+v", len(events), events)
	}

	// Organization delete succeeds cleanly without writing a post-delete dangling audit row.
	if err := client.Organization.DeleteOneID(o.ID).Exec(ctx); err != nil {
		t.Fatalf("delete organization: %v", err)
	}
	postDelEvents, err := client.OrgAuditEvent.Query().
		Where(orgauditevent.OrgIDEQ(o.ID)).
		All(entmw.SkipTenantIsolation(context.Background()))
	if err != nil {
		t.Fatalf("query post-delete audit events: %v", err)
	}
	if len(postDelEvents) != 0 {
		t.Fatalf("expected 0 post-delete org audit events for deleted org, got %d", len(postDelEvents))
	}
}

func TestHTTPPrincipalMiddlewareRequestIDSanitizationAndRemoteAddrIP(t *testing.T) {
	stripeSecret := "sk_live_" + "51NtestSecretKeyValue99999"
	cases := []struct {
		name  string
		rawID string
	}{
		{name: "secret_key", rawID: stripeSecret},
		{name: "crlf_injection", rawID: "req-1\r\nX-Injected: true"},
		{name: "path_traversal", rawID: "../../etc/passwd"},
		{name: "too_long", rawID: strings.Repeat("a", 129)},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var gotReqID string
			var gotPrincipal entmw.Principal
			h := entmw.HTTPPrincipalMiddleware(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				gotReqID = entmw.RequestIDFromContext(r.Context())
				gotPrincipal, _ = entmw.PrincipalFromContext(r.Context())
				w.WriteHeader(http.StatusOK)
			}))

			req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
			req.RemoteAddr = "203.0.113.42:54321"
			req.Header.Set("X-Forwarded-For", "198.51.100.99, 10.0.0.1")
			req.Header.Set("X-Request-ID", tc.rawID)
			req = req.WithContext(auth.WithPrincipal(req.Context(), auth.Principal{
				UserID: "usr-1",
				Email:  "host@studio.test",
				OrgID:  "org-1",
				Role:   auth.RoleOwner,
			}))

			rr := httptest.NewRecorder()
			h.ServeHTTP(rr, req)

			if gotReqID == tc.rawID || strings.Contains(gotReqID, "sk_live_") {
				t.Fatalf("hostile X-Request-ID was not sanitized: %q", gotReqID)
			}
			if _, err := uuid.Parse(gotReqID); err != nil {
				t.Fatalf("expected sanitized fallback UUID, got %q (err=%v)", gotReqID, err)
			}
			if gotPrincipal.RequestID != gotReqID {
				t.Fatalf("expected principal.RequestID=%q to match context request ID=%q", gotPrincipal.RequestID, gotReqID)
			}

			// Verify IPHash comes strictly from RemoteAddr (203.0.113.42), NOT spoofed X-Forwarded-For.
			wantSum := sha256.Sum256([]byte("203.0.113.42"))
			wantHash := hex.EncodeToString(wantSum[:])
			if gotPrincipal.IPHash != wantHash {
				t.Fatalf("expected IPHash from RemoteAddr (%s), got %s", wantHash, gotPrincipal.IPHash)
			}
		})
	}
}

func TestBrandKitDeleteSlotReuseAndQueryLimitSkip(t *testing.T) {
	// Configure a strict DefaultQueryLimit (5) < MaxBrandKitsPerOrg (16) to verify
	// EntOrgStore internal queries are never silently truncated by QueryLimitGuard.
	client, _ := newTestClient(t, entmw.Config{
		Logger:            zap.NewNop(),
		DefaultQueryLimit: 5,
		MaxQueryLimit:     8,
	})
	store := entmw.NewEntOrgStore(client)
	svc := org.NewService(store)

	ctx := context.Background()
	owner := auth.Principal{UserID: "usr-slot-owner", Email: "slot-owner@studio.test"}

	created, err := svc.CreateOrg(ctx, owner, org.CreateOrgRequest{
		Name: "Slot Studio",
		Slug: "slot-studio",
	}, "iphash-slot")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	orgID := created.Organization.ID

	// Create all 16 brand kits (slots 0..15).
	kits := make([]org.BrandKit, 0, org.MaxBrandKitsPerOrg)
	for i := range org.MaxBrandKitsPerOrg {
		k, err := svc.CreateBrandKit(ctx, owner, orgID, org.CreateBrandKitRequest{
			Name: fmt.Sprintf("Channel %02d", i),
		}, "iphash-slot")
		if err != nil {
			t.Fatalf("CreateBrandKit #%d: %v", i, err)
		}
		if k.SlotIndex != i {
			t.Fatalf("expected slot %d, got %d", i, k.SlotIndex)
		}
		kits = append(kits, k)
	}

	// 17th brand kit fails with ErrBrandKitLimitReached.
	if _, err := svc.CreateBrandKit(ctx, owner, orgID, org.CreateBrandKitRequest{
		Name: "Overflow Channel",
	}, "iphash-slot"); !errors.Is(err, org.ErrBrandKitLimitReached) {
		t.Fatalf("expected ErrBrandKitLimitReached on 17th brand kit, got %v", err)
	}

	// ListBrandKits returns all 16 kits (not truncated to DefaultQueryLimit=5).
	listed, err := store.ListBrandKits(ctx, orgID)
	if err != nil || len(listed) != org.MaxBrandKitsPerOrg {
		t.Fatalf("expected %d listed brand kits, got %d (err=%v)", org.MaxBrandKitsPerOrg, len(listed), err)
	}

	// Hard-delete slot 3 via DeleteBrandKit and verify slot 3 is immediately reusable.
	if err := store.DeleteBrandKit(ctx, orgID, kits[3].ID); err != nil {
		t.Fatalf("DeleteBrandKit(slot 3): %v", err)
	}
	reused, err := svc.CreateBrandKit(ctx, owner, orgID, org.CreateBrandKitRequest{
		Name: "Reused Slot 3",
	}, "iphash-slot")
	if err != nil {
		t.Fatalf("CreateBrandKit after DeleteBrandKit: %v", err)
	}
	if reused.SlotIndex != 3 {
		t.Fatalf("expected deleted slot 3 to be reused, got slot %d", reused.SlotIndex)
	}

	// Upgrade to 20 seats, add 10 more members (11 total > DefaultQueryLimit=5), verify batched ListMembers.
	if _, err := svc.ApplyBillingPlan(ctx, orgID, "enterprise", 20); err != nil {
		t.Fatalf("ApplyBillingPlan: %v", err)
	}
	for i := range 10 {
		if _, err := svc.UpsertMember(ctx, owner, orgID, org.UpsertMemberRequest{
			UserID:      fmt.Sprintf("usr-mem-%02d", i),
			Email:       fmt.Sprintf("mem%02d@studio.test", i),
			DisplayName: fmt.Sprintf("Member %02d", i),
			Role:        auth.RoleEditor,
		}, "iphash-slot"); err != nil {
			t.Fatalf("UpsertMember %d: %v", i, err)
		}
	}
	members, err := store.ListMembers(ctx, orgID)
	if err != nil || len(members) != 11 {
		t.Fatalf("expected all 11 members (untruncated), got %d (err=%v)", len(members), err)
	}
	if members[len(members)-1].DisplayName == "" || members[len(members)-1].Email == "" {
		t.Fatalf("expected batched User hydration for members, got %+v", members[len(members)-1])
	}

	// Create 7 total orgs for owner (> DefaultQueryLimit=5) and verify batched ListOrgsForUser.
	for i := range 6 {
		if _, err := svc.CreateOrg(ctx, owner, org.CreateOrgRequest{
			Name: fmt.Sprintf("Extra Studio %d", i),
			Slug: fmt.Sprintf("extra-studio-%d", i),
		}, "iphash-slot"); err != nil {
			t.Fatalf("CreateOrg extra %d: %v", i, err)
		}
	}
	allOrgs, err := store.ListOrgsForUser(ctx, owner.UserID)
	if err != nil || len(allOrgs) != 7 {
		t.Fatalf("expected all 7 orgs (untruncated), got %d (err=%v)", len(allOrgs), err)
	}
	for _, m := range allOrgs {
		if m.DefaultWorkspaceID == "" {
			t.Fatalf("expected DefaultWorkspaceID hydrated for org %s", m.Organization.ID)
		}
	}

	// Single-use invite cannot be redeemed twice.
	inv, err := svc.CreateInvite(ctx, owner, orgID, org.CreateInviteRequest{
		Email: "replay@studio.test",
		Role:  auth.RoleCreator,
	}, "iphash-slot")
	if err != nil {
		t.Fatalf("CreateInvite: %v", err)
	}
	invitee := auth.Principal{UserID: "usr-replay-1", Email: "replay@studio.test"}
	if _, err := svc.AcceptInvite(ctx, invitee, inv.Token, "iphash-r1"); err != nil {
		t.Fatalf("first AcceptInvite: %v", err)
	}
	if _, err := svc.AcceptInvite(ctx, invitee, inv.Token, "iphash-r2"); !errors.Is(err, org.ErrInviteExpired) && !errors.Is(err, org.ErrConflict) {
		t.Fatalf("expected ErrInviteExpired or ErrConflict on invite replay, got %v", err)
	}
}

func TestPanicRecoveryInterceptorAndErrorMetrics(t *testing.T) {
	client, reg := newTestClient(t)
	o := seedOrg(t, client, "panic-interceptor-org", false)
	ctx := ownerCtx(o.ID, "u-owner")

	googleSecret := "AIza" + "SyDummyQueryPanicSecret1234567890"
	type panicQueryKey struct{}

	// Register an inner query interceptor that panics when the sentinel context key is present.
	client.Workspace.Intercept(ent.InterceptFunc(func(next ent.Querier) ent.Querier {
		return ent.QuerierFunc(func(ctx context.Context, q ent.Query) (ent.Value, error) {
			if ctx.Value(panicQueryKey{}) != nil {
				panic("query exploded with " + googleSecret)
			}
			return next.Query(ctx, q)
		})
	}))

	panicCtx := context.WithValue(ctx, panicQueryKey{}, true)
	_, err := client.Workspace.Query().All(panicCtx)
	if err == nil {
		t.Fatalf("expected recovered error from panicking query interceptor")
	}
	if strings.Contains(err.Error(), "AIza") {
		t.Fatalf("recovered query panic error must redact secrets, got %q", err.Error())
	}

	families, err := reg.Gather()
	if err != nil {
		t.Fatalf("gather prometheus metrics: %v", err)
	}

	var sawQueryPanic, sawQueryErrorStatus bool
	for _, mf := range families {
		switch mf.GetName() {
		case "dante_ent_panics_total":
			for _, m := range mf.GetMetric() {
				labels := map[string]string{}
				for _, lp := range m.GetLabel() {
					labels[lp.GetName()] = lp.GetValue()
				}
				if labels["entity"] == ent.TypeWorkspace && m.GetCounter().GetValue() >= 1 {
					sawQueryPanic = true
				}
			}
		case "dante_ent_operations_total":
			for _, m := range mf.GetMetric() {
				labels := map[string]string{}
				for _, lp := range m.GetLabel() {
					labels[lp.GetName()] = lp.GetValue()
				}
				if labels["entity"] == ent.TypeWorkspace && labels["status"] == "error" && m.GetCounter().GetValue() >= 1 {
					sawQueryErrorStatus = true
				}
			}
		}
	}
	if !sawQueryPanic {
		t.Fatalf("expected dante_ent_panics_total{entity=Workspace} >= 1")
	}
	if !sawQueryErrorStatus {
		t.Fatalf("expected dante_ent_operations_total{entity=Workspace,status=error} >= 1 after PanicRecoveryInterceptor")
	}
}

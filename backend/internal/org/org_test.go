// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package org

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/mux"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
)

// Compile-time Store conformance checks.
var (
	_ Store = (*MemoryStore)(nil)
	_ Store = (*PostgresStore)(nil)
)

type staticVerifier struct {
	principals map[string]auth.Principal
}

func (s staticVerifier) VerifyToken(_ context.Context, rawToken string) (auth.Principal, error) {
	p, ok := s.principals[rawToken]
	if !ok {
		return auth.Principal{}, auth.ErrInvalidSignature
	}
	p.Token = rawToken
	return p, nil
}

func newTestRouter(t *testing.T) (*mux.Router, *Service, staticVerifier) {
	t.Helper()
	store := NewMemoryStore()
	svc := NewService(store)
	handler := NewHandler(svc)

	verifier := staticVerifier{
		principals: map[string]auth.Principal{
			"tok-owner": {
				UserID: "user-owner",
				Email:  "owner@studio.test",
				Role:   auth.RoleOwner,
			},
			"tok-admin": {
				UserID: "user-admin",
				Email:  "admin@studio.test",
				Role:   auth.RoleAdmin,
			},
			"tok-creator": {
				UserID: "user-creator",
				Email:  "creator@studio.test",
				Role:   auth.RoleCreator,
			},
			"tok-editor": {
				UserID: "user-editor",
				Email:  "editor@studio.test",
				Role:   auth.RoleEditor,
			},
			"tok-outsider": {
				UserID: "user-outsider",
				Email:  "outsider@other.test",
				Role:   auth.RoleOwner,
			},
			"tok-invitee": {
				UserID: "user-invitee",
				Email:  "invitee@studio.test",
			},
		},
	}

	router := mux.NewRouter()
	handler.RegisterRoutes(router, auth.RequireAuth(verifier))
	return router, svc, verifier
}

func doJSONReq(t *testing.T, router http.Handler, method, path, token string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if raw, ok := body.(string); ok {
			buf.WriteString(raw)
		} else {
			if err := json.NewEncoder(&buf).Encode(body); err != nil {
				t.Fatalf("encode body: %v", err)
			}
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	req.Header.Set("Content-Type", "application/json")
	req.RemoteAddr = "203.0.113.10:44321"
	rr := httptest.NewRecorder()
	router.ServeHTTP(rr, req)

	if got := rr.Header().Get("X-Content-Type-Options"); got != "nosniff" {
		t.Fatalf("%s %s missing X-Content-Type-Options: nosniff (got %q)", method, path, got)
	}
	if got := rr.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("%s %s missing Cache-Control: no-store (got %q)", method, path, got)
	}
	return rr
}

func TestOrgFullHTTPWorkflowRBACSecurityBrandKitsAndAudit(t *testing.T) {
	t.Parallel()

	router, svc, _ := newTestRouter(t)

	// 1. Unauthenticated request -> 401.
	rr := doJSONReq(t, router, http.MethodGet, "/v1/orgs", "", nil)
	if rr.Code != http.StatusUnauthorized {
		t.Fatalf("unauthenticated GET /v1/orgs = %d, want 401", rr.Code)
	}

	// 2. Public CreateOrg MUST reject self-granting paid plan tiers or seat limits > 1 with 403.
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs", "tok-owner", CreateOrgRequest{
		Name:     "Free Enterprise Attempt",
		Slug:     "free-enterprise-attempt",
		PlanTier: "enterprise",
	})
	if rr.Code != http.StatusForbidden {
		t.Fatalf("POST /v1/orgs with enterprise tier = %d, want 403", rr.Code)
	}
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs", "tok-owner", CreateOrgRequest{
		Name:      "Free Seats Attempt",
		Slug:      "free-seats-attempt",
		SeatLimit: 50,
	})
	if rr.Code != http.StatusForbidden {
		t.Fatalf("POST /v1/orgs with seat_limit=50 = %d, want 403", rr.Code)
	}

	// Owner creates a Free org (1 seat) and server-side billing provisions Studio (10 seats).
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs", "tok-owner", CreateOrgRequest{
		Name: "Playbook Studios",
		Slug: "playbook-studios",
	})
	if rr.Code != http.StatusCreated {
		t.Fatalf("POST /v1/orgs = %d body=%s, want 201", rr.Code, rr.Body.String())
	}
	var created OrgMembership
	if err := json.Unmarshal(rr.Body.Bytes(), &created); err != nil {
		t.Fatalf("unmarshal created org: %v", err)
	}
	orgID := created.Organization.ID
	if orgID == "" || created.DefaultWorkspaceID == "" || created.Role != auth.RoleOwner ||
		created.Organization.PlanTier != "free" || created.Organization.SeatLimit != 1 {
		t.Fatalf("unexpected created org membership: %+v", created)
	}
	upgraded, err := svc.ApplyBillingPlan(context.Background(), orgID, "studio", 0)
	if err != nil || upgraded.PlanTier != "studio" || upgraded.SeatLimit != 10 {
		t.Fatalf("ApplyBillingPlan(studio): got %+v err=%v", upgraded, err)
	}

	// Duplicate slug rejected with 409.
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs", "tok-owner", CreateOrgRequest{
		Name: "Duplicate",
		Slug: "playbook-studios",
	})
	if rr.Code != http.StatusConflict {
		t.Fatalf("duplicate slug POST /v1/orgs = %d, want 409", rr.Code)
	}

	// 3. List orgs returns the newly created org for owner, empty for outsider.
	rr = doJSONReq(t, router, http.MethodGet, "/v1/orgs", "tok-owner", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("GET /v1/orgs = %d, want 200", rr.Code)
	}
	var listResp struct {
		Orgs []OrgMembership `json:"orgs"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &listResp); err != nil {
		t.Fatalf("unmarshal org list: %v", err)
	}
	if len(listResp.Orgs) != 1 || listResp.Orgs[0].Organization.ID != orgID {
		t.Fatalf("unexpected org list: %+v", listResp.Orgs)
	}

	// 4. Add admin, creator, and editor members.
	for _, m := range []UpsertMemberRequest{
		{UserID: "user-admin", Email: "admin@studio.test", DisplayName: "Admin", Role: auth.RoleAdmin},
		{UserID: "user-creator", Email: "creator@studio.test", DisplayName: "Creator", Role: auth.RoleCreator},
		{UserID: "user-editor", Email: "editor@studio.test", DisplayName: "Editor", Role: auth.RoleEditor},
	} {
		rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/members", "tok-owner", m)
		if rr.Code != http.StatusOK {
			t.Fatalf("POST member %s = %d body=%s", m.UserID, rr.Code, rr.Body.String())
		}
	}

	// Outsider with RoleOwner claim on JWT still gets 403 because authoritative org membership is checked!
	rr = doJSONReq(t, router, http.MethodGet, "/v1/orgs/"+orgID+"/members", "tok-outsider", nil)
	if rr.Code != http.StatusForbidden {
		t.Fatalf("outsider GET members = %d, want 403", rr.Code)
	}

	// Admin cannot promote someone to owner or remove an owner.
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/members", "tok-admin", UpsertMemberRequest{
		UserID: "user-editor",
		Email:  "editor@studio.test",
		Role:   auth.RoleOwner,
	})
	if rr.Code != http.StatusForbidden {
		t.Fatalf("admin granting owner = %d, want 403", rr.Code)
	}
	rr = doJSONReq(t, router, http.MethodDelete, "/v1/orgs/"+orgID+"/members?user_id=user-owner", "tok-admin", nil)
	if rr.Code != http.StatusForbidden {
		t.Fatalf("admin deleting owner = %d, want 403", rr.Code)
	}

	// Last owner cannot be removed even by themselves -> 409.
	rr = doJSONReq(t, router, http.MethodDelete, "/v1/orgs/"+orgID+"/members?user_id=user-owner", "tok-owner", nil)
	if rr.Code != http.StatusConflict {
		t.Fatalf("deleting last owner = %d, want 409", rr.Code)
	}

	// 5. Enterprise NDA security policy GET/PATCH.
	rr = doJSONReq(t, router, http.MethodGet, "/v1/orgs/"+orgID+"/security", "tok-editor", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("editor GET security = %d, want 200", rr.Code)
	}
	trueVal := true
	falseVal := false
	// Editor cannot PATCH security -> 403.
	rr = doJSONReq(t, router, http.MethodPatch, "/v1/orgs/"+orgID+"/security", "tok-editor", UpdateSecurityPolicyRequest{
		EnforceLocalOnlyMedia: &trueVal,
	})
	if rr.Code != http.StatusForbidden {
		t.Fatalf("editor PATCH security = %d, want 403", rr.Code)
	}
	// Admin can PATCH NDA flags -> 200.
	rr = doJSONReq(t, router, http.MethodPatch, "/v1/orgs/"+orgID+"/security", "tok-admin", UpdateSecurityPolicyRequest{
		EnforceLocalOnlyMedia: &trueVal,
		AllowHostedAI:         &falseVal,
	})
	if rr.Code != http.StatusOK {
		t.Fatalf("admin PATCH security = %d body=%s, want 200", rr.Code, rr.Body.String())
	}
	var secPolicy SecurityPolicy
	if err := json.Unmarshal(rr.Body.Bytes(), &secPolicy); err != nil {
		t.Fatalf("unmarshal security policy: %v", err)
	}
	if !secPolicy.EnforceLocalOnlyMedia || secPolicy.AllowHostedAI {
		t.Fatalf("unexpected security policy: %+v", secPolicy)
	}

	// 6. Invites creation + acceptance + single-use replay rejection.
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/invites", "tok-admin", CreateInviteRequest{
		Email: "invitee@studio.test",
		Role:  auth.RoleCreator,
	})
	if rr.Code != http.StatusCreated {
		t.Fatalf("POST invite = %d body=%s, want 201", rr.Code, rr.Body.String())
	}
	var createdInv CreatedInvite
	if err := json.Unmarshal(rr.Body.Bytes(), &createdInv); err != nil {
		t.Fatalf("unmarshal invite: %v", err)
	}
	if createdInv.Token == "" || strings.Contains(rr.Body.String(), "token_hash") {
		t.Fatalf("invite response invalid or leaked token_hash: %s", rr.Body.String())
	}

	acceptedMember, err := svc.AcceptInvite(context.Background(), auth.Principal{
		UserID: "user-invitee",
		Email:  "invitee@studio.test",
	}, createdInv.Token, "iphash")
	if err != nil {
		t.Fatalf("AcceptInvite failed: %v", err)
	}
	if acceptedMember.Role != auth.RoleCreator {
		t.Fatalf("accepted role = %s, want creator", acceptedMember.Role)
	}
	// Replaying the same invite token must fail with ErrInviteExpired.
	if _, err := svc.AcceptInvite(context.Background(), auth.Principal{UserID: "user-other", Email: "invitee@studio.test"}, createdInv.Token, "iphash"); !errors.Is(err, ErrInviteExpired) {
		t.Fatalf("expected ErrInviteExpired on replay, got %v", err)
	}

	// 7. Brand Kits: admin+ RBAC, INV-17 secret rejection + 16-kit cap enforcement.
	// Editor and Creator cannot create brand kits -> 403.
	for _, tok := range []string{"tok-editor", "tok-creator"} {
		rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/brand-kits", tok, CreateBrandKitRequest{
			Name: "Unauthorized Kit",
		})
		if rr.Code != http.StatusForbidden {
			t.Fatalf("%s POST brand kit = %d, want 403", tok, rr.Code)
		}
	}

	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/brand-kits", "tok-admin", CreateBrandKitRequest{
		Name:       "Main Channel",
		VoiceNotes: "Use key " + "AIza" + "SyD4ExampleKey1234567890abcdefghijk",
	})
	if rr.Code != http.StatusBadRequest {
		t.Fatalf("brand kit with secret = %d, want 400", rr.Code)
	}

	for i := range MaxBrandKitsPerOrg {
		rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/brand-kits", "tok-admin", CreateBrandKitRequest{
			Name:          fmt.Sprintf("Channel %d", i+1),
			ChannelHandle: fmt.Sprintf("@channel%d", i+1),
		})
		if rr.Code != http.StatusCreated {
			t.Fatalf("POST brand kit #%d = %d body=%s, want 201", i+1, rr.Code, rr.Body.String())
		}
	}
	// 17th brand kit must fail with 409 Conflict.
	rr = doJSONReq(t, router, http.MethodPost, "/v1/orgs/"+orgID+"/brand-kits", "tok-admin", CreateBrandKitRequest{
		Name: "Channel 17",
	})
	if rr.Code != http.StatusConflict {
		t.Fatalf("17th brand kit = %d, want 409", rr.Code)
	}

	rr = doJSONReq(t, router, http.MethodGet, "/v1/orgs/"+orgID+"/brand-kits", "tok-editor", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("GET brand kits = %d, want 200", rr.Code)
	}
	var bkResp struct {
		BrandKits []BrandKit `json:"brand_kits"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &bkResp); err != nil {
		t.Fatalf("unmarshal brand kits: %v", err)
	}
	if len(bkResp.BrandKits) != MaxBrandKitsPerOrg {
		t.Fatalf("brand kit count = %d, want %d", len(bkResp.BrandKits), MaxBrandKitsPerOrg)
	}

	// 8. Delete member via DELETE /v1/orgs/{orgId}/members.
	rr = doJSONReq(t, router, http.MethodDelete, "/v1/orgs/"+orgID+"/members?user_id=user-editor", "tok-admin", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("DELETE member = %d body=%s, want 200", rr.Code, rr.Body.String())
	}

	// 9. Audit logs: creator cannot view (403); admin can view all mutations & raw invite token never appears.
	rr = doJSONReq(t, router, http.MethodGet, "/v1/orgs/"+orgID+"/audit-logs", "tok-creator", nil)
	if rr.Code != http.StatusForbidden {
		t.Fatalf("creator GET audit-logs = %d, want 403", rr.Code)
	}

	rr = doJSONReq(t, router, http.MethodGet, "/v1/orgs/"+orgID+"/audit-logs?limit=100", "tok-admin", nil)
	if rr.Code != http.StatusOK {
		t.Fatalf("admin GET audit-logs = %d, want 200", rr.Code)
	}
	if strings.Contains(rr.Body.String(), createdInv.Token) {
		t.Fatalf("raw invite token leaked into audit log response!")
	}
	var auditResp struct {
		AuditLogs []AuditEvent `json:"audit_logs"`
	}
	if err := json.Unmarshal(rr.Body.Bytes(), &auditResp); err != nil {
		t.Fatalf("unmarshal audit logs: %v", err)
	}
	// Expected events: 1 org.created + 3 upserts + 1 security.updated + 1 invite.created + 1 invite.accepted + 16 brand_kits + 1 member.removed = 24.
	if len(auditResp.AuditLogs) != 24 {
		t.Fatalf("audit log count = %d, want 24", len(auditResp.AuditLogs))
	}
	actions := make(map[string]int)
	for _, ev := range auditResp.AuditLogs {
		actions[ev.Action]++
	}
	for _, wantAction := range []string{
		"org.created",
		"org.member.upserted",
		"org.security.updated",
		"org.invite.created",
		"org.invite.accepted",
		"org.brand_kit.created",
		"org.member.removed",
	} {
		if actions[wantAction] == 0 {
			t.Fatalf("missing expected audit action %q in %v", wantAction, actions)
		}
	}
}

func TestRequestBodyMaxBytesCap64KiB(t *testing.T) {
	t.Parallel()

	router, _, _ := newTestRouter(t)

	oversizedBody := `{"name":"` + strings.Repeat("x", 70*1024) + `","slug":"oversized-org"}`
	rr := doJSONReq(t, router, http.MethodPost, "/v1/orgs", "tok-owner", oversizedBody)
	if rr.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized POST /v1/orgs = %d body=%s, want 413", rr.Code, rr.Body.String())
	}
}

func TestConcurrentBrandKitCapRaceSafe(t *testing.T) {
	t.Parallel()

	store := NewMemoryStore()
	svc := NewService(store)
	owner := auth.Principal{UserID: "user-owner", Email: "owner@race.test", Role: auth.RoleOwner}

	created, err := svc.CreateOrg(context.Background(), owner, CreateOrgRequest{
		Name: "Race Org",
		Slug: "race-org",
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	orgID := created.Organization.ID

	const totalAttempts = 32
	var wg sync.WaitGroup
	var succeeded atomic.Int32
	var capRejected atomic.Int32
	errCh := make(chan error, totalAttempts)

	for i := range totalAttempts {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			_, createErr := svc.CreateBrandKit(context.Background(), owner, orgID, CreateBrandKitRequest{
				Name: fmt.Sprintf("Kit %d", idx),
			}, "iphash")
			switch {
			case createErr == nil:
				succeeded.Add(1)
			case errors.Is(createErr, ErrBrandKitLimitReached):
				capRejected.Add(1)
			default:
				errCh <- createErr
			}
		}(i)
	}
	wg.Wait()
	close(errCh)

	for unexpected := range errCh {
		t.Fatalf("unexpected concurrent error: %v", unexpected)
	}
	if succeeded.Load() != MaxBrandKitsPerOrg {
		t.Fatalf("succeeded = %d, want %d", succeeded.Load(), MaxBrandKitsPerOrg)
	}
	if capRejected.Load() != totalAttempts-MaxBrandKitsPerOrg {
		t.Fatalf("capRejected = %d, want %d", capRejected.Load(), totalAttempts-MaxBrandKitsPerOrg)
	}

	kits, err := svc.ListBrandKits(context.Background(), owner, orgID)
	if err != nil {
		t.Fatalf("ListBrandKits: %v", err)
	}
	if len(kits) != MaxBrandKitsPerOrg {
		t.Fatalf("stored kits = %d, want %d", len(kits), MaxBrandKitsPerOrg)
	}
	for i, k := range kits {
		if k.SlotIndex != i {
			t.Fatalf("kit[%d].SlotIndex = %d, want %d", i, k.SlotIndex, i)
		}
	}
}

func TestInviteSecurityEmailMatchLastOwnerAndNDAWorkspaceLookup(t *testing.T) {
	t.Parallel()

	store := NewMemoryStore()
	svc := NewService(store)
	owner := auth.Principal{UserID: "u-owner", Email: "owner@acme.test", Role: auth.RoleOwner}

	created, err := svc.CreateOrg(context.Background(), owner, CreateOrgRequest{
		Name: "Acme Media",
		Slug: "acme-media",
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	orgID := created.Organization.ID
	wsID := created.DefaultWorkspaceID

	// Upgrade via "pro" alias -> canonical "creator_pro" with 3 seats.
	proOrg, err := svc.ApplyBillingPlan(context.Background(), orgID, "pro", 0)
	if err != nil || proOrg.PlanTier != "creator_pro" || proOrg.SeatLimit != 3 {
		t.Fatalf("ApplyBillingPlan(pro): got %+v err=%v", proOrg, err)
	}

	// Invite with huge ExpiresHours MUST NOT overflow time.Duration.
	inv, err := svc.CreateInvite(context.Background(), owner, orgID, CreateInviteRequest{
		Email:        "guest@acme.test",
		Role:         auth.RoleEditor,
		ExpiresHours: math.MaxInt,
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateInvite huge hours: %v", err)
	}
	if !inv.Invite.ExpiresAt.After(inv.Invite.CreatedAt) || inv.Invite.ExpiresAt.Sub(inv.Invite.CreatedAt) > MaxInviteTTL+time.Second {
		t.Fatalf("expected ExpiresAt clamped to MaxInviteTTL, got %v", inv.Invite.ExpiresAt.Sub(inv.Invite.CreatedAt))
	}

	// Empty email or mismatched email MUST fail with ErrForbidden (prevents invite hijacking).
	if _, err := svc.AcceptInvite(context.Background(), auth.Principal{UserID: "u-hijack"}, inv.Token, "iphash"); !errors.Is(err, ErrForbidden) {
		t.Fatalf("expected ErrForbidden for empty email, got %v", err)
	}
	if _, err := svc.AcceptInvite(context.Background(), auth.Principal{UserID: "u-hijack", Email: "evil@attacker.test"}, inv.Token, "iphash"); !errors.Is(err, ErrForbidden) {
		t.Fatalf("expected ErrForbidden for wrong email, got %v", err)
	}

	// Matching email (case-insensitive) succeeds.
	if _, err := svc.AcceptInvite(context.Background(), auth.Principal{UserID: "u-guest", Email: "GUEST@ACME.TEST"}, inv.Token, "iphash"); err != nil {
		t.Fatalf("expected matching email to accept invite, got %v", err)
	}

	// Last-owner demotion via invite MUST fail with ErrLastOwnerProtected.
	ownerDemoteInv, err := svc.CreateInvite(context.Background(), owner, orgID, CreateInviteRequest{
		Email: "owner@acme.test",
		Role:  auth.RoleEditor,
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateInvite owner demote: %v", err)
	}
	if _, err := svc.AcceptInvite(context.Background(), owner, ownerDemoteInv.Token, "iphash"); !errors.Is(err, ErrLastOwnerProtected) {
		t.Fatalf("expected ErrLastOwnerProtected when sole owner accepts non-owner invite, got %v", err)
	}

	// Workspace -> Org NDA lookup (default false, then true after PATCH, and error on unknown workspace).
	enabled, err := svc.IsLocalOnlyNDAEnabledForWorkspace(context.Background(), wsID)
	if err != nil || enabled {
		t.Fatalf("expected NDA=false err=nil for workspace, got %v err=%v", enabled, err)
	}
	trueVal := true
	if _, err := svc.UpdateSecurityPolicy(context.Background(), owner, orgID, UpdateSecurityPolicyRequest{
		EnforceLocalOnlyMedia: &trueVal,
	}, "iphash"); err != nil {
		t.Fatalf("UpdateSecurityPolicy: %v", err)
	}
	enabled, err = svc.IsLocalOnlyNDAEnabledForWorkspace(context.Background(), wsID)
	if err != nil || !enabled {
		t.Fatalf("expected NDA=true err=nil via workspaceID, got %v err=%v", enabled, err)
	}
	enabledByOrg, err := svc.IsLocalOnlyNDAEnabledForWorkspace(context.Background(), orgID)
	if err != nil || !enabledByOrg {
		t.Fatalf("expected NDA=true err=nil via orgID fallback, got %v err=%v", enabledByOrg, err)
	}
	if _, err := svc.IsLocalOnlyNDAEnabledForWorkspace(context.Background(), "unknown-ws"); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound for unknown workspace (fail closed), got %v", err)
	}
}

func TestSyncExternalMemberRoleAndRemoved(t *testing.T) {
	t.Parallel()

	ctx := context.Background()
	svc := NewService(NewMemoryStore())
	if err := svc.SyncExternalOrg(ctx, "org-ext-1", "ext-studio", "Ext Studio", "usr-1", "owner@ext.test", "Owner"); err != nil {
		t.Fatalf("SyncExternalOrg: %v", err)
	}

	// Reject empty IDs and invalid roles.
	if err := svc.SyncExternalMemberRole(ctx, "", "usr-1", auth.RoleEditor); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for empty orgID, got %v", err)
	}
	if err := svc.SyncExternalMemberRole(ctx, "org-ext-1", "", auth.RoleEditor); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for empty userID, got %v", err)
	}
	if err := svc.SyncExternalMemberRole(ctx, "org-ext-1", "usr-1", auth.Role("superadmin")); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for invalid role, got %v", err)
	}
	if err := svc.SyncExternalMemberRemoved(ctx, "", "usr-1"); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput for empty orgID on remove, got %v", err)
	}

	// Authoritative role update succeeds even when demoting the sole owner (owner -> editor).
	if err := svc.SyncExternalMemberRole(ctx, "org-ext-1", "usr-1", auth.RoleEditor); err != nil {
		t.Fatalf("SyncExternalMemberRole owner->editor: %v", err)
	}
	pol, active, err := svc.ResolveLivePolicy(ctx, "org-ext-1", "usr-1")
	if err != nil || !active || pol.Role != auth.RoleEditor {
		t.Fatalf("expected live role=editor after SyncExternalMemberRole, got active=%v role=%q err=%v", active, pol.Role, err)
	}

	// Authoritative member removal deletes membership and is idempotent on repeat calls.
	if err := svc.SyncExternalMemberRemoved(ctx, "org-ext-1", "usr-1"); err != nil {
		t.Fatalf("SyncExternalMemberRemoved: %v", err)
	}
	if _, active, err := svc.ResolveLivePolicy(ctx, "org-ext-1", "usr-1"); err != nil || active {
		t.Fatalf("expected inactive membership after SyncExternalMemberRemoved, got active=%v err=%v", active, err)
	}
	if err := svc.SyncExternalMemberRemoved(ctx, "org-ext-1", "usr-1"); err != nil {
		t.Fatalf("expected idempotent nil on second SyncExternalMemberRemoved, got %v", err)
	}
}

func TestRound4BAPIKeyCrossTenantIsolationAndRoleClamping(t *testing.T) {
	t.Parallel()

	ctx := context.Background()
	svc := NewService(NewMemoryStore())
	owner := auth.Principal{UserID: "usr-multi-owner", Email: "owner@multi.test", Role: auth.RoleOwner}

	orgA, err := svc.CreateOrg(ctx, owner, CreateOrgRequest{Name: "Org Alpha", Slug: "org-alpha-r4"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg A: %v", err)
	}
	orgB, err := svc.CreateOrg(ctx, owner, CreateOrgRequest{Name: "Org Beta", Slug: "org-beta-r4"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg B: %v", err)
	}

	// API key scoped to Org A with RoleCreator (even though user is Owner of both Org A & Org B).
	apiKeyOrgACreator := auth.Principal{
		UserID:   owner.UserID,
		Email:    owner.Email,
		OrgID:    orgA.Organization.ID,
		Role:     auth.RoleCreator,
		IsAPIKey: true,
	}

	// P1-1: ListOrgs MUST filter strictly to actor.OrgID (never leak Org B).
	listed, err := svc.ListOrgs(ctx, apiKeyOrgACreator)
	if err != nil {
		t.Fatalf("ListOrgs(apiKeyOrgACreator): %v", err)
	}
	if len(listed) != 1 || listed[0].Organization.ID != orgA.Organization.ID {
		t.Fatalf("expected only Org A (%q) in ListOrgs, got %+v", orgA.Organization.ID, listed)
	}
	if listed[0].Role != auth.RoleCreator {
		t.Fatalf("expected clamped role creator in ListOrgs, got %q", listed[0].Role)
	}

	// P1-1: API key with empty OrgID fails closed on ListOrgs and requireOrgRole.
	unscopedKey := auth.Principal{
		UserID:   owner.UserID,
		Email:    owner.Email,
		OrgID:    "",
		Role:     auth.RoleOwner,
		IsAPIKey: true,
	}
	if _, err := svc.ListOrgs(ctx, unscopedKey); !errors.Is(err, ErrForbidden) {
		t.Fatalf("unscoped API key ListOrgs expected ErrForbidden, got %v", err)
	}
	if _, err := svc.GetSecurityPolicy(ctx, unscopedKey, orgA.Organization.ID); !errors.Is(err, ErrForbidden) {
		t.Fatalf("unscoped API key GetSecurityPolicy expected ErrForbidden, got %v", err)
	}

	// P1-1: Cross-tenant reads on Org B using Org A-scoped API key MUST fail closed with ErrForbidden.
	if _, err := svc.GetSecurityPolicy(ctx, apiKeyOrgACreator, orgB.Organization.ID); !errors.Is(err, ErrForbidden) {
		t.Fatalf("cross-tenant GetSecurityPolicy expected ErrForbidden, got %v", err)
	}
	if _, err := svc.ListMembers(ctx, apiKeyOrgACreator, orgB.Organization.ID); !errors.Is(err, ErrForbidden) {
		t.Fatalf("cross-tenant ListMembers expected ErrForbidden, got %v", err)
	}
	if _, err := svc.ListBrandKits(ctx, apiKeyOrgACreator, orgB.Organization.ID); !errors.Is(err, ErrForbidden) {
		t.Fatalf("cross-tenant ListBrandKits expected ErrForbidden, got %v", err)
	}
	if _, err := svc.ListAuditEvents(ctx, apiKeyOrgACreator, orgB.Organization.ID, 10); !errors.Is(err, ErrForbidden) {
		t.Fatalf("cross-tenant ListAuditEvents expected ErrForbidden, got %v", err)
	}

	// P1-2: Owner-minted creator API key on Org A CAN read editor-level endpoints,
	// but MUST NOT pass admin-level requireOrgRole (ListAuditEvents -> ErrForbidden).
	if _, err := svc.GetSecurityPolicy(ctx, apiKeyOrgACreator, orgA.Organization.ID); err != nil {
		t.Fatalf("same-org GetSecurityPolicy for creator API key: %v", err)
	}
	if _, err := svc.ListAuditEvents(ctx, apiKeyOrgACreator, orgA.Organization.ID, 10); !errors.Is(err, ErrForbidden) {
		t.Fatalf("creator API key ListAuditEvents expected ErrForbidden (clamped below admin), got %v", err)
	}

	// P1-2: API key with invalid/empty Role fails closed with ErrForbidden.
	badRoleKey := auth.Principal{
		UserID:   owner.UserID,
		OrgID:    orgA.Organization.ID,
		Role:     "",
		IsAPIKey: true,
	}
	if _, err := svc.GetSecurityPolicy(ctx, badRoleKey, orgA.Organization.ID); !errors.Is(err, ErrForbidden) {
		t.Fatalf("invalid-role API key GetSecurityPolicy expected ErrForbidden, got %v", err)
	}

	// P1-2: Demoting owner to editor clamps even an admin-labeled API key down to editor!
	if err := svc.SyncExternalMemberRole(ctx, orgA.Organization.ID, owner.UserID, auth.RoleEditor); err != nil {
		t.Fatalf("SyncExternalMemberRole: %v", err)
	}
	apiKeyOrgAAdmin := auth.Principal{
		UserID:   owner.UserID,
		OrgID:    orgA.Organization.ID,
		Role:     auth.RoleAdmin,
		IsAPIKey: true,
	}
	if _, err := svc.ListAuditEvents(ctx, apiKeyOrgAAdmin, orgA.Organization.ID, 10); !errors.Is(err, ErrForbidden) {
		t.Fatalf("demoted owner's admin API key ListAuditEvents expected ErrForbidden, got %v", err)
	}
}

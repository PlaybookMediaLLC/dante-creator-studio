// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package org

import (
	"context"
	"errors"
	"sync"
	"testing"
	"time"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
)

func TestSyncExternalMemberHandlesConcurrentOrderingRace(t *testing.T) {
	store := NewMemoryStore()
	svc := NewService(store)
	ctx := context.Background()

	// Case 1: member.added arrives 15ms BEFORE organization.created commits.
	orgID := "org-race-1"
	errCh := make(chan error, 1)
	go func() {
		errCh <- svc.SyncExternalMember(ctx, orgID, "user-member-1", "member@studio.example", "Member One", auth.RoleCreator)
	}()

	time.Sleep(15 * time.Millisecond)
	if err := svc.SyncExternalOrg(ctx, orgID, "real-studio-slug", "Real Studio Name", "user-owner-1", "owner@studio.example", "Owner"); err != nil {
		t.Fatalf("SyncExternalOrg: %v", err)
	}
	if err := <-errCh; err != nil {
		t.Fatalf("SyncExternalMember failed during concurrent org creation race: %v", err)
	}

	gotOrg, err := store.GetOrg(ctx, orgID)
	if err != nil {
		t.Fatalf("GetOrg: %v", err)
	}
	if gotOrg.Name != "Real Studio Name" || gotOrg.Slug != "real-studio-slug" {
		t.Fatalf("expected real org metadata preserved from retry, got %+v", gotOrg)
	}
	gotMember, err := store.GetMember(ctx, orgID, "user-member-1")
	if err != nil || gotMember.Role != auth.RoleCreator {
		t.Fatalf("expected synced creator member, got %+v err=%v", gotMember, err)
	}

	// Case 2: member.added arrives when organization.created never arrived — bootstraps
	// placeholder org gracefully instead of returning a transient 500 ErrNotFound.
	orphanOrgID := "org-race-orphan"
	if err := svc.SyncExternalMember(ctx, orphanOrgID, "user-orphan-1", "orphan@studio.example", "Orphan Member", auth.RoleAdmin); err != nil {
		t.Fatalf("SyncExternalMember placeholder bootstrap failed: %v", err)
	}
	gotOrphan, err := store.GetMember(ctx, orphanOrgID, "user-orphan-1")
	if err != nil || gotOrphan.Role != auth.RoleAdmin {
		t.Fatalf("expected bootstrapped member with admin role, got %+v err=%v", gotOrphan, err)
	}

	// Case 3 (P1-6): Late organization.created arrives AFTER placeholder bootstrap -> reconciles
	// placeholder Name/Slug AND inserts the real owner into org_members!
	if err := svc.SyncExternalOrg(ctx, orphanOrgID, "late-real-slug", "Late Real Studio", "user-late-owner", "late-owner@studio.example", "Late Owner"); err != nil {
		t.Fatalf("SyncExternalOrg reconciliation failed: %v", err)
	}
	reconciledOrg, err := store.GetOrg(ctx, orphanOrgID)
	if err != nil {
		t.Fatalf("GetOrg after reconcile: %v", err)
	}
	if reconciledOrg.Name != "Late Real Studio" || reconciledOrg.Slug != "late-real-slug" {
		t.Fatalf("expected reconciled Name/Slug, got %+v", reconciledOrg)
	}
	if reconciledOrg.SeatLimit < 2 {
		t.Fatalf("expected seat_limit expanded to >= 2 for owner+member, got %d", reconciledOrg.SeatLimit)
	}
	gotOwner, err := store.GetMember(ctx, orphanOrgID, "user-late-owner")
	if err != nil || gotOwner.Role != auth.RoleOwner {
		t.Fatalf("expected reconciled owner member, got %+v err=%v", gotOwner, err)
	}
}

func TestRound3OrgSeatExpansionPreservesPlanTierAndConcurrentSecurityPatchAndOwnerGuard(t *testing.T) {
	ctx := context.Background()
	store := NewMemoryStore()
	svc := NewService(store)

	// 1. P1-5: SyncExternalMember expands seat_limit WITHOUT overwriting plan_tier.
	if err := svc.SyncExternalOrg(ctx, "org-plan-safe", "plan-safe", "Plan Safe Studio", "u-owner", "owner@safe.test", "Owner"); err != nil {
		t.Fatalf("SyncExternalOrg: %v", err)
	}
	// Simulate billing upgrade to studio with 1 seat (or filled seats), then add external member.
	if _, err := svc.ApplyBillingPlan(ctx, "org-plan-safe", "studio", 1); err != nil {
		t.Fatalf("ApplyBillingPlan: %v", err)
	}
	if err := svc.SyncExternalMember(ctx, "org-plan-safe", "u-mem-2", "m2@safe.test", "M2", auth.RoleCreator); err != nil {
		t.Fatalf("SyncExternalMember: %v", err)
	}
	o, err := store.GetOrg(ctx, "org-plan-safe")
	if err != nil {
		t.Fatalf("GetOrg: %v", err)
	}
	if o.PlanTier != "studio" || o.SeatLimit != 2 {
		t.Fatalf("expected plan_tier=studio preserved and seat_limit=2, got plan_tier=%q seat_limit=%d", o.PlanTier, o.SeatLimit)
	}

	// 2. P1-7: Concurrent disjoint security policy patches never lose updates.
	ownerActor := auth.Principal{UserID: "u-owner", OrgID: "org-plan-safe", Role: auth.RoleOwner, MFAVerified: true, AuthMethod: "sso"}
	boolPtr := func(v bool) *bool { return &v }

	var wg sync.WaitGroup
	patches := []UpdateSecurityPolicyRequest{
		{EnforceLocalOnlyMedia: boolPtr(true)},
		{AllowHostedAI: boolPtr(false)},
		{SSOEnforced: boolPtr(true)},
		{RequireMFA: boolPtr(true)},
	}
	for _, p := range patches {
		wg.Add(1)
		go func(req UpdateSecurityPolicyRequest) {
			defer wg.Done()
			if _, err := svc.UpdateSecurityPolicy(ctx, ownerActor, "org-plan-safe", req, "ip-race"); err != nil {
				t.Errorf("concurrent UpdateSecurityPolicy %+v: %v", req, err)
			}
		}(p)
	}
	wg.Wait()

	pol, err := svc.GetSecurityPolicy(ctx, ownerActor, "org-plan-safe")
	if err != nil {
		t.Fatalf("GetSecurityPolicy: %v", err)
	}
	if !pol.EnforceLocalOnlyMedia || pol.AllowHostedAI || !pol.SSOEnforced || !pol.RequireMFA {
		t.Fatalf("lost update detected in concurrent security policy patches: %+v", pol)
	}

	// 3. P1-8: Atomic actor-vs-target owner protection inside store UpsertMemberAs / RemoveMemberAs.
	if _, err := store.EnsureMemberWithSeatExpansion(ctx, "org-plan-safe", Member{
		OrgID:  "org-plan-safe",
		UserID: "u-admin",
		Email:  "admin@safe.test",
		Role:   auth.RoleAdmin,
	}, time.Now().UTC()); err != nil {
		t.Fatalf("EnsureMemberWithSeatExpansion admin: %v", err)
	}
	// Admin trying to demote owner via UpsertMemberAs MUST get ErrForbidden even if another owner exists.
	if _, err := store.EnsureMemberWithSeatExpansion(ctx, "org-plan-safe", Member{
		OrgID:  "org-plan-safe",
		UserID: "u-owner-2",
		Email:  "owner2@safe.test",
		Role:   auth.RoleOwner,
	}, time.Now().UTC()); err != nil {
		t.Fatalf("EnsureMemberWithSeatExpansion owner2: %v", err)
	}
	if _, err := store.UpsertMemberAs(ctx, "u-admin", auth.RoleAdmin, Member{
		OrgID:  "org-plan-safe",
		UserID: "u-owner-2",
		Email:  "owner2@safe.test",
		Role:   auth.RoleEditor,
	}); !errors.Is(err, ErrForbidden) {
		t.Fatalf("expected ErrForbidden when admin demotes owner, got %v", err)
	}
	if _, err := store.RemoveMemberAs(ctx, "u-admin", auth.RoleAdmin, "org-plan-safe", "u-owner-2"); !errors.Is(err, ErrForbidden) {
		t.Fatalf("expected ErrForbidden when admin removes owner, got %v", err)
	}
}

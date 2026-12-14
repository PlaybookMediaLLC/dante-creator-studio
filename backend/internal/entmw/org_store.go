// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"sort"
	"strings"
	"time"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"
	"github.com/google/uuid"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/brandkit"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/organization"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orgauditevent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orginvite"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orgmember"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/predicate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/user"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/workspace"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
)

// Compile-time check that EntOrgStore satisfies org.Store.
var _ org.Store = (*EntOrgStore)(nil)

// EntOrgStore implements org.Store backed by an Ent client (SQLite or Postgres).
type EntOrgStore struct {
	client *ent.Client
}

// NewEntOrgStore constructs an EntOrgStore backed by client.
func NewEntOrgStore(client *ent.Client) *EntOrgStore {
	return &EntOrgStore{client: client}
}

type brandKitPayload struct {
	ChannelHandle   string   `json:"channel_handle,omitempty"`
	PrimaryColorHex string   `json:"primary_color_hex,omitempty"`
	AccentColorHex  string   `json:"accent_color_hex,omitempty"`
	FontFamily      string   `json:"font_family,omitempty"`
	VoiceNotes      string   `json:"voice_notes,omitempty"`
	ReferenceAssets []string `json:"reference_assets,omitempty"`
}

// storeContext bypasses Ent tenant/RBAC/auto-audit wrappers where org.Service
// already authorizes and records domain audit events, while preserving INV-17
// secret firewall, append-only audit guard, input sanitization, metrics, and logging.
func storeContext(ctx context.Context) context.Context {
	return SkipAuditLog(SkipRBAC(SkipTenantIsolation(ctx)))
}

func forUpdateOrg() predicate.Organization {
	return predicate.Organization(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

func forUpdateOrgInvite() predicate.OrgInvite {
	return predicate.OrgInvite(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

func lockOrgTx(ctx context.Context, tx *ent.Tx, orgID string) (*ent.Organization, error) {
	return tx.Organization.Query().
		Where(organization.IDEQ(orgID), forUpdateOrg()).
		Only(ctx)
}

func lockInviteByTokenHashTx(ctx context.Context, tx *ent.Tx, tokenHash string) (*ent.OrgInvite, error) {
	return tx.OrgInvite.Query().
		Where(orginvite.TokenHashEQ(tokenHash), forUpdateOrgInvite()).
		Only(ctx)
}

// CreateOrg creates an organization, default workspace, and initial owner atomically.
func (s *EntOrgStore) CreateOrg(
	ctx context.Context,
	orgRec org.Organization,
	defaultWS org.Workspace,
	owner org.Member,
) (org.OrgMembership, error) {
	sctx := storeContext(ctx)

	if orgRec.ID == "" {
		orgRec.ID = uuid.NewString()
	}
	if defaultWS.ID == "" {
		defaultWS.ID = uuid.NewString()
	}
	if defaultWS.OrgID == "" {
		defaultWS.OrgID = orgRec.ID
	}
	if owner.OrgID == "" {
		owner.OrgID = orgRec.ID
	}
	if orgRec.BillingStatus == "" {
		orgRec.BillingStatus = "active"
	}
	if orgRec.BillingCycle == "" {
		orgRec.BillingCycle = "monthly"
	}

	isPG := isPostgresClient(sctx, s.client)
	var createdOrg *ent.Organization
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if err := ensureEntUserTx(sctx, tx, isPG, owner.UserID, owner.Email, owner.DisplayName); err != nil {
			return err
		}

		orgCreate := tx.Organization.Create().
			SetID(orgRec.ID).
			SetSlug(orgRec.Slug).
			SetName(orgRec.Name).
			SetEnforceLocalOnlyMedia(orgRec.EnforceLocalOnlyMedia).
			SetAllowHostedAi(orgRec.AllowHostedAI).
			SetSSOEnforced(orgRec.SSOEnforced).
			SetRequireMfa(orgRec.RequireMFA)
		if orgRec.PlanTier != "" {
			orgCreate.SetPlanTier(orgRec.PlanTier)
		}
		if orgRec.SeatLimit > 0 {
			orgCreate.SetSeatLimit(orgRec.SeatLimit)
		}
		if !orgRec.CreatedAt.IsZero() {
			orgCreate.SetCreatedAt(orgRec.CreatedAt.UTC())
		}
		if !orgRec.UpdatedAt.IsZero() {
			orgCreate.SetUpdatedAt(orgRec.UpdatedAt.UTC())
		}

		o, err := orgCreate.Save(sctx)
		if err != nil {
			return err
		}
		createdOrg = o

		wsCreate := tx.Workspace.Create().
			SetID(defaultWS.ID).
			SetOrgID(o.ID).
			SetName(defaultWS.Name).
			SetSlug(workspaceSlug(defaultWS))
		if !defaultWS.CreatedAt.IsZero() {
			wsCreate.SetCreatedAt(defaultWS.CreatedAt.UTC())
		}
		if !defaultWS.UpdatedAt.IsZero() {
			wsCreate.SetUpdatedAt(defaultWS.UpdatedAt.UTC())
		}
		if _, err := wsCreate.Save(sctx); err != nil {
			return err
		}

		memCreate := tx.OrgMember.Create().
			SetOrgID(o.ID).
			SetUserID(owner.UserID).
			SetRole(orgmember.Role(owner.Role))
		if !owner.JoinedAt.IsZero() {
			memCreate.SetCreatedAt(owner.JoinedAt.UTC())
		}
		if _, err := memCreate.Save(sctx); err != nil {
			return err
		}

		return nil
	})
	if err != nil {
		return org.OrgMembership{}, mapEntOrgError(err)
	}

	out := mapEntOrganization(createdOrg)
	out.BillingStatus = orgRec.BillingStatus
	out.BillingCycle = orgRec.BillingCycle

	return org.OrgMembership{
		Organization:       out,
		Role:               owner.Role,
		DefaultWorkspaceID: defaultWS.ID,
	}, nil
}

// ReconcileExternalOrg idempotently reconciles placeholder org metadata ("Dante Studio" / "org-<id>")
// created by an out-of-order member.added webhook and ensures the owner membership exists atomically.
func (s *EntOrgStore) ReconcileExternalOrg(
	ctx context.Context,
	orgID, slug, name string,
	owner org.Member,
	now time.Time,
) error {
	sctx := storeContext(ctx)
	isPG := isPostgresClient(sctx, s.client)

	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		o, err := lockOrgTx(sctx, tx, orgID)
		if err != nil {
			return err
		}

		placeholderSlug := "org-" + strings.ToLower(strings.TrimSpace(orgID))
		if len(placeholderSlug) > 64 {
			placeholderSlug = placeholderSlug[:64]
		}
		needOrgUpdate := false
		needSeatBump := false
		upd := tx.Organization.UpdateOneID(o.ID)

		if o.Name == "Dante Studio" && name != "" && name != "Dante Studio" {
			upd.SetName(name)
			needOrgUpdate = true
		}
		if o.Slug == placeholderSlug && slug != "" && slug != placeholderSlug {
			taken, slugErr := tx.Organization.Query().
				Where(organization.SlugEQ(slug), organization.IDNEQ(o.ID)).
				Exist(sctx)
			if slugErr != nil {
				return slugErr
			}
			if !taken {
				upd.SetSlug(slug)
				needOrgUpdate = true
			}
		}

		if err := ensureEntUserTx(sctx, tx, isPG, owner.UserID, owner.Email, owner.DisplayName); err != nil {
			return err
		}

		existing, err := tx.OrgMember.Query().
			Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(owner.UserID)).
			Only(sctx)
		switch {
		case ent.IsNotFound(err):
			count, cntErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(orgID)).
				Count(sctx)
			if cntErr != nil {
				return cntErr
			}
			if count >= o.SeatLimit {
				// Expand ONLY seat_limit; NEVER overwrite plan_tier.
				upd.SetSeatLimit(count + 1)
				needOrgUpdate = true
				needSeatBump = true
			}
			joinedAt := owner.JoinedAt
			if joinedAt.IsZero() {
				joinedAt = now
			}
			create := tx.OrgMember.Create().
				SetOrgID(orgID).
				SetUserID(owner.UserID).
				SetRole(orgmember.RoleOwner)
			if !joinedAt.IsZero() {
				create.SetCreatedAt(joinedAt.UTC())
			}
			if _, createErr := create.Save(sctx); createErr != nil {
				return createErr
			}
		case err != nil:
			return err
		default:
			if existing.Role != orgmember.RoleOwner {
				if _, updErr := tx.OrgMember.UpdateOneID(existing.ID).
					SetRole(orgmember.RoleOwner).
					Save(sctx); updErr != nil {
					return updErr
				}
			}
		}

		if needOrgUpdate {
			if !now.IsZero() {
				upd.SetUpdatedAt(now.UTC())
			}
			saveCtx := sctx
			if needSeatBump {
				saveCtx = AllowBillingPlanMutation(sctx)
			}
			if _, saveErr := upd.Save(saveCtx); saveErr != nil {
				return saveErr
			}
		}
		return nil
	})
	return mapEntOrgError(err)
}

// ListOrgsForUser lists all organizations where userID holds a membership using
// batched queries (no N+1 lookups) and without QueryLimitGuard truncation.
func (s *EntOrgStore) ListOrgsForUser(ctx context.Context, userID string) ([]org.OrgMembership, error) {
	sctx := SkipQueryLimit(storeContext(ctx))

	memberships, err := s.client.OrgMember.Query().
		Where(orgmember.UserIDEQ(userID)).
		All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}
	if len(memberships) == 0 {
		return []org.OrgMembership{}, nil
	}

	seenOrg := make(map[string]struct{}, len(memberships))
	orgIDs := make([]string, 0, len(memberships))
	for _, mem := range memberships {
		if _, exists := seenOrg[mem.OrgID]; !exists {
			seenOrg[mem.OrgID] = struct{}{}
			orgIDs = append(orgIDs, mem.OrgID)
		}
	}

	orgs, err := s.client.Organization.Query().
		Where(organization.IDIn(orgIDs...)).
		All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}
	orgsByID := make(map[string]*ent.Organization, len(orgs))
	for _, o := range orgs {
		orgsByID[o.ID] = o
	}

	workspaces, err := s.client.Workspace.Query().
		Where(workspace.OrgIDIn(orgIDs...)).
		Order(ent.Asc(workspace.FieldCreatedAt), ent.Asc(workspace.FieldID)).
		All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}
	defaultWSByOrg := make(map[string]string, len(orgs))
	for _, ws := range workspaces {
		if _, exists := defaultWSByOrg[ws.OrgID]; !exists {
			defaultWSByOrg[ws.OrgID] = ws.ID
		}
	}

	result := make([]org.OrgMembership, 0, len(memberships))
	for _, mem := range memberships {
		o, ok := orgsByID[mem.OrgID]
		if !ok {
			continue
		}
		result = append(result, org.OrgMembership{
			Organization:       mapEntOrganization(o),
			Role:               auth.Role(mem.Role),
			DefaultWorkspaceID: defaultWSByOrg[o.ID],
		})
	}

	sort.Slice(result, func(i, j int) bool {
		return result[i].Organization.CreatedAt.Before(result[j].Organization.CreatedAt)
	})
	return result, nil
}

// GetOrg returns the organization record for orgID.
func (s *EntOrgStore) GetOrg(ctx context.Context, orgID string) (org.Organization, error) {
	sctx := storeContext(ctx)
	o, err := s.client.Organization.Get(sctx, orgID)
	if err != nil {
		return org.Organization{}, mapEntOrgError(err)
	}
	return mapEntOrganization(o), nil
}

// GetOrgByWorkspaceID resolves the organization owning workspaceID.
func (s *EntOrgStore) GetOrgByWorkspaceID(ctx context.Context, workspaceID string) (org.Organization, error) {
	sctx := storeContext(ctx)
	ws, err := s.client.Workspace.Get(sctx, workspaceID)
	if err != nil {
		return org.Organization{}, mapEntOrgError(err)
	}
	o, err := s.client.Organization.Get(sctx, ws.OrgID)
	if err != nil {
		return org.Organization{}, mapEntOrgError(err)
	}
	return mapEntOrganization(o), nil
}

// UpdatePlan updates an organization's plan_tier and seat_limit from a verified billing event.
func (s *EntOrgStore) UpdatePlan(
	ctx context.Context,
	orgID, planTier string,
	seatLimit int,
	updatedAt time.Time,
) (org.Organization, error) {
	sctx := AllowBillingPlanMutation(storeContext(ctx))
	upd := s.client.Organization.UpdateOneID(orgID).
		SetPlanTier(planTier).
		SetSeatLimit(seatLimit)
	if !updatedAt.IsZero() {
		upd.SetUpdatedAt(updatedAt.UTC())
	}
	o, err := upd.Save(sctx)
	if err != nil {
		return org.Organization{}, mapEntOrgError(err)
	}
	return mapEntOrganization(o), nil
}

// UpdateSecurityPolicy updates Enterprise NDA, hosted-AI, SSO, and MFA flags for orgID.
func (s *EntOrgStore) UpdateSecurityPolicy(
	ctx context.Context,
	orgID string,
	enforceLocalOnlyMedia, allowHostedAI, ssoEnforced, requireMFA bool,
	updatedAt time.Time,
) (org.SecurityPolicy, error) {
	sctx := storeContext(ctx)
	upd := s.client.Organization.UpdateOneID(orgID).
		SetEnforceLocalOnlyMedia(enforceLocalOnlyMedia).
		SetAllowHostedAi(allowHostedAI).
		SetSSOEnforced(ssoEnforced).
		SetRequireMfa(requireMFA)
	if !updatedAt.IsZero() {
		upd.SetUpdatedAt(updatedAt.UTC())
	}
	o, err := upd.Save(sctx)
	if err != nil {
		return org.SecurityPolicy{}, mapEntOrgError(err)
	}
	return org.SecurityPolicy{
		OrgID:                 o.ID,
		EnforceLocalOnlyMedia: o.EnforceLocalOnlyMedia,
		AllowHostedAI:         o.AllowHostedAi,
		SSOEnforced:           o.SSOEnforced,
		RequireMFA:            o.RequireMfa,
		UpdatedAt:             o.UpdatedAt,
	}, nil
}

// PatchSecurityPolicy atomically merges partial boolean security policy flags inside a
// locked transaction (FOR UPDATE), eliminating concurrent NDA/MFA lost-update races.
func (s *EntOrgStore) PatchSecurityPolicy(
	ctx context.Context,
	orgID string,
	patch org.UpdateSecurityPolicyRequest,
	updatedAt time.Time,
) (org.SecurityPolicy, org.SecurityPolicy, error) {
	sctx := storeContext(ctx)

	var prev org.SecurityPolicy
	var updated org.SecurityPolicy
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		o, err := lockOrgTx(sctx, tx, orgID)
		if err != nil {
			return err
		}
		prev = org.SecurityPolicy{
			OrgID:                 o.ID,
			EnforceLocalOnlyMedia: o.EnforceLocalOnlyMedia,
			AllowHostedAI:         o.AllowHostedAi,
			SSOEnforced:           o.SSOEnforced,
			RequireMFA:            o.RequireMfa,
			UpdatedAt:             o.UpdatedAt,
		}

		nextLocalOnly := o.EnforceLocalOnlyMedia
		if patch.EnforceLocalOnlyMedia != nil {
			nextLocalOnly = *patch.EnforceLocalOnlyMedia
		}
		nextAllowAI := o.AllowHostedAi
		if patch.AllowHostedAI != nil {
			nextAllowAI = *patch.AllowHostedAI
		}
		nextSSOEnforced := o.SSOEnforced
		if patch.SSOEnforced != nil {
			nextSSOEnforced = *patch.SSOEnforced
		}
		nextRequireMFA := o.RequireMfa
		if patch.RequireMFA != nil {
			nextRequireMFA = *patch.RequireMFA
		}

		upd := tx.Organization.UpdateOneID(o.ID).
			SetEnforceLocalOnlyMedia(nextLocalOnly).
			SetAllowHostedAi(nextAllowAI).
			SetSSOEnforced(nextSSOEnforced).
			SetRequireMfa(nextRequireMFA)
		if !updatedAt.IsZero() {
			upd.SetUpdatedAt(updatedAt.UTC())
		}
		saved, err := upd.Save(sctx)
		if err != nil {
			return err
		}
		updated = org.SecurityPolicy{
			OrgID:                 saved.ID,
			EnforceLocalOnlyMedia: saved.EnforceLocalOnlyMedia,
			AllowHostedAI:         saved.AllowHostedAi,
			SSOEnforced:           saved.SSOEnforced,
			RequireMFA:            saved.RequireMfa,
			UpdatedAt:             saved.UpdatedAt,
		}
		return nil
	})
	if err != nil {
		return org.SecurityPolicy{}, org.SecurityPolicy{}, mapEntOrgError(err)
	}
	return prev, updated, nil
}

// GetMember returns a single organization member for (orgID, userID).
func (s *EntOrgStore) GetMember(ctx context.Context, orgID, userID string) (org.Member, error) {
	sctx := storeContext(ctx)
	mem, err := s.client.OrgMember.Query().
		Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(userID)).
		Only(sctx)
	if err != nil {
		return org.Member{}, mapEntOrgError(err)
	}
	return s.hydrateMember(sctx, mem)
}

// ListMembers returns all members in orgID ordered by join time using a single batched
// User query (no N+1 lookups) and without QueryLimitGuard truncation.
func (s *EntOrgStore) ListMembers(ctx context.Context, orgID string) ([]org.Member, error) {
	sctx := SkipQueryLimit(storeContext(ctx))
	if _, err := s.client.Organization.Get(sctx, orgID); err != nil {
		return nil, mapEntOrgError(err)
	}

	rows, err := s.client.OrgMember.Query().
		Where(orgmember.OrgIDEQ(orgID)).
		Order(ent.Asc(orgmember.FieldCreatedAt), ent.Asc(orgmember.FieldUserID)).
		All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}
	if len(rows) == 0 {
		return []org.Member{}, nil
	}

	seenUser := make(map[string]struct{}, len(rows))
	userIDs := make([]string, 0, len(rows))
	for _, mem := range rows {
		if _, exists := seenUser[mem.UserID]; !exists {
			seenUser[mem.UserID] = struct{}{}
			userIDs = append(userIDs, mem.UserID)
		}
	}

	users, err := s.client.User.Query().
		Where(user.IDIn(userIDs...)).
		All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}
	usersByID := make(map[string]*ent.User, len(users))
	for _, u := range users {
		usersByID[u.ID] = u
	}

	out := make([]org.Member, 0, len(rows))
	for _, mem := range rows {
		m := org.Member{
			OrgID:    mem.OrgID,
			UserID:   mem.UserID,
			Role:     auth.Role(mem.Role),
			JoinedAt: mem.CreatedAt,
		}
		if u, ok := usersByID[mem.UserID]; ok && u != nil {
			m.Email = u.Email
			m.DisplayName = u.DisplayName
		}
		out = append(out, m)
	}
	return out, nil
}

// UpsertMember inserts or updates an organization member while enforcing seat_limit
// and last-owner protection atomically.
func (s *EntOrgStore) UpsertMember(ctx context.Context, member org.Member) (org.Member, error) {
	return s.UpsertMemberAs(ctx, "", "", member)
}

// UpsertMemberAs inserts or updates an organization member while atomically enforcing
// actor-vs-target owner protection, seat_limit, and last-owner protection inside lockOrgTx.
func (s *EntOrgStore) UpsertMemberAs(ctx context.Context, actorUserID string, actorRole auth.Role, member org.Member) (org.Member, error) {
	sctx := storeContext(ctx)
	isPG := isPostgresClient(sctx, s.client)

	var saved org.Member
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		o, err := lockOrgTx(sctx, tx, member.OrgID)
		if err != nil {
			return err
		}

		effectiveActorRole := actorRole
		if actorUserID != "" {
			actorRow, actorErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(member.OrgID), orgmember.UserIDEQ(actorUserID)).
				Only(sctx)
			if actorErr != nil {
				if ent.IsNotFound(actorErr) {
					return org.ErrForbidden
				}
				return actorErr
			}
			effectiveActorRole = auth.Role(actorRow.Role)
			if !effectiveActorRole.AtLeast(auth.RoleAdmin) {
				return org.ErrForbidden
			}
		}
		if effectiveActorRole != "" && member.Role == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
			return org.ErrForbidden
		}

		if err := ensureEntUserTx(sctx, tx, isPG, member.UserID, member.Email, member.DisplayName); err != nil {
			return err
		}

		existing, err := tx.OrgMember.Query().
			Where(orgmember.OrgIDEQ(member.OrgID), orgmember.UserIDEQ(member.UserID)).
			Only(sctx)
		switch {
		case ent.IsNotFound(err):
			count, countErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(member.OrgID)).
				Count(sctx)
			if countErr != nil {
				return countErr
			}
			if count >= o.SeatLimit {
				return org.ErrSeatLimitReached
			}

			create := tx.OrgMember.Create().
				SetOrgID(member.OrgID).
				SetUserID(member.UserID).
				SetRole(orgmember.Role(member.Role))
			if !member.JoinedAt.IsZero() {
				create.SetCreatedAt(member.JoinedAt.UTC())
			}
			created, createErr := create.Save(sctx)
			if createErr != nil {
				return createErr
			}
			saved = org.Member{
				OrgID:       created.OrgID,
				UserID:      created.UserID,
				Email:       strings.ToLower(strings.TrimSpace(member.Email)),
				DisplayName: member.DisplayName,
				Role:        auth.Role(created.Role),
				JoinedAt:    created.CreatedAt,
			}
			return nil

		case err != nil:
			return err

		default:
			if effectiveActorRole != "" && auth.Role(existing.Role) == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
				return org.ErrForbidden
			}
			if auth.Role(existing.Role) == auth.RoleOwner && member.Role != auth.RoleOwner {
				ownerCount, cntErr := tx.OrgMember.Query().
					Where(orgmember.OrgIDEQ(member.OrgID), orgmember.RoleEQ(orgmember.RoleOwner)).
					Count(sctx)
				if cntErr != nil {
					return cntErr
				}
				if ownerCount <= 1 {
					return org.ErrLastOwnerProtected
				}
			}

			updated, updErr := tx.OrgMember.UpdateOneID(existing.ID).
				SetRole(orgmember.Role(member.Role)).
				Save(sctx)
			if updErr != nil {
				return updErr
			}
			saved = org.Member{
				OrgID:       updated.OrgID,
				UserID:      updated.UserID,
				Email:       strings.ToLower(strings.TrimSpace(member.Email)),
				DisplayName: member.DisplayName,
				Role:        auth.Role(updated.Role),
				JoinedAt:    existing.CreatedAt,
			}
			return nil
		}
	})
	if err != nil {
		return org.Member{}, mapEntOrgError(err)
	}
	return saved, nil
}

// EnsureMemberWithSeatExpansion atomically inserts or updates a Better Auth-synced member,
// expanding ONLY seat_limit by 1 if needed without ever overwriting plan_tier.
func (s *EntOrgStore) EnsureMemberWithSeatExpansion(
	ctx context.Context,
	orgID string,
	member org.Member,
	now time.Time,
) (org.Member, error) {
	sctx := storeContext(ctx)
	isPG := isPostgresClient(sctx, s.client)

	var saved org.Member
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		o, err := lockOrgTx(sctx, tx, orgID)
		if err != nil {
			return err
		}
		if err := ensureEntUserTx(sctx, tx, isPG, member.UserID, member.Email, member.DisplayName); err != nil {
			return err
		}

		existing, err := tx.OrgMember.Query().
			Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(member.UserID)).
			Only(sctx)
		switch {
		case ent.IsNotFound(err):
			count, countErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(orgID)).
				Count(sctx)
			if countErr != nil {
				return countErr
			}
			if count >= o.SeatLimit {
				// Expand ONLY seat_limit under AllowBillingPlanMutation; NEVER touch plan_tier!
				upd := tx.Organization.UpdateOneID(o.ID).SetSeatLimit(count + 1)
				if !now.IsZero() {
					upd.SetUpdatedAt(now.UTC())
				}
				if _, upErr := upd.Save(AllowBillingPlanMutation(sctx)); upErr != nil {
					return upErr
				}
			}

			joinedAt := member.JoinedAt
			if joinedAt.IsZero() {
				joinedAt = now
			}
			create := tx.OrgMember.Create().
				SetOrgID(orgID).
				SetUserID(member.UserID).
				SetRole(orgmember.Role(member.Role))
			if !joinedAt.IsZero() {
				create.SetCreatedAt(joinedAt.UTC())
			}
			created, createErr := create.Save(sctx)
			if createErr != nil {
				return createErr
			}
			saved = org.Member{
				OrgID:       created.OrgID,
				UserID:      created.UserID,
				Email:       strings.ToLower(strings.TrimSpace(member.Email)),
				DisplayName: member.DisplayName,
				Role:        auth.Role(created.Role),
				JoinedAt:    created.CreatedAt,
			}
			return nil

		case err != nil:
			return err

		default:
			updated, updErr := tx.OrgMember.UpdateOneID(existing.ID).
				SetRole(orgmember.Role(member.Role)).
				Save(sctx)
			if updErr != nil {
				return updErr
			}
			saved = org.Member{
				OrgID:       updated.OrgID,
				UserID:      updated.UserID,
				Email:       strings.ToLower(strings.TrimSpace(member.Email)),
				DisplayName: member.DisplayName,
				Role:        auth.Role(updated.Role),
				JoinedAt:    existing.CreatedAt,
			}
			return nil
		}
	})
	if err != nil {
		return org.Member{}, mapEntOrgError(err)
	}
	return saved, nil
}

// RemoveMember removes userID from orgID while protecting the last remaining owner atomically.
func (s *EntOrgStore) RemoveMember(ctx context.Context, orgID, userID string) error {
	_, err := s.RemoveMemberAs(ctx, "", "", orgID, userID)
	return err
}

// RemoveMemberAs removes userID from orgID while atomically enforcing actor-vs-target owner
// protection and last-owner protection inside lockOrgTx.
func (s *EntOrgStore) RemoveMemberAs(ctx context.Context, actorUserID string, actorRole auth.Role, orgID, userID string) (auth.Role, error) {
	sctx := storeContext(ctx)

	var removedRole auth.Role
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if _, err := lockOrgTx(sctx, tx, orgID); err != nil {
			return err
		}

		effectiveActorRole := actorRole
		if actorUserID != "" {
			actorRow, actorErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(actorUserID)).
				Only(sctx)
			if actorErr != nil {
				if ent.IsNotFound(actorErr) {
					return org.ErrForbidden
				}
				return actorErr
			}
			effectiveActorRole = auth.Role(actorRow.Role)
			if !effectiveActorRole.AtLeast(auth.RoleAdmin) {
				return org.ErrForbidden
			}
		}

		existing, err := tx.OrgMember.Query().
			Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(userID)).
			Only(sctx)
		if err != nil {
			return err
		}
		targetRole := auth.Role(existing.Role)
		if effectiveActorRole != "" && targetRole == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
			return org.ErrForbidden
		}
		if targetRole == auth.RoleOwner {
			ownerCount, cntErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(orgID), orgmember.RoleEQ(orgmember.RoleOwner)).
				Count(sctx)
			if cntErr != nil {
				return cntErr
			}
			if ownerCount <= 1 {
				return org.ErrLastOwnerProtected
			}
		}
		removedRole = targetRole
		return tx.OrgMember.DeleteOneID(existing.ID).Exec(sctx)
	})
	if err != nil {
		return "", mapEntOrgError(err)
	}
	return removedRole, nil
}

// SyncMemberRole updates a member's role directly from an authoritative IdP lifecycle event
// while serializing on lockOrgTx.
func (s *EntOrgStore) SyncMemberRole(ctx context.Context, orgID, userID string, role auth.Role) error {
	sctx := storeContext(ctx)

	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if _, err := lockOrgTx(sctx, tx, orgID); err != nil {
			return err
		}
		existing, err := tx.OrgMember.Query().
			Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(userID)).
			Only(sctx)
		if err != nil {
			return err
		}
		_, err = tx.OrgMember.UpdateOneID(existing.ID).
			SetRole(orgmember.Role(role)).
			Save(sctx)
		return err
	})
	return mapEntOrgError(err)
}

// ForceRemoveMember removes userID from orgID idempotently in response to an authoritative IdP event
// while serializing on lockOrgTx.
func (s *EntOrgStore) ForceRemoveMember(ctx context.Context, orgID, userID string) error {
	sctx := storeContext(ctx)
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if _, err := lockOrgTx(sctx, tx, orgID); err != nil {
			if ent.IsNotFound(err) {
				return nil
			}
			return err
		}
		_, err := tx.OrgMember.Delete().
			Where(orgmember.OrgIDEQ(orgID), orgmember.UserIDEQ(userID)).
			Exec(sctx)
		return err
	})
	return mapEntOrgError(err)
}

// CreateInvite persists a hashed single-use organization invitation.
func (s *EntOrgStore) CreateInvite(ctx context.Context, invite org.Invite) (org.Invite, error) {
	sctx := storeContext(ctx)
	if _, err := s.client.Organization.Get(sctx, invite.OrgID); err != nil {
		return org.Invite{}, mapEntOrgError(err)
	}

	if invite.ID == "" {
		invite.ID = uuid.NewString()
	}
	create := s.client.OrgInvite.Create().
		SetID(invite.ID).
		SetOrgID(invite.OrgID).
		SetEmail(invite.Email).
		SetRole(orginvite.Role(invite.Role)).
		SetTokenHash(invite.TokenHash).
		SetInvitedBy(invite.InvitedBy).
		SetExpiresAt(invite.ExpiresAt.UTC())
	if !invite.CreatedAt.IsZero() {
		create.SetCreatedAt(invite.CreatedAt.UTC())
	}
	if invite.AcceptedAt != nil {
		create.SetAcceptedAt(invite.AcceptedAt.UTC())
	}

	created, err := create.Save(sctx)
	if err != nil {
		return org.Invite{}, mapEntOrgError(err)
	}
	return mapEntInvite(created), nil
}

// AcceptInviteByTokenHash atomically validates and redeems an invitation token.
func (s *EntOrgStore) AcceptInviteByTokenHash(
	ctx context.Context,
	tokenHash string,
	userID, email, displayName string,
	now time.Time,
) (org.Member, org.Invite, error) {
	sctx := storeContext(ctx)
	isPG := isPostgresClient(sctx, s.client)

	var outMember org.Member
	var outInvite org.Invite

	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		inv, err := lockInviteByTokenHashTx(sctx, tx, tokenHash)
		if err != nil {
			return err
		}
		if inv.AcceptedAt != nil || !now.Before(inv.ExpiresAt) {
			return org.ErrInviteExpired
		}
		trimmedEmail := strings.TrimSpace(email)
		if trimmedEmail == "" || !strings.EqualFold(trimmedEmail, strings.TrimSpace(inv.Email)) {
			return fmt.Errorf("%w: invite email mismatch", org.ErrForbidden)
		}

		o, err := lockOrgTx(sctx, tx, inv.OrgID)
		if err != nil {
			return err
		}

		resolvedEmail := strings.ToLower(trimmedEmail)
		if err := ensureEntUserTx(sctx, tx, isPG, userID, resolvedEmail, displayName); err != nil {
			return err
		}

		existing, err := tx.OrgMember.Query().
			Where(orgmember.OrgIDEQ(inv.OrgID), orgmember.UserIDEQ(userID)).
			Only(sctx)

		joinedAt := now.UTC()
		switch {
		case ent.IsNotFound(err):
			count, cntErr := tx.OrgMember.Query().
				Where(orgmember.OrgIDEQ(inv.OrgID)).
				Count(sctx)
			if cntErr != nil {
				return cntErr
			}
			if count >= o.SeatLimit {
				return org.ErrSeatLimitReached
			}
			created, createErr := tx.OrgMember.Create().
				SetOrgID(inv.OrgID).
				SetUserID(userID).
				SetRole(orgmember.Role(inv.Role)).
				SetCreatedAt(joinedAt).
				Save(sctx)
			if createErr != nil {
				return createErr
			}
			joinedAt = created.CreatedAt

		case err != nil:
			return err

		default:
			if auth.Role(existing.Role) == auth.RoleOwner && auth.Role(inv.Role) != auth.RoleOwner {
				ownerCount, cntErr := tx.OrgMember.Query().
					Where(orgmember.OrgIDEQ(inv.OrgID), orgmember.RoleEQ(orgmember.RoleOwner)).
					Count(sctx)
				if cntErr != nil {
					return cntErr
				}
				if ownerCount <= 1 {
					return org.ErrLastOwnerProtected
				}
			}
			if _, updErr := tx.OrgMember.UpdateOneID(existing.ID).
				SetRole(orgmember.Role(inv.Role)).
				Save(sctx); updErr != nil {
				return updErr
			}
			joinedAt = existing.CreatedAt
		}

		acceptedAt := now.UTC()
		affected, err := tx.OrgInvite.Update().
			Where(orginvite.IDEQ(inv.ID), orginvite.AcceptedAtIsNil()).
			SetAcceptedAt(acceptedAt).
			Save(sctx)
		if err != nil {
			return err
		}
		if affected != 1 {
			return org.ErrConflict
		}

		inv.AcceptedAt = &acceptedAt
		outInvite = mapEntInvite(inv)
		outMember = org.Member{
			OrgID:       inv.OrgID,
			UserID:      userID,
			Email:       resolvedEmail,
			DisplayName: displayName,
			Role:        auth.Role(inv.Role),
			JoinedAt:    joinedAt,
		}
		return nil
	})
	if err != nil {
		return org.Member{}, org.Invite{}, mapEntOrgError(err)
	}
	return outMember, outInvite, nil
}

// ListBrandKits returns all active brand kits in orgID ordered by slot index.
func (s *EntOrgStore) ListBrandKits(ctx context.Context, orgID string) ([]org.BrandKit, error) {
	sctx := SkipQueryLimit(storeContext(ctx))
	if _, err := s.client.Organization.Get(sctx, orgID); err != nil {
		return nil, mapEntOrgError(err)
	}

	rows, err := s.client.BrandKit.Query().
		Where(brandkit.OrgIDEQ(orgID)).
		Order(ent.Asc(brandkit.FieldSlotIndex)).
		All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}

	out := make([]org.BrandKit, 0, len(rows))
	for _, row := range rows {
		out = append(out, mapEntBrandKit(row))
	}
	return out, nil
}

// CreateBrandKit claims the lowest available slot 0..15 for orgID atomically.
func (s *EntOrgStore) CreateBrandKit(ctx context.Context, kit org.BrandKit) (org.BrandKit, error) {
	sctx := SkipQueryLimit(storeContext(ctx))

	if kit.ID == "" {
		kit.ID = uuid.NewString()
	}

	var created *ent.BrandKit
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if _, err := lockOrgTx(sctx, tx, kit.OrgID); err != nil {
			return err
		}

		existing, err := tx.BrandKit.Query().
			Where(brandkit.OrgIDEQ(kit.OrgID)).
			All(SkipSoftDelete(sctx))
		if err != nil {
			return err
		}

		used := make([]bool, org.MaxBrandKitsPerOrg)
		softDeletedSlotID := make(map[int]string)
		for _, k := range existing {
			if k.SlotIndex < 0 || k.SlotIndex >= org.MaxBrandKitsPerOrg {
				continue
			}
			if k.DeletedAt != nil {
				softDeletedSlotID[k.SlotIndex] = k.ID
				continue
			}
			used[k.SlotIndex] = true
		}

		slot := -1
		for i := range org.MaxBrandKitsPerOrg {
			if !used[i] {
				slot = i
				break
			}
		}
		if slot < 0 {
			return org.ErrBrandKitLimitReached
		}

		// If the reclaimed slot still holds a previously soft-deleted row, hard-delete
		// it inside the same transaction so the unique (org_id, slot_index) index stays clean.
		if oldID, hasSoftDeleted := softDeletedSlotID[slot]; hasSoftDeleted {
			if err := tx.BrandKit.DeleteOneID(oldID).Exec(SkipSoftDelete(sctx)); err != nil && !ent.IsNotFound(err) {
				return err
			}
		}

		assets := kit.ReferenceAssets
		if assets == nil {
			assets = []string{}
		}
		payloadBytes, err := json.Marshal(brandKitPayload{
			ChannelHandle:   kit.ChannelHandle,
			PrimaryColorHex: kit.PrimaryColorHex,
			AccentColorHex:  kit.AccentColorHex,
			FontFamily:      kit.FontFamily,
			VoiceNotes:      kit.VoiceNotes,
			ReferenceAssets: assets,
		})
		if err != nil {
			return err
		}

		create := tx.BrandKit.Create().
			SetID(kit.ID).
			SetOrgID(kit.OrgID).
			SetSlotIndex(slot).
			SetName(kit.Name).
			SetPayloadJSON(string(payloadBytes))
		if !kit.CreatedAt.IsZero() {
			create.SetCreatedAt(kit.CreatedAt.UTC())
		}
		if !kit.UpdatedAt.IsZero() {
			create.SetUpdatedAt(kit.UpdatedAt.UTC())
		}

		row, err := create.Save(sctx)
		if err != nil {
			return err
		}
		created = row
		return nil
	})
	if err != nil {
		return org.BrandKit{}, mapEntOrgError(err)
	}
	return mapEntBrandKit(created), nil
}

// DeleteBrandKit hard-deletes a brand kit using SkipSoftDelete so its 0..15 slot is
// immediately freed for reuse.
func (s *EntOrgStore) DeleteBrandKit(ctx context.Context, orgID, kitID string) error {
	sctx := SkipSoftDelete(storeContext(ctx))
	var affected int
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if _, err := lockOrgTx(sctx, tx, orgID); err != nil {
			return err
		}
		n, err := tx.BrandKit.Delete().
			Where(brandkit.IDEQ(kitID), brandkit.OrgIDEQ(orgID)).
			Exec(sctx)
		if err != nil {
			return err
		}
		affected = n
		return nil
	})
	if err != nil {
		return mapEntOrgError(err)
	}
	if affected == 0 {
		return org.ErrNotFound
	}
	return nil
}

// AppendAuditEvent appends an immutable compliance event to org_audit_events.
func (s *EntOrgStore) AppendAuditEvent(ctx context.Context, event org.AuditEvent) error {
	sctx := storeContext(ctx)
	if _, err := s.client.Organization.Get(sctx, event.OrgID); err != nil {
		return mapEntOrgError(err)
	}

	if event.ID == "" {
		event.ID = uuid.NewString()
	}
	meta := event.Metadata
	if meta == nil {
		meta = map[string]any{}
	}
	metaBytes, err := json.Marshal(meta)
	if err != nil {
		return err
	}

	create := s.client.OrgAuditEvent.Create().
		SetID(event.ID).
		SetOrgID(event.OrgID).
		SetActorUserID(event.ActorUserID).
		SetAction(event.Action).
		SetResourceType(event.TargetType).
		SetResourceID(event.TargetID).
		SetMetadataJSON(string(metaBytes)).
		SetIPHash(event.IPHash)
	if !event.CreatedAt.IsZero() {
		create.SetCreatedAt(event.CreatedAt.UTC())
	}

	_, err = create.Save(sctx)
	return mapEntOrgError(err)
}

// ListAuditEvents returns append-only audit events for orgID in reverse chronological order.
func (s *EntOrgStore) ListAuditEvents(ctx context.Context, orgID string, limit int) ([]org.AuditEvent, error) {
	sctx := storeContext(ctx)
	if _, err := s.client.Organization.Get(sctx, orgID); err != nil {
		return nil, mapEntOrgError(err)
	}

	q := s.client.OrgAuditEvent.Query().
		Where(orgauditevent.OrgIDEQ(orgID)).
		Order(ent.Desc(orgauditevent.FieldCreatedAt), ent.Desc(orgauditevent.FieldID))
	if limit > 0 {
		q = q.Limit(limit)
	}
	rows, err := q.All(sctx)
	if err != nil {
		return nil, mapEntOrgError(err)
	}

	out := make([]org.AuditEvent, 0, len(rows))
	for _, row := range rows {
		var meta map[string]any
		if row.MetadataJSON != "" {
			_ = json.Unmarshal([]byte(row.MetadataJSON), &meta)
		}
		if meta == nil {
			meta = map[string]any{}
		}
		out = append(out, org.AuditEvent{
			ID:          row.ID,
			OrgID:       row.OrgID,
			ActorUserID: row.ActorUserID,
			Action:      row.Action,
			TargetType:  row.ResourceType,
			TargetID:    row.ResourceID,
			Metadata:    meta,
			IPHash:      row.IPHash,
			CreatedAt:   row.CreatedAt,
		})
	}
	return out, nil
}

func (s *EntOrgStore) hydrateMember(ctx context.Context, mem *ent.OrgMember) (org.Member, error) {
	out := org.Member{
		OrgID:    mem.OrgID,
		UserID:   mem.UserID,
		Role:     auth.Role(mem.Role),
		JoinedAt: mem.CreatedAt,
	}
	u, err := s.client.User.Get(ctx, mem.UserID)
	if err == nil && u != nil {
		out.Email = u.Email
		out.DisplayName = u.DisplayName
	} else if err != nil && !ent.IsNotFound(err) {
		return org.Member{}, mapEntOrgError(err)
	}
	return out, nil
}

func ensureEntUserTx(ctx context.Context, tx *ent.Tx, isPG bool, userID, email, displayName string) error {
	userID = strings.TrimSpace(userID)
	if userID == "" {
		return fmt.Errorf("%w: user_id is required", org.ErrInvalidInput)
	}
	if isPG {
		if _, err := tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(hashtext('user:' || $1))", userID); err != nil {
			return err
		}
	}

	existing, err := tx.User.Get(ctx, userID)
	if err == nil && existing != nil {
		if displayName != "" && existing.DisplayName == "" {
			if _, err := tx.User.UpdateOneID(userID).SetDisplayName(displayName).Save(ctx); err != nil {
				return err
			}
		}
		return nil
	}
	if err != nil && !ent.IsNotFound(err) {
		return err
	}

	normEmail := strings.ToLower(strings.TrimSpace(email))
	if normEmail == "" {
		normEmail = userID + "@users.usedante.app"
	}

	// Serialize concurrent distinct user IDs claiming the same email so the unique email
	// constraint never aborts a PostgreSQL transaction with SQLSTATE 23505.
	if isPG {
		if _, err := tx.ExecContext(ctx, "SELECT pg_advisory_xact_lock(hashtext('user_email:' || $1))", normEmail); err != nil {
			return err
		}
	}

	// If another user row already claimed this email, fall back to a deterministic unique email
	// rather than failing membership creation for an already-authenticated user ID.
	existsByEmail, emailErr := tx.User.Query().Where(user.EmailEQ(normEmail)).Exist(ctx)
	if emailErr != nil {
		return emailErr
	}
	if existsByEmail {
		normEmail = fmt.Sprintf("%s+%s", userID, normEmail)
		stillExists, retryErr := tx.User.Query().Where(user.EmailEQ(normEmail)).Exist(ctx)
		if retryErr != nil {
			return retryErr
		}
		if stillExists {
			normEmail = fmt.Sprintf("%s+%s@users.usedante.app", userID, uuid.NewString()[:8])
		}
	}

	return tx.User.Create().
		SetID(userID).
		SetEmail(normEmail).
		SetDisplayName(displayName).
		OnConflictColumns(user.FieldID).
		DoNothing().
		Exec(ctx)
}

func workspaceSlug(ws org.Workspace) string {
	base := strings.ToLower(strings.TrimSpace(ws.Name))
	var b strings.Builder
	lastDash := false
	for _, r := range base {
		if (r >= 'a' && r <= 'z') || (r >= '0' && r <= '9') {
			b.WriteRune(r)
			lastDash = false
		} else if !lastDash && b.Len() > 0 {
			b.WriteByte('-')
			lastDash = true
		}
	}
	slug := strings.Trim(b.String(), "-")
	if slug == "" {
		return "default"
	}
	return slug
}

func mapEntOrganization(o *ent.Organization) org.Organization {
	return org.Organization{
		ID:                    o.ID,
		Slug:                  o.Slug,
		Name:                  o.Name,
		PlanTier:              o.PlanTier,
		SeatLimit:             o.SeatLimit,
		BillingStatus:         "active",
		BillingCycle:          "monthly",
		EnforceLocalOnlyMedia: o.EnforceLocalOnlyMedia,
		AllowHostedAI:         o.AllowHostedAi,
		SSOEnforced:           o.SSOEnforced,
		RequireMFA:            o.RequireMfa,
		CreatedAt:             o.CreatedAt,
		UpdatedAt:             o.UpdatedAt,
	}
}

func mapEntInvite(inv *ent.OrgInvite) org.Invite {
	return org.Invite{
		ID:         inv.ID,
		OrgID:      inv.OrgID,
		Email:      inv.Email,
		Role:       auth.Role(inv.Role),
		TokenHash:  inv.TokenHash,
		InvitedBy:  inv.InvitedBy,
		ExpiresAt:  inv.ExpiresAt,
		AcceptedAt: inv.AcceptedAt,
		CreatedAt:  inv.CreatedAt,
	}
}

func mapEntBrandKit(row *ent.BrandKit) org.BrandKit {
	var p brandKitPayload
	if row.PayloadJSON != "" {
		_ = json.Unmarshal([]byte(row.PayloadJSON), &p)
	}
	if p.ReferenceAssets == nil {
		p.ReferenceAssets = []string{}
	}
	return org.BrandKit{
		ID:              row.ID,
		OrgID:           row.OrgID,
		SlotIndex:       row.SlotIndex,
		Name:            row.Name,
		ChannelHandle:   p.ChannelHandle,
		PrimaryColorHex: p.PrimaryColorHex,
		AccentColorHex:  p.AccentColorHex,
		FontFamily:      p.FontFamily,
		VoiceNotes:      p.VoiceNotes,
		ReferenceAssets: p.ReferenceAssets,
		CreatedAt:       row.CreatedAt,
		UpdatedAt:       row.UpdatedAt,
	}
}

func mapEntOrgError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, org.ErrNotFound) ||
		errors.Is(err, org.ErrForbidden) ||
		errors.Is(err, org.ErrInvalidInput) ||
		errors.Is(err, org.ErrConflict) ||
		errors.Is(err, org.ErrSeatLimitReached) ||
		errors.Is(err, org.ErrLastOwnerProtected) ||
		errors.Is(err, org.ErrBrandKitLimitReached) ||
		errors.Is(err, org.ErrInviteExpired) ||
		errors.Is(err, org.ErrSecretDetected) {
		return err
	}
	if errors.Is(err, ErrSecretFirewallBlocked) {
		return org.ErrSecretDetected
	}
	if ent.IsNotFound(err) {
		return org.ErrNotFound
	}
	if ent.IsConstraintError(err) {
		return org.ErrConflict
	}
	return err
}

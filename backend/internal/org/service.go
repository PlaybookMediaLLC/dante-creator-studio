// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

// Package org implements multi-tenant organizations, workspaces, RBAC membership,
// invitations, channel brand kits (up to 16 per org), enterprise NDA security policies,
// and append-only audit logging backed by MemoryStore or PostgresStore (pgx/v5).
package org

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"maps"
	"regexp"
	"slices"
	"sort"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// MaxBrandKitsPerOrg is the hard upper bound on channel BrandKitProfiles per organization.
	MaxBrandKitsPerOrg = 16
	// DefaultInviteTTL is the default lifetime for an organization email invitation.
	DefaultInviteTTL = 7 * 24 * time.Hour
	// MaxInviteTTL is the maximum allowed lifetime for an organization email invitation.
	MaxInviteTTL = 30 * 24 * time.Hour
	// DefaultAuditLogLimit is the default page size for GET /v1/orgs/{orgId}/audit-logs.
	DefaultAuditLogLimit = 50
	// MaxAuditLogLimit is the maximum page size for GET /v1/orgs/{orgId}/audit-logs.
	MaxAuditLogLimit = 200
)

// Domain sentinel errors returned by Service and Store implementations.
var (
	ErrNotFound             = errors.New("resource not found")
	ErrForbidden            = errors.New("forbidden")
	ErrInvalidInput         = errors.New("invalid input")
	ErrConflict             = errors.New("conflict")
	ErrSeatLimitReached     = errors.New("organization seat limit reached")
	ErrLastOwnerProtected   = errors.New("cannot remove or demote the last organization owner")
	ErrBrandKitLimitReached = errors.New("organization brand kit limit (16) reached")
	ErrInviteExpired        = errors.New("invite expired or inactive")
	ErrSecretDetected       = errors.New("payload rejected: secret material detected (INV-17)")
	ErrMFARequired          = auth.ErrMFARequired
	ErrSSORequired          = auth.ErrSSORequired
)

var (
	slugPattern     = regexp.MustCompile(`^[a-z0-9]([a-z0-9-]{0,62}[a-z0-9])?$`)
	hexColorPattern = regexp.MustCompile(`^#[0-9A-Fa-f]{6}$`)
)

// Organization represents a Dante Cloud tenant organization.
type Organization struct {
	ID                    string    `json:"id"`
	Slug                  string    `json:"slug"`
	Name                  string    `json:"name"`
	PlanTier              string    `json:"plan_tier"`
	SeatLimit             int       `json:"seat_limit"`
	BillingStatus         string    `json:"billing_status"`
	BillingCycle          string    `json:"billing_cycle"`
	EnforceLocalOnlyMedia bool      `json:"enforce_local_only_media"`
	AllowHostedAI         bool      `json:"allow_hosted_ai"`
	SSOEnforced           bool      `json:"sso_enforced"`
	RequireMFA            bool      `json:"require_mfa"`
	CreatedAt             time.Time `json:"created_at"`
	UpdatedAt             time.Time `json:"updated_at"`
}

// Workspace represents a production workspace belonging to an organization.
type Workspace struct {
	ID              string    `json:"id"`
	OrgID           string    `json:"org_id"`
	Name            string    `json:"name"`
	DefaultTimebase string    `json:"default_timebase"`
	DefaultStartTC  string    `json:"default_start_tc"`
	CreatedAt       time.Time `json:"created_at"`
	UpdatedAt       time.Time `json:"updated_at"`
}

// OrgMembership pairs an Organization with the caller's authoritative RBAC role.
type OrgMembership struct {
	Organization       Organization `json:"organization"`
	Role               auth.Role    `json:"role"`
	DefaultWorkspaceID string       `json:"default_workspace_id,omitempty"`
}

// Member represents a user's membership and role inside an organization.
type Member struct {
	OrgID       string    `json:"org_id"`
	UserID      string    `json:"user_id"`
	Email       string    `json:"email"`
	DisplayName string    `json:"display_name"`
	Role        auth.Role `json:"role"`
	JoinedAt    time.Time `json:"joined_at"`
}

// Invite represents an organization invitation (raw token is never stored).
type Invite struct {
	ID         string     `json:"id"`
	OrgID      string     `json:"org_id"`
	Email      string     `json:"email"`
	Role       auth.Role  `json:"role"`
	TokenHash  string     `json:"-"`
	InvitedBy  string     `json:"invited_by"`
	ExpiresAt  time.Time  `json:"expires_at"`
	AcceptedAt *time.Time `json:"accepted_at,omitempty"`
	RevokedAt  *time.Time `json:"revoked_at,omitempty"`
	CreatedAt  time.Time  `json:"created_at"`
}

// CreatedInvite is returned once when an invitation is created, carrying the raw token.
type CreatedInvite struct {
	Invite Invite `json:"invite"`
	Token  string `json:"token"`
}

// SecurityPolicy represents an organization's Enterprise NDA, AI, SSO, and MFA posture.
type SecurityPolicy struct {
	OrgID                 string    `json:"org_id"`
	EnforceLocalOnlyMedia bool      `json:"enforce_local_only_media"`
	AllowHostedAI         bool      `json:"allow_hosted_ai"`
	SSOEnforced           bool      `json:"sso_enforced"`
	RequireMFA            bool      `json:"require_mfa"`
	UpdatedAt             time.Time `json:"updated_at"`
}

// BrandKit represents one of up to 16 channel brand kit profiles in an organization.
type BrandKit struct {
	ID              string    `json:"id"`
	OrgID           string    `json:"org_id"`
	SlotIndex       int       `json:"slot_index"`
	Name            string    `json:"name"`
	ChannelHandle   string    `json:"channel_handle"`
	PrimaryColorHex string    `json:"primary_color_hex"`
	AccentColorHex  string    `json:"accent_color_hex"`
	FontFamily      string    `json:"font_family"`
	VoiceNotes      string    `json:"voice_notes"`
	ReferenceAssets []string  `json:"reference_assets"`
	CreatedAt       time.Time `json:"created_at"`
	UpdatedAt       time.Time `json:"updated_at"`
}

// AuditEvent is an append-only compliance record for an organization mutation.
type AuditEvent struct {
	ID          string         `json:"id"`
	OrgID       string         `json:"org_id"`
	ActorUserID string         `json:"actor_user_id"`
	Action      string         `json:"action"`
	TargetType  string         `json:"target_type"`
	TargetID    string         `json:"target_id"`
	Metadata    map[string]any `json:"metadata"`
	IPHash      string         `json:"ip_hash"`
	CreatedAt   time.Time      `json:"created_at"`
}

// CreateOrgRequest defines inputs for creating a new organization.
type CreateOrgRequest struct {
	Name      string `json:"name"`
	Slug      string `json:"slug"`
	PlanTier  string `json:"plan_tier,omitempty"`
	SeatLimit int    `json:"seat_limit,omitempty"`
}

// UpdateSecurityPolicyRequest defines inputs for PATCH /v1/orgs/{orgId}/security.
type UpdateSecurityPolicyRequest struct {
	EnforceLocalOnlyMedia *bool `json:"enforce_local_only_media,omitempty"`
	AllowHostedAI         *bool `json:"allow_hosted_ai,omitempty"`
	SSOEnforced           *bool `json:"sso_enforced,omitempty"`
	RequireMFA            *bool `json:"require_mfa,omitempty"`
}

// UpsertMemberRequest defines inputs for POST /v1/orgs/{orgId}/members.
type UpsertMemberRequest struct {
	UserID      string    `json:"user_id"`
	Email       string    `json:"email"`
	DisplayName string    `json:"display_name,omitempty"`
	Role        auth.Role `json:"role"`
}

// CreateInviteRequest defines inputs for POST /v1/orgs/{orgId}/invites.
type CreateInviteRequest struct {
	Email        string    `json:"email"`
	Role         auth.Role `json:"role"`
	ExpiresHours int       `json:"expires_hours,omitempty"`
}

// CreateBrandKitRequest defines inputs for POST /v1/orgs/{orgId}/brand-kits.
type CreateBrandKitRequest struct {
	Name            string   `json:"name"`
	ChannelHandle   string   `json:"channel_handle,omitempty"`
	PrimaryColorHex string   `json:"primary_color_hex,omitempty"`
	AccentColorHex  string   `json:"accent_color_hex,omitempty"`
	FontFamily      string   `json:"font_family,omitempty"`
	VoiceNotes      string   `json:"voice_notes,omitempty"`
	ReferenceAssets []string `json:"reference_assets,omitempty"`
}

// Store defines the persistence contract for organization, RBAC, brand kit,
// security policy, and append-only audit data.
type Store interface {
	CreateOrg(ctx context.Context, org Organization, defaultWS Workspace, owner Member) (OrgMembership, error)
	ReconcileExternalOrg(ctx context.Context, orgID, slug, name string, owner Member, now time.Time) error
	ListOrgsForUser(ctx context.Context, userID string) ([]OrgMembership, error)
	GetOrg(ctx context.Context, orgID string) (Organization, error)
	GetOrgByWorkspaceID(ctx context.Context, workspaceID string) (Organization, error)
	UpdatePlan(ctx context.Context, orgID, planTier string, seatLimit int, updatedAt time.Time) (Organization, error)
	UpdateSecurityPolicy(ctx context.Context, orgID string, enforceLocalOnlyMedia, allowHostedAI, ssoEnforced, requireMFA bool, updatedAt time.Time) (SecurityPolicy, error)
	PatchSecurityPolicy(ctx context.Context, orgID string, patch UpdateSecurityPolicyRequest, updatedAt time.Time) (prev SecurityPolicy, updated SecurityPolicy, err error)

	GetMember(ctx context.Context, orgID, userID string) (Member, error)
	ListMembers(ctx context.Context, orgID string) ([]Member, error)
	UpsertMember(ctx context.Context, member Member) (Member, error)
	UpsertMemberAs(ctx context.Context, actorUserID string, actorRole auth.Role, member Member) (Member, error)
	EnsureMemberWithSeatExpansion(ctx context.Context, orgID string, member Member, now time.Time) (Member, error)
	RemoveMember(ctx context.Context, orgID, userID string) error
	RemoveMemberAs(ctx context.Context, actorUserID string, actorRole auth.Role, orgID, userID string) (auth.Role, error)
	SyncMemberRole(ctx context.Context, orgID, userID string, role auth.Role) error
	ForceRemoveMember(ctx context.Context, orgID, userID string) error

	CreateInvite(ctx context.Context, invite Invite) (Invite, error)
	AcceptInviteByTokenHash(ctx context.Context, tokenHash string, userID, email, displayName string, now time.Time) (Member, Invite, error)

	ListBrandKits(ctx context.Context, orgID string) ([]BrandKit, error)
	CreateBrandKit(ctx context.Context, kit BrandKit) (BrandKit, error)

	// Append-only audit log: intentionally exposes zero update or delete operations.
	AppendAuditEvent(ctx context.Context, event AuditEvent) error
	ListAuditEvents(ctx context.Context, orgID string, limit int) ([]AuditEvent, error)
}

// Service implements domain validation, RBAC enforcement, INV-17 secret checks,
// and append-only audit logging across all organization workflows.
type Service struct {
	store Store
	now   func() time.Time
}

// NewService constructs a Service backed by store.
func NewService(store Store) *Service {
	return &Service{
		store: store,
		now:   func() time.Time { return time.Now().UTC() },
	}
}

// ListOrgs returns all organizations where actor holds a membership.
// API keys fail closed if OrgID is empty and are strictly filtered to their scoped organization.
func (s *Service) ListOrgs(ctx context.Context, actor auth.Principal) ([]OrgMembership, error) {
	if strings.TrimSpace(actor.UserID) == "" {
		return nil, ErrForbidden
	}
	var scopedOrgID string
	if actor.IsAPIKey {
		scopedOrgID = strings.TrimSpace(actor.OrgID)
		if scopedOrgID == "" {
			return nil, ErrForbidden
		}
	}
	memberships, err := s.store.ListOrgsForUser(ctx, actor.UserID)
	if err != nil {
		return nil, err
	}
	if !actor.IsAPIKey {
		return memberships, nil
	}
	filtered := make([]OrgMembership, 0, 1)
	for _, m := range memberships {
		if m.Organization.ID == scopedOrgID {
			if actor.Role.Valid() && actor.Role.Rank() < m.Role.Rank() {
				m.Role = actor.Role
			}
			filtered = append(filtered, m)
		}
	}
	return filtered, nil
}

// CreateOrg creates a new organization, default workspace, and owner membership for actor.
func (s *Service) CreateOrg(ctx context.Context, actor auth.Principal, req CreateOrgRequest, ipHash string) (OrgMembership, error) {
	if strings.TrimSpace(actor.UserID) == "" {
		return OrgMembership{}, ErrForbidden
	}

	name := strings.TrimSpace(req.Name)
	slug := strings.ToLower(strings.TrimSpace(req.Slug))
	if name == "" || len(name) > 120 {
		return OrgMembership{}, fmt.Errorf("%w: name must be 1..120 characters", ErrInvalidInput)
	}
	if len(slug) < 2 || len(slug) > 64 || !slugPattern.MatchString(slug) {
		return OrgMembership{}, fmt.Errorf("%w: invalid organization slug", ErrInvalidInput)
	}
	if security.ContainsSecret(name) || security.ContainsSecret(slug) {
		return OrgMembership{}, ErrSecretDetected
	}

	reqTier := strings.ToLower(strings.TrimSpace(req.PlanTier))
	if reqTier != "" && reqTier != "free" {
		return OrgMembership{}, fmt.Errorf("%w: paid plan tiers can only be provisioned via billing", ErrForbidden)
	}
	if req.SeatLimit < 0 {
		return OrgMembership{}, fmt.Errorf("%w: seat_limit cannot be negative", ErrInvalidInput)
	}
	if req.SeatLimit > 1 {
		return OrgMembership{}, fmt.Errorf("%w: seat_limit above 1 can only be provisioned via billing", ErrForbidden)
	}
	planTier := "free"
	seatLimit := 1

	now := s.now()
	orgID := uuid.NewString()
	wsID := uuid.NewString()

	orgRec := Organization{
		ID:                    orgID,
		Slug:                  slug,
		Name:                  name,
		PlanTier:              planTier,
		SeatLimit:             seatLimit,
		BillingStatus:         "active",
		BillingCycle:          "monthly",
		EnforceLocalOnlyMedia: false,
		AllowHostedAI:         true,
		CreatedAt:             now,
		UpdatedAt:             now,
	}
	wsRec := Workspace{
		ID:              wsID,
		OrgID:           orgID,
		Name:            "Default Workspace",
		DefaultTimebase: "29.97_ndf",
		DefaultStartTC:  "01:00:00:00",
		CreatedAt:       now,
		UpdatedAt:       now,
	}
	email := strings.TrimSpace(actor.Email)
	if email == "" {
		email = actor.UserID + "@users.usedante.app"
	}
	ownerRec := Member{
		OrgID:    orgID,
		UserID:   actor.UserID,
		Email:    email,
		Role:     auth.RoleOwner,
		JoinedAt: now,
	}

	created, err := s.store.CreateOrg(ctx, orgRec, wsRec, ownerRec)
	if err != nil {
		return OrgMembership{}, err
	}

	if err := s.recordAudit(ctx, orgID, actor.UserID, "org.created", "organization", orgID, map[string]any{
		"slug":       slug,
		"plan_tier":  planTier,
		"seat_limit": seatLimit,
	}, ipHash); err != nil {
		return OrgMembership{}, err
	}

	return created, nil
}

// ApplyBillingPlan updates an organization's plan tier and seat limit from an authoritative
// server-side billing event (never exposed directly to unprivileged client callers).
func (s *Service) ApplyBillingPlan(ctx context.Context, orgID, planTier string, seatLimit int) (Organization, error) {
	normTier, defaultSeats, ok := normalizePlanTierAndSeats(planTier)
	if !ok {
		return Organization{}, fmt.Errorf("%w: invalid plan_tier", ErrInvalidInput)
	}
	if seatLimit <= 0 {
		seatLimit = defaultSeats
	}
	return s.store.UpdatePlan(ctx, orgID, normTier, seatLimit, s.now())
}

// SyncExternalOrg idempotently provisions an organization created in Better Auth into Go's
// authoritative org store (always initialized to free tier; invoked strictly from verified
// HMAC-SHA256 Better Auth lifecycle webhooks).
func (s *Service) SyncExternalOrg(ctx context.Context, orgID, slug, name, ownerUserID, ownerEmail, ownerDisplayName string) error {
	orgID = strings.TrimSpace(orgID)
	ownerUserID = strings.TrimSpace(ownerUserID)
	if orgID == "" || ownerUserID == "" {
		return fmt.Errorf("%w: org_id and user_id are required", ErrInvalidInput)
	}
	name = strings.TrimSpace(name)
	if name == "" {
		name = "Dante Studio"
	}
	if len(name) > 120 {
		name = name[:120]
	}
	slug = strings.ToLower(strings.TrimSpace(slug))
	if len(slug) < 2 || len(slug) > 64 || !slugPattern.MatchString(slug) {
		slug = "org-" + strings.ToLower(orgID)
		if len(slug) > 64 {
			slug = slug[:64]
		}
	}
	if security.ContainsSecret(name) || security.ContainsSecret(slug) || security.ContainsSecret(ownerDisplayName) {
		return ErrSecretDetected
	}
	now := s.now()
	email := strings.ToLower(strings.TrimSpace(ownerEmail))
	if email == "" {
		email = ownerUserID + "@users.usedante.app"
	}
	ownerRec := Member{
		OrgID:       orgID,
		UserID:      ownerUserID,
		Email:       email,
		DisplayName: strings.TrimSpace(ownerDisplayName),
		Role:        auth.RoleOwner,
		JoinedAt:    now,
	}
	if _, err := s.store.GetOrg(ctx, orgID); err == nil {
		// An out-of-order member.added webhook may have bootstrapped a placeholder org
		// ("Dante Studio" / "org-<id>") without the owner membership. Reconcile real org
		// metadata and ensure the owner member exists atomically.
		return s.store.ReconcileExternalOrg(ctx, orgID, slug, name, ownerRec, now)
	}
	orgRec := Organization{
		ID:            orgID,
		Slug:          slug,
		Name:          name,
		PlanTier:      "free",
		SeatLimit:     1,
		BillingStatus: "active",
		BillingCycle:  "monthly",
		AllowHostedAI: true,
		CreatedAt:     now,
		UpdatedAt:     now,
	}
	wsRec := Workspace{
		ID:              uuid.NewString(),
		OrgID:           orgID,
		Name:            "Default Workspace",
		DefaultTimebase: "29.97_ndf",
		DefaultStartTC:  "01:00:00:00",
		CreatedAt:       now,
		UpdatedAt:       now,
	}
	_, err := s.store.CreateOrg(ctx, orgRec, wsRec, ownerRec)
	if errors.Is(err, ErrConflict) {
		// If a concurrent member.added bootstrapped the org while CreateOrg was in flight,
		// reconcile placeholder metadata and ensure the owner membership exists.
		if _, getErr := s.store.GetOrg(ctx, orgID); getErr == nil {
			return s.store.ReconcileExternalOrg(ctx, orgID, slug, name, ownerRec, now)
		}
		return nil
	}
	return err
}

// SyncExternalMember idempotently syncs an organization membership created or accepted in
// Better Auth into Go's authoritative org store (invoked strictly from verified HMAC webhooks).
func (s *Service) SyncExternalMember(ctx context.Context, orgID, userID, email, displayName string, role auth.Role) error {
	orgID = strings.TrimSpace(orgID)
	userID = strings.TrimSpace(userID)
	if orgID == "" || userID == "" {
		return fmt.Errorf("%w: org_id and user_id are required", ErrInvalidInput)
	}
	if !role.Valid() {
		role = auth.RoleEditor
	}
	if security.ContainsSecret(displayName) {
		return ErrSecretDetected
	}
	email = strings.ToLower(strings.TrimSpace(email))
	if email == "" {
		email = userID + "@users.usedante.app"
	}
	_, err := s.store.GetOrg(ctx, orgID)
	if errors.Is(err, ErrNotFound) {
		// Better Auth may deliver member.added 1-2ms concurrently before organization.created
		// commits. Retry briefly (up to 150ms total) so the real org record lands first; if
		// still absent, idempotently bootstrap the free-tier placeholder org so /v1/internal/auth/events
		// never returns a transient 500 during org creation.
		backoffs := []time.Duration{10 * time.Millisecond, 20 * time.Millisecond, 30 * time.Millisecond, 40 * time.Millisecond, 50 * time.Millisecond}
		for _, wait := range backoffs {
			timer := time.NewTimer(wait)
			select {
			case <-ctx.Done():
				timer.Stop()
				return ctx.Err()
			case <-timer.C:
			}
			_, err = s.store.GetOrg(ctx, orgID)
			if !errors.Is(err, ErrNotFound) {
				break
			}
		}
		if errors.Is(err, ErrNotFound) {
			now := s.now()
			slug := placeholderOrgSlug(orgID)
			_, createErr := s.store.CreateOrg(ctx,
				Organization{
					ID:            orgID,
					Slug:          slug,
					Name:          "Dante Studio",
					PlanTier:      "free",
					SeatLimit:     1,
					BillingStatus: "active",
					BillingCycle:  "monthly",
					AllowHostedAI: true,
					CreatedAt:     now,
					UpdatedAt:     now,
				},
				Workspace{
					ID:              uuid.NewString(),
					OrgID:           orgID,
					Name:            "Default Workspace",
					DefaultTimebase: "29.97_ndf",
					DefaultStartTC:  "01:00:00:00",
					CreatedAt:       now,
					UpdatedAt:       now,
				},
				Member{
					OrgID:       orgID,
					UserID:      userID,
					Email:       email,
					DisplayName: strings.TrimSpace(displayName),
					Role:        role,
					JoinedAt:    now,
				},
			)
			if createErr == nil {
				return nil
			}
			if !errors.Is(createErr, ErrConflict) {
				return createErr
			}
			_, err = s.store.GetOrg(ctx, orgID)
		}
	}
	if err != nil {
		return err
	}
	now := s.now()
	member := Member{
		OrgID:       orgID,
		UserID:      userID,
		Email:       email,
		DisplayName: strings.TrimSpace(displayName),
		Role:        role,
		JoinedAt:    now,
	}
	// Atomically ensure membership and expand seat_limit by 1 ONLY if needed,
	// without ever overwriting a concurrent billing plan_tier upgrade.
	_, err = s.store.EnsureMemberWithSeatExpansion(ctx, orgID, member, now)
	return err
}

func placeholderOrgSlug(orgID string) string {
	slug := "org-" + strings.ToLower(strings.TrimSpace(orgID))
	if len(slug) > 64 {
		slug = slug[:64]
	}
	return slug
}

// SyncExternalMemberRole updates an existing member's RBAC role from an authoritative
// Better Auth member.role_updated lifecycle webhook without requiring an interactive actor.
func (s *Service) SyncExternalMemberRole(ctx context.Context, orgID, userID string, role auth.Role) error {
	orgID = strings.TrimSpace(orgID)
	userID = strings.TrimSpace(userID)
	if orgID == "" || userID == "" {
		return fmt.Errorf("%w: org_id and user_id are required", ErrInvalidInput)
	}
	normRole := auth.Role(strings.ToLower(strings.TrimSpace(string(role))))
	if !normRole.Valid() {
		return fmt.Errorf("%w: invalid role %q", ErrInvalidInput, role)
	}
	return s.store.SyncMemberRole(ctx, orgID, userID, normRole)
}

// SyncExternalMemberRemoved removes a member from org_members in response to an authoritative
// Better Auth member.removed lifecycle webhook, returning nil idempotently if already absent.
func (s *Service) SyncExternalMemberRemoved(ctx context.Context, orgID, userID string) error {
	orgID = strings.TrimSpace(orgID)
	userID = strings.TrimSpace(userID)
	if orgID == "" || userID == "" {
		return fmt.Errorf("%w: org_id and user_id are required", ErrInvalidInput)
	}
	err := s.store.ForceRemoveMember(ctx, orgID, userID)
	if errors.Is(err, ErrNotFound) {
		return nil
	}
	return err
}

// IsLocalOnlyNDAEnabledForWorkspace reports whether the organization owning workspaceID
// (or falling back to orgID when workspaceID == orgID) enforces Enterprise NDA local-only media.
// It NEVER fails open: store errors and unknown workspaces return an error so callers fail closed.
func (s *Service) IsLocalOnlyNDAEnabledForWorkspace(ctx context.Context, workspaceID string) (bool, error) {
	wsID := strings.TrimSpace(workspaceID)
	if wsID == "" {
		return false, fmt.Errorf("%w: workspace_id is required", ErrInvalidInput)
	}
	o, err := s.store.GetOrgByWorkspaceID(ctx, wsID)
	if err == nil {
		return o.EnforceLocalOnlyMedia, nil
	}
	if !errors.Is(err, ErrNotFound) {
		return false, err
	}
	// Fallback lookup by orgID when callers scope workspaceID == orgID.
	o, err = s.store.GetOrg(ctx, wsID)
	if err != nil {
		// Solo personal workspaces (`personal:<userId>`) are not attached to an Enterprise
		// organization; real store errors still fail closed.
		if errors.Is(err, ErrNotFound) && strings.HasPrefix(wsID, "personal:") && len(wsID) > len("personal:") {
			return false, nil
		}
		return false, err
	}
	return o.EnforceLocalOnlyMedia, nil
}

// IsLocalOnlyNDAEnabled reports whether an organization currently enforces local-only media NDA mode.
// Fails closed (returns true) if lookup fails.
func (s *Service) IsLocalOnlyNDAEnabled(ctx context.Context, orgID string) bool {
	enabled, err := s.IsLocalOnlyNDAEnabledForWorkspace(ctx, orgID)
	if err != nil {
		return true
	}
	return enabled
}

// WorkspaceBelongsToOrg reports whether workspaceID belongs to orgID (or equals orgID
// for org-scoped fallback). Store errors are returned so callers fail closed.
func (s *Service) WorkspaceBelongsToOrg(ctx context.Context, orgID, workspaceID string) (bool, error) {
	orgID = strings.TrimSpace(orgID)
	wsID := strings.TrimSpace(workspaceID)
	if orgID == "" || wsID == "" {
		return false, nil
	}
	if wsID == orgID {
		return true, nil
	}
	o, err := s.store.GetOrgByWorkspaceID(ctx, wsID)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return false, nil
		}
		return false, err
	}
	return o.ID == orgID, nil
}

// ResolveLivePolicy loads authoritative live membership and security policy for (orgID, userID).
// Returns (membership, false, nil) when the user is not an active member of orgID.
func (s *Service) ResolveLivePolicy(ctx context.Context, orgID, userID string) (OrgMembership, bool, error) {
	orgID = strings.TrimSpace(orgID)
	userID = strings.TrimSpace(userID)
	if orgID == "" || userID == "" {
		return OrgMembership{}, false, nil
	}
	member, err := s.store.GetMember(ctx, orgID, userID)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return OrgMembership{}, false, nil
		}
		return OrgMembership{}, false, err
	}
	orgRec, err := s.store.GetOrg(ctx, orgID)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return OrgMembership{}, false, nil
		}
		return OrgMembership{}, false, err
	}
	var defaultWSID string
	if memberships, listErr := s.store.ListOrgsForUser(ctx, userID); listErr == nil {
		for _, m := range memberships {
			if m.Organization.ID == orgID {
				defaultWSID = m.DefaultWorkspaceID
				break
			}
		}
	}
	return OrgMembership{
		Organization:       orgRec,
		Role:               member.Role,
		DefaultWorkspaceID: defaultWSID,
	}, true, nil
}

func (s *Service) GetSecurityPolicy(ctx context.Context, actor auth.Principal, orgID string) (SecurityPolicy, error) {
	if _, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleEditor); err != nil {
		return SecurityPolicy{}, err
	}
	orgRec, err := s.store.GetOrg(ctx, orgID)
	if err != nil {
		return SecurityPolicy{}, err
	}
	return SecurityPolicy{
		OrgID:                 orgRec.ID,
		EnforceLocalOnlyMedia: orgRec.EnforceLocalOnlyMedia,
		AllowHostedAI:         orgRec.AllowHostedAI,
		SSOEnforced:           orgRec.SSOEnforced,
		RequireMFA:            orgRec.RequireMFA,
		UpdatedAt:             orgRec.UpdatedAt,
	}, nil
}

// UpdateSecurityPolicy updates Enterprise NDA, hosted-AI, SSO, and MFA flags (admin+ required) and writes an audit event.
func (s *Service) UpdateSecurityPolicy(
	ctx context.Context,
	actor auth.Principal,
	orgID string,
	req UpdateSecurityPolicyRequest,
	ipHash string,
) (SecurityPolicy, error) {
	if _, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleAdmin); err != nil {
		return SecurityPolicy{}, err
	}
	if req.EnforceLocalOnlyMedia == nil && req.AllowHostedAI == nil && req.SSOEnforced == nil && req.RequireMFA == nil {
		return SecurityPolicy{}, fmt.Errorf("%w: at least one security field must be provided", ErrInvalidInput)
	}

	prev, updated, err := s.store.PatchSecurityPolicy(ctx, orgID, req, s.now())
	if err != nil {
		return SecurityPolicy{}, err
	}

	if err := s.recordAudit(ctx, orgID, actor.UserID, "org.security.updated", "organization", orgID, map[string]any{
		"prev_enforce_local_only_media": prev.EnforceLocalOnlyMedia,
		"next_enforce_local_only_media": updated.EnforceLocalOnlyMedia,
		"prev_allow_hosted_ai":          prev.AllowHostedAI,
		"next_allow_hosted_ai":          updated.AllowHostedAI,
		"prev_sso_enforced":             prev.SSOEnforced,
		"next_sso_enforced":             updated.SSOEnforced,
		"prev_require_mfa":              prev.RequireMFA,
		"next_require_mfa":              updated.RequireMFA,
	}, ipHash); err != nil {
		return SecurityPolicy{}, err
	}

	return updated, nil
}

// ListMembers lists all members of orgID (any org member allowed).
func (s *Service) ListMembers(ctx context.Context, actor auth.Principal, orgID string) ([]Member, error) {
	if _, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleEditor); err != nil {
		return nil, err
	}
	return s.store.ListMembers(ctx, orgID)
}

// UpsertMember adds or updates an organization member (admin+ required; owner role changes require owner).
func (s *Service) UpsertMember(
	ctx context.Context,
	actor auth.Principal,
	orgID string,
	req UpsertMemberRequest,
	ipHash string,
) (Member, error) {
	actorMember, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleAdmin)
	if err != nil {
		return Member{}, err
	}

	targetUserID := strings.TrimSpace(req.UserID)
	email := strings.ToLower(strings.TrimSpace(req.Email))
	displayName := strings.TrimSpace(req.DisplayName)

	if targetUserID == "" || email == "" || !strings.Contains(email, "@") || len(email) > 320 {
		return Member{}, fmt.Errorf("%w: valid user_id and email are required", ErrInvalidInput)
	}
	if len(displayName) > 120 {
		return Member{}, fmt.Errorf("%w: display_name exceeds 120 characters", ErrInvalidInput)
	}
	if !req.Role.Valid() {
		return Member{}, fmt.Errorf("%w: invalid role %q", ErrInvalidInput, req.Role)
	}
	if security.ContainsSecret(email) || security.ContainsSecret(displayName) {
		return Member{}, ErrSecretDetected
	}

	// Prevent privilege escalation: only owners can grant owner role or modify an existing owner.
	// Checked here as a fast path and re-verified atomically inside the locked store transaction.
	if req.Role == auth.RoleOwner && actorMember.Role != auth.RoleOwner {
		return Member{}, ErrForbidden
	}

	saved, err := s.store.UpsertMemberAs(ctx, actor.UserID, actorMember.Role, Member{
		OrgID:       orgID,
		UserID:      targetUserID,
		Email:       email,
		DisplayName: displayName,
		Role:        req.Role,
		JoinedAt:    s.now(),
	})
	if err != nil {
		return Member{}, err
	}

	if err := s.recordAudit(ctx, orgID, actor.UserID, "org.member.upserted", "member", targetUserID, map[string]any{
		"role": string(saved.Role),
	}, ipHash); err != nil {
		return Member{}, err
	}

	return saved, nil
}

// RemoveMember removes targetUserID from orgID (admin+ required; last owner protected).
func (s *Service) RemoveMember(ctx context.Context, actor auth.Principal, orgID, targetUserID, ipHash string) error {
	actorMember, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleAdmin)
	if err != nil {
		return err
	}

	targetUserID = strings.TrimSpace(targetUserID)
	if targetUserID == "" {
		return fmt.Errorf("%w: user_id is required", ErrInvalidInput)
	}

	removedRole, err := s.store.RemoveMemberAs(ctx, actor.UserID, actorMember.Role, orgID, targetUserID)
	if err != nil {
		return err
	}

	return s.recordAudit(ctx, orgID, actor.UserID, "org.member.removed", "member", targetUserID, map[string]any{
		"removed_role": string(removedRole),
	}, ipHash)
}

// CreateInvite generates a cryptographic invitation token (storing only its SHA-256 hash)
// and appends an audit event.
func (s *Service) CreateInvite(
	ctx context.Context,
	actor auth.Principal,
	orgID string,
	req CreateInviteRequest,
	ipHash string,
) (CreatedInvite, error) {
	actorMember, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleAdmin)
	if err != nil {
		return CreatedInvite{}, err
	}

	email := strings.ToLower(strings.TrimSpace(req.Email))
	if email == "" || !strings.Contains(email, "@") || len(email) > 320 {
		return CreatedInvite{}, fmt.Errorf("%w: valid email is required", ErrInvalidInput)
	}
	if !req.Role.Valid() {
		return CreatedInvite{}, fmt.Errorf("%w: invalid role", ErrInvalidInput)
	}
	if req.Role == auth.RoleOwner && actorMember.Role != auth.RoleOwner {
		return CreatedInvite{}, ErrForbidden
	}
	if security.ContainsSecret(email) {
		return CreatedInvite{}, ErrSecretDetected
	}

	const maxInviteHours = int(MaxInviteTTL / time.Hour)
	ttl := DefaultInviteTTL
	if req.ExpiresHours < 0 {
		return CreatedInvite{}, fmt.Errorf("%w: expires_hours cannot be negative", ErrInvalidInput)
	}
	if req.ExpiresHours > 0 {
		hours := req.ExpiresHours
		if hours > maxInviteHours {
			hours = maxInviteHours
		}
		ttl = time.Duration(hours) * time.Hour
	}

	rawToken, tokenHash, err := generateInviteToken()
	if err != nil {
		return CreatedInvite{}, err
	}

	now := s.now()
	invite := Invite{
		ID:        uuid.NewString(),
		OrgID:     orgID,
		Email:     email,
		Role:      req.Role,
		TokenHash: tokenHash,
		InvitedBy: actor.UserID,
		ExpiresAt: now.Add(ttl),
		CreatedAt: now,
	}

	created, err := s.store.CreateInvite(ctx, invite)
	if err != nil {
		return CreatedInvite{}, err
	}

	// Never record the raw invite token in audit metadata.
	if err := s.recordAudit(ctx, orgID, actor.UserID, "org.invite.created", "invite", created.ID, map[string]any{
		"email":      email,
		"role":       string(req.Role),
		"expires_at": created.ExpiresAt.Format(time.RFC3339),
	}, ipHash); err != nil {
		return CreatedInvite{}, err
	}

	return CreatedInvite{
		Invite: created,
		Token:  rawToken,
	}, nil
}

// AcceptInvite redeems a raw invitation token for actor and adds them to the organization.
// Enforces that actor.Email is present and matches the invited email (case-insensitively).
func (s *Service) AcceptInvite(ctx context.Context, actor auth.Principal, rawToken, ipHash string) (Member, error) {
	if strings.TrimSpace(actor.UserID) == "" || strings.TrimSpace(rawToken) == "" {
		return Member{}, ErrInvalidInput
	}
	email := strings.ToLower(strings.TrimSpace(actor.Email))
	if email == "" {
		return Member{}, fmt.Errorf("%w: verified email is required to accept invite", ErrForbidden)
	}

	sum := sha256.Sum256([]byte(rawToken))
	tokenHash := hex.EncodeToString(sum[:])

	member, inv, err := s.store.AcceptInviteByTokenHash(ctx, tokenHash, actor.UserID, email, "", s.now())
	if err != nil {
		return Member{}, err
	}

	if err := s.recordAudit(ctx, inv.OrgID, actor.UserID, "org.invite.accepted", "invite", inv.ID, map[string]any{
		"role": string(member.Role),
	}, ipHash); err != nil {
		return Member{}, err
	}

	return member, nil
}

// ListBrandKits lists all brand kits for orgID (any member allowed).
func (s *Service) ListBrandKits(ctx context.Context, actor auth.Principal, orgID string) ([]BrandKit, error) {
	if _, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleEditor); err != nil {
		return nil, err
	}
	return s.store.ListBrandKits(ctx, orgID)
}

// CreateBrandKit creates a new channel brand kit (up to 16 per org, admin+ required)
// and enforces INV-17 secret hygiene.
func (s *Service) CreateBrandKit(
	ctx context.Context,
	actor auth.Principal,
	orgID string,
	req CreateBrandKitRequest,
	ipHash string,
) (BrandKit, error) {
	if _, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleAdmin); err != nil {
		return BrandKit{}, err
	}

	name := strings.TrimSpace(req.Name)
	if name == "" || len(name) > 120 {
		return BrandKit{}, fmt.Errorf("%w: brand kit name must be 1..120 characters", ErrInvalidInput)
	}
	channelHandle := strings.TrimSpace(req.ChannelHandle)
	if len(channelHandle) > 120 {
		return BrandKit{}, fmt.Errorf("%w: channel_handle exceeds 120 characters", ErrInvalidInput)
	}
	primaryColor := strings.TrimSpace(req.PrimaryColorHex)
	if primaryColor == "" {
		primaryColor = "#111827"
	}
	if !hexColorPattern.MatchString(primaryColor) {
		return BrandKit{}, fmt.Errorf("%w: primary_color_hex must be #RRGGBB", ErrInvalidInput)
	}
	accentColor := strings.TrimSpace(req.AccentColorHex)
	if accentColor == "" {
		accentColor = "#F97316"
	}
	if !hexColorPattern.MatchString(accentColor) {
		return BrandKit{}, fmt.Errorf("%w: accent_color_hex must be #RRGGBB", ErrInvalidInput)
	}
	fontFamily := strings.TrimSpace(req.FontFamily)
	if fontFamily == "" {
		fontFamily = "SF Pro Display"
	}
	if len(fontFamily) > 120 {
		return BrandKit{}, fmt.Errorf("%w: font_family exceeds 120 characters", ErrInvalidInput)
	}
	voiceNotes := strings.TrimSpace(req.VoiceNotes)
	if len(voiceNotes) > 2000 {
		return BrandKit{}, fmt.Errorf("%w: voice_notes exceeds 2000 characters", ErrInvalidInput)
	}

	if security.ContainsSecret(name) ||
		security.ContainsSecret(channelHandle) ||
		security.ContainsSecret(fontFamily) ||
		security.ContainsSecret(voiceNotes) {
		return BrandKit{}, ErrSecretDetected
	}
	assets := make([]string, 0, len(req.ReferenceAssets))
	for _, a := range req.ReferenceAssets {
		trimmed := strings.TrimSpace(a)
		if trimmed == "" {
			continue
		}
		if security.ContainsSecret(trimmed) {
			return BrandKit{}, ErrSecretDetected
		}
		assets = append(assets, trimmed)
	}

	now := s.now()
	created, err := s.store.CreateBrandKit(ctx, BrandKit{
		ID:              uuid.NewString(),
		OrgID:           orgID,
		Name:            name,
		ChannelHandle:   channelHandle,
		PrimaryColorHex: primaryColor,
		AccentColorHex:  accentColor,
		FontFamily:      fontFamily,
		VoiceNotes:      voiceNotes,
		ReferenceAssets: assets,
		CreatedAt:       now,
		UpdatedAt:       now,
	})
	if err != nil {
		return BrandKit{}, err
	}

	if err := s.recordAudit(ctx, orgID, actor.UserID, "org.brand_kit.created", "brand_kit", created.ID, map[string]any{
		"name":       created.Name,
		"slot_index": created.SlotIndex,
	}, ipHash); err != nil {
		return BrandKit{}, err
	}

	return created, nil
}

// ListAuditEvents returns append-only audit log entries for orgID (admin+ required).
func (s *Service) ListAuditEvents(ctx context.Context, actor auth.Principal, orgID string, limit int) ([]AuditEvent, error) {
	if _, err := s.requireOrgRole(ctx, actor, orgID, auth.RoleAdmin); err != nil {
		return nil, err
	}
	if limit <= 0 {
		limit = DefaultAuditLogLimit
	}
	if limit > MaxAuditLogLimit {
		limit = MaxAuditLogLimit
	}
	return s.store.ListAuditEvents(ctx, orgID, limit)
}

func (s *Service) requireOrgRole(ctx context.Context, actor auth.Principal, orgID string, minRole auth.Role) (Member, error) {
	if strings.TrimSpace(actor.UserID) == "" || strings.TrimSpace(orgID) == "" {
		return Member{}, ErrForbidden
	}
	if actor.IsAPIKey {
		if strings.TrimSpace(actor.OrgID) == "" || strings.TrimSpace(actor.OrgID) != strings.TrimSpace(orgID) {
			return Member{}, ErrForbidden
		}
		if !actor.Role.Valid() {
			return Member{}, ErrForbidden
		}
	}
	member, err := s.store.GetMember(ctx, orgID, actor.UserID)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return Member{}, ErrForbidden
		}
		return Member{}, err
	}
	effectiveRole := member.Role
	if actor.IsAPIKey && actor.Role.Rank() < effectiveRole.Rank() {
		effectiveRole = actor.Role
	}
	if !effectiveRole.AtLeast(minRole) {
		return Member{}, ErrForbidden
	}
	member.Role = effectiveRole
	orgRec, err := s.store.GetOrg(ctx, orgID)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			return Member{}, ErrForbidden
		}
		return Member{}, err
	}
	if orgRec.RequireMFA && !actor.MFAVerified {
		return Member{}, ErrMFARequired
	}
	if orgRec.SSOEnforced && actor.AuthMethod != "sso" {
		return Member{}, ErrSSORequired
	}
	return member, nil
}

func (s *Service) recordAudit(
	ctx context.Context,
	orgID, actorUserID, action, targetType, targetID string,
	metadata map[string]any,
	ipHash string,
) error {
	if metadata == nil {
		metadata = map[string]any{}
	}
	return s.store.AppendAuditEvent(ctx, AuditEvent{
		ID:          uuid.NewString(),
		OrgID:       orgID,
		ActorUserID: actorUserID,
		Action:      action,
		TargetType:  targetType,
		TargetID:    targetID,
		Metadata:    metadata,
		IPHash:      ipHash,
		CreatedAt:   s.now(),
	})
}

func normalizePlanTierAndSeats(tier string) (string, int, bool) {
	switch strings.ToLower(strings.TrimSpace(tier)) {
	case "free":
		return "free", 1, true
	case "local_pro":
		return "local_pro", 1, true
	case "creator_pro", "pro":
		return "creator_pro", 3, true
	case "studio":
		return "studio", 10, true
	case "enterprise":
		return "enterprise", 50, true
	default:
		return "", 0, false
	}
}

func defaultSeatLimitForTier(tier string) (int, bool) {
	_, seats, ok := normalizePlanTierAndSeats(tier)
	return seats, ok
}

func generateInviteToken() (rawToken, tokenHash string, err error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", "", fmt.Errorf("generate invite token: %w", err)
	}
	rawToken = hex.EncodeToString(buf)
	sum := sha256.Sum256([]byte(rawToken))
	tokenHash = hex.EncodeToString(sum[:])
	return rawToken, tokenHash, nil
}

// ---------------------------------------------------------------------------
// Thread-Safe In-Memory Store
// ---------------------------------------------------------------------------

// MemoryStore is a concurrency-safe in-memory implementation of Store suitable
// for unit tests, local development, and race-detector verification.
type MemoryStore struct {
	mu             sync.RWMutex
	orgs           map[string]Organization
	slugIndex      map[string]string
	workspaces     map[string][]Workspace
	workspaceToOrg map[string]string
	members        map[string]map[string]Member
	invites        map[string]Invite // keyed by tokenHash
	brandKits      map[string][]BrandKit
	auditEvents    map[string][]AuditEvent
}

// NewMemoryStore creates an initialized MemoryStore.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		orgs:           make(map[string]Organization),
		slugIndex:      make(map[string]string),
		workspaces:     make(map[string][]Workspace),
		workspaceToOrg: make(map[string]string),
		members:        make(map[string]map[string]Member),
		invites:        make(map[string]Invite),
		brandKits:      make(map[string][]BrandKit),
		auditEvents:    make(map[string][]AuditEvent),
	}
}

// CreateOrg inserts an organization, default workspace, and initial owner atomically.
func (m *MemoryStore) CreateOrg(_ context.Context, org Organization, defaultWS Workspace, owner Member) (OrgMembership, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, exists := m.slugIndex[org.Slug]; exists {
		return OrgMembership{}, ErrConflict
	}

	m.orgs[org.ID] = org
	m.slugIndex[org.Slug] = org.ID
	m.workspaces[org.ID] = []Workspace{defaultWS}
	m.workspaceToOrg[defaultWS.ID] = org.ID
	m.members[org.ID] = map[string]Member{
		owner.UserID: owner,
	}

	return OrgMembership{
		Organization:       org,
		Role:               owner.Role,
		DefaultWorkspaceID: defaultWS.ID,
	}, nil
}

// ReconcileExternalOrg idempotently updates placeholder metadata ("Dante Studio" / "org-<id>")
// and ensures the owner membership exists (expanding seat_limit ONLY if needed without touching plan_tier).
func (m *MemoryStore) ReconcileExternalOrg(_ context.Context, orgID, slug, name string, owner Member, now time.Time) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgRec, ok := m.orgs[orgID]
	if !ok {
		return ErrNotFound
	}
	placeholderSlug := placeholderOrgSlug(orgID)
	changed := false
	if orgRec.Name == "Dante Studio" && name != "" && name != "Dante Studio" {
		orgRec.Name = name
		changed = true
	}
	if orgRec.Slug == placeholderSlug && slug != "" && slug != placeholderSlug {
		if existingOwner, taken := m.slugIndex[slug]; !taken || existingOwner == orgID {
			delete(m.slugIndex, orgRec.Slug)
			orgRec.Slug = slug
			m.slugIndex[slug] = orgID
			changed = true
		}
	}

	orgMembers := m.members[orgID]
	if orgMembers == nil {
		orgMembers = make(map[string]Member)
		m.members[orgID] = orgMembers
	}
	owner.OrgID = orgID
	owner.Role = auth.RoleOwner
	if existing, exists := orgMembers[owner.UserID]; !exists {
		if len(orgMembers) >= orgRec.SeatLimit {
			orgRec.SeatLimit = len(orgMembers) + 1
			changed = true
		}
		if owner.JoinedAt.IsZero() {
			owner.JoinedAt = now
		}
		orgMembers[owner.UserID] = owner
	} else if existing.Role != auth.RoleOwner {
		existing.Role = auth.RoleOwner
		orgMembers[owner.UserID] = existing
	}

	if changed {
		orgRec.UpdatedAt = now
		m.orgs[orgID] = orgRec
	}
	return nil
}

// ListOrgsForUser returns all organizations where userID is a member.
func (m *MemoryStore) ListOrgsForUser(_ context.Context, userID string) ([]OrgMembership, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	result := make([]OrgMembership, 0)
	for orgID, orgMembers := range m.members {
		member, ok := orgMembers[userID]
		if !ok {
			continue
		}
		orgRec, exists := m.orgs[orgID]
		if !exists {
			continue
		}
		var defaultWSID string
		if wss := m.workspaces[orgID]; len(wss) > 0 {
			defaultWSID = wss[0].ID
		}
		result = append(result, OrgMembership{
			Organization:       orgRec,
			Role:               member.Role,
			DefaultWorkspaceID: defaultWSID,
		})
	}
	sort.Slice(result, func(i, j int) bool {
		return result[i].Organization.CreatedAt.Before(result[j].Organization.CreatedAt)
	})
	return result, nil
}

// GetOrg returns the organization record for orgID.
func (m *MemoryStore) GetOrg(_ context.Context, orgID string) (Organization, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	orgRec, ok := m.orgs[orgID]
	if !ok {
		return Organization{}, ErrNotFound
	}
	return orgRec, nil
}

// GetOrgByWorkspaceID resolves the organization owning workspaceID.
func (m *MemoryStore) GetOrgByWorkspaceID(_ context.Context, workspaceID string) (Organization, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	orgID, ok := m.workspaceToOrg[workspaceID]
	if !ok {
		return Organization{}, ErrNotFound
	}
	orgRec, ok := m.orgs[orgID]
	if !ok {
		return Organization{}, ErrNotFound
	}
	return orgRec, nil
}

// UpdatePlan updates an organization's plan tier and seat limit.
func (m *MemoryStore) UpdatePlan(_ context.Context, orgID, planTier string, seatLimit int, updatedAt time.Time) (Organization, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgRec, ok := m.orgs[orgID]
	if !ok {
		return Organization{}, ErrNotFound
	}
	orgRec.PlanTier = planTier
	orgRec.SeatLimit = seatLimit
	orgRec.UpdatedAt = updatedAt
	m.orgs[orgID] = orgRec
	return orgRec, nil
}

// UpdateSecurityPolicy updates NDA, hosted-AI, SSO, and MFA flags for orgID.
func (m *MemoryStore) UpdateSecurityPolicy(
	_ context.Context,
	orgID string,
	enforceLocalOnlyMedia, allowHostedAI, ssoEnforced, requireMFA bool,
	updatedAt time.Time,
) (SecurityPolicy, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgRec, ok := m.orgs[orgID]
	if !ok {
		return SecurityPolicy{}, ErrNotFound
	}
	orgRec.EnforceLocalOnlyMedia = enforceLocalOnlyMedia
	orgRec.AllowHostedAI = allowHostedAI
	orgRec.SSOEnforced = ssoEnforced
	orgRec.RequireMFA = requireMFA
	orgRec.UpdatedAt = updatedAt
	m.orgs[orgID] = orgRec

	return SecurityPolicy{
		OrgID:                 orgRec.ID,
		EnforceLocalOnlyMedia: orgRec.EnforceLocalOnlyMedia,
		AllowHostedAI:         orgRec.AllowHostedAI,
		SSOEnforced:           orgRec.SSOEnforced,
		RequireMFA:            orgRec.RequireMFA,
		UpdatedAt:             orgRec.UpdatedAt,
	}, nil
}

// PatchSecurityPolicy atomically merges partial boolean updates onto orgID under the store lock.
func (m *MemoryStore) PatchSecurityPolicy(
	_ context.Context,
	orgID string,
	patch UpdateSecurityPolicyRequest,
	updatedAt time.Time,
) (SecurityPolicy, SecurityPolicy, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgRec, ok := m.orgs[orgID]
	if !ok {
		return SecurityPolicy{}, SecurityPolicy{}, ErrNotFound
	}
	prev := SecurityPolicy{
		OrgID:                 orgRec.ID,
		EnforceLocalOnlyMedia: orgRec.EnforceLocalOnlyMedia,
		AllowHostedAI:         orgRec.AllowHostedAI,
		SSOEnforced:           orgRec.SSOEnforced,
		RequireMFA:            orgRec.RequireMFA,
		UpdatedAt:             orgRec.UpdatedAt,
	}
	if patch.EnforceLocalOnlyMedia != nil {
		orgRec.EnforceLocalOnlyMedia = *patch.EnforceLocalOnlyMedia
	}
	if patch.AllowHostedAI != nil {
		orgRec.AllowHostedAI = *patch.AllowHostedAI
	}
	if patch.SSOEnforced != nil {
		orgRec.SSOEnforced = *patch.SSOEnforced
	}
	if patch.RequireMFA != nil {
		orgRec.RequireMFA = *patch.RequireMFA
	}
	orgRec.UpdatedAt = updatedAt
	m.orgs[orgID] = orgRec

	updated := SecurityPolicy{
		OrgID:                 orgRec.ID,
		EnforceLocalOnlyMedia: orgRec.EnforceLocalOnlyMedia,
		AllowHostedAI:         orgRec.AllowHostedAI,
		SSOEnforced:           orgRec.SSOEnforced,
		RequireMFA:            orgRec.RequireMFA,
		UpdatedAt:             orgRec.UpdatedAt,
	}
	return prev, updated, nil
}

// GetMember retrieves a single organization member.
func (m *MemoryStore) GetMember(_ context.Context, orgID, userID string) (Member, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	orgMembers, ok := m.members[orgID]
	if !ok {
		return Member{}, ErrNotFound
	}
	member, ok := orgMembers[userID]
	if !ok {
		return Member{}, ErrNotFound
	}
	return member, nil
}

// ListMembers returns all members in orgID ordered by join time.
func (m *MemoryStore) ListMembers(_ context.Context, orgID string) ([]Member, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	orgMembers, ok := m.members[orgID]
	if !ok {
		return nil, ErrNotFound
	}
	out := make([]Member, 0, len(orgMembers))
	for _, mem := range orgMembers {
		out = append(out, mem)
	}
	sort.Slice(out, func(i, j int) bool {
		if out[i].JoinedAt.Equal(out[j].JoinedAt) {
			return out[i].UserID < out[j].UserID
		}
		return out[i].JoinedAt.Before(out[j].JoinedAt)
	})
	return out, nil
}

// UpsertMember inserts or updates a member while enforcing seat limits and last-owner protection.
func (m *MemoryStore) UpsertMember(ctx context.Context, member Member) (Member, error) {
	return m.UpsertMemberAs(ctx, "", "", member)
}

// UpsertMemberAs atomically enforces actor-vs-target owner protection, seat limits, and last-owner
// protection while inserting or updating member under the store lock.
func (m *MemoryStore) UpsertMemberAs(_ context.Context, actorUserID string, actorRole auth.Role, member Member) (Member, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgRec, ok := m.orgs[member.OrgID]
	if !ok {
		return Member{}, ErrNotFound
	}
	orgMembers := m.members[member.OrgID]
	if orgMembers == nil {
		orgMembers = make(map[string]Member)
		m.members[member.OrgID] = orgMembers
	}

	effectiveActorRole := actorRole
	if actorUserID != "" {
		liveActor, actorOK := orgMembers[actorUserID]
		if !actorOK || !liveActor.Role.AtLeast(auth.RoleAdmin) {
			return Member{}, ErrForbidden
		}
		effectiveActorRole = liveActor.Role
	}
	if effectiveActorRole != "" && member.Role == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
		return Member{}, ErrForbidden
	}

	existing, exists := orgMembers[member.UserID]
	if !exists {
		if len(orgMembers) >= orgRec.SeatLimit {
			return Member{}, ErrSeatLimitReached
		}
	} else {
		if effectiveActorRole != "" && existing.Role == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
			return Member{}, ErrForbidden
		}
		if existing.Role == auth.RoleOwner && member.Role != auth.RoleOwner {
			if countOwners(orgMembers) <= 1 {
				return Member{}, ErrLastOwnerProtected
			}
		}
		member.JoinedAt = existing.JoinedAt
	}

	orgMembers[member.UserID] = member
	return member, nil
}

// EnsureMemberWithSeatExpansion atomically inserts or updates member for Better Auth lifecycle sync,
// expanding ONLY seat_limit by 1 if needed without ever overwriting plan_tier.
func (m *MemoryStore) EnsureMemberWithSeatExpansion(_ context.Context, orgID string, member Member, now time.Time) (Member, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgRec, ok := m.orgs[orgID]
	if !ok {
		return Member{}, ErrNotFound
	}
	orgMembers := m.members[orgID]
	if orgMembers == nil {
		orgMembers = make(map[string]Member)
		m.members[orgID] = orgMembers
	}

	member.OrgID = orgID
	if existing, exists := orgMembers[member.UserID]; exists {
		member.JoinedAt = existing.JoinedAt
		orgMembers[member.UserID] = member
		return member, nil
	}

	if len(orgMembers) >= orgRec.SeatLimit {
		orgRec.SeatLimit = len(orgMembers) + 1
		orgRec.UpdatedAt = now
		m.orgs[orgID] = orgRec
	}
	if member.JoinedAt.IsZero() {
		member.JoinedAt = now
	}
	orgMembers[member.UserID] = member
	return member, nil
}

// RemoveMember removes userID from orgID while protecting the last remaining owner.
func (m *MemoryStore) RemoveMember(ctx context.Context, orgID, userID string) error {
	_, err := m.RemoveMemberAs(ctx, "", "", orgID, userID)
	return err
}

// RemoveMemberAs atomically enforces actor-vs-target owner protection and last-owner protection
// before removing userID from orgID.
func (m *MemoryStore) RemoveMemberAs(_ context.Context, actorUserID string, actorRole auth.Role, orgID, userID string) (auth.Role, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgMembers, ok := m.members[orgID]
	if !ok {
		return "", ErrNotFound
	}
	effectiveActorRole := actorRole
	if actorUserID != "" {
		liveActor, actorOK := orgMembers[actorUserID]
		if !actorOK || !liveActor.Role.AtLeast(auth.RoleAdmin) {
			return "", ErrForbidden
		}
		effectiveActorRole = liveActor.Role
	}
	existing, ok := orgMembers[userID]
	if !ok {
		return "", ErrNotFound
	}
	if effectiveActorRole != "" && existing.Role == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
		return "", ErrForbidden
	}
	if existing.Role == auth.RoleOwner && countOwners(orgMembers) <= 1 {
		return "", ErrLastOwnerProtected
	}
	delete(orgMembers, userID)
	return existing.Role, nil
}

// SyncMemberRole updates a member's role directly from an authoritative IdP lifecycle event.
func (m *MemoryStore) SyncMemberRole(_ context.Context, orgID, userID string, role auth.Role) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	orgMembers, ok := m.members[orgID]
	if !ok {
		return ErrNotFound
	}
	existing, ok := orgMembers[userID]
	if !ok {
		return ErrNotFound
	}
	existing.Role = role
	orgMembers[userID] = existing
	return nil
}

// ForceRemoveMember removes userID from orgID idempotently in response to an authoritative IdP event.
func (m *MemoryStore) ForceRemoveMember(_ context.Context, orgID, userID string) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if orgMembers, ok := m.members[orgID]; ok {
		delete(orgMembers, userID)
	}
	return nil
}

// CreateInvite stores a hashed invitation token for an organization.
func (m *MemoryStore) CreateInvite(_ context.Context, invite Invite) (Invite, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, ok := m.orgs[invite.OrgID]; !ok {
		return Invite{}, ErrNotFound
	}
	if _, exists := m.invites[invite.TokenHash]; exists {
		return Invite{}, ErrConflict
	}
	m.invites[invite.TokenHash] = invite
	return invite, nil
}

// AcceptInviteByTokenHash atomically validates and redeems an invitation token.
func (m *MemoryStore) AcceptInviteByTokenHash(
	_ context.Context,
	tokenHash string,
	userID, email, displayName string,
	now time.Time,
) (Member, Invite, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	inv, ok := m.invites[tokenHash]
	if !ok {
		return Member{}, Invite{}, ErrNotFound
	}
	if inv.AcceptedAt != nil || inv.RevokedAt != nil || !now.Before(inv.ExpiresAt) {
		return Member{}, Invite{}, ErrInviteExpired
	}
	trimmedEmail := strings.TrimSpace(email)
	if trimmedEmail == "" || !strings.EqualFold(trimmedEmail, strings.TrimSpace(inv.Email)) {
		return Member{}, Invite{}, fmt.Errorf("%w: invite email mismatch", ErrForbidden)
	}
	orgRec, ok := m.orgs[inv.OrgID]
	if !ok {
		return Member{}, Invite{}, ErrNotFound
	}
	orgMembers := m.members[inv.OrgID]
	if orgMembers == nil {
		orgMembers = make(map[string]Member)
		m.members[inv.OrgID] = orgMembers
	}
	existing, exists := orgMembers[userID]
	if !exists {
		if len(orgMembers) >= orgRec.SeatLimit {
			return Member{}, Invite{}, ErrSeatLimitReached
		}
	} else if existing.Role == auth.RoleOwner && inv.Role != auth.RoleOwner {
		if countOwners(orgMembers) <= 1 {
			return Member{}, Invite{}, ErrLastOwnerProtected
		}
	}

	joinedAt := now
	if exists {
		joinedAt = existing.JoinedAt
	}
	member := Member{
		OrgID:       inv.OrgID,
		UserID:      userID,
		Email:       strings.ToLower(trimmedEmail),
		DisplayName: displayName,
		Role:        inv.Role,
		JoinedAt:    joinedAt,
	}
	orgMembers[userID] = member

	acceptedAt := now
	inv.AcceptedAt = &acceptedAt
	m.invites[tokenHash] = inv
	return member, inv, nil
}

// ListBrandKits returns all brand kits in orgID ordered by slot index.
func (m *MemoryStore) ListBrandKits(_ context.Context, orgID string) ([]BrandKit, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	if _, ok := m.orgs[orgID]; !ok {
		return nil, ErrNotFound
	}
	kits := m.brandKits[orgID]
	out := make([]BrandKit, len(kits))
	for i, k := range kits {
		out[i] = cloneBrandKit(k)
	}
	sort.Slice(out, func(i, j int) bool {
		return out[i].SlotIndex < out[j].SlotIndex
	})
	return out, nil
}

// CreateBrandKit inserts a brand kit in the lowest available slot 0..15.
func (m *MemoryStore) CreateBrandKit(_ context.Context, kit BrandKit) (BrandKit, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, ok := m.orgs[kit.OrgID]; !ok {
		return BrandKit{}, ErrNotFound
	}
	existing := m.brandKits[kit.OrgID]
	if len(existing) >= MaxBrandKitsPerOrg {
		return BrandKit{}, ErrBrandKitLimitReached
	}

	used := make([]bool, MaxBrandKitsPerOrg)
	for _, k := range existing {
		if k.SlotIndex >= 0 && k.SlotIndex < MaxBrandKitsPerOrg {
			used[k.SlotIndex] = true
		}
	}
	slot := -1
	for i := range MaxBrandKitsPerOrg {
		if !used[i] {
			slot = i
			break
		}
	}
	if slot < 0 {
		return BrandKit{}, ErrBrandKitLimitReached
	}

	kit.SlotIndex = slot
	stored := cloneBrandKit(kit)
	m.brandKits[kit.OrgID] = append(existing, stored)
	return cloneBrandKit(stored), nil
}

// AppendAuditEvent appends an immutable audit event for orgID.
func (m *MemoryStore) AppendAuditEvent(_ context.Context, event AuditEvent) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	if _, ok := m.orgs[event.OrgID]; !ok {
		return ErrNotFound
	}
	m.auditEvents[event.OrgID] = append(m.auditEvents[event.OrgID], cloneAuditEvent(event))
	return nil
}

// ListAuditEvents returns audit events for orgID in reverse chronological order.
func (m *MemoryStore) ListAuditEvents(_ context.Context, orgID string, limit int) ([]AuditEvent, error) {
	m.mu.RLock()
	defer m.mu.RUnlock()

	if _, ok := m.orgs[orgID]; !ok {
		return nil, ErrNotFound
	}
	events := m.auditEvents[orgID]
	n := len(events)
	if limit > 0 && limit < n {
		n = limit
	}
	out := make([]AuditEvent, 0, n)
	for i := len(events) - 1; i >= len(events)-n; i-- {
		out = append(out, cloneAuditEvent(events[i]))
	}
	return out, nil
}

func countOwners(members map[string]Member) int {
	owners := 0
	for _, m := range members {
		if m.Role == auth.RoleOwner {
			owners++
		}
	}
	return owners
}

func cloneBrandKit(k BrandKit) BrandKit {
	k.ReferenceAssets = slices.Clone(k.ReferenceAssets)
	if k.ReferenceAssets == nil {
		k.ReferenceAssets = []string{}
	}
	return k
}

func cloneAuditEvent(e AuditEvent) AuditEvent {
	if e.Metadata != nil {
		e.Metadata = maps.Clone(e.Metadata)
	} else {
		e.Metadata = map[string]any{}
	}
	return e
}

// ---------------------------------------------------------------------------
// PostgreSQL 16 Store (pgx/v5)
// ---------------------------------------------------------------------------

// PostgresStore implements Store against PostgreSQL 16 using pgx/v5 connection pooling.
type PostgresStore struct {
	pool *pgxpool.Pool
}

// NewPostgresStore creates a PostgresStore using pool.
func NewPostgresStore(pool *pgxpool.Pool) *PostgresStore {
	return &PostgresStore{pool: pool}
}

// CreateOrg creates an organization, default workspace, and owner membership in one transaction.
func (p *PostgresStore) CreateOrg(ctx context.Context, org Organization, defaultWS Workspace, owner Member) (OrgMembership, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return OrgMembership{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	if err := ensureUserTx(ctx, tx, owner.UserID, owner.Email, owner.DisplayName); err != nil {
		return OrgMembership{}, mapPGError(err)
	}

	_, err = tx.Exec(ctx, `
		INSERT INTO organizations (
			id, slug, name, plan_tier, seat_limit, billing_status, billing_cycle,
			enforce_local_only_media, allow_hosted_ai, sso_enforced, require_mfa, created_at, updated_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10, $11, $12, $13)`,
		org.ID, org.Slug, org.Name, org.PlanTier, org.SeatLimit, org.BillingStatus, org.BillingCycle,
		org.EnforceLocalOnlyMedia, org.AllowHostedAI, org.SSOEnforced, org.RequireMFA, org.CreatedAt, org.UpdatedAt,
	)
	if err != nil {
		return OrgMembership{}, mapPGError(err)
	}

	_, err = tx.Exec(ctx, `
		INSERT INTO workspaces (
			id, org_id, name, default_timebase, default_start_tc, created_at, updated_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7)`,
		defaultWS.ID, defaultWS.OrgID, defaultWS.Name, defaultWS.DefaultTimebase,
		defaultWS.DefaultStartTC, defaultWS.CreatedAt, defaultWS.UpdatedAt,
	)
	if err != nil {
		return OrgMembership{}, mapPGError(err)
	}

	_, err = tx.Exec(ctx, `
		INSERT INTO org_members (org_id, user_id, role, joined_at)
		VALUES ($1, $2, $3, $4)`,
		owner.OrgID, owner.UserID, string(owner.Role), owner.JoinedAt,
	)
	if err != nil {
		return OrgMembership{}, mapPGError(err)
	}

	if err := tx.Commit(ctx); err != nil {
		return OrgMembership{}, mapPGError(err)
	}

	return OrgMembership{
		Organization:       org,
		Role:               owner.Role,
		DefaultWorkspaceID: defaultWS.ID,
	}, nil
}

// ReconcileExternalOrg idempotently reconciles placeholder org metadata and ensures owner membership.
func (p *PostgresStore) ReconcileExternalOrg(ctx context.Context, orgID, slug, name string, owner Member, now time.Time) error {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var curSlug, curName string
	var seatLimit int
	if err := tx.QueryRow(ctx, `SELECT slug, name, seat_limit FROM organizations WHERE id = $1 FOR UPDATE`, orgID).Scan(&curSlug, &curName, &seatLimit); err != nil {
		return mapPGError(err)
	}

	placeholderSlug := placeholderOrgSlug(orgID)
	nextName := curName
	nextSlug := curSlug
	if curName == "Dante Studio" && name != "" && name != "Dante Studio" {
		nextName = name
	}
	if curSlug == placeholderSlug && slug != "" && slug != placeholderSlug {
		var taken bool
		if err := tx.QueryRow(ctx, `SELECT EXISTS(SELECT 1 FROM organizations WHERE slug = $1 AND id <> $2)`, slug, orgID).Scan(&taken); err != nil {
			return mapPGError(err)
		}
		if !taken {
			nextSlug = slug
		}
	}

	if err := ensureUserTx(ctx, tx, owner.UserID, owner.Email, owner.DisplayName); err != nil {
		return mapPGError(err)
	}

	var existingRole string
	memberErr := tx.QueryRow(ctx, `SELECT role FROM org_members WHERE org_id = $1 AND user_id = $2 FOR UPDATE`, orgID, owner.UserID).Scan(&existingRole)
	nextSeatLimit := seatLimit
	switch {
	case errors.Is(memberErr, pgx.ErrNoRows):
		var count int
		if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1`, orgID).Scan(&count); err != nil {
			return mapPGError(err)
		}
		if count >= seatLimit {
			nextSeatLimit = count + 1
		}
		joinedAt := owner.JoinedAt
		if joinedAt.IsZero() {
			joinedAt = now
		}
		if _, err := tx.Exec(ctx, `INSERT INTO org_members (org_id, user_id, role, joined_at) VALUES ($1, $2, 'owner', $3)`, orgID, owner.UserID, joinedAt); err != nil {
			return mapPGError(err)
		}
	case memberErr != nil:
		return mapPGError(memberErr)
	default:
		if auth.Role(existingRole) != auth.RoleOwner {
			if _, err := tx.Exec(ctx, `UPDATE org_members SET role = 'owner' WHERE org_id = $1 AND user_id = $2`, orgID, owner.UserID); err != nil {
				return mapPGError(err)
			}
		}
	}

	if nextName != curName || nextSlug != curSlug || nextSeatLimit != seatLimit {
		if _, err := tx.Exec(ctx, `UPDATE organizations SET name = $2, slug = $3, seat_limit = $4, updated_at = $5 WHERE id = $1`,
			orgID, nextName, nextSlug, nextSeatLimit, now.UTC(),
		); err != nil {
			return mapPGError(err)
		}
	}

	return mapPGError(tx.Commit(ctx))
}

// ListOrgsForUser lists organizations where userID is a member.
func (p *PostgresStore) ListOrgsForUser(ctx context.Context, userID string) ([]OrgMembership, error) {
	rows, err := p.pool.Query(ctx, `
		SELECT
			o.id, o.slug, o.name, o.plan_tier, o.seat_limit, o.billing_status, o.billing_cycle,
			o.enforce_local_only_media, o.allow_hosted_ai, o.sso_enforced, o.require_mfa, o.created_at, o.updated_at,
			m.role,
			COALESCE((SELECT w.id::text FROM workspaces w WHERE w.org_id = o.id ORDER BY w.created_at ASC LIMIT 1), '')
		FROM organizations o
		INNER JOIN org_members m ON m.org_id = o.id
		WHERE m.user_id = $1
		ORDER BY o.created_at ASC`, userID)
	if err != nil {
		return nil, mapPGError(err)
	}
	defer rows.Close()

	var result []OrgMembership
	for rows.Next() {
		var item OrgMembership
		var roleStr string
		if err := rows.Scan(
			&item.Organization.ID,
			&item.Organization.Slug,
			&item.Organization.Name,
			&item.Organization.PlanTier,
			&item.Organization.SeatLimit,
			&item.Organization.BillingStatus,
			&item.Organization.BillingCycle,
			&item.Organization.EnforceLocalOnlyMedia,
			&item.Organization.AllowHostedAI,
			&item.Organization.SSOEnforced,
			&item.Organization.RequireMFA,
			&item.Organization.CreatedAt,
			&item.Organization.UpdatedAt,
			&roleStr,
			&item.DefaultWorkspaceID,
		); err != nil {
			return nil, err
		}
		item.Role = auth.Role(roleStr)
		result = append(result, item)
	}
	return result, rows.Err()
}

// GetOrg retrieves an organization by ID.
func (p *PostgresStore) GetOrg(ctx context.Context, orgID string) (Organization, error) {
	var o Organization
	err := p.pool.QueryRow(ctx, `
		SELECT id, slug, name, plan_tier, seat_limit, billing_status, billing_cycle,
		       enforce_local_only_media, allow_hosted_ai, sso_enforced, require_mfa, created_at, updated_at
		FROM organizations
		WHERE id = $1`, orgID).Scan(
		&o.ID, &o.Slug, &o.Name, &o.PlanTier, &o.SeatLimit, &o.BillingStatus, &o.BillingCycle,
		&o.EnforceLocalOnlyMedia, &o.AllowHostedAI, &o.SSOEnforced, &o.RequireMFA, &o.CreatedAt, &o.UpdatedAt,
	)
	if err != nil {
		return Organization{}, mapPGError(err)
	}
	return o, nil
}

// GetOrgByWorkspaceID resolves the organization owning workspaceID.
func (p *PostgresStore) GetOrgByWorkspaceID(ctx context.Context, workspaceID string) (Organization, error) {
	var o Organization
	err := p.pool.QueryRow(ctx, `
		SELECT o.id, o.slug, o.name, o.plan_tier, o.seat_limit, o.billing_status, o.billing_cycle,
		       o.enforce_local_only_media, o.allow_hosted_ai, o.sso_enforced, o.require_mfa, o.created_at, o.updated_at
		FROM organizations o
		INNER JOIN workspaces w ON w.org_id = o.id
		WHERE w.id = $1`, workspaceID).Scan(
		&o.ID, &o.Slug, &o.Name, &o.PlanTier, &o.SeatLimit, &o.BillingStatus, &o.BillingCycle,
		&o.EnforceLocalOnlyMedia, &o.AllowHostedAI, &o.SSOEnforced, &o.RequireMFA, &o.CreatedAt, &o.UpdatedAt,
	)
	if err != nil {
		return Organization{}, mapPGError(err)
	}
	return o, nil
}

// UpdatePlan updates an organization's plan_tier and seat_limit.
func (p *PostgresStore) UpdatePlan(ctx context.Context, orgID, planTier string, seatLimit int, updatedAt time.Time) (Organization, error) {
	var o Organization
	err := p.pool.QueryRow(ctx, `
		UPDATE organizations
		SET plan_tier = $2,
		    seat_limit = $3,
		    updated_at = $4
		WHERE id = $1
		RETURNING id, slug, name, plan_tier, seat_limit, billing_status, billing_cycle,
		          enforce_local_only_media, allow_hosted_ai, sso_enforced, require_mfa, created_at, updated_at`,
		orgID, planTier, seatLimit, updatedAt,
	).Scan(
		&o.ID, &o.Slug, &o.Name, &o.PlanTier, &o.SeatLimit, &o.BillingStatus, &o.BillingCycle,
		&o.EnforceLocalOnlyMedia, &o.AllowHostedAI, &o.SSOEnforced, &o.RequireMFA, &o.CreatedAt, &o.UpdatedAt,
	)
	if err != nil {
		return Organization{}, mapPGError(err)
	}
	return o, nil
}

// UpdateSecurityPolicy updates Enterprise NDA, hosted-AI, SSO, and MFA flags on organizations.
func (p *PostgresStore) UpdateSecurityPolicy(
	ctx context.Context,
	orgID string,
	enforceLocalOnlyMedia, allowHostedAI, ssoEnforced, requireMFA bool,
	updatedAt time.Time,
) (SecurityPolicy, error) {
	var pol SecurityPolicy
	err := p.pool.QueryRow(ctx, `
		UPDATE organizations
		SET enforce_local_only_media = $2,
		    allow_hosted_ai = $3,
		    sso_enforced = $4,
		    require_mfa = $5,
		    updated_at = $6
		WHERE id = $1
		RETURNING id, enforce_local_only_media, allow_hosted_ai, sso_enforced, require_mfa, updated_at`,
		orgID, enforceLocalOnlyMedia, allowHostedAI, ssoEnforced, requireMFA, updatedAt,
	).Scan(&pol.OrgID, &pol.EnforceLocalOnlyMedia, &pol.AllowHostedAI, &pol.SSOEnforced, &pol.RequireMFA, &pol.UpdatedAt)
	if err != nil {
		return SecurityPolicy{}, mapPGError(err)
	}
	return pol, nil
}

// PatchSecurityPolicy atomically merges partial boolean security policy flags inside a FOR UPDATE tx.
func (p *PostgresStore) PatchSecurityPolicy(
	ctx context.Context,
	orgID string,
	patch UpdateSecurityPolicyRequest,
	updatedAt time.Time,
) (SecurityPolicy, SecurityPolicy, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return SecurityPolicy{}, SecurityPolicy{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var prev SecurityPolicy
	err = tx.QueryRow(ctx, `
		SELECT id, enforce_local_only_media, allow_hosted_ai, sso_enforced, require_mfa, updated_at
		FROM organizations
		WHERE id = $1
		FOR UPDATE`, orgID).Scan(
		&prev.OrgID, &prev.EnforceLocalOnlyMedia, &prev.AllowHostedAI,
		&prev.SSOEnforced, &prev.RequireMFA, &prev.UpdatedAt,
	)
	if err != nil {
		return SecurityPolicy{}, SecurityPolicy{}, mapPGError(err)
	}

	nextLocal := prev.EnforceLocalOnlyMedia
	if patch.EnforceLocalOnlyMedia != nil {
		nextLocal = *patch.EnforceLocalOnlyMedia
	}
	nextAI := prev.AllowHostedAI
	if patch.AllowHostedAI != nil {
		nextAI = *patch.AllowHostedAI
	}
	nextSSO := prev.SSOEnforced
	if patch.SSOEnforced != nil {
		nextSSO = *patch.SSOEnforced
	}
	nextMFA := prev.RequireMFA
	if patch.RequireMFA != nil {
		nextMFA = *patch.RequireMFA
	}

	var updated SecurityPolicy
	err = tx.QueryRow(ctx, `
		UPDATE organizations
		SET enforce_local_only_media = $2,
		    allow_hosted_ai = $3,
		    sso_enforced = $4,
		    require_mfa = $5,
		    updated_at = $6
		WHERE id = $1
		RETURNING id, enforce_local_only_media, allow_hosted_ai, sso_enforced, require_mfa, updated_at`,
		orgID, nextLocal, nextAI, nextSSO, nextMFA, updatedAt,
	).Scan(&updated.OrgID, &updated.EnforceLocalOnlyMedia, &updated.AllowHostedAI, &updated.SSOEnforced, &updated.RequireMFA, &updated.UpdatedAt)
	if err != nil {
		return SecurityPolicy{}, SecurityPolicy{}, mapPGError(err)
	}
	if err := tx.Commit(ctx); err != nil {
		return SecurityPolicy{}, SecurityPolicy{}, mapPGError(err)
	}
	return prev, updated, nil
}

// GetMember returns a single member record for (orgID, userID).
func (p *PostgresStore) GetMember(ctx context.Context, orgID, userID string) (Member, error) {
	var m Member
	var roleStr string
	err := p.pool.QueryRow(ctx, `
		SELECT m.org_id, m.user_id, u.email, u.display_name, m.role, m.joined_at
		FROM org_members m
		INNER JOIN users u ON u.id = m.user_id
		WHERE m.org_id = $1 AND m.user_id = $2`, orgID, userID).Scan(
		&m.OrgID, &m.UserID, &m.Email, &m.DisplayName, &roleStr, &m.JoinedAt,
	)
	if err != nil {
		return Member{}, mapPGError(err)
	}
	m.Role = auth.Role(roleStr)
	return m, nil
}

// ListMembers lists all members in orgID ordered by join time.
func (p *PostgresStore) ListMembers(ctx context.Context, orgID string) ([]Member, error) {
	rows, err := p.pool.Query(ctx, `
		SELECT m.org_id, m.user_id, u.email, u.display_name, m.role, m.joined_at
		FROM org_members m
		INNER JOIN users u ON u.id = m.user_id
		WHERE m.org_id = $1
		ORDER BY m.joined_at ASC, m.user_id ASC`, orgID)
	if err != nil {
		return nil, mapPGError(err)
	}
	defer rows.Close()

	var members []Member
	for rows.Next() {
		var m Member
		var roleStr string
		if err := rows.Scan(&m.OrgID, &m.UserID, &m.Email, &m.DisplayName, &roleStr, &m.JoinedAt); err != nil {
			return nil, err
		}
		m.Role = auth.Role(roleStr)
		members = append(members, m)
	}
	return members, rows.Err()
}

// UpsertMember inserts or updates an organization member while enforcing seat_limit and last-owner protection.
func (p *PostgresStore) UpsertMember(ctx context.Context, member Member) (Member, error) {
	return p.UpsertMemberAs(ctx, "", "", member)
}

// UpsertMemberAs atomically enforces actor-vs-target owner protection, seat_limit, and last-owner protection.
func (p *PostgresStore) UpsertMemberAs(ctx context.Context, actorUserID string, actorRole auth.Role, member Member) (Member, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return Member{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var seatLimit int
	if err := tx.QueryRow(ctx, `SELECT seat_limit FROM organizations WHERE id = $1 FOR UPDATE`, member.OrgID).Scan(&seatLimit); err != nil {
		return Member{}, mapPGError(err)
	}

	effectiveActorRole := actorRole
	if actorUserID != "" {
		var liveActorRole string
		if err := tx.QueryRow(ctx, `SELECT role FROM org_members WHERE org_id = $1 AND user_id = $2`, member.OrgID, actorUserID).Scan(&liveActorRole); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return Member{}, ErrForbidden
			}
			return Member{}, mapPGError(err)
		}
		effectiveActorRole = auth.Role(liveActorRole)
		if !effectiveActorRole.AtLeast(auth.RoleAdmin) {
			return Member{}, ErrForbidden
		}
	}
	if effectiveActorRole != "" && member.Role == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
		return Member{}, ErrForbidden
	}

	if err := ensureUserTx(ctx, tx, member.UserID, member.Email, member.DisplayName); err != nil {
		return Member{}, mapPGError(err)
	}

	var existingRole string
	var existingJoinedAt time.Time
	err = tx.QueryRow(ctx, `
		SELECT role, joined_at FROM org_members WHERE org_id = $1 AND user_id = $2 FOR UPDATE`,
		member.OrgID, member.UserID,
	).Scan(&existingRole, &existingJoinedAt)

	switch {
	case errors.Is(err, pgx.ErrNoRows):
		var count int
		if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1`, member.OrgID).Scan(&count); err != nil {
			return Member{}, mapPGError(err)
		}
		if count >= seatLimit {
			return Member{}, ErrSeatLimitReached
		}
		if _, err := tx.Exec(ctx, `
			INSERT INTO org_members (org_id, user_id, role, joined_at)
			VALUES ($1, $2, $3, $4)`,
			member.OrgID, member.UserID, string(member.Role), member.JoinedAt,
		); err != nil {
			return Member{}, mapPGError(err)
		}
	case err != nil:
		return Member{}, mapPGError(err)
	default:
		if effectiveActorRole != "" && auth.Role(existingRole) == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
			return Member{}, ErrForbidden
		}
		if auth.Role(existingRole) == auth.RoleOwner && member.Role != auth.RoleOwner {
			var ownerCount int
			if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1 AND role = 'owner'`, member.OrgID).Scan(&ownerCount); err != nil {
				return Member{}, mapPGError(err)
			}
			if ownerCount <= 1 {
				return Member{}, ErrLastOwnerProtected
			}
		}
		if _, err := tx.Exec(ctx, `
			UPDATE org_members SET role = $3 WHERE org_id = $1 AND user_id = $2`,
			member.OrgID, member.UserID, string(member.Role),
		); err != nil {
			return Member{}, mapPGError(err)
		}
		member.JoinedAt = existingJoinedAt
	}

	if err := tx.Commit(ctx); err != nil {
		return Member{}, mapPGError(err)
	}
	return member, nil
}

// EnsureMemberWithSeatExpansion atomically inserts or updates a Better Auth-synced member,
// expanding ONLY seat_limit by 1 if needed without ever overwriting plan_tier.
func (p *PostgresStore) EnsureMemberWithSeatExpansion(ctx context.Context, orgID string, member Member, now time.Time) (Member, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return Member{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var seatLimit int
	if err := tx.QueryRow(ctx, `SELECT seat_limit FROM organizations WHERE id = $1 FOR UPDATE`, orgID).Scan(&seatLimit); err != nil {
		return Member{}, mapPGError(err)
	}

	if err := ensureUserTx(ctx, tx, member.UserID, member.Email, member.DisplayName); err != nil {
		return Member{}, mapPGError(err)
	}

	member.OrgID = orgID
	var existingJoinedAt time.Time
	err = tx.QueryRow(ctx, `SELECT joined_at FROM org_members WHERE org_id = $1 AND user_id = $2 FOR UPDATE`, orgID, member.UserID).Scan(&existingJoinedAt)
	switch {
	case errors.Is(err, pgx.ErrNoRows):
		var count int
		if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1`, orgID).Scan(&count); err != nil {
			return Member{}, mapPGError(err)
		}
		if count >= seatLimit {
			if _, err := tx.Exec(ctx, `UPDATE organizations SET seat_limit = $2, updated_at = $3 WHERE id = $1`, orgID, count+1, now.UTC()); err != nil {
				return Member{}, mapPGError(err)
			}
		}
		if member.JoinedAt.IsZero() {
			member.JoinedAt = now
		}
		if _, err := tx.Exec(ctx, `INSERT INTO org_members (org_id, user_id, role, joined_at) VALUES ($1, $2, $3, $4)`,
			orgID, member.UserID, string(member.Role), member.JoinedAt,
		); err != nil {
			return Member{}, mapPGError(err)
		}
	case err != nil:
		return Member{}, mapPGError(err)
	default:
		if _, err := tx.Exec(ctx, `UPDATE org_members SET role = $3 WHERE org_id = $1 AND user_id = $2`, orgID, member.UserID, string(member.Role)); err != nil {
			return Member{}, mapPGError(err)
		}
		member.JoinedAt = existingJoinedAt
	}

	if err := tx.Commit(ctx); err != nil {
		return Member{}, mapPGError(err)
	}
	return member, nil
}

// RemoveMember removes a member while protecting the last owner atomically.
func (p *PostgresStore) RemoveMember(ctx context.Context, orgID, userID string) error {
	_, err := p.RemoveMemberAs(ctx, "", "", orgID, userID)
	return err
}

// RemoveMemberAs atomically enforces actor-vs-target owner protection and last-owner protection.
func (p *PostgresStore) RemoveMemberAs(ctx context.Context, actorUserID string, actorRole auth.Role, orgID, userID string) (auth.Role, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return "", err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Serialize concurrent owner removals/demotions on the organization row.
	var lockedOrgID string
	if err := tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1 FOR UPDATE`, orgID).Scan(&lockedOrgID); err != nil {
		return "", mapPGError(err)
	}

	effectiveActorRole := actorRole
	if actorUserID != "" {
		var liveActorRole string
		if err := tx.QueryRow(ctx, `SELECT role FROM org_members WHERE org_id = $1 AND user_id = $2`, orgID, actorUserID).Scan(&liveActorRole); err != nil {
			if errors.Is(err, pgx.ErrNoRows) {
				return "", ErrForbidden
			}
			return "", mapPGError(err)
		}
		effectiveActorRole = auth.Role(liveActorRole)
		if !effectiveActorRole.AtLeast(auth.RoleAdmin) {
			return "", ErrForbidden
		}
	}

	var roleStr string
	if err := tx.QueryRow(ctx, `
		SELECT role FROM org_members WHERE org_id = $1 AND user_id = $2 FOR UPDATE`,
		orgID, userID,
	).Scan(&roleStr); err != nil {
		return "", mapPGError(err)
	}

	targetRole := auth.Role(roleStr)
	if effectiveActorRole != "" && targetRole == auth.RoleOwner && effectiveActorRole != auth.RoleOwner {
		return "", ErrForbidden
	}

	if targetRole == auth.RoleOwner {
		var ownerCount int
		if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1 AND role = 'owner'`, orgID).Scan(&ownerCount); err != nil {
			return "", mapPGError(err)
		}
		if ownerCount <= 1 {
			return "", ErrLastOwnerProtected
		}
	}

	if _, err := tx.Exec(ctx, `DELETE FROM org_members WHERE org_id = $1 AND user_id = $2`, orgID, userID); err != nil {
		return "", mapPGError(err)
	}
	if err := tx.Commit(ctx); err != nil {
		return "", mapPGError(err)
	}
	return targetRole, nil
}

// SyncMemberRole updates a member's role directly from an authoritative IdP lifecycle event.
func (p *PostgresStore) SyncMemberRole(ctx context.Context, orgID, userID string, role auth.Role) error {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var lockedOrgID string
	if err := tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1 FOR UPDATE`, orgID).Scan(&lockedOrgID); err != nil {
		return mapPGError(err)
	}
	tag, err := tx.Exec(ctx, `UPDATE org_members SET role = $3 WHERE org_id = $1 AND user_id = $2`, orgID, userID, string(role))
	if err != nil {
		return mapPGError(err)
	}
	if tag.RowsAffected() == 0 {
		return ErrNotFound
	}
	return mapPGError(tx.Commit(ctx))
}

// ForceRemoveMember removes userID from orgID idempotently in response to an authoritative IdP event.
func (p *PostgresStore) ForceRemoveMember(ctx context.Context, orgID, userID string) error {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var lockedOrgID string
	if err := tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1 FOR UPDATE`, orgID).Scan(&lockedOrgID); err != nil {
		if errors.Is(err, pgx.ErrNoRows) {
			return nil
		}
		return mapPGError(err)
	}
	if _, err := tx.Exec(ctx, `DELETE FROM org_members WHERE org_id = $1 AND user_id = $2`, orgID, userID); err != nil {
		return mapPGError(err)
	}
	return mapPGError(tx.Commit(ctx))
}

// CreateInvite persists a new invitation row.
func (p *PostgresStore) CreateInvite(ctx context.Context, invite Invite) (Invite, error) {
	_, err := p.pool.Exec(ctx, `
		INSERT INTO org_invites (id, org_id, email, role, token_hash, invited_by, expires_at, created_at)
		VALUES ($1, $2, $3, $4, $5, $6, $7, $8)`,
		invite.ID, invite.OrgID, invite.Email, string(invite.Role), invite.TokenHash,
		nullableUUID(invite.InvitedBy), invite.ExpiresAt, invite.CreatedAt,
	)
	if err != nil {
		return Invite{}, mapPGError(err)
	}
	return invite, nil
}

// AcceptInviteByTokenHash validates and redeems an invite inside a transaction.
func (p *PostgresStore) AcceptInviteByTokenHash(
	ctx context.Context,
	tokenHash string,
	userID, email, displayName string,
	now time.Time,
) (Member, Invite, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return Member{}, Invite{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	var inv Invite
	var roleStr string
	var invitedBy *string
	err = tx.QueryRow(ctx, `
		SELECT id, org_id, email, role, token_hash, invited_by, expires_at, accepted_at, revoked_at, created_at
		FROM org_invites
		WHERE token_hash = $1
		FOR UPDATE`, tokenHash).Scan(
		&inv.ID, &inv.OrgID, &inv.Email, &roleStr, &inv.TokenHash, &invitedBy,
		&inv.ExpiresAt, &inv.AcceptedAt, &inv.RevokedAt, &inv.CreatedAt,
	)
	if err != nil {
		return Member{}, Invite{}, mapPGError(err)
	}
	inv.Role = auth.Role(roleStr)
	if invitedBy != nil {
		inv.InvitedBy = *invitedBy
	}
	if inv.AcceptedAt != nil || inv.RevokedAt != nil || !now.Before(inv.ExpiresAt) {
		return Member{}, Invite{}, ErrInviteExpired
	}
	trimmedEmail := strings.TrimSpace(email)
	if trimmedEmail == "" || !strings.EqualFold(trimmedEmail, strings.TrimSpace(inv.Email)) {
		return Member{}, Invite{}, fmt.Errorf("%w: invite email mismatch", ErrForbidden)
	}

	var seatLimit int
	if err := tx.QueryRow(ctx, `SELECT seat_limit FROM organizations WHERE id = $1 FOR UPDATE`, inv.OrgID).Scan(&seatLimit); err != nil {
		return Member{}, Invite{}, mapPGError(err)
	}

	var existingRole string
	var existingJoinedAt time.Time
	memberErr := tx.QueryRow(ctx, `
		SELECT role, joined_at FROM org_members WHERE org_id = $1 AND user_id = $2 FOR UPDATE`,
		inv.OrgID, userID,
	).Scan(&existingRole, &existingJoinedAt)

	joinedAt := now
	switch {
	case errors.Is(memberErr, pgx.ErrNoRows):
		var count int
		if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1`, inv.OrgID).Scan(&count); err != nil {
			return Member{}, Invite{}, mapPGError(err)
		}
		if count >= seatLimit {
			return Member{}, Invite{}, ErrSeatLimitReached
		}
	case memberErr != nil:
		return Member{}, Invite{}, mapPGError(memberErr)
	default:
		if auth.Role(existingRole) == auth.RoleOwner && inv.Role != auth.RoleOwner {
			var ownerCount int
			if err := tx.QueryRow(ctx, `SELECT COUNT(*) FROM org_members WHERE org_id = $1 AND role = 'owner'`, inv.OrgID).Scan(&ownerCount); err != nil {
				return Member{}, Invite{}, mapPGError(err)
			}
			if ownerCount <= 1 {
				return Member{}, Invite{}, ErrLastOwnerProtected
			}
		}
		joinedAt = existingJoinedAt
	}

	resolvedEmail := strings.ToLower(trimmedEmail)
	if err := ensureUserTx(ctx, tx, userID, resolvedEmail, displayName); err != nil {
		return Member{}, Invite{}, mapPGError(err)
	}

	_, err = tx.Exec(ctx, `
		INSERT INTO org_members (org_id, user_id, role, joined_at)
		VALUES ($1, $2, $3, $4)
		ON CONFLICT (org_id, user_id) DO UPDATE SET role = EXCLUDED.role`,
		inv.OrgID, userID, string(inv.Role), joinedAt,
	)
	if err != nil {
		return Member{}, Invite{}, mapPGError(err)
	}

	if _, err := tx.Exec(ctx, `UPDATE org_invites SET accepted_at = $2 WHERE id = $1`, inv.ID, now); err != nil {
		return Member{}, Invite{}, mapPGError(err)
	}

	if err := tx.Commit(ctx); err != nil {
		return Member{}, Invite{}, mapPGError(err)
	}

	acceptedAt := now
	inv.AcceptedAt = &acceptedAt
	return Member{
		OrgID:       inv.OrgID,
		UserID:      userID,
		Email:       resolvedEmail,
		DisplayName: displayName,
		Role:        inv.Role,
		JoinedAt:    joinedAt,
	}, inv, nil
}

// ListBrandKits lists all brand kits for orgID ordered by slot index.
func (p *PostgresStore) ListBrandKits(ctx context.Context, orgID string) ([]BrandKit, error) {
	rows, err := p.pool.Query(ctx, `
		SELECT id, org_id, slot_index, name, channel_handle, primary_color_hex, accent_color_hex,
		       font_family, voice_notes, reference_assets_json, created_at, updated_at
		FROM brand_kits
		WHERE org_id = $1
		ORDER BY slot_index ASC`, orgID)
	if err != nil {
		return nil, mapPGError(err)
	}
	defer rows.Close()

	var kits []BrandKit
	for rows.Next() {
		var k BrandKit
		var assetsRaw []byte
		if err := rows.Scan(
			&k.ID, &k.OrgID, &k.SlotIndex, &k.Name, &k.ChannelHandle,
			&k.PrimaryColorHex, &k.AccentColorHex, &k.FontFamily, &k.VoiceNotes,
			&assetsRaw, &k.CreatedAt, &k.UpdatedAt,
		); err != nil {
			return nil, err
		}
		if len(assetsRaw) > 0 {
			_ = json.Unmarshal(assetsRaw, &k.ReferenceAssets)
		}
		if k.ReferenceAssets == nil {
			k.ReferenceAssets = []string{}
		}
		kits = append(kits, k)
	}
	return kits, rows.Err()
}

// CreateBrandKit atomically claims the lowest free slot (0..15) for orgID.
func (p *PostgresStore) CreateBrandKit(ctx context.Context, kit BrandKit) (BrandKit, error) {
	tx, err := p.pool.Begin(ctx)
	if err != nil {
		return BrandKit{}, err
	}
	defer func() { _ = tx.Rollback(ctx) }()

	// Serialize concurrent brand kit slot allocations per org.
	var lockedID string
	if err := tx.QueryRow(ctx, `SELECT id FROM organizations WHERE id = $1 FOR UPDATE`, kit.OrgID).Scan(&lockedID); err != nil {
		return BrandKit{}, mapPGError(err)
	}

	rows, err := tx.Query(ctx, `SELECT slot_index FROM brand_kits WHERE org_id = $1`, kit.OrgID)
	if err != nil {
		return BrandKit{}, mapPGError(err)
	}
	used := make([]bool, MaxBrandKitsPerOrg)
	for rows.Next() {
		var idx int
		if err := rows.Scan(&idx); err != nil {
			rows.Close()
			return BrandKit{}, err
		}
		if idx >= 0 && idx < MaxBrandKitsPerOrg {
			used[idx] = true
		}
	}
	rows.Close()
	if err := rows.Err(); err != nil {
		return BrandKit{}, err
	}

	slot := -1
	for i := range MaxBrandKitsPerOrg {
		if !used[i] {
			slot = i
			break
		}
	}
	if slot < 0 {
		return BrandKit{}, ErrBrandKitLimitReached
	}

	assetsJSON, err := json.Marshal(kit.ReferenceAssets)
	if err != nil {
		return BrandKit{}, err
	}

	kit.SlotIndex = slot
	_, err = tx.Exec(ctx, `
		INSERT INTO brand_kits (
			id, org_id, slot_index, name, channel_handle, primary_color_hex, accent_color_hex,
			font_family, voice_notes, reference_assets_json, created_at, updated_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7, $8, $9, $10::jsonb, $11, $12)`,
		kit.ID, kit.OrgID, kit.SlotIndex, kit.Name, kit.ChannelHandle,
		kit.PrimaryColorHex, kit.AccentColorHex, kit.FontFamily, kit.VoiceNotes,
		string(assetsJSON), kit.CreatedAt, kit.UpdatedAt,
	)
	if err != nil {
		return BrandKit{}, mapPGError(err)
	}

	if err := tx.Commit(ctx); err != nil {
		return BrandKit{}, mapPGError(err)
	}
	return cloneBrandKit(kit), nil
}

// AppendAuditEvent appends an immutable compliance event to org_audit_events.
func (p *PostgresStore) AppendAuditEvent(ctx context.Context, event AuditEvent) error {
	metaJSON, err := json.Marshal(event.Metadata)
	if err != nil {
		return err
	}
	_, err = p.pool.Exec(ctx, `
		INSERT INTO org_audit_events (
			id, org_id, actor_user_id, action, target_type, target_id, metadata_json, ip_hash, created_at
		) VALUES ($1, $2, $3, $4, $5, $6, $7::jsonb, $8, $9)`,
		event.ID, event.OrgID, nullableUUID(event.ActorUserID), event.Action,
		event.TargetType, event.TargetID, string(metaJSON), event.IPHash, event.CreatedAt,
	)
	return mapPGError(err)
}

// ListAuditEvents returns append-only audit events for orgID newest-first.
func (p *PostgresStore) ListAuditEvents(ctx context.Context, orgID string, limit int) ([]AuditEvent, error) {
	rows, err := p.pool.Query(ctx, `
		SELECT id, org_id, COALESCE(actor_user_id::text, ''), action, target_type, target_id,
		       metadata_json, ip_hash, created_at
		FROM org_audit_events
		WHERE org_id = $1
		ORDER BY created_at DESC
		LIMIT $2`, orgID, limit)
	if err != nil {
		return nil, mapPGError(err)
	}
	defer rows.Close()

	var events []AuditEvent
	for rows.Next() {
		var e AuditEvent
		var metaRaw []byte
		if err := rows.Scan(
			&e.ID, &e.OrgID, &e.ActorUserID, &e.Action, &e.TargetType,
			&e.TargetID, &metaRaw, &e.IPHash, &e.CreatedAt,
		); err != nil {
			return nil, err
		}
		if len(metaRaw) > 0 {
			_ = json.Unmarshal(metaRaw, &e.Metadata)
		}
		if e.Metadata == nil {
			e.Metadata = map[string]any{}
		}
		events = append(events, e)
	}
	return events, rows.Err()
}

func ensureUserTx(ctx context.Context, tx pgx.Tx, userID, email, displayName string) error {
	_, err := tx.Exec(ctx, `
		INSERT INTO users (id, email, display_name)
		VALUES ($1, $2, $3)
		ON CONFLICT (id) DO NOTHING`,
		userID, email, displayName,
	)
	return err
}

func nullableUUID(id string) any {
	if strings.TrimSpace(id) == "" {
		return nil
	}
	return id
}

func mapPGError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, pgx.ErrNoRows) {
		return ErrNotFound
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		switch pgErr.Code {
		case "23505": // unique_violation
			return ErrConflict
		case "23503": // foreign_key_violation
			return ErrNotFound
		case "23514": // check_violation
			return ErrInvalidInput
		}
	}
	return err
}

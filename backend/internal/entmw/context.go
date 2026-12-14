// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

// Package entmw provides the production Ent middleware stack (13 mutation hooks,
// 6 query interceptors), SQLite/Postgres drivers, ACID transaction helpers,
// HTTP principal propagation, and Ent-backed domain stores for Dante Cloud.
package entmw

import (
	"context"
	"errors"
	"strings"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
)

// Principal carries the authenticated caller identity and request metadata
// required by Ent tenant isolation, RBAC, and automatic audit trail middleware.
type Principal struct {
	UserID      string
	Email       string
	OrgID       string
	TeamID      string
	WorkspaceID string
	Role        auth.Role
	RequestID   string
	IPHash      string
}

// Sentinel errors enforced by Ent middleware hooks and interceptors.
var (
	ErrTenantRequired        = errors.New("entmw: tenant principal with org_id is required")
	ErrCrossTenantDenied     = errors.New("entmw: cross-tenant access denied")
	ErrRBACDenied            = errors.New("entmw: insufficient role permissions")
	ErrSecretFirewallBlocked = errors.New("entmw: secret material blocked by INV-17 firewall")
	ErrNDALocalOnlyBlocked   = errors.New("entmw: blocked by enterprise NDA enforce_local_only_media policy")
	ErrAuditImmutable        = errors.New("entmw: org_audit_events is append-only and immutable")
	ErrApprovalLocked        = errors.New("entmw: approval review is revision-locked")
	ErrInvalidMutation       = errors.New("entmw: invalid mutation payload")
)

type (
	principalCtxKey             struct{}
	requestIDCtxKey             struct{}
	skipTenantIsolationCtxKey   struct{}
	skipSoftDeleteCtxKey        struct{}
	skipAuditLogCtxKey          struct{}
	skipRBACCtxKey              struct{}
	skipQueryLimitCtxKey        struct{}
	allowBillingPlanMutationKey struct{}
)

// WithPrincipal attaches p to ctx.
func WithPrincipal(ctx context.Context, p Principal) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	if strings.TrimSpace(p.IPHash) != "" {
		ctx = auth.WithClientIPHash(ctx, strings.TrimSpace(p.IPHash))
	}
	return context.WithValue(ctx, principalCtxKey{}, p)
}

// PrincipalFromContext retrieves the Principal from ctx, if present.
func PrincipalFromContext(ctx context.Context) (Principal, bool) {
	if ctx == nil {
		return Principal{}, false
	}
	p, ok := ctx.Value(principalCtxKey{}).(Principal)
	return p, ok
}

// WithRequestID attaches an HTTP/RPC request correlation ID to ctx.
func WithRequestID(ctx context.Context, id string) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, requestIDCtxKey{}, id)
}

// RequestIDFromContext returns the request correlation ID from ctx, falling back
// to Principal.RequestID if set.
func RequestIDFromContext(ctx context.Context) string {
	if ctx == nil {
		return ""
	}
	if id, ok := ctx.Value(requestIDCtxKey{}).(string); ok && id != "" {
		return id
	}
	if p, ok := PrincipalFromContext(ctx); ok {
		return p.RequestID
	}
	return ""
}

// SkipTenantIsolation marks ctx as bypassing tenant isolation for internal system
// workers, migrations, or cross-tenant administrative lookups.
func SkipTenantIsolation(ctx context.Context) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, skipTenantIsolationCtxKey{}, true)
}

// IsTenantIsolationSkipped reports whether tenant isolation is explicitly bypassed on ctx.
func IsTenantIsolationSkipped(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(skipTenantIsolationCtxKey{}).(bool)
	return v
}

// SkipSoftDelete marks ctx so soft-deleted rows are visible to queries and deletes
// perform hard deletes rather than setting deleted_at.
func SkipSoftDelete(ctx context.Context) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, skipSoftDeleteCtxKey{}, true)
}

// IsSoftDeleteSkipped reports whether soft-delete filtering/interception is bypassed on ctx.
func IsSoftDeleteSkipped(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(skipSoftDeleteCtxKey{}).(bool)
	return v
}

// SkipAuditLog marks ctx to suppress automatic OrgAuditEvent generation (e.g. when
// a domain service already emits a richer domain audit event).
func SkipAuditLog(ctx context.Context) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, skipAuditLogCtxKey{}, true)
}

// IsAuditLogSkipped reports whether automatic audit logging is suppressed on ctx.
func IsAuditLogSkipped(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(skipAuditLogCtxKey{}).(bool)
	return v
}

// SkipRBAC marks ctx as bypassing the Ent RBAC policy hook (e.g. capability-token
// client approval paths or internal system workers).
func SkipRBAC(ctx context.Context) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, skipRBACCtxKey{}, true)
}

// IsRBACSkipped reports whether RBAC enforcement is explicitly bypassed on ctx.
func IsRBACSkipped(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(skipRBACCtxKey{}).(bool)
	return v
}

// AllowBillingPlanMutation marks ctx as authorized for verified server-side billing
// mutations (Stripe/StoreKit 2 webhooks) on Organization plans, BillingAccount, and BillingCharge.
func AllowBillingPlanMutation(ctx context.Context) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, allowBillingPlanMutationKey{}, true)
}

// IsBillingPlanMutationAllowed reports whether verified billing mutations are allowed on ctx.
func IsBillingPlanMutationAllowed(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(allowBillingPlanMutationKey{}).(bool)
	return v
}

// SkipQueryLimit marks ctx as bypassing QueryLimitGuardInterceptor for internal store
// and hook lookups that must inspect complete result sets without silent truncation.
func SkipQueryLimit(ctx context.Context) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, skipQueryLimitCtxKey{}, true)
}

// IsQueryLimitSkipped reports whether QueryLimitGuardInterceptor is bypassed on ctx.
func IsQueryLimitSkipped(ctx context.Context) bool {
	if ctx == nil {
		return false
	}
	v, _ := ctx.Value(skipQueryLimitCtxKey{}).(bool)
	return v
}

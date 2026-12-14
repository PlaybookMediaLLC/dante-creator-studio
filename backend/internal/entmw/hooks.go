// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"entgo.io/ent/dialect/sql"
	"github.com/prometheus/client_golang/prometheus"
	"go.uber.org/zap"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/approvalreview"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/brandkit"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orginvite"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/orgmember"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/predicate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/syncrecord"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/workspace"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	defaultSlowQueryThreshold = 250 * time.Millisecond
	maxClockSkewFuture        = 5 * time.Minute
	maxBrandKitSlotIndex      = 15
	personalWorkspacePrefix   = "personal:"
)

var (
	tenantScopedEntities = map[string]struct{}{
		ent.TypeOrgMember:      {},
		ent.TypeOrgInvite:      {},
		ent.TypeWorkspace:      {},
		ent.TypeBrandKit:       {},
		ent.TypeOrgAuditEvent:  {},
		ent.TypeBillingAccount: {},
		ent.TypeBillingCharge:  {},
		ent.TypeAIUsageLedger:  {},
		ent.TypeSyncRecord:     {},
		ent.TypeApprovalReview: {},
		ent.TypeReviewComment:  {},
		ent.TypeHandoffPack:    {},
	}

	// personalWorkspaceEntities enumerates the ONLY Ent entity types that a solo creator
	// (OrgID == "", WorkspaceID == "personal:<userID>") may access without an organization.
	personalWorkspaceEntities = map[string]struct{}{
		ent.TypeSyncRecord:     {},
		ent.TypeApprovalReview: {},
		ent.TypeReviewComment:  {},
		ent.TypeHandoffPack:    {},
	}

	softDeletableEntities = map[string]struct{}{
		ent.TypeWorkspace:  {},
		ent.TypeBrandKit:   {},
		ent.TypeSyncRecord: {},
	}

	autoAuditedEntities = map[string]struct{}{
		ent.TypeOrganization:   {},
		ent.TypeOrgMember:      {},
		ent.TypeOrgInvite:      {},
		ent.TypeBrandKit:       {},
		ent.TypeBillingAccount: {},
		ent.TypeApprovalReview: {},
		ent.TypeHandoffPack:    {},
	}

	secretScannedFields = map[string][]string{
		ent.TypeSyncRecord:     {"payload_json"},
		ent.TypeApprovalReview: {"script_title", "script_body", "paragraphs_json", "metadata_json", "approved_by_email"},
		ent.TypeReviewComment:  {"body", "author_name", "gate_key"},
		ent.TypeHandoffPack:    {"title", "files_json", "r2_assets_json"},
		ent.TypeBrandKit:       {"name", "payload_json"},
		ent.TypeOrgAuditEvent:  {"metadata_json"},
	}

	ndaBlockedRecordTypes = map[string]struct{}{
		"thumbnail": {},
		"media":     {},
		"audio":     {},
		"video":     {},
	}

	ndaBlockedPayloadKeys = map[string]struct{}{
		"thumbnailbase64": {},
		"audiodata":       {},
		"videodata":       {},
		"mediabytes":      {},
		"thumbnailbytes":  {},
		"rawaudio":        {},
		"rawvideo":        {},
		"mediabase64":     {},
		"audiobase64":     {},
		"videobase64":     {},
	}

	defaultMetricsOnce sync.Once
	defaultMetricsInst *Metrics
)

// Metrics holds Prometheus collectors for Ent queries, mutations, and panic recovery.
type Metrics struct {
	OperationsTotal   *prometheus.CounterVec
	OperationDuration *prometheus.HistogramVec
	PanicsTotal       *prometheus.CounterVec
}

// NewMetrics constructs and safely registers Ent Prometheus metrics on reg
// (defaulting to prometheus.DefaultRegisterer). Duplicate registrations reuse
// the existing collector without panicking.
func NewMetrics(reg prometheus.Registerer) *Metrics {
	if reg == nil {
		return DefaultMetrics()
	}
	return registerMetrics(reg)
}

// DefaultMetrics returns the process-wide Metrics registered once on prometheus.DefaultRegisterer.
func DefaultMetrics() *Metrics {
	defaultMetricsOnce.Do(func() {
		defaultMetricsInst = registerMetrics(prometheus.DefaultRegisterer)
	})
	return defaultMetricsInst
}

func registerMetrics(reg prometheus.Registerer) *Metrics {
	opsTotal := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "dante_ent_operations_total",
		Help: "Total number of Ent database operations partitioned by entity, op, and status.",
	}, []string{"entity", "op", "status"})

	opDuration := prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "dante_ent_operation_duration_seconds",
		Help:    "Latency distribution of Ent database operations partitioned by entity and op.",
		Buckets: prometheus.DefBuckets,
	}, []string{"entity", "op"})

	panicsTotal := prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "dante_ent_panics_total",
		Help: "Total number of recovered panics inside Ent hooks and interceptors.",
	}, []string{"entity", "op"})

	return &Metrics{
		OperationsTotal:   registerCounterVec(reg, opsTotal),
		OperationDuration: registerHistogramVec(reg, opDuration),
		PanicsTotal:       registerCounterVec(reg, panicsTotal),
	}
}

func registerCounterVec(reg prometheus.Registerer, c *prometheus.CounterVec) *prometheus.CounterVec {
	if err := reg.Register(c); err != nil {
		var are prometheus.AlreadyRegisteredError
		if errors.As(err, &are) {
			if existing, ok := are.ExistingCollector.(*prometheus.CounterVec); ok {
				return existing
			}
		}
	}
	return c
}

func registerHistogramVec(reg prometheus.Registerer, h *prometheus.HistogramVec) *prometheus.HistogramVec {
	if err := reg.Register(h); err != nil {
		var are prometheus.AlreadyRegisteredError
		if errors.As(err, &are) {
			if existing, ok := are.ExistingCollector.(*prometheus.HistogramVec); ok {
				return existing
			}
		}
	}
	return h
}

func isTenantScoped(entityType string) bool {
	_, ok := tenantScopedEntities[entityType]
	return ok
}

func isPersonalTenantID(tenantID string) bool {
	trimmed := strings.TrimSpace(tenantID)
	return strings.HasPrefix(trimmed, personalWorkspacePrefix) && len(trimmed) > len(personalWorkspacePrefix)
}

// resolveEffectiveTenantID returns the authoritative tenant scope for p on entityType.
// Organization-scoped principals always resolve to p.OrgID. Solo/personal principals
// (p.OrgID == "") resolve to "personal:<userID>" strictly ONLY for personal-workspace-capable
// entities (SyncRecord, ApprovalReview, ReviewComment, HandoffPack) when p.WorkspaceID
// exactly matches "personal:" + p.UserID. All org-only entities strictly require non-empty p.OrgID.
func resolveEffectiveTenantID(p Principal, entityType string) (string, bool) {
	if orgID := strings.TrimSpace(p.OrgID); orgID != "" {
		return orgID, true
	}
	if _, allowed := personalWorkspaceEntities[entityType]; !allowed {
		return "", false
	}
	userID := strings.TrimSpace(p.UserID)
	wsID := strings.TrimSpace(p.WorkspaceID)
	if userID != "" && wsID == personalWorkspacePrefix+userID {
		return wsID, true
	}
	return "", false
}

func isSoftDeletable(entityType string) bool {
	_, ok := softDeletableEntities[entityType]
	return ok
}

func opString(op ent.Op) string {
	switch {
	case op.Is(ent.OpCreate):
		return "create"
	case op.Is(ent.OpUpdateOne):
		return "update_one"
	case op.Is(ent.OpUpdate):
		return "update"
	case op.Is(ent.OpDeleteOne):
		return "delete_one"
	case op.Is(ent.OpDelete):
		return "delete"
	default:
		return strings.ToLower(op.String())
	}
}

// activeClient returns the transactional client attached to the mutation (when inside a tx)
// so hooks participate in the same transaction and never deadlock single-conn SQLite.
func activeClient(ctx context.Context, m ent.Mutation, fallback *ent.Client) *ent.Client {
	if mc, ok := m.(interface{ Client() *ent.Client }); ok {
		if c := mc.Client(); c != nil {
			return c
		}
	}
	if tx := ent.TxFromContext(ctx); tx != nil {
		return tx.Client()
	}
	return fallback
}

// ---------------------------------------------------------------------------
// 1. PanicRecoveryHook
// ---------------------------------------------------------------------------

// PanicRecoveryHook recovers panics during mutation execution, logs redacted details,
// increments dante_ent_panics_total, and returns an error.
func PanicRecoveryHook(logger *zap.Logger) ent.Hook {
	return panicRecoveryHookWithMetrics(logger, DefaultMetrics())
}

func panicRecoveryHookWithMetrics(logger *zap.Logger, metrics *Metrics) ent.Hook {
	if logger == nil {
		logger = zap.NewNop()
	}
	if metrics == nil {
		metrics = DefaultMetrics()
	}
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (val ent.Value, err error) {
			defer func() {
				if r := recover(); r != nil {
					op := opString(m.Op())
					metrics.PanicsTotal.WithLabelValues(m.Type(), op).Inc()
					safeMsg := security.RedactSecrets(fmt.Sprint(r))
					logger.Error("recovered panic in ent mutation",
						zap.String("entity", m.Type()),
						zap.String("op", op),
						zap.String("request_id", RequestIDFromContext(ctx)),
						zap.String("panic", safeMsg),
					)
					err = fmt.Errorf("ent mutation panic (%s.%s): %s", m.Type(), op, safeMsg)
					val = nil
				}
			}()
			return next.Mutate(ctx, m)
		})
	}
}

// ---------------------------------------------------------------------------
// 2. MetricsHook
// ---------------------------------------------------------------------------

// MetricsHook records dante_ent_operations_total{entity,op,status} and
// dante_ent_operation_duration_seconds{entity,op} on every mutation.
func MetricsHook(reg prometheus.Registerer) ent.Hook {
	return metricsHookWithMetrics(NewMetrics(reg))
}

func metricsHookWithMetrics(metrics *Metrics) ent.Hook {
	if metrics == nil {
		metrics = DefaultMetrics()
	}
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			start := time.Now()
			val, err := next.Mutate(ctx, m)
			op := opString(m.Op())
			status := "ok"
			if err != nil {
				status = "error"
			}
			metrics.OperationsTotal.WithLabelValues(m.Type(), op, status).Inc()
			metrics.OperationDuration.WithLabelValues(m.Type(), op).Observe(time.Since(start).Seconds())
			return val, err
		})
	}
}

// ---------------------------------------------------------------------------
// 3. LoggingAndSlowQueryHook
// ---------------------------------------------------------------------------

// LoggingAndSlowQueryHook logs mutation duration, entity, op, request_id, and redacted errors,
// emitting WARN when execution duration meets or exceeds slowThreshold.
func LoggingAndSlowQueryHook(logger *zap.Logger, slowThreshold time.Duration) ent.Hook {
	if logger == nil {
		logger = zap.NewNop()
	}
	if slowThreshold <= 0 {
		slowThreshold = defaultSlowQueryThreshold
	}
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			start := time.Now()
			val, err := next.Mutate(ctx, m)
			dur := time.Since(start)
			op := opString(m.Op())
			reqID := RequestIDFromContext(ctx)

			fields := []zap.Field{
				zap.String("entity", m.Type()),
				zap.String("op", op),
				zap.Duration("duration", dur),
				zap.String("request_id", reqID),
			}
			if err != nil {
				fields = append(fields, zap.String("error", security.RedactSecrets(err.Error())))
				logger.Warn("ent mutation failed", fields...)
			} else if dur >= slowThreshold {
				fields = append(fields, zap.Duration("slow_threshold", slowThreshold))
				logger.Warn("slow ent mutation", fields...)
			} else {
				logger.Debug("ent mutation completed", fields...)
			}
			return val, err
		})
	}
}

// ---------------------------------------------------------------------------
// 4. TenantIsolationHook
// ---------------------------------------------------------------------------

// TenantIsolationHook enforces strict multi-tenant org_id isolation across all
// tenant-scoped Ent schemas (plus Organization updates/deletes) unless
// IsTenantIsolationSkipped(ctx) is true.
func TenantIsolationHook() ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if IsTenantIsolationSkipped(ctx) {
				return next.Mutate(ctx, m)
			}

			if m.Type() == ent.TypeOrganization {
				if !m.Op().Is(ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
					return next.Mutate(ctx, m)
				}
				p, ok := PrincipalFromContext(ctx)
				orgID := strings.TrimSpace(p.OrgID)
				if !ok || orgID == "" {
					return nil, fmt.Errorf("%w: %s.%s", ErrTenantRequired, m.Type(), opString(m.Op()))
				}
				if idGetter, ok := m.(interface{ ID() (string, bool) }); ok {
					if targetID, exists := idGetter.ID(); exists && strings.TrimSpace(targetID) != "" && strings.TrimSpace(targetID) != orgID {
						return nil, fmt.Errorf("%w: cannot %s foreign organization", ErrCrossTenantDenied, opString(m.Op()))
					}
				}
				if wp, ok := m.(interface{ WhereP(...func(*sql.Selector)) }); ok {
					wp.WhereP(sql.FieldEQ("id", orgID))
				}
				return next.Mutate(ctx, m)
			}

			if !isTenantScoped(m.Type()) {
				return next.Mutate(ctx, m)
			}

			p, ok := PrincipalFromContext(ctx)
			orgID, hasTenant := resolveEffectiveTenantID(p, m.Type())
			if !ok || !hasTenant {
				return nil, fmt.Errorf("%w: %s.%s", ErrTenantRequired, m.Type(), opString(m.Op()))
			}

			if m.Op().Is(ent.OpCreate) {
				if raw, exists := m.Field("org_id"); exists {
					given, _ := raw.(string)
					given = strings.TrimSpace(given)
					if given == "" {
						if err := m.SetField("org_id", orgID); err != nil {
							return nil, fmt.Errorf("%w: set org_id: %v", ErrInvalidMutation, err)
						}
					} else if given != orgID {
						return nil, fmt.Errorf("%w: %s create org_id mismatch", ErrCrossTenantDenied, m.Type())
					}
				} else {
					if err := m.SetField("org_id", orgID); err != nil {
						return nil, fmt.Errorf("%w: set org_id: %v", ErrInvalidMutation, err)
					}
				}
				return next.Mutate(ctx, m)
			}

			// Reject any attempt to mutate org_id to a foreign tenant.
			if raw, exists := m.Field("org_id"); exists {
				if given, _ := raw.(string); strings.TrimSpace(given) != "" && strings.TrimSpace(given) != orgID {
					return nil, fmt.Errorf("%w: cannot reassign %s to foreign org", ErrCrossTenantDenied, m.Type())
				}
			}

			// Scope Update/UpdateOne/Delete/DeleteOne predicates to caller's org_id.
			if wp, ok := m.(interface{ WhereP(...func(*sql.Selector)) }); ok {
				wp.WhereP(sql.FieldEQ("org_id", orgID))
			}

			return next.Mutate(ctx, m)
		})
	}
}

// ---------------------------------------------------------------------------
// 5. RBACPolicyHook
// ---------------------------------------------------------------------------

// RBACPolicyHook enforces the owner > admin > creator > editor role hierarchy on
// privileged mutations unless IsRBACSkipped(ctx) is true.
func RBACPolicyHook() ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if IsRBACSkipped(ctx) {
				return next.Mutate(ctx, m)
			}

			minRole, required := requiredRoleForMutation(ctx, m)
			if !required {
				return next.Mutate(ctx, m)
			}

			p, ok := PrincipalFromContext(ctx)
			effectiveRole := p.Role
			if ok && strings.TrimSpace(p.OrgID) == "" {
				if _, isPersonal := resolveEffectiveTenantID(p, m.Type()); isPersonal {
					// A solo creator is the sole owner of their own "personal:<userID>" workspace
					// for personal-workspace-capable entities (SyncRecord, ApprovalReview, ReviewComment, HandoffPack).
					effectiveRole = auth.RoleOwner
				}
			}
			if !ok || !effectiveRole.AtLeast(minRole) {
				return nil, fmt.Errorf("%w: %s.%s requires %s role", ErrRBACDenied, m.Type(), opString(m.Op()), minRole)
			}

			if err := enforceOwnerEscalationGuard(ctx, m, p); err != nil {
				return nil, err
			}

			return next.Mutate(ctx, m)
		})
	}
}

func requiredRoleForMutation(ctx context.Context, m ent.Mutation) (auth.Role, bool) {
	op := m.Op()
	switch m.Type() {
	case ent.TypeOrganization:
		if op.Is(ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleOwner, true
		}
		if op.Is(ent.OpUpdate | ent.OpUpdateOne) {
			if IsBillingPlanMutationAllowed(ctx) {
				return "", false
			}
			return auth.RoleAdmin, true
		}
	case ent.TypeOrgMember, ent.TypeOrgInvite, ent.TypeBrandKit:
		if op.Is(ent.OpCreate | ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleAdmin, true
		}
	case ent.TypeBillingAccount, ent.TypeBillingCharge:
		if IsBillingPlanMutationAllowed(ctx) {
			return "", false
		}
		if op.Is(ent.OpCreate | ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleOwner, true
		}
	case ent.TypeAIUsageLedger:
		if IsBillingPlanMutationAllowed(ctx) {
			return "", false
		}
		if op.Is(ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleOwner, true
		}
	case ent.TypeWorkspace:
		if op.Is(ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleAdmin, true
		}
		if op.Is(ent.OpCreate | ent.OpUpdate | ent.OpUpdateOne) {
			return auth.RoleCreator, true
		}
	case ent.TypeSyncRecord:
		if op.Is(ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleCreator, true
		}
		if sm, ok := m.(*ent.SyncRecordMutation); ok {
			if _, setsDeletedAt := sm.DeletedAt(); setsDeletedAt {
				return auth.RoleCreator, true
			}
		}
	case ent.TypeApprovalReview:
		if op.Is(ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleAdmin, true
		}
		if am, ok := m.(*ent.ApprovalReviewMutation); ok {
			if _, setsRevokedAt := am.RevokedAt(); setsRevokedAt {
				return auth.RoleAdmin, true
			}
		}
		if op.Is(ent.OpUpdate | ent.OpUpdateOne) {
			return auth.RoleCreator, true
		}
	case ent.TypeHandoffPack:
		if op.Is(ent.OpCreate | ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
			return auth.RoleCreator, true
		}
	}
	return "", false
}

// enforceOwnerEscalationGuard ensures non-owner roles (e.g. RoleAdmin) cannot create,
// promote, demote, modify, or delete OrgMember or OrgInvite records with role "owner".
func enforceOwnerEscalationGuard(ctx context.Context, m ent.Mutation, p Principal) error {
	if p.Role.AtLeast(auth.RoleOwner) {
		return nil
	}

	switch typed := m.(type) {
	case *ent.OrgMemberMutation:
		if role, ok := typed.Role(); ok && strings.EqualFold(string(role), string(auth.RoleOwner)) {
			return fmt.Errorf("%w: %s.%s assigning owner role requires owner", ErrRBACDenied, m.Type(), opString(m.Op()))
		}
		if typed.Op().Is(ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
			c := activeClient(ctx, m, nil)
			if c == nil {
				return fmt.Errorf("%w: missing ent client for org member owner check", ErrRBACDenied)
			}
			ids, err := typed.IDs(ctx)
			if err != nil {
				return fmt.Errorf("%w: lookup org member targets: %v", ErrRBACDenied, err)
			}
			if len(ids) > 0 {
				rows, err := c.OrgMember.Query().
					Where(orgmember.IDIn(ids...)).
					All(SkipQueryLimit(ctx))
				if err != nil {
					return fmt.Errorf("%w: inspect org member roles: %v", ErrRBACDenied, err)
				}
				for _, row := range rows {
					if strings.EqualFold(string(row.Role), string(auth.RoleOwner)) {
						return fmt.Errorf("%w: %s.%s targeting owner requires owner role", ErrRBACDenied, m.Type(), opString(m.Op()))
					}
				}
			}
		}

	case *ent.OrgInviteMutation:
		if role, ok := typed.Role(); ok && strings.EqualFold(string(role), string(auth.RoleOwner)) {
			return fmt.Errorf("%w: %s.%s assigning owner role requires owner", ErrRBACDenied, m.Type(), opString(m.Op()))
		}
		if typed.Op().Is(ent.OpUpdate | ent.OpUpdateOne | ent.OpDelete | ent.OpDeleteOne) {
			c := activeClient(ctx, m, nil)
			if c == nil {
				return fmt.Errorf("%w: missing ent client for org invite owner check", ErrRBACDenied)
			}
			ids, err := typed.IDs(ctx)
			if err != nil {
				return fmt.Errorf("%w: lookup org invite targets: %v", ErrRBACDenied, err)
			}
			if len(ids) > 0 {
				rows, err := c.OrgInvite.Query().
					Where(orginvite.IDIn(ids...)).
					All(SkipQueryLimit(ctx))
				if err != nil {
					return fmt.Errorf("%w: inspect org invite roles: %v", ErrRBACDenied, err)
				}
				for _, row := range rows {
					if strings.EqualFold(string(row.Role), string(auth.RoleOwner)) {
						return fmt.Errorf("%w: %s.%s targeting owner invite requires owner role", ErrRBACDenied, m.Type(), opString(m.Op()))
					}
				}
			}
		}
	}

	return nil
}

// ---------------------------------------------------------------------------
// 6. SecretFirewallHook (INV-17)
// ---------------------------------------------------------------------------

// SecretFirewallHook enforces INV-17 by scanning all user-supplied text and JSON
// payload fields for API keys, Stripe/Dante/webhook secrets, Bearer tokens, and PEM keys.
func SecretFirewallHook() ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if !m.Op().Is(ent.OpCreate | ent.OpUpdate | ent.OpUpdateOne) {
				return next.Mutate(ctx, m)
			}
			fields, ok := secretScannedFields[m.Type()]
			if !ok {
				return next.Mutate(ctx, m)
			}
			for _, fieldName := range fields {
				val, exists := m.Field(fieldName)
				if !exists {
					continue
				}
				str, ok := val.(string)
				if !ok || str == "" {
					continue
				}
				if rule, found := security.DetectSecretRule(str); found {
					return nil, fmt.Errorf("%w: %s.%s matched %s", ErrSecretFirewallBlocked, m.Type(), fieldName, rule)
				}
			}
			return next.Mutate(ctx, m)
		})
	}
}

// ---------------------------------------------------------------------------
// 7. EnterpriseNDAHook
// ---------------------------------------------------------------------------

// EnterpriseNDAHook enforces live Organization.enforce_local_only_media posture
// on SyncRecord Create/Update and HandoffPack Create, failing closed on DB errors.
func EnterpriseNDAHook(client *ent.Client) ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			isHandoffCreate := m.Type() == ent.TypeHandoffPack && m.Op().Is(ent.OpCreate)
			isSyncWrite := m.Type() == ent.TypeSyncRecord && m.Op().Is(ent.OpCreate|ent.OpUpdate|ent.OpUpdateOne)
			if !isHandoffCreate && !isSyncWrite {
				return next.Mutate(ctx, m)
			}

			c := activeClient(ctx, m, client)
			if c == nil {
				return nil, fmt.Errorf("%w: missing ent client for NDA policy lookup", ErrNDALocalOnlyBlocked)
			}

			orgID, err := resolveMutationOrgID(ctx, m)
			if err != nil || orgID == "" {
				return nil, fmt.Errorf("%w: unable to resolve organization for NDA policy check", ErrNDALocalOnlyBlocked)
			}
			if isPersonalTenantID(orgID) {
				p, ok := PrincipalFromContext(ctx)
				if !ok {
					return nil, fmt.Errorf("%w: missing principal for personal workspace NDA check", ErrNDALocalOnlyBlocked)
				}
				effTenant, hasTenant := resolveEffectiveTenantID(p, m.Type())
				if !hasTenant || effTenant != orgID {
					return nil, fmt.Errorf("%w: personal workspace tenant mismatch", ErrCrossTenantDenied)
				}
				return next.Mutate(ctx, m)
			}

			orgRec, err := c.Organization.Get(SkipTenantIsolation(ctx), orgID)
			if err != nil {
				return nil, fmt.Errorf("%w: organization NDA lookup failed: %v", ErrNDALocalOnlyBlocked, err)
			}
			if !orgRec.EnforceLocalOnlyMedia {
				return next.Mutate(ctx, m)
			}

			if isHandoffCreate {
				return nil, fmt.Errorf("%w: handoff packs are disabled under enforce_local_only_media", ErrNDALocalOnlyBlocked)
			}

			sm, ok := m.(*ent.SyncRecordMutation)
			if !ok {
				return nil, fmt.Errorf("%w: unexpected sync record mutation type", ErrNDALocalOnlyBlocked)
			}

			// Allow pure soft-delete updates (setting deleted_at only) so legacy media rows can be purged.
			if isPureSoftDeleteSyncMutation(sm) {
				return next.Mutate(ctx, m)
			}

			recordType, hasType := sm.RecordType()
			if hasType {
				if _, blocked := ndaBlockedRecordTypes[strings.ToLower(strings.TrimSpace(recordType))]; blocked {
					return nil, fmt.Errorf("%w: sync record_type %q is forbidden under enterprise NDA", ErrNDALocalOnlyBlocked, recordType)
				}
			}

			switch {
			case !hasType && sm.Op().Is(ent.OpUpdateOne):
				oldType, oldErr := sm.OldRecordType(SkipSoftDelete(ctx))
				if oldErr != nil {
					if ent.IsNotFound(oldErr) {
						return next.Mutate(ctx, m)
					}
					return nil, fmt.Errorf("%w: unable to verify sync record_type under NDA: %v", ErrNDALocalOnlyBlocked, oldErr)
				}
				if _, blocked := ndaBlockedRecordTypes[strings.ToLower(strings.TrimSpace(oldType))]; blocked {
					return nil, fmt.Errorf("%w: sync record_type %q is forbidden under enterprise NDA", ErrNDALocalOnlyBlocked, oldType)
				}

			case sm.Op().Is(ent.OpUpdate):
				ids, idErr := sm.IDs(ctx)
				if idErr != nil {
					return nil, fmt.Errorf("%w: unable to resolve sync records under NDA: %v", ErrNDALocalOnlyBlocked, idErr)
				}
				if len(ids) > 0 {
					recs, qErr := c.SyncRecord.Query().
						Where(syncrecord.IDIn(ids...)).
						All(SkipQueryLimit(ctx))
					if qErr != nil {
						return nil, fmt.Errorf("%w: unable to inspect sync record_type under NDA: %v", ErrNDALocalOnlyBlocked, qErr)
					}
					for _, rec := range recs {
						if _, blocked := ndaBlockedRecordTypes[strings.ToLower(strings.TrimSpace(rec.RecordType))]; blocked {
							return nil, fmt.Errorf("%w: sync record %s has forbidden record_type %q under enterprise NDA", ErrNDALocalOnlyBlocked, rec.ID, rec.RecordType)
						}
					}
				}
			}

			if payload, hasPayload := sm.PayloadJSON(); hasPayload && containsNDABlockedMediaKey(payload) {
				return nil, fmt.Errorf("%w: sync payload contains restricted media fields under enterprise NDA", ErrNDALocalOnlyBlocked)
			}

			return next.Mutate(ctx, m)
		})
	}
}

func isPureSoftDeleteSyncMutation(sm *ent.SyncRecordMutation) bool {
	if !sm.Op().Is(ent.OpUpdate | ent.OpUpdateOne) {
		return false
	}
	if _, hasDel := sm.DeletedAt(); !hasDel {
		return false
	}
	for _, f := range sm.Fields() {
		if f != syncrecord.FieldDeletedAt && f != syncrecord.FieldUpdatedAt {
			return false
		}
	}
	return true
}

func resolveMutationOrgID(ctx context.Context, m ent.Mutation) (string, error) {
	if raw, ok := m.Field("org_id"); ok {
		if s, ok := raw.(string); ok && strings.TrimSpace(s) != "" {
			return strings.TrimSpace(s), nil
		}
	}
	if p, ok := PrincipalFromContext(ctx); ok {
		if tenantID, hasTenant := resolveEffectiveTenantID(p, m.Type()); hasTenant {
			return tenantID, nil
		}
	}
	if sm, ok := m.(*ent.SyncRecordMutation); ok && sm.Op().Is(ent.OpUpdateOne) {
		return sm.OldOrgID(SkipTenantIsolation(SkipSoftDelete(ctx)))
	}
	return "", nil
}

var ndaKeySanitizer = strings.NewReplacer("_", "", "-", "")

func normalizeNDAKey(k string) string {
	return ndaKeySanitizer.Replace(strings.ToLower(strings.TrimSpace(k)))
}

func containsNDABlockedMediaKey(payloadJSON string) bool {
	trimmed := strings.TrimSpace(payloadJSON)
	if trimmed == "" {
		return false
	}

	var parsed any
	if err := json.Unmarshal([]byte(trimmed), &parsed); err == nil {
		if walkJSONForNDAMediaKeys(parsed) {
			return true
		}
	}

	// Defense-in-depth fallback for escaped/stringified or malformed JSON blobs.
	normalized := ndaKeySanitizer.Replace(strings.ToLower(trimmed))
	for key := range ndaBlockedPayloadKeys {
		if strings.Contains(normalized, `"`+key+`"`) {
			return true
		}
	}
	return false
}

func walkJSONForNDAMediaKeys(v any) bool {
	switch node := v.(type) {
	case map[string]any:
		for k, child := range node {
			if _, blocked := ndaBlockedPayloadKeys[normalizeNDAKey(k)]; blocked {
				return true
			}
			if walkJSONForNDAMediaKeys(child) {
				return true
			}
		}
	case []any:
		for _, elem := range node {
			if walkJSONForNDAMediaKeys(elem) {
				return true
			}
		}
	}
	return false
}

// ---------------------------------------------------------------------------
// 8. AppendOnlyAuditGuardHook
// ---------------------------------------------------------------------------

// AppendOnlyAuditGuardHook blocks all Update, UpdateOne, Delete, and DeleteOne
// operations on OrgAuditEvent so the compliance log remains strictly append-only.
func AppendOnlyAuditGuardHook() ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if m.Type() == ent.TypeOrgAuditEvent && m.Op().Is(ent.OpUpdate|ent.OpUpdateOne|ent.OpDelete|ent.OpDeleteOne) {
				return nil, fmt.Errorf("%w: %s is forbidden on OrgAuditEvent", ErrAuditImmutable, opString(m.Op()))
			}
			return next.Mutate(ctx, m)
		})
	}
}

// ---------------------------------------------------------------------------
// 9. ApprovalLockGuardHook
// ---------------------------------------------------------------------------

// ApprovalLockGuardHook prevents mutating or deleting locked ApprovalReview snapshots,
// unlocking a locked review, or adding ReviewComments across tenants or once locked.
func ApprovalLockGuardHook(client *ent.Client) ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			c := activeClient(ctx, m, client)

			switch m.Type() {
			case ent.TypeApprovalReview:
				isDelete := m.Op().Is(ent.OpDelete | ent.OpDeleteOne)
				isUpdate := m.Op().Is(ent.OpUpdate | ent.OpUpdateOne)
				if !isDelete && !isUpdate {
					return next.Mutate(ctx, m)
				}
				am, ok := m.(*ent.ApprovalReviewMutation)
				if !ok {
					return next.Mutate(ctx, m)
				}

				if isUpdate && isAllowedOnLockedApprovalReview(am) {
					return next.Mutate(ctx, m)
				}

				if c == nil {
					return nil, fmt.Errorf("%w: missing ent client for approval lock check", ErrApprovalLocked)
				}
				ids, err := am.IDs(ctx)
				if err != nil {
					return nil, fmt.Errorf("%w: lookup approval reviews: %v", ErrApprovalLocked, err)
				}
				if len(ids) == 0 {
					return next.Mutate(ctx, m)
				}
				// Respect tenant isolation so foreign tenants cannot probe lock state.
				// Acquire FOR UPDATE when inside a Postgres transaction so concurrent locks serialize.
				preds := []predicate.ApprovalReview{approvalreview.IDIn(ids...)}
				if ent.TxFromContext(ctx) != nil || (client != nil && c != client) {
					preds = append(preds, forUpdateApprovalReview())
				}
				reviews, err := c.ApprovalReview.Query().
					Where(preds...).
					All(SkipQueryLimit(ctx))
				if err != nil {
					return nil, fmt.Errorf("%w: fetch approval review lock state: %v", ErrApprovalLocked, err)
				}
				for _, rev := range reviews {
					if rev.Locked {
						return nil, fmt.Errorf("%w: approval review %s is locked", ErrApprovalLocked, rev.ID)
					}
				}

			case ent.TypeReviewComment:
				if !m.Op().Is(ent.OpCreate) {
					return next.Mutate(ctx, m)
				}
				cm, ok := m.(*ent.ReviewCommentMutation)
				if !ok {
					return next.Mutate(ctx, m)
				}
				reviewID, exists := cm.ReviewID()
				if !exists || strings.TrimSpace(reviewID) == "" {
					return nil, fmt.Errorf("%w: review_id is required", ErrInvalidMutation)
				}
				if c == nil {
					return nil, fmt.Errorf("%w: missing ent client for review comment lock check", ErrApprovalLocked)
				}
				// Do NOT skip tenant isolation when loading the parent review so foreign
				// tenants cannot comment on or probe lock status of another org's review.
				revPreds := []predicate.ApprovalReview{approvalreview.IDEQ(reviewID)}
				if ent.TxFromContext(ctx) != nil || (client != nil && c != client) {
					revPreds = append(revPreds, forUpdateApprovalReview())
				}
				rev, err := c.ApprovalReview.Query().Where(revPreds...).Only(ctx)
				if err != nil {
					if ent.IsNotFound(err) {
						return nil, fmt.Errorf("%w: parent approval review %s is not accessible in tenant: %w", ErrCrossTenantDenied, reviewID, err)
					}
					return nil, fmt.Errorf("%w: unable to verify parent approval review %s: %v", ErrApprovalLocked, reviewID, err)
				}
				if commentOrgID, ok := cm.OrgID(); ok && strings.TrimSpace(commentOrgID) != "" && rev.OrgID != strings.TrimSpace(commentOrgID) {
					return nil, fmt.Errorf("%w: review comment org_id does not match parent approval review", ErrCrossTenantDenied)
				}
				if rev.Locked {
					return nil, fmt.Errorf("%w: cannot add comment to locked approval review %s", ErrApprovalLocked, reviewID)
				}
			}

			return next.Mutate(ctx, m)
		})
	}
}

// isAllowedOnLockedApprovalReview enforces a strict allowlist on locked ApprovalReview updates:
// ONLY setting revoked_at (and updated_at) is permitted; clearing any field, adding any numeric
// delta, or setting any other field (including approved_by_email and future columns) is rejected.
func isAllowedOnLockedApprovalReview(am *ent.ApprovalReviewMutation) bool {
	if len(am.ClearedFields()) > 0 || len(am.AddedFields()) > 0 {
		return false
	}
	fields := am.Fields()
	if len(fields) == 0 {
		return false
	}
	for _, f := range fields {
		if f != approvalreview.FieldRevokedAt && f != approvalreview.FieldUpdatedAt {
			return false
		}
	}
	return true
}

// ---------------------------------------------------------------------------
// 10. SoftDeleteHook
// ---------------------------------------------------------------------------

// SoftDeleteHook intercepts OpDelete/OpDeleteOne on Workspace, BrandKit, and SyncRecord
// (unless IsSoftDeleteSkipped(ctx) is true) and converts it into an Update setting deleted_at.
func SoftDeleteHook(client *ent.Client) ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if !isSoftDeletable(m.Type()) || !m.Op().Is(ent.OpDelete|ent.OpDeleteOne) || IsSoftDeleteSkipped(ctx) {
				return next.Mutate(ctx, m)
			}

			c := activeClient(ctx, m, client)
			if c == nil {
				return nil, fmt.Errorf("%w: missing ent client for soft delete", ErrInvalidMutation)
			}
			now := time.Now().UTC()
			// Outer hook chain already validated RBAC and handles AutoAuditTrail; keep
			// TenantIsolation active on the inner Update so foreign rows cannot be touched.
			innerCtx := SkipAuditLog(SkipRBAC(ctx))

			switch typed := m.(type) {
			case *ent.WorkspaceMutation:
				if typed.Op().Is(ent.OpDeleteOne) {
					if id, ok := typed.ID(); ok {
						return c.Workspace.Update().
							Where(workspace.ID(id), workspace.DeletedAtIsNil()).
							SetDeletedAt(now).
							Save(innerCtx)
					}
				}
				ids, err := typed.IDs(ctx)
				if err != nil {
					return 0, err
				}
				if len(ids) == 0 {
					return 0, nil
				}
				return c.Workspace.Update().
					Where(workspace.IDIn(ids...), workspace.DeletedAtIsNil()).
					SetDeletedAt(now).
					Save(innerCtx)

			case *ent.BrandKitMutation:
				if typed.Op().Is(ent.OpDeleteOne) {
					if id, ok := typed.ID(); ok {
						return c.BrandKit.Update().
							Where(brandkit.ID(id), brandkit.DeletedAtIsNil()).
							SetDeletedAt(now).
							Save(innerCtx)
					}
				}
				ids, err := typed.IDs(ctx)
				if err != nil {
					return 0, err
				}
				if len(ids) == 0 {
					return 0, nil
				}
				return c.BrandKit.Update().
					Where(brandkit.IDIn(ids...), brandkit.DeletedAtIsNil()).
					SetDeletedAt(now).
					Save(innerCtx)

			case *ent.SyncRecordMutation:
				if typed.Op().Is(ent.OpDeleteOne) {
					if id, ok := typed.ID(); ok {
						return c.SyncRecord.Update().
							Where(syncrecord.ID(id), syncrecord.DeletedAtIsNil()).
							SetDeletedAt(now).
							Save(innerCtx)
					}
				}
				ids, err := typed.IDs(ctx)
				if err != nil {
					return 0, err
				}
				if len(ids) == 0 {
					return 0, nil
				}
				return c.SyncRecord.Update().
					Where(syncrecord.IDIn(ids...), syncrecord.DeletedAtIsNil()).
					SetDeletedAt(now).
					Save(innerCtx)
			}

			return next.Mutate(ctx, m)
		})
	}
}

// ---------------------------------------------------------------------------
// 11. RevisionAndClockSkewHook
// ---------------------------------------------------------------------------

// RevisionAndClockSkewHook clamps SyncRecord.client_updated_at to <= now + 5m and
// ensures SyncRecord.revision_seq strictly increments on updates.
func RevisionAndClockSkewHook() ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if m.Type() != ent.TypeSyncRecord || !m.Op().Is(ent.OpCreate|ent.OpUpdate|ent.OpUpdateOne) {
				return next.Mutate(ctx, m)
			}
			sm, ok := m.(*ent.SyncRecordMutation)
			if !ok {
				return next.Mutate(ctx, m)
			}

			maxAllowed := time.Now().UTC().Add(maxClockSkewFuture)
			if ts, exists := sm.ClientUpdatedAt(); exists && ts.After(maxAllowed) {
				sm.SetClientUpdatedAt(maxAllowed)
			}

			if sm.Op().Is(ent.OpUpdate | ent.OpUpdateOne) {
				if add, added := sm.AddedRevisionSeq(); added && add > 0 {
					// Preserve explicit positive atomic increment, clearing any absolute SetRevisionSeq.
					if _, set := sm.RevisionSeq(); set {
						sm.ResetRevisionSeq()
						sm.AddRevisionSeq(add)
					}
				} else {
					// Enforce atomic SQL `revision_seq = revision_seq + 1` with zero read-modify-write
					// race, overriding any stale/regressing SetRevisionSeq or AddRevisionSeq(<=0).
					sm.ResetRevisionSeq()
					sm.AddRevisionSeq(1)
				}
			}

			return next.Mutate(ctx, m)
		})
	}
}

// ---------------------------------------------------------------------------
// 12. InputSanitizationAndQuotaHook
// ---------------------------------------------------------------------------

// InputSanitizationAndQuotaHook normalizes email addresses, prevents client self-granting
// or self-upgrading of paid tiers/seats/Stripe IDs on Organization create/update, enforces
// BrandKit slot bounds (0..15), and recursively validates HandoffPack filenames & R2 keys.
func InputSanitizationAndQuotaHook() ent.Hook {
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if !m.Op().Is(ent.OpCreate | ent.OpUpdate | ent.OpUpdateOne) {
				return next.Mutate(ctx, m)
			}

			switch typed := m.(type) {
			case *ent.UserMutation:
				if email, ok := typed.Email(); ok {
					norm := strings.ToLower(strings.TrimSpace(email))
					if norm == "" {
						return nil, fmt.Errorf("%w: user email cannot be empty", ErrInvalidMutation)
					}
					typed.SetEmail(norm)
				}

			case *ent.OrgInviteMutation:
				if email, ok := typed.Email(); ok {
					norm := strings.ToLower(strings.TrimSpace(email))
					if norm == "" {
						return nil, fmt.Errorf("%w: invite email cannot be empty", ErrInvalidMutation)
					}
					typed.SetEmail(norm)
				}

			case *ent.OrganizationMutation:
				if !IsBillingPlanMutationAllowed(ctx) {
					if typed.Op().Is(ent.OpCreate) {
						if tier, ok := typed.PlanTier(); ok {
							norm := strings.ToLower(strings.TrimSpace(tier))
							if norm != "" && norm != "free" {
								return nil, fmt.Errorf("%w: organization plan_tier must be free on creation", ErrInvalidMutation)
							}
							typed.SetPlanTier("free")
						}
						if seats, ok := typed.SeatLimit(); ok && seats != 1 {
							return nil, fmt.Errorf("%w: organization seat_limit must be 1 on creation", ErrInvalidMutation)
						}
					} else if typed.Op().Is(ent.OpUpdate | ent.OpUpdateOne) {
						_, setPlanTier := typed.PlanTier()
						_, setSeatLimit := typed.SeatLimit()
						_, addedSeatLimit := typed.AddedSeatLimit()
						_, setStripeCustomerID := typed.StripeCustomerID()
						if setPlanTier || setSeatLimit || addedSeatLimit || setStripeCustomerID {
							return nil, fmt.Errorf("%w: organization billing fields cannot be modified without verified billing context", ErrRBACDenied)
						}
					}
				}

			case *ent.BrandKitMutation:
				if slot, ok := typed.SlotIndex(); ok {
					if slot < 0 || slot > maxBrandKitSlotIndex {
						return nil, fmt.Errorf("%w: brand kit slot_index %d out of range [0..15]", ErrInvalidMutation, slot)
					}
				}

			case *ent.HandoffPackMutation:
				if filesJSON, ok := typed.FilesJSON(); ok {
					if err := validateHandoffJSONPayload(filesJSON, false); err != nil {
						return nil, err
					}
				}
				if r2JSON, ok := typed.R2AssetsJSON(); ok {
					if err := validateHandoffJSONPayload(r2JSON, true); err != nil {
						return nil, err
					}
				}
			}

			return next.Mutate(ctx, m)
		})
	}
}

func validateHandoffJSONPayload(rawJSON string, allowObjectKeyPaths bool) error {
	trimmed := strings.TrimSpace(rawJSON)
	if trimmed == "" || trimmed == "[]" || trimmed == "{}" {
		return nil
	}

	var parsed any
	if err := json.Unmarshal([]byte(trimmed), &parsed); err != nil {
		return fmt.Errorf("%w: invalid handoff json payload: %v", ErrInvalidMutation, err)
	}

	switch parsed.(type) {
	case []any, map[string]any:
		return walkHandoffJSON(parsed, allowObjectKeyPaths)
	default:
		return fmt.Errorf("%w: handoff json payload must be a JSON array or object", ErrInvalidMutation)
	}
}

func walkHandoffJSON(v any, allowObjectKeyPaths bool) error {
	switch node := v.(type) {
	case []any:
		for _, elem := range node {
			switch item := elem.(type) {
			case string:
				if allowObjectKeyPaths {
					if err := validateSafeObjectKey(item); err != nil {
						return err
					}
				} else if _, ok := security.ValidateSafeFilename(item); !ok {
					return fmt.Errorf("%w: unsafe handoff filename %q", ErrInvalidMutation, item)
				}
			case map[string]any, []any:
				if err := walkHandoffJSON(item, allowObjectKeyPaths); err != nil {
					return err
				}
			}
		}
	case map[string]any:
		for k, val := range node {
			if _, ok := security.ValidateSafeFilename(k); !ok {
				return fmt.Errorf("%w: unsafe handoff key %q", ErrInvalidMutation, k)
			}
			lk := strings.ToLower(strings.TrimSpace(k))
			switch lk {
			case "filename", "name", "file", "path":
				if s, ok := val.(string); ok {
					if _, valid := security.ValidateSafeFilename(s); !valid {
						return fmt.Errorf("%w: unsafe handoff %s %q", ErrInvalidMutation, k, s)
					}
					continue
				}
			case "objectkey", "object_key":
				if s, ok := val.(string); ok {
					if err := validateSafeObjectKey(s); err != nil {
						return err
					}
					continue
				}
			}
			if err := walkHandoffJSON(val, allowObjectKeyPaths); err != nil {
				return err
			}
		}
	}
	return nil
}

func validateSafeObjectKey(key string) error {
	if key == "" || len(key) > 512 {
		return fmt.Errorf("%w: unsafe handoff objectKey length", ErrInvalidMutation)
	}
	if strings.ContainsRune(key, '\x00') || strings.Contains(key, `\`) || strings.Contains(key, "..") ||
		strings.HasPrefix(key, "/") || strings.HasSuffix(key, "/") {
		return fmt.Errorf("%w: unsafe handoff objectKey %q", ErrInvalidMutation, key)
	}
	for _, seg := range strings.Split(key, "/") {
		if _, ok := security.ValidateSafeFilename(seg); !ok {
			return fmt.Errorf("%w: unsafe handoff objectKey segment %q", ErrInvalidMutation, seg)
		}
	}
	return nil
}

// ---------------------------------------------------------------------------
// 13. AutoAuditTrailHook
// ---------------------------------------------------------------------------

// AutoAuditTrailHook automatically appends an immutable OrgAuditEvent after every
// successful mutation on Organization, OrgMember, OrgInvite, BrandKit, BillingAccount,
// ApprovalReview, or HandoffPack unless IsAuditLogSkipped(ctx) is true.
func AutoAuditTrailHook(client *ent.Client) ent.Hook {
	return autoAuditTrailHookWithLogger(client, zap.NewNop())
}

func autoAuditTrailHookWithLogger(client *ent.Client, logger *zap.Logger) ent.Hook {
	if logger == nil {
		logger = zap.NewNop()
	}
	return func(next ent.Mutator) ent.Mutator {
		return ent.MutateFunc(func(ctx context.Context, m ent.Mutation) (ent.Value, error) {
			if IsAuditLogSkipped(ctx) || m.Type() == ent.TypeOrgAuditEvent {
				return next.Mutate(ctx, m)
			}
			if _, audited := autoAuditedEntities[m.Type()]; !audited {
				return next.Mutate(ctx, m)
			}

			val, err := next.Mutate(ctx, m)
			if err != nil {
				return val, err
			}

			// Never emit fraudulent audit events for zero-row updates or deletes.
			if n, ok := val.(int); ok && n == 0 {
				return val, nil
			}

			p, _ := PrincipalFromContext(ctx)
			orgID, resourceID := extractAuditIdentifiers(m, val, p)
			if orgID == "" || isPersonalTenantID(orgID) {
				return val, nil
			}

			action := fmt.Sprintf("%s.%s", m.Type(), opString(m.Op()))

			// When an Organization is deleted, skip post-delete INSERT into org_audit_events
			// so foreign-key constraints on organizations(id) never fail the delete.
			if m.Type() == ent.TypeOrganization && m.Op().Is(ent.OpDelete|ent.OpDeleteOne) {
				logger.Info("organization deleted; skipped post-delete org_audit_events FK write",
					zap.String("org_id", orgID),
					zap.String("resource_id", resourceID),
					zap.String("actor_user_id", p.UserID),
					zap.String("action", action),
					zap.String("request_id", RequestIDFromContext(ctx)),
				)
				return val, nil
			}

			c := activeClient(ctx, m, client)
			if c == nil {
				return val, nil
			}

			metaMap := map[string]any{
				"op":         opString(m.Op()),
				"request_id": RequestIDFromContext(ctx),
			}
			metaBytes, _ := json.Marshal(metaMap)

			auditCtx := SkipAuditLog(SkipTenantIsolation(SkipRBAC(ctx)))
			_, auditErr := c.OrgAuditEvent.Create().
				SetOrgID(orgID).
				SetActorUserID(p.UserID).
				SetAction(action).
				SetResourceType(m.Type()).
				SetResourceID(resourceID).
				SetMetadataJSON(string(metaBytes)).
				SetIPHash(p.IPHash).
				Save(auditCtx)
			if auditErr != nil {
				inTx := ent.TxFromContext(ctx) != nil || (client != nil && c != client)
				if inTx {
					return nil, fmt.Errorf("write auto audit event for %s: %w", action, auditErr)
				}
				logger.Error("failed to write auto audit event after committed mutation",
					zap.String("org_id", orgID),
					zap.String("action", action),
					zap.String("resource_id", resourceID),
					zap.String("request_id", RequestIDFromContext(ctx)),
					zap.String("error", security.RedactSecrets(auditErr.Error())),
				)
			}

			return val, nil
		})
	}
}

func extractAuditIdentifiers(m ent.Mutation, val ent.Value, p Principal) (orgID, resourceID string) {
	switch e := val.(type) {
	case *ent.Organization:
		return e.ID, e.ID
	case *ent.OrgMember:
		return e.OrgID, e.ID
	case *ent.OrgInvite:
		return e.OrgID, e.ID
	case *ent.BrandKit:
		return e.OrgID, e.ID
	case *ent.BillingAccount:
		return e.OrgID, e.ID
	case *ent.ApprovalReview:
		return e.OrgID, e.ID
	case *ent.HandoffPack:
		return e.OrgID, e.ID
	}

	if idGetter, ok := m.(interface{ ID() (string, bool) }); ok {
		if id, exists := idGetter.ID(); exists {
			resourceID = id
		}
	}
	if m.Type() == ent.TypeOrganization {
		orgID = resourceID
	}
	if orgID == "" {
		if raw, ok := m.Field("org_id"); ok {
			if s, ok := raw.(string); ok {
				orgID = strings.TrimSpace(s)
			}
		}
	}
	if orgID == "" {
		if tenantID, ok := resolveEffectiveTenantID(p, m.Type()); ok {
			orgID = tenantID
		}
	}
	return orgID, resourceID
}

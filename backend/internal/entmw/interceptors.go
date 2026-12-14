// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"fmt"
	"strings"
	"time"

	entgo "entgo.io/ent"
	"entgo.io/ent/dialect/sql"
	"go.uber.org/zap"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/intercept"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	defaultQueryLimitFallback = 100
	maxQueryLimitFallback     = 1000
)

func queryMeta(ctx context.Context, q ent.Query) (entityType, op string) {
	if qc := entgo.QueryFromContext(ctx); qc != nil {
		entityType = qc.Type
		op = qc.Op
	}
	if entityType == "" {
		if iq, err := intercept.NewQuery(q); err == nil {
			entityType = iq.Type()
		}
	}
	if entityType == "" {
		entityType = "unknown"
	}
	if op == "" {
		op = "query"
	}
	return entityType, strings.ToLower(op)
}

// ---------------------------------------------------------------------------
// 1. PanicRecoveryInterceptor
// ---------------------------------------------------------------------------

// PanicRecoveryInterceptor recovers panics during Ent query execution, logs
// redacted details, increments dante_ent_panics_total, and returns an error.
func PanicRecoveryInterceptor(logger *zap.Logger) ent.Interceptor {
	return panicRecoveryInterceptorWithMetrics(logger, DefaultMetrics())
}

func panicRecoveryInterceptorWithMetrics(logger *zap.Logger, metrics *Metrics) ent.Interceptor {
	if logger == nil {
		logger = zap.NewNop()
	}
	if metrics == nil {
		metrics = DefaultMetrics()
	}
	return ent.InterceptFunc(func(next ent.Querier) ent.Querier {
		return ent.QuerierFunc(func(ctx context.Context, q ent.Query) (val ent.Value, err error) {
			defer func() {
				if r := recover(); r != nil {
					entityType, op := queryMeta(ctx, q)
					metrics.PanicsTotal.WithLabelValues(entityType, op).Inc()
					safeMsg := security.RedactSecrets(fmt.Sprint(r))
					logger.Error("recovered panic in ent query",
						zap.String("entity", entityType),
						zap.String("op", op),
						zap.String("request_id", RequestIDFromContext(ctx)),
						zap.String("panic", safeMsg),
					)
					err = fmt.Errorf("ent query panic (%s.%s): %s", entityType, op, safeMsg)
					val = nil
				}
			}()
			return next.Query(ctx, q)
		})
	})
}

// ---------------------------------------------------------------------------
// 2. MetricsInterceptor
// ---------------------------------------------------------------------------

// MetricsInterceptor records dante_ent_operations_total{entity,op,status} and
// dante_ent_operation_duration_seconds{entity,op} for every Ent query.
func MetricsInterceptor(metrics *Metrics) ent.Interceptor {
	if metrics == nil {
		metrics = DefaultMetrics()
	}
	return ent.InterceptFunc(func(next ent.Querier) ent.Querier {
		return ent.QuerierFunc(func(ctx context.Context, q ent.Query) (ent.Value, error) {
			start := time.Now()
			val, err := next.Query(ctx, q)
			entityType, op := queryMeta(ctx, q)
			status := "ok"
			if err != nil {
				status = "error"
			}
			metrics.OperationsTotal.WithLabelValues(entityType, op, status).Inc()
			metrics.OperationDuration.WithLabelValues(entityType, op).Observe(time.Since(start).Seconds())
			return val, err
		})
	})
}

// ---------------------------------------------------------------------------
// 3. LoggingAndSlowQueryInterceptor
// ---------------------------------------------------------------------------

// LoggingAndSlowQueryInterceptor logs query execution duration, entity, op,
// request_id, and redacted errors, emitting WARN when duration >= slowThreshold.
func LoggingAndSlowQueryInterceptor(logger *zap.Logger, slowThreshold time.Duration) ent.Interceptor {
	if logger == nil {
		logger = zap.NewNop()
	}
	if slowThreshold <= 0 {
		slowThreshold = defaultSlowQueryThreshold
	}
	return ent.InterceptFunc(func(next ent.Querier) ent.Querier {
		return ent.QuerierFunc(func(ctx context.Context, q ent.Query) (ent.Value, error) {
			start := time.Now()
			val, err := next.Query(ctx, q)
			dur := time.Since(start)
			entityType, op := queryMeta(ctx, q)

			fields := []zap.Field{
				zap.String("entity", entityType),
				zap.String("op", op),
				zap.Duration("duration", dur),
				zap.String("request_id", RequestIDFromContext(ctx)),
			}
			if err != nil {
				fields = append(fields, zap.String("error", security.RedactSecrets(err.Error())))
				logger.Warn("ent query failed", fields...)
			} else if dur >= slowThreshold {
				fields = append(fields, zap.Duration("slow_threshold", slowThreshold))
				logger.Warn("slow ent query", fields...)
			} else {
				logger.Debug("ent query completed", fields...)
			}
			return val, err
		})
	})
}

// ---------------------------------------------------------------------------
// 4. TenantIsolationInterceptor
// ---------------------------------------------------------------------------

// TenantIsolationInterceptor injects WHERE org_id = <principal.OrgID> on all
// tenant-scoped queries (and WHERE id = <principal.OrgID> on Organization queries)
// unless IsTenantIsolationSkipped(ctx) is true.
func TenantIsolationInterceptor() ent.Interceptor {
	return intercept.Func(func(ctx context.Context, q intercept.Query) error {
		if IsTenantIsolationSkipped(ctx) {
			return nil
		}
		entityType := q.Type()
		if qc := entgo.QueryFromContext(ctx); qc != nil && qc.Type != "" {
			entityType = qc.Type
		}
		if entityType == ent.TypeOrganization {
			p, ok := PrincipalFromContext(ctx)
			orgID := strings.TrimSpace(p.OrgID)
			if !ok || orgID == "" {
				return fmt.Errorf("%w: query %s", ErrTenantRequired, entityType)
			}
			q.WhereP(sql.FieldEQ("id", orgID))
			return nil
		}
		if !isTenantScoped(entityType) {
			return nil
		}
		p, ok := PrincipalFromContext(ctx)
		tenantID, hasTenant := resolveEffectiveTenantID(p, entityType)
		if !ok || !hasTenant {
			return fmt.Errorf("%w: query %s", ErrTenantRequired, entityType)
		}
		q.WhereP(sql.FieldEQ("org_id", tenantID))
		return nil
	})
}

// ---------------------------------------------------------------------------
// 5. SoftDeleteInterceptor
// ---------------------------------------------------------------------------

// SoftDeleteInterceptor injects WHERE deleted_at IS NULL on soft-deletable entities
// (Workspace, BrandKit, SyncRecord) unless IsSoftDeleteSkipped(ctx) is true.
func SoftDeleteInterceptor() ent.Interceptor {
	return intercept.Func(func(ctx context.Context, q intercept.Query) error {
		if IsSoftDeleteSkipped(ctx) {
			return nil
		}
		entityType := q.Type()
		if qc := entgo.QueryFromContext(ctx); qc != nil && qc.Type != "" {
			entityType = qc.Type
		}
		if !isSoftDeletable(entityType) {
			return nil
		}
		q.WhereP(sql.FieldIsNull("deleted_at"))
		return nil
	})
}

// ---------------------------------------------------------------------------
// 6. QueryLimitGuardInterceptor
// ---------------------------------------------------------------------------

// QueryLimitGuardInterceptor prevents unbounded collection queries by applying
// defaultLimit when no limit is set and clamping limits above maxLimit.
// Single-row and aggregate operations (Count, Exist, Only, OnlyID, First, FirstID,
// IDs, GroupBy) are left untouched.
func QueryLimitGuardInterceptor(defaultLimit, maxLimit int) ent.Interceptor {
	if defaultLimit <= 0 {
		defaultLimit = defaultQueryLimitFallback
	}
	if maxLimit <= 0 {
		maxLimit = maxQueryLimitFallback
	}
	if defaultLimit > maxLimit {
		defaultLimit = maxLimit
	}

	return intercept.Func(func(ctx context.Context, q intercept.Query) error {
		if IsQueryLimitSkipped(ctx) {
			return nil
		}
		qc := entgo.QueryFromContext(ctx)
		if qc == nil {
			return nil
		}
		switch qc.Op {
		case entgo.OpQueryAll, entgo.OpQuerySelect:
			if qc.Limit == nil {
				q.Limit(defaultLimit)
			} else if *qc.Limit > maxLimit {
				q.Limit(maxLimit)
			}
		}
		return nil
	})
}

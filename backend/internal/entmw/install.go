// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"crypto/sha256"
	"encoding/hex"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/prometheus/client_golang/prometheus"
	"go.uber.org/zap"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

// Config configures the full Ent middleware stack installed by InstallAll.
type Config struct {
	Logger             *zap.Logger
	SlowQueryThreshold time.Duration
	DefaultQueryLimit  int
	MaxQueryLimit      int
	MetricsRegistry    prometheus.Registerer
}

// InstallAll registers all 6 Ent query interceptors and all 13 Ent mutation hooks
// on client in optimal onion order and returns the canonical list of 19 installed
// middleware names.
func InstallAll(client *ent.Client, cfg Config) []string {
	if client == nil {
		return nil
	}

	logger := cfg.Logger
	if logger == nil {
		logger = zap.NewNop()
	}
	slowThreshold := cfg.SlowQueryThreshold
	if slowThreshold <= 0 {
		slowThreshold = defaultSlowQueryThreshold
	}
	defaultLimit := cfg.DefaultQueryLimit
	if defaultLimit <= 0 {
		defaultLimit = defaultQueryLimitFallback
	}
	maxLimit := cfg.MaxQueryLimit
	if maxLimit <= 0 {
		maxLimit = maxQueryLimitFallback
	}

	metrics := NewMetrics(cfg.MetricsRegistry)

	// 6 Query Interceptors (outermost -> innermost):
	// metrics -> logging -> recovery -> tenant isolation -> soft delete -> query limit guard.
	// Panic recovery sits inside metrics & logging so recovered panics increment
	// status="error" metrics and emit structured error logs cleanly.
	client.Intercept(
		MetricsInterceptor(metrics),
		LoggingAndSlowQueryInterceptor(logger, slowThreshold),
		panicRecoveryInterceptorWithMetrics(logger, metrics),
		TenantIsolationInterceptor(),
		SoftDeleteInterceptor(),
		QueryLimitGuardInterceptor(defaultLimit, maxLimit),
	)

	// 13 Mutation Hooks (outermost -> innermost):
	// metrics -> logging -> recovery -> tenant isolation -> RBAC -> input sanitization/quota
	// -> secret firewall -> enterprise NDA -> append-only audit guard -> approval lock guard
	// -> revision & clock skew -> auto audit trail -> soft delete.
	// Note: AutoAuditTrailHook wraps SoftDeleteHook so soft-deletes on audited entities
	// (e.g. BrandKit) are audited once while SoftDeleteHook suppresses duplicate inner-update audits.
	client.Use(
		metricsHookWithMetrics(metrics),
		LoggingAndSlowQueryHook(logger, slowThreshold),
		panicRecoveryHookWithMetrics(logger, metrics),
		TenantIsolationHook(),
		RBACPolicyHook(),
		InputSanitizationAndQuotaHook(),
		SecretFirewallHook(),
		EnterpriseNDAHook(client),
		AppendOnlyAuditGuardHook(),
		ApprovalLockGuardHook(client),
		RevisionAndClockSkewHook(),
		autoAuditTrailHookWithLogger(client, logger),
		SoftDeleteHook(client),
	)

	return []string{
		"interceptor.metrics",
		"interceptor.logging_slow_query",
		"interceptor.panic_recovery",
		"interceptor.tenant_isolation",
		"interceptor.soft_delete",
		"interceptor.query_limit_guard",
		"hook.metrics",
		"hook.logging_slow_query",
		"hook.panic_recovery",
		"hook.tenant_isolation",
		"hook.rbac_policy",
		"hook.input_sanitization_quota",
		"hook.secret_firewall",
		"hook.enterprise_nda",
		"hook.append_only_audit_guard",
		"hook.approval_lock_guard",
		"hook.revision_clock_skew",
		"hook.auto_audit_trail",
		"hook.soft_delete",
	}
}

// HTTPPrincipalMiddleware bridges auth.Principal and sanitized X-Request-ID from incoming HTTP
// requests into the Ent middleware context via WithPrincipal and WithRequestID.
func HTTPPrincipalMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		ctx := r.Context()

		rawReqID := strings.TrimSpace(r.Header.Get("X-Request-ID"))
		if rawReqID == "" {
			rawReqID = RequestIDFromContext(ctx)
		}
		reqID := sanitizeRequestID(rawReqID)
		ctx = WithRequestID(ctx, reqID)

		if ap, ok := auth.PrincipalFromContext(ctx); ok {
			ipHash := auth.ClientIPHashFromContext(ctx)
			if ipHash == "" {
				ipHash = hashClientIP(r)
			}
			ctx = WithPrincipal(ctx, Principal{
				UserID:      ap.UserID,
				Email:       ap.Email,
				OrgID:       ap.OrgID,
				TeamID:      ap.TeamID,
				WorkspaceID: ap.WorkspaceID,
				Role:        ap.Role,
				RequestID:   reqID,
				IPHash:      ipHash,
			})
		}

		next.ServeHTTP(w, r.WithContext(ctx))
	})
}

const maxRequestIDLength = 128

func sanitizeRequestID(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > maxRequestIDLength {
		return uuid.NewString()
	}
	if !isSafeRequestID(trimmed) || security.ContainsSecret(trimmed) {
		return uuid.NewString()
	}
	return trimmed
}

func isSafeRequestID(s string) bool {
	for i := range len(s) {
		c := s[i]
		isAlphaNum := (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9')
		if !isAlphaNum && c != '-' && c != '_' && c != '.' {
			return false
		}
	}
	return true
}

func hashClientIP(r *http.Request) string {
	if r == nil {
		return ""
	}
	raw := strings.TrimSpace(r.RemoteAddr)
	if raw == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(raw); err == nil && host != "" {
		raw = host
	}
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

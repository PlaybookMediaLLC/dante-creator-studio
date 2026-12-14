// Copyright 2018 Stefan Prodan (podinfo SRE foundation).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package grpc

import (
	"context"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"net"
	"strings"
	"time"

	"github.com/google/uuid"
	"github.com/prometheus/client_golang/prometheus"
	"go.uber.org/zap"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	requestIDHeader = "x-request-id"
	maxRequestIDLen = 128
)

type requestIDContextKey struct{}

// RequestIDFromContext returns the request correlation ID attached by the gRPC
// request-ID interceptor, if present.
func RequestIDFromContext(ctx context.Context) string {
	if ctx == nil {
		return ""
	}
	id, _ := ctx.Value(requestIDContextKey{}).(string)
	return id
}

// publicMethods enumerates the exact gRPC full methods permitted without a
// Better Auth JWT bearer token. All other RPCs fail closed with Unauthenticated.
var publicMethods = map[string]struct{}{
	"/grpc.health.v1.Health/Check":                                   {},
	"/grpc.health.v1.Health/Watch":                                   {},
	"/grpc.reflection.v1.ServerReflection/ServerReflectionInfo":      {},
	"/grpc.reflection.v1alpha.ServerReflection/ServerReflectionInfo": {},
	"/dante.studio.v1.StudioService/Version":                         {},
	"/dante.studio.v1.StudioService/Info":                            {},
	"/dante.studio.v1.StudioService/VerifyApprovalLock":              {},
}

func isPublicMethod(fullMethod string) bool {
	_, ok := publicMethods[fullMethod]
	return ok
}

type grpcMetrics struct {
	requestsTotal   *prometheus.CounterVec
	requestDuration *prometheus.HistogramVec
	panicsTotal     *prometheus.CounterVec
}

func newGRPCMetrics(reg prometheus.Registerer) *grpcMetrics {
	if reg == nil {
		reg = prometheus.NewRegistry()
	}

	requestsTotal := registerCounterVec(reg, prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "dante_grpc_requests_total",
		Help: "Total gRPC requests served by method and status code.",
	}, []string{"method", "code"}))

	requestDuration := registerHistogramVec(reg, prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Name:    "dante_grpc_request_duration_seconds",
		Help:    "gRPC request latency distribution in seconds by method.",
		Buckets: prometheus.DefBuckets,
	}, []string{"method"}))

	panicsTotal := registerCounterVec(reg, prometheus.NewCounterVec(prometheus.CounterOpts{
		Name: "dante_grpc_panics_total",
		Help: "Total panics recovered in gRPC handlers by method.",
	}, []string{"method"}))

	return &grpcMetrics{
		requestsTotal:   requestsTotal,
		requestDuration: requestDuration,
		panicsTotal:     panicsTotal,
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

// wrappedServerStream overrides Context() on a grpc.ServerStream so downstream
// stream handlers receive request-ID and authenticated Principal values.
type wrappedServerStream struct {
	grpc.ServerStream
	ctx context.Context
}

func (w *wrappedServerStream) Context() context.Context {
	return w.ctx
}

func unaryPanicRecoveryInterceptor(logger *zap.Logger, m *grpcMetrics) grpc.UnaryServerInterceptor {
	return func(
		ctx context.Context,
		req any,
		info *grpc.UnaryServerInfo,
		handler grpc.UnaryHandler,
	) (resp any, err error) {
		defer func() {
			if rec := recover(); rec != nil {
				m.panicsTotal.WithLabelValues(info.FullMethod).Inc()
				logger.Error("grpc_panic_recovered",
					zap.String("method", info.FullMethod),
					zap.String("request_id", RequestIDFromContext(ctx)),
					zap.String("panic", security.RedactSecrets(fmt.Sprint(rec))),
				)
				err = status.Error(codes.Internal, "internal server error")
			}
		}()
		return handler(ctx, req)
	}
}

func streamPanicRecoveryInterceptor(logger *zap.Logger, m *grpcMetrics) grpc.StreamServerInterceptor {
	return func(
		srv any,
		ss grpc.ServerStream,
		info *grpc.StreamServerInfo,
		handler grpc.StreamHandler,
	) (err error) {
		defer func() {
			if rec := recover(); rec != nil {
				m.panicsTotal.WithLabelValues(info.FullMethod).Inc()
				logger.Error("grpc_stream_panic_recovered",
					zap.String("method", info.FullMethod),
					zap.String("request_id", RequestIDFromContext(ss.Context())),
					zap.String("panic", security.RedactSecrets(fmt.Sprint(rec))),
				)
				err = status.Error(codes.Internal, "internal server error")
			}
		}()
		return handler(srv, ss)
	}
}

func unaryMetricsInterceptor(m *grpcMetrics) grpc.UnaryServerInterceptor {
	return func(
		ctx context.Context,
		req any,
		info *grpc.UnaryServerInfo,
		handler grpc.UnaryHandler,
	) (any, error) {
		start := time.Now()
		resp, err := handler(ctx, req)
		dur := time.Since(start)
		code := status.Code(err).String()
		m.requestsTotal.WithLabelValues(info.FullMethod, code).Inc()
		m.requestDuration.WithLabelValues(info.FullMethod).Observe(dur.Seconds())
		return resp, err
	}
}

func streamMetricsInterceptor(m *grpcMetrics) grpc.StreamServerInterceptor {
	return func(
		srv any,
		ss grpc.ServerStream,
		info *grpc.StreamServerInfo,
		handler grpc.StreamHandler,
	) error {
		start := time.Now()
		err := handler(srv, ss)
		dur := time.Since(start)
		code := status.Code(err).String()
		m.requestsTotal.WithLabelValues(info.FullMethod, code).Inc()
		m.requestDuration.WithLabelValues(info.FullMethod).Observe(dur.Seconds())
		return err
	}
}

func unaryLoggingInterceptor(logger *zap.Logger) grpc.UnaryServerInterceptor {
	return func(
		ctx context.Context,
		req any,
		info *grpc.UnaryServerInfo,
		handler grpc.UnaryHandler,
	) (any, error) {
		reqID := extractOrGenerateRequestID(ctx)
		ctx = context.WithValue(ctx, requestIDContextKey{}, reqID)
		ctx = entmw.WithRequestID(ctx, reqID)
		_ = grpc.SetHeader(ctx, metadata.Pairs(requestIDHeader, reqID))

		start := time.Now()
		resp, err := handler(ctx, req)
		dur := time.Since(start)

		logRPCOutcome(logger, "grpc_unary", info.FullMethod, reqID, dur, err)
		return resp, err
	}
}

func streamLoggingInterceptor(logger *zap.Logger) grpc.StreamServerInterceptor {
	return func(
		srv any,
		ss grpc.ServerStream,
		info *grpc.StreamServerInfo,
		handler grpc.StreamHandler,
	) error {
		ctx := ss.Context()
		reqID := extractOrGenerateRequestID(ctx)
		ctx = context.WithValue(ctx, requestIDContextKey{}, reqID)
		ctx = entmw.WithRequestID(ctx, reqID)
		_ = ss.SetHeader(metadata.Pairs(requestIDHeader, reqID))

		start := time.Now()
		err := handler(srv, &wrappedServerStream{ServerStream: ss, ctx: ctx})
		dur := time.Since(start)

		logRPCOutcome(logger, "grpc_stream", info.FullMethod, reqID, dur, err)
		return err
	}
}

func logRPCOutcome(logger *zap.Logger, kind, fullMethod, reqID string, dur time.Duration, err error) {
	code := status.Code(err)
	fields := []zap.Field{
		zap.String("method", fullMethod),
		zap.String("code", code.String()),
		zap.Duration("duration", dur),
		zap.String("request_id", reqID),
	}
	if err != nil {
		fields = append(fields, zap.String("error", security.RedactSecrets(err.Error())))
	}
	if code == codes.Internal || code == codes.Unknown || code == codes.Unavailable {
		logger.Error(kind, fields...)
		return
	}
	logger.Info(kind, fields...)
}

func unaryAuthInterceptor(verifier auth.TokenVerifier) grpc.UnaryServerInterceptor {
	return func(
		ctx context.Context,
		req any,
		info *grpc.UnaryServerInfo,
		handler grpc.UnaryHandler,
	) (any, error) {
		if isPublicMethod(info.FullMethod) {
			return handler(ctx, req)
		}
		authedCtx, err := authenticateMetadata(ctx, verifier, info.FullMethod)
		if err != nil {
			return nil, err
		}
		return handler(authedCtx, req)
	}
}

func streamAuthInterceptor(verifier auth.TokenVerifier) grpc.StreamServerInterceptor {
	return func(
		srv any,
		ss grpc.ServerStream,
		info *grpc.StreamServerInfo,
		handler grpc.StreamHandler,
	) error {
		if isPublicMethod(info.FullMethod) {
			return handler(srv, ss)
		}
		authedCtx, err := authenticateMetadata(ss.Context(), verifier, info.FullMethod)
		if err != nil {
			return err
		}
		return handler(srv, &wrappedServerStream{ServerStream: ss, ctx: authedCtx})
	}
}

func authenticateMetadata(ctx context.Context, verifier auth.TokenVerifier, fullMethod string) (context.Context, error) {
	if verifier == nil {
		return nil, status.Error(codes.Unauthenticated, "authentication verifier not configured")
	}
	md, ok := metadata.FromIncomingContext(ctx)
	if !ok {
		return nil, status.Error(codes.Unauthenticated, "missing authorization metadata")
	}
	rawToken, ok := extractCredentialFromMetadata(md)
	if !ok {
		return nil, status.Error(codes.Unauthenticated, "missing or invalid bearer token")
	}
	principal, err := verifier.VerifyToken(ctx, rawToken)
	if err != nil {
		switch {
		case errors.Is(err, auth.ErrRevocationStoreUnavailable):
			return nil, status.Error(codes.Unavailable, "revocation_store_unavailable")
		case errors.Is(err, auth.ErrMFARequired):
			return nil, status.Error(codes.PermissionDenied, "mfa_required")
		case errors.Is(err, auth.ErrSSORequired):
			return nil, status.Error(codes.PermissionDenied, "sso_required")
		case errors.Is(err, auth.ErrMembershipRevoked):
			return nil, status.Error(codes.PermissionDenied, "membership_revoked")
		case errors.Is(err, auth.ErrCrossTenantWorkspace):
			return nil, status.Error(codes.PermissionDenied, "cross_tenant_workspace")
		case errors.Is(err, auth.ErrInsufficientScope):
			return nil, status.Error(codes.PermissionDenied, "insufficient_scope")
		default:
			return nil, status.Error(codes.Unauthenticated, "invalid or expired token")
		}
	}
	if err := authorizeAPIKeyForGRPCMethod(principal, fullMethod); err != nil {
		return nil, err
	}
	ctx = auth.WithPrincipal(ctx, principal)
	ctx = entmw.WithPrincipal(ctx, entmw.Principal{
		UserID:      principal.UserID,
		Email:       principal.Email,
		OrgID:       principal.OrgID,
		TeamID:      principal.TeamID,
		WorkspaceID: principal.WorkspaceID,
		Role:        principal.Role,
		RequestID:   RequestIDFromContext(ctx),
		IPHash:      hashPeerIP(ctx),
	})
	return ctx, nil
}

func authorizeAPIKeyForGRPCMethod(p auth.Principal, fullMethod string) error {
	if !p.IsAPIKey {
		return nil
	}
	if len(p.Scopes) == 0 {
		return status.Error(codes.PermissionDenied, "insufficient_scope")
	}
	switch fullMethod {
	case "/dante.studio.v1.StudioService/CheckOrgPolicy",
		"/dante.studio.v1.StudioService/GetQuotaStatus":
		if p.HasScope("scripts:read") {
			return nil
		}
		return status.Error(codes.PermissionDenied, "insufficient_scope")
	default:
		return status.Error(codes.PermissionDenied, "insufficient_scope")
	}
}

func hashPeerIP(ctx context.Context) string {
	p, ok := peer.FromContext(ctx)
	if !ok || p == nil || p.Addr == nil {
		return ""
	}
	raw := strings.TrimSpace(p.Addr.String())
	if raw == "" {
		return ""
	}
	if host, _, err := net.SplitHostPort(raw); err == nil && host != "" {
		raw = host
	}
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func extractCredentialFromMetadata(md metadata.MD) (string, bool) {
	if vals := md.Get("authorization"); len(vals) > 0 && strings.TrimSpace(vals[0]) != "" {
		raw := strings.TrimSpace(vals[0])
		parts := strings.SplitN(raw, " ", 2)
		if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") {
			return "", false
		}
		tok := strings.TrimSpace(parts[1])
		if tok == "" || strings.ContainsAny(tok, " \t\r\n") {
			return "", false
		}
		return tok, true
	}
	if vals := md.Get("x-api-key"); len(vals) > 0 {
		tok := strings.TrimSpace(vals[0])
		if !strings.HasPrefix(tok, auth.APIKeyPrefix) || strings.ContainsAny(tok, " \t\r\n") {
			return "", false
		}
		return tok, true
	}
	return "", false
}

func extractOrGenerateRequestID(ctx context.Context) string {
	if md, ok := metadata.FromIncomingContext(ctx); ok {
		for _, v := range md.Get(requestIDHeader) {
			trimmed := strings.TrimSpace(v)
			if trimmed == "" || len(trimmed) > maxRequestIDLen {
				continue
			}
			if !strings.ContainsAny(trimmed, "\r\n\t ") && !security.ContainsSecret(trimmed) {
				return trimmed
			}
		}
	}
	return uuid.NewString()
}

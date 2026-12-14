// Copyright 2018 Stefan Prodan (podinfo SRE spine).
// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package http

import (
	"bufio"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"net/http"
	"strconv"
	"strings"
	"sync/atomic"
	"time"

	"github.com/gorilla/mux"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/prometheus/client_golang/prometheus/promhttp"
	"go.uber.org/zap"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/director"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/handoff"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

const maxHTTPRequestIDLen = 128

// Config holds HTTP server and SaaS dependency wiring for dante-api.
type Config struct {
	Host                 string
	Port                 string
	ReadTimeout          time.Duration
	WriteTimeout         time.Duration
	IdleTimeout          time.Duration
	Verifier             auth.TokenVerifier
	AuthWebhookHandler   http.Handler
	OrgService           *org.Service
	BillingService       *billing.Service
	AIProxyHandler       *aiproxy.Handler
	SyncStore            dantesync.Store
	ReviewStore          reviews.Store
	HandoffStore         handoff.Store
	HandoffR2Config      handoff.R2Config
	DirectorHub          *director.Hub
	EntMiddlewares       []string
	CORSAllowedOrigins    []string
	TrustedProxyCIDRs     []string
	TrustCloudflareHeader bool
	MetricsToken          string
	RateLimitConfig      *RateLimitConfig
	DisableRateLimit     bool
	PrometheusRegisterer prometheus.Registerer
	PrometheusGatherer   prometheus.Gatherer
}

// Server wraps the hardened Gorilla Mux router with podinfo's Prometheus RED metrics,
// healthz/readyz probes, secret-redacting zap request logging, and all 7 Dante SaaS modules.
// All unsafe stock podinfo demo/chaos routes (/env, /panic, /delay, /echo, /store, /token, /status)
// are permanently removed.
type Server struct {
	router        *mux.Router
	handler       http.Handler
	logger        *zap.Logger
	config        Config
	proxyResolver *TrustedProxyResolver
	rateLimiter   *rateLimiter
	healthy       int32
	ready         int32
	reqCounter    *prometheus.CounterVec
	reqDuration   *prometheus.HistogramVec
}

func NewServer(cfg Config, logger *zap.Logger) *Server {
	if logger == nil {
		logger = zap.NewNop()
	}
	if cfg.ReadTimeout <= 0 {
		cfg.ReadTimeout = 30 * time.Second
	}
	if cfg.WriteTimeout <= 0 {
		cfg.WriteTimeout = 100 * time.Second
	}
	if cfg.IdleTimeout <= 0 {
		cfg.IdleTimeout = 120 * time.Second
	}

	reg := cfg.PrometheusRegisterer
	gath := cfg.PrometheusGatherer
	if reg == nil || gath == nil {
		custom := prometheus.NewRegistry()
		reg = custom
		gath = custom
	}

	reqCounter := prometheus.NewCounterVec(prometheus.CounterOpts{
		Namespace: "dante_api",
		Name:      "http_requests_total",
		Help:      "Total HTTP requests served by dante-api.",
	}, []string{"method", "status"})
	reqDuration := prometheus.NewHistogramVec(prometheus.HistogramOpts{
		Namespace: "dante_api",
		Name:      "http_request_duration_seconds",
		Help:      "HTTP request latency distribution in seconds.",
		Buckets:   prometheus.DefBuckets,
	}, []string{"method", "route"})
	reg.MustRegister(reqCounter, reqDuration)

	proxyResolver, err := NewTrustedProxyResolver(cfg.TrustedProxyCIDRs)
	if err != nil {
		logger.Warn("Invalid trusted proxy CIDR configuration; ignoring proxy forwarding headers", zap.Error(err))
		proxyResolver = &TrustedProxyResolver{}
	}
	proxyResolver.TrustCloudflareHeader = cfg.TrustCloudflareHeader

	var rl *rateLimiter
	if !cfg.DisableRateLimit {
		rlCfg := RateLimitConfig{
			ProxyResolver:     proxyResolver,
			MetricsRegisterer: reg,
		}
		if cfg.RateLimitConfig != nil {
			rlCfg = *cfg.RateLimitConfig
			if rlCfg.ProxyResolver == nil {
				rlCfg.ProxyResolver = proxyResolver
			}
			if rlCfg.MetricsRegisterer == nil {
				rlCfg.MetricsRegisterer = reg
			}
		}
		rl = newRateLimiter(rlCfg)
	}

	s := &Server{
		router:        mux.NewRouter().StrictSlash(false),
		logger:        logger,
		config:        cfg,
		proxyResolver: proxyResolver,
		rateLimiter:   rl,
		healthy:       1,
		ready:         1,
		reqCounter:    reqCounter,
		reqDuration:   reqDuration,
	}
	s.registerRoutes(gath)

	var root http.Handler = s.router
	root = MaxBodyBytesMiddleware()(root)
	if s.rateLimiter != nil {
		root = s.rateLimiter.middleware()(root)
	}
	root = CSRFMiddleware(cfg.CORSAllowedOrigins)(root)
	root = CORSMiddleware(cfg.CORSAllowedOrigins)(root)

	// Wrap the root router externally so 403/404/405/413/429 responses and recovered panics always
	// receive full security headers, Prometheus RED metrics (including status=500), and
	// secret-redacted structured logs.
	s.handler = s.securityHeadersMiddleware(s.observabilityMiddleware(s.recoveryMiddleware(root)))
	return s
}

func (s *Server) Router() http.Handler {
	return s.handler
}

func (s *Server) HealthStatePointers() (*int32, *int32) {
	return &s.healthy, &s.ready
}

func (s *Server) ListenAndServe() *http.Server {
	port := strings.TrimSpace(s.config.Port)
	if port == "" {
		port = "9898"
	}
	addr := net.JoinHostPort(strings.TrimSpace(s.config.Host), port)
	srv := &http.Server{
		Addr:              addr,
		Handler:           s.handler,
		ReadHeaderTimeout: 10 * time.Second,
		ReadTimeout:       s.config.ReadTimeout,
		WriteTimeout:      s.config.WriteTimeout,
		IdleTimeout:       s.config.IdleTimeout,
		MaxHeaderBytes:    1 << 20, // 1 MiB
	}
	go func() {
		s.logger.Info("Starting dante-api HTTP server", zap.String("addr", addr), zap.String("version", version.VERSION))
		if err := srv.ListenAndServe(); err != nil && !errors.Is(err, http.ErrServerClosed) {
			s.logger.Fatal("dante-api HTTP server failed", zap.Error(err))
		}
	}()
	return srv
}

type statusCaptureWriter struct {
	http.ResponseWriter
	status      int
	wroteHeader bool
}

func (w *statusCaptureWriter) WriteHeader(code int) {
	if !w.wroteHeader {
		w.status = code
		w.wroteHeader = true
	}
	w.ResponseWriter.WriteHeader(code)
}

func (w *statusCaptureWriter) Write(b []byte) (int, error) {
	if !w.wroteHeader {
		w.status = http.StatusOK
		w.wroteHeader = true
	}
	return w.ResponseWriter.Write(b)
}

// Hijack delegates to the underlying http.Hijacker so WebSocket upgrades are
// observed without bypassing middleware.
func (w *statusCaptureWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	hj, ok := w.ResponseWriter.(http.Hijacker)
	if !ok {
		return nil, nil, errors.New("underlying ResponseWriter does not support Hijack")
	}
	if !w.wroteHeader {
		w.status = http.StatusSwitchingProtocols
		w.wroteHeader = true
	}
	return hj.Hijack()
}

// Flush delegates to the underlying http.Flusher for streaming responses.
func (w *statusCaptureWriter) Flush() {
	if fl, ok := w.ResponseWriter.(http.Flusher); ok {
		fl.Flush()
	}
}

// Unwrap exposes the underlying http.ResponseWriter for http.ResponseController.
func (w *statusCaptureWriter) Unwrap() http.ResponseWriter {
	return w.ResponseWriter
}

func (s *Server) registerRoutes(gatherer prometheus.Gatherer) {
	// Hardened podinfo SRE probes & Prometheus metrics (ZERO demo/chaos endpoints)
	s.router.HandleFunc("/healthz", s.healthzHandler).Methods(http.MethodGet)
	s.router.HandleFunc("/readyz", s.readyzHandler).Methods(http.MethodGet)
	s.router.HandleFunc("/version", s.versionHandler).Methods(http.MethodGet)
	metricsHandler := MetricsAuthMiddleware(s.config.MetricsToken)(
		promhttp.HandlerFor(gatherer, promhttp.HandlerOpts{EnableOpenMetrics: true}),
	)
	s.router.Handle("/metrics", metricsHandler).Methods(http.MethodGet)

	// Better Auth signed lifecycle webhook for instant session/token/API-key revocation
	if s.config.AuthWebhookHandler != nil {
		s.router.Handle("/v1/internal/auth/events", s.config.AuthWebhookHandler).Methods(http.MethodPost)
	}

	requireAuth := auth.RequireAuth(s.config.Verifier)
	// Attach the trusted-proxy-derived client IP hash and bridge verified auth.Principal into
	// entmw.Principal AFTER RequireAuth succeeds so Ent tenant isolation, RBAC, and audit
	// middleware always observe the caller identity and trusted client IP hash.
	authMW := func(next http.Handler) http.Handler {
		return requireAuth(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if p, ok := auth.PrincipalFromContext(r.Context()); ok {
				if s.rateLimiter != nil && strings.TrimSpace(p.UserID) != "" {
					if !s.rateLimiter.enforceUser(w, p.UserID) {
						return
					}
				}
				if err := authorizeAPIKeyForHTTPRequest(p, r); err != nil {
					errCode := "insufficient_scope"
					errMsg := "api key is not authorized for this endpoint"
					if errors.Is(err, auth.ErrCrossTenantWorkspace) {
						errCode = "cross_tenant_workspace"
						errMsg = "api key is not authorized for this organization"
					}
					writeJSON(w, http.StatusForbidden, map[string]string{
						"error":   errCode,
						"message": errMsg,
					})
					return
				}
			}
			if ipHash := s.proxyResolver.HashClientIP(r); ipHash != "" {
				r = r.WithContext(auth.WithClientIPHash(r.Context(), ipHash))
			}
			entmw.HTTPPrincipalMiddleware(next).ServeHTTP(w, r)
		}))
	}

	// Helper extracting verified Better Auth Principal from bearer header or context and
	// propagating both auth.Principal and entmw.Principal onto r.Context() for downstream
	// domain stores and Ent middleware.
	attachPrincipals := func(r *http.Request, p auth.Principal) {
		ctx := r.Context()
		if _, ok := auth.PrincipalFromContext(ctx); !ok {
			ctx = auth.WithPrincipal(ctx, p)
		}
		reqID := sanitizeRequestID(r.Header.Get("X-Request-ID"))
		if reqID == "" {
			reqID = entmw.RequestIDFromContext(ctx)
		}
		if reqID != "" {
			ctx = entmw.WithRequestID(ctx, reqID)
		}
		ipHash := s.proxyResolver.HashClientIP(r)
		if ipHash != "" {
			ctx = auth.WithClientIPHash(ctx, ipHash)
		}
		if _, ok := entmw.PrincipalFromContext(ctx); !ok {
			ctx = entmw.WithPrincipal(ctx, entmw.Principal{
				UserID:      p.UserID,
				Email:       p.Email,
				OrgID:       p.OrgID,
				TeamID:      p.TeamID,
				WorkspaceID: p.WorkspaceID,
				Role:        p.Role,
				RequestID:   reqID,
				IPHash:      ipHash,
			})
		}
		*r = *r.WithContext(ctx)
	}

	resolvePrincipal := func(r *http.Request) (auth.Principal, error) {
		if p, ok := auth.PrincipalFromContext(r.Context()); ok {
			if err := authorizeAPIKeyForHTTPRequest(p, r); err != nil {
				return auth.Principal{}, err
			}
			attachPrincipals(r, p)
			return p, nil
		}
		if s.config.Verifier == nil {
			return auth.Principal{}, auth.ErrMalformedToken
		}
		tok, ok := auth.ExtractCredential(r)
		if !ok {
			return auth.Principal{}, auth.ErrMalformedToken
		}
		p, err := s.config.Verifier.VerifyToken(r.Context(), tok)
		if err != nil {
			return auth.Principal{}, err
		}
		if err := authorizeAPIKeyForHTTPRequest(p, r); err != nil {
			return auth.Principal{}, err
		}
		attachPrincipals(r, p)
		return p, nil
	}

	// 1. Organization, RBAC, NDA Policy, Brand Kits & Immutable Audit Log
	if s.config.OrgService != nil {
		orgHandler := org.NewHandler(s.config.OrgService)
		orgHandler.RegisterRoutes(s.router, authMW)
	}

	// 2. Anti-Dark-Pattern Billing (Stripe HMAC, StoreKit 2, 14-day Self-Serve Refunds, Checkout & Portal)
	if s.config.BillingService != nil {
		billingRouter := s.router
		if s.config.Verifier != nil {
			billingSub := s.router.NewRoute().Subrouter()
			billingSub.Use(func(next http.Handler) http.Handler {
				return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					if strings.HasPrefix(cleanRequestPath(r.URL.Path), "/v1/billing/webhooks/") {
						next.ServeHTTP(w, r)
						return
					}
					authMW(next).ServeHTTP(w, r)
				})
			})
			billingRouter = billingSub
		}
		billing.RegisterRoutes(billingRouter, s.config.BillingService, func(r *http.Request) (billing.PrincipalInfo, bool) {
			p, err := resolvePrincipal(r)
			if err != nil {
				return billing.PrincipalInfo{}, false
			}
			return billing.PrincipalInfo{
				UserID: p.UserID,
				OrgID:  p.OrgID,
				Role:   string(p.Role),
				Email:  p.Email,
			}, true
		})
	}

	// 3. Anti-"AI Casino" ACID Gemini Streaming Proxy
	if s.config.AIProxyHandler != nil {
		if s.config.Verifier != nil {
			aiSub := s.router.NewRoute().Subrouter()
			aiSub.Use(authMW)
			s.config.AIProxyHandler.RegisterRoutes(aiSub)
		} else {
			s.config.AIProxyHandler.RegisterRoutes(s.router)
		}
	}

	// 4. Cross-Device Delta Sync + INV-17 Secret Firewall + Fail-Closed Live NDA Guard
	if s.config.SyncStore != nil {
		syncHandler := dantesync.NewHandler(s.config.SyncStore, func(r *http.Request) (dantesync.Principal, error) {
			p, err := resolvePrincipal(r)
			if err != nil {
				if isAuthPolicyError(err) {
					return dantesync.Principal{}, fmt.Errorf("%w: %w", dantesync.ErrForbidden, err)
				}
				return dantesync.Principal{}, errors.New("unauthorized")
			}
			wsID := p.WorkspaceID
			if wsID == "" {
				wsID = p.OrgID
			}
			return dantesync.Principal{
				UserID:              p.UserID,
				WorkspaceID:         wsID,
				OrgID:               p.OrgID,
				Role:                resolveDomainRoleForWorkspace(p, wsID),
				EnforceLocalOnlyNDA: p.EnforceLocalOnlyNDA,
			}, nil
		})
		if s.config.OrgService != nil {
			orgSvc := s.config.OrgService
			syncHandler.SetNDAPolicyChecker(func(ctx context.Context, workspaceID string) (bool, error) {
				return orgSvc.IsLocalOnlyNDAEnabledForWorkspace(ctx, workspaceID)
			})
		}
		if s.config.Verifier != nil {
			syncSub := s.router.NewRoute().Subrouter()
			syncSub.Use(authMW)
			syncHandler.RegisterRoutes(syncSub)
		} else {
			syncHandler.RegisterRoutes(s.router)
		}
	}

	// 5. Cryptographic Client Approval Links & Certificates
	if s.config.ReviewStore != nil {
		revHandler := reviews.NewHandler(s.config.ReviewStore, func(r *http.Request) (reviews.Principal, error) {
			p, err := resolvePrincipal(r)
			if err != nil {
				if isAuthPolicyError(err) {
					return reviews.Principal{}, fmt.Errorf("%w: %w", reviews.ErrForbidden, err)
				}
				return reviews.Principal{}, errors.New("unauthorized")
			}
			wsID := p.WorkspaceID
			if wsID == "" {
				wsID = p.OrgID
			}
			return reviews.Principal{
				UserID:      p.UserID,
				WorkspaceID: wsID,
				DisplayName: p.Email,
				Email:       p.Email,
				Role:        resolveDomainRoleForWorkspace(p, wsID),
			}, nil
		})
		reviewsRouter := s.router
		if s.config.Verifier != nil {
			revSub := s.router.NewRoute().Subrouter()
			revSub.Use(func(next http.Handler) http.Handler {
				return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					cleanPath := cleanRequestPath(r.URL.Path)
					isAuthedReviewRoute := cleanPath == "/v1/reviews" ||
						(strings.HasPrefix(cleanPath, "/v1/reviews/") && r.Method == http.MethodDelete)
					if !isAuthedReviewRoute {
						next.ServeHTTP(w, r)
						return
					}
					authMW(next).ServeHTTP(w, r)
				})
			})
			reviewsRouter = revSub
		}
		revHandler.RegisterRoutes(reviewsRouter)
	}

	// 6. Zero-Drift Editor Handoff Packs (R2 SigV4 + 30d Expiry + NDA Guard)
	if s.config.HandoffStore != nil {
		hoHandler := handoff.NewHandler(s.config.HandoffStore, s.config.HandoffR2Config, func(r *http.Request) (handoff.Principal, error) {
			p, err := resolvePrincipal(r)
			if err != nil {
				if isAuthPolicyError(err) {
					return handoff.Principal{}, fmt.Errorf("%w: %w", handoff.ErrForbidden, err)
				}
				return handoff.Principal{}, errors.New("unauthorized")
			}
			wsID := p.WorkspaceID
			if wsID == "" {
				wsID = p.OrgID
			}
			return handoff.Principal{
				UserID:                p.UserID,
				WorkspaceID:           wsID,
				Role:                  resolveDomainRoleForWorkspace(p, wsID),
				EnforceLocalOnlyMedia: p.EnforceLocalOnlyNDA,
			}, nil
		})
		if s.config.OrgService != nil {
			orgSvc := s.config.OrgService
			hoHandler.SetNDAPolicyChecker(func(ctx context.Context, workspaceID string) (bool, error) {
				return orgSvc.IsLocalOnlyNDAEnabledForWorkspace(ctx, workspaceID)
			})
		}
		handoffRouter := s.router
		if s.config.Verifier != nil {
			hoSub := s.router.NewRoute().Subrouter()
			hoSub.Use(func(next http.Handler) http.Handler {
				return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					cleanPath := cleanRequestPath(r.URL.Path)
					isAuthedHandoffRoute := cleanPath == "/v1/handoff" ||
						(strings.HasPrefix(cleanPath, "/v1/handoff/") && r.Method == http.MethodDelete)
					if !isAuthedHandoffRoute {
						next.ServeHTTP(w, r)
						return
					}
					authMW(next).ServeHTTP(w, r)
				})
			})
			handoffRouter = hoSub
		}
		hoHandler.RegisterRoutes(handoffRouter)
	}

	// 7. Multi-Pod Remote Internet Director WebSocket Hub (Redis Pub/Sub)
	if s.config.DirectorHub != nil {
		dirHandler := director.NewHandler(s.config.DirectorHub, func(r *http.Request) (director.Principal, error) {
			p, err := resolvePrincipal(r)
			if err != nil {
				if isAuthPolicyError(err) {
					return director.Principal{}, fmt.Errorf("%w: %w", director.ErrForbidden, err)
				}
				return director.Principal{}, errors.New("unauthorized")
			}
			wsID := p.WorkspaceID
			if wsID == "" {
				wsID = p.OrgID
			}
			return director.Principal{
				UserID:      p.UserID,
				WorkspaceID: wsID,
				Role:        resolveDomainRoleForWorkspace(p, wsID),
			}, nil
		})
		dirHandler.SetClientIPExtractor(s.proxyResolver.ClientIP)
		dirHandler.SetAllowedOrigins(s.config.CORSAllowedOrigins)
		directorRouter := s.router
		if s.config.Verifier != nil {
			dirSub := s.router.NewRoute().Subrouter()
			dirSub.Use(func(next http.Handler) http.Handler {
				return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
					cleanPath := cleanRequestPath(r.URL.Path)
					if cleanPath == "/v1/director/rooms" && r.Method == http.MethodPost {
						authMW(next).ServeHTTP(w, r)
						return
					}
					next.ServeHTTP(w, r)
				})
			})
			directorRouter = dirSub
		}
		dirHandler.RegisterRoutes(directorRouter)
	}
}

func resolveDomainRoleForWorkspace(p auth.Principal, wsID string) string {
	uid := strings.TrimSpace(p.UserID)
	if strings.TrimSpace(p.OrgID) == "" && uid != "" && wsID == "personal:"+uid {
		return string(auth.RoleOwner)
	}
	return string(p.Role)
}

func isAuthPolicyError(err error) bool {
	return errors.Is(err, auth.ErrMFARequired) ||
		errors.Is(err, auth.ErrSSORequired) ||
		errors.Is(err, auth.ErrMembershipRevoked) ||
		errors.Is(err, auth.ErrCrossTenantWorkspace) ||
		errors.Is(err, auth.ErrInsufficientScope)
}

func isAPIKeyHardDeniedRoute(method, cleanPath string) bool {
	if method != http.MethodGet {
		if cleanPath == "/v1/orgs" || strings.HasPrefix(cleanPath, "/v1/orgs/") {
			return true
		}
		if strings.HasPrefix(cleanPath, "/v1/billing/") && !strings.HasPrefix(cleanPath, "/v1/billing/webhooks/") {
			return true
		}
	}
	return false
}

func authorizeAPIKeyForHTTPRequest(p auth.Principal, r *http.Request) error {
	if !p.IsAPIKey {
		return nil
	}
	if len(p.Scopes) == 0 {
		return auth.ErrInsufficientScope
	}

	method := strings.ToUpper(strings.TrimSpace(r.Method))
	cleanPath := cleanRequestPath(r.URL.Path)

	if isAPIKeyHardDeniedRoute(method, cleanPath) {
		return auth.ErrInsufficientScope
	}

	switch {
	case cleanPath == "/v1/sync" && method == http.MethodGet:
		if p.HasScope("scripts:read") || p.HasScope("scripts:write") {
			return nil
		}
		return auth.ErrInsufficientScope
	case cleanPath == "/v1/sync" && method == http.MethodPost:
		if p.HasScope("scripts:write") {
			return nil
		}
		return auth.ErrInsufficientScope

	case cleanPath == "/v1/reviews" && method == http.MethodGet:
		if p.HasScope("scripts:read") {
			return nil
		}
		return auth.ErrInsufficientScope
	case (cleanPath == "/v1/reviews" && method == http.MethodPost) ||
		(strings.HasPrefix(cleanPath, "/v1/reviews/") && method == http.MethodDelete):
		if p.HasScope("scripts:write") {
			return nil
		}
		return auth.ErrInsufficientScope

	case (cleanPath == "/v1/orgs" || strings.HasPrefix(cleanPath, "/v1/orgs/")) && method == http.MethodGet:
		keyOrgID := strings.TrimSpace(p.OrgID)
		if keyOrgID == "" {
			return auth.ErrCrossTenantWorkspace
		}
		if strings.HasPrefix(cleanPath, "/v1/orgs/") {
			rest := strings.TrimPrefix(cleanPath, "/v1/orgs/")
			targetOrgID, subPath, _ := strings.Cut(rest, "/")
			if strings.TrimSpace(targetOrgID) == "" || targetOrgID != keyOrgID {
				return auth.ErrCrossTenantWorkspace
			}
			if subPath == "audit-logs" || strings.HasPrefix(subPath, "audit-logs/") {
				return auth.ErrInsufficientScope
			}
		}
		if p.HasScope("scripts:read") {
			return nil
		}
		return auth.ErrInsufficientScope

	case cleanPath == "/v1/billing/status" && method == http.MethodGet:
		if p.HasScope("scripts:read") {
			return nil
		}
		return auth.ErrInsufficientScope

	case cleanPath == "/v1/ai/status" && method == http.MethodGet:
		if p.HasScope("scripts:read") {
			return nil
		}
		return auth.ErrInsufficientScope
	case strings.HasPrefix(cleanPath, "/v1/ai/") && method == http.MethodPost:
		if p.HasScope("scripts:write") {
			return nil
		}
		return auth.ErrInsufficientScope

	case cleanPath == "/v1/director/rooms" && method == http.MethodPost:
		if p.HasScope("director:control") {
			return nil
		}
		return auth.ErrInsufficientScope

	case (cleanPath == "/v1/handoff" && method == http.MethodPost) ||
		(strings.HasPrefix(cleanPath, "/v1/handoff/") && method == http.MethodDelete):
		if p.HasScope("handoff:export") {
			return nil
		}
		return auth.ErrInsufficientScope

	default:
		return auth.ErrInsufficientScope
	}
}

func (s *Server) recoveryMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		defer func() {
			if rec := recover(); rec != nil {
				s.logger.Error("http_panic_recovered",
					zap.String("method", r.Method),
					zap.String("route", s.resolveRouteTemplate(r)),
					zap.String("request_id", sanitizeRequestID(r.Header.Get("X-Request-ID"))),
					zap.String("panic", security.RedactSecrets(fmt.Sprint(rec))),
				)
				writeJSON(w, http.StatusInternalServerError, map[string]string{
					"error":   "internal_server_error",
					"message": "internal server error",
				})
			}
		}()
		next.ServeHTTP(w, r)
	})
}

type defaultCSPWriter struct {
	http.ResponseWriter
	wroteHeader bool
}

func (w *defaultCSPWriter) ensureDefaultHeaders() {
	if w.wroteHeader {
		return
	}
	w.wroteHeader = true
	if w.Header().Get("Content-Security-Policy") == "" {
		w.Header().Set("Content-Security-Policy", "default-src 'none'; frame-ancestors 'none'")
	}
}

func (w *defaultCSPWriter) WriteHeader(code int) {
	w.ensureDefaultHeaders()
	w.ResponseWriter.WriteHeader(code)
}

func (w *defaultCSPWriter) Write(b []byte) (int, error) {
	w.ensureDefaultHeaders()
	return w.ResponseWriter.Write(b)
}

func (w *defaultCSPWriter) Hijack() (net.Conn, *bufio.ReadWriter, error) {
	hj, ok := w.ResponseWriter.(http.Hijacker)
	if !ok {
		return nil, nil, errors.New("underlying ResponseWriter does not support Hijack")
	}
	w.wroteHeader = true
	return hj.Hijack()
}

func (w *defaultCSPWriter) Flush() {
	if fl, ok := w.ResponseWriter.(http.Flusher); ok {
		fl.Flush()
	}
}

func (w *defaultCSPWriter) Unwrap() http.ResponseWriter {
	return w.ResponseWriter
}

func (s *Server) securityHeadersMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		w.Header().Set("X-Content-Type-Options", "nosniff")
		w.Header().Set("Referrer-Policy", "no-referrer")
		w.Header().Set("Strict-Transport-Security", "max-age=63072000; includeSubDomains; preload")
		w.Header().Set("X-Frame-Options", "DENY")
		w.Header().Set("Permissions-Policy", "camera=(), microphone=(), geolocation=()")
		if w.Header().Get("Cache-Control") == "" {
			w.Header().Set("Cache-Control", "no-store")
		}
		dw := &defaultCSPWriter{ResponseWriter: w}
		next.ServeHTTP(dw, r)
	})
}

func (s *Server) resolveRouteTemplate(r *http.Request) string {
	if cur := mux.CurrentRoute(r); cur != nil {
		if tpl, err := cur.GetPathTemplate(); err == nil && tpl != "" {
			return tpl
		}
	}
	var match mux.RouteMatch
	if s.router.Match(r, &match) && match.Route != nil {
		if tpl, err := match.Route.GetPathTemplate(); err == nil && tpl != "" {
			return tpl
		}
	}
	if errors.Is(match.MatchErr, mux.ErrMethodMismatch) {
		return "method_not_allowed"
	}
	return "not_found"
}

func (s *Server) observabilityMiddleware(next http.Handler) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		start := time.Now()
		cw := &statusCaptureWriter{ResponseWriter: w, status: http.StatusOK}
		next.ServeHTTP(cw, r)
		dur := time.Since(start)
		route := s.resolveRouteTemplate(r)
		s.reqCounter.WithLabelValues(r.Method, strconv.Itoa(cw.status)).Inc()
		s.reqDuration.WithLabelValues(r.Method, route).Observe(dur.Seconds())
		// Log ONLY the matched route template (never raw r.URL.Path) so capability tokens
		// in /v1/reviews/{token} or /v1/handoff/{token} are never written to structured logs.
		s.logger.Info("http_request",
			zap.String("method", r.Method),
			zap.String("route", route),
			zap.Int("status", cw.status),
			zap.Duration("duration", dur),
			zap.String("request_id", sanitizeRequestID(r.Header.Get("X-Request-ID"))),
		)
	})
}

func sanitizeRequestID(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || len(trimmed) > maxHTTPRequestIDLen {
		return ""
	}
	if security.ContainsSecret(trimmed) {
		return ""
	}
	for _, r := range trimmed {
		if !((r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '-' || r == '_' || r == '.' || r == ':') {
			return ""
		}
	}
	return trimmed
}

func (s *Server) healthzHandler(w http.ResponseWriter, _ *http.Request) {
	if atomic.LoadInt32(&s.healthy) == 1 {
		writeJSON(w, http.StatusOK, map[string]string{"status": "OK"})
		return
	}
	writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "unhealthy"})
}

func (s *Server) readyzHandler(w http.ResponseWriter, _ *http.Request) {
	if atomic.LoadInt32(&s.ready) == 1 {
		writeJSON(w, http.StatusOK, map[string]string{"status": "OK"})
		return
	}
	writeJSON(w, http.StatusServiceUnavailable, map[string]string{"status": "not ready"})
}

func (s *Server) versionHandler(w http.ResponseWriter, _ *http.Request) {
	writeJSON(w, http.StatusOK, map[string]any{
		"service":         "dante-api",
		"version":         version.VERSION,
		"commit":          version.REVISION,
		"ent_middlewares": s.config.EntMiddlewares,
	})
}

func writeJSON(w http.ResponseWriter, code int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.WriteHeader(code)
	_ = json.NewEncoder(w).Encode(payload)
}

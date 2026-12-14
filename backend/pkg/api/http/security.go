// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package http

import (
	"container/list"
	"crypto/sha256"
	"encoding/hex"
	"errors"
	"fmt"
	"math"
	"net"
	"net/http"
	"net/netip"
	"net/url"
	"path"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/prometheus/client_golang/prometheus"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	defaultAllowedOrigin = "https://creators.usedante.app"

	defaultPublicRatePerMin          = 30.0
	defaultPublicBurst               = 15
	defaultAPIRatePerMin             = 240.0
	defaultAPIBurst                  = 60
	defaultInternalWebhookRatePerMin = 3000.0
	defaultInternalWebhookBurst      = 300
	defaultRateLimitMaxKeys          = 10_000
	rateLimitIdleEvictAge            = 10 * time.Minute

	maxBodyBytesDefault = 1 << 20   // 1 MiB
	maxBodyBytesHandoff = 3 << 20   // 3 MiB (/v1/handoff inline pack + JSON envelope)
	maxBodyBytesLarge   = 12 << 20  // 12 MiB (/v1/ai/image, /v1/sync)
	maxBodyBytesWebhook = 256 << 10 // 256 KiB (webhooks)
)

// TrustedProxyResolver extracts the real client IP address from X-Forwarded-For (and
// optionally CF-Connecting-IP when TrustCloudflareHeader is explicitly enabled)
// ONLY when r.RemoteAddr belongs to an explicitly trusted proxy CIDR.
type TrustedProxyResolver struct {
	trusted               []netip.Prefix
	TrustCloudflareHeader bool
}

// NewTrustedProxyResolver parses a slice of CIDR strings (or bare IP addresses) into a resolver.
func NewTrustedProxyResolver(cidrs []string) (*TrustedProxyResolver, error) {
	prefixes := make([]netip.Prefix, 0, len(cidrs))
	for _, raw := range cidrs {
		s := strings.TrimSpace(raw)
		if s == "" {
			continue
		}
		if strings.Contains(s, "/") {
			p, err := netip.ParsePrefix(s)
			if err != nil {
				return nil, fmt.Errorf("invalid trusted proxy CIDR %q: %w", s, err)
			}
			prefixes = append(prefixes, p.Masked())
		} else {
			addr, err := netip.ParseAddr(s)
			if err != nil {
				return nil, fmt.Errorf("invalid trusted proxy IP %q: %w", s, err)
			}
			addr = addr.Unmap()
			prefixes = append(prefixes, netip.PrefixFrom(addr, addr.BitLen()))
		}
	}
	return &TrustedProxyResolver{trusted: prefixes}, nil
}

func (p *TrustedProxyResolver) isTrusted(addr netip.Addr) bool {
	if p == nil || len(p.trusted) == 0 || !addr.IsValid() {
		return false
	}
	addr = addr.Unmap()
	for _, prefix := range p.trusted {
		if prefix.Contains(addr) {
			return true
		}
	}
	return false
}

// ClientIP returns the canonical client IP for r, honoring proxy forwarding headers
// ONLY when r.RemoteAddr is within a configured trusted proxy CIDR.
func (p *TrustedProxyResolver) ClientIP(r *http.Request) string {
	if r == nil {
		return ""
	}
	remoteHost := extractRemoteHost(r.RemoteAddr)
	if remoteHost == "" {
		return ""
	}
	remoteAddr, err := netip.ParseAddr(remoteHost)
	if err != nil {
		return remoteHost
	}
	remoteAddr = remoteAddr.Unmap()
	if !p.isTrusted(remoteAddr) {
		return remoteAddr.String()
	}

	// Cloudflare edge single-hop header ONLY when behind a trusted proxy AND explicitly enabled.
	if p.TrustCloudflareHeader {
		if cfIP := strings.TrimSpace(r.Header.Get("CF-Connecting-IP")); cfIP != "" {
			if parsed, parseErr := netip.ParseAddr(cfIP); parseErr == nil {
				return parsed.Unmap().String()
			}
		}
	}

	// Join ALL X-Forwarded-For header lines before walking right-to-left so attackers cannot
	// hide spoofed IPs behind multiple X-Forwarded-For headers.
	if xffValues := r.Header.Values("X-Forwarded-For"); len(xffValues) > 0 {
		xff := strings.TrimSpace(strings.Join(xffValues, ","))
		if xff != "" {
			parts := strings.Split(xff, ",")
			var leftmostValid netip.Addr
			for i := len(parts) - 1; i >= 0; i-- {
				hop := strings.TrimSpace(parts[i])
				if hop == "" {
					continue
				}
				addr, parseErr := netip.ParseAddr(hop)
				if parseErr != nil {
					continue
				}
				addr = addr.Unmap()
				leftmostValid = addr
				if !p.isTrusted(addr) {
					return addr.String()
				}
			}
			if leftmostValid.IsValid() {
				return leftmostValid.String()
			}
		}
	}

	return remoteAddr.String()
}

// HashClientIP returns the SHA-256 hex digest of the resolved trusted client IP.
func (p *TrustedProxyResolver) HashClientIP(r *http.Request) string {
	ip := p.ClientIP(r)
	if ip == "" {
		return ""
	}
	sum := sha256.Sum256([]byte(ip))
	return hex.EncodeToString(sum[:])
}

func extractRemoteHost(remoteAddr string) string {
	raw := strings.TrimSpace(remoteAddr)
	if raw == "" {
		return ""
	}
	host, _, err := net.SplitHostPort(raw)
	if err == nil && host != "" {
		return strings.Trim(host, "[]")
	}
	return strings.Trim(raw, "[]")
}

func buildOriginAllowlist(allowedOrigins []string) map[string]struct{} {
	out := make(map[string]struct{})
	for _, raw := range allowedOrigins {
		norm := normalizeOrigin(strings.TrimSuffix(strings.TrimSpace(raw), "/"))
		if norm == "" || norm == "*" {
			continue
		}
		out[norm] = struct{}{}
	}
	if len(out) == 0 {
		out[defaultAllowedOrigin] = struct{}{}
	}
	return out
}

// normalizeOrigin strictly parses an RFC 6454 origin (scheme://host[:port]) and rejects
// any userinfo, opaque form, path, query, or fragment.
func normalizeOrigin(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" || trimmed == "*" || strings.EqualFold(trimmed, "null") {
		return ""
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	if (scheme != "http" && scheme != "https") || u.Host == "" {
		return ""
	}
	if u.User != nil || u.Opaque != "" || u.Path != "" || u.RawPath != "" || u.RawQuery != "" || u.Fragment != "" {
		return ""
	}
	return scheme + "://" + strings.ToLower(u.Host)
}

// originFromReferer extracts the canonical scheme://host[:port] origin from a Referer URL.
func originFromReferer(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return ""
	}
	scheme := strings.ToLower(u.Scheme)
	if (scheme != "http" && scheme != "https") || u.Host == "" || u.User != nil || u.Opaque != "" {
		return ""
	}
	return scheme + "://" + strings.ToLower(u.Host)
}

func addVary(h http.Header, value string) {
	for _, existing := range h.Values("Vary") {
		for _, part := range strings.Split(existing, ",") {
			if strings.EqualFold(strings.TrimSpace(part), value) {
				return
			}
		}
	}
	h.Add("Vary", value)
}

// CORSMiddleware enforces a strict exact-origin allowlist (never "*" with credentials),
// sets Vary: Origin, emits the normalized origin, and terminates preflight OPTIONS requests with 204 No Content.
func CORSMiddleware(allowedOrigins []string) func(http.Handler) http.Handler {
	allowlist := buildOriginAllowlist(allowedOrigins)

	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			addVary(w.Header(), "Origin")

			originHeaders := r.Header.Values("Origin")
			var normOrigin string
			allowed := false
			if len(originHeaders) == 1 {
				normOrigin = normalizeOrigin(originHeaders[0])
				_, allowed = allowlist[normOrigin]
			}

			if allowed {
				w.Header().Set("Access-Control-Allow-Origin", normOrigin)
				w.Header().Set("Access-Control-Allow-Credentials", "true")
				w.Header().Set("Access-Control-Allow-Headers", "Authorization, Content-Type, X-API-Key, X-Idempotency-Key, X-Request-ID")
				w.Header().Set("Access-Control-Allow-Methods", "GET, POST, PUT, PATCH, DELETE, OPTIONS")
				w.Header().Set("Access-Control-Max-Age", "600")
			}

			if r.Method == http.MethodOptions {
				addVary(w.Header(), "Access-Control-Request-Method")
				addVary(w.Header(), "Access-Control-Request-Headers")
				if len(originHeaders) > 0 && !allowed {
					writeJSON(w, http.StatusForbidden, map[string]string{"error": "cors_origin_not_allowed"})
					return
				}
				w.WriteHeader(http.StatusNoContent)
				return
			}

			next.ServeHTTP(w, r)
		})
	}
}

// CSRFMiddleware blocks cross-site browser mutations (POST/PUT/PATCH/DELETE) via
// Sec-Fetch-Site and strict Origin/Referer validation while exempting ONLY signed webhook
// endpoints. Native clients without Cookie, Origin, or Sec-Fetch-Site: cross-site are allowed.
func CSRFMiddleware(allowedOrigins []string) func(http.Handler) http.Handler {
	allowlist := buildOriginAllowlist(allowedOrigins)

	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if !isStateChangingMethod(r.Method) {
				next.ServeHTTP(w, r)
				return
			}
			if isCSRFExempt(r) {
				next.ServeHTTP(w, r)
				return
			}

			for _, sfs := range r.Header.Values("Sec-Fetch-Site") {
				if strings.EqualFold(strings.TrimSpace(sfs), "cross-site") {
					writeJSON(w, http.StatusForbidden, map[string]string{"error": "csrf_rejected"})
					return
				}
			}

			originHeaders := r.Header.Values("Origin")
			if len(originHeaders) > 0 {
				if len(originHeaders) != 1 {
					writeJSON(w, http.StatusForbidden, map[string]string{"error": "csrf_rejected"})
					return
				}
				normOrigin := normalizeOrigin(originHeaders[0])
				if _, ok := allowlist[normOrigin]; !ok {
					writeJSON(w, http.StatusForbidden, map[string]string{"error": "csrf_rejected"})
					return
				}
				next.ServeHTTP(w, r)
				return
			}

			// Cookie-authenticated browser requests without Origin MUST present an allowlisted Referer;
			// fail closed if both Origin and Referer are absent or untrusted.
			hasCookie := false
			for _, c := range r.Header.Values("Cookie") {
				if strings.TrimSpace(c) != "" {
					hasCookie = true
					break
				}
			}
			if hasCookie {
				refOrigin := originFromReferer(r.Header.Get("Referer"))
				if _, ok := allowlist[refOrigin]; !ok {
					writeJSON(w, http.StatusForbidden, map[string]string{"error": "csrf_rejected"})
					return
				}
			}

			next.ServeHTTP(w, r)
		})
	}
}

func isStateChangingMethod(method string) bool {
	switch method {
	case http.MethodPost, http.MethodPut, http.MethodPatch, http.MethodDelete:
		return true
	default:
		return false
	}
}

func cleanRequestPath(raw string) string {
	if raw == "" {
		return "/"
	}
	if !strings.HasPrefix(raw, "/") {
		raw = "/" + raw
	}
	return path.Clean(raw)
}

func isCSRFExempt(r *http.Request) bool {
	p := cleanRequestPath(r.URL.Path)
	return strings.HasPrefix(p, "/v1/billing/webhooks/") || p == "/v1/internal/auth/events"
}

// RateLimitConfig configures the bounded three-tier token-bucket RateLimitMiddleware.
type RateLimitConfig struct {
	PublicRatePerMin          float64
	PublicBurst               int
	APIRatePerMin             float64
	APIBurst                  int
	InternalWebhookRatePerMin float64
	InternalWebhookBurst      int
	MaxKeys                   int
	ProxyResolver             *TrustedProxyResolver
	MetricsRegisterer         prometheus.Registerer
	Now                       func() time.Time
}

type tokenBucket struct {
	key        string
	tokens     float64
	lastRefill time.Time
	lastSeen   time.Time
	elem       *list.Element // nil for shared overflow buckets
}

type rateLimiter struct {
	mu                    sync.Mutex
	buckets               map[string]*tokenBucket
	lru                   *list.List // front = most recently seen, back = least recently seen
	overflowBuckets       map[string]*tokenBucket
	maxKeys               int
	publicRatePS          float64
	publicBurst           float64
	apiRatePS             float64
	apiBurst              float64
	internalWebhookRatePS float64
	internalWebhookBurst  float64
	proxy                 *TrustedProxyResolver
	now                   func() time.Time
	counter               *prometheus.CounterVec
}

func newRateLimiter(cfg RateLimitConfig) *rateLimiter {
	pubRPM := cfg.PublicRatePerMin
	if pubRPM <= 0 {
		pubRPM = defaultPublicRatePerMin
	}
	pubBurst := cfg.PublicBurst
	if pubBurst <= 0 {
		pubBurst = defaultPublicBurst
	}
	apiRPM := cfg.APIRatePerMin
	if apiRPM <= 0 {
		apiRPM = defaultAPIRatePerMin
	}
	apiBurst := cfg.APIBurst
	if apiBurst <= 0 {
		apiBurst = defaultAPIBurst
	}
	internalRPM := cfg.InternalWebhookRatePerMin
	if internalRPM <= 0 {
		internalRPM = defaultInternalWebhookRatePerMin
	}
	internalBurst := cfg.InternalWebhookBurst
	if internalBurst <= 0 {
		internalBurst = defaultInternalWebhookBurst
	}
	maxKeys := cfg.MaxKeys
	if maxKeys <= 0 {
		maxKeys = defaultRateLimitMaxKeys
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	proxy := cfg.ProxyResolver
	if proxy == nil {
		proxy = &TrustedProxyResolver{}
	}

	var counter *prometheus.CounterVec
	if cfg.MetricsRegisterer != nil {
		counter = registerRateLimitCounter(cfg.MetricsRegisterer)
	}

	return &rateLimiter{
		buckets:               make(map[string]*tokenBucket),
		lru:                   list.New(),
		overflowBuckets:       make(map[string]*tokenBucket, 3),
		maxKeys:               maxKeys,
		publicRatePS:          pubRPM / 60.0,
		publicBurst:           float64(pubBurst),
		apiRatePS:             apiRPM / 60.0,
		apiBurst:              float64(apiBurst),
		internalWebhookRatePS: internalRPM / 60.0,
		internalWebhookBurst:  float64(internalBurst),
		proxy:                 proxy,
		now:                   nowFn,
		counter:               counter,
	}
}

// RateLimitMiddleware enforces a memory-bounded O(1) LRU token-bucket rate limit across three tiers:
//   - "internal_webhook": HMAC-authenticated internal lifecycle webhooks (/v1/internal/auth/events)
//     with a dedicated high-throughput DoS cap (3,000 req/min, burst 300) isolated from public IP buckets
//   - "public": capability/auth routes (/v1/reviews/*, /v1/handoff/*, /v1/director/rooms/*/pair, /v1/director/rooms/*/ws)
//   - "api": authenticated API routes keyed by Principal.UserID (if present) or normalized trusted client IP (/64 for IPv6)
func RateLimitMiddleware(cfg RateLimitConfig) func(http.Handler) http.Handler {
	return newRateLimiter(cfg).middleware()
}

func (rl *rateLimiter) middleware() func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			cleanPath := cleanRequestPath(r.URL.Path)
			if isRateLimitExemptPath(cleanPath) {
				next.ServeHTTP(w, r)
				return
			}

			tier, key, ratePS, burst := rl.classify(r, cleanPath)
			if !rl.enforce(w, tier, key, ratePS, burst) {
				return
			}

			next.ServeHTTP(w, r)
		})
	}
}

func (rl *rateLimiter) enforceUser(w http.ResponseWriter, userID string) bool {
	uid := strings.TrimSpace(userID)
	if uid == "" {
		return true
	}
	return rl.enforce(w, "api", "user:"+uid, rl.apiRatePS, rl.apiBurst)
}

func (rl *rateLimiter) enforce(w http.ResponseWriter, tier, key string, ratePS, burst float64) bool {
	allowed, remaining, retryAfter := rl.allow(tier, key, ratePS, burst)
	w.Header().Set("X-RateLimit-Remaining", strconv.Itoa(remaining))
	if !allowed {
		w.Header().Set("Retry-After", strconv.Itoa(retryAfter))
		if rl.counter != nil {
			rl.counter.WithLabelValues(tier).Inc()
		}
		writeJSON(w, http.StatusTooManyRequests, map[string]string{"error": "rate_limit_exceeded"})
		return false
	}
	return true
}

func registerRateLimitCounter(reg prometheus.Registerer) *prometheus.CounterVec {
	c := prometheus.NewCounterVec(prometheus.CounterOpts{
		Namespace: "dante_api",
		Name:      "rate_limited_total",
		Help:      "Total HTTP requests rejected by the edge rate limiter by tier.",
	}, []string{"tier"})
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

func isRateLimitExemptPath(path string) bool {
	switch path {
	case "/healthz", "/readyz", "/version", "/metrics":
		return true
	default:
		return false
	}
}

func isInternalWebhookRateLimitPath(path string) bool {
	return path == "/v1/internal/auth/events"
}

func isPublicRateLimitPath(p string) bool {
	if strings.HasPrefix(p, "/v1/reviews/") || strings.HasPrefix(p, "/v1/handoff/") {
		return true
	}
	if strings.HasPrefix(p, "/v1/director/rooms/") {
		rest := strings.TrimPrefix(p, "/v1/director/rooms/")
		parts := strings.Split(rest, "/")
		if len(parts) == 2 && parts[0] != "" && (parts[1] == "pair" || parts[1] == "ws") {
			return true
		}
	}
	return false
}

// normalizeRateLimitIP normalizes IPv6 client addresses to their /64 prefix so /64 host-bit
// rotation cannot spray buckets, while leaving IPv4 addresses (including IPv4-mapped IPv6) intact.
func normalizeRateLimitIP(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "unknown"
	}
	addr, err := netip.ParseAddr(trimmed)
	if err != nil {
		return trimmed
	}
	addr = addr.Unmap()
	if addr.Is6() {
		return netip.PrefixFrom(addr, 64).Masked().String()
	}
	return addr.String()
}

func (rl *rateLimiter) classify(r *http.Request, cleanPath string) (tier, key string, ratePS, burst float64) {
	if isInternalWebhookRateLimitPath(cleanPath) {
		return "internal_webhook", "internal_webhook", rl.internalWebhookRatePS, rl.internalWebhookBurst
	}
	ip := normalizeRateLimitIP(rl.proxy.ClientIP(r))
	if isPublicRateLimitPath(cleanPath) {
		return "public", "pub:" + ip, rl.publicRatePS, rl.publicBurst
	}
	if p, ok := auth.PrincipalFromContext(r.Context()); ok && strings.TrimSpace(p.UserID) != "" {
		return "api", "user:" + strings.TrimSpace(p.UserID), rl.apiRatePS, rl.apiBurst
	}
	return "api", "ip:" + ip, rl.apiRatePS, rl.apiBurst
}

func (rl *rateLimiter) allow(tier, key string, ratePS, burst float64) (allowed bool, remaining int, retryAfterSec int) {
	now := rl.now()

	rl.mu.Lock()
	defer rl.mu.Unlock()

	b, exists := rl.buckets[key]
	if exists {
		if b.elem != nil {
			rl.lru.MoveToFront(b.elem)
		}
	} else {
		// O(1) capacity management: only evict the LRU tail if it has been idle >= 10 minutes.
		// If the LRU tail is still fresh, never evict active rate-limited buckets; route new
		// unknown keys to the tier's shared "overflow" bucket instead.
		if len(rl.buckets) >= rl.maxKeys {
			evictedIdle := false
			if oldest := rl.lru.Back(); oldest != nil {
				ob := oldest.Value.(*tokenBucket)
				if !ob.lastSeen.After(now.Add(-rateLimitIdleEvictAge)) {
					rl.lru.Remove(oldest)
					delete(rl.buckets, ob.key)
					evictedIdle = true
				}
			}
			if !evictedIdle {
				b = rl.overflowBuckets[tier]
				if b == nil {
					b = &tokenBucket{
						key:        "overflow:" + tier,
						tokens:     burst,
						lastRefill: now,
						lastSeen:   now,
					}
					rl.overflowBuckets[tier] = b
				}
			}
		}

		if b == nil {
			b = &tokenBucket{
				key:        key,
				tokens:     burst,
				lastRefill: now,
				lastSeen:   now,
			}
			b.elem = rl.lru.PushFront(b)
			rl.buckets[key] = b
		}
	}

	elapsed := now.Sub(b.lastRefill).Seconds()
	if elapsed > 0 {
		b.tokens = math.Min(burst, b.tokens+elapsed*ratePS)
		b.lastRefill = now
	}
	b.lastSeen = now

	if b.tokens >= 1.0 {
		b.tokens -= 1.0
		return true, int(math.Floor(b.tokens)), 0
	}

	deficit := 1.0 - b.tokens
	waitSec := int(math.Ceil(deficit / ratePS))
	if waitSec < 1 {
		waitSec = 1
	}
	return false, 0, waitSec
}

// MaxBodyBytesMiddleware wraps r.Body with per-route http.MaxBytesReader caps:
//   - 12 MiB for /v1/ai/image and /v1/sync
//   - 3 MiB for /v1/handoff (2 MiB inline bundle + JSON envelope)
//   - 256 KiB for /v1/billing/webhooks/* and /v1/internal/auth/events
//   - 1 MiB default for all other routes
func MaxBodyBytesMiddleware() func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			limit := maxBodyLimitForPath(cleanRequestPath(r.URL.Path))
			if r.ContentLength > limit {
				writeJSON(w, http.StatusRequestEntityTooLarge, map[string]string{"error": "request_body_too_large"})
				return
			}
			if r.Body != nil {
				r.Body = http.MaxBytesReader(w, r.Body, limit)
			}
			next.ServeHTTP(w, r)
		})
	}
}

func maxBodyLimitForPath(path string) int64 {
	if path == "/v1/ai/image" || path == "/v1/sync" || strings.HasPrefix(path, "/v1/sync/") {
		return maxBodyBytesLarge
	}
	if path == "/v1/handoff" || strings.HasPrefix(path, "/v1/handoff/") {
		return maxBodyBytesHandoff
	}
	if strings.HasPrefix(path, "/v1/billing/webhooks/") || path == "/v1/internal/auth/events" {
		return maxBodyBytesWebhook
	}
	return maxBodyBytesDefault
}

// MetricsAuthMiddleware protects /metrics with constant-time Bearer token verification
// whenever metricsToken is non-empty.
func MetricsAuthMiddleware(metricsToken string) func(http.Handler) http.Handler {
	expected := strings.TrimSpace(metricsToken)
	return func(next http.Handler) http.Handler {
		if expected == "" {
			return next
		}
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			hdr := strings.TrimSpace(r.Header.Get("Authorization"))
			parts := strings.SplitN(hdr, " ", 2)
			if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") {
				w.Header().Set("WWW-Authenticate", `Bearer realm="dante-metrics"`)
				writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
				return
			}
			tok := strings.TrimSpace(parts[1])
			if tok == "" || !security.ConstantTimeEqual(tok, expected) {
				w.Header().Set("WWW-Authenticate", `Bearer realm="dante-metrics"`)
				writeJSON(w, http.StatusUnauthorized, map[string]string{"error": "unauthorized"})
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

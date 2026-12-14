// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package http_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"fmt"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/redis/go-redis/v9"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/director"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/handoff"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
	dantehttp "github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/api/http"
)

func newTestES256Pair(t *testing.T, kid string) (*ecdsa.PrivateKey, auth.JWK) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen key: %v", err)
	}
	xb := make([]byte, 32)
	yb := make([]byte, 32)
	priv.PublicKey.X.FillBytes(xb)
	priv.PublicKey.Y.FillBytes(yb)
	return priv, auth.JWK{
		Kty: "EC",
		Crv: "P-256",
		Kid: kid,
		Alg: "ES256",
		X:   base64.RawURLEncoding.EncodeToString(xb),
		Y:   base64.RawURLEncoding.EncodeToString(yb),
	}
}

func TestTrustedProxyResolver(t *testing.T) {
	t.Parallel()

	resolver, err := dantehttp.NewTrustedProxyResolver([]string{"10.0.0.0/8", "173.245.48.0/20"})
	if err != nil {
		t.Fatalf("NewTrustedProxyResolver: %v", err)
	}

	// Untrusted RemoteAddr MUST ignore spoofed X-Forwarded-For and CF-Connecting-IP.
	spoofReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	spoofReq.RemoteAddr = "198.51.100.77:54321"
	spoofReq.Header.Set("CF-Connecting-IP", "203.0.113.5")
	spoofReq.Header.Set("X-Forwarded-For", "203.0.113.9, 10.1.2.3")
	if got := resolver.ClientIP(spoofReq); got != "198.51.100.77" {
		t.Fatalf("untrusted remote spoof check: got %q, want 198.51.100.77", got)
	}

	// Trusted RemoteAddr MUST ignore CF-Connecting-IP by default (TrustCloudflareHeader=false).
	cfIgnoredReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	cfIgnoredReq.RemoteAddr = "173.245.48.10:443"
	cfIgnoredReq.Header.Set("CF-Connecting-IP", "203.0.113.42")
	cfIgnoredReq.Header.Set("X-Forwarded-For", "198.51.100.1")
	if got := resolver.ClientIP(cfIgnoredReq); got != "198.51.100.1" {
		t.Fatalf("CF-Connecting-IP must be ignored by default: got %q, want 198.51.100.1", got)
	}

	// Trusted RemoteAddr honors CF-Connecting-IP ONLY when TrustCloudflareHeader=true.
	cfResolver, err := dantehttp.NewTrustedProxyResolver([]string{"10.0.0.0/8", "173.245.48.0/20"})
	if err != nil {
		t.Fatalf("NewTrustedProxyResolver(cf): %v", err)
	}
	cfResolver.TrustCloudflareHeader = true
	if got := cfResolver.ClientIP(cfIgnoredReq); got != "203.0.113.42" {
		t.Fatalf("trusted CF-Connecting-IP with explicit flag: got %q, want 203.0.113.42", got)
	}

	// Trusted RemoteAddr picks rightmost untrusted hop from X-Forwarded-For.
	xffReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	xffReq.RemoteAddr = "10.20.30.40:8080"
	xffReq.Header.Set("X-Forwarded-For", "1.2.3.4, 203.0.113.88, 10.0.0.5")
	if got := resolver.ClientIP(xffReq); got != "203.0.113.88" {
		t.Fatalf("trusted rightmost untrusted XFF: got %q, want 203.0.113.88", got)
	}

	// Multi-header X-Forwarded-For spoofing: ALL header lines must be joined before walking right-to-left.
	multiXFFReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	multiXFFReq.RemoteAddr = "10.20.30.40:8080"
	multiXFFReq.Header.Add("X-Forwarded-For", "1.1.1.1")            // attacker-spoofed first header
	multiXFFReq.Header.Add("X-Forwarded-For", "203.0.113.99, 10.0.0.2") // real proxy-appended second header
	if got := resolver.ClientIP(multiXFFReq); got != "203.0.113.99" {
		t.Fatalf("multi-header XFF spoof check: got %q, want 203.0.113.99", got)
	}

	// Invalid CIDR rejected.
	if _, err := dantehttp.NewTrustedProxyResolver([]string{"not-a-cidr"}); err == nil {
		t.Fatal("expected error for malformed CIDR")
	}
}

func TestCORSMiddlewareAndSecurityHeaders(t *testing.T) {
	t.Parallel()

	priv, jwk := newTestES256Pair(t, "kid-cors")
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{jwk},
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:           verifier,
		ReviewStore:        reviews.NewMemoryStore(),
		CORSAllowedOrigins: []string{"https://creators.usedante.app", "https://studio.usedante.app", "*"},
	}, nil)

	// 1. Allowed preflight OPTIONS -> 204 with exact ACAO + credentials + Vary: Origin (never "*").
	preReq := httptest.NewRequest(http.MethodOptions, "/v1/orgs", nil)
	preReq.Header.Set("Origin", "https://studio.usedante.app")
	preReq.Header.Set("Access-Control-Request-Method", "POST")
	preRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(preRec, preReq)

	if preRec.Code != http.StatusNoContent {
		t.Fatalf("allowed preflight status = %d, want 204", preRec.Code)
	}
	if got := preRec.Header().Get("Access-Control-Allow-Origin"); got != "https://studio.usedante.app" {
		t.Fatalf("ACAO = %q, want https://studio.usedante.app", got)
	}
	if got := preRec.Header().Get("Access-Control-Allow-Credentials"); got != "true" {
		t.Fatalf("ACAC = %q, want true", got)
	}
	if !strings.Contains(strings.Join(preRec.Header().Values("Vary"), ","), "Origin") {
		t.Fatalf("missing Vary: Origin header: %v", preRec.Header().Values("Vary"))
	}
	if got := preRec.Header().Get("Strict-Transport-Security"); !strings.Contains(got, "max-age=63072000") {
		t.Fatalf("missing HSTS header: %q", got)
	}
	if got := preRec.Header().Get("X-Frame-Options"); got != "DENY" {
		t.Fatalf("X-Frame-Options = %q, want DENY", got)
	}
	if got := preRec.Header().Get("Permissions-Policy"); got != "camera=(), microphone=(), geolocation=()" {
		t.Fatalf("Permissions-Policy = %q", got)
	}
	if got := preRec.Header().Get("Content-Security-Policy"); got != "default-src 'none'; frame-ancestors 'none'" {
		t.Fatalf("default CSP = %q", got)
	}

	// 2. Untrusted origin preflight -> 403 and NO ACAO header!
	badPreReq := httptest.NewRequest(http.MethodOptions, "/v1/orgs", nil)
	badPreReq.Header.Set("Origin", "https://evil.example.com")
	badPreRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(badPreRec, badPreReq)
	if badPreRec.Code != http.StatusForbidden {
		t.Fatalf("untrusted preflight status = %d, want 403", badPreRec.Code)
	}
	if got := badPreRec.Header().Get("Access-Control-Allow-Origin"); got != "" {
		t.Fatalf("untrusted origin should not receive ACAO, got %q", got)
	}

	// 3. Untrusted origin GET -> no ACAO emitted.
	badGetReq := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	badGetReq.Header.Set("Origin", "https://evil.example.com")
	badGetRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(badGetRec, badGetReq)
	if got := badGetRec.Header().Get("Access-Control-Allow-Origin"); got != "" {
		t.Fatalf("untrusted GET should not receive ACAO, got %q", got)
	}

	// 4. Route-specific CSP (Review HTML certificate) MUST NOT be overwritten by default CSP.
	tok := signES256TestJWT(t, priv, "kid-cors", map[string]any{
		"sub":          "u1",
		"email":        "u1@usedante.app",
		"org_id":       "org-1",
		"workspace_id": "ws-1",
		"role":         "owner",
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	createReq := httptest.NewRequest(http.MethodPost, "/v1/reviews", strings.NewReader(`{"revision":{"scriptId":"s1","title":"T","body":"Hello","version":1}}`))
	createReq.Header.Set("Authorization", "Bearer "+tok)
	createReq.Header.Set("Content-Type", "application/json")
	createRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(createRec, createReq)
	var created reviews.CreateReviewResponse
	_ = json.NewDecoder(createRec.Body).Decode(&created)
	if createRec.Code != http.StatusCreated || created.Token == "" {
		t.Fatalf("create review failed: %d", createRec.Code)
	}

	certReq := httptest.NewRequest(http.MethodGet, "/v1/reviews/"+created.Token+"?format=certificate", nil)
	certRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(certRec, certReq)
	if certRec.Code != http.StatusOK {
		t.Fatalf("certificate status = %d", certRec.Code)
	}
	if got := certRec.Header().Get("Content-Security-Policy"); got != "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" {
		t.Fatalf("route-specific certificate CSP was overwritten: got %q", got)
	}
}

func TestCSRFMiddleware(t *testing.T) {
	t.Parallel()

	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mw := dantehttp.CSRFMiddleware([]string{"https://creators.usedante.app"})(okHandler)

	// 1. Cookie-authenticated cross-site POST -> 403 csrf_rejected.
	r1 := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	r1.Header.Set("Cookie", "better-auth.session_token=abc")
	r1.Header.Set("Sec-Fetch-Site", "cross-site")
	w1 := httptest.NewRecorder()
	mw.ServeHTTP(w1, r1)
	if w1.Code != http.StatusForbidden || !strings.Contains(w1.Body.String(), `"csrf_rejected"`) {
		t.Fatalf("expected 403 csrf_rejected for cross-site cookie POST, got %d body=%s", w1.Code, w1.Body.String())
	}

	// 2. Untrusted Origin on cookie DELETE -> 403 csrf_rejected.
	r2 := httptest.NewRequest(http.MethodDelete, "/v1/orgs/123/members/u2", nil)
	r2.Header.Set("Cookie", "better-auth.session_token=abc")
	r2.Header.Set("Origin", "https://phishing.example.com")
	w2 := httptest.NewRecorder()
	mw.ServeHTTP(w2, r2)
	if w2.Code != http.StatusForbidden || !strings.Contains(w2.Body.String(), `"csrf_rejected"`) {
		t.Fatalf("expected 403 csrf_rejected for untrusted Origin, got %d", w2.Code)
	}

	// 3. Bearer token with Sec-Fetch-Site: cross-site MUST be blocked (no Bearer bypass!).
	r3 := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	r3.Header.Set("Authorization", "Bearer header.payload.sig")
	r3.Header.Set("Sec-Fetch-Site", "cross-site")
	w3 := httptest.NewRecorder()
	mw.ServeHTTP(w3, r3)
	if w3.Code != http.StatusForbidden || !strings.Contains(w3.Body.String(), `"csrf_rejected"`) {
		t.Fatalf("expected 403 csrf_rejected for Bearer request with Sec-Fetch-Site: cross-site, got %d body=%s", w3.Code, w3.Body.String())
	}

	// 4. X-API-Key with untrusted Origin MUST be blocked (no API-key bypass!).
	r4 := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	r4.Header.Set("X-API-Key", "dante_live_key_123456789")
	r4.Header.Set("Origin", "https://external-tool.example.com")
	w4 := httptest.NewRecorder()
	mw.ServeHTTP(w4, r4)
	if w4.Code != http.StatusForbidden || !strings.Contains(w4.Body.String(), `"csrf_rejected"`) {
		t.Fatalf("expected 403 csrf_rejected for X-API-Key with untrusted Origin, got %d body=%s", w4.Code, w4.Body.String())
	}

	// 4b. Native Bearer / X-API-Key requests with NO Cookie, NO Origin, and NO Sec-Fetch-Site: cross-site pass.
	rNativeBearer := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	rNativeBearer.Header.Set("Authorization", "Bearer header.payload.sig")
	wNativeBearer := httptest.NewRecorder()
	mw.ServeHTTP(wNativeBearer, rNativeBearer)
	if wNativeBearer.Code != http.StatusOK {
		t.Fatalf("expected 200 for native Bearer request, got %d", wNativeBearer.Code)
	}
	rNativeKey := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	rNativeKey.Header.Set("X-API-Key", "dante_live_key_123456789")
	wNativeKey := httptest.NewRecorder()
	mw.ServeHTTP(wNativeKey, rNativeKey)
	if wNativeKey.Code != http.StatusOK {
		t.Fatalf("expected 200 for native X-API-Key request, got %d", wNativeKey.Code)
	}

	// 4c. Cookie-only mutation with NO Origin and NO Referer MUST fail closed (403 csrf_rejected)!
	rCookieNoOrigin := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	rCookieNoOrigin.Header.Set("Cookie", "better-auth.session_token=abc")
	wCookieNoOrigin := httptest.NewRecorder()
	mw.ServeHTTP(wCookieNoOrigin, rCookieNoOrigin)
	if wCookieNoOrigin.Code != http.StatusForbidden || !strings.Contains(wCookieNoOrigin.Body.String(), `"csrf_rejected"`) {
		t.Fatalf("expected 403 csrf_rejected for cookie-only POST without Origin/Referer, got %d body=%s", wCookieNoOrigin.Code, wCookieNoOrigin.Body.String())
	}

	// 4d. Cookie-only mutation with allowlisted Referer passes; untrusted Referer fails closed.
	rCookieGoodRef := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
	rCookieGoodRef.Header.Set("Cookie", "better-auth.session_token=abc")
	rCookieGoodRef.Header.Set("Referer", "https://creators.usedante.app/settings/team?tab=members")
	wCookieGoodRef := httptest.NewRecorder()
	mw.ServeHTTP(wCookieGoodRef, rCookieGoodRef)
	if wCookieGoodRef.Code != http.StatusOK {
		t.Fatalf("expected 200 for cookie POST with allowlisted Referer, got %d", wCookieGoodRef.Code)
	}

	// 4e. Malformed Origin with path/query/userinfo rejected strictly.
	for _, badOrigin := range []string{
		"https://creators.usedante.app/evil",
		"https://creators.usedante.app?foo=bar",
		"https://user@creators.usedante.app",
		"https://creators.usedante.app#frag",
	} {
		rBad := httptest.NewRequest(http.MethodPost, "/v1/orgs", strings.NewReader(`{}`))
		rBad.Header.Set("Origin", badOrigin)
		wBad := httptest.NewRecorder()
		mw.ServeHTTP(wBad, rBad)
		if wBad.Code != http.StatusForbidden {
			t.Fatalf("Origin %q expected 403, got %d", badOrigin, wBad.Code)
		}
	}

	// 5. Signed webhooks (/v1/internal/auth/events and /v1/billing/webhooks/stripe) are exempt.
	for _, whPath := range []string{"/v1/internal/auth/events", "/v1/billing/webhooks/stripe"} {
		rWH := httptest.NewRequest(http.MethodPost, whPath, strings.NewReader(`{}`))
		rWH.Header.Set("Sec-Fetch-Site", "cross-site")
		rWH.Header.Set("Origin", "https://stripe.example.com")
		wWH := httptest.NewRecorder()
		mw.ServeHTTP(wWH, rWH)
		if wWH.Code != http.StatusOK {
			t.Fatalf("expected 200 for exempt webhook %s, got %d", whPath, wWH.Code)
		}
	}

	// 6. Trusted Origin with Cookie passes.
	r6 := httptest.NewRequest(http.MethodPatch, "/v1/orgs/123/security", strings.NewReader(`{}`))
	r6.Header.Set("Cookie", "better-auth.session_token=abc")
	r6.Header.Set("Origin", "https://creators.usedante.app")
	r6.Header.Set("Sec-Fetch-Site", "same-site")
	w6 := httptest.NewRecorder()
	mw.ServeHTTP(w6, r6)
	if w6.Code != http.StatusOK {
		t.Fatalf("expected 200 for trusted Origin cookie mutation, got %d", w6.Code)
	}
}

func TestRateLimitMiddlewareAndPrometheusCounter(t *testing.T) {
	t.Parallel()

	promReg := prometheus.NewRegistry()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mw := dantehttp.RateLimitMiddleware(dantehttp.RateLimitConfig{
		PublicRatePerMin:  6,
		PublicBurst:       2,
		APIRatePerMin:     12,
		APIBurst:          3,
		MaxKeys:           4,
		MetricsRegisterer: promReg,
		Now:               func() time.Time { return now },
	})(okHandler)

	// Public capability route allows burst=2, 3rd returns 429 + Retry-After + X-RateLimit-Remaining: 0.
	for i := range 2 {
		req := httptest.NewRequest(http.MethodGet, "/v1/reviews/tok123", nil)
		req.RemoteAddr = "198.51.100.10:1234"
		rec := httptest.NewRecorder()
		mw.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("public req %d status = %d, want 200", i+1, rec.Code)
		}
	}
	req429 := httptest.NewRequest(http.MethodGet, "/v1/reviews/tok123", nil)
	req429.RemoteAddr = "198.51.100.10:1234"
	rec429 := httptest.NewRecorder()
	mw.ServeHTTP(rec429, req429)
	if rec429.Code != http.StatusTooManyRequests {
		t.Fatalf("3rd public req status = %d, want 429", rec429.Code)
	}
	if rec429.Header().Get("Retry-After") == "" || rec429.Header().Get("X-RateLimit-Remaining") != "0" {
		t.Fatalf("missing rate limit headers: Retry-After=%q Remaining=%q",
			rec429.Header().Get("Retry-After"), rec429.Header().Get("X-RateLimit-Remaining"))
	}

	// API route keyed by Principal.UserID allows burst=3 then returns 429.
	for i := range 3 {
		req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil).
			WithContext(auth.WithPrincipal(context.Background(), auth.Principal{UserID: "user-rl-1"}))
		req.RemoteAddr = "198.51.100.20:1234"
		rec := httptest.NewRecorder()
		mw.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("api req %d status = %d, want 200", i+1, rec.Code)
		}
	}
	api429 := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil).
		WithContext(auth.WithPrincipal(context.Background(), auth.Principal{UserID: "user-rl-1"}))
	api429.RemoteAddr = "198.51.100.20:1234"
	recAPI429 := httptest.NewRecorder()
	mw.ServeHTTP(recAPI429, api429)
	if recAPI429.Code != http.StatusTooManyRequests {
		t.Fatalf("4th api req status = %d, want 429", recAPI429.Code)
	}

	// Verify Prometheus dante_api_rate_limited_total{tier="public"}=1 and {tier="api"}=1.
	gatherCounts := func() map[string]float64 {
		families, err := promReg.Gather()
		if err != nil {
			t.Fatalf("Gather: %v", err)
		}
		got := map[string]float64{}
		for _, mf := range families {
			if mf.GetName() != "dante_api_rate_limited_total" {
				continue
			}
			for _, m := range mf.GetMetric() {
				for _, lp := range m.GetLabel() {
					if lp.GetName() == "tier" {
						got[lp.GetValue()] = m.GetCounter().GetValue()
					}
				}
			}
		}
		return got
	}
	gotByTier := gatherCounts()
	if gotByTier["public"] != 1 || gotByTier["api"] != 1 {
		t.Fatalf("expected rate_limited_total public=1 api=1, got %+v", gotByTier)
	}

	// Verify bounded O(1) overflow protection under IP spray: does not panic, throttles spray
	// via shared overflow bucket, and NEVER evicts active rate-limited buckets!
	for i := range 20 {
		req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		req.RemoteAddr = "203.0.113." + string(rune('1'+(i%9))) + ":1000"
		rec := httptest.NewRecorder()
		mw.ServeHTTP(rec, req)
	}
	// Active exhausted bucket for user-rl-1 MUST still be rate-limited after IP spray!
	recStill429 := httptest.NewRecorder()
	mw.ServeHTTP(recStill429, api429)
	if recStill429.Code != http.StatusTooManyRequests {
		t.Fatalf("active rate-limited bucket user-rl-1 was evicted by IP spray: status = %d, want 429", recStill429.Code)
	}
	if afterSpray := gatherCounts(); afterSpray["api"] <= 1 {
		t.Fatalf("expected IP spray above MaxKeys to throttle via overflow bucket, got %+v", afterSpray)
	}
}

func TestRateLimitInternalAuthEventsDecoupledFromPublicIP(t *testing.T) {
	t.Parallel()

	promReg := prometheus.NewRegistry()
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mw := dantehttp.RateLimitMiddleware(dantehttp.RateLimitConfig{
		PublicRatePerMin:  6,
		PublicBurst:       2,
		APIRatePerMin:     12,
		APIBurst:          3,
		MetricsRegisterer: promReg,
		Now:               func() time.Time { return now },
	})(okHandler)

	// 1. A burst of 60 rapid POST /v1/internal/auth/events from the same IP MUST NOT be throttled with 429.
	for i := range 60 {
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", strings.NewReader(`{"event":"session.revoked"}`))
		req.RemoteAddr = "198.51.100.77:9000"
		rec := httptest.NewRecorder()
		mw.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("internal auth event %d status = %d, want 200 (must not throttle revocation bursts)", i+1, rec.Code)
		}
	}

	// 2. Public capability routes from the SAME IP still enforce their strict public burst (2 OK, 3rd -> 429).
	for i := range 2 {
		req := httptest.NewRequest(http.MethodGet, "/v1/reviews/tok-public-1", nil)
		req.RemoteAddr = "198.51.100.77:9000"
		rec := httptest.NewRecorder()
		mw.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("public req %d status = %d, want 200", i+1, rec.Code)
		}
	}
	pub429 := httptest.NewRequest(http.MethodGet, "/v1/reviews/tok-public-1", nil)
	pub429.RemoteAddr = "198.51.100.77:9000"
	recPub429 := httptest.NewRecorder()
	mw.ServeHTTP(recPub429, pub429)
	if recPub429.Code != http.StatusTooManyRequests {
		t.Fatalf("3rd public req from same IP status = %d, want 429", recPub429.Code)
	}

	// 3. Dedicated internal_webhook tier still enforces its own DoS safety cap when exceeded.
	capMW := dantehttp.RateLimitMiddleware(dantehttp.RateLimitConfig{
		InternalWebhookRatePerMin: 60,
		InternalWebhookBurst:      2,
		MetricsRegisterer:         promReg,
		Now:                       func() time.Time { return now },
	})(okHandler)
	for i := range 2 {
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", strings.NewReader(`{}`))
		rec := httptest.NewRecorder()
		capMW.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("internal cap req %d status = %d, want 200", i+1, rec.Code)
		}
	}
	overCap := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", strings.NewReader(`{}`))
	recOverCap := httptest.NewRecorder()
	capMW.ServeHTTP(recOverCap, overCap)
	if recOverCap.Code != http.StatusTooManyRequests {
		t.Fatalf("3rd internal webhook req above DoS cap status = %d, want 429", recOverCap.Code)
	}
}

func TestMaxBodyBytesMiddleware(t *testing.T) {
	t.Parallel()

	echoRead := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if _, err := io.ReadAll(r.Body); err != nil {
			w.WriteHeader(http.StatusRequestEntityTooLarge)
			return
		}
		w.WriteHeader(http.StatusOK)
	})
	mw := dantehttp.MaxBodyBytesMiddleware()(echoRead)

	// Default route (> 1 MiB) rejected with 413.
	overDefault := bytes.Repeat([]byte("a"), (1<<20)+64)
	r1 := httptest.NewRequest(http.MethodPost, "/v1/orgs", bytes.NewReader(overDefault))
	w1 := httptest.NewRecorder()
	mw.ServeHTTP(w1, r1)
	if w1.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized default route status = %d, want 413", w1.Code)
	}

	// Webhook route (> 256 KiB) rejected with 413.
	overWebhook := bytes.Repeat([]byte("b"), (256<<10)+64)
	r2 := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(overWebhook))
	w2 := httptest.NewRecorder()
	mw.ServeHTTP(w2, r2)
	if w2.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("oversized webhook route status = %d, want 413", w2.Code)
	}

	// /v1/sync allows 2 MiB (under 12 MiB cap).
	twoMiB := bytes.Repeat([]byte("c"), 2<<20)
	r3 := httptest.NewRequest(http.MethodPost, "/v1/sync", bytes.NewReader(twoMiB))
	w3 := httptest.NewRecorder()
	mw.ServeHTTP(w3, r3)
	if w3.Code != http.StatusOK {
		t.Fatalf("2 MiB /v1/sync status = %d, want 200", w3.Code)
	}
}

func TestMetricsAuthMiddleware(t *testing.T) {
	t.Parallel()

	srv := dantehttp.NewServer(dantehttp.Config{
		MetricsToken: "metrics-secret-token-xyz",
	}, nil)

	// Missing token -> 401.
	r1 := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	w1 := httptest.NewRecorder()
	srv.Router().ServeHTTP(w1, r1)
	if w1.Code != http.StatusUnauthorized {
		t.Fatalf("/metrics without token status = %d, want 401", w1.Code)
	}

	// Wrong token -> 401.
	r2 := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	r2.Header.Set("Authorization", "Bearer wrong-token")
	w2 := httptest.NewRecorder()
	srv.Router().ServeHTTP(w2, r2)
	if w2.Code != http.StatusUnauthorized {
		t.Fatalf("/metrics with wrong token status = %d, want 401", w2.Code)
	}

	// Valid token -> 200.
	r3 := httptest.NewRequest(http.MethodGet, "/metrics", nil)
	r3.Header.Set("Authorization", "Bearer metrics-secret-token-xyz")
	w3 := httptest.NewRecorder()
	srv.Router().ServeHTTP(w3, r3)
	if w3.Code != http.StatusOK {
		t.Fatalf("/metrics with valid token status = %d, want 200", w3.Code)
	}
}

func TestEndToEndWebhookRevokesActiveJWTAndSecurityPolicySSOAndMFA(t *testing.T) {
	t.Parallel()

	priv, jwk := newTestES256Pair(t, "kid-e2e-wh")
	jwksVerifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{jwk},
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	revStore := auth.NewMemoryRevocationStore()
	orgSvc := org.NewService(org.NewMemoryStore())
	comp := auth.NewCompositeAuthenticator(auth.CompositeAuthenticatorConfig{
		JWKS:       jwksVerifier,
		Revocation: revStore,
	})

	const whSecret = "whsec_e2e_test_signing_secret_987654"
	whHandler := auth.NewLifecycleWebhookHandler(auth.LifecycleWebhookConfig{
		WebhookSecret: whSecret,
		Revocation:    revStore,
	})

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:           comp,
		AuthWebhookHandler: whHandler,
		OrgService:         orgSvc,
		SyncStore:          dantesync.NewMemoryStore(),
	}, nil)
	ts := httptest.NewServer(srv.Router())
	defer ts.Close()

	jwtTok := signES256TestJWT(t, priv, "kid-e2e-wh", map[string]any{
		"sub":   "user-e2e-1",
		"email": "e2e@usedante.app",
		"sid":   "sess-e2e-99",
		"jti":   "jti-e2e-99",
		"role":  "owner",
		"iat":   time.Now().Add(-time.Minute).Unix(),
		"iss":   "https://creators.usedante.app",
		"aud":   "dante-api",
		"exp":   time.Now().Add(time.Hour).Unix(),
	})

	// 1. Active JWT succeeds and creates org + updates SSOEnforced & RequireMFA.
	createReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/orgs", strings.NewReader(`{"name":"E2E Studio","slug":"e2e-studio"}`))
	createReq.Header.Set("Authorization", "Bearer "+jwtTok)
	createReq.Header.Set("Content-Type", "application/json")
	createResp, err := http.DefaultClient.Do(createReq)
	if err != nil {
		t.Fatalf("POST /v1/orgs: %v", err)
	}
	var created org.OrgMembership
	_ = json.NewDecoder(createResp.Body).Decode(&created)
	_ = createResp.Body.Close()
	if createResp.StatusCode != http.StatusCreated {
		t.Fatalf("create org status = %d, want 201", createResp.StatusCode)
	}

	patchReq, _ := http.NewRequest(http.MethodPatch, ts.URL+"/v1/orgs/"+created.Organization.ID+"/security", strings.NewReader(`{"sso_enforced":true,"require_mfa":true}`))
	patchReq.Header.Set("Authorization", "Bearer "+jwtTok)
	patchReq.Header.Set("Content-Type", "application/json")
	patchResp, err := http.DefaultClient.Do(patchReq)
	if err != nil {
		t.Fatalf("PATCH security: %v", err)
	}
	var pol org.SecurityPolicy
	_ = json.NewDecoder(patchResp.Body).Decode(&pol)
	_ = patchResp.Body.Close()
	if patchResp.StatusCode != http.StatusOK || !pol.SSOEnforced || !pol.RequireMFA {
		t.Fatalf("expected SSOEnforced=true RequireMFA=true, got status=%d pol=%+v", patchResp.StatusCode, pol)
	}

	// 2. Push signed Better Auth session.revoked webhook to POST /v1/internal/auth/events.
	evBody, _ := json.Marshal(auth.LifecycleEvent{
		EventID:   "evt-e2e-revoke-1",
		Type:      "session.revoked",
		UserID:    "user-e2e-1",
		SessionID: "sess-e2e-99",
	})
	whReq, _ := http.NewRequest(http.MethodPost, ts.URL+"/v1/internal/auth/events", bytes.NewReader(evBody))
	whReq.Header.Set("Content-Type", "application/json")
	whReq.Header.Set(auth.AuthWebhookSignatureHeader, auth.SignLifecycleWebhook(whSecret, time.Now().Unix(), evBody))
	whResp, err := http.DefaultClient.Do(whReq)
	if err != nil {
		t.Fatalf("POST /v1/internal/auth/events: %v", err)
	}
	_ = whResp.Body.Close()
	if whResp.StatusCode != http.StatusOK {
		t.Fatalf("webhook status = %d, want 200", whResp.StatusCode)
	}

	// 3. Previously valid JWT MUST immediately fail with 401 Unauthorized!
	listReq, _ := http.NewRequest(http.MethodGet, ts.URL+"/v1/orgs", nil)
	listReq.Header.Set("Authorization", "Bearer "+jwtTok)
	listResp, err := http.DefaultClient.Do(listReq)
	if err != nil {
		t.Fatalf("GET /v1/orgs after revocation: %v", err)
	}
	_ = listResp.Body.Close()
	if listResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 immediately after Better Auth session.revoked webhook, got %d", listResp.StatusCode)
	}
}

func TestSecurityAuditRegressionsHTTP(t *testing.T) {
	t.Parallel()

	priv, jwk := newTestES256Pair(t, "kid-audit-http")
	jwksVerifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{jwk},
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	orgSvc := org.NewService(org.NewMemoryStore())
	owner := auth.Principal{UserID: "user-audit-owner", Email: "owner@audit.test", Role: auth.RoleOwner}
	created, err := orgSvc.CreateOrg(context.Background(), owner, org.CreateOrgRequest{
		Name: "Audit Org",
		Slug: "audit-org",
	}, "seed-ip-hash")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	orgID := created.Organization.ID

	mfaOn := true
	ssoOn := true
	if _, err := orgSvc.UpdateSecurityPolicy(context.Background(), owner, orgID, org.UpdateSecurityPolicyRequest{
		RequireMFA:  &mfaOn,
		SSOEnforced: &ssoOn,
	}, "seed-ip-hash"); err != nil {
		t.Fatalf("UpdateSecurityPolicy: %v", err)
	}

	comp := auth.NewCompositeAuthenticator(auth.CompositeAuthenticatorConfig{
		JWKS: jwksVerifier,
		LivePolicyResolver: func(ctx context.Context, p auth.Principal) (auth.PolicySnapshot, error) {
			membership, active, resolveErr := orgSvc.ResolveLivePolicy(ctx, p.OrgID, p.UserID)
			if resolveErr != nil {
				return auth.PolicySnapshot{}, resolveErr
			}
			if !active {
				return auth.PolicySnapshot{ActiveMember: false}, nil
			}
			return auth.PolicySnapshot{
				OrgID:               membership.Organization.ID,
				DefaultWorkspaceID:  membership.DefaultWorkspaceID,
				AllowedWorkspaces:   []string{membership.DefaultWorkspaceID},
				Role:                membership.Role,
				PlanTier:            membership.Organization.PlanTier,
				EnforceLocalOnlyNDA: membership.Organization.EnforceLocalOnlyMedia,
				AllowHostedAI:       membership.Organization.AllowHostedAI,
				SSOEnforced:         membership.Organization.SSOEnforced,
				RequireMFA:          membership.Organization.RequireMFA,
				ActiveMember:        true,
			}, nil
		},
	})

	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	defer func() { _ = rdb.Close() }()
	dirHub := director.NewHub(rdb, "pod-audit-1")
	defer func() { _ = dirHub.Shutdown(context.Background()) }()

	aiHandler := aiproxy.NewHandler(aiproxy.Config{
		GeminiAPIKey: "test-key",
		QuotaStore:   aiproxy.NewMemoryQuotaStore(),
		ExtractPrincipal: func(r *http.Request) (aiproxy.PrincipalInfo, bool) {
			p, ok := auth.PrincipalFromContext(r.Context())
			if !ok {
				return aiproxy.PrincipalInfo{}, false
			}
			return aiproxy.PrincipalInfo{
				UserID:        p.UserID,
				OrgID:         p.OrgID,
				Tier:          aiproxy.PlanTier(p.PlanTier),
				AllowHostedAI: p.AllowHostedAI,
			}, true
		},
	})

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:           comp,
		OrgService:         orgSvc,
		BillingService:     billing.NewService(billing.ServiceConfig{Store: billing.NewMemoryStore()}),
		AIProxyHandler:     aiHandler,
		SyncStore:          dantesync.NewMemoryStore(),
		ReviewStore:        reviews.NewMemoryStore(),
		HandoffStore:       handoff.NewMemoryStore(),
		DirectorHub:        dirHub,
		CORSAllowedOrigins: []string{"https://creators.usedante.app"},
		TrustedProxyCIDRs:  []string{"10.0.0.0/8"},
		DisableRateLimit:   true,
	}, nil)

	// 1. Cross-org RequireMFA / SSOEnforced enforced on /v1/orgs/{orgId}/* EVEN when JWT omits org_id!
	noOrgNoMFAJWT := signES256TestJWT(t, priv, "kid-audit-http", map[string]any{
		"sub":         owner.UserID,
		"email":       owner.Email,
		"auth_method": "email",
		"iss":         "https://creators.usedante.app",
		"aud":         "dante-api",
		"exp":         time.Now().Add(time.Hour).Unix(),
	})
	reqNoMFA := httptest.NewRequest(http.MethodGet, "/v1/orgs/"+orgID+"/members", nil)
	reqNoMFA.Header.Set("Authorization", "Bearer "+noOrgNoMFAJWT)
	recNoMFA := httptest.NewRecorder()
	srv.Router().ServeHTTP(recNoMFA, reqNoMFA)
	if recNoMFA.Code != http.StatusForbidden || !strings.Contains(recNoMFA.Body.String(), `"mfa_required"`) {
		t.Fatalf("expected 403 mfa_required on /v1/orgs/{id}/members when JWT omits org_id, got %d body=%s", recNoMFA.Code, recNoMFA.Body.String())
	}

	noOrgMFANoSSOJWT := signES256TestJWT(t, priv, "kid-audit-http", map[string]any{
		"sub":          owner.UserID,
		"email":        owner.Email,
		"mfa_verified": true,
		"auth_method":  "email",
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	reqNoSSO := httptest.NewRequest(http.MethodGet, "/v1/orgs/"+orgID+"/members", nil)
	reqNoSSO.Header.Set("Authorization", "Bearer "+noOrgMFANoSSOJWT)
	recNoSSO := httptest.NewRecorder()
	srv.Router().ServeHTTP(recNoSSO, reqNoSSO)
	if recNoSSO.Code != http.StatusForbidden || !strings.Contains(recNoSSO.Body.String(), `"sso_required"`) {
		t.Fatalf("expected 403 sso_required on /v1/orgs/{id}/members when JWT omits org_id, got %d body=%s", recNoSSO.Code, recNoSSO.Body.String())
	}

	// 2. Typed auth policy errors MUST return 403 (NOT 401) across all SaaS routes!
	orgScopedNoMFAJWT := signES256TestJWT(t, priv, "kid-audit-http", map[string]any{
		"sub":         owner.UserID,
		"email":       owner.Email,
		"org_id":      orgID,
		"auth_method": "email",
		"iss":         "https://creators.usedante.app",
		"aud":         "dante-api",
		"exp":         time.Now().Add(time.Hour).Unix(),
	})
	policyRoutes := []struct {
		method string
		path   string
		body   string
	}{
		{http.MethodGet, "/v1/sync?since=0", ""},
		{http.MethodGet, "/v1/ai/status", ""},
		{http.MethodGet, "/v1/billing/status", ""},
		{http.MethodPost, "/v1/reviews", `{}`},
		{http.MethodPost, "/v1/handoff", `{}`},
		{http.MethodPost, "/v1/director/rooms", `{}`},
	}
	for _, rt := range policyRoutes {
		req := httptest.NewRequest(rt.method, rt.path, strings.NewReader(rt.body))
		req.Header.Set("Authorization", "Bearer "+orgScopedNoMFAJWT)
		if rt.body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		rec := httptest.NewRecorder()
		srv.Router().ServeHTTP(rec, req)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("%s %s with MFA-required policy error returned %d (want 403), body=%s", rt.method, rt.path, rec.Code, rec.Body.String())
		}
	}

	// 3. org/handlers.go audit log IPHash MUST ignore spoofed X-Forwarded-For from untrusted RemoteAddr.
	fullAuthedJWT := signES256TestJWT(t, priv, "kid-audit-http", map[string]any{
		"sub":          owner.UserID,
		"email":        owner.Email,
		"org_id":       orgID,
		"mfa_verified": true,
		"auth_method":  "sso",
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	createKitReq := httptest.NewRequest(http.MethodPost, "/v1/orgs/"+orgID+"/brand-kits", strings.NewReader(`{"name":"Audit Channel"}`))
	createKitReq.RemoteAddr = "198.51.100.55:44321" // untrusted direct client
	createKitReq.Header.Set("X-Forwarded-For", "203.0.113.1, 10.0.0.1")
	createKitReq.Header.Set("Authorization", "Bearer "+fullAuthedJWT)
	createKitReq.Header.Set("Content-Type", "application/json")
	createKitRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(createKitRec, createKitReq)
	if createKitRec.Code != http.StatusCreated {
		t.Fatalf("POST brand-kits status = %d body=%s", createKitRec.Code, createKitRec.Body.String())
	}

	events, err := orgSvc.ListAuditEvents(context.Background(), auth.Principal{
		UserID:      owner.UserID,
		MFAVerified: true,
		AuthMethod:  "sso",
	}, orgID, 5)
	if err != nil || len(events) == 0 {
		t.Fatalf("ListAuditEvents: %+v err=%v", events, err)
	}
	wantRealSum := sha256.Sum256([]byte("198.51.100.55"))
	wantRealHash := hex.EncodeToString(wantRealSum[:])
	spoofSum := sha256.Sum256([]byte("203.0.113.1"))
	spoofHash := hex.EncodeToString(spoofSum[:16])
	if events[0].IPHash != wantRealHash || events[0].IPHash == spoofHash {
		t.Fatalf("audit event IPHash trusted spoofed XFF: got %q, want %q", events[0].IPHash, wantRealHash)
	}

	// 4. CORSMiddleware rejects Origin with path/query/userinfo and emits strictly normalized origin.
	corsUpperReq := httptest.NewRequest(http.MethodGet, "/healthz", nil)
	corsUpperReq.Header.Set("Origin", "HTTPS://CREATORS.USEDANTE.APP")
	corsUpperRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(corsUpperRec, corsUpperReq)
	if got := corsUpperRec.Header().Get("Access-Control-Allow-Origin"); got != "https://creators.usedante.app" {
		t.Fatalf("expected normalized ACAO, got %q", got)
	}
	corsPathReq := httptest.NewRequest(http.MethodOptions, "/v1/orgs", nil)
	corsPathReq.Header.Set("Origin", "https://creators.usedante.app/evil")
	corsPathRec := httptest.NewRecorder()
	srv.Router().ServeHTTP(corsPathRec, corsPathReq)
	if corsPathRec.Code != http.StatusForbidden || corsPathRec.Header().Get("Access-Control-Allow-Origin") != "" {
		t.Fatalf("CORS Origin with path must be rejected: status=%d acao=%q", corsPathRec.Code, corsPathRec.Header().Get("Access-Control-Allow-Origin"))
	}
}

type staticAPIKeyVerifier struct {
	principals map[string]auth.Principal
}

func (v *staticAPIKeyVerifier) VerifyToken(_ context.Context, rawToken string) (auth.Principal, error) {
	if p, ok := v.principals[rawToken]; ok {
		return p, nil
	}
	return auth.Principal{}, auth.ErrInvalidAPIKey
}

func TestAPIKeyScopeEnforcementAndGovernanceDenylist(t *testing.T) {
	t.Parallel()

	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	defer func() { _ = rdb.Close() }()
	dirHub := director.NewHub(rdb, "pod-apikey-scopes")
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = dirHub.Shutdown(ctx)
	}()

	orgSvc := org.NewService(org.NewMemoryStore())
	owner := auth.Principal{UserID: "usr-key-owner", Email: "owner@scope.test", Role: auth.RoleOwner}
	createdOrg, err := orgSvc.CreateOrg(context.Background(), owner, org.CreateOrgRequest{
		Name: "Scope Studio",
		Slug: "scope-studio",
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	orgID := createdOrg.Organization.ID
	wsID := createdOrg.DefaultWorkspaceID

	basePrincipal := func(scopes ...string) auth.Principal {
		return auth.Principal{
			UserID:      owner.UserID,
			Email:       owner.Email,
			OrgID:       orgID,
			WorkspaceID: wsID,
			Role:        auth.RoleOwner, // even owner-level API key is constrained by scopes & governance denylist
			AuthMethod:  "api_key",
			IsAPIKey:    true,
			Scopes:      scopes,
		}
	}

	verifier := &staticAPIKeyVerifier{
		principals: map[string]auth.Principal{
			"dante_zero_scope_key":      basePrincipal(),
			"dante_scripts_read_key":    basePrincipal("scripts:read"),
			"dante_scripts_write_key":   basePrincipal("scripts:write"),
			"dante_director_key":        basePrincipal("director:control"),
			"dante_handoff_key":         basePrincipal("handoff:export"),
			"dante_all_scopes_key":      basePrincipal("scripts:read", "scripts:write", "director:control", "handoff:export"),
		},
	}

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:         verifier,
		OrgService:       orgSvc,
		BillingService:   billing.NewService(billing.ServiceConfig{Store: billing.NewMemoryStore()}),
		SyncStore:        dantesync.NewMemoryStore(),
		ReviewStore:      reviews.NewMemoryStore(),
		HandoffStore:     handoff.NewMemoryStore(),
		DirectorHub:      dirHub,
		DisableRateLimit: true,
	}, nil)

	doKeyReq := func(method, path, apiKey, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("X-API-Key", apiKey)
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		rec := httptest.NewRecorder()
		srv.Router().ServeHTTP(rec, req)
		return rec
	}

	// (a) API key with zero scopes MUST fail closed with 403 everywhere.
	for _, tc := range []struct {
		method, path, body string
	}{
		{http.MethodGet, "/v1/sync", ""},
		{http.MethodGet, "/v1/orgs", ""},
		{http.MethodGet, "/v1/reviews", ""},
		{http.MethodGet, "/v1/billing/status", ""},
		{http.MethodPost, "/v1/sync", `{"records":[]}`},
		{http.MethodPost, "/v1/director/rooms", `{"scriptId":"s1","scriptTitle":"T","initialText":"Hi"}`},
		{http.MethodPost, "/v1/handoff", `{"scriptId":"s1","scriptTitle":"T","inlineFiles":[{"filename":"c.srt","content":"hi"}]}`},
	} {
		rec := doKeyReq(tc.method, tc.path, "dante_zero_scope_key", tc.body)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("zero-scope key %s %s = %d, want 403 (body=%s)", tc.method, tc.path, rec.Code, rec.Body.String())
		}
	}

	// (b) scripts:read key -> 200 on GET /v1/sync, GET /v1/orgs, GET /v1/orgs/{id}/security, GET /v1/reviews, GET /v1/billing/status;
	//     403 on mutations and other domains.
	for _, path := range []string{"/v1/sync", "/v1/orgs", "/v1/orgs/" + orgID + "/security", "/v1/reviews", "/v1/billing/status"} {
		rec := doKeyReq(http.MethodGet, path, "dante_scripts_read_key", "")
		if rec.Code != http.StatusOK {
			t.Fatalf("scripts:read GET %s = %d, want 200 (body=%s)", path, rec.Code, rec.Body.String())
		}
	}
	for _, tc := range []struct {
		method, path, body string
	}{
		{http.MethodPost, "/v1/sync", `{"records":[]}`},
		{http.MethodPatch, "/v1/orgs/" + orgID + "/security", `{"require_mfa":true}`},
		{http.MethodPost, "/v1/billing/refunds", `{}`},
		{http.MethodPost, "/v1/director/rooms", `{"scriptId":"s1","scriptTitle":"T","initialText":"Hi"}`},
		{http.MethodPost, "/v1/handoff", `{"scriptId":"s1","scriptTitle":"T","inlineFiles":[{"filename":"c.srt","content":"hi"}]}`},
	} {
		rec := doKeyReq(tc.method, tc.path, "dante_scripts_read_key", tc.body)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("scripts:read %s %s = %d, want 403 (body=%s)", tc.method, tc.path, rec.Code, rec.Body.String())
		}
	}

	// Hard-deny org governance & billing mutations EVEN with all scopes + owner role!
	for _, tc := range []struct {
		method, path, body string
	}{
		{http.MethodPost, "/v1/orgs", `{"name":"Rogue","slug":"rogue"}`},
		{http.MethodPatch, "/v1/orgs/" + orgID + "/security", `{"require_mfa":false}`},
		{http.MethodPost, "/v1/orgs/" + orgID + "/members", `{"user_id":"u2","email":"u2@x.test","role":"admin"}`},
		{http.MethodDelete, "/v1/orgs/" + orgID + "/members/u2", ""},
		{http.MethodPost, "/v1/orgs/" + orgID + "/invites", `{"email":"u3@x.test","role":"editor"}`},
		{http.MethodPost, "/v1/orgs/" + orgID + "/brand-kits", `{"name":"Kit"}`},
		{http.MethodPost, "/v1/billing/checkout", `{"plan_tier":"studio"}`},
		{http.MethodPost, "/v1/billing/portal", `{}`},
		{http.MethodPost, "/v1/billing/cancel", `{}`},
		{http.MethodPost, "/v1/billing/refunds", `{}`},
	} {
		rec := doKeyReq(tc.method, tc.path, "dante_all_scopes_key", tc.body)
		if rec.Code != http.StatusForbidden {
			t.Fatalf("all-scopes key MUST be hard-denied on %s %s: got %d, want 403", tc.method, tc.path, rec.Code)
		}
	}

	// (c) director:control key -> 201 on POST /v1/director/rooms, 403 on POST /v1/handoff and POST /v1/sync.
	dirOK := doKeyReq(http.MethodPost, "/v1/director/rooms", "dante_director_key", `{"scriptId":"s1","scriptTitle":"Dir","initialText":"Hello"}`)
	if dirOK.Code != http.StatusCreated {
		t.Fatalf("director:control POST /v1/director/rooms = %d, want 201 (body=%s)", dirOK.Code, dirOK.Body.String())
	}
	dirBlockHandoff := doKeyReq(http.MethodPost, "/v1/handoff", "dante_director_key", `{"scriptId":"s1","scriptTitle":"T","inlineFiles":[{"filename":"c.srt","content":"hi"}]}`)
	if dirBlockHandoff.Code != http.StatusForbidden {
		t.Fatalf("director:control POST /v1/handoff = %d, want 403", dirBlockHandoff.Code)
	}

	// (d) handoff:export key -> 201 on POST /v1/handoff, 403 on POST /v1/director/rooms.
	hoOK := doKeyReq(http.MethodPost, "/v1/handoff", "dante_handoff_key", `{"scriptId":"s1","scriptTitle":"Handoff","inlineFiles":[{"filename":"c.srt","content":"hi"}]}`)
	if hoOK.Code != http.StatusCreated {
		t.Fatalf("handoff:export POST /v1/handoff = %d, want 201 (body=%s)", hoOK.Code, hoOK.Body.String())
	}
	hoBlockDir := doKeyReq(http.MethodPost, "/v1/director/rooms", "dante_handoff_key", `{"scriptId":"s1","scriptTitle":"Dir","initialText":"Hello"}`)
	if hoBlockDir.Code != http.StatusForbidden {
		t.Fatalf("handoff:export POST /v1/director/rooms = %d, want 403", hoBlockDir.Code)
	}

	// (e) scripts:write key -> 200 on GET /v1/sync and POST /v1/sync.
	if rec := doKeyReq(http.MethodGet, "/v1/sync", "dante_scripts_write_key", ""); rec.Code != http.StatusOK {
		t.Fatalf("scripts:write GET /v1/sync = %d, want 200", rec.Code)
	}
	if rec := doKeyReq(http.MethodPost, "/v1/sync", "dante_scripts_write_key", `{"records":[]}`); rec.Code != http.StatusOK {
		t.Fatalf("scripts:write POST /v1/sync = %d, want 200", rec.Code)
	}
}

func TestDirectorPublicRateLimitAndPathNormalization(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 8, 1, 12, 0, 0, 0, time.UTC)
	rl := dantehttp.RateLimitMiddleware(dantehttp.RateLimitConfig{
		PublicRatePerMin: 60,
		PublicBurst:      2,
		APIRatePerMin:    600,
		APIBurst:         20,
		Now:              func() time.Time { return now },
	})(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	}))

	// POST /v1/director/rooms/{id}/pair and GET /v1/director/rooms/{id}/ws share the tight "public" burst=2 bucket,
	// even when obfuscated with double slashes or dot segments.
	for i, p := range []string{
		"/v1/director/rooms/room-abc/pair",
		"//v1/./director/rooms/room-abc/ws",
	} {
		req := httptest.NewRequest(http.MethodPost, p, nil)
		req.RemoteAddr = "198.51.100.77:12345"
		rec := httptest.NewRecorder()
		rl.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("request %d (%s) = %d, want 200", i+1, p, rec.Code)
		}
	}
	req3 := httptest.NewRequest(http.MethodPost, "/v1/director/rooms/room-abc/pair", nil)
	req3.RemoteAddr = "198.51.100.77:12345"
	rec3 := httptest.NewRecorder()
	rl.ServeHTTP(rec3, req3)
	if rec3.Code != http.StatusTooManyRequests {
		t.Fatalf("3rd request to director public pair/ws bucket expected 429, got %d", rec3.Code)
	}

	// MaxBodyBytesMiddleware normalizes paths via path.Clean so //v1/billing/webhooks/stripe still gets 256 KiB cap.
	mb := dantehttp.MaxBodyBytesMiddleware()(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		_, err := io.ReadAll(r.Body)
		if err != nil {
			w.WriteHeader(http.StatusRequestEntityTooLarge)
			return
		}
		w.WriteHeader(http.StatusOK)
	}))
	oversized := bytes.Repeat([]byte("a"), 300<<10) // 300 KiB > 256 KiB webhook cap
	reqMB := httptest.NewRequest(http.MethodPost, "//v1/./billing/webhooks/stripe", bytes.NewReader(oversized))
	recMB := httptest.NewRecorder()
	mb.ServeHTTP(recMB, reqMB)
	if recMB.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for obfuscated webhook path >256KiB, got %d", recMB.Code)
	}
}

func TestRound3BRateLimitHardeningAndPerUserNAT(t *testing.T) {
	t.Parallel()

	t.Run("ipv6_slash64_normalization_blocks_host_bit_rotation", func(t *testing.T) {
		t.Parallel()
		now := time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC)
		mw := dantehttp.RateLimitMiddleware(dantehttp.RateLimitConfig{
			PublicRatePerMin: 6,
			PublicBurst:      2,
			Now:              func() time.Time { return now },
		})(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusOK)
		}))

		// Three different host addresses in the SAME /64 share one bucket (burst=2 -> 3rd is 429).
		sameSlash64 := []string{
			"[2001:db8:abcd:0012::1]:1111",
			"[2001:db8:abcd:0012::2]:2222",
			"[2001:db8:abcd:0012:ffff:ffff:ffff:9999]:3333",
		}
		for i, addr := range sameSlash64 {
			req := httptest.NewRequest(http.MethodGet, "/v1/reviews/tok-v6", nil)
			req.RemoteAddr = addr
			rec := httptest.NewRecorder()
			mw.ServeHTTP(rec, req)
			want := http.StatusOK
			if i == 2 {
				want = http.StatusTooManyRequests
			}
			if rec.Code != want {
				t.Fatalf("IPv6 req %d (%s) status = %d, want %d", i+1, addr, rec.Code, want)
			}
		}

		// A distinct /64 prefix gets its own independent bucket.
		otherReq := httptest.NewRequest(http.MethodGet, "/v1/reviews/tok-v6", nil)
		otherReq.RemoteAddr = "[2001:db8:abcd:0013::1]:4444"
		otherRec := httptest.NewRecorder()
		mw.ServeHTTP(otherRec, otherReq)
		if otherRec.Code != http.StatusOK {
			t.Fatalf("distinct IPv6 /64 status = %d, want 200", otherRec.Code)
		}
	})

	t.Run("o1_lru_overflow_never_evicts_active_buckets_and_reclaims_idle", func(t *testing.T) {
		t.Parallel()
		var clockMu sync.Mutex
		curTime := time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC)
		nowFn := func() time.Time {
			clockMu.Lock()
			defer clockMu.Unlock()
			return curTime
		}

		mw := dantehttp.RateLimitMiddleware(dantehttp.RateLimitConfig{
			APIRatePerMin: 6,
			APIBurst:      2,
			MaxKeys:       3,
			Now:           nowFn,
		})(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusOK)
		}))

		// Fill all 3 bucket slots and exhaust IP-1.
		for _, ip := range []string{"198.51.100.1:1000", "198.51.100.2:1000", "198.51.100.3:1000"} {
			for range 2 {
				req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
				req.RemoteAddr = ip
				rec := httptest.NewRecorder()
				mw.ServeHTTP(rec, req)
				if rec.Code != http.StatusOK {
					t.Fatalf("fill %s status = %d, want 200", ip, rec.Code)
				}
			}
		}

		// Spray 200 distinct IPs concurrently at the same timestamp -> must fall into overflow
		// and NEVER evict the active limited bucket for 198.51.100.1!
		var wg sync.WaitGroup
		for i := range 200 {
			wg.Add(1)
			go func(idx int) {
				defer wg.Done()
				req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
				req.RemoteAddr = fmt.Sprintf("203.0.113.%d:%d", (idx%250)+1, 1000+idx)
				rec := httptest.NewRecorder()
				mw.ServeHTTP(rec, req)
			}(i)
		}
		wg.Wait()

		// 198.51.100.1 MUST still be rate-limited (429) — proving active buckets were never evicted!
		checkReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		checkReq.RemoteAddr = "198.51.100.1:1000"
		checkRec := httptest.NewRecorder()
		mw.ServeHTTP(checkRec, checkReq)
		if checkRec.Code != http.StatusTooManyRequests {
			t.Fatalf("active bucket 198.51.100.1 was evicted under spray: got %d, want 429", checkRec.Code)
		}

		// Advance clock by 11 minutes (> 10m idle threshold) -> LRU tail is reclaimed in O(1) for a new IP!
		clockMu.Lock()
		curTime = curTime.Add(11 * time.Minute)
		clockMu.Unlock()

		freshReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		freshReq.RemoteAddr = "192.0.2.99:5000"
		freshRec := httptest.NewRecorder()
		mw.ServeHTTP(freshRec, freshReq)
		if freshRec.Code != http.StatusOK {
			t.Fatalf("new IP after 11m idle eviction got %d, want 200", freshRec.Code)
		}
	})

	t.Run("per_user_allowance_without_unverified_nat_multiplier_and_covers_all_routes", func(t *testing.T) {
		t.Parallel()
		now := time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC)
		priv, jwk := newTestES256Pair(t, "kid-nat-1")
		verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
			Issuer:     "https://creators.usedante.app",
			Audience:   "dante-api",
			StaticKeys: []auth.JWK{jwk},
			Now:        func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}

		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		dirHub := director.NewHub(rdb, "pod-rl-1")
		defer func() {
			ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
			defer cancel()
			_ = dirHub.Shutdown(ctx)
		}()

		orgSvc := org.NewService(org.NewMemoryStore())
		srv := dantehttp.NewServer(dantehttp.Config{
			Verifier:     verifier,
			OrgService:   orgSvc,
			ReviewStore:  reviews.NewMemoryStore(),
			HandoffStore: handoff.NewMemoryStore(),
			DirectorHub:  dirHub,
			RateLimitConfig: &dantehttp.RateLimitConfig{
				APIRatePerMin: 12,
				APIBurst:      2,
				Now:           func() time.Time { return now },
			},
		}, nil)
		router := srv.Router()

		tokUserA := signES256TestJWT(t, priv, "kid-nat-1", map[string]any{
			"sub":          "user-nat-a",
			"org_id":       "org-rl-a",
			"workspace_id": "ws-rl-a",
			"role":         "creator",
			"iss":          "https://creators.usedante.app",
			"aud":          "dante-api",
			"exp":          now.Add(time.Hour).Unix(),
		})
		tokUserB := signES256TestJWT(t, priv, "kid-nat-1", map[string]any{
			"sub":          "user-nat-b",
			"org_id":       "org-rl-b",
			"workspace_id": "ws-rl-b",
			"role":         "creator",
			"iss":          "https://creators.usedante.app",
			"aud":          "dante-api",
			"exp":          now.Add(time.Hour).Unix(),
		})

		doReq := func(method, path, token, remoteAddr, body string) *httptest.ResponseRecorder {
			req := httptest.NewRequest(method, path, strings.NewReader(body))
			req.RemoteAddr = remoteAddr
			if token != "" {
				req.Header.Set("Authorization", "Bearer "+token)
			}
			if body != "" {
				req.Header.Set("Content-Type", "application/json")
			}
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, req)
			return rec
		}

		// 1. Unverified bogus Bearer token MUST NOT get a 4x NAT multiplier:
		//    standard APIBurst=2 applies pre-auth (2x 401, 3rd -> 429!).
		for i := range 2 {
			if rec := doReq(http.MethodGet, "/v1/orgs", "bogus.invalid.jwt", "198.51.100.10:1111", ""); rec.Code != http.StatusUnauthorized {
				t.Fatalf("bogus token req %d = %d, want 401", i+1, rec.Code)
			}
		}
		if rec := doReq(http.MethodGet, "/v1/orgs", "bogus.invalid.jwt", "198.51.100.10:1111", ""); rec.Code != http.StatusTooManyRequests {
			t.Fatalf("bogus token 3rd req = %d, want 429 (must not receive 4x unverified NAT multiplier)", rec.Code)
		}

		// 2. User A gets burst=2 OK, 3rd returns 429 even when rotating client IP (per-user bucket enforced).
		for i := range 2 {
			if rec := doReq(http.MethodGet, "/v1/orgs", tokUserA, fmt.Sprintf("198.51.100.%d:4242", 50+i), ""); rec.Code != http.StatusOK {
				t.Fatalf("userA req %d = %d, want 200", i+1, rec.Code)
			}
		}
		if rec := doReq(http.MethodGet, "/v1/orgs", tokUserA, "203.0.113.88:9999", ""); rec.Code != http.StatusTooManyRequests {
			t.Fatalf("userA rotating IP = %d, want 429 (per-user bucket enforced)", rec.Code)
		}

		// 3. Per-user bucket ALSO enforced across /v1/reviews, /v1/handoff, /v1/director/rooms even across rotating IPs!
		if rec := doReq(http.MethodGet, "/v1/reviews", tokUserA, "203.0.113.89:9999", ""); rec.Code != http.StatusTooManyRequests {
			t.Fatalf("userA exhausted bucket on GET /v1/reviews = %d, want 429", rec.Code)
		}
		if rec := doReq(http.MethodPost, "/v1/handoff", tokUserA, "203.0.113.90:9999", `{}`); rec.Code != http.StatusTooManyRequests {
			t.Fatalf("userA exhausted bucket on POST /v1/handoff = %d, want 429", rec.Code)
		}
		if rec := doReq(http.MethodPost, "/v1/director/rooms", tokUserA, "203.0.113.91:9999", `{}`); rec.Code != http.StatusTooManyRequests {
			t.Fatalf("userA exhausted bucket on POST /v1/director/rooms = %d, want 429", rec.Code)
		}

		// 4. User B on independent IP gets their own burst=2 across /v1/reviews and /v1/director/rooms, then 429 on 3rd!
		if rec := doReq(http.MethodGet, "/v1/reviews", tokUserB, "203.0.113.101:5555", ""); rec.Code != http.StatusOK {
			t.Fatalf("userB req 1 GET /v1/reviews = %d, want 200", rec.Code)
		}
		if rec := doReq(http.MethodPost, "/v1/director/rooms", tokUserB, "203.0.113.102:5555", `{"scriptId":"s1","scriptTitle":"T","initialText":"Hi"}`); rec.Code != http.StatusCreated {
			t.Fatalf("userB req 2 POST /v1/director/rooms = %d, want 201", rec.Code)
		}
		if rec := doReq(http.MethodGet, "/v1/reviews", tokUserB, "203.0.113.103:5555", ""); rec.Code != http.StatusTooManyRequests {
			t.Fatalf("userB req 3 GET /v1/reviews across rotating IPs = %d, want 429", rec.Code)
		}
	})
}

func TestRound4BHTTPAuthBoundariesAndRevocation503(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 10, 1, 12, 0, 0, 0, time.UTC)
	priv, jwk := newTestES256Pair(t, "kid-r4-http")
	jwksVerifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		StaticKeys: []auth.JWK{jwk},
		Now:        func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	orgSvc := org.NewService(org.NewMemoryStore())
	owner := auth.Principal{UserID: "usr-r4-owner", Email: "owner@r4.test", Role: auth.RoleOwner}
	orgA, err := orgSvc.CreateOrg(context.Background(), owner, org.CreateOrgRequest{Name: "R4 Org A", Slug: "r4-org-a"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg A: %v", err)
	}
	orgB, err := orgSvc.CreateOrg(context.Background(), owner, org.CreateOrgRequest{Name: "R4 Org B", Slug: "r4-org-b"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg B: %v", err)
	}

	baSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Key string `json:"key"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		switch req.Key {
		case "dante_r4_orgA_creator_key":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_r4_creator",
					"referenceId": owner.UserID,
					"orgId":       orgA.Organization.ID,
					"workspaceId": orgA.DefaultWorkspaceID,
					"role":        "creator",
					"scopes":      []string{"scripts:read", "scripts:write", "director:control", "handoff:export"},
					"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
					"enabled":     true,
				},
			})
		case "dante_r4_orgA_owner_key":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_r4_owner",
					"referenceId": owner.UserID,
					"orgId":       orgA.Organization.ID,
					"workspaceId": orgA.DefaultWorkspaceID,
					"role":        "owner",
					"scopes":      []string{"scripts:read", "scripts:write"},
					"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
					"enabled":     true,
				},
			})
		case "dante_r4_unscoped_key_123":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_r4_unscoped",
					"referenceId": owner.UserID,
					"orgId":       "",
					"role":        "creator",
					"scopes":      []string{"scripts:read"},
					"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
					"enabled":     true,
				},
			})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"valid": false})
		}
	}))
	defer baSrv.Close()

	baClient, err := auth.NewBetterAuthClient(auth.BetterAuthConfig{
		AuthOrigin:     baSrv.URL,
		APIKeyCacheTTL: time.Minute,
		Now:            func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewBetterAuthClient: %v", err)
	}

	mrRev := miniredis.RunT(t)
	rdbRev := redis.NewClient(&redis.Options{Addr: mrRev.Addr()})
	defer func() { _ = rdbRev.Close() }()
	revStore := auth.NewRedisRevocationStore(rdbRev)

	mrDir := miniredis.RunT(t)
	rdbDir := redis.NewClient(&redis.Options{Addr: mrDir.Addr()})
	defer func() { _ = rdbDir.Close() }()
	dirHub := director.NewHub(rdbDir, "pod-r4-http")
	defer func() {
		ctx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = dirHub.Shutdown(ctx)
	}()

	comp := auth.NewCompositeAuthenticator(auth.CompositeAuthenticatorConfig{
		JWKS:       jwksVerifier,
		BetterAuth: baClient,
		Revocation: revStore,
		LivePolicyResolver: func(ctx context.Context, p auth.Principal) (auth.PolicySnapshot, error) {
			m, active, resolveErr := orgSvc.ResolveLivePolicy(ctx, p.OrgID, p.UserID)
			if resolveErr != nil {
				return auth.PolicySnapshot{}, resolveErr
			}
			if !active {
				return auth.PolicySnapshot{ActiveMember: false}, nil
			}
			return auth.PolicySnapshot{
				OrgID:               m.Organization.ID,
				DefaultWorkspaceID:  m.DefaultWorkspaceID,
				AllowedWorkspaces:   []string{m.DefaultWorkspaceID},
				Role:                m.Role,
				PlanTier:            m.Organization.PlanTier,
				EnforceLocalOnlyNDA: m.Organization.EnforceLocalOnlyMedia,
				AllowHostedAI:       m.Organization.AllowHostedAI,
				SSOEnforced:         m.Organization.SSOEnforced,
				RequireMFA:          m.Organization.RequireMFA,
				ActiveMember:        true,
			}, nil
		},
	})

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:         comp,
		OrgService:       orgSvc,
		SyncStore:        dantesync.NewMemoryStore(),
		ReviewStore:      reviews.NewMemoryStore(),
		HandoffStore:     handoff.NewMemoryStore(),
		DirectorHub:      dirHub,
		DisableRateLimit: true,
	}, nil)
	router := srv.Router()

	ownerJWT := signES256TestJWT(t, priv, "kid-r4-http", map[string]any{
		"sub":          owner.UserID,
		"email":        owner.Email,
		"org_id":       orgA.Organization.ID,
		"workspace_id": orgA.DefaultWorkspaceID,
		"role":         "owner",
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"iat":          now.Add(-time.Minute).Unix(),
		"exp":          now.Add(time.Hour).Unix(),
	})

	doAPIKey := func(method, path, key, body string) *httptest.ResponseRecorder {
		req := httptest.NewRequest(method, path, strings.NewReader(body))
		req.Header.Set("X-API-Key", key)
		if body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, req)
		return rec
	}

	// 1. P2: Smuggling a valid JWT inside X-API-Key MUST return 401 Unauthorized.
	smuggleRec := doAPIKey(http.MethodGet, "/v1/orgs", ownerJWT, "")
	if smuggleRec.Code != http.StatusUnauthorized {
		t.Fatalf("JWT smuggled in X-API-Key status = %d, want 401", smuggleRec.Code)
	}

	// 2. P1-1: Org-A-scoped API key listing /v1/orgs sees ONLY Org A (not Org B).
	listRec := doAPIKey(http.MethodGet, "/v1/orgs", "dante_r4_orgA_creator_key", "")
	if listRec.Code != http.StatusOK {
		t.Fatalf("GET /v1/orgs with orgA key status = %d body=%s", listRec.Code, listRec.Body.String())
	}
	var listResp struct {
		Orgs []org.OrgMembership `json:"orgs"`
	}
	if err := json.NewDecoder(listRec.Body).Decode(&listResp); err != nil {
		t.Fatalf("decode /v1/orgs: %v", err)
	}
	if len(listResp.Orgs) != 1 || listResp.Orgs[0].Organization.ID != orgA.Organization.ID {
		t.Fatalf("expected only Org A in /v1/orgs response, got %+v", listResp.Orgs)
	}

	// 3. P1-1: Org-A-scoped API key CANNOT read Org B routes -> 403 cross_tenant_workspace.
	for _, crossPath := range []string{
		"/v1/orgs/" + orgB.Organization.ID + "/security",
		"/v1/orgs/" + orgB.Organization.ID + "/members",
		"/v1/orgs/" + orgB.Organization.ID + "/brand-kits",
		"/v1/orgs/" + orgB.Organization.ID + "/audit-logs",
	} {
		rec := doAPIKey(http.MethodGet, crossPath, "dante_r4_orgA_creator_key", "")
		if rec.Code != http.StatusForbidden {
			t.Fatalf("cross-tenant GET %s status = %d, want 403 (body=%s)", crossPath, rec.Code, rec.Body.String())
		}
	}

	// 4. P1-1: Unscoped API key (empty OrgID) rejected with 403 on /v1/orgs and /v1/orgs/{id}/security.
	for _, p := range []string{"/v1/orgs", "/v1/orgs/" + orgA.Organization.ID + "/security"} {
		rec := doAPIKey(http.MethodGet, p, "dante_r4_unscoped_key_123", "")
		if rec.Code != http.StatusForbidden {
			t.Fatalf("unscoped key GET %s status = %d, want 403", p, rec.Code)
		}
	}

	// 5. P1-1 & P1-2: GET /v1/orgs/{orgA}/audit-logs MUST return 403 for BOTH creator AND owner API keys!
	for _, key := range []string{"dante_r4_orgA_creator_key", "dante_r4_orgA_owner_key"} {
		rec := doAPIKey(http.MethodGet, "/v1/orgs/"+orgA.Organization.ID+"/audit-logs", key, "")
		if rec.Code != http.StatusForbidden {
			t.Fatalf("GET audit-logs with %s status = %d, want 403", key, rec.Code)
		}
	}

	// 6. P1-2: Owner-minted creator API key CANNOT revoke reviews (DELETE /v1/reviews/{token} -> 403)!
	createRevRec := doAPIKey(http.MethodPost, "/v1/reviews", "dante_r4_orgA_creator_key",
		`{"revision":{"scriptId":"s-r4","title":"R4 Review","body":"Hello","version":1}}`)
	if createRevRec.Code != http.StatusCreated {
		t.Fatalf("POST /v1/reviews status = %d body=%s", createRevRec.Code, createRevRec.Body.String())
	}
	var createdRev reviews.CreateReviewResponse
	_ = json.NewDecoder(createRevRec.Body).Decode(&createdRev)

	revokeByCreatorKey := doAPIKey(http.MethodDelete, "/v1/reviews/"+createdRev.Token, "dante_r4_orgA_creator_key", "")
	if revokeByCreatorKey.Code != http.StatusForbidden {
		t.Fatalf("owner-minted creator API key DELETE /v1/reviews/{token} = %d, want 403 (role must NOT escalate to owner)", revokeByCreatorKey.Code)
	}

	// 7. P1-2: Demoting owner to editor clamps the creator API key down to editor (blocks creator-only routes!).
	if err := orgSvc.SyncExternalMemberRole(context.Background(), orgA.Organization.ID, owner.UserID, auth.RoleEditor); err != nil {
		t.Fatalf("demote owner to editor: %v", err)
	}
	dirAfterDemote := doAPIKey(http.MethodPost, "/v1/director/rooms", "dante_r4_orgA_creator_key",
		`{"scriptId":"s-r4","scriptTitle":"Dir","initialText":"Hello"}`)
	if dirAfterDemote.Code != http.StatusForbidden {
		t.Fatalf("demoted owner's creator API key POST /v1/director/rooms = %d, want 403 (clamped to editor)", dirAfterDemote.Code)
	}
	syncDeleteAfterDemote := doAPIKey(http.MethodPost, "/v1/sync", "dante_r4_orgA_creator_key",
		`{"records":[{"id":"r1","kind":"script","payload":{"a":1},"deleted":true,"updatedAt":"2026-10-01T12:00:00Z"}]}`)
	if syncDeleteAfterDemote.Code != http.StatusForbidden {
		t.Fatalf("demoted owner's creator API key POST /v1/sync delete = %d, want 403 (clamped to editor)", syncDeleteAfterDemote.Code)
	}

	// Restore owner role so we can verify 503 mapping on revocation store outage.
	if err := orgSvc.SyncExternalMemberRole(context.Background(), orgA.Organization.ID, owner.UserID, auth.RoleOwner); err != nil {
		t.Fatalf("restore owner role: %v", err)
	}

	// 8. P2: Revocation store outage MUST map to HTTP 503 across reviews, handoff, and director routes!
	mrRev.Close()
	for _, tc := range []struct {
		method, path, body string
	}{
		{http.MethodGet, "/v1/reviews", ""},
		{http.MethodPost, "/v1/reviews", `{"revision":{"scriptId":"s1","title":"T","body":"B","version":1}}`},
		{http.MethodDelete, "/v1/reviews/" + createdRev.Token, ""},
		{http.MethodPost, "/v1/handoff", `{"scriptId":"s1","scriptTitle":"T","inlineFiles":[{"filename":"c.srt","content":"hi"}]}`},
		{http.MethodDelete, "/v1/handoff/some-tok", ""},
		{http.MethodPost, "/v1/director/rooms", `{"scriptId":"s1","scriptTitle":"T","initialText":"Hi"}`},
	} {
		req := httptest.NewRequest(tc.method, tc.path, strings.NewReader(tc.body))
		req.Header.Set("Authorization", "Bearer "+ownerJWT)
		if tc.body != "" {
			req.Header.Set("Content-Type", "application/json")
		}
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, req)
		if rec.Code != http.StatusServiceUnavailable {
			t.Fatalf("%s %s during Redis revocation outage = %d, want 503 (body=%s)", tc.method, tc.path, rec.Code, rec.Body.String())
		}
	}
}

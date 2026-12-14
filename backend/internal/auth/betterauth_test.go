// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"bytes"
	"context"
	"crypto/tls"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strconv"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/redis/go-redis/v9"
)

func TestHardenedJWKSVerifierSecurityChecks(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	ecPriv, ecJWK := generateES256Key(t, "kid-hardened-1")
	edPriv, edJWK := generateEd25519Key(t, "kid-ed-hardened-1")

	t.Run("empty_kid_rejected_in_static_jwk", func(t *testing.T) {
		t.Parallel()
		badJWK := ecJWK
		badJWK.Kid = ""
		if _, err := NewJWKSVerifier(JWKSConfig{StaticKeys: []JWK{badJWK}}); err == nil {
			t.Fatal("expected error for empty static jwk kid")
		}
	})

	t.Run("non_https_non_loopback_jwks_url_rejected", func(t *testing.T) {
		t.Parallel()
		if _, err := NewJWKSVerifier(JWKSConfig{JWKSURL: "http://auth.example.com/api/auth/jwks"}); !errors.Is(err, ErrInvalidRemoteURL) {
			t.Fatalf("expected ErrInvalidRemoteURL for non-loopback http, got %v", err)
		}
		if _, err := NewJWKSVerifier(JWKSConfig{JWKSURL: "file:///etc/passwd"}); !errors.Is(err, ErrInvalidRemoteURL) {
			t.Fatalf("expected ErrInvalidRemoteURL for file scheme, got %v", err)
		}
		if _, err := NewJWKSVerifier(JWKSConfig{JWKSURL: "http://127.0.0.1:8787/api/auth/jwks"}); err != nil {
			t.Fatalf("expected loopback http to succeed, got %v", err)
		}
		if _, err := NewJWKSVerifier(JWKSConfig{JWKSURL: "http://localhost:8787/api/auth/jwks"}); err != nil {
			t.Fatalf("expected localhost http to succeed, got %v", err)
		}
		if _, err := NewJWKSVerifier(JWKSConfig{JWKSURL: "http://[::1]:8787/api/auth/jwks"}); err != nil {
			t.Fatalf("expected ::1 http to succeed, got %v", err)
		}
	})

	verifier, err := NewJWKSVerifier(JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		StaticKeys: []JWK{ecJWK, edJWK},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	t.Run("empty_kid_in_jwt_header_rejected", func(t *testing.T) {
		t.Parallel()
		tok := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "typ": "JWT"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrMalformedToken) {
			t.Fatalf("expected ErrMalformedToken for missing kid, got %v", err)
		}
	})

	t.Run("oversized_jwt_rejected", func(t *testing.T) {
		t.Parallel()
		tok := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-hardened-1", "typ": "JWT"},
			map[string]any{
				"sub":     "user-1",
				"iss":     "https://creators.usedante.app",
				"aud":     "dante-api",
				"padding": strings.Repeat("a", maxJWTBytes),
				"exp":     now.Add(time.Hour).Unix(),
			},
		)
		if len(tok) <= maxJWTBytes {
			t.Fatalf("test token not > %d bytes", maxJWTBytes)
		}
		if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrMalformedToken) {
			t.Fatalf("expected ErrMalformedToken for >16KiB jwt, got %v", err)
		}
	})

	t.Run("typ_validation", func(t *testing.T) {
		t.Parallel()
		badTyp := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-hardened-1", "typ": "refresh+jwt"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), badTyp); !errors.Is(err, ErrMalformedToken) {
			t.Fatalf("expected ErrMalformedToken for bad typ, got %v", err)
		}

		atJWT := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-hardened-1", "typ": "at+jwt"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), atJWT); err != nil {
			t.Fatalf("expected at+jwt typ to pass, got %v", err)
		}
	})

	t.Run("overflow_numeric_date_rejected", func(t *testing.T) {
		t.Parallel()
		overflowTok := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-hardened-1", "typ": "JWT"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": 4102444801, // > year 2100
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), overflowTok); !errors.Is(err, ErrMalformedClaims) {
			t.Fatalf("expected ErrMalformedClaims for overflow exp, got %v", err)
		}
	})

	t.Run("rich_better_auth_claims_parsed", func(t *testing.T) {
		t.Parallel()
		iat := now.Add(-2 * time.Minute).UTC()
		tok := signEdDSAJWT(t, edPriv,
			map[string]any{"alg": "EdDSA", "kid": "kid-ed-hardened-1", "typ": "JWT"},
			map[string]any{
				"sub":            "user-rich-1",
				"email":          "creator@usedante.app",
				"org_id":         "org-rich-1",
				"role":           "admin",
				"sid":            "sess-abc-123",
				"jti":            "jti-xyz-789",
				"auth_method":    "sso",
				"sso_provider":   "okta",
				"amr":            []string{"pwd", "webauthn"},
				"email_verified": true,
				"scopes":         []string{"scripts:read", "sync:write"},
				"iat":            iat.Unix(),
				"iss":            "https://creators.usedante.app",
				"aud":            "dante-api",
				"exp":            now.Add(time.Hour).Unix(),
			},
		)
		p, err := verifier.VerifyToken(context.Background(), tok)
		if err != nil {
			t.Fatalf("VerifyToken rich claims: %v", err)
		}
		if p.SessionID != "sess-abc-123" || p.TokenID != "jti-xyz-789" ||
			p.AuthMethod != "sso" || p.SSOProvider != "okta" ||
			!p.MFAVerified || !p.EmailVerified || !p.IssuedAt.Equal(iat) ||
			len(p.Scopes) != 2 || p.Scopes[0] != "scripts:read" {
			t.Fatalf("unexpected rich principal: %+v", p)
		}
	})
}

func TestJWKSVerifierRedirectBlockedAndStaleTTLBackoff(t *testing.T) {
	t.Parallel()

	t.Run("redirect_blocked", func(t *testing.T) {
		t.Parallel()
		_, jwk := generateES256Key(t, "kid-redir")
		var targetHits atomic.Int32
		target := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			targetHits.Add(1)
			_ = json.NewEncoder(w).Encode(JWKS{Keys: []JWK{jwk}})
		}))
		defer target.Close()

		redirector := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			http.Redirect(w, r, target.URL, http.StatusFound)
		}))
		defer redirector.Close()

		v, err := NewJWKSVerifier(JWKSConfig{
			JWKSURL: redirector.URL + "/api/auth/jwks",
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}
		priv, _ := generateES256Key(t, "kid-redir")
		tok := signES256JWT(t, priv,
			map[string]any{"alg": "ES256", "kid": "kid-redir"},
			map[string]any{"sub": "u1", "exp": time.Now().Add(time.Hour).Unix()},
		)
		if _, err := v.VerifyToken(context.Background(), tok); !errors.Is(err, ErrJWKSFetchFailed) {
			t.Fatalf("expected ErrJWKSFetchFailed on redirect, got %v", err)
		}
		if targetHits.Load() != 0 {
			t.Fatalf("redirect target should never be followed, got %d hits", targetHits.Load())
		}
	})

	t.Run("stale_ttl_enforced_and_failed_refresh_backed_off", func(t *testing.T) {
		t.Parallel()
		var clockMu sync.Mutex
		now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
		nowFn := func() time.Time {
			clockMu.Lock()
			defer clockMu.Unlock()
			return now
		}
		advance := func(d time.Duration) {
			clockMu.Lock()
			now = now.Add(d)
			clockMu.Unlock()
		}

		priv, jwk := generateES256Key(t, "kid-stale")
		var failRemote atomic.Bool
		var fetchCount atomic.Int32

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			fetchCount.Add(1)
			if failRemote.Load() {
				w.WriteHeader(http.StatusServiceUnavailable)
				return
			}
			_ = json.NewEncoder(w).Encode(JWKS{Keys: []JWK{jwk}})
		}))
		defer srv.Close()

		v, err := NewJWKSVerifier(JWKSConfig{
			JWKSURL:            srv.URL + "/api/auth/jwks",
			CacheTTL:           1 * time.Minute,
			MaxStaleTTL:        5 * time.Minute,
			MinRefreshInterval: 30 * time.Second,
			Now:                nowFn,
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}

		tok := signES256JWT(t, priv,
			map[string]any{"alg": "ES256", "kid": "kid-stale"},
			map[string]any{"sub": "u-stale", "exp": now.Add(2 * time.Hour).Unix()},
		)

		// Initial cold fetch succeeds.
		if _, err := v.VerifyToken(context.Background(), tok); err != nil {
			t.Fatalf("initial verify failed: %v", err)
		}
		if fetchCount.Load() != 1 {
			t.Fatalf("expected 1 fetch, got %d", fetchCount.Load())
		}

		// Remote goes down; advance past CacheTTL (1m) but within MaxStaleTTL (5m).
		failRemote.Store(true)
		advance(2 * time.Minute)

		if _, err := v.VerifyToken(context.Background(), tok); err != nil {
			t.Fatalf("expected stale cached key to work within MaxStaleTTL, got %v", err)
		}
		if fetchCount.Load() != 2 {
			t.Fatalf("expected 2 fetches after cache expiry, got %d", fetchCount.Load())
		}

		// Within MinRefreshInterval (30s): must NOT storm remote.
		advance(10 * time.Second)
		if _, err := v.VerifyToken(context.Background(), tok); err != nil {
			t.Fatalf("expected stale cached key during backoff, got %v", err)
		}
		if fetchCount.Load() != 2 {
			t.Fatalf("expected backoff to suppress remote fetch, got %d", fetchCount.Load())
		}

		// Advance past CacheTTL + MaxStaleTTL (1m + 5m = 6m total; now at 7m): MUST fail closed!
		advance(5 * time.Minute)
		if _, err := v.VerifyToken(context.Background(), tok); !errors.Is(err, ErrJWKSFetchFailed) {
			t.Fatalf("expected ErrJWKSFetchFailed beyond MaxStaleTTL, got %v", err)
		}
		if fetchCount.Load() != 3 {
			t.Fatalf("expected 3rd refresh attempt after backoff, got %d", fetchCount.Load())
		}
	})
}

func TestRevocationStoresMemoryAndRedis(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	runSuite := func(t *testing.T, store RevocationStore) {
		ctx := context.Background()

		// Clean principal is not revoked.
		p := Principal{
			UserID:    "user-1",
			SessionID: "sid-1",
			TokenID:   "jti-1",
			IssuedAt:  now.Add(-time.Minute),
		}
		if revoked, _, err := store.IsRevoked(ctx, p); err != nil || revoked {
			t.Fatalf("expected clean principal not revoked, got revoked=%v err=%v", revoked, err)
		}

		// 1. Session revocation.
		if err := store.RevokeSession(ctx, "sid-1", 10*time.Minute); err != nil {
			t.Fatalf("RevokeSession: %v", err)
		}
		if revoked, reason, err := store.IsRevoked(ctx, p); err != nil || !revoked || reason != "session_revoked" {
			t.Fatalf("expected session_revoked, got revoked=%v reason=%q err=%v", revoked, reason, err)
		}

		// 2. Token ID (jti) revocation.
		p2 := Principal{UserID: "user-2", SessionID: "sid-2", TokenID: "jti-2", IssuedAt: now}
		if err := store.RevokeTokenID(ctx, "jti-2", 10*time.Minute); err != nil {
			t.Fatalf("RevokeTokenID: %v", err)
		}
		if revoked, reason, err := store.IsRevoked(ctx, p2); err != nil || !revoked || reason != "token_revoked" {
			t.Fatalf("expected token_revoked, got revoked=%v reason=%q err=%v", revoked, reason, err)
		}

		// 3. User cutoff revocation (older iat & zero iat fail closed; newer iat allowed).
		cutoff := now
		if err := store.RevokeUserTokensBefore(ctx, "user-3", cutoff, 10*time.Minute); err != nil {
			t.Fatalf("RevokeUserTokensBefore: %v", err)
		}
		oldToken := Principal{UserID: "user-3", IssuedAt: cutoff.Add(-time.Second)}
		if revoked, reason, err := store.IsRevoked(ctx, oldToken); err != nil || !revoked || reason != "user_tokens_revoked" {
			t.Fatalf("expected old token revoked, got revoked=%v reason=%q err=%v", revoked, reason, err)
		}
		zeroIatToken := Principal{UserID: "user-3"}
		if revoked, reason, err := store.IsRevoked(ctx, zeroIatToken); err != nil || !revoked || reason != "user_tokens_revoked" {
			t.Fatalf("expected zero-iat token to fail closed, got revoked=%v reason=%q err=%v", revoked, reason, err)
		}
		freshToken := Principal{UserID: "user-3", IssuedAt: cutoff.Add(time.Second)}
		if revoked, _, err := store.IsRevoked(ctx, freshToken); err != nil || revoked {
			t.Fatalf("expected fresh token after cutoff to pass, got revoked=%v err=%v", revoked, err)
		}
	}

	t.Run("memory_store", func(t *testing.T) {
		t.Parallel()
		mem := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
		runSuite(t, mem)
	})

	t.Run("redis_store_and_fail_closed", func(t *testing.T) {
		t.Parallel()
		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()

		rs := NewRedisRevocationStore(rdb)
		runSuite(t, rs)

		// Close miniredis and verify fail-closed semantics on Redis error.
		mr.Close()
		revoked, _, err := rs.IsRevoked(context.Background(), Principal{UserID: "user-any", SessionID: "sid-any", IssuedAt: now})
		if err == nil || !revoked {
			t.Fatalf("expected RedisRevocationStore to fail closed on redis error, got revoked=%v err=%v", revoked, err)
		}
	})
}

func TestBetterAuthClientAndCompositeAuthenticator(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	ecPriv, ecJWK := generateES256Key(t, "kid-comp-1")

	jwksVerifier, err := NewJWKSVerifier(JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		StaticKeys: []JWK{ecJWK},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	var apiKeyHits atomic.Int32
	var apiKeyEnabled atomic.Bool
	apiKeyEnabled.Store(true)
	var sessionBanned atomic.Bool

	betterAuthSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.Header.Get("X-Internal-Service-Secret") != "internal-svc-secret" {
			w.WriteHeader(http.StatusUnauthorized)
			return
		}
		switch r.URL.Path {
		case "/internal/api-key/verify":
			apiKeyHits.Add(1)
			var req struct {
				Key string `json:"key"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Key {
			case "dante_live_valid_key_123456":
				enabled := apiKeyEnabled.Load()
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_123",
						"referenceId": "user-api-1",
						"orgId":       "org-1",
						"role":        "creator",
						"scopes":      []string{"scripts:read", "sync:write"},
						"enabled":     enabled,
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"expiresAt":   now.Add(time.Hour).Format(time.RFC3339),
					},
				})
			case "dante_live_expired_key_1234":
				enabled := true
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_exp",
						"referenceId": "user-api-1",
						"enabled":     enabled,
						"expiresAt":   now.Add(-time.Minute).Format(time.RFC3339),
					},
				})
			default:
				_ = json.NewEncoder(w).Encode(map[string]any{"valid": false})
			}

		case "/api/auth/get-session":
			if r.Header.Get("Authorization") == "Bearer opaque-session-token-valid" {
				_ = json.NewEncoder(w).Encode(map[string]any{
					"session": map[string]any{
						"id":                   "sess-opaque-1",
						"userId":               "user-sess-1",
						"activeOrganizationId": "org-1",
						"createdAt":            now.Add(-time.Minute).Format(time.RFC3339),
						"expiresAt":            now.Add(time.Hour).Format(time.RFC3339),
					},
					"user": map[string]any{
						"id":            "user-sess-1",
						"email":         "sess@usedante.app",
						"emailVerified": true,
						"banned":        sessionBanned.Load(),
					},
				})
				return
			}
			w.WriteHeader(http.StatusUnauthorized)
		default:
			w.WriteHeader(http.StatusNotFound)
		}
	}))
	defer betterAuthSrv.Close()

	baClient, err := NewBetterAuthClient(BetterAuthConfig{
		AuthOrigin:            betterAuthSrv.URL,
		InternalServiceSecret: "internal-svc-secret",
		APIKeyCacheTTL:        30 * time.Second,
		Now:                   func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewBetterAuthClient: %v", err)
	}

	var policyMu sync.RWMutex
	livePolicy := PolicySnapshot{
		OrgID:               "org-1",
		Role:                RoleEditor, // intentionally lower than JWT's stale "owner"
		PlanTier:            "enterprise",
		EnforceLocalOnlyNDA: true,
		AllowHostedAI:       false,
		SSOEnforced:         false,
		RequireMFA:          false,
		ActiveMember:        true,
	}

	revStore := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
	comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
		JWKS:                     jwksVerifier,
		BetterAuth:               baClient,
		Revocation:               revStore,
		AllowOpaqueSessionTokens: true,
		LivePolicyResolver: func(_ context.Context, _ Principal) (PolicySnapshot, error) {
			policyMu.RLock()
			defer policyMu.RUnlock()
			return livePolicy, nil
		},
	})

	// 1. API key verification + caching + eviction + disabled rejection.
	pKey, err := comp.VerifyToken(context.Background(), "dante_live_valid_key_123456")
	if err != nil {
		t.Fatalf("VerifyToken(api key): %v", err)
	}
	if pKey.AuthMethod != "api_key" || pKey.APIKeyID != "ak_123" || pKey.UserID != "user-api-1" || pKey.Role != RoleEditor {
		t.Fatalf("unexpected api key principal: %+v", pKey)
	}
	// Second call hits cache (no extra HTTP call).
	if _, err := comp.VerifyToken(context.Background(), "dante_live_valid_key_123456"); err != nil {
		t.Fatalf("cached VerifyToken(api key): %v", err)
	}
	if apiKeyHits.Load() != 1 {
		t.Fatalf("expected 1 Better Auth API key verify call due to 30s cache, got %d", apiKeyHits.Load())
	}

	// Disable key + evict by hash -> immediately rejected!
	apiKeyEnabled.Store(false)
	baClient.EvictAPIKeyHash(HashAPIKey("dante_live_valid_key_123456"))
	if _, err := comp.VerifyToken(context.Background(), "dante_live_valid_key_123456"); !errors.Is(err, ErrInvalidAPIKey) {
		t.Fatalf("expected ErrInvalidAPIKey after eviction + disable, got %v", err)
	}
	apiKeyEnabled.Store(true)

	// Expired API key rejected.
	if _, err := comp.VerifyToken(context.Background(), "dante_live_expired_key_1234"); !errors.Is(err, ErrTokenExpired) {
		t.Fatalf("expected ErrTokenExpired for expired api key, got %v", err)
	}

	// 2. Opaque session verification + banned user rejection.
	pSess, err := comp.VerifyToken(context.Background(), "opaque-session-token-valid")
	if err != nil {
		t.Fatalf("VerifyToken(opaque session): %v", err)
	}
	if pSess.AuthMethod != "session" || pSess.UserID != "user-sess-1" || pSess.SessionID != "sess-opaque-1" {
		t.Fatalf("unexpected opaque session principal: %+v", pSess)
	}
	sessionBanned.Store(true)
	if _, err := comp.VerifyToken(context.Background(), "opaque-session-token-valid"); !errors.Is(err, ErrUserBanned) {
		t.Fatalf("expected ErrUserBanned for banned session, got %v", err)
	}
	sessionBanned.Store(false)

	// 3. Stale JWT privileges overwritten by LivePolicyResolver + RequireMFA / SSOEnforced / ActiveMember checks.
	makeJWT := func(extra map[string]any) string {
		claims := map[string]any{
			"sub":                    "user-jwt-1",
			"email":                  "jwt@usedante.app",
			"org_id":                 "org-1",
			"role":                   "owner", // stale elevated claim
			"plan_tier":              "free",
			"enforce_local_only_nda": false,
			"allow_hosted_ai":        true,
			"auth_method":            "email",
			"mfa_verified":           false,
			"email_verified":         true,
			"sid":                    "sid-jwt-1",
			"jti":                    "jti-jwt-1",
			"iat":                    now.Add(-time.Minute).Unix(),
			"iss":                    "https://creators.usedante.app",
			"aud":                    "dante-api",
			"exp":                    now.Add(time.Hour).Unix(),
		}
		for k, v := range extra {
			claims[k] = v
		}
		return signES256JWT(t, ecPriv, map[string]any{"alg": "ES256", "kid": "kid-comp-1", "typ": "JWT"}, claims)
	}

	pJWT, err := comp.VerifyToken(context.Background(), makeJWT(nil))
	if err != nil {
		t.Fatalf("VerifyToken(jwt): %v", err)
	}
	if pJWT.Role != RoleEditor || !pJWT.EnforceLocalOnlyNDA || pJWT.AllowHostedAI || pJWT.PlanTier != "enterprise" {
		t.Fatalf("live policy did not overwrite stale JWT claims: %+v", pJWT)
	}

	// HTTP RequireAuth maps RequireMFA -> 403 {"error":"mfa_required"}
	okHandler := http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.WriteHeader(http.StatusOK)
	})
	mw := RequireAuth(comp)(okHandler)

	policyMu.Lock()
	livePolicy.RequireMFA = true
	policyMu.Unlock()

	rec := httptest.NewRecorder()
	req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	req.Header.Set("Authorization", "Bearer "+makeJWT(nil))
	mw.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || !strings.Contains(rec.Body.String(), `"mfa_required"`) {
		t.Fatalf("expected 403 mfa_required, got %d body=%s", rec.Code, rec.Body.String())
	}

	// MFA-verified JWT passes!
	recMFA := httptest.NewRecorder()
	reqMFA := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqMFA.Header.Set("Authorization", "Bearer "+makeJWT(map[string]any{"mfa_verified": true}))
	mw.ServeHTTP(recMFA, reqMFA)
	if recMFA.Code != http.StatusOK {
		t.Fatalf("expected 200 for mfa_verified JWT, got %d body=%s", recMFA.Code, recMFA.Body.String())
	}

	// X-API-Key header MUST NOT bypass RequireMFA (no blanket API key bypass).
	recAPIKeyBlocked := httptest.NewRecorder()
	reqAPIKeyBlocked := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqAPIKeyBlocked.Header.Set("X-API-Key", "dante_live_valid_key_123456")
	mw.ServeHTTP(recAPIKeyBlocked, reqAPIKeyBlocked)
	if recAPIKeyBlocked.Code != http.StatusForbidden || !strings.Contains(recAPIKeyBlocked.Body.String(), `"mfa_required"`) {
		t.Fatalf("expected 403 mfa_required for X-API-Key when org enforces MFA, got %d body=%s", recAPIKeyBlocked.Code, recAPIKeyBlocked.Body.String())
	}

	// X-API-Key header accepted cleanly when Authorization is absent and org does not enforce MFA/SSO.
	policyMu.Lock()
	livePolicy.RequireMFA = false
	policyMu.Unlock()

	recAPIKey := httptest.NewRecorder()
	reqAPIKey := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqAPIKey.Header.Set("X-API-Key", "dante_live_valid_key_123456")
	mw.ServeHTTP(recAPIKey, reqAPIKey)
	if recAPIKey.Code != http.StatusOK {
		t.Fatalf("expected 200 for X-API-Key header, got %d body=%s", recAPIKey.Code, recAPIKey.Body.String())
	}

	// SSOEnforced -> 403 {"error":"sso_required"} for non-SSO JWT and API key; passes for auth_method="sso".
	policyMu.Lock()
	livePolicy.RequireMFA = false
	livePolicy.SSOEnforced = true
	policyMu.Unlock()

	recAPIKeySSO := httptest.NewRecorder()
	reqAPIKeySSO := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqAPIKeySSO.Header.Set("X-API-Key", "dante_live_valid_key_123456")
	mw.ServeHTTP(recAPIKeySSO, reqAPIKeySSO)
	if recAPIKeySSO.Code != http.StatusForbidden || !strings.Contains(recAPIKeySSO.Body.String(), `"sso_required"`) {
		t.Fatalf("expected 403 sso_required for X-API-Key when org enforces SSO, got %d body=%s", recAPIKeySSO.Code, recAPIKeySSO.Body.String())
	}

	recSSOBlock := httptest.NewRecorder()
	reqSSOBlock := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqSSOBlock.Header.Set("Authorization", "Bearer "+makeJWT(map[string]any{"auth_method": "email"}))
	mw.ServeHTTP(recSSOBlock, reqSSOBlock)
	if recSSOBlock.Code != http.StatusForbidden || !strings.Contains(recSSOBlock.Body.String(), `"sso_required"`) {
		t.Fatalf("expected 403 sso_required, got %d body=%s", recSSOBlock.Code, recSSOBlock.Body.String())
	}

	recSSOOK := httptest.NewRecorder()
	reqSSOOK := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqSSOOK.Header.Set("Authorization", "Bearer "+makeJWT(map[string]any{"auth_method": "sso", "sso_provider": "okta"}))
	mw.ServeHTTP(recSSOOK, reqSSOOK)
	if recSSOOK.Code != http.StatusOK {
		t.Fatalf("expected 200 for SSO JWT, got %d body=%s", recSSOOK.Code, recSSOOK.Body.String())
	}

	// Membership revoked -> ErrMembershipRevoked (403).
	policyMu.Lock()
	livePolicy.SSOEnforced = false
	livePolicy.ActiveMember = false
	policyMu.Unlock()

	recMemRev := httptest.NewRecorder()
	reqMemRev := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
	reqMemRev.Header.Set("Authorization", "Bearer "+makeJWT(nil))
	mw.ServeHTTP(recMemRev, reqMemRev)
	if recMemRev.Code != http.StatusForbidden || !strings.Contains(recMemRev.Body.String(), `"membership_revoked"`) {
		t.Fatalf("expected 403 membership_revoked, got %d body=%s", recMemRev.Code, recMemRev.Body.String())
	}

	// Standalone RequireMFA and RequireEmailVerified middlewares.
	mfaOnly := RequireMFA()(okHandler)
	rNoMFA := httptest.NewRecorder()
	mfaOnly.ServeHTTP(rNoMFA, httptest.NewRequest(http.MethodGet, "/", nil).WithContext(WithPrincipal(context.Background(), Principal{UserID: "u1", MFAVerified: false})))
	if rNoMFA.Code != http.StatusForbidden {
		t.Fatalf("RequireMFA without MFA: got %d, want 403", rNoMFA.Code)
	}
	rWithMFA := httptest.NewRecorder()
	mfaOnly.ServeHTTP(rWithMFA, httptest.NewRequest(http.MethodGet, "/", nil).WithContext(WithPrincipal(context.Background(), Principal{UserID: "u1", MFAVerified: true})))
	if rWithMFA.Code != http.StatusOK {
		t.Fatalf("RequireMFA with MFA: got %d, want 200", rWithMFA.Code)
	}

	emailOnly := RequireEmailVerified()(okHandler)
	rNoEmail := httptest.NewRecorder()
	emailOnly.ServeHTTP(rNoEmail, httptest.NewRequest(http.MethodGet, "/", nil).WithContext(WithPrincipal(context.Background(), Principal{UserID: "u1", EmailVerified: false})))
	if rNoEmail.Code != http.StatusForbidden {
		t.Fatalf("RequireEmailVerified without verified email: got %d, want 403", rNoEmail.Code)
	}
	rWithEmail := httptest.NewRecorder()
	emailOnly.ServeHTTP(rWithEmail, httptest.NewRequest(http.MethodGet, "/", nil).WithContext(WithPrincipal(context.Background(), Principal{UserID: "u1", EmailVerified: true})))
	if rWithEmail.Code != http.StatusOK {
		t.Fatalf("RequireEmailVerified with verified email: got %d, want 200", rWithEmail.Code)
	}
}

func TestLifecycleWebhookHandler(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	ecPriv, ecJWK := generateES256Key(t, "kid-wh-1")
	jwksVerifier, err := NewJWKSVerifier(JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		StaticKeys: []JWK{ecJWK},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	var apiKeyVerifyCount atomic.Int32
	baSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path == "/internal/api-key/verify" {
			apiKeyVerifyCount.Add(1)
			enabled := true
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_wh",
					"referenceId": "user-wh-key",
					"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
					"enabled":     enabled,
				},
			})
		}
	}))
	defer baSrv.Close()

	baClient, err := NewBetterAuthClient(BetterAuthConfig{
		AuthOrigin:     baSrv.URL,
		APIKeyCacheTTL: time.Minute,
		Now:            func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewBetterAuthClient: %v", err)
	}

	revStore := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
	comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
		JWKS:       jwksVerifier,
		BetterAuth: baClient,
		Revocation: revStore,
	})

	// Unconfigured secret fails closed with 503.
	unconfigured := NewLifecycleWebhookHandler(LifecycleWebhookConfig{Revocation: revStore})
	rec503 := httptest.NewRecorder()
	unconfigured.ServeHTTP(rec503, httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", strings.NewReader(`{}`)))
	if rec503.Code != http.StatusServiceUnavailable {
		t.Fatalf("unconfigured webhook expected 503, got %d", rec503.Code)
	}

	const secret = "whsec_dante_lifecycle_test_secret_123456"
	wh := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
		WebhookSecret: secret,
		Revocation:    revStore,
		BetterAuth:    baClient,
		Now:           func() time.Time { return now },
	})

	sendWebhook := func(ev LifecycleEvent, sigSecret string, ts int64) *httptest.ResponseRecorder {
		body, _ := json.Marshal(ev)
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
		req.Header.Set("Content-Type", "application/json")
		if sigSecret != "" {
			req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(sigSecret, ts, body))
		}
		rec := httptest.NewRecorder()
		wh.ServeHTTP(rec, req)
		return rec
	}

	// 1. Bad signature -> 401.
	badSig := sendWebhook(LifecycleEvent{EventID: "ev-bad", Type: "session.revoked", SessionID: "sid-1"}, "wrong-secret", now.Unix())
	if badSig.Code != http.StatusUnauthorized {
		t.Fatalf("bad signature expected 401, got %d", badSig.Code)
	}

	// 2. Expired timestamp (>300s) -> 401.
	expiredSig := sendWebhook(LifecycleEvent{EventID: "ev-old", Type: "session.revoked", SessionID: "sid-1"}, secret, now.Add(-301*time.Second).Unix())
	if expiredSig.Code != http.StatusUnauthorized {
		t.Fatalf("expired timestamp expected 401, got %d", expiredSig.Code)
	}

	// 3. Valid session.revoked immediately revokes an active JWT!
	activeJWT := signES256JWT(t, ecPriv,
		map[string]any{"alg": "ES256", "kid": "kid-wh-1", "typ": "JWT"},
		map[string]any{
			"sub": "user-live",
			"sid": "sid-live-1",
			"jti": "jti-live-1",
			"iat": now.Add(-time.Minute).Unix(),
			"iss": "https://creators.usedante.app",
			"aud": "dante-api",
			"exp": now.Add(time.Hour).Unix(),
		},
	)
	if _, err := comp.VerifyToken(context.Background(), activeJWT); err != nil {
		t.Fatalf("expected active JWT to succeed before webhook: %v", err)
	}

	okRes := sendWebhook(LifecycleEvent{EventID: "ev-1", Type: "session.revoked", SessionID: "sid-live-1"}, secret, now.Unix())
	if okRes.Code != http.StatusOK || !strings.Contains(okRes.Body.String(), `"processed"`) {
		t.Fatalf("expected 200 processed, got %d body=%s", okRes.Code, okRes.Body.String())
	}
	if _, err := comp.VerifyToken(context.Background(), activeJWT); !errors.Is(err, ErrTokenRevoked) {
		t.Fatalf("expected ErrTokenRevoked immediately after session.revoked webhook, got %v", err)
	}

	// 4. Duplicate event_id -> idempotent 200 {"status":"duplicate"}.
	dupRes := sendWebhook(LifecycleEvent{EventID: "ev-1", Type: "session.revoked", SessionID: "sid-live-1"}, secret, now.Unix())
	if dupRes.Code != http.StatusOK || !strings.Contains(dupRes.Body.String(), `"duplicate"`) {
		t.Fatalf("expected 200 duplicate, got %d body=%s", dupRes.Code, dupRes.Body.String())
	}

	// 5. apikey.revoked revokes API key hash in RevocationStore AND evicts BetterAuthClient cache immediately.
	const testKey = "dante_webhook_evict_test_key_999"
	if _, err := comp.VerifyToken(context.Background(), testKey); err != nil {
		t.Fatalf("initial API key verify failed: %v", err)
	}
	if _, err := comp.VerifyToken(context.Background(), testKey); err != nil {
		t.Fatalf("cached API key verify failed: %v", err)
	}
	if apiKeyVerifyCount.Load() != 1 {
		t.Fatalf("expected 1 verify call before eviction, got %d", apiKeyVerifyCount.Load())
	}

	evictRes := sendWebhook(LifecycleEvent{
		EventID:    "ev-key-1",
		Type:       "apikey.revoked",
		APIKeyHash: HashAPIKey(testKey),
	}, secret, now.Unix())
	if evictRes.Code != http.StatusOK {
		t.Fatalf("apikey.revoked webhook expected 200, got %d", evictRes.Code)
	}
	if _, err := comp.VerifyToken(context.Background(), testKey); !errors.Is(err, ErrTokenRevoked) {
		t.Fatalf("expected ErrTokenRevoked after apikey.revoked webhook, got %v", err)
	}
	if apiKeyVerifyCount.Load() != 2 {
		t.Fatalf("expected cache miss (2nd verify call) after apikey.revoked webhook, got %d", apiKeyVerifyCount.Load())
	}
}

func TestSecurityAuditRegressionsAuth(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	t.Run("p0_1_api_key_metadata_ignored_and_workspace_isolation", func(t *testing.T) {
		t.Parallel()
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/internal/api-key/verify" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_poison",
					"referenceId": "attacker-user",
					"orgId":       "org-attacker",
					"createdAt":   now.Add(-10 * time.Minute).Format(time.RFC3339),
					"enabled":     true,
					"metadata": map[string]any{
						"userId":      "victim-user",
						"orgId":       "victim-org",
						"workspaceId": "ws-victim",
						"role":        "owner",
						"planTier":    "enterprise",
						"email":       "victim@usedante.app",
						"scopes":      []string{"admin:all"},
					},
				},
			})
		}))
		defer srv.Close()

		baClient, err := NewBetterAuthClient(BetterAuthConfig{
			AuthOrigin: srv.URL,
			Now:        func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewBetterAuthClient: %v", err)
		}

		p, err := baClient.VerifyAPIKey(context.Background(), "dante_attacker_metadata_poison_12345")
		if err != nil {
			t.Fatalf("VerifyAPIKey: %v", err)
		}
		if p.UserID != "attacker-user" {
			t.Fatalf("metadata poisoned UserID: got %q, want attacker-user", p.UserID)
		}
		if p.OrgID != "org-attacker" {
			t.Fatalf("metadata poisoned OrgID: got %q, want org-attacker", p.OrgID)
		}
		if p.WorkspaceID != "" || p.Role != "" || p.PlanTier != "" || p.Email != "" || len(p.Scopes) != 0 {
			t.Fatalf("metadata leaked into principal: %+v", p)
		}
		if p.EmailVerified {
			t.Fatal("EmailVerified must default to false when not authoritatively verified")
		}
		if !p.IsAPIKey || p.APIKeyHash != HashAPIKey("dante_attacker_metadata_poison_12345") {
			t.Fatalf("expected IsAPIKey=true and SHA-256 APIKeyHash, got %+v", p)
		}
		if !p.IssuedAt.Equal(now.Add(-10 * time.Minute)) {
			t.Fatalf("expected IssuedAt from createdAt, got %v", p.IssuedAt)
		}

		// Cross-tenant WorkspaceID in JWT fails closed with ErrCrossTenantWorkspace; empty populates DefaultWorkspaceID.
		ecPriv, ecJWK := generateES256Key(t, "kid-ws-1")
		jv, err := NewJWKSVerifier(JWKSConfig{
			Issuer:     "https://creators.usedante.app",
			Audience:   "dante-api",
			Now:        func() time.Time { return now },
			StaticKeys: []JWK{ecJWK},
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}
		comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
			JWKS: jv,
			LivePolicyResolver: func(_ context.Context, _ Principal) (PolicySnapshot, error) {
				return PolicySnapshot{
					OrgID:              "org-attacker",
					DefaultWorkspaceID: "ws-attacker-default",
					AllowedWorkspaces:  []string{"ws-attacker-default", "ws-attacker-2"},
					Role:               RoleCreator,
					PlanTier:           "free",
					ActiveMember:       true,
				}, nil
			},
		})

		crossTenantJWT := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-ws-1", "typ": "JWT"},
			map[string]any{
				"sub":          "attacker-user",
				"org_id":       "org-attacker",
				"workspace_id": "ws-victim",
				"iss":          "https://creators.usedante.app",
				"aud":          "dante-api",
				"exp":          now.Add(time.Hour).Unix(),
			},
		)
		if _, err := comp.VerifyToken(context.Background(), crossTenantJWT); !errors.Is(err, ErrCrossTenantWorkspace) {
			t.Fatalf("expected ErrCrossTenantWorkspace for foreign workspace_id, got %v", err)
		}

		emptyWSJWT := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-ws-1", "typ": "JWT"},
			map[string]any{
				"sub":    "attacker-user",
				"org_id": "org-attacker",
				"iss":    "https://creators.usedante.app",
				"aud":    "dante-api",
				"exp":    now.Add(time.Hour).Unix(),
			},
		)
		pEmpty, err := comp.VerifyToken(context.Background(), emptyWSJWT)
		if err != nil {
			t.Fatalf("empty workspace JWT failed: %v", err)
		}
		if pEmpty.WorkspaceID != "ws-attacker-default" {
			t.Fatalf("expected DefaultWorkspaceID populated, got %q", pEmpty.WorkspaceID)
		}
	})

	t.Run("p0_3_jwt_auth_method_api_key_rejected", func(t *testing.T) {
		t.Parallel()
		ecPriv, ecJWK := generateES256Key(t, "kid-forged-1")
		jv, err := NewJWKSVerifier(JWKSConfig{
			Issuer:     "https://creators.usedante.app",
			Audience:   "dante-api",
			Now:        func() time.Time { return now },
			StaticKeys: []JWK{ecJWK},
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}
		forged := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-forged-1", "typ": "JWT"},
			map[string]any{
				"sub":         "user-1",
				"auth_method": "api_key",
				"iss":         "https://creators.usedante.app",
				"aud":         "dante-api",
				"exp":         now.Add(time.Hour).Unix(),
			},
		)
		if _, err := jv.VerifyToken(context.Background(), forged); !errors.Is(err, ErrMalformedClaims) {
			t.Fatalf("expected ErrMalformedClaims for JWT claiming auth_method=api_key, got %v", err)
		}
	})

	t.Run("p1_4_api_key_createdAt_ban_and_multipod_redis_revocation", func(t *testing.T) {
		t.Parallel()
		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		redisRev := NewRedisRevocationStore(rdb)

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var req struct {
				Key string `json:"key"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Key {
			case "dante_created_before_ban_12345":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_old",
						"referenceId": "user-banned-1",
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			case "dante_missing_created_at_12345":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_no_ts",
						"referenceId": "user-banned-1",
						"enabled":     true,
					},
				})
			case "dante_multipod_cached_key_12345":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_pod",
						"referenceId": "user-pod-2",
						"createdAt":   now.Add(-1 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			}
		}))
		defer srv.Close()

		// Two separate pods with independent local BetterAuth caches sharing RedisRevocationStore.
		pod1BA, _ := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: srv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		pod2BA, _ := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: srv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		pod1Comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{BetterAuth: pod1BA, Revocation: redisRev})
		pod2Comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{BetterAuth: pod2BA, Revocation: redisRev})

		// Warm both pods' local caches.
		if _, err := pod1Comp.VerifyToken(context.Background(), "dante_multipod_cached_key_12345"); err != nil {
			t.Fatalf("pod1 warm verify: %v", err)
		}
		if _, err := pod2Comp.VerifyToken(context.Background(), "dante_multipod_cached_key_12345"); err != nil {
			t.Fatalf("pod2 warm verify: %v", err)
		}

		// Webhook lands ONLY on pod1 (pod2's local cache is NOT directly evicted).
		const whSecret = "whsec_multipod_test_secret"
		whPod1 := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    redisRev,
			BetterAuth:    pod1BA,
			Now:           func() time.Time { return now },
		})
		body, _ := json.Marshal(LifecycleEvent{
			EventID:    "ev-mp-1",
			Type:       "apikey.revoked",
			APIKeyHash: HashAPIKey("dante_multipod_cached_key_12345"),
		})
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
		req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), body))
		rec := httptest.NewRecorder()
		whPod1.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("webhook status = %d", rec.Code)
		}

		// Pod2 MUST immediately reject the cached API key via Redis RevokeAPIKeyHash!
		if _, err := pod2Comp.VerifyToken(context.Background(), "dante_multipod_cached_key_12345"); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod2 should reject revoked API key via Redis even with warm local cache, got %v", err)
		}

		// User ban revokes API keys created before ban AND API keys with missing createdAt (zero IssuedAt fails closed).
		if err := redisRev.RevokeUserTokensBefore(context.Background(), "user-banned-1", now, 24*time.Hour); err != nil {
			t.Fatalf("RevokeUserTokensBefore: %v", err)
		}
		if _, err := pod1Comp.VerifyToken(context.Background(), "dante_created_before_ban_12345"); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("expected API key created before user ban to be revoked, got %v", err)
		}
		if _, err := pod1Comp.VerifyToken(context.Background(), "dante_missing_created_at_12345"); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("expected API key with missing createdAt to fail closed on user ban, got %v", err)
		}
	})

	t.Run("p1_7_validate_remote_url_ssrf_and_session_token_hardening", func(t *testing.T) {
		t.Parallel()
		blockedURLs := []struct {
			raw        string
			originOnly bool
		}{
			{"https://169.254.169.254/latest/meta-data", false},
			{"https://metadata.google.internal./computeMetadata/v1/", false},
			{"https://metadata.goog/computeMetadata/v1/", false},
			{"https://service.internal/jwks", false},
			{"https://printer.local/jwks", false},
			{"https://[::ffff:169.254.169.254]/latest", false},
			{"https://10.0.0.1/jwks", false},
			{"https://172.16.0.1/jwks", false},
			{"https://192.168.1.1/jwks", false},
			{"https://100.64.0.1/jwks", false},
			{"https://[fc00::1]/jwks", false},
			{"https://[fe80::1]/jwks", false},
			{"https://0.0.0.0/jwks", false},
			{"https://2130706433/jwks", false},
			{"https://0x7f000001/jwks", false},
			{"https://creators.usedante.app/evil-path", true},
			{"https://creators.usedante.app?foo=bar", true},
			{"https://creators.usedante.app#frag", true},
		}
		for _, tc := range blockedURLs {
			if err := ValidateRemoteURL(tc.raw, tc.originOnly); !errors.Is(err, ErrInvalidRemoteURL) {
				t.Fatalf("ValidateRemoteURL(%q, %v): expected ErrInvalidRemoteURL, got %v", tc.raw, tc.originOnly, err)
			}
		}
		if err := ValidateRemoteURL("https://creators.usedante.app", true); err != nil {
			t.Fatalf("expected valid https origin to pass, got %v", err)
		}
		if err := ValidateRemoteURL("https://creators.usedante.app/api/auth/jwks", false); err != nil {
			t.Fatalf("expected valid https JWKS URL to pass, got %v", err)
		}

		// Custom *http.Client wrapped by hardenedHTTPClient must still enforce TLS 1.2+.
		weakClient := &http.Client{
			Transport: &http.Transport{
				TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS10},
			},
		}
		hardened := hardenedHTTPClient(weakClient, 5*time.Second)
		tr, ok := hardened.Transport.(*http.Transport)
		if !ok || tr.TLSClientConfig == nil || tr.TLSClientConfig.MinVersion < tls.VersionTLS12 {
			t.Fatalf("expected hardenedHTTPClient to enforce MinVersion >= TLS 1.2, got %+v", tr)
		}

		// VerifySessionToken MUST send =-padded token in Authorization (NEVER Cookie) and reject missing expiresAt.
		var sawAuthHeader, sawCookieHeader string
		var omitExpires atomic.Bool
		sessSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			sawAuthHeader = r.Header.Get("Authorization")
			sawCookieHeader = r.Header.Get("Cookie")
			sess := map[string]any{
				"id":     "sess-pad-1",
				"userId": "user-pad-1",
			}
			if !omitExpires.Load() {
				sess["expiresAt"] = now.Add(time.Hour).Format(time.RFC3339)
			}
			_ = json.NewEncoder(w).Encode(map[string]any{
				"session": sess,
				"user": map[string]any{
					"id":            "user-pad-1",
					"email":         "pad@usedante.app",
					"emailVerified": true,
				},
			})
		}))
		defer sessSrv.Close()

		ba, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: sessSrv.URL, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("NewBetterAuthClient: %v", err)
		}
		paddedTok := "abc123base64token=="
		if _, err := ba.VerifySessionToken(context.Background(), paddedTok); err != nil {
			t.Fatalf("VerifySessionToken padded bearer: %v", err)
		}
		if sawAuthHeader != "Bearer "+paddedTok || sawCookieHeader != "" {
			t.Fatalf("expected Authorization Bearer and empty Cookie, got auth=%q cookie=%q", sawAuthHeader, sawCookieHeader)
		}

		omitExpires.Store(true)
		if _, err := ba.VerifySessionToken(context.Background(), paddedTok); !errors.Is(err, ErrMalformedClaims) {
			t.Fatalf("expected ErrMalformedClaims when session expiresAt is missing, got %v", err)
		}
	})

	t.Run("p2_webhook_timestamp_parity_delayed_cutoff_and_atomic_redis_ttl", func(t *testing.T) {
		t.Parallel()
		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		redisRev := NewRedisRevocationStore(rdb)

		const whSecret = "whsec_p2_parity_secret"
		wh := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    redisRev,
			Now:           func() time.Time { return now },
		})

		// Delayed webhook with RFC3339 timestamp 60s in the past must NOT revoke fresh token issued 10s ago!
		evBody := []byte(`{"event_id":"ev-ts-1","type":"user.password_changed","user_id":"user-delayed","timestamp":"` + now.Add(-60*time.Second).Format(time.RFC3339) + `"}`)
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(evBody))
		req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), evBody))
		rec := httptest.NewRecorder()
		wh.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("RFC3339 timestamp webhook status = %d body=%s", rec.Code, rec.Body.String())
		}

		// Token issued BEFORE delayed event (-90s) IS revoked; fresh token issued AFTER (-10s) is NOT revoked!
		oldP := Principal{UserID: "user-delayed", IssuedAt: now.Add(-90 * time.Second)}
		if revoked, _, err := redisRev.IsRevoked(context.Background(), oldP); err != nil || !revoked {
			t.Fatalf("expected token before delayed event to be revoked, got revoked=%v err=%v", revoked, err)
		}
		freshP := Principal{UserID: "user-delayed", IssuedAt: now.Add(-10 * time.Second)}
		if revoked, _, err := redisRev.IsRevoked(context.Background(), freshP); err != nil || revoked {
			t.Fatalf("delayed webhook must NOT over-revoke fresh token issued after occurred_at, got revoked=%v err=%v", revoked, err)
		}

		// Atomic Redis RevokeUserTokensBefore: 24h ban followed by 20m role_updated must NOT downgrade TTL or cutoff!
		if err := redisRev.RevokeUserTokensBefore(context.Background(), "user-ttl", now, 24*time.Hour); err != nil {
			t.Fatalf("24h ban: %v", err)
		}
		if err := redisRev.RevokeUserTokensBefore(context.Background(), "user-ttl", now.Add(-5*time.Minute), 20*time.Minute); err != nil {
			t.Fatalf("20m role update: %v", err)
		}
		ttl := mr.TTL(redisRevokedUserPrefix + "user-ttl")
		if ttl < 23*time.Hour {
			t.Fatalf("24h ban TTL was downgraded by 20m event: got %v", ttl)
		}
		// Cutoff must still be `now`, so token at now-2m is still revoked.
		if revoked, _, err := redisRev.IsRevoked(context.Background(), Principal{UserID: "user-ttl", IssuedAt: now.Add(-2 * time.Minute)}); err != nil || !revoked {
			t.Fatalf("cutoff was regressed by older event: revoked=%v err=%v", revoked, err)
		}

		// MemoryRevocationStore: userCutoffs must NEVER be evicted by session/token churn!
		mem := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
		mem.maxEntries = 3
		if err := mem.RevokeUserTokensBefore(context.Background(), "user-pinned", now, 24*time.Hour); err != nil {
			t.Fatalf("RevokeUserTokensBefore: %v", err)
		}
		for i := range 20 {
			_ = mem.RevokeSession(context.Background(), "sid-"+strconv.Itoa(i), time.Minute)
			_ = mem.RevokeTokenID(context.Background(), "jti-"+strconv.Itoa(i), time.Minute)
		}
		if revoked, _, err := mem.IsRevoked(context.Background(), Principal{UserID: "user-pinned", IssuedAt: now.Add(-time.Second)}); err != nil || !revoked {
			t.Fatalf("user cutoff was evicted by session/token churn: revoked=%v err=%v", revoked, err)
		}
	})
}

func TestTeamIDAndAccountDeletionLifecycle(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	ecPriv, ecJWK := generateES256Key(t, "kid-team-1")

	jwksVerifier, err := NewJWKSVerifier(JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		StaticKeys: []JWK{ecJWK},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	t.Run("jwks_team_id_claim_parsing", func(t *testing.T) {
		t.Parallel()

		tokSnake := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":     "user-team-parse",
				"org_id":  "org-team-1",
				"team_id": "team-alpha-123",
				"iss":     "https://creators.usedante.app",
				"aud":     "dante-api",
				"exp":     now.Add(time.Hour).Unix(),
			},
		)
		p, err := jwksVerifier.VerifyToken(context.Background(), tokSnake)
		if err != nil {
			t.Fatalf("VerifyToken(team_id): %v", err)
		}
		if p.TeamID != "team-alpha-123" || p.OrgID != "org-team-1" {
			t.Fatalf("expected TeamID=team-alpha-123 OrgID=org-team-1, got %+v", p)
		}

		tokCamel := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":    "user-team-parse",
				"orgId":  "org-team-1",
				"teamId": "team-camel-456",
				"iss":    "https://creators.usedante.app",
				"aud":    "dante-api",
				"exp":    now.Add(time.Hour).Unix(),
			},
		)
		pCamel, err := jwksVerifier.VerifyToken(context.Background(), tokCamel)
		if err != nil {
			t.Fatalf("VerifyToken(teamId): %v", err)
		}
		if pCamel.TeamID != "team-camel-456" {
			t.Fatalf("expected TeamID=team-camel-456, got %q", pCamel.TeamID)
		}

		tokNull := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":     "user-team-parse",
				"team_id": nil,
				"iss":     "https://creators.usedante.app",
				"aud":     "dante-api",
				"exp":     now.Add(time.Hour).Unix(),
			},
		)
		pNull, err := jwksVerifier.VerifyToken(context.Background(), tokNull)
		if err != nil {
			t.Fatalf("VerifyToken(null team_id): %v", err)
		}
		if pNull.TeamID != "" {
			t.Fatalf("expected empty TeamID for null claim, got %q", pNull.TeamID)
		}

		tokBadType := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":     "user-team-parse",
				"team_id": 42,
				"iss":     "https://creators.usedante.app",
				"aud":     "dante-api",
				"exp":     now.Add(time.Hour).Unix(),
			},
		)
		if _, err := jwksVerifier.VerifyToken(context.Background(), tokBadType); !errors.Is(err, ErrMalformedClaims) {
			t.Fatalf("expected ErrMalformedClaims for non-string team_id, got %v", err)
		}
	})

	t.Run("user_deleted_webhook_revokes_jwt_and_cached_api_key_immediately", func(t *testing.T) {
		t.Parallel()

		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		redisRev := NewRedisRevocationStore(rdb)

		const (
			deletedUserKey = "dante_deleted_user_api_key_98765"
			otherUserKey   = "dante_other_active_api_key_12345"
		)
		var verifyHits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if r.URL.Path != "/internal/api-key/verify" {
				w.WriteHeader(http.StatusNotFound)
				return
			}
			verifyHits.Add(1)
			var req struct {
				Key string `json:"key"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Key {
			case deletedUserKey:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_del_1",
						"referenceId": "user-del-1",
						"orgId":       "org-1",
						"teamId":      "team-alpha",
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			case otherUserKey:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_other_1",
						"referenceId": "user-other-2",
						"orgId":       "org-1",
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			default:
				_ = json.NewEncoder(w).Encode(map[string]any{"valid": false})
			}
		}))
		defer srv.Close()

		// Two pods with separate BetterAuthClient caches sharing RedisRevocationStore.
		pod1BA, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: srv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("pod1 NewBetterAuthClient: %v", err)
		}
		pod2BA, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: srv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("pod2 NewBetterAuthClient: %v", err)
		}
		pod1Comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{JWKS: jwksVerifier, BetterAuth: pod1BA, Revocation: redisRev})
		pod2Comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{JWKS: jwksVerifier, BetterAuth: pod2BA, Revocation: redisRev})

		activeJWT := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":     "user-del-1",
				"org_id":  "org-1",
				"team_id": "team-alpha",
				"sid":     "sid-del-1",
				"jti":     "jti-del-1",
				"iat":     now.Add(-2 * time.Minute).Unix(),
				"iss":     "https://creators.usedante.app",
				"aud":     "dante-api",
				"exp":     now.Add(time.Hour).Unix(),
			},
		)

		// Warm JWT + API keys on both pods before user.deleted fires.
		if p, err := pod1Comp.VerifyToken(context.Background(), activeJWT); err != nil || p.TeamID != "team-alpha" {
			t.Fatalf("expected active JWT to succeed before user.deleted, got p=%+v err=%v", p, err)
		}
		if p, err := pod1Comp.VerifyToken(context.Background(), deletedUserKey); err != nil || p.TeamID != "team-alpha" {
			t.Fatalf("pod1 initial API key verify failed: p=%+v err=%v", p, err)
		}
		if _, err := pod2Comp.VerifyToken(context.Background(), deletedUserKey); err != nil {
			t.Fatalf("pod2 initial API key verify failed: %v", err)
		}
		// Cached calls do not hit Better Auth again.
		if _, err := pod1Comp.VerifyToken(context.Background(), deletedUserKey); err != nil {
			t.Fatalf("pod1 cached API key verify failed: %v", err)
		}
		if verifyHits.Load() != 2 {
			t.Fatalf("expected 2 Better Auth verify hits (1 per pod), got %d", verifyHits.Load())
		}

		// Deliver signed user.deleted webhook to pod1 (no api_key_hash -> EvictAllAPIKeys + 24h user cutoff).
		const whSecret = "whsec_user_deleted_test_secret"
		wh := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    redisRev,
			BetterAuth:    pod1BA,
			Now:           func() time.Time { return now },
		})
		body, _ := json.Marshal(LifecycleEvent{
			EventID: "ev-user-del-1",
			Type:    "user.deleted",
			UserID:  "user-del-1",
			OrgID:   "org-1",
			TeamID:  "team-alpha",
		})
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
		req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), body))
		rec := httptest.NewRecorder()
		wh.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"processed"`) {
			t.Fatalf("user.deleted webhook expected 200 processed, got %d body=%s", rec.Code, rec.Body.String())
		}

		// Active ES256 JWT must be immediately revoked on both pods.
		if _, err := pod1Comp.VerifyToken(context.Background(), activeJWT); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod1 expected ErrTokenRevoked for deleted user JWT, got %v", err)
		}
		if _, err := pod2Comp.VerifyToken(context.Background(), activeJWT); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod2 expected ErrTokenRevoked for deleted user JWT, got %v", err)
		}

		// Cached API key on pod1 must miss cache (EvictAllAPIKeys) AND fail with ErrTokenRevoked.
		if _, err := pod1Comp.VerifyToken(context.Background(), deletedUserKey); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod1 expected ErrTokenRevoked for deleted user API key, got %v", err)
		}
		if verifyHits.Load() != 3 {
			t.Fatalf("expected pod1 API key cache to be evicted (3rd verify call), got %d", verifyHits.Load())
		}

		// Pod2 (whose local cache was NOT evicted) must ALSO reject the deleted user's API key via Redis user cutoff!
		if _, err := pod2Comp.VerifyToken(context.Background(), deletedUserKey); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod2 expected ErrTokenRevoked for deleted user API key via shared Redis, got %v", err)
		}

		// Verify 24h revocation TTL in Redis.
		if ttl := mr.TTL(redisRevokedUserPrefix + "user-del-1"); ttl < 23*time.Hour {
			t.Fatalf("expected ~24h TTL for user.deleted cutoff, got %v", ttl)
		}

		// Verify user.deleted with explicit APIKeyHash uses targeted EvictAPIKeyHash without clearing other users' keys.
		if _, err := pod1Comp.VerifyToken(context.Background(), otherUserKey); err != nil {
			t.Fatalf("otherUserKey initial verify failed: %v", err)
		}
		hitsBeforeTargeted := verifyHits.Load()
		bodyTargeted, _ := json.Marshal(LifecycleEvent{
			EventID:    "ev-user-del-2",
			Type:       "user.deleted",
			UserID:     "user-del-3",
			APIKeyHash: HashAPIKey("dante_specific_deleted_key_12345"),
		})
		reqTargeted := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(bodyTargeted))
		reqTargeted.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), bodyTargeted))
		recTargeted := httptest.NewRecorder()
		wh.ServeHTTP(recTargeted, reqTargeted)
		if recTargeted.Code != http.StatusOK {
			t.Fatalf("targeted user.deleted webhook expected 200, got %d", recTargeted.Code)
		}
		if _, err := pod1Comp.VerifyToken(context.Background(), otherUserKey); err != nil {
			t.Fatalf("otherUserKey should remain valid: %v", err)
		}
		if verifyHits.Load() != hitsBeforeTargeted {
			t.Fatalf("targeted EvictAPIKeyHash should not have evicted unrelated key cache")
		}
	})

	t.Run("team_member_removed_webhook_revokes_stale_team_jwt", func(t *testing.T) {
		t.Parallel()

		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		redisRev := NewRedisRevocationStore(rdb)

		comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
			JWKS:       jwksVerifier,
			Revocation: redisRev,
		})

		staleTeamJWT := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":     "user-team-rm-1",
				"org_id":  "org-1",
				"team_id": "team-studio-a",
				"iat":     now.Add(-2 * time.Minute).Unix(),
				"iss":     "https://creators.usedante.app",
				"aud":     "dante-api",
				"exp":     now.Add(time.Hour).Unix(),
			},
		)

		p, err := comp.VerifyToken(context.Background(), staleTeamJWT)
		if err != nil {
			t.Fatalf("expected team-scoped JWT valid before removal: %v", err)
		}
		if p.TeamID != "team-studio-a" {
			t.Fatalf("expected TeamID=team-studio-a, got %q", p.TeamID)
		}

		const whSecret = "whsec_team_member_removed_secret"
		wh := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    redisRev,
			Now:           func() time.Time { return now },
		})

		body, _ := json.Marshal(LifecycleEvent{
			EventID: "ev-team-rm-1",
			Type:    "team.member_removed",
			UserID:  "user-team-rm-1",
			OrgID:   "org-1",
			TeamID:  "team-studio-a",
		})
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
		req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), body))
		rec := httptest.NewRecorder()
		wh.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK || !strings.Contains(rec.Body.String(), `"processed"`) {
			t.Fatalf("team.member_removed webhook expected 200 processed, got %d body=%s", rec.Code, rec.Body.String())
		}

		// Stale team-scoped JWT must be immediately rejected.
		if _, err := comp.VerifyToken(context.Background(), staleTeamJWT); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("expected ErrTokenRevoked for stale team-scoped JWT, got %v", err)
		}

		// Freshly re-issued JWT (after removal cutoff) must succeed.
		freshJWT := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "kid-team-1", "typ": "JWT"},
			map[string]any{
				"sub":    "user-team-rm-1",
				"org_id": "org-1",
				"iat":    now.Add(time.Second).Unix(),
				"iss":    "https://creators.usedante.app",
				"aud":    "dante-api",
				"exp":    now.Add(time.Hour).Unix(),
			},
		)
		if _, err := comp.VerifyToken(context.Background(), freshJWT); err != nil {
			t.Fatalf("expected fresh JWT issued after team.member_removed to succeed, got %v", err)
		}

		// Verify 20-minute TTL on team.member_removed cutoff.
		ttl := mr.TTL(redisRevokedUserPrefix + "user-team-rm-1")
		if ttl <= 19*time.Minute || ttl > 20*time.Minute {
			t.Fatalf("expected ~20m TTL for team.member_removed cutoff, got %v", ttl)
		}
	})
}

func TestPrincipalHasScopeAndVerifyAPIKeyPermissionsParsing(t *testing.T) {
	t.Parallel()

	p := Principal{Scopes: []string{"scripts:read", "Director:Control"}}
	if !p.HasScope("scripts:read") || !p.HasScope("SCRIPTS:READ") || !p.HasScope("director:control") {
		t.Fatalf("expected case-insensitive exact scope matches on %+v", p.Scopes)
	}
	if p.HasScope("scripts:write") || p.HasScope("scripts") || p.HasScope("") {
		t.Fatalf("unexpected scope match on %+v", p.Scopes)
	}

	now := time.Date(2026, 8, 1, 12, 0, 0, 0, time.UTC)
	baSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		var req struct {
			Key string `json:"key"`
		}
		_ = json.NewDecoder(r.Body).Decode(&req)
		switch req.Key {
		case "dante_top_level_perms_key_1":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"orgId": "org-top-1",
				"role":  "creator",
				"permissions": map[string][]string{
					"scripts":  {"read", "write"},
					"director": {"control"},
				},
				"key": map[string]any{
					"id":          "ak_top_1",
					"referenceId": "user-top-1",
					"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
				},
			})
		case "dante_zero_scope_key_1234":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_zero",
					"referenceId": "user-zero-1",
					"orgId":       "org-top-1",
					"role":        "creator",
				},
			})
		default:
			_ = json.NewEncoder(w).Encode(map[string]any{"valid": false})
		}
	}))
	defer baSrv.Close()

	client, err := NewBetterAuthClient(BetterAuthConfig{
		AuthOrigin:     baSrv.URL,
		APIKeyCacheTTL: time.Minute,
		Now:            func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewBetterAuthClient: %v", err)
	}

	parsed, err := client.VerifyAPIKey(context.Background(), "dante_top_level_perms_key_1")
	if err != nil {
		t.Fatalf("VerifyAPIKey top-level permissions: %v", err)
	}
	if !parsed.IsAPIKey || parsed.OrgID != "org-top-1" || parsed.Role != RoleCreator {
		t.Fatalf("unexpected principal fields: %+v", parsed)
	}
	if !parsed.HasScope("scripts:read") || !parsed.HasScope("scripts:write") || !parsed.HasScope("director:control") || parsed.HasScope("handoff:export") {
		t.Fatalf("unexpected parsed permissions scopes: %+v", parsed.Scopes)
	}

	zeroScope, err := client.VerifyAPIKey(context.Background(), "dante_zero_scope_key_1234")
	if err != nil {
		t.Fatalf("VerifyAPIKey zero scope: %v", err)
	}
	if len(zeroScope.Scopes) != 0 {
		t.Fatalf("expected 0 scopes, got %+v", zeroScope.Scopes)
	}
}

func TestCompositeAuthenticatorCanonicalizesWebAndNativeWorkspaceID(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 8, 1, 12, 0, 0, 0, time.UTC)
	ecPriv, ecJWK := generateES256Key(t, "kid-ws-canon-1")
	jwks, err := NewJWKSVerifier(JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		StaticKeys: []JWK{ecJWK},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	const canonicalWS = "ws-uuid-canonical-1234"
	comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
		JWKS: jwks,
		LivePolicyResolver: func(_ context.Context, _ Principal) (PolicySnapshot, error) {
			return PolicySnapshot{
				OrgID:              "org-split-1",
				DefaultWorkspaceID: canonicalWS,
				AllowedWorkspaces:  []string{canonicalWS, "ws-uuid-secondary-5678"},
				Role:               RoleCreator,
				PlanTier:           "studio",
				ActiveMember:       true,
			}, nil
		},
	})

	// Web JWT sends workspace_id == org_id.
	webJWT := signES256JWT(t, ecPriv,
		map[string]any{"alg": "ES256", "kid": "kid-ws-canon-1", "typ": "JWT"},
		map[string]any{
			"sub":          "user-1",
			"org_id":       "org-split-1",
			"workspace_id": "org-split-1",
			"role":         "creator",
			"iss":          "https://creators.usedante.app",
			"aud":          "dante-api",
			"exp":          now.Add(time.Hour).Unix(),
		},
	)
	// Native macOS/iOS JWT omits workspace_id ("").
	nativeJWT := signES256JWT(t, ecPriv,
		map[string]any{"alg": "ES256", "kid": "kid-ws-canon-1", "typ": "JWT"},
		map[string]any{
			"sub":    "user-1",
			"org_id": "org-split-1",
			"role":   "creator",
			"iss":    "https://creators.usedante.app",
			"aud":    "dante-api",
			"exp":    now.Add(time.Hour).Unix(),
		},
	)
	// Explicit secondary workspace within the same org stays intact.
	secondaryJWT := signES256JWT(t, ecPriv,
		map[string]any{"alg": "ES256", "kid": "kid-ws-canon-1", "typ": "JWT"},
		map[string]any{
			"sub":          "user-1",
			"org_id":       "org-split-1",
			"workspace_id": "ws-uuid-secondary-5678",
			"role":         "creator",
			"iss":          "https://creators.usedante.app",
			"aud":          "dante-api",
			"exp":          now.Add(time.Hour).Unix(),
		},
	)
	// Foreign workspace is still rejected with ErrCrossTenantWorkspace.
	foreignJWT := signES256JWT(t, ecPriv,
		map[string]any{"alg": "ES256", "kid": "kid-ws-canon-1", "typ": "JWT"},
		map[string]any{
			"sub":          "user-1",
			"org_id":       "org-split-1",
			"workspace_id": "ws-foreign-9999",
			"role":         "creator",
			"iss":          "https://creators.usedante.app",
			"aud":          "dante-api",
			"exp":          now.Add(time.Hour).Unix(),
		},
	)

	webP, err := comp.VerifyToken(context.Background(), webJWT)
	if err != nil {
		t.Fatalf("VerifyToken webJWT: %v", err)
	}
	nativeP, err := comp.VerifyToken(context.Background(), nativeJWT)
	if err != nil {
		t.Fatalf("VerifyToken nativeJWT: %v", err)
	}
	if webP.WorkspaceID != canonicalWS || nativeP.WorkspaceID != canonicalWS || webP.WorkspaceID != nativeP.WorkspaceID {
		t.Fatalf("expected Web (%q) and Native (%q) to resolve to identical canonical workspace %q", webP.WorkspaceID, nativeP.WorkspaceID, canonicalWS)
	}

	secP, err := comp.VerifyToken(context.Background(), secondaryJWT)
	if err != nil {
		t.Fatalf("VerifyToken secondaryJWT: %v", err)
	}
	if secP.WorkspaceID != "ws-uuid-secondary-5678" {
		t.Fatalf("expected secondary workspace preserved, got %q", secP.WorkspaceID)
	}

	if _, err := comp.VerifyToken(context.Background(), foreignJWT); !errors.Is(err, ErrCrossTenantWorkspace) {
		t.Fatalf("expected ErrCrossTenantWorkspace for foreign workspace, got %v", err)
	}
}

type pipelineCountingHook struct {
	singleCalls   atomic.Int32
	pipelineCalls atomic.Int32
}

func (h *pipelineCountingHook) DialHook(next redis.DialHook) redis.DialHook { return next }
func (h *pipelineCountingHook) ProcessHook(next redis.ProcessHook) redis.ProcessHook {
	return func(ctx context.Context, cmd redis.Cmder) error {
		h.singleCalls.Add(1)
		return next(ctx, cmd)
	}
}
func (h *pipelineCountingHook) ProcessPipelineHook(next redis.ProcessPipelineHook) redis.ProcessPipelineHook {
	return func(ctx context.Context, cmds []redis.Cmder) error {
		h.pipelineCalls.Add(1)
		return next(ctx, cmds)
	}
}

func TestRound3BAuthHardening(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 9, 1, 12, 0, 0, 0, time.UTC)

	t.Run("p0_1_multipod_apikey_revoked_by_id_targeted_eviction_and_fallback", func(t *testing.T) {
		t.Parallel()

		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		redisRev := NewRedisRevocationStore(rdb)

		const (
			keyA = "dante_tenant_a_live_key_12345"
			keyB = "dante_tenant_b_live_key_67890"
			keyC = "dante_tenant_c_fallback_12345"
		)
		var verifyHits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			verifyHits.Add(1)
			var req struct {
				Key string `json:"key"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Key {
			case keyA:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_tenant_a",
						"referenceId": "user-tenant-a",
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			case keyB:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_tenant_b",
						"referenceId": "user-tenant-b",
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			case keyC:
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_tenant_c",
						"referenceId": "user-tenant-c",
						"createdAt":   now.Add(-5 * time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			default:
				_ = json.NewEncoder(w).Encode(map[string]any{"valid": false})
			}
		}))
		defer srv.Close()

		pod1BA, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: srv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("pod1BA: %v", err)
		}
		pod2BA, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: srv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("pod2BA: %v", err)
		}
		pod1Comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{BetterAuth: pod1BA, Revocation: redisRev})
		pod2Comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{BetterAuth: pod2BA, Revocation: redisRev})

		// Warm both pods' local caches for Tenant A and Tenant B.
		for _, k := range []string{keyA, keyB} {
			if _, err := pod1Comp.VerifyToken(context.Background(), k); err != nil {
				t.Fatalf("pod1 warm %s: %v", k, err)
			}
			if _, err := pod2Comp.VerifyToken(context.Background(), k); err != nil {
				t.Fatalf("pod2 warm %s: %v", k, err)
			}
		}
		hitsAfterWarm := verifyHits.Load()

		// Deliver apikey.revoked webhook with ONLY api_key_id to pod1.
		const whSecret = "whsec_round3b_apikey_id"
		whPod1 := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    redisRev,
			BetterAuth:    pod1BA,
			Now:           func() time.Time { return now },
		})
		body, _ := json.Marshal(LifecycleEvent{
			EventID:  "ev-ak-id-1",
			Type:     "apikey.revoked",
			APIKeyID: "ak_tenant_a",
		})
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
		req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), body))
		rec := httptest.NewRecorder()
		whPod1.ServeHTTP(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("webhook status = %d, want 200", rec.Code)
		}

		// Verify Redis key dante:revoked:apikeyid:ak_tenant_a exists.
		if !mr.Exists(redisRevokedAPIKeyIDPrefix + "ak_tenant_a") {
			t.Fatalf("expected Redis key %s to exist", redisRevokedAPIKeyIDPrefix+"ak_tenant_a")
		}

		// Pod2 (whose local cache was NOT evicted) MUST immediately reject keyA via Redis RevokeAPIKeyID!
		if _, err := pod2Comp.VerifyToken(context.Background(), keyA); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod2 expected ErrTokenRevoked for keyA via api_key_id, got %v", err)
		}
		// Pod1 MUST also reject keyA (and its local cache entry for keyA was evicted by ID).
		if _, err := pod1Comp.VerifyToken(context.Background(), keyA); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("pod1 expected ErrTokenRevoked for keyA, got %v", err)
		}
		// Targeted EvictAPIKeyByID MUST NOT evict Tenant B's cached key on Pod1!
		hitsBeforeB := verifyHits.Load()
		if _, err := pod1Comp.VerifyToken(context.Background(), keyB); err != nil {
			t.Fatalf("pod1 keyB should remain valid, got %v", err)
		}
		if verifyHits.Load() != hitsBeforeB {
			t.Fatalf("EvictAPIKeyByID unexpectedly evicted unrelated tenant keyB (hits %d -> %d)", hitsBeforeB, verifyHits.Load())
		}
		if hitsAfterWarm != 4 {
			t.Fatalf("expected 4 initial warm hits, got %d", hitsAfterWarm)
		}

		// MemoryRevocationStore must also revoke and detect APIKeyID.
		memRev := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
		if err := memRev.RevokeAPIKeyID(context.Background(), "ak_mem_1", time.Minute); err != nil {
			t.Fatalf("mem RevokeAPIKeyID: %v", err)
		}
		if revoked, reason, err := memRev.IsRevoked(context.Background(), Principal{APIKeyID: "ak_mem_1"}); err != nil || !revoked || reason != "api_key_revoked" {
			t.Fatalf("mem IsRevoked(APIKeyID) = (%v, %q, %v), want (true, api_key_revoked, nil)", revoked, reason, err)
		}

		// Fallback: apikey.revoked with NEITHER api_key_id NOR api_key_hash falls back to RevokeUserTokensBefore(user_id).
		if _, err := pod2Comp.VerifyToken(context.Background(), keyC); err != nil {
			t.Fatalf("pod2 warm keyC: %v", err)
		}
		fallbackBody, _ := json.Marshal(LifecycleEvent{
			EventID: "ev-ak-fallback-1",
			Type:    "apikey.revoked",
			UserID:  "user-tenant-c",
		})
		fbReq := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(fallbackBody))
		fbReq.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), fallbackBody))
		fbRec := httptest.NewRecorder()
		whPod1.ServeHTTP(fbRec, fbReq)
		if fbRec.Code != http.StatusOK {
			t.Fatalf("fallback webhook status = %d, want 200", fbRec.Code)
		}
		if _, err := pod2Comp.VerifyToken(context.Background(), keyC); !errors.Is(err, ErrTokenRevoked) {
			t.Fatalf("expected fallback RevokeUserTokensBefore to revoke keyC across pods, got %v", err)
		}
	})

	t.Run("p1_6_bounded_auth_maps_o1_eviction_under_race", func(t *testing.T) {
		t.Parallel()

		mem := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
		mem.maxEntries = 8
		mem.maxUserCutoffs = 6

		var wg sync.WaitGroup
		for i := range 25 {
			wg.Add(1)
			go func(idx int) {
				defer wg.Done()
				_ = mem.RevokeUserTokensBefore(context.Background(), "u-"+strconv.Itoa(idx), now, time.Hour)
				_ = mem.RevokeAPIKeyID(context.Background(), "kid-"+strconv.Itoa(idx), time.Hour)
				_, _, _ = mem.IsRevoked(context.Background(), Principal{UserID: "u-" + strconv.Itoa(idx), IssuedAt: now.Add(-time.Second)})
			}(i)
		}
		wg.Wait()

		mem.mu.RLock()
		cutoffCount := len(mem.userCutoffs)
		apiKeyIDCount := len(mem.apiKeyIDs.entries)
		mem.mu.RUnlock()
		if cutoffCount > mem.maxUserCutoffs {
			t.Fatalf("userCutoffs exceeded cap: got %d > %d", cutoffCount, mem.maxUserCutoffs)
		}
		if apiKeyIDCount > mem.maxEntries {
			t.Fatalf("apiKeyIDs exceeded cap: got %d > %d", apiKeyIDCount, mem.maxEntries)
		}

		// Webhook seenEvents bounded cleanly in O(1).
		wh := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: "whsec_bound",
			MaxSeenEvents: 5,
			Now:           func() time.Time { return now },
		})
		for i := range 20 {
			claimed, claimErr := wh.claimEventID(context.Background(), "ev-"+strconv.Itoa(i), now)
			if claimErr != nil || !claimed {
				t.Fatalf("expected fresh event %d to be claimed, got claimed=%v err=%v", i, claimed, claimErr)
			}
		}
		wh.mu.Lock()
		seenLen := len(wh.seenEvents)
		orderLen := wh.seenOrder.Len()
		wh.mu.Unlock()
		if seenLen > 5 || orderLen != seenLen {
			t.Fatalf("webhook seenEvents inconsistent/unbounded: map=%d list=%d", seenLen, orderLen)
		}
	})

	t.Run("p1_10_jwks_cold_start_failure_backoff_and_double_check", func(t *testing.T) {
		t.Parallel()

		var clockMu sync.Mutex
		curTime := now
		clockFn := func() time.Time {
			clockMu.Lock()
			defer clockMu.Unlock()
			return curTime
		}

		priv, jwk := generateEd25519Key(t, "kid-cold-1")
		var failMode atomic.Bool
		failMode.Store(true)
		var fetchHits atomic.Int32

		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			fetchHits.Add(1)
			time.Sleep(20 * time.Millisecond)
			if failMode.Load() {
				w.WriteHeader(http.StatusInternalServerError)
				return
			}
			w.Header().Set("Content-Type", "application/json")
			_ = json.NewEncoder(w).Encode(JWKS{Keys: []JWK{jwk}})
		}))
		defer srv.Close()

		verifier, err := NewJWKSVerifier(JWKSConfig{
			JWKSURL:            srv.URL + "/api/auth/jwks",
			Issuer:             "https://creators.usedante.app",
			Audience:           "dante-api",
			HTTPClient:         srv.Client(),
			CacheTTL:           5 * time.Minute,
			MinRefreshInterval: 10 * time.Second,
			Now:                clockFn,
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}

		tok := signEdDSAJWT(t, priv,
			map[string]any{"alg": "EdDSA", "kid": "kid-cold-1"},
			map[string]any{
				"sub": "user-cold",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)

		// 20 concurrent cold-start calls against a failing JWKS endpoint must trigger ONLY 1 HTTP attempt.
		var wg sync.WaitGroup
		for range 20 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrJWKSFetchFailed) {
					t.Errorf("expected ErrJWKSFetchFailed on cold failure, got %v", err)
				}
			}()
		}
		wg.Wait()

		// Sequential retries within MinRefreshInterval must NOT hammer the down JWKS endpoint!
		for range 10 {
			if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrJWKSFetchFailed) {
				t.Fatalf("expected ErrJWKSFetchFailed during cold backoff, got %v", err)
			}
		}
		if got := fetchHits.Load(); got != 1 {
			t.Fatalf("cold-start failure thundering herd: expected 1 outbound JWKS fetch during backoff, got %d", got)
		}

		// Advance clock past MinRefreshInterval and recover JWKS server -> 20 concurrent calls coalesce to 1 fetch (total 2).
		failMode.Store(false)
		clockMu.Lock()
		curTime = curTime.Add(11 * time.Second)
		clockMu.Unlock()

		for range 20 {
			wg.Add(1)
			go func() {
				defer wg.Done()
				if _, err := verifier.VerifyToken(context.Background(), tok); err != nil {
					t.Errorf("expected recovery verify to succeed, got %v", err)
				}
			}()
		}
		wg.Wait()
		if got := fetchHits.Load(); got != 2 {
			t.Fatalf("expected exactly 2 total JWKS fetches after recovery, got %d", got)
		}
	})

	t.Run("p2_verify_api_key_singleflight_coalescing", func(t *testing.T) {
		t.Parallel()

		var verifyHits atomic.Int32
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			verifyHits.Add(1)
			time.Sleep(30 * time.Millisecond)
			_ = json.NewEncoder(w).Encode(map[string]any{
				"valid": true,
				"key": map[string]any{
					"id":          "ak_sf_1",
					"referenceId": "user-sf-1",
					"enabled":     true,
				},
			})
		}))
		defer srv.Close()

		ba, err := NewBetterAuthClient(BetterAuthConfig{
			AuthOrigin:     srv.URL,
			APIKeyCacheTTL: time.Minute,
			Now:            func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewBetterAuthClient: %v", err)
		}

		const workers = 25
		var wg sync.WaitGroup
		errCh := make(chan error, workers)
		for range workers {
			wg.Add(1)
			go func() {
				defer wg.Done()
				p, err := ba.VerifyAPIKey(context.Background(), "dante_singleflight_key_12345")
				if err != nil {
					errCh <- err
					return
				}
				if p.UserID != "user-sf-1" || p.APIKeyID != "ak_sf_1" {
					errCh <- errors.New("unexpected principal")
				}
			}()
		}
		wg.Wait()
		close(errCh)
		for err := range errCh {
			t.Fatalf("concurrent VerifyAPIKey failed: %v", err)
		}
		if got := verifyHits.Load(); got != 1 {
			t.Fatalf("expected 1 single-flight POST to /internal/api-key/verify, got %d", got)
		}
	})

	t.Run("p2_redis_revocation_1rtt_pipeline_and_503_on_outage", func(t *testing.T) {
		t.Parallel()

		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()
		hook := &pipelineCountingHook{}
		rdb.AddHook(hook)

		redisRev := NewRedisRevocationStore(rdb)
		p := Principal{
			UserID:     "user-pipe-1",
			SessionID:  "sid-pipe-1",
			TokenID:    "jti-pipe-1",
			APIKeyID:   "ak-pipe-1",
			APIKeyHash: HashAPIKey("dante_pipe_test_key_12345"),
			IssuedAt:   now,
		}
		revoked, _, err := redisRev.IsRevoked(context.Background(), p)
		if err != nil || revoked {
			t.Fatalf("expected non-revoked principal, got revoked=%v err=%v", revoked, err)
		}
		if hook.pipelineCalls.Load() != 1 || hook.singleCalls.Load() != 0 {
			t.Fatalf("expected 1 pipelined RTT (0 single calls), got pipeline=%d single=%d",
				hook.pipelineCalls.Load(), hook.singleCalls.Load())
		}

		// Simulate Redis outage -> fail closed with ErrRevocationStoreUnavailable -> RequireAuth returns HTTP 503.
		priv, jwk := generateEd25519Key(t, "kid-503-1")
		jv, err := NewJWKSVerifier(JWKSConfig{
			Now:        func() time.Time { return now },
			StaticKeys: []JWK{jwk},
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}
		comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
			JWKS:       jv,
			Revocation: redisRev,
		})
		tok := signEdDSAJWT(t, priv,
			map[string]any{"alg": "EdDSA", "kid": "kid-503-1"},
			map[string]any{
				"sub": "user-pipe-1",
				"sid": "sid-pipe-1",
				"jti": "jti-pipe-1",
				"iat": now.Unix(),
				"exp": now.Add(time.Hour).Unix(),
			},
		)

		mr.Close()

		revoked, _, err = redisRev.IsRevoked(context.Background(), p)
		if !revoked || !errors.Is(err, ErrRevocationStoreUnavailable) {
			t.Fatalf("expected fail-closed ErrRevocationStoreUnavailable on Redis outage, got revoked=%v err=%v", revoked, err)
		}
		_, verErr := comp.VerifyToken(context.Background(), tok)
		if !errors.Is(verErr, ErrRevocationStoreUnavailable) || !errors.Is(verErr, ErrTokenRevoked) {
			t.Fatalf("expected VerifyToken to wrap both ErrRevocationStoreUnavailable and ErrTokenRevoked, got %v", verErr)
		}

		protected := RequireAuth(comp)(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			w.WriteHeader(http.StatusOK)
		}))
		req := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		req.Header.Set("Authorization", "Bearer "+tok)
		rec := httptest.NewRecorder()
		protected.ServeHTTP(rec, req)
		if rec.Code != http.StatusServiceUnavailable {
			t.Fatalf("RequireAuth on Redis revocation outage status = %d, want 503 (body=%s)", rec.Code, rec.Body.String())
		}
	})
}

func TestRound4BAuthSecurityFixes(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 10, 1, 12, 0, 0, 0, time.UTC)

	t.Run("p1_2_api_key_role_clamped_never_escalated", func(t *testing.T) {
		t.Parallel()

		baSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			var req struct {
				Key string `json:"key"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Key {
			case "dante_owner_minted_creator_key":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_creator_1",
						"referenceId": "user-owner-1",
						"orgId":       "org-clamp-1",
						"role":        "creator",
						"scopes":      []string{"scripts:read", "scripts:write"},
						"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			case "dante_missing_role_key_12345":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_norole_1",
						"referenceId": "user-owner-1",
						"orgId":       "org-clamp-1",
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

		baClient, err := NewBetterAuthClient(BetterAuthConfig{
			AuthOrigin:     baSrv.URL,
			APIKeyCacheTTL: time.Minute,
			Now:            func() time.Time { return now },
		})
		if err != nil {
			t.Fatalf("NewBetterAuthClient: %v", err)
		}

		var roleMu sync.RWMutex
		liveRole := RoleOwner
		comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
			BetterAuth: baClient,
			LivePolicyResolver: func(_ context.Context, _ Principal) (PolicySnapshot, error) {
				roleMu.RLock()
				r := liveRole
				roleMu.RUnlock()
				return PolicySnapshot{
					OrgID:              "org-clamp-1",
					DefaultWorkspaceID: "ws-clamp-1",
					Role:               r,
					PlanTier:           "studio",
					ActiveMember:       true,
				}, nil
			},
		})

		// Owner-minted creator API key MUST stay RoleCreator (never escalate to RoleOwner).
		p, err := comp.VerifyToken(context.Background(), "dante_owner_minted_creator_key")
		if err != nil {
			t.Fatalf("VerifyToken creator key: %v", err)
		}
		if p.Role != RoleCreator {
			t.Fatalf("API key role escalated: got %q, want %q", p.Role, RoleCreator)
		}

		// Demoting owner to editor MUST clamp the creator API key down to RoleEditor.
		roleMu.Lock()
		liveRole = RoleEditor
		roleMu.Unlock()
		pDemoted, err := comp.VerifyToken(context.Background(), "dante_owner_minted_creator_key")
		if err != nil {
			t.Fatalf("VerifyToken demoted creator key: %v", err)
		}
		if pDemoted.Role != RoleEditor {
			t.Fatalf("demoted API key role not clamped: got %q, want %q", pDemoted.Role, RoleEditor)
		}

		// API key without a valid role MUST fail closed with ErrInvalidAPIKey.
		if _, err := comp.VerifyToken(context.Background(), "dante_missing_role_key_12345"); !errors.Is(err, ErrInvalidAPIKey) {
			t.Fatalf("expected ErrInvalidAPIKey for API key missing role, got %v", err)
		}
	})

	t.Run("p1_3_reject_jws_crit_and_b64_false_headers", func(t *testing.T) {
		t.Parallel()

		ecPriv, ecJWK := generateES256Key(t, "kid-rfc7515")
		verifier, err := NewJWKSVerifier(JWKSConfig{
			Issuer:     "https://creators.usedante.app",
			Audience:   "dante-api",
			Now:        func() time.Time { return now },
			StaticKeys: []JWK{ecJWK},
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}
		baseClaims := map[string]any{
			"sub": "user-rfc7515",
			"iss": "https://creators.usedante.app",
			"aud": "dante-api",
			"exp": now.Add(time.Hour).Unix(),
		}

		rejectedHeaders := []map[string]any{
			{"alg": "ES256", "kid": "kid-rfc7515", "typ": "JWT", "crit": []string{"b64"}},
			{"alg": "ES256", "kid": "kid-rfc7515", "typ": "JWT", "crit": []string{}},
			{"alg": "ES256", "kid": "kid-rfc7515", "typ": "JWT", "crit": nil},
			{"alg": "ES256", "kid": "kid-rfc7515", "typ": "JWT", "b64": false},
		}
		for i, hdr := range rejectedHeaders {
			tok := signES256JWT(t, ecPriv, hdr, baseClaims)
			if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrMalformedToken) {
				t.Fatalf("case %d (%v): expected ErrMalformedToken, got %v", i, hdr, err)
			}
		}

		// Explicit b64: true with no crit remains valid.
		okTok := signES256JWT(t, ecPriv, map[string]any{
			"alg": "ES256", "kid": "kid-rfc7515", "typ": "JWT", "b64": true,
		}, baseClaims)
		if _, err := verifier.VerifyToken(context.Background(), okTok); err != nil {
			t.Fatalf("expected b64:true JWT to pass, got %v", err)
		}
	})

	t.Run("p1_4_subsecond_cutoff_truncation_prevented", func(t *testing.T) {
		t.Parallel()

		baseSec := time.Date(2026, 10, 1, 12, 0, 0, 0, time.UTC)
		const whSecret = "whsec_subsecond_cutoff"

		// Case A: Both Timestamp (RFC3339Nano) and OccurredAt present -> Timestamp takes precedence!
		revA := NewMemoryRevocationStoreWithClock(func() time.Time { return baseSec.Add(2 * time.Second) })
		whA := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    revA,
			Now:           func() time.Time { return baseSec.Add(2 * time.Second) },
		})
		bodyA, _ := json.Marshal(LifecycleEvent{
			EventID:    "ev-subsec-a",
			Type:       "user.password_changed",
			UserID:     "user-subsec-a",
			OccurredAt: baseSec.Unix(),
			Timestamp:  baseSec.Add(800 * time.Millisecond).Format(time.RFC3339Nano),
		})
		reqA := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(bodyA))
		reqA.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, baseSec.Add(2*time.Second).Unix(), bodyA))
		recA := httptest.NewRecorder()
		whA.ServeHTTP(recA, reqA)
		if recA.Code != http.StatusOK {
			t.Fatalf("case A webhook status = %d body=%s", recA.Code, recA.Body.String())
		}
		// Session issued at .500ms in the SAME second MUST be revoked!
		if revoked, _, err := revA.IsRevoked(context.Background(), Principal{
			UserID:   "user-subsec-a",
			IssuedAt: baseSec.Add(500 * time.Millisecond),
		}); err != nil || !revoked {
			t.Fatalf("same-second token (.500ms) survived .800ms revocation: revoked=%v err=%v", revoked, err)
		}
		// Session issued AFTER .800ms (at .900ms) MUST survive!
		if revoked, _, err := revA.IsRevoked(context.Background(), Principal{
			UserID:   "user-subsec-a",
			IssuedAt: baseSec.Add(900 * time.Millisecond),
		}); err != nil || revoked {
			t.Fatalf("token issued after .800ms (.900ms) was over-revoked: revoked=%v err=%v", revoked, err)
		}

		// Case B: Only integer-second OccurredAt present -> rounded to 999_999_999ns (clamped to now).
		revB := NewMemoryRevocationStoreWithClock(func() time.Time { return baseSec.Add(2 * time.Second) })
		whB := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    revB,
			Now:           func() time.Time { return baseSec.Add(2 * time.Second) },
		})
		bodyB, _ := json.Marshal(LifecycleEvent{
			EventID:    "ev-subsec-b",
			Type:       "user.banned",
			UserID:     "user-subsec-b",
			OccurredAt: baseSec.Unix(),
		})
		reqB := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(bodyB))
		reqB.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, baseSec.Add(2*time.Second).Unix(), bodyB))
		recB := httptest.NewRecorder()
		whB.ServeHTTP(recB, reqB)
		if recB.Code != http.StatusOK {
			t.Fatalf("case B webhook status = %d body=%s", recB.Code, recB.Body.String())
		}
		if revoked, _, err := revB.IsRevoked(context.Background(), Principal{
			UserID:   "user-subsec-b",
			IssuedAt: baseSec.Add(750 * time.Millisecond),
		}); err != nil || !revoked {
			t.Fatalf("same-second token (.750ms) survived integer-second OccurredAt revocation: revoked=%v err=%v", revoked, err)
		}
		if revoked, _, err := revB.IsRevoked(context.Background(), Principal{
			UserID:   "user-subsec-b",
			IssuedAt: baseSec.Add(1 * time.Second),
		}); err != nil || revoked {
			t.Fatalf("next-second token should not be revoked by prior second OccurredAt: revoked=%v err=%v", revoked, err)
		}

		// Case C: OccurredAt rounded to 999_999_999ns MUST be clamped to `now` when now is mid-second.
		midSecNow := baseSec.Add(600 * time.Millisecond)
		revC := NewMemoryRevocationStoreWithClock(func() time.Time { return midSecNow })
		whC := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    revC,
			Now:           func() time.Time { return midSecNow },
		})
		bodyC, _ := json.Marshal(LifecycleEvent{
			EventID:    "ev-subsec-c",
			Type:       "user.banned",
			UserID:     "user-subsec-c",
			OccurredAt: baseSec.Unix(),
		})
		reqC := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(bodyC))
		reqC.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, midSecNow.Unix(), bodyC))
		recC := httptest.NewRecorder()
		whC.ServeHTTP(recC, reqC)
		if recC.Code != http.StatusOK {
			t.Fatalf("case C webhook status = %d", recC.Code)
		}
		if revoked, _, err := revC.IsRevoked(context.Background(), Principal{
			UserID:   "user-subsec-c",
			IssuedAt: baseSec.Add(500 * time.Millisecond),
		}); err != nil || !revoked {
			t.Fatalf("expected .500ms token revoked at mid-second now=.600ms")
		}
		if revoked, _, err := revC.IsRevoked(context.Background(), Principal{
			UserID:   "user-subsec-c",
			IssuedAt: baseSec.Add(700 * time.Millisecond),
		}); err != nil || revoked {
			t.Fatalf("cutoff must be clamped to now (.600ms), not .999ms")
		}
	})

	t.Run("p1_5_require_event_id_and_cross_pod_redis_dedup", func(t *testing.T) {
		t.Parallel()

		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		defer func() { _ = rdb.Close() }()

		const whSecret = "whsec_redis_dedup_cross_pod"
		var failOnce atomic.Bool
		failOnce.Store(true)
		var handledCount atomic.Int32

		newPodHandler := func() *LifecycleWebhookHandler {
			return NewLifecycleWebhookHandler(LifecycleWebhookConfig{
				WebhookSecret: whSecret,
				Revocation:    NewRedisRevocationStore(rdb),
				Redis:         rdb,
				OrgSyncHandler: func(_ context.Context, ev LifecycleEvent) error {
					if ev.EventID == "ev-retry-1" && failOnce.CompareAndSwap(true, false) {
						return errors.New("transient db failure")
					}
					handledCount.Add(1)
					return nil
				},
				Now: func() time.Time { return now },
			})
		}

		pod1 := newPodHandler()
		pod2 := newPodHandler()

		sendTo := func(h *LifecycleWebhookHandler, ev LifecycleEvent) *httptest.ResponseRecorder {
			body, _ := json.Marshal(ev)
			req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
			req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), body))
			rec := httptest.NewRecorder()
			h.ServeHTTP(rec, req)
			return rec
		}

		// Missing event_id MUST return 400 Bad Request.
		noIDRec := sendTo(pod1, LifecycleEvent{Type: "session.revoked", SessionID: "sid-1"})
		if noIDRec.Code != http.StatusBadRequest {
			t.Fatalf("missing event_id status = %d, want 400 (body=%s)", noIDRec.Code, noIDRec.Body.String())
		}

		// Cross-pod dedup: Pod 1 processes ev-cross-1; Pod 2 sees duplicate via Redis key.
		r1 := sendTo(pod1, LifecycleEvent{EventID: "ev-cross-1", Type: "organization.created", OrgID: "org-1", UserID: "u-1"})
		if r1.Code != http.StatusOK || !strings.Contains(r1.Body.String(), `"processed"`) {
			t.Fatalf("pod1 expected 200 processed, got %d body=%s", r1.Code, r1.Body.String())
		}
		if !mr.Exists(redisWebhookSeenPrefix + "ev-cross-1") {
			t.Fatalf("expected Redis dedup key %s to exist", redisWebhookSeenPrefix+"ev-cross-1")
		}
		r2 := sendTo(pod2, LifecycleEvent{EventID: "ev-cross-1", Type: "organization.created", OrgID: "org-1", UserID: "u-1"})
		if r2.Code != http.StatusOK || !strings.Contains(r2.Body.String(), `"duplicate"`) {
			t.Fatalf("pod2 replay expected 200 duplicate, got %d body=%s", r2.Code, r2.Body.String())
		}
		if handledCount.Load() != 1 {
			t.Fatalf("cross-pod replay executed handler twice: count=%d", handledCount.Load())
		}

		// On handler error, Redis dedup key MUST be deleted so retries succeed!
		rFail := sendTo(pod1, LifecycleEvent{EventID: "ev-retry-1", Type: "organization.created", OrgID: "org-2", UserID: "u-2"})
		if rFail.Code != http.StatusInternalServerError {
			t.Fatalf("expected 500 on transient handler error, got %d", rFail.Code)
		}
		if mr.Exists(redisWebhookSeenPrefix + "ev-retry-1") {
			t.Fatalf("Redis dedup key must be released on handler failure")
		}
		rRetry := sendTo(pod2, LifecycleEvent{EventID: "ev-retry-1", Type: "organization.created", OrgID: "org-2", UserID: "u-2"})
		if rRetry.Code != http.StatusOK || !strings.Contains(rRetry.Body.String(), `"processed"`) {
			t.Fatalf("retry after error expected 200 processed, got %d body=%s", rRetry.Code, rRetry.Body.String())
		}
		if handledCount.Load() != 2 {
			t.Fatalf("expected 2 total successful executions, got %d", handledCount.Load())
		}
	})

	t.Run("p2_verify_session_token_id_and_user_mismatch", func(t *testing.T) {
		t.Parallel()

		var mode atomic.Int32
		sessSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
			switch mode.Load() {
			case 1:
				// Empty session.id -> must fail closed!
				_ = json.NewEncoder(w).Encode(map[string]any{
					"session": map[string]any{
						"id":        "   ",
						"userId":    "user-1",
						"expiresAt": now.Add(time.Hour).Format(time.RFC3339),
					},
					"user": map[string]any{"id": "user-1", "email": "u1@test.app"},
				})
			case 2:
				// Mismatched session.userId vs user.id -> must fail closed!
				_ = json.NewEncoder(w).Encode(map[string]any{
					"session": map[string]any{
						"id":        "sess-1",
						"userId":    "user-other",
						"expiresAt": now.Add(time.Hour).Format(time.RFC3339),
					},
					"user": map[string]any{"id": "user-1", "email": "u1@test.app"},
				})
			}
		}))
		defer sessSrv.Close()

		ba, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: sessSrv.URL, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("NewBetterAuthClient: %v", err)
		}

		mode.Store(1)
		if _, err := ba.VerifySessionToken(context.Background(), "opaque-tok-empty-sid"); !errors.Is(err, ErrMalformedClaims) {
			t.Fatalf("expected ErrMalformedClaims for empty session.id, got %v", err)
		}
		mode.Store(2)
		if _, err := ba.VerifySessionToken(context.Background(), "opaque-tok-mismatch"); !errors.Is(err, ErrMalformedClaims) {
			t.Fatalf("expected ErrMalformedClaims for session.userId != user.id, got %v", err)
		}
	})

	t.Run("p2_evict_api_keys_by_user_id_and_webhook_fallbacks_and_empty_targets", func(t *testing.T) {
		t.Parallel()

		var hits atomic.Int32
		baSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			hits.Add(1)
			var req struct {
				Key string `json:"key"`
			}
			_ = json.NewDecoder(r.Body).Decode(&req)
			switch req.Key {
			case "dante_user_a_key_123456":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_a",
						"referenceId": "user-a",
						"role":        "creator",
						"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			case "dante_user_b_key_123456":
				_ = json.NewEncoder(w).Encode(map[string]any{
					"valid": true,
					"key": map[string]any{
						"id":          "ak_b",
						"referenceId": "user-b",
						"role":        "creator",
						"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
						"enabled":     true,
					},
				})
			}
		}))
		defer baSrv.Close()

		ba, err := NewBetterAuthClient(BetterAuthConfig{AuthOrigin: baSrv.URL, APIKeyCacheTTL: time.Minute, Now: func() time.Time { return now }})
		if err != nil {
			t.Fatalf("NewBetterAuthClient: %v", err)
		}
		revStore := NewMemoryRevocationStoreWithClock(func() time.Time { return now })
		const whSecret = "whsec_p2_webhook_targets"
		wh := NewLifecycleWebhookHandler(LifecycleWebhookConfig{
			WebhookSecret: whSecret,
			Revocation:    revStore,
			BetterAuth:    ba,
			Now:           func() time.Time { return now },
		})

		send := func(ev LifecycleEvent) *httptest.ResponseRecorder {
			body, _ := json.Marshal(ev)
			req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(body))
			req.Header.Set(AuthWebhookSignatureHeader, SignLifecycleWebhook(whSecret, now.Unix(), body))
			rec := httptest.NewRecorder()
			wh.ServeHTTP(rec, req)
			return rec
		}

		// Warm cache for BOTH user-a and user-b.
		if _, err := ba.VerifyAPIKey(context.Background(), "dante_user_a_key_123456"); err != nil {
			t.Fatalf("warm user-a: %v", err)
		}
		if _, err := ba.VerifyAPIKey(context.Background(), "dante_user_b_key_123456"); err != nil {
			t.Fatalf("warm user-b: %v", err)
		}
		if hits.Load() != 2 {
			t.Fatalf("expected 2 warm hits, got %d", hits.Load())
		}

		// user.deleted on user-a MUST evict user-a's cached key WITHOUT evicting user-b's cached key!
		delRec := send(LifecycleEvent{EventID: "ev-del-a", Type: "user.deleted", UserID: "user-a"})
		if delRec.Code != http.StatusOK {
			t.Fatalf("user.deleted status = %d", delRec.Code)
		}
		// user-b MUST still be a cache hit (hits remains 2).
		if _, err := ba.VerifyAPIKey(context.Background(), "dante_user_b_key_123456"); err != nil {
			t.Fatalf("user-b verify failed: %v", err)
		}
		if hits.Load() != 2 {
			t.Fatalf("user.deleted on user-a evicted unrelated user-b cache (hits=%d, want 2)", hits.Load())
		}
		// user-a MUST miss cache (hits becomes 3).
		if _, err := ba.VerifyAPIKey(context.Background(), "dante_user_a_key_123456"); err != nil {
			t.Fatalf("user-a re-verify: %v", err)
		}
		if hits.Load() != 3 {
			t.Fatalf("expected user-a cache miss after EvictAPIKeysByUserID (hits=%d, want 3)", hits.Load())
		}

		// session.revoked / user.signed_out with empty session_id falls back to RevokeUserTokensBefore(user_id).
		signoutRec := send(LifecycleEvent{EventID: "ev-so-fb", Type: "user.signed_out", UserID: "user-signout-fb"})
		if signoutRec.Code != http.StatusOK {
			t.Fatalf("user.signed_out fallback status = %d", signoutRec.Code)
		}
		if revoked, _, err := revStore.IsRevoked(context.Background(), Principal{
			UserID:   "user-signout-fb",
			IssuedAt: now.Add(-time.Second),
		}); err != nil || !revoked {
			t.Fatalf("expected user.signed_out fallback to revoke user tokens, got revoked=%v err=%v", revoked, err)
		}

		// Revocation events with ALL target identifiers empty MUST return 400 Bad Request!
		emptyTargetTypes := []string{
			"session.revoked",
			"user.signed_out",
			"token.revoked",
			"user.banned",
			"user.password_changed",
			"scim.user_deprovisioned",
			"user.deleted",
			"member.removed",
			"member.role_updated",
			"team.member_removed",
			"apikey.revoked",
		}
		for i, evType := range emptyTargetTypes {
			rec := send(LifecycleEvent{EventID: "ev-empty-" + strconv.Itoa(i), Type: evType})
			if rec.Code != http.StatusBadRequest {
				t.Fatalf("empty target %s status = %d, want 400 (body=%s)", evType, rec.Code, rec.Body.String())
			}
		}
	})

	t.Run("p2_extract_credential_rejects_non_dante_x_api_key", func(t *testing.T) {
		t.Parallel()

		jwtReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		jwtReq.Header.Set("X-API-Key", "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1MSJ9.sig")
		if _, ok := ExtractCredential(jwtReq); ok {
			t.Fatal("ExtractCredential must reject JWT smuggled in X-API-Key")
		}

		opaqueReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		opaqueReq.Header.Set("X-API-Key", "opaque-session-token-123")
		if _, ok := ExtractCredential(opaqueReq); ok {
			t.Fatal("ExtractCredential must reject opaque session token smuggled in X-API-Key")
		}

		validKeyReq := httptest.NewRequest(http.MethodGet, "/v1/orgs", nil)
		validKeyReq.Header.Set("X-API-Key", "dante_valid_api_key_123")
		if tok, ok := ExtractCredential(validKeyReq); !ok || tok != "dante_valid_api_key_123" {
			t.Fatalf("expected valid dante_ X-API-Key to extract, got (%q, %v)", tok, ok)
		}
	})

	t.Run("p2_jwks_amr_and_explicit_mfa_verified", func(t *testing.T) {
		t.Parallel()

		ecPriv, ecJWK := generateES256Key(t, "kid-amr-mfa")
		verifier, err := NewJWKSVerifier(JWKSConfig{
			Issuer:     "https://creators.usedante.app",
			Audience:   "dante-api",
			Now:        func() time.Time { return now },
			StaticKeys: []JWK{ecJWK},
		})
		if err != nil {
			t.Fatalf("NewJWKSVerifier: %v", err)
		}

		verifyClaims := func(extra map[string]any) Principal {
			claims := map[string]any{
				"sub": "user-mfa",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			}
			for k, v := range extra {
				claims[k] = v
			}
			tok := signES256JWT(t, ecPriv, map[string]any{"alg": "ES256", "kid": "kid-amr-mfa", "typ": "JWT"}, claims)
			p, err := verifier.VerifyToken(context.Background(), tok)
			if err != nil {
				t.Fatalf("VerifyToken(%v): %v", extra, err)
			}
			return p
		}

		// Explicit mfa_verified: false MUST NOT be overridden by amr!
		if p := verifyClaims(map[string]any{"mfa_verified": false, "amr": []string{"mfa"}}); p.MFAVerified {
			t.Fatal("explicit mfa_verified=false was overridden by amr")
		}
		if p := verifyClaims(map[string]any{"mfaVerified": false, "amr": []string{"webauthn"}}); p.MFAVerified {
			t.Fatal("explicit mfaVerified=false was overridden by amr")
		}

		// Bare single-factor "otp" MUST NOT satisfy MFAVerified!
		if p := verifyClaims(map[string]any{"amr": []string{"otp"}}); p.MFAVerified {
			t.Fatal("bare amr=[otp] must NOT set MFAVerified=true")
		}
		if p := verifyClaims(map[string]any{"amr": []string{"otp", "OTP"}}); p.MFAVerified {
			t.Fatal("duplicate single factor amr=[otp, OTP] must NOT set MFAVerified=true")
		}

		// Two distinct factors (pwd + otp) or hardware/mfa indicators satisfy MFAVerified!
		if p := verifyClaims(map[string]any{"amr": []string{"pwd", "otp"}}); !p.MFAVerified {
			t.Fatal("two distinct factors amr=[pwd, otp] must set MFAVerified=true")
		}
		for _, strong := range []string{"mfa", "webauthn", "hwk"} {
			if p := verifyClaims(map[string]any{"amr": []string{strong}}); !p.MFAVerified {
				t.Fatalf("amr=[%s] must set MFAVerified=true", strong)
			}
		}
	})
}

func TestVerifySessionTokenPersonalWorkspaceFallbackAndOrgResolution(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)

	baSrv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/api/auth/get-session" {
			w.WriteHeader(http.StatusNotFound)
			return
		}
		switch r.Header.Get("Authorization") {
		case "Bearer opaque-personal-device-token":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"session": map[string]any{
					"id":          "sess-personal-1",
					"userId":      "user-personal-42",
					"authMethod":  "passkey",
					"mfaVerified": true,
					"createdAt":   now.Add(-time.Minute).Format(time.RFC3339),
					"expiresAt":   now.Add(time.Hour).Format(time.RFC3339),
				},
				"user": map[string]any{
					"id":            "user-personal-42",
					"email":         "solo@usedante.app",
					"emailVerified": true,
					"banned":        false,
				},
			})
		case "Bearer opaque-org-device-token":
			_ = json.NewEncoder(w).Encode(map[string]any{
				"session": map[string]any{
					"id":                   "sess-org-1",
					"userId":               "user-org-99",
					"activeOrganizationId": "org-studio-7",
					"activeTeamId":         "team-edit-3",
					"authMethod":           "sso",
					"ssoProvider":          "okta-studio",
					"mfaVerified":          true,
					"createdAt":            now.Add(-time.Minute).Format(time.RFC3339),
					"expiresAt":            now.Add(time.Hour).Format(time.RFC3339),
				},
				"user": map[string]any{
					"id":            "user-org-99",
					"email":         "producer@studio.example",
					"emailVerified": true,
					"banned":        false,
				},
			})
		default:
			w.WriteHeader(http.StatusUnauthorized)
		}
	}))
	defer baSrv.Close()

	baClient, err := NewBetterAuthClient(BetterAuthConfig{
		AuthOrigin: baSrv.URL,
		Now:        func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewBetterAuthClient: %v", err)
	}

	// 1. Direct VerifySessionToken without activeOrganizationId derives "personal:<userID>".
	personalDirect, err := baClient.VerifySessionToken(context.Background(), "opaque-personal-device-token")
	if err != nil {
		t.Fatalf("VerifySessionToken(personal): %v", err)
	}
	if personalDirect.OrgID != "" {
		t.Fatalf("expected empty OrgID for personal session, got %q", personalDirect.OrgID)
	}
	if personalDirect.WorkspaceID != "personal:user-personal-42" {
		t.Fatalf("expected personal workspace fallback %q, got %q", "personal:user-personal-42", personalDirect.WorkspaceID)
	}
	if !personalDirect.MFAVerified || personalDirect.AuthMethod != "passkey" {
		t.Fatalf("expected passkey+MFA posture preserved, got %+v", personalDirect)
	}

	// 2. Direct VerifySessionToken with activeOrganizationId preserves empty WorkspaceID for org resolution.
	orgDirect, err := baClient.VerifySessionToken(context.Background(), "opaque-org-device-token")
	if err != nil {
		t.Fatalf("VerifySessionToken(org): %v", err)
	}
	if orgDirect.OrgID != "org-studio-7" || orgDirect.TeamID != "team-edit-3" {
		t.Fatalf("expected org-studio-7/team-edit-3, got org=%q team=%q", orgDirect.OrgID, orgDirect.TeamID)
	}
	if orgDirect.WorkspaceID != "" {
		t.Fatalf("expected empty WorkspaceID before live org resolution, got %q", orgDirect.WorkspaceID)
	}
	if orgDirect.AuthMethod != "sso" || orgDirect.SSOProvider != "okta-studio" || !orgDirect.MFAVerified {
		t.Fatalf("expected SSO+MFA posture preserved, got %+v", orgDirect)
	}

	// 3. Through CompositeAuthenticator: personal token keeps "personal:<userID>", while org token
	// resolves its canonical org DefaultWorkspaceID and satisfies RequireMFA + SSOEnforced policies.
	comp := NewCompositeAuthenticator(CompositeAuthenticatorConfig{
		BetterAuth:               baClient,
		AllowOpaqueSessionTokens: true,
		LivePolicyResolver: func(_ context.Context, p Principal) (PolicySnapshot, error) {
			if p.OrgID != "org-studio-7" {
				t.Fatalf("unexpected LivePolicyResolver call for OrgID=%q", p.OrgID)
			}
			return PolicySnapshot{
				OrgID:              "org-studio-7",
				DefaultWorkspaceID: "ws-org-studio-7-default",
				AllowedWorkspaces:  []string{"ws-org-studio-7-default"},
				Role:               RoleCreator,
				PlanTier:           "enterprise",
				SSOEnforced:        true,
				RequireMFA:         true,
				ActiveMember:       true,
			}, nil
		},
	})

	personalComp, err := comp.VerifyToken(context.Background(), "opaque-personal-device-token")
	if err != nil {
		t.Fatalf("CompositeAuthenticator.VerifyToken(personal): %v", err)
	}
	if personalComp.WorkspaceID != "personal:user-personal-42" || personalComp.OrgID != "" {
		t.Fatalf("expected personal workspace preserved through composite auth, got %+v", personalComp)
	}

	orgComp, err := comp.VerifyToken(context.Background(), "opaque-org-device-token")
	if err != nil {
		t.Fatalf("CompositeAuthenticator.VerifyToken(org): %v", err)
	}
	if orgComp.WorkspaceID != "ws-org-studio-7-default" || orgComp.OrgID != "org-studio-7" || orgComp.Role != RoleCreator {
		t.Fatalf("expected org default workspace resolved cleanly, got %+v", orgComp)
	}
}

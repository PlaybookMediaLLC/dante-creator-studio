// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"context"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"
)

func generateES256Key(t *testing.T, kid string) (*ecdsa.PrivateKey, JWK) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate p256 key: %v", err)
	}
	xb := make([]byte, es256CoordBytes)
	yb := make([]byte, es256CoordBytes)
	priv.X.FillBytes(xb)
	priv.Y.FillBytes(yb)
	jwk := JWK{
		Kty: "EC",
		Crv: "P-256",
		Alg: "ES256",
		Use: "sig",
		Kid: kid,
		X:   base64.RawURLEncoding.EncodeToString(xb),
		Y:   base64.RawURLEncoding.EncodeToString(yb),
	}
	return priv, jwk
}

func generateEd25519Key(t *testing.T, kid string) (ed25519.PrivateKey, JWK) {
	t.Helper()
	pub, priv, err := ed25519.GenerateKey(rand.Reader)
	if err != nil {
		t.Fatalf("generate ed25519 key: %v", err)
	}
	jwk := JWK{
		Kty: "OKP",
		Crv: "Ed25519",
		Alg: "EdDSA",
		Use: "sig",
		Kid: kid,
		X:   base64.RawURLEncoding.EncodeToString(pub),
	}
	return priv, jwk
}

func signES256JWT(t *testing.T, priv *ecdsa.PrivateKey, header, claims map[string]any) string {
	t.Helper()
	hb, err := json.Marshal(header)
	if err != nil {
		t.Fatalf("marshal header: %v", err)
	}
	cb, err := json.Marshal(claims)
	if err != nil {
		t.Fatalf("marshal claims: %v", err)
	}
	signingInput := base64.RawURLEncoding.EncodeToString(hb) + "." + base64.RawURLEncoding.EncodeToString(cb)
	digest := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, priv, digest[:])
	if err != nil {
		t.Fatalf("ecdsa sign: %v", err)
	}
	sig := make([]byte, es256SignatureBytes)
	r.FillBytes(sig[:es256CoordBytes])
	s.FillBytes(sig[es256CoordBytes:])
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func signEdDSAJWT(t *testing.T, priv ed25519.PrivateKey, header, claims map[string]any) string {
	t.Helper()
	hb, err := json.Marshal(header)
	if err != nil {
		t.Fatalf("marshal header: %v", err)
	}
	cb, err := json.Marshal(claims)
	if err != nil {
		t.Fatalf("marshal claims: %v", err)
	}
	signingInput := base64.RawURLEncoding.EncodeToString(hb) + "." + base64.RawURLEncoding.EncodeToString(cb)
	sig := ed25519.Sign(priv, []byte(signingInput))
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func TestJWKSVerifierES256AndEdDSA(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	ecPriv, ecJWK := generateES256Key(t, "ec-kid-1")
	edPriv, edJWK := generateEd25519Key(t, "ed-kid-1")

	verifier, err := NewJWKSVerifier(JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		ClockSkew:  10 * time.Second,
		StaticKeys: []JWK{ecJWK, edJWK},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	t.Run("valid_es256", func(t *testing.T) {
		t.Parallel()
		tok := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "ec-kid-1", "typ": "JWT"},
			map[string]any{
				"sub":                    "user-123",
				"email":                  "creator@usedante.app",
				"org_id":                 "org-1",
				"workspace_id":           "ws-1",
				"role":                   "admin",
				"plan_tier":              "studio",
				"enforce_local_only_nda": true,
				"allow_hosted_ai":        false,
				"iss":                    "https://creators.usedante.app",
				"aud":                    "dante-api",
				"nbf":                    now.Add(-time.Minute).Unix(),
				"exp":                    now.Add(time.Hour).Unix(),
			},
		)

		p, err := verifier.VerifyToken(context.Background(), tok)
		if err != nil {
			t.Fatalf("VerifyToken(ES256) unexpected error: %v", err)
		}
		if p.UserID != "user-123" || p.Email != "creator@usedante.app" || p.OrgID != "org-1" ||
			p.WorkspaceID != "ws-1" || p.Role != RoleAdmin || p.PlanTier != "studio" ||
			!p.EnforceLocalOnlyNDA || p.AllowHostedAI || p.Token != tok {
			t.Fatalf("unexpected principal: %+v", p)
		}
	})

	t.Run("valid_eddsa_with_array_audience", func(t *testing.T) {
		t.Parallel()
		tok := signEdDSAJWT(t, edPriv,
			map[string]any{"alg": "EdDSA", "kid": "ed-kid-1", "typ": "JWT"},
			map[string]any{
				"sub":             "user-ed-99",
				"email":           "owner@usedante.app",
				"orgId":           "org-ed",
				"workspaceId":     "ws-ed",
				"role":            "owner",
				"planTier":        "enterprise",
				"allow_hosted_ai": true,
				"iss":             "https://creators.usedante.app",
				"aud":             []string{"web-app", "dante-api"},
				"exp":             now.Add(time.Hour).Unix(),
			},
		)

		p, err := verifier.VerifyToken(context.Background(), tok)
		if err != nil {
			t.Fatalf("VerifyToken(EdDSA) unexpected error: %v", err)
		}
		if p.UserID != "user-ed-99" || p.Role != RoleOwner || !p.AllowHostedAI || p.OrgID != "org-ed" {
			t.Fatalf("unexpected principal: %+v", p)
		}
	})

	t.Run("tampered_signature_rejected", func(t *testing.T) {
		t.Parallel()
		tok := signEdDSAJWT(t, edPriv,
			map[string]any{"alg": "EdDSA", "kid": "ed-kid-1"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		parts := strings.Split(tok, ".")
		rawSig, decErr := base64.RawURLEncoding.DecodeString(parts[2])
		if decErr != nil {
			t.Fatalf("decode sig: %v", decErr)
		}
		rawSig[0] ^= 0xff
		parts[2] = base64.RawURLEncoding.EncodeToString(rawSig)
		if _, err := verifier.VerifyToken(context.Background(), strings.Join(parts, ".")); !errors.Is(err, ErrInvalidSignature) {
			t.Fatalf("expected ErrInvalidSignature, got %v", err)
		}
	})

	t.Run("algorithm_confusion_rejected", func(t *testing.T) {
		t.Parallel()
		// Claim ES256 while referencing an Ed25519 key.
		tok := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "ed-kid-1"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrUnsupportedAlgorithm) {
			t.Fatalf("expected ErrUnsupportedAlgorithm, got %v", err)
		}

		// alg: none must be rejected.
		noneTok := signES256JWT(t, ecPriv,
			map[string]any{"alg": "none", "kid": "ec-kid-1"},
			map[string]any{"sub": "user-1", "exp": now.Add(time.Hour).Unix()},
		)
		if _, err := verifier.VerifyToken(context.Background(), noneTok); !errors.Is(err, ErrUnsupportedAlgorithm) {
			t.Fatalf("expected ErrUnsupportedAlgorithm for alg=none, got %v", err)
		}
	})

	t.Run("expired_and_future_nbf_rejected", func(t *testing.T) {
		t.Parallel()
		expired := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "ec-kid-1"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"exp": now.Add(-time.Minute).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), expired); !errors.Is(err, ErrTokenExpired) {
			t.Fatalf("expected ErrTokenExpired, got %v", err)
		}

		futureNbf := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "ec-kid-1"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "dante-api",
				"nbf": now.Add(time.Minute).Unix(),
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), futureNbf); !errors.Is(err, ErrTokenNotYetValid) {
			t.Fatalf("expected ErrTokenNotYetValid, got %v", err)
		}
	})

	t.Run("malformed_nbf_always_rejected", func(t *testing.T) {
		t.Parallel()
		badNbfValues := []any{
			"not-a-timestamp",
			nil,
			true,
			map[string]any{"ts": 1},
			[]any{12345},
			-100,
		}
		for _, badVal := range badNbfValues {
			tok := signES256JWT(t, ecPriv,
				map[string]any{"alg": "ES256", "kid": "ec-kid-1"},
				map[string]any{
					"sub": "user-1",
					"iss": "https://creators.usedante.app",
					"aud": "dante-api",
					"nbf": badVal,
					"exp": now.Add(time.Hour).Unix(),
				},
			)
			if _, err := verifier.VerifyToken(context.Background(), tok); !errors.Is(err, ErrMalformedClaims) {
				t.Fatalf("nbf=%#v: expected ErrMalformedClaims, got %v", badVal, err)
			}
		}
	})

	t.Run("invalid_iss_and_aud_rejected", func(t *testing.T) {
		t.Parallel()
		badIss := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "ec-kid-1"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://evil.example.com",
				"aud": "dante-api",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), badIss); !errors.Is(err, ErrInvalidIssuer) {
			t.Fatalf("expected ErrInvalidIssuer, got %v", err)
		}

		badAud := signES256JWT(t, ecPriv,
			map[string]any{"alg": "ES256", "kid": "ec-kid-1"},
			map[string]any{
				"sub": "user-1",
				"iss": "https://creators.usedante.app",
				"aud": "other-service",
				"exp": now.Add(time.Hour).Unix(),
			},
		)
		if _, err := verifier.VerifyToken(context.Background(), badAud); !errors.Is(err, ErrInvalidAudience) {
			t.Fatalf("expected ErrInvalidAudience, got %v", err)
		}
	})
}

func TestJWKSVerifierRemoteSingleFlightAndKeyRotation(t *testing.T) {
	t.Parallel()

	nowMu := sync.Mutex{}
	currentTime := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	nowFn := func() time.Time {
		nowMu.Lock()
		defer nowMu.Unlock()
		return currentTime
	}

	priv1, jwk1 := generateES256Key(t, "kid-v1")
	priv2, jwk2 := generateEd25519Key(t, "kid-v2")

	var keysMu sync.RWMutex
	activeKeys := []JWK{jwk1}
	var fetchCount atomic.Int32

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		fetchCount.Add(1)
		// Slight delay to make concurrent callers genuinely coalesce on single-flight.
		time.Sleep(25 * time.Millisecond)
		keysMu.RLock()
		doc := JWKS{Keys: append([]JWK(nil), activeKeys...)}
		keysMu.RUnlock()
		w.Header().Set("Content-Type", "application/json")
		_ = json.NewEncoder(w).Encode(doc)
	}))
	defer srv.Close()

	verifier, err := NewJWKSVerifier(JWKSConfig{
		JWKSURL:            srv.URL + "/api/auth/jwks",
		Issuer:             "https://creators.usedante.app",
		Audience:           "dante-api",
		HTTPClient:         srv.Client(),
		CacheTTL:           5 * time.Minute,
		MinRefreshInterval: 5 * time.Second,
		Now:                nowFn,
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	tok1 := signES256JWT(t, priv1,
		map[string]any{"alg": "ES256", "kid": "kid-v1"},
		map[string]any{
			"sub": "user-concurrent",
			"iss": "https://creators.usedante.app",
			"aud": "dante-api",
			"exp": currentTime.Add(time.Hour).Unix(),
		},
	)

	// Launch 25 concurrent verifications against a cold cache: must coalesce into 1 remote fetch.
	const workers = 25
	var wg sync.WaitGroup
	errCh := make(chan error, workers)
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			p, verifyErr := verifier.VerifyToken(context.Background(), tok1)
			if verifyErr != nil {
				errCh <- verifyErr
				return
			}
			if p.UserID != "user-concurrent" {
				errCh <- errors.New("unexpected user id")
			}
		}()
	}
	wg.Wait()
	close(errCh)
	for err := range errCh {
		t.Fatalf("concurrent verify failed: %v", err)
	}
	if got := fetchCount.Load(); got != 1 {
		t.Fatalf("expected 1 single-flight JWKS fetch, got %d", got)
	}

	// Rotate keys on server to kid-v2 (Ed25519) and advance clock past MinRefreshInterval.
	keysMu.Lock()
	activeKeys = []JWK{jwk1, jwk2}
	keysMu.Unlock()

	nowMu.Lock()
	currentTime = currentTime.Add(10 * time.Second)
	nowMu.Unlock()

	tok2 := signEdDSAJWT(t, priv2,
		map[string]any{"alg": "EdDSA", "kid": "kid-v2"},
		map[string]any{
			"sub": "user-rotated",
			"iss": "https://creators.usedante.app",
			"aud": "dante-api",
			"exp": currentTime.Add(time.Hour).Unix(),
		},
	)

	p2, err := verifier.VerifyToken(context.Background(), tok2)
	if err != nil {
		t.Fatalf("rotated kid-v2 verify failed: %v", err)
	}
	if p2.UserID != "user-rotated" {
		t.Fatalf("unexpected rotated user id: %q", p2.UserID)
	}
	if got := fetchCount.Load(); got != 2 {
		t.Fatalf("expected 2 JWKS fetches after rotation, got %d", got)
	}
}

func TestRequireAuthAndRequireRoleMiddleware(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	priv, jwk := generateEd25519Key(t, "mw-kid")
	verifier, err := NewJWKSVerifier(JWKSConfig{
		Now:        func() time.Time { return now },
		StaticKeys: []JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	makeToken := func(role string) string {
		return signEdDSAJWT(t, priv,
			map[string]any{"alg": "EdDSA", "kid": "mw-kid"},
			map[string]any{
				"sub":  "user-mw",
				"role": role,
				"exp":  now.Add(time.Hour).Unix(),
			},
		)
	}

	okHandler := http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		p, ok := PrincipalFromContext(r.Context())
		if !ok || p.UserID != "user-mw" {
			t.Errorf("principal missing from context")
			w.WriteHeader(http.StatusInternalServerError)
			return
		}
		w.WriteHeader(http.StatusOK)
	})

	// Missing Authorization header -> 401.
	protected := RequireAuth(verifier)(RequireRole(RoleEditor)(okHandler))
	rec := httptest.NewRecorder()
	protected.ServeHTTP(rec, httptest.NewRequest(http.MethodGet, "/v1/test", nil))
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("missing auth status = %d, want 401", rec.Code)
	}

	// Verify strict hierarchy owner(4) > admin(3) > creator(2) > editor(1).
	roles := []Role{RoleEditor, RoleCreator, RoleAdmin, RoleOwner}
	for _, callerRole := range roles {
		for _, minRole := range roles {
			handler := RequireAuth(verifier)(RequireRole(minRole)(okHandler))
			req := httptest.NewRequest(http.MethodGet, "/v1/test", nil)
			req.Header.Set("Authorization", "Bearer "+makeToken(string(callerRole)))
			rr := httptest.NewRecorder()
			handler.ServeHTTP(rr, req)

			wantCode := http.StatusForbidden
			if callerRole.Rank() >= minRole.Rank() {
				wantCode = http.StatusOK
			}
			if rr.Code != wantCode {
				t.Fatalf("caller=%s min=%s: status=%d, want %d", callerRole, minRole, rr.Code, wantCode)
			}
		}
	}
}

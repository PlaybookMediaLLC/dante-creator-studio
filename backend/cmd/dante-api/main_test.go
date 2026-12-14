// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package main

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
)

func TestParseRedisOptions(t *testing.T) {
	// 1. Bare host:port
	bare, err := parseRedisOptions("redis:6379")
	if err != nil {
		t.Fatalf("parse bare host:port: %v", err)
	}
	if bare.Addr != "redis:6379" || bare.TLSConfig != nil {
		t.Fatalf("unexpected bare redis opts: %+v", bare)
	}

	// 2. redis:// URL with password and DB
	plain, err := parseRedisOptions("redis://:secret@redis.internal:6380/2")
	if err != nil {
		t.Fatalf("parse redis:// URL: %v", err)
	}
	if plain.Addr != "redis.internal:6380" || plain.Password != "secret" || plain.DB != 2 || plain.TLSConfig != nil {
		t.Fatalf("unexpected redis:// opts: %+v", plain)
	}

	// 3. rediss:// URL enforces TLS 1.2+
	secure, err := parseRedisOptions("rediss://default:pass123@upstash.example.com:6379/0")
	if err != nil {
		t.Fatalf("parse rediss:// URL: %v", err)
	}
	if secure.Addr != "upstash.example.com:6379" || secure.Password != "pass123" ||
		secure.TLSConfig == nil || secure.TLSConfig.MinVersion < tls.VersionTLS12 {
		t.Fatalf("expected rediss:// TLS 1.2+ config, got %+v", secure)
	}
}

func TestDeriveAppOrigin(t *testing.T) {
	if got := deriveAppOrigin("https://creators.usedante.app/app/billing?x=1"); got != "https://creators.usedante.app" {
		t.Fatalf("unexpected derived origin: %q", got)
	}
	if got := deriveAppOrigin("http://127.0.0.1:9899/auth"); got != billing.DefaultBillingAppOrigin {
		t.Fatalf("expected non-HTTPS loopback to fall back to default HTTPS origin, got %q", got)
	}
	if got := deriveAppOrigin(""); got != billing.DefaultBillingAppOrigin {
		t.Fatalf("expected empty return URL to fall back to default HTTPS origin, got %q", got)
	}
}

func TestValidateStartupConfigFailClosed(t *testing.T) {
	// Cloudflare IP trust without trusted proxy CIDRs must fail closed.
	if err := validateStartupConfig(startupValidationConfig{
		TrustCloudflareIP: true,
		TrustedProxyCIDRs: nil,
	}); err == nil {
		t.Fatal("expected error when --trust-cloudflare-ip=true with empty --trusted-proxy-cidrs")
	}

	// --migrate-only fails closed without --database-url and passes with only --database-url.
	if err := validateStartupConfig(startupValidationConfig{
		MigrateOnly: true,
	}); err == nil {
		t.Fatal("expected error when --migrate-only=true without --database-url")
	}
	if err := validateStartupConfig(startupValidationConfig{
		MigrateOnly: true,
		DatabaseURL: "postgres://user:pass@pg:5432/db",
	}); err != nil {
		t.Fatalf("expected --migrate-only=true with --database-url to pass, got %v", err)
	}

	// --require-prod-stores fails closed when required stores/secrets are missing.
	if err := validateStartupConfig(startupValidationConfig{
		RequireProdStores: true,
		UseEnt:            true,
		DatabaseURL:       "postgres://user:pass@pg:5432/db",
	}); err == nil {
		t.Fatal("expected error when --require-prod-stores=true with missing redis/webhook/service/metrics secrets")
	}

	// --require-prod-stores fails closed when AuthServiceSecret is missing.
	if err := validateStartupConfig(startupValidationConfig{
		RequireProdStores: true,
		UseEnt:            true,
		DatabaseURL:       "postgres://user:pass@pg:5432/db",
		RedisAddr:         "rediss://redis:6379",
		AuthWebhookSecret: "whsec-prod-secret",
		MetricsToken:      "metrics-prod-token",
	}); err == nil {
		t.Fatal("expected error when --require-prod-stores=true with missing DANTE_AUTH_SERVICE_SECRET")
	}

	// --require-prod-stores fails closed when --use-ent=false.
	if err := validateStartupConfig(startupValidationConfig{
		RequireProdStores: true,
		UseEnt:            false,
		DatabaseURL:       "postgres://user:pass@pg:5432/db",
		RedisAddr:         "rediss://redis:6379",
		AuthWebhookSecret: "whsec-prod-secret",
		AuthServiceSecret: "svc-prod-secret",
		MetricsToken:      "metrics-prod-token",
	}); err == nil {
		t.Fatal("expected error when --require-prod-stores=true with --use-ent=false")
	}

	// Full prod config passes cleanly.
	if err := validateStartupConfig(startupValidationConfig{
		RequireProdStores: true,
		UseEnt:            true,
		DatabaseURL:       "postgres://user:pass@pg:5432/db",
		RedisAddr:         "rediss://redis:6379",
		AuthWebhookSecret: "whsec-prod-secret",
		AuthServiceSecret: "svc-prod-secret",
		MetricsToken:      "metrics-prod-token",
		TrustCloudflareIP: true,
		TrustedProxyCIDRs: []string{"10.244.0.0/16"},
	}); err != nil {
		t.Fatalf("expected valid prod config to pass, got %v", err)
	}
}

func TestOrgSyncHandlerMemberRoleUpdatedAndRemovedEndToEnd(t *testing.T) {
	t.Parallel()

	now := time.Date(2026, 8, 1, 12, 0, 0, 0, time.UTC)
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("GenerateKey: %v", err)
	}
	xb := make([]byte, 32)
	yb := make([]byte, 32)
	priv.X.FillBytes(xb)
	priv.Y.FillBytes(yb)
	jwk := auth.JWK{
		Kty: "EC",
		Crv: "P-256",
		Alg: "ES256",
		Use: "sig",
		Kid: "kid-sync-1",
		X:   base64.RawURLEncoding.EncodeToString(xb),
		Y:   base64.RawURLEncoding.EncodeToString(yb),
	}
	signJWT := func(claims map[string]any) string {
		hdr, _ := json.Marshal(map[string]string{"alg": "ES256", "typ": "JWT", "kid": "kid-sync-1"})
		body, _ := json.Marshal(claims)
		input := base64.RawURLEncoding.EncodeToString(hdr) + "." + base64.RawURLEncoding.EncodeToString(body)
		sum := sha256.Sum256([]byte(input))
		r, s, signErr := ecdsa.Sign(rand.Reader, priv, sum[:])
		if signErr != nil {
			t.Fatalf("ecdsa.Sign: %v", signErr)
		}
		sig := make([]byte, 64)
		r.FillBytes(sig[:32])
		s.FillBytes(sig[32:])
		return input + "." + base64.RawURLEncoding.EncodeToString(sig)
	}

	jwks, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		Now:        func() time.Time { return now },
		StaticKeys: []auth.JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	orgSvc := org.NewService(org.NewMemoryStore())
	revStore := auth.NewMemoryRevocationStoreWithClock(func() time.Time { return now })
	comp := auth.NewCompositeAuthenticator(auth.CompositeAuthenticatorConfig{
		JWKS:       jwks,
		Revocation: revStore,
		LivePolicyResolver: func(ctx context.Context, p auth.Principal) (auth.PolicySnapshot, error) {
			m, active, err := orgSvc.ResolveLivePolicy(ctx, p.OrgID, p.UserID)
			if err != nil {
				return auth.PolicySnapshot{}, err
			}
			if !active {
				return auth.PolicySnapshot{ActiveMember: false}, nil
			}
			return auth.PolicySnapshot{
				OrgID:              m.Organization.ID,
				DefaultWorkspaceID: m.DefaultWorkspaceID,
				Role:               m.Role,
				PlanTier:           m.Organization.PlanTier,
				ActiveMember:       true,
			}, nil
		},
	})

	const whSecret = "whsec_round2_member_sync_secret"
	wh := auth.NewLifecycleWebhookHandler(auth.LifecycleWebhookConfig{
		WebhookSecret:  whSecret,
		Revocation:     revStore,
		OrgSyncHandler: buildOrgSyncHandler(orgSvc),
		Now:            func() time.Time { return now },
	})

	postEvent := func(ev auth.LifecycleEvent) int {
		raw, _ := json.Marshal(ev)
		req := httptest.NewRequest(http.MethodPost, "/v1/internal/auth/events", bytes.NewReader(raw))
		req.Header.Set(auth.AuthWebhookSignatureHeader, auth.SignLifecycleWebhook(whSecret, now.Unix(), raw))
		rec := httptest.NewRecorder()
		wh.ServeHTTP(rec, req)
		return rec.Code
	}

	// 1. Provision org with owner-1.
	if code := postEvent(auth.LifecycleEvent{
		EventID:     "ev-org-1",
		Type:        "organization.created",
		OrgID:       "org-sync-1",
		OrgSlug:     "sync-studio",
		OrgName:     "Sync Studio",
		UserID:      "user-owner-1",
		Email:       "owner@sync.test",
		DisplayName: "Owner One",
	}); code != http.StatusOK {
		t.Fatalf("organization.created status = %d, want 200", code)
	}

	// 2. Demote owner-1 -> editor via member.role_updated webhook.
	if code := postEvent(auth.LifecycleEvent{
		EventID: "ev-demote-1",
		Type:    "member.role_updated",
		OrgID:   "org-sync-1",
		UserID:  "user-owner-1",
		Role:    "editor",
	}); code != http.StatusOK {
		t.Fatalf("member.role_updated status = %d, want 200", code)
	}

	// Pre-cutoff JWT is revoked.
	oldJWT := signJWT(map[string]any{
		"sub":    "user-owner-1",
		"org_id": "org-sync-1",
		"role":   "owner",
		"iat":    now.Add(-time.Minute).Unix(),
		"iss":    "https://creators.usedante.app",
		"aud":    "dante-api",
		"exp":    now.Add(time.Hour).Unix(),
	})
	if _, err := comp.VerifyToken(context.Background(), oldJWT); !errors.Is(err, auth.ErrTokenRevoked) {
		t.Fatalf("expected ErrTokenRevoked for pre-cutoff JWT, got %v", err)
	}

	// Freshly minted JWT (iat > cutoff) with stale "owner" claim MUST resolve to demoted "editor".
	freshJWT := signJWT(map[string]any{
		"sub":    "user-owner-1",
		"org_id": "org-sync-1",
		"role":   "owner",
		"iat":    now.Add(5 * time.Second).Unix(),
		"iss":    "https://creators.usedante.app",
		"aud":    "dante-api",
		"exp":    now.Add(time.Hour).Unix(),
	})
	pDemoted, err := comp.VerifyToken(context.Background(), freshJWT)
	if err != nil {
		t.Fatalf("VerifyToken fresh JWT after demotion: %v", err)
	}
	if pDemoted.Role != auth.RoleEditor {
		t.Fatalf("expected demoted role=editor, got %q (stale owner leak!)", pDemoted.Role)
	}

	// 3. Remove user-owner-1 via member.removed webhook -> fresh JWT gets ErrMembershipRevoked (403).
	if code := postEvent(auth.LifecycleEvent{
		EventID: "ev-remove-1",
		Type:    "member.removed",
		OrgID:   "org-sync-1",
		UserID:  "user-owner-1",
	}); code != http.StatusOK {
		t.Fatalf("member.removed status = %d, want 200", code)
	}
	if _, err := comp.VerifyToken(context.Background(), freshJWT); !errors.Is(err, auth.ErrMembershipRevoked) {
		t.Fatalf("expected ErrMembershipRevoked for fresh JWT after member.removed, got %v", err)
	}

	// 4. Repeat member.removed with a new event ID is idempotent (200 OK).
	if code := postEvent(auth.LifecycleEvent{
		EventID: "ev-remove-2",
		Type:    "member.removed",
		OrgID:   "org-sync-1",
		UserID:  "user-owner-1",
	}); code != http.StatusOK {
		t.Fatalf("idempotent repeat member.removed status = %d, want 200", code)
	}
}

// Copyright 2026 Playbook Interactive Media LLC (Dante for Creators).
// SPDX-License-Identifier: Apache-2.0

package grpc

import (
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net"
	"runtime"
	"strings"
	"testing"
	"time"

	"github.com/prometheus/client_golang/prometheus"
	dto "github.com/prometheus/client_model/go"
	"go.uber.org/zap"
	"go.uber.org/zap/zaptest"
	"google.golang.org/grpc"
	"google.golang.org/grpc/codes"
	"google.golang.org/grpc/credentials/insecure"
	healthpb "google.golang.org/grpc/health/grpc_health_v1"
	"google.golang.org/grpc/metadata"
	"google.golang.org/grpc/peer"
	"google.golang.org/grpc/status"
	"google.golang.org/protobuf/types/known/structpb"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/version"
)

func generateTestES256Key(t *testing.T, kid string) (*ecdsa.PrivateKey, auth.JWK) {
	t.Helper()
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("generate P-256 key: %v", err)
	}
	xb := make([]byte, 32)
	yb := make([]byte, 32)
	priv.X.FillBytes(xb)
	priv.Y.FillBytes(yb)
	return priv, auth.JWK{
		Kty: "EC",
		Crv: "P-256",
		Alg: "ES256",
		Use: "sig",
		Kid: kid,
		X:   base64.RawURLEncoding.EncodeToString(xb),
		Y:   base64.RawURLEncoding.EncodeToString(yb),
	}
}

func signTestES256JWT(t *testing.T, priv *ecdsa.PrivateKey, kid string, claims map[string]any) string {
	t.Helper()
	hdrBytes, err := json.Marshal(map[string]string{
		"alg": "ES256",
		"typ": "JWT",
		"kid": kid,
	})
	if err != nil {
		t.Fatalf("marshal jwt header: %v", err)
	}
	claimsBytes, err := json.Marshal(claims)
	if err != nil {
		t.Fatalf("marshal jwt claims: %v", err)
	}
	signingInput := base64.RawURLEncoding.EncodeToString(hdrBytes) + "." + base64.RawURLEncoding.EncodeToString(claimsBytes)
	digest := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, priv, digest[:])
	if err != nil {
		t.Fatalf("sign es256 jwt: %v", err)
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func startTestServer(t *testing.T, cfg Config) (*Server, *grpc.ClientConn, *prometheus.Registry) {
	t.Helper()
	reg := prometheus.NewRegistry()
	if cfg.MetricsRegistry == nil {
		cfg.MetricsRegistry = reg
	}
	cfg.Host = "127.0.0.1"
	cfg.Port = "0"

	srv := NewServer(cfg, zaptest.NewLogger(t))
	if err := srv.ListenAndServe(); err != nil {
		t.Fatalf("ListenAndServe: %v", err)
	}

	conn, err := grpc.NewClient(srv.Addr(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		_ = srv.Shutdown(context.Background())
		t.Fatalf("grpc.NewClient: %v", err)
	}

	t.Cleanup(func() {
		_ = conn.Close()
		ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
		defer cancel()
		if err := srv.Shutdown(ctx); err != nil {
			t.Errorf("Shutdown: %v", err)
		}
	})

	return srv, conn, reg
}

func TestHealthCheckAndSetServing(t *testing.T) {
	t.Parallel()

	srv, conn, _ := startTestServer(t, Config{PodID: "pod-health-1"})
	healthClient := healthpb.NewHealthClient(conn)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	resp, err := healthClient.Check(ctx, &healthpb.HealthCheckRequest{Service: ""})
	if err != nil {
		t.Fatalf("Health.Check(\"\"): %v", err)
	}
	if resp.GetStatus() != healthpb.HealthCheckResponse_SERVING {
		t.Fatalf("expected SERVING, got %v", resp.GetStatus())
	}

	svcResp, err := healthClient.Check(ctx, &healthpb.HealthCheckRequest{Service: StudioServiceName})
	if err != nil {
		t.Fatalf("Health.Check(StudioService): %v", err)
	}
	if svcResp.GetStatus() != healthpb.HealthCheckResponse_SERVING {
		t.Fatalf("expected SERVING for StudioService, got %v", svcResp.GetStatus())
	}

	srv.SetServing(false)

	notServing, err := healthClient.Check(ctx, &healthpb.HealthCheckRequest{Service: ""})
	if err != nil {
		t.Fatalf("Health.Check after SetServing(false): %v", err)
	}
	if notServing.GetStatus() != healthpb.HealthCheckResponse_NOT_SERVING {
		t.Fatalf("expected NOT_SERVING, got %v", notServing.GetStatus())
	}
}

func TestVersionAndInfoUnauthenticatedSafeMetadata(t *testing.T) {
	t.Setenv("DANTE_SECRET_SHOULD_NOT_LEAK", "sk_"+"live_supersecret1234567890")

	entMws := []string{"secret_firewall", "audit_logger", "tenant_scope"}
	_, conn, _ := startTestServer(t, Config{
		PodID:          "dante-pod-42",
		EntMiddlewares: entMws,
	})
	client := NewStudioClient(conn)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Verify x-request-id propagation and auto-generation.
	var hdr metadata.MD
	reqCtx := metadata.AppendToOutgoingContext(ctx, "x-request-id", "req-custom-123")
	ver, err := client.Version(reqCtx, grpc.Header(&hdr))
	if err != nil {
		t.Fatalf("Version: %v", err)
	}
	if ver.Version != version.VERSION || ver.Revision != version.REVISION {
		t.Fatalf("unexpected version payload: %+v", ver)
	}
	if ver.PodID != "dante-pod-42" {
		t.Fatalf("expected pod_id dante-pod-42, got %q", ver.PodID)
	}
	if len(ver.EntMiddlewares) != len(entMws) || ver.EntMiddlewares[0] != "secret_firewall" {
		t.Fatalf("unexpected ent_middlewares: %v", ver.EntMiddlewares)
	}
	if got := hdr.Get("x-request-id"); len(got) != 1 || got[0] != "req-custom-123" {
		t.Fatalf("expected echoed x-request-id header, got %v", got)
	}

	var infoHdr metadata.MD
	info, err := client.Info(ctx, grpc.Header(&infoHdr))
	if err != nil {
		t.Fatalf("Info: %v", err)
	}
	if info.PodID != "dante-pod-42" || info.NumCPU != runtime.NumCPU() || info.GoVersion != runtime.Version() {
		t.Fatalf("unexpected info payload: %+v", info)
	}
	if got := infoHdr.Get("x-request-id"); len(got) != 1 || got[0] == "" {
		t.Fatalf("expected generated x-request-id header, got %v", got)
	}
	rawInfo, err := json.Marshal(info)
	if err != nil {
		t.Fatalf("marshal info: %v", err)
	}
	if strings.Contains(string(rawInfo), "DANTE_SECRET_SHOULD_NOT_LEAK") || strings.Contains(string(rawInfo), "sk_live_") {
		t.Fatalf("Info response leaked environment secrets: %s", string(rawInfo))
	}

	// Verify explicit JSON codec subtype also works cleanly.
	verJSON, err := client.Version(ctx, grpc.CallContentSubtype(JSONCodecName))
	if err != nil {
		t.Fatalf("Version with json codec: %v", err)
	}
	if verJSON.PodID != "dante-pod-42" {
		t.Fatalf("unexpected json-codec version response: %+v", verJSON)
	}
}

func TestCheckOrgPolicyAuthAndLiveNDA(t *testing.T) {
	t.Parallel()

	priv, jwk := generateTestES256Key(t, "kid-org-1")
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		StaticKeys: []auth.JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	orgSvc := org.NewService(org.NewMemoryStore())
	owner := auth.Principal{UserID: "user-owner-1", Email: "owner@studio.test", Role: auth.RoleOwner}
	created, err := orgSvc.CreateOrg(context.Background(), owner, org.CreateOrgRequest{
		Name: "Apex Studio",
		Slug: "apex-studio",
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	if _, err := orgSvc.ApplyBillingPlan(context.Background(), created.Organization.ID, "enterprise", 50); err != nil {
		t.Fatalf("ApplyBillingPlan: %v", err)
	}
	ndaTrue := true
	aiFalse := false
	ssoTrue := true
	mfaTrue := true
	if _, err := orgSvc.UpdateSecurityPolicy(context.Background(), owner, created.Organization.ID, org.UpdateSecurityPolicyRequest{
		EnforceLocalOnlyMedia: &ndaTrue,
		AllowHostedAI:         &aiFalse,
		SSOEnforced:           &ssoTrue,
		RequireMFA:            &mfaTrue,
	}, "iphash"); err != nil {
		t.Fatalf("UpdateSecurityPolicy: %v", err)
	}

	_, conn, _ := startTestServer(t, Config{
		PodID:      "pod-org-1",
		Verifier:   verifier,
		OrgService: orgSvc,
	})
	client := NewStudioClient(conn)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Unauthenticated request must fail closed with Unauthenticated.
	if _, err := client.CheckOrgPolicy(ctx, CheckOrgPolicyRequest{OrgID: created.Organization.ID}); status.Code(err) != codes.Unauthenticated {
		t.Fatalf("expected Unauthenticated without token, got %v", err)
	}

	// Invalid bearer token must fail closed with Unauthenticated.
	badCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer not-a-jwt")
	if _, err := client.CheckOrgPolicy(badCtx, CheckOrgPolicyRequest{OrgID: created.Organization.ID}); status.Code(err) != codes.Unauthenticated {
		t.Fatalf("expected Unauthenticated with bad token, got %v", err)
	}

	// Without MFA/SSO, target org with RequireMFA+SSOEnforced MUST fail closed even if JWT omits org_id.
	noMFAToken := signTestES256JWT(t, priv, "kid-org-1", map[string]any{
		"iss":         "https://creators.usedante.app",
		"aud":         "dante-api",
		"sub":         owner.UserID,
		"email":       owner.Email,
		"auth_method": "email",
		"exp":         time.Now().Add(time.Hour).Unix(),
	})
	noMFACtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+noMFAToken)
	if _, err := client.CheckOrgPolicy(noMFACtx, CheckOrgPolicyRequest{OrgID: created.Organization.ID}); status.Code(err) != codes.PermissionDenied || !strings.Contains(err.Error(), "mfa_required") {
		t.Fatalf("expected PermissionDenied mfa_required when JWT lacks MFA (even without org_id), got %v", err)
	}

	mfaNoSSOToken := signTestES256JWT(t, priv, "kid-org-1", map[string]any{
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"sub":          owner.UserID,
		"email":        owner.Email,
		"mfa_verified": true,
		"auth_method":  "email",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	mfaNoSSOCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+mfaNoSSOToken)
	if _, err := client.CheckOrgPolicy(mfaNoSSOCtx, CheckOrgPolicyRequest{OrgID: created.Organization.ID}); status.Code(err) != codes.PermissionDenied || !strings.Contains(err.Error(), "sso_required") {
		t.Fatalf("expected PermissionDenied sso_required when JWT lacks SSO (even without org_id), got %v", err)
	}

	// Valid ES256 JWT with MFA + SSO returns live NDA/AI policy from org.Service.
	token := signTestES256JWT(t, priv, "kid-org-1", map[string]any{
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"sub":          owner.UserID,
		"email":        owner.Email,
		"org_id":       created.Organization.ID,
		"workspace_id": created.DefaultWorkspaceID,
		"role":         "owner",
		"plan_tier":    "free", // stale JWT claim; live org.Service must win
		"mfa_verified": true,
		"auth_method":  "sso",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	authedCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+token)

	policy, err := client.CheckOrgPolicy(authedCtx, CheckOrgPolicyRequest{})
	if err != nil {
		t.Fatalf("CheckOrgPolicy authenticated: %v", err)
	}
	if policy.OrgID != created.Organization.ID {
		t.Fatalf("expected org_id %q, got %q", created.Organization.ID, policy.OrgID)
	}
	if policy.PlanTier != "enterprise" {
		t.Fatalf("expected live plan_tier enterprise, got %q", policy.PlanTier)
	}
	if !policy.EnforceLocalOnlyMedia {
		t.Fatalf("expected enforce_local_only_media=true")
	}
	if policy.AllowHostedAI {
		t.Fatalf("expected allow_hosted_ai=false")
	}
	if !policy.SSOEnforced {
		t.Fatalf("expected sso_enforced=true")
	}
	if !policy.RequireMFA {
		t.Fatalf("expected require_mfa=true")
	}

	// Cross-tenant probe must fail with PermissionDenied.
	if _, err := client.CheckOrgPolicy(authedCtx, CheckOrgPolicyRequest{OrgID: "org-other-tenant"}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("expected PermissionDenied for foreign org, got %v", err)
	}
}

func TestGetQuotaStatusCreatorPro(t *testing.T) {
	t.Parallel()

	priv, jwk := generateTestES256Key(t, "kid-quota-1")
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		StaticKeys: []auth.JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	quotaStore := aiproxy.NewMemoryQuotaStore()
	period := aiproxy.CurrentBillingPeriod(time.Now().UTC())
	const orgID = "org-creator-pro-1"

	// Record 2 committed generate units and 1 pending image unit.
	for _, key := range []string{"idem-gen-0001", "idem-gen-0002"} {
		res, err := quotaStore.ReserveUnit(context.Background(), aiproxy.UsageLedgerEntry{
			OrgID:          orgID,
			Kind:           aiproxy.KindGenerate,
			IdempotencyKey: key,
			BillingPeriod:  period,
		}, 300)
		if err != nil || res.Status != aiproxy.ReservationReserved {
			t.Fatalf("ReserveUnit generate: %v (%v)", res.Status, err)
		}
		if err := quotaStore.SettleReservation(context.Background(), orgID, aiproxy.KindGenerate, key, aiproxy.SettleOutcome{
			State:        aiproxy.StateCommitted,
			UnitsCharged: 1,
			HTTPStatus:   200,
		}); err != nil {
			t.Fatalf("SettleReservation: %v", err)
		}
	}
	if _, err := quotaStore.ReserveUnit(context.Background(), aiproxy.UsageLedgerEntry{
		OrgID:          orgID,
		Kind:           aiproxy.KindImage,
		IdempotencyKey: "idem-img-0001",
		BillingPeriod:  period,
	}, 40); err != nil {
		t.Fatalf("ReserveUnit image: %v", err)
	}

	_, conn, _ := startTestServer(t, Config{
		PodID:      "pod-quota-1",
		Verifier:   verifier,
		QuotaStore: quotaStore,
	})
	client := NewStudioClient(conn)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if _, err := client.GetQuotaStatus(ctx, GetQuotaStatusRequest{}); status.Code(err) != codes.Unauthenticated {
		t.Fatalf("expected Unauthenticated, got %v", err)
	}

	token := signTestES256JWT(t, priv, "kid-quota-1", map[string]any{
		"iss":             "https://creators.usedante.app",
		"aud":             "dante-api",
		"sub":             "user-creator-1",
		"org_id":          orgID,
		"role":            "creator",
		"plan_tier":       "creator_pro",
		"allow_hosted_ai": true,
		"exp":             time.Now().Add(time.Hour).Unix(),
	})
	authedCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+token)

	quota, err := client.GetQuotaStatus(authedCtx, GetQuotaStatusRequest{})
	if err != nil {
		t.Fatalf("GetQuotaStatus: %v", err)
	}
	if quota.OrgID != orgID || quota.PlanTier != "creator_pro" || !quota.AllowHostedAI {
		t.Fatalf("unexpected quota identity/tier: %+v", quota)
	}
	if quota.GenerateLimit != 300 || quota.ImageLimit != 40 {
		t.Fatalf("expected creator_pro limits 300/40, got %d/%d", quota.GenerateLimit, quota.ImageLimit)
	}
	if quota.GenerateUsed != 2 || quota.ImageUsed != 1 {
		t.Fatalf("expected active usage 2/1, got %d/%d", quota.GenerateUsed, quota.ImageUsed)
	}
	if quota.GenerateRemaining != 298 || quota.ImageRemaining != 39 {
		t.Fatalf("expected remaining 298/39, got %d/%d", quota.GenerateRemaining, quota.ImageRemaining)
	}
}

func TestVerifyApprovalLockSHA256States(t *testing.T) {
	t.Parallel()

	reviewStore := reviews.NewMemoryStore()
	rev := reviews.ScriptRevision{
		ScriptID:   "script-001",
		Title:      "Launch Keynote",
		Body:       "Hello creators, welcome to Dante.",
		Paragraphs: []string{"Hello creators, welcome to Dante."},
		Version:    1,
	}
	revHash, err := reviews.ComputeRevisionHash(rev)
	if err != nil {
		t.Fatalf("ComputeRevisionHash: %v", err)
	}

	const rawToken = "cap_token_do_not_log_1234567890abcdef"
	tokenHash := reviews.HashToken(rawToken)
	now := time.Now().UTC()

	if err := reviewStore.Create(context.Background(), &reviews.Review{
		ID:                   "rev-001",
		WorkspaceID:          "ws-001",
		CreatorID:            "user-001",
		CreatorName:          "Jane Creator",
		TokenHash:            tokenHash,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      rev,
		CreatedAt:            now,
		ExpiresAt:            now.Add(24 * time.Hour),
	}); err != nil {
		t.Fatalf("reviewStore.Create: %v", err)
	}

	_, conn, _ := startTestServer(t, Config{
		PodID:       "pod-review-1",
		ReviewStore: reviewStore,
	})
	client := NewStudioClient(conn)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// Empty token rejected.
	if _, err := client.VerifyApprovalLock(ctx, VerifyApprovalLockRequest{}); status.Code(err) != codes.InvalidArgument {
		t.Fatalf("expected InvalidArgument for empty token, got %v", err)
	}

	// Unknown token returns NotFound.
	if _, err := client.VerifyApprovalLock(ctx, VerifyApprovalLockRequest{Token: "unknown-token"}); status.Code(err) != codes.NotFound {
		t.Fatalf("expected NotFound for unknown token, got %v", err)
	}

	// Unlocked state before client sign-off.
	unlocked, err := client.VerifyApprovalLock(ctx, VerifyApprovalLockRequest{Token: rawToken})
	if err != nil {
		t.Fatalf("VerifyApprovalLock unlocked: %v", err)
	}
	if unlocked.Locked || unlocked.Expired || unlocked.Revoked || unlocked.ScriptSHA256 != revHash {
		t.Fatalf("unexpected unlocked response: %+v", unlocked)
	}

	// Apply cryptographic approval lock and verify locked state.
	if _, err := reviewStore.ApproveLock(context.Background(), tokenHash, "Client Legal", "legal@client.test", revHash, now); err != nil {
		t.Fatalf("ApproveLock: %v", err)
	}
	locked, err := client.VerifyApprovalLock(ctx, VerifyApprovalLockRequest{Token: rawToken})
	if err != nil {
		t.Fatalf("VerifyApprovalLock locked: %v", err)
	}
	if !locked.Locked || locked.Expired || locked.Revoked {
		t.Fatalf("expected active locked state, got %+v", locked)
	}
	if locked.ScriptSHA256 != revHash || locked.ApprovedBy != "Client Legal" {
		t.Fatalf("unexpected locked metadata: %+v", locked)
	}

	// Revoke review link and confirm revoked flag surfaces cleanly with scrubbed metadata and Locked=false.
	if err := reviewStore.Revoke(context.Background(), tokenHash, "ws-001", now.Add(time.Minute)); err != nil {
		t.Fatalf("Revoke: %v", err)
	}
	revoked, err := client.VerifyApprovalLock(ctx, VerifyApprovalLockRequest{Token: rawToken})
	if err != nil {
		t.Fatalf("VerifyApprovalLock revoked: %v", err)
	}
	if !revoked.Revoked || revoked.Locked {
		t.Fatalf("expected revoked=true and locked=false, got %+v", revoked)
	}
	if revoked.ApprovedBy != "" || revoked.ScriptSHA256 != "" || revoked.CertificateID != "" {
		t.Fatalf("expected scrubbed metadata on revoked review, got %+v", revoked)
	}

	// Expired locked review must also return Locked=false and scrubbed metadata while reporting Expired=true.
	const expiredToken = "cap_token_expired_review_1234567890abcdef"
	expiredHash := reviews.HashToken(expiredToken)
	if err := reviewStore.Create(context.Background(), &reviews.Review{
		ID:                   "rev-expired-001",
		WorkspaceID:          "ws-001",
		CreatorID:            "user-001",
		CreatorName:          "Jane Creator",
		TokenHash:            expiredHash,
		ExpectedRevisionHash: revHash,
		CurrentRevision:      rev,
		CreatedAt:            now.Add(-48 * time.Hour),
		ExpiresAt:            now.Add(-1 * time.Hour),
	}); err != nil {
		t.Fatalf("reviewStore.Create expired: %v", err)
	}
	if _, err := reviewStore.ApproveLock(context.Background(), expiredHash, "Expired Approver", "expired@client.test", revHash, now.Add(-2*time.Hour)); err != nil {
		t.Fatalf("ApproveLock expired: %v", err)
	}
	expiredResp, err := client.VerifyApprovalLock(ctx, VerifyApprovalLockRequest{Token: expiredToken})
	if err != nil {
		t.Fatalf("VerifyApprovalLock expired: %v", err)
	}
	if !expiredResp.Expired || expiredResp.Revoked || expiredResp.Locked {
		t.Fatalf("expected expired=true, revoked=false, locked=false, got %+v", expiredResp)
	}
	if expiredResp.ApprovedBy != "" || expiredResp.ScriptSHA256 != "" || expiredResp.CertificateID != "" {
		t.Fatalf("expected scrubbed metadata on expired review, got %+v", expiredResp)
	}
}

type failingWorkspaceNDAOrgStore struct {
	org.Store
	wsErr error
}

func (f *failingWorkspaceNDAOrgStore) GetOrgByWorkspaceID(ctx context.Context, workspaceID string) (org.Organization, error) {
	if f.wsErr != nil {
		return org.Organization{}, f.wsErr
	}
	return f.Store.GetOrgByWorkspaceID(ctx, workspaceID)
}

func TestGetQuotaStatusRejectsRemovedExMember(t *testing.T) {
	t.Parallel()

	priv, jwk := generateTestES256Key(t, "kid-removed-1")
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		StaticKeys: []auth.JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	orgSvc := org.NewService(org.NewMemoryStore())
	owner := auth.Principal{UserID: "user-owner-rem", Email: "owner@rem.test", Role: auth.RoleOwner}
	created, err := orgSvc.CreateOrg(context.Background(), owner, org.CreateOrgRequest{
		Name: "Rem Studio",
		Slug: "rem-studio",
	}, "iphash")
	if err != nil {
		t.Fatalf("CreateOrg: %v", err)
	}
	if _, err := orgSvc.ApplyBillingPlan(context.Background(), created.Organization.ID, "studio", 10); err != nil {
		t.Fatalf("ApplyBillingPlan: %v", err)
	}
	const memberID = "user-ex-member-1"
	if _, err := orgSvc.UpsertMember(context.Background(), owner, created.Organization.ID, org.UpsertMemberRequest{
		UserID: memberID,
		Email:  "member@rem.test",
		Role:   auth.RoleCreator,
	}, "iphash"); err != nil {
		t.Fatalf("UpsertMember: %v", err)
	}

	_, conn, _ := startTestServer(t, Config{
		PodID:      "pod-removed-1",
		Verifier:   verifier,
		OrgService: orgSvc,
		QuotaStore: aiproxy.NewMemoryQuotaStore(),
	})
	client := NewStudioClient(conn)

	memberJWT := signTestES256JWT(t, priv, "kid-removed-1", map[string]any{
		"iss":             "https://creators.usedante.app",
		"aud":             "dante-api",
		"sub":             memberID,
		"email":           "member@rem.test",
		"org_id":          created.Organization.ID,
		"workspace_id":    created.DefaultWorkspaceID,
		"role":            "creator",
		"plan_tier":       "studio",
		"allow_hosted_ai": true,
		"exp":             time.Now().Add(time.Hour).Unix(),
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	authedCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+memberJWT)

	// Succeeds while still a member.
	if quota, err := client.GetQuotaStatus(authedCtx, GetQuotaStatusRequest{}); err != nil {
		t.Fatalf("GetQuotaStatus active member: %v", err)
	} else if quota.OrgID != created.Organization.ID || quota.PlanTier != "studio" {
		t.Fatalf("unexpected active member quota: %+v", quota)
	}

	// Remove member from org; same still-valid JWT MUST now be rejected with PermissionDenied
	// (never silently falling back to stale JWT claims).
	if err := orgSvc.RemoveMember(context.Background(), owner, created.Organization.ID, memberID, "iphash"); err != nil {
		t.Fatalf("RemoveMember: %v", err)
	}
	if _, err := client.GetQuotaStatus(authedCtx, GetQuotaStatusRequest{}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("expected PermissionDenied for removed ex-member on GetQuotaStatus, got %v", err)
	}
}

func TestCheckOrgPolicyRejectsForeignWorkspaceAndFailsClosedOnNDAError(t *testing.T) {
	t.Parallel()

	priv, jwk := generateTestES256Key(t, "kid-ws-1")
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		StaticKeys: []auth.JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}

	baseStore := org.NewMemoryStore()
	orgSvc := org.NewService(baseStore)
	ownerA := auth.Principal{UserID: "user-owner-a", Email: "a@studio.test", Role: auth.RoleOwner}
	ownerB := auth.Principal{UserID: "user-owner-b", Email: "b@studio.test", Role: auth.RoleOwner}
	orgA, err := orgSvc.CreateOrg(context.Background(), ownerA, org.CreateOrgRequest{Name: "Org A", Slug: "org-a"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg A: %v", err)
	}
	orgB, err := orgSvc.CreateOrg(context.Background(), ownerB, org.CreateOrgRequest{Name: "Org B", Slug: "org-b"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg B: %v", err)
	}
	ndaTrue := true
	if _, err := orgSvc.UpdateSecurityPolicy(context.Background(), ownerB, orgB.Organization.ID, org.UpdateSecurityPolicyRequest{
		EnforceLocalOnlyMedia: &ndaTrue,
	}, "ip"); err != nil {
		t.Fatalf("UpdateSecurityPolicy B: %v", err)
	}

	_, conn, _ := startTestServer(t, Config{
		PodID:      "pod-ws-1",
		Verifier:   verifier,
		OrgService: orgSvc,
	})
	client := NewStudioClient(conn)

	tokenA := signTestES256JWT(t, priv, "kid-ws-1", map[string]any{
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"sub":          ownerA.UserID,
		"email":        ownerA.Email,
		"org_id":       orgA.Organization.ID,
		"workspace_id": orgA.DefaultWorkspaceID,
		"role":         "owner",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()
	authedCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer "+tokenA)

	// Caller in Org A supplying Org B's WorkspaceID must be rejected with PermissionDenied.
	if _, err := client.CheckOrgPolicy(authedCtx, CheckOrgPolicyRequest{
		OrgID:       orgA.Organization.ID,
		WorkspaceID: orgB.DefaultWorkspaceID,
	}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("expected PermissionDenied for foreign workspace_id with own org_id, got %v", err)
	}
	if _, err := client.CheckOrgPolicy(authedCtx, CheckOrgPolicyRequest{
		WorkspaceID: orgB.DefaultWorkspaceID,
	}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("expected PermissionDenied for foreign workspace_id without org_id, got %v", err)
	}

	// If IsLocalOnlyNDAEnabledForWorkspace returns a store error, CheckOrgPolicy must fail closed with Unavailable.
	failingStore := &failingWorkspaceNDAOrgStore{
		Store: baseStore,
		wsErr: errors.New("database unavailable"),
	}
	_, failConn, _ := startTestServer(t, Config{
		PodID:      "pod-ws-fail-1",
		Verifier:   verifier,
		OrgService: org.NewService(failingStore),
	})
	failClient := NewStudioClient(failConn)
	if _, err := failClient.CheckOrgPolicy(authedCtx, CheckOrgPolicyRequest{
		OrgID:       orgA.Organization.ID,
		WorkspaceID: orgA.DefaultWorkspaceID,
	}); status.Code(err) != codes.Unavailable {
		t.Fatalf("expected Unavailable when workspace NDA lookup fails, got %v", err)
	}
}

func TestAuthenticateMetadataPopulatesIPHash(t *testing.T) {
	t.Parallel()

	priv, jwk := generateTestES256Key(t, "kid-ip-1")
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		Issuer:     "https://creators.usedante.app",
		Audience:   "dante-api",
		StaticKeys: []auth.JWK{jwk},
	})
	if err != nil {
		t.Fatalf("NewJWKSVerifier: %v", err)
	}
	token := signTestES256JWT(t, priv, "kid-ip-1", map[string]any{
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"sub":          "user-ip-1",
		"org_id":       "org-ip-1",
		"team_id":      "team-ip-1",
		"workspace_id": "ws-ip-1",
		"role":         "creator",
		"exp":          time.Now().Add(time.Hour).Unix(),
	})
	ctx := metadata.NewIncomingContext(context.Background(), metadata.Pairs("authorization", "Bearer "+token))
	ctx = peer.NewContext(ctx, &peer.Peer{Addr: &net.TCPAddr{IP: net.ParseIP("203.0.113.42"), Port: 54321}})

	authedCtx, err := authenticateMetadata(ctx, verifier, "/"+StudioServiceName+"/CheckOrgPolicy")
	if err != nil {
		t.Fatalf("authenticateMetadata: %v", err)
	}
	p, ok := entmw.PrincipalFromContext(authedCtx)
	if !ok {
		t.Fatal("expected entmw.Principal in context")
	}
	if p.TeamID != "team-ip-1" {
		t.Fatalf("expected TeamID %q, got %q", "team-ip-1", p.TeamID)
	}
	wantSum := sha256.Sum256([]byte("203.0.113.42"))
	wantHash := hex.EncodeToString(wantSum[:])
	if p.IPHash != wantHash {
		t.Fatalf("expected IPHash %q, got %q", wantHash, p.IPHash)
	}
}

func TestPanicRecoveryInterceptorAndMetrics(t *testing.T) {
	t.Parallel()

	reg := prometheus.NewRegistry()
	metrics := newGRPCMetrics(reg)
	logger := zap.NewNop()

	// Exercise the unary panic recovery + metrics chain directly so we verify
	// recovered panics return codes.Internal and increment dante_grpc_panics_total.
	panicInterceptor := unaryPanicRecoveryInterceptor(logger, metrics)
	metricsInterceptor := unaryMetricsInterceptor(metrics)

	info := &grpc.UnaryServerInfo{FullMethod: "/dante.studio.v1.StudioService/PanicProbe"}
	_, err := metricsInterceptor(context.Background(), &structpb.Struct{}, info, func(ctx context.Context, req any) (any, error) {
		return panicInterceptor(ctx, req, info, func(context.Context, any) (any, error) {
			panic("boom with Bearer " + "sk_" + "live_secret1234567890123456")
		})
	})
	if status.Code(err) != codes.Internal {
		t.Fatalf("expected codes.Internal from recovered panic, got %v", err)
	}

	// Verify stream panic recovery returns codes.Internal too.
	streamPanic := streamPanicRecoveryInterceptor(logger, metrics)
	streamErr := streamPanic(nil, &wrappedServerStream{ctx: context.Background()}, &grpc.StreamServerInfo{
		FullMethod: "/dante.studio.v1.StudioService/StreamPanicProbe",
	}, func(any, grpc.ServerStream) error {
		panic("stream boom")
	})
	if status.Code(streamErr) != codes.Internal {
		t.Fatalf("expected codes.Internal from recovered stream panic, got %v", streamErr)
	}

	families, err := reg.Gather()
	if err != nil {
		t.Fatalf("reg.Gather: %v", err)
	}
	if got := findCounterValue(families, "dante_grpc_panics_total", map[string]string{"method": info.FullMethod}); got != 1 {
		t.Fatalf("expected dante_grpc_panics_total=1 for unary panic, got %v", got)
	}
	if got := findCounterValue(families, "dante_grpc_requests_total", map[string]string{"method": info.FullMethod, "code": "Internal"}); got != 1 {
		t.Fatalf("expected dante_grpc_requests_total{code=Internal}=1, got %v", got)
	}

	// Also test panic recovery end-to-end over a real TCP gRPC Server.
	wireReg := prometheus.NewRegistry()
	wireSrv := NewServer(Config{
		Host:            "127.0.0.1",
		Port:            "0",
		PodID:           "pod-panic-1",
		MetricsRegistry: wireReg,
	}, zaptest.NewLogger(t))
	wireSrv.GRPCServer().RegisterService(&grpc.ServiceDesc{
		ServiceName: "dante.test.v1.PanicService",
		HandlerType: (*any)(nil),
		Methods: []grpc.MethodDesc{{
			MethodName: "Boom",
			Handler: func(srv any, ctx context.Context, dec func(any) error, interceptor grpc.UnaryServerInterceptor) (any, error) {
				in := new(structpb.Struct)
				if err := dec(in); err != nil {
					return nil, err
				}
				call := func(context.Context, any) (any, error) {
					panic("wire panic with secret " + "sk_" + "live_1234567890abcdef1234")
				}
				return interceptor(ctx, in, &grpc.UnaryServerInfo{
					Server:     srv,
					FullMethod: "/dante.studio.v1.StudioService/Info",
				}, call)
			},
		}},
	}, struct{}{})
	if err := wireSrv.ListenAndServe(); err != nil {
		t.Fatalf("wireSrv.ListenAndServe: %v", err)
	}
	defer func() { _ = wireSrv.Shutdown(context.Background()) }()

	wireConn, err := grpc.NewClient(wireSrv.Addr(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatalf("grpc.NewClient: %v", err)
	}
	defer func() { _ = wireConn.Close() }()

	wireCtx, wireCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer wireCancel()
	if err := wireConn.Invoke(wireCtx, "/dante.test.v1.PanicService/Boom", &structpb.Struct{}, &structpb.Struct{}); status.Code(err) != codes.Internal {
		t.Fatalf("expected codes.Internal from over-the-wire panic, got %v", err)
	}
	wireFamilies, err := wireReg.Gather()
	if err != nil {
		t.Fatalf("wireReg.Gather: %v", err)
	}
	if got := findCounterValue(wireFamilies, "dante_grpc_panics_total", map[string]string{"method": "/dante.studio.v1.StudioService/Info"}); got != 1 {
		t.Fatalf("expected over-the-wire dante_grpc_panics_total=1, got %v", got)
	}
}

func TestGracefulShutdownNoRace(t *testing.T) {
	t.Parallel()

	srv := NewServer(Config{
		Host:  "127.0.0.1",
		Port:  "0",
		PodID: "pod-drain-1",
	}, zaptest.NewLogger(t))
	if err := srv.ListenAndServe(); err != nil {
		t.Fatalf("ListenAndServe: %v", err)
	}

	conn, err := grpc.NewClient(srv.Addr(), grpc.WithTransportCredentials(insecure.NewCredentials()))
	if err != nil {
		t.Fatalf("grpc.NewClient: %v", err)
	}
	defer func() { _ = conn.Close() }()

	client := NewStudioClient(conn)
	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	if _, err := client.Version(ctx); err != nil {
		t.Fatalf("Version before shutdown: %v", err)
	}

	shutdownCtx, shutdownCancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer shutdownCancel()
	if err := srv.Shutdown(shutdownCtx); err != nil {
		t.Fatalf("Shutdown: %v", err)
	}

	// Second shutdown call must remain idempotent.
	if err := srv.Shutdown(shutdownCtx); err != nil {
		t.Fatalf("second Shutdown: %v", err)
	}
}

func findCounterValue(families []*dto.MetricFamily, name string, labels map[string]string) float64 {
	for _, mf := range families {
		if mf.GetName() != name {
			continue
		}
		for _, m := range mf.GetMetric() {
			if matchLabels(m.GetLabel(), labels) {
				return m.GetCounter().GetValue()
			}
		}
	}
	return 0
}

func matchLabels(got []*dto.LabelPair, want map[string]string) bool {
	if len(want) == 0 {
		return true
	}
	matched := 0
	for _, lp := range got {
		if v, ok := want[lp.GetName()]; ok && lp.GetValue() == v {
			matched++
		}
	}
	return matched == len(want)
}

type staticGRPCVerifier struct {
	principals map[string]auth.Principal
}

func (v *staticGRPCVerifier) VerifyToken(_ context.Context, rawToken string) (auth.Principal, error) {
	if p, ok := v.principals[rawToken]; ok {
		return p, nil
	}
	return auth.Principal{}, auth.ErrInvalidAPIKey
}

func TestGRPCAPIKeyScopeEnforcementAndNilOrgServiceGuard(t *testing.T) {
	t.Parallel()

	verifier := &staticGRPCVerifier{
		principals: map[string]auth.Principal{
			"dante_grpc_zero": {
				UserID:   "u-1",
				OrgID:    "org-1",
				Role:     auth.RoleCreator,
				IsAPIKey: true,
				Scopes:   nil,
			},
			"dante_grpc_wrong_scope": {
				UserID:   "u-1",
				OrgID:    "org-1",
				Role:     auth.RoleCreator,
				IsAPIKey: true,
				Scopes:   []string{"director:control"},
			},
			"dante_grpc_read": {
				UserID:   "u-1",
				OrgID:    "org-1",
				Role:     auth.RoleCreator,
				PlanTier: "studio",
				IsAPIKey: true,
				Scopes:   []string{"scripts:read"},
			},
			"jwt_no_org": {
				UserID:   "u-orphan",
				OrgID:    "",
				Role:     auth.RoleCreator,
				IsAPIKey: false,
			},
		},
	}

	// Start server with nil OrgService to test BOTH API-key scope enforcement AND nil-OrgService guard.
	_, conn, _ := startTestServer(t, Config{
		PodID:      "pod-grpc-scopes",
		Verifier:   verifier,
		OrgService: nil,
		QuotaStore: aiproxy.NewMemoryQuotaStore(),
	})
	client := NewStudioClient(conn)

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	// 1. Zero-scope API key -> PermissionDenied on CheckOrgPolicy & GetQuotaStatus.
	zeroCtx := metadata.AppendToOutgoingContext(ctx, "x-api-key", "dante_grpc_zero")
	if _, err := client.CheckOrgPolicy(zeroCtx, CheckOrgPolicyRequest{OrgID: "org-1"}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("zero-scope CheckOrgPolicy expected PermissionDenied, got %v", err)
	}
	if _, err := client.GetQuotaStatus(zeroCtx, GetQuotaStatusRequest{OrgID: "org-1"}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("zero-scope GetQuotaStatus expected PermissionDenied, got %v", err)
	}

	// 2. Wrong-scope API key -> PermissionDenied.
	wrongCtx := metadata.AppendToOutgoingContext(ctx, "x-api-key", "dante_grpc_wrong_scope")
	if _, err := client.CheckOrgPolicy(wrongCtx, CheckOrgPolicyRequest{OrgID: "org-1"}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("wrong-scope CheckOrgPolicy expected PermissionDenied, got %v", err)
	}

	// 3. scripts:read API key -> succeeds on CheckOrgPolicy & GetQuotaStatus.
	readCtx := metadata.AppendToOutgoingContext(ctx, "x-api-key", "dante_grpc_read")
	pol, err := client.CheckOrgPolicy(readCtx, CheckOrgPolicyRequest{OrgID: "org-1"})
	if err != nil || pol.OrgID != "org-1" {
		t.Fatalf("scripts:read CheckOrgPolicy failed: pol=%+v err=%v", pol, err)
	}
	quota, err := client.GetQuotaStatus(readCtx, GetQuotaStatusRequest{OrgID: "org-1"})
	if err != nil || quota.OrgID != "org-1" {
		t.Fatalf("scripts:read GetQuotaStatus failed: quota=%+v err=%v", quota, err)
	}

	// 4. Nil-OrgService guard: principal with OrgID=="" requesting orgID="org-victim" MUST be rejected with PermissionDenied!
	noOrgCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer jwt_no_org")
	if _, err := client.CheckOrgPolicy(noOrgCtx, CheckOrgPolicyRequest{OrgID: "org-victim"}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("nil-OrgService CheckOrgPolicy with empty principal.OrgID expected PermissionDenied, got %v", err)
	}
}

type errReturningGRPCVerifier struct {
	err error
}

func (v errReturningGRPCVerifier) VerifyToken(context.Context, string) (auth.Principal, error) {
	return auth.Principal{}, v.err
}

func TestRound4BGRPCAPIKeyCrossTenantXAPIKeyPrefixAndUnavailable(t *testing.T) {
	t.Parallel()

	ctx, cancel := context.WithTimeout(context.Background(), 5*time.Second)
	defer cancel()

	orgSvc := org.NewService(org.NewMemoryStore())
	owner := auth.Principal{UserID: "usr-grpc-multi", Email: "owner@grpc.test", Role: auth.RoleOwner}
	orgA, err := orgSvc.CreateOrg(ctx, owner, org.CreateOrgRequest{Name: "gRPC Org A", Slug: "grpc-org-a"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg A: %v", err)
	}
	orgB, err := orgSvc.CreateOrg(ctx, owner, org.CreateOrgRequest{Name: "gRPC Org B", Slug: "grpc-org-b"}, "ip")
	if err != nil {
		t.Fatalf("CreateOrg B: %v", err)
	}

	verifier := &staticGRPCVerifier{
		principals: map[string]auth.Principal{
			"dante_grpc_orgA_key": {
				UserID:      owner.UserID,
				OrgID:       orgA.Organization.ID,
				WorkspaceID: orgA.DefaultWorkspaceID,
				Role:        auth.RoleCreator,
				IsAPIKey:    true,
				Scopes:      []string{"scripts:read"},
			},
			"dante_grpc_unscoped_key": {
				UserID:   owner.UserID,
				OrgID:    "",
				Role:     auth.RoleCreator,
				IsAPIKey: true,
				Scopes:   []string{"scripts:read"},
			},
			"eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1MSJ9.sig": {
				UserID:   owner.UserID,
				OrgID:    orgA.Organization.ID,
				Role:     auth.RoleOwner,
				IsAPIKey: false,
			},
		},
	}

	_, conn, _ := startTestServer(t, Config{
		PodID:      "pod-grpc-r4",
		Verifier:   verifier,
		OrgService: orgSvc,
		QuotaStore: aiproxy.NewMemoryQuotaStore(),
	})
	client := NewStudioClient(conn)

	// 1. P1-1: Org A-scoped API key succeeds on Org A, rejected on Org B with PermissionDenied!
	orgACtx := metadata.AppendToOutgoingContext(ctx, "x-api-key", "dante_grpc_orgA_key")
	if pol, err := client.CheckOrgPolicy(orgACtx, CheckOrgPolicyRequest{OrgID: orgA.Organization.ID}); err != nil || pol.OrgID != orgA.Organization.ID {
		t.Fatalf("CheckOrgPolicy(orgA) failed: pol=%+v err=%v", pol, err)
	}
	if _, err := client.CheckOrgPolicy(orgACtx, CheckOrgPolicyRequest{OrgID: orgB.Organization.ID}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("cross-tenant CheckOrgPolicy(orgB) expected PermissionDenied, got %v", err)
	}
	if _, err := client.GetQuotaStatus(orgACtx, GetQuotaStatusRequest{OrgID: orgB.Organization.ID}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("cross-tenant GetQuotaStatus(orgB) expected PermissionDenied, got %v", err)
	}

	// 2. P1-1: API key with empty OrgID fails closed with PermissionDenied!
	unscopedCtx := metadata.AppendToOutgoingContext(ctx, "x-api-key", "dante_grpc_unscoped_key")
	if _, err := client.CheckOrgPolicy(unscopedCtx, CheckOrgPolicyRequest{OrgID: orgA.Organization.ID}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("unscoped API key CheckOrgPolicy expected PermissionDenied, got %v", err)
	}
	if _, err := client.GetQuotaStatus(unscopedCtx, GetQuotaStatusRequest{OrgID: orgA.Organization.ID}); status.Code(err) != codes.PermissionDenied {
		t.Fatalf("unscoped API key GetQuotaStatus expected PermissionDenied, got %v", err)
	}

	// 3. P2: Smuggling JWT in x-api-key metadata MUST fail with Unauthenticated!
	smuggleCtx := metadata.AppendToOutgoingContext(ctx, "x-api-key", "eyJhbGciOiJFUzI1NiJ9.eyJzdWIiOiJ1MSJ9.sig")
	if _, err := client.CheckOrgPolicy(smuggleCtx, CheckOrgPolicyRequest{OrgID: orgA.Organization.ID}); status.Code(err) != codes.Unauthenticated {
		t.Fatalf("JWT smuggled in x-api-key expected Unauthenticated, got %v", err)
	}

	// 4. P2: ErrRevocationStoreUnavailable MUST map to codes.Unavailable!
	_, unavailConn, _ := startTestServer(t, Config{
		PodID: "pod-grpc-unavail",
		Verifier: errReturningGRPCVerifier{
			err: fmt.Errorf("%w: %w", auth.ErrTokenRevoked, auth.ErrRevocationStoreUnavailable),
		},
		OrgService: orgSvc,
	})
	unavailClient := NewStudioClient(unavailConn)
	bearerCtx := metadata.AppendToOutgoingContext(ctx, "authorization", "Bearer any.valid.token")
	if _, err := unavailClient.CheckOrgPolicy(bearerCtx, CheckOrgPolicyRequest{OrgID: orgA.Organization.ID}); status.Code(err) != codes.Unavailable {
		t.Fatalf("ErrRevocationStoreUnavailable expected codes.Unavailable, got %v", err)
	}
}

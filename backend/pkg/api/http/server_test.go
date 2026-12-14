package http_test

import (
	"bytes"
	"context"
	"crypto/ecdsa"
	"crypto/elliptic"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/gorilla/websocket"
	"github.com/prometheus/client_golang/prometheus"
	"github.com/redis/go-redis/v9"
	"go.uber.org/zap"
	"go.uber.org/zap/zaptest/observer"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/director"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/handoff"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/org"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
	dantehttp "github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/api/http"
)

func signES256TestJWT(t *testing.T, priv *ecdsa.PrivateKey, kid string, claims map[string]any) string {
	t.Helper()
	hdrJSON, _ := json.Marshal(map[string]string{"alg": "ES256", "typ": "JWT", "kid": kid})
	payJSON, _ := json.Marshal(claims)
	signingInput := base64.RawURLEncoding.EncodeToString(hdrJSON) + "." + base64.RawURLEncoding.EncodeToString(payJSON)
	sum := sha256.Sum256([]byte(signingInput))
	r, s, err := ecdsa.Sign(rand.Reader, priv, sum[:])
	if err != nil {
		t.Fatalf("sign: %v", err)
	}
	sig := make([]byte, 64)
	r.FillBytes(sig[:32])
	s.FillBytes(sig[32:])
	return signingInput + "." + base64.RawURLEncoding.EncodeToString(sig)
}

func TestHardenedPodinfoServerStripsDemoRoutesAndRoutesAllSaaSModules(t *testing.T) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen key: %v", err)
	}
	xBytes := make([]byte, 32)
	yBytes := make([]byte, 32)
	priv.PublicKey.X.FillBytes(xBytes)
	priv.PublicKey.Y.FillBytes(yBytes)
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{{
			Kty: "EC",
			Crv: "P-256",
			Kid: "k1",
			Alg: "ES256",
			X:   base64.RawURLEncoding.EncodeToString(xBytes),
			Y:   base64.RawURLEncoding.EncodeToString(yBytes),
		}},
		Issuer:   "https://creators.usedante.app",
		Audience: "dante-api",
	})
	if err != nil {
		t.Fatalf("new verifier: %v", err)
	}

	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	defer func() { _ = rdb.Close() }()

	orgSvc := org.NewService(org.NewMemoryStore())
	billingSvc := billing.NewService(billing.ServiceConfig{
		Store: billing.NewMemoryStore(),
	})
	aiHandler := aiproxy.NewHandler(aiproxy.Config{
		GeminiAPIKey: "test-upstream-key",
		QuotaStore:   aiproxy.NewMemoryQuotaStore(),
		ExtractPrincipal: func(r *http.Request) (aiproxy.PrincipalInfo, bool) {
			h := strings.TrimSpace(r.Header.Get("Authorization"))
			if !strings.HasPrefix(strings.ToLower(h), "bearer ") {
				return aiproxy.PrincipalInfo{}, false
			}
			p, err := verifier.VerifyToken(r.Context(), strings.TrimSpace(h[7:]))
			if err != nil {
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
	dirHub := director.NewHub(rdb, "pod-test-1")
	defer func() { _ = dirHub.Shutdown(context.Background()) }()

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:       verifier,
		OrgService:     orgSvc,
		BillingService: billingSvc,
		AIProxyHandler: aiHandler,
		SyncStore:      dantesync.NewMemoryStore(),
		ReviewStore:    reviews.NewMemoryStore(),
		HandoffStore:   handoff.NewMemoryStore(),
		DirectorHub:    dirHub,
	}, nil)
	ts := httptest.NewServer(srv.Router())
	defer ts.Close()

	// 1. ALL dangerous stock podinfo demo/chaos routes MUST return 404
	forbiddenPodinfoPaths := []string{
		"/env", "/panic", "/delay/1", "/echo", "/status/500",
		"/token", "/store", "/cache/test", "/configs", "/chunked/1",
	}
	for _, path := range forbiddenPodinfoPaths {
		resp, err := http.Get(ts.URL + path)
		if err != nil {
			t.Fatalf("GET %s failed: %v", path, err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusNotFound {
			t.Fatalf("stripped podinfo route %s returned %d, expected 404", path, resp.StatusCode)
		}
		if resp.Header.Get("X-Content-Type-Options") != "nosniff" {
			t.Fatalf("missing nosniff header on %s", path)
		}
	}

	// 2. SRE probes & Prometheus metrics MUST return 200
	for _, path := range []string{"/healthz", "/readyz", "/version", "/metrics"} {
		resp, err := http.Get(ts.URL + path)
		if err != nil {
			t.Fatalf("GET %s failed: %v", path, err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("SRE route %s returned %d, expected 200", path, resp.StatusCode)
		}
	}

	// 3. Authenticated Better Auth ES256 JWT flows cleanly through mounted SaaS routes
	jwtToken := signES256TestJWT(t, priv, "k1", map[string]any{
		"sub":             "user-owner-1",
		"email":           "founder@dante.studio",
		"org_id":          "org-studio-1",
		"workspace_id":    "ws-studio-1",
		"role":            "owner",
		"plan_tier":       "studio",
		"allow_hosted_ai": true,
		"iss":             "https://creators.usedante.app",
		"aud":             "dante-api",
		"exp":             time.Now().Add(10 * time.Minute).Unix(),
	})

	doAuth := func(method, path string, body []byte) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		req.Header.Set("Authorization", "Bearer "+jwtToken)
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s failed: %v", method, path, err)
		}
		return resp
	}

	// /v1/ai/status -> 200
	resAI := doAuth(http.MethodGet, "/v1/ai/status", nil)
	_ = resAI.Body.Close()
	if resAI.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/ai/status expected 200, got %d", resAI.StatusCode)
	}

	// /v1/orgs create -> 201
	resOrg := doAuth(http.MethodPost, "/v1/orgs", []byte(`{"name":"Dante Film House","slug":"dante-film-house"}`))
	_ = resOrg.Body.Close()
	if resOrg.StatusCode != http.StatusCreated {
		t.Fatalf("POST /v1/orgs expected 201, got %d", resOrg.StatusCode)
	}

	// /v1/sync pull -> 200
	resSync := doAuth(http.MethodGet, "/v1/sync?since=0", nil)
	_ = resSync.Body.Close()
	if resSync.StatusCode != http.StatusOK {
		t.Fatalf("GET /v1/sync expected 200, got %d", resSync.StatusCode)
	}

	// /v1/director/rooms create -> 201
	resDir := doAuth(http.MethodPost, "/v1/director/rooms", []byte(`{"scriptId":"script-1","scriptTitle":"Launch","initialText":"Hello creators."}`))
	_ = resDir.Body.Close()
	if resDir.StatusCode != http.StatusCreated {
		t.Fatalf("POST /v1/director/rooms expected 201, got %d", resDir.StatusCode)
	}
}

func TestServerObservabilityNoCapabilityTokenLeakWebSocketHijackAndFailClosedNDA(t *testing.T) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen key: %v", err)
	}
	xBytes := make([]byte, 32)
	yBytes := make([]byte, 32)
	priv.PublicKey.X.FillBytes(xBytes)
	priv.PublicKey.Y.FillBytes(yBytes)
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{{
			Kty: "EC",
			Crv: "P-256",
			Kid: "k1",
			Alg: "ES256",
			X:   base64.RawURLEncoding.EncodeToString(xBytes),
			Y:   base64.RawURLEncoding.EncodeToString(yBytes),
		}},
		Issuer:   "https://creators.usedante.app",
		Audience: "dante-api",
	})
	if err != nil {
		t.Fatalf("new verifier: %v", err)
	}

	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	defer func() { _ = rdb.Close() }()

	orgSvc := org.NewService(org.NewMemoryStore())
	dirHub := director.NewHub(rdb, "pod-obs-1")
	defer func() { _ = dirHub.Shutdown(context.Background()) }()

	core, observedLogs := observer.New(zap.InfoLevel)
	logger := zap.New(core)

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:     verifier,
		OrgService:   orgSvc,
		SyncStore:    dantesync.NewMemoryStore(),
		ReviewStore:  reviews.NewMemoryStore(),
		HandoffStore: handoff.NewMemoryStore(),
		DirectorHub:  dirHub,
	}, logger)
	ts := httptest.NewServer(srv.Router())
	defer ts.Close()

	makeJWT := func(orgID, wsID string) string {
		return signES256TestJWT(t, priv, "k1", map[string]any{
			"sub":                    "user-owner-obs",
			"email":                  "owner@obs.studio",
			"org_id":                 orgID,
			"workspace_id":           wsID,
			"role":                   "owner",
			"plan_tier":              "free",
			"enforce_local_only_nda": false,
			"allow_hosted_ai":        true,
			"iss":                    "https://creators.usedante.app",
			"aud":                    "dante-api",
			"exp":                    time.Now().Add(10 * time.Minute).Unix(),
		})
	}
	doReq := func(method, path, token string, body []byte) *http.Response {
		t.Helper()
		req, err := http.NewRequest(method, ts.URL+path, bytes.NewReader(body))
		if err != nil {
			t.Fatalf("new req: %v", err)
		}
		if token != "" {
			req.Header.Set("Authorization", "Bearer "+token)
		}
		if body != nil {
			req.Header.Set("Content-Type", "application/json")
		}
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("%s %s: %v", method, path, err)
		}
		return resp
	}

	// 1. 405 Method Not Allowed still gets full security headers from external middleware wrapper.
	res405 := doReq(http.MethodPost, "/healthz", "", nil)
	_ = res405.Body.Close()
	if res405.StatusCode != http.StatusMethodNotAllowed {
		t.Fatalf("expected 405 for POST /healthz, got %d", res405.StatusCode)
	}
	if res405.Header.Get("X-Content-Type-Options") != "nosniff" || res405.Header.Get("Referrer-Policy") != "no-referrer" {
		t.Fatalf("missing security headers on 405 response: %+v", res405.Header)
	}

	// 2. Create real org & workspace, then verify live workspace NDA lookup + fail-closed behavior.
	baseTok := makeJWT("org-init", "ws-init")
	resOrg := doReq(http.MethodPost, "/v1/orgs", baseTok, []byte(`{"name":"NDA Studio","slug":"nda-studio"}`))
	var createdOrg org.OrgMembership
	if err := json.NewDecoder(resOrg.Body).Decode(&createdOrg); err != nil {
		t.Fatalf("decode org: %v", err)
	}
	_ = resOrg.Body.Close()
	if resOrg.StatusCode != http.StatusCreated {
		t.Fatalf("create org status = %d", resOrg.StatusCode)
	}
	wsTok := makeJWT(createdOrg.Organization.ID, createdOrg.DefaultWorkspaceID)

	// Create review & handoff pack before enabling NDA so we have real capability tokens.
	resRev := doReq(http.MethodPost, "/v1/reviews", wsTok, []byte(`{"revision":{"scriptId":"s1","title":"T1","body":"Line 1","version":1}}`))
	var createdRev reviews.CreateReviewResponse
	_ = json.NewDecoder(resRev.Body).Decode(&createdRev)
	_ = resRev.Body.Close()
	if resRev.StatusCode != http.StatusCreated || createdRev.Token == "" {
		t.Fatalf("create review failed: %d", resRev.StatusCode)
	}

	resHO := doReq(http.MethodPost, "/v1/handoff", wsTok, []byte(`{"scriptId":"s1","scriptTitle":"T1","inlineFiles":[{"filename":"captions.srt","content":"hello"}]}`))
	var createdHO handoff.CreateHandoffResponse
	_ = json.NewDecoder(resHO.Body).Decode(&createdHO)
	_ = resHO.Body.Close()
	if resHO.StatusCode != http.StatusCreated || createdHO.Token == "" {
		t.Fatalf("create handoff failed: %d", resHO.StatusCode)
	}

	// Hit both capability URLs; verify raw capability tokens NEVER appear in structured logs!
	rGet := doReq(http.MethodGet, "/v1/reviews/"+createdRev.Token, "", nil)
	_ = rGet.Body.Close()
	hGet := doReq(http.MethodGet, "/v1/handoff/"+createdHO.Token, "", nil)
	_ = hGet.Body.Close()

	for _, entry := range observedLogs.All() {
		for _, field := range entry.Context {
			if strings.Contains(field.String, createdRev.Token) || strings.Contains(field.String, createdHO.Token) {
				t.Fatalf("raw capability token leaked into structured log field %s=%q", field.Key, field.String)
			}
		}
	}

	// Enable Enterprise NDA via PATCH /v1/orgs/{orgId}/security.
	patchSec := doReq(http.MethodPatch, "/v1/orgs/"+createdOrg.Organization.ID+"/security", wsTok, []byte(`{"enforce_local_only_media":true}`))
	_ = patchSec.Body.Close()
	if patchSec.StatusCode != http.StatusOK {
		t.Fatalf("PATCH security failed: %d", patchSec.StatusCode)
	}

	// Live NDA policy MUST block handoff POST, handoff GET, and sync media POST (even though JWT has enforce_local_only_nda=false).
	hoPostBlocked := doReq(http.MethodPost, "/v1/handoff", wsTok, []byte(`{"scriptId":"s2","scriptTitle":"T2","inlineFiles":[{"filename":"captions.srt","content":"hi"}]}`))
	_ = hoPostBlocked.Body.Close()
	if hoPostBlocked.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on POST /v1/handoff under live NDA, got %d", hoPostBlocked.StatusCode)
	}
	hoGetBlocked := doReq(http.MethodGet, "/v1/handoff/"+createdHO.Token, "", nil)
	_ = hoGetBlocked.Body.Close()
	if hoGetBlocked.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on GET /v1/handoff/{token} under live NDA, got %d", hoGetBlocked.StatusCode)
	}
	syncMediaBlocked := doReq(http.MethodPost, "/v1/sync", wsTok, []byte(`{"records":[{"id":"m1","kind":"thumbnail","payload":{"w":1280},"updatedAt":"2026-06-01T12:00:00Z"}]}`))
	_ = syncMediaBlocked.Body.Close()
	if syncMediaBlocked.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 on POST /v1/sync media under live NDA, got %d", syncMediaBlocked.StatusCode)
	}

	// Unknown workspace MUST fail closed with 503 (never fail open!).
	unknownTok := makeJWT("org-missing", "ws-missing")
	failClosedHO := doReq(http.MethodPost, "/v1/handoff", unknownTok, []byte(`{"scriptId":"s3","scriptTitle":"T3","inlineFiles":[{"filename":"captions.srt","content":"hi"}]}`))
	_ = failClosedHO.Body.Close()
	if failClosedHO.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 fail-closed on unknown workspace handoff, got %d", failClosedHO.StatusCode)
	}
	failClosedSync := doReq(http.MethodPost, "/v1/sync", unknownTok, []byte(`{"records":[{"id":"m2","kind":"script","payload":{"b":"x"},"updatedAt":"2026-06-01T12:00:00Z"}]}`))
	_ = failClosedSync.Body.Close()
	if failClosedSync.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 fail-closed on unknown workspace sync, got %d", failClosedSync.StatusCode)
	}

	// 3. WebSocket upgrade works through statusCaptureWriter.Hijack() and emits an observed log entry.
	resRoom := doReq(http.MethodPost, "/v1/director/rooms", wsTok, []byte(`{"scriptId":"s-ws","scriptTitle":"WS","initialText":"Hello"}`))
	var room director.CreateRoomResult
	_ = json.NewDecoder(resRoom.Body).Decode(&room)
	_ = resRoom.Body.Close()

	wsURL := "ws" + strings.TrimPrefix(ts.URL, "http") + "/v1/director/rooms/" + room.RoomID + "/ws"
	wsConn, wsResp, err := websocket.DefaultDialer.Dial(wsURL, http.Header{"Authorization": {"Bearer " + room.HostToken}})
	if wsResp != nil {
		_ = wsResp.Body.Close()
	}
	if err != nil {
		t.Fatalf("WebSocket dial through statusCaptureWriter.Hijack failed: %v", err)
	}
	_ = wsConn.Close()

	foundWSLog := false
	deadline := time.Now().Add(2 * time.Second)
	for !foundWSLog && time.Now().Before(deadline) {
		for _, entry := range observedLogs.All() {
			for _, f := range entry.Context {
				if f.Key == "route" && f.String == "/v1/director/rooms/{roomID}/ws" {
					foundWSLog = true
					break
				}
			}
			if foundWSLog {
				break
			}
		}
		if !foundWSLog {
			time.Sleep(10 * time.Millisecond)
		}
	}
	if !foundWSLog {
		t.Fatal("expected WebSocket upgrade request to be logged via observabilityMiddleware")
	}
}

type capturingOrgStore struct {
	org.Store
	mu           sync.Mutex
	entPrincipal entmw.Principal
	entFound     bool
}

func (c *capturingOrgStore) ListOrgsForUser(ctx context.Context, userID string) ([]org.OrgMembership, error) {
	p, ok := entmw.PrincipalFromContext(ctx)
	c.mu.Lock()
	c.entPrincipal = p
	c.entFound = ok
	c.mu.Unlock()
	return c.Store.ListOrgsForUser(ctx, userID)
}

type capturingSyncStore struct {
	mu           sync.Mutex
	entPrincipal entmw.Principal
	entFound     bool
	panicMsg     string
}

func (c *capturingSyncStore) Pull(ctx context.Context, _ string, _ int64, _ int) ([]dantesync.Record, int64, bool, error) {
	p, ok := entmw.PrincipalFromContext(ctx)
	c.mu.Lock()
	c.entPrincipal = p
	c.entFound = ok
	panicMsg := c.panicMsg
	c.mu.Unlock()
	if panicMsg != "" {
		panic(panicMsg)
	}
	return nil, 0, false, nil
}

func (c *capturingSyncStore) Push(_ context.Context, _ string, _ []dantesync.Record) (dantesync.PushResponse, error) {
	return dantesync.PushResponse{}, nil
}

func TestEntPrincipalPropagationAndPanicRedactionAnd500Metrics(t *testing.T) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen key: %v", err)
	}
	xBytes := make([]byte, 32)
	yBytes := make([]byte, 32)
	priv.PublicKey.X.FillBytes(xBytes)
	priv.PublicKey.Y.FillBytes(yBytes)
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{{
			Kty: "EC",
			Crv: "P-256",
			Kid: "k-ent",
			Alg: "ES256",
			X:   base64.RawURLEncoding.EncodeToString(xBytes),
			Y:   base64.RawURLEncoding.EncodeToString(yBytes),
		}},
		Issuer:   "https://creators.usedante.app",
		Audience: "dante-api",
	})
	if err != nil {
		t.Fatalf("new verifier: %v", err)
	}

	orgStore := &capturingOrgStore{Store: org.NewMemoryStore()}
	syncStore := &capturingSyncStore{}
	promReg := prometheus.NewRegistry()
	core, observedLogs := observer.New(zap.InfoLevel)
	logger := zap.New(core)

	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:             verifier,
		OrgService:           org.NewService(orgStore),
		SyncStore:            syncStore,
		PrometheusRegisterer: promReg,
		PrometheusGatherer:   promReg,
	}, logger)
	ts := httptest.NewServer(srv.Router())
	defer ts.Close()

	jwtToken := signES256TestJWT(t, priv, "k-ent", map[string]any{
		"sub":          "user-ent-1",
		"email":        "ent@dante.studio",
		"org_id":       "org-ent-1",
		"team_id":      "team-ent-1",
		"workspace_id": "ws-ent-1",
		"role":         "admin",
		"iss":          "https://creators.usedante.app",
		"aud":          "dante-api",
		"exp":          time.Now().Add(10 * time.Minute).Unix(),
	})

	// 1. Authenticated /v1/orgs route must propagate entmw.Principal AFTER RequireAuth.
	reqOrg, err := http.NewRequest(http.MethodGet, ts.URL+"/v1/orgs", nil)
	if err != nil {
		t.Fatalf("new req: %v", err)
	}
	reqOrg.Header.Set("Authorization", "Bearer "+jwtToken)
	reqOrg.Header.Set("X-Request-ID", "req-ent-org-123")
	respOrg, err := http.DefaultClient.Do(reqOrg)
	if err != nil {
		t.Fatalf("GET /v1/orgs: %v", err)
	}
	_ = respOrg.Body.Close()
	if respOrg.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on GET /v1/orgs, got %d", respOrg.StatusCode)
	}
	orgStore.mu.Lock()
	gotOrgFound := orgStore.entFound
	gotOrgP := orgStore.entPrincipal
	orgStore.mu.Unlock()
	if !gotOrgFound {
		t.Fatal("expected entmw.Principal to be propagated on /v1/orgs route")
	}
	if gotOrgP.UserID != "user-ent-1" || gotOrgP.OrgID != "org-ent-1" || gotOrgP.TeamID != "team-ent-1" || gotOrgP.Role != auth.RoleAdmin || gotOrgP.RequestID != "req-ent-org-123" || gotOrgP.IPHash == "" {
		t.Fatalf("unexpected entmw.Principal on /v1/orgs: %+v", gotOrgP)
	}

	// 2. resolvePrincipal-backed /v1/sync route must ALSO propagate entmw.Principal onto r.Context().
	reqSync, err := http.NewRequest(http.MethodGet, ts.URL+"/v1/sync?since=0", nil)
	if err != nil {
		t.Fatalf("new req: %v", err)
	}
	reqSync.Header.Set("Authorization", "Bearer "+jwtToken)
	reqSync.Header.Set("X-Request-ID", "req-ent-sync-456")
	respSync, err := http.DefaultClient.Do(reqSync)
	if err != nil {
		t.Fatalf("GET /v1/sync: %v", err)
	}
	_ = respSync.Body.Close()
	if respSync.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 on GET /v1/sync, got %d", respSync.StatusCode)
	}
	syncStore.mu.Lock()
	gotSyncFound := syncStore.entFound
	gotSyncP := syncStore.entPrincipal
	syncStore.mu.Unlock()
	if !gotSyncFound {
		t.Fatal("expected entmw.Principal to be propagated on /v1/sync route via resolvePrincipal")
	}
	if gotSyncP.UserID != "user-ent-1" || gotSyncP.OrgID != "org-ent-1" || gotSyncP.TeamID != "team-ent-1" || gotSyncP.WorkspaceID != "ws-ent-1" || gotSyncP.RequestID != "req-ent-sync-456" {
		t.Fatalf("unexpected entmw.Principal on /v1/sync: %+v", gotSyncP)
	}

	// 3. Panic inside handler must be recovered inside observabilityMiddleware, redact secrets,
	// sanitize unsafe X-Request-ID, keep security headers, and increment status=500 counter.
	leakedSecret := "sk_" + "live_panicSecretShouldNeverLog12345"
	syncStore.mu.Lock()
	syncStore.panicMsg = "db explosion with " + leakedSecret
	syncStore.mu.Unlock()

	reqPanic, err := http.NewRequest(http.MethodGet, ts.URL+"/v1/sync?since=0", nil)
	if err != nil {
		t.Fatalf("new panic req: %v", err)
	}
	reqPanic.Header.Set("Authorization", "Bearer "+jwtToken)
	reqPanic.Header.Set("X-Request-ID", "bad-"+leakedSecret)
	respPanic, err := http.DefaultClient.Do(reqPanic)
	if err != nil {
		t.Fatalf("GET /v1/sync panic: %v", err)
	}
	_ = respPanic.Body.Close()
	if respPanic.StatusCode != http.StatusInternalServerError {
		t.Fatalf("expected 500 on recovered panic, got %d", respPanic.StatusCode)
	}
	if respPanic.Header.Get("X-Content-Type-Options") != "nosniff" {
		t.Fatalf("expected nosniff header on 500 response")
	}

	foundPanicLog := false
	found500ReqLog := false
	for _, entry := range observedLogs.All() {
		for _, field := range entry.Context {
			if strings.Contains(field.String, leakedSecret) {
				t.Fatalf("raw secret leaked into log %q field %s=%q", entry.Message, field.Key, field.String)
			}
		}
		if entry.Message == "http_panic_recovered" {
			foundPanicLog = true
			for _, field := range entry.Context {
				if field.Key == "panic" && !strings.Contains(field.String, "[REDACTED]") {
					t.Fatalf("expected redacted panic log, got %q", field.String)
				}
				if field.Key == "request_id" && field.String != "" {
					t.Fatalf("expected unsafe X-Request-ID to be sanitized to empty, got %q", field.String)
				}
			}
		}
		if entry.Message == "http_request" {
			for _, field := range entry.Context {
				if field.Key == "status" && field.Integer == http.StatusInternalServerError {
					found500ReqLog = true
				}
			}
		}
	}
	if !foundPanicLog {
		t.Fatal("expected http_panic_recovered log entry")
	}
	if !found500ReqLog {
		t.Fatal("expected http_request log entry with status=500")
	}

	families, err := promReg.Gather()
	if err != nil {
		t.Fatalf("Gather metrics: %v", err)
	}
	var got500 float64
	for _, mf := range families {
		if mf.GetName() != "dante_api_http_requests_total" {
			continue
		}
		for _, m := range mf.GetMetric() {
			var method, status string
			for _, lp := range m.GetLabel() {
				if lp.GetName() == "method" {
					method = lp.GetValue()
				}
				if lp.GetName() == "status" {
					status = lp.GetValue()
				}
			}
			if method == http.MethodGet && status == "500" {
				got500 = m.GetCounter().GetValue()
			}
		}
	}
	if got500 != 1 {
		t.Fatalf("expected dante_api_http_requests_total{method=\"GET\",status=\"500\"}=1, got %v", got500)
	}
}

func TestServerMountsBillingCheckoutAndPortalBehindAuth(t *testing.T) {
	priv, err := ecdsa.GenerateKey(elliptic.P256(), rand.Reader)
	if err != nil {
		t.Fatalf("gen key: %v", err)
	}
	xBytes := make([]byte, 32)
	yBytes := make([]byte, 32)
	priv.PublicKey.X.FillBytes(xBytes)
	priv.PublicKey.Y.FillBytes(yBytes)
	verifier, err := auth.NewJWKSVerifier(auth.JWKSConfig{
		StaticKeys: []auth.JWK{{
			Kty: "EC",
			Crv: "P-256",
			Kid: "k1",
			Alg: "ES256",
			X:   base64.RawURLEncoding.EncodeToString(xBytes),
			Y:   base64.RawURLEncoding.EncodeToString(yBytes),
		}},
		Issuer:   "https://creators.usedante.app",
		Audience: "dante-api",
	})
	if err != nil {
		t.Fatalf("new verifier: %v", err)
	}

	billingSvc := billing.NewService(billing.ServiceConfig{
		Store: billing.NewMemoryStore(),
	})
	srv := dantehttp.NewServer(dantehttp.Config{
		Verifier:         verifier,
		BillingService:   billingSvc,
		DisableRateLimit: true,
	}, nil)
	ts := httptest.NewServer(srv.Router())
	defer ts.Close()

	jwtToken := signES256TestJWT(t, priv, "k1", map[string]any{
		"sub":    "user-owner-1",
		"email":  "owner@dante.studio",
		"iss":    "https://creators.usedante.app",
		"aud":    "dante-api",
		"exp":    time.Now().Add(time.Hour).Unix(),
		"org_id": "org-billing-1",
		"role":   "owner",
	})

	// Unauthenticated requests to /v1/billing/checkout and /v1/billing/portal MUST fail with 401.
	for _, path := range []string{"/v1/billing/checkout", "/v1/billing/portal"} {
		resp, err := http.Post(ts.URL+path, "application/json", strings.NewReader(`{"plan_tier":"studio"}`))
		if err != nil {
			t.Fatalf("unauth POST %s: %v", path, err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("expected 401 on unauth POST %s, got %d", path, resp.StatusCode)
		}
	}

	// Authenticated owner reaches the mounted handlers (returning 503 when Stripe client isn't configured).
	for _, tc := range []struct {
		path string
		body string
	}{
		{"/v1/billing/checkout", `{"plan_tier":"studio"}`},
		{"/v1/billing/portal", `{}`},
	} {
		req, err := http.NewRequest(http.MethodPost, ts.URL+tc.path, strings.NewReader(tc.body))
		if err != nil {
			t.Fatalf("new req %s: %v", tc.path, err)
		}
		req.Header.Set("Authorization", "Bearer "+jwtToken)
		req.Header.Set("Content-Type", "application/json")
		resp, err := http.DefaultClient.Do(req)
		if err != nil {
			t.Fatalf("auth POST %s: %v", tc.path, err)
		}
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("expected 503 (mounted, unconfigured stripe) on auth POST %s, got %d", tc.path, resp.StatusCode)
		}
	}
}

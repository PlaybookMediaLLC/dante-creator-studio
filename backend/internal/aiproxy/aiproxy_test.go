// SPDX-License-Identifier: Apache-2.0

package aiproxy

import (
	"bytes"
	"context"
	"database/sql"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/gorilla/mux"
	"github.com/jackc/pgx/v5/pgconn"
)

func validTextResponse() []byte {
	return []byte(`{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Clean studio script hook."}]}}]}`)
}

func makePrincipalExtractor(p PrincipalInfo) PrincipalExtractor {
	return func(_ *http.Request) (PrincipalInfo, bool) {
		return p, true
	}
}

func TestConcurrentBurst50GoroutinesLimit5(t *testing.T) {
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	var upstreamHits atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		upstreamHits.Add(1)
		// Slight delay keeps pending reservations overlapping across goroutines.
		time.Sleep(15 * time.Millisecond)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(validTextResponse())
	}))
	defer upstream.Close()

	store := NewMemoryQuotaStore()
	principal := PrincipalInfo{
		UserID:        "user_burst",
		OrgID:         "org_burst",
		Tier:          TierPro,
		AllowHostedAI: true,
		LimitOverride: map[QuotaKind]int{KindGenerate: 5},
	}

	h := NewHandler(Config{
		GeminiAPIKey:     "AIzaSyTestSecretKeyForUnitTests12345",
		UpstreamBaseURL:  upstream.URL,
		QuotaStore:       store,
		ExtractPrincipal: makePrincipalExtractor(principal),
		Now:              func() time.Time { return now },
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	const totalRequests = 50
	var wg sync.WaitGroup
	var okCount atomic.Int32
	var rateLimitedCount atomic.Int32
	var otherCount atomic.Int32

	reqBody := `{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"Write a YouTube hook"}]}]}}`

	for i := range totalRequests {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			req := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(reqBody))
			req.Header.Set("X-Idempotency-Key", fmt.Sprintf("burst-key-%03d", idx))
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, req)

			switch rec.Code {
			case http.StatusOK:
				if rec.Header().Get("X-Dante-Quota-Charged") != "1" {
					t.Errorf("200 response missing X-Dante-Quota-Charged: 1, got %q", rec.Header().Get("X-Dante-Quota-Charged"))
				}
				okCount.Add(1)
			case http.StatusTooManyRequests:
				if rec.Header().Get("X-Dante-Quota-Charged") != "0" {
					t.Errorf("429 response missing X-Dante-Quota-Charged: 0, got %q", rec.Header().Get("X-Dante-Quota-Charged"))
				}
				rateLimitedCount.Add(1)
			default:
				otherCount.Add(1)
				t.Errorf("unexpected status %d: %s", rec.Code, rec.Body.String())
			}
		}(i)
	}
	wg.Wait()

	if okCount.Load() != 5 || rateLimitedCount.Load() != 45 || otherCount.Load() != 0 {
		t.Fatalf("expected exactly 5 allowed and 45 rejected with 429, got ok=%d 429=%d other=%d",
			okCount.Load(), rateLimitedCount.Load(), otherCount.Load())
	}
	if upstreamHits.Load() != 5 {
		t.Fatalf("expected upstream called exactly 5 times, got %d", upstreamHits.Load())
	}

	used, err := store.SumActiveUnits(context.Background(), "org_burst", CurrentBillingPeriod(now), KindGenerate)
	if err != nil {
		t.Fatalf("SumActiveUnits: %v", err)
	}
	if used != 5 {
		t.Fatalf("expected ledger sum = 5, got %d", used)
	}
}

func TestDuplicateIdempotencyKeyReturns409(t *testing.T) {
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	inFlightStarted := make(chan struct{})
	releaseInFlight := make(chan struct{})

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		select {
		case <-inFlightStarted:
		default:
			close(inFlightStarted)
		}
		<-releaseInFlight
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(validTextResponse())
	}))
	defer upstream.Close()

	store := NewMemoryQuotaStore()
	h := NewHandler(Config{
		GeminiAPIKey:    "AIzaSyTestSecretKeyForUnitTests12345",
		UpstreamBaseURL: upstream.URL,
		QuotaStore:      store,
		ExtractPrincipal: makePrincipalExtractor(PrincipalInfo{
			UserID:        "u1",
			OrgID:         "org_idem",
			Tier:          TierPro,
			AllowHostedAI: true,
		}),
		Now: func() time.Time { return now },
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	body := `{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"hi"}]}]}}`

	// Start first request and pause it mid-flight (state = pending).
	var firstCode int
	done := make(chan struct{})
	go func() {
		defer close(done)
		req := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(body))
		req.Header.Set("X-Idempotency-Key", "idem-replay-key-001")
		rec := httptest.NewRecorder()
		router.ServeHTTP(rec, req)
		firstCode = rec.Code
	}()

	<-inFlightStarted

	// Concurrent duplicate while pending -> 409 Conflict.
	dupPending := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(body))
	dupPending.Header.Set("X-Idempotency-Key", "idem-replay-key-001")
	recPending := httptest.NewRecorder()
	router.ServeHTTP(recPending, dupPending)
	if recPending.Code != http.StatusConflict || recPending.Header().Get("X-Dante-Quota-Charged") != "0" {
		t.Fatalf("expected 409/0 for pending duplicate key, got %d charged=%q", recPending.Code, recPending.Header().Get("X-Dante-Quota-Charged"))
	}

	close(releaseInFlight)
	<-done
	if firstCode != http.StatusOK {
		t.Fatalf("expected first request 200, got %d", firstCode)
	}

	// Replay after committed -> 409 Conflict (prevents unlimited replay bypass).
	dupCommitted := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(body))
	dupCommitted.Header.Set("X-Idempotency-Key", "idem-replay-key-001")
	recCommitted := httptest.NewRecorder()
	router.ServeHTTP(recCommitted, dupCommitted)
	if recCommitted.Code != http.StatusConflict || recCommitted.Header().Get("X-Dante-Quota-Charged") != "0" {
		t.Fatalf("expected 409/0 for committed duplicate key, got %d charged=%q", recCommitted.Code, recCommitted.Header().Get("X-Dante-Quota-Charged"))
	}
}

func TestStalePendingReaperReleasesLeakedQuota(t *testing.T) {
	ctx := context.Background()
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	period := CurrentBillingPeriod(now)
	store := NewMemoryQuotaStore()

	// Stale pending (6m old) -> MUST be reaped.
	_, err := store.ReserveUnit(ctx, UsageLedgerEntry{
		OrgID:          "org_reap",
		Kind:           KindGenerate,
		IdempotencyKey: "stale-pending-001",
		BillingPeriod:  period,
		CreatedAt:      now.Add(-6 * time.Minute),
	}, 5)
	if err != nil {
		t.Fatalf("reserve stale: %v", err)
	}

	// Fresh pending (2m old) -> MUST NOT be reaped.
	_, err = store.ReserveUnit(ctx, UsageLedgerEntry{
		OrgID:          "org_reap",
		Kind:           KindGenerate,
		IdempotencyKey: "fresh-pending-002",
		BillingPeriod:  period,
		CreatedAt:      now.Add(-2 * time.Minute),
	}, 5)
	if err != nil {
		t.Fatalf("reserve fresh: %v", err)
	}

	// Old committed (10m old) -> MUST NOT be reaped.
	_, err = store.ReserveUnit(ctx, UsageLedgerEntry{
		OrgID:          "org_reap",
		Kind:           KindGenerate,
		IdempotencyKey: "old-committed-003",
		BillingPeriod:  period,
		CreatedAt:      now.Add(-10 * time.Minute),
	}, 5)
	if err != nil {
		t.Fatalf("reserve committed: %v", err)
	}
	_ = store.SettleReservation(ctx, "org_reap", KindGenerate, "old-committed-003", SettleOutcome{
		State:        StateCommitted,
		UnitsCharged: 1,
		HTTPStatus:   200,
	})

	reaped, err := store.ReapStalePending(ctx, now.Add(-DefaultStalePendingTTL))
	if err != nil {
		t.Fatalf("ReapStalePending: %v", err)
	}
	if reaped != 1 {
		t.Fatalf("expected 1 stale pending entry reaped, got %d", reaped)
	}

	staleEntry, _ := store.GetScopedEntry(ctx, "org_reap", KindGenerate, "stale-pending-001")
	if staleEntry.State != StateReleased || staleEntry.UnitsCharged != 0 {
		t.Fatalf("expected stale entry released with 0 units, got %+v", staleEntry)
	}
	freshEntry, _ := store.GetScopedEntry(ctx, "org_reap", KindGenerate, "fresh-pending-002")
	if freshEntry.State != StatePending || freshEntry.UnitsCharged != 1 {
		t.Fatalf("expected fresh entry untouched, got %+v", freshEntry)
	}
	committedEntry, _ := store.GetScopedEntry(ctx, "org_reap", KindGenerate, "old-committed-003")
	if committedEntry.State != StateCommitted || committedEntry.UnitsCharged != 1 {
		t.Fatalf("expected committed entry untouched, got %+v", committedEntry)
	}

	used, _ := store.SumActiveUnits(ctx, "org_reap", period, KindGenerate)
	if used != 2 {
		t.Fatalf("expected active sum 2 (fresh pending + committed), got %d", used)
	}
}

func TestAntiAICasinoSettlementAndRawBase64Passthrough(t *testing.T) {
	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	apiKey := "AIzaSyTopSecretUpstreamKey987654321"
	rawBase64WithAIza := `{"candidates":[{"finishReason":"STOP","content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"iVBORw0KGgoAAAANSUhEUgAAAIzaSyRandomImagePixels1234567890=="}}]}}]}`

	var mode atomic.Value
	mode.Store("ok_image")

	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		switch mode.Load().(string) {
		case "ok_image":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(rawBase64WithAIza))
		case "empty_candidates":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"candidates":[]}`))
		case "safety_blocked":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"candidates":[{"finishReason":"SAFETY","content":{"parts":[{"text":"blocked"}]}}]}`))
		case "prompt_blocked":
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write([]byte(`{"promptFeedback":{"blockReason":"PROHIBITED_CONTENT"},"candidates":[]}`))
		case "upstream_429":
			w.Header().Set("Retry-After", "12")
			w.WriteHeader(http.StatusTooManyRequests)
			_, _ = fmt.Fprintf(w, `{"error":"rate limited for key %s"}`, apiKey)
		case "upstream_500":
			w.WriteHeader(http.StatusInternalServerError)
			_, _ = fmt.Fprintf(w, `{"error":"internal failure with Bearer secretToken123456 and %s"}`, apiKey)
		case "redirect":
			http.Redirect(w, r, "https://evil.example.com/steal", http.StatusFound)
		case "timeout":
			time.Sleep(150 * time.Millisecond)
			w.WriteHeader(http.StatusOK)
			_, _ = w.Write(validTextResponse())
		}
	}))
	defer upstream.Close()

	store := NewMemoryQuotaStore()
	h := NewHandler(Config{
		GeminiAPIKey:    apiKey,
		UpstreamBaseURL: upstream.URL,
		QuotaStore:      store,
		GenerateTimeout: 40 * time.Millisecond,
		ImageTimeout:    200 * time.Millisecond,
		ExtractPrincipal: makePrincipalExtractor(PrincipalInfo{
			UserID:        "u_casino",
			OrgID:         "org_casino",
			Tier:          TierStudio,
			AllowHostedAI: true,
		}),
		Now: func() time.Time { return now },
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	zeroChargeCases := []struct {
		name       string
		mode       string
		wantStatus int
	}{
		{"empty_candidates", "empty_candidates", http.StatusOK},
		{"safety_blocked", "safety_blocked", http.StatusOK},
		{"prompt_blocked", "prompt_blocked", http.StatusOK},
		{"upstream_429", "upstream_429", http.StatusTooManyRequests},
		{"upstream_500", "upstream_500", http.StatusInternalServerError},
		{"redirect_blocked", "redirect", http.StatusBadGateway},
		{"timeout", "timeout", http.StatusGatewayTimeout},
	}

	genBody := `{"model":"gemini-4-neon","request":{"contents":[{"parts":[{"text":"prompt"}]}]}}`
	for _, tc := range zeroChargeCases {
		t.Run(tc.name, func(t *testing.T) {
			mode.Store(tc.mode)
			req := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(genBody))
			req.Header.Set("X-Idempotency-Key", "casino-case-"+tc.name)
			rec := httptest.NewRecorder()
			router.ServeHTTP(rec, req)

			if rec.Code != tc.wantStatus {
				t.Fatalf("expected status %d, got %d: %s", tc.wantStatus, rec.Code, rec.Body.String())
			}
			if rec.Header().Get("X-Dante-Quota-Charged") != "0" {
				t.Fatalf("expected X-Dante-Quota-Charged: 0, got %q", rec.Header().Get("X-Dante-Quota-Charged"))
			}
			if strings.Contains(rec.Body.String(), apiKey) {
				t.Fatalf("response leaked GEMINI_API_KEY: %s", rec.Body.String())
			}
			if tc.mode == "upstream_429" && rec.Header().Get("Retry-After") != "12" {
				t.Fatalf("expected Retry-After: 12, got %q", rec.Header().Get("Retry-After"))
			}
		})
	}

	// Confirm 0 text units were charged across all 7 failure/blocked cases!
	genUsed, _ := store.SumActiveUnits(context.Background(), "org_casino", CurrentBillingPeriod(now), KindGenerate)
	if genUsed != 0 {
		t.Fatalf("Anti-AI-Casino violated: expected 0 text units charged, got %d", genUsed)
	}

	// Valid image response charges 1 unit AND passes base64 containing AIza... byte-for-byte untouched!
	mode.Store("ok_image")
	imgBody := `{"model":"gemini-3-pro-image","request":{"contents":[{"parts":[{"text":"thumbnail"}]}]}}`
	imgReq := httptest.NewRequest(http.MethodPost, "/v1/ai/image", strings.NewReader(imgBody))
	imgReq.Header.Set("X-Idempotency-Key", "valid-image-001")
	imgRec := httptest.NewRecorder()
	router.ServeHTTP(imgRec, imgReq)
	if imgRec.Code != http.StatusOK {
		t.Fatalf("expected 200 for studio image call, got %d: %s", imgRec.Code, imgRec.Body.String())
	}
	if imgRec.Header().Get("X-Dante-Quota-Charged") != "1" {
		t.Fatalf("expected X-Dante-Quota-Charged: 1, got %q", imgRec.Header().Get("X-Dante-Quota-Charged"))
	}
	if imgRec.Body.String() != rawBase64WithAIza {
		t.Fatalf("2xx image response bytes were altered! got %q want %q", imgRec.Body.String(), rawBase64WithAIza)
	}
}

func TestStudioGatingNDAPolicyAllowlistsAndSizeCaps(t *testing.T) {
	var upstreamCalled atomic.Int32
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		upstreamCalled.Add(1)
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(bytes.Repeat([]byte("x"), 2048))
	}))
	defer upstream.Close()

	store := NewMemoryQuotaStore()

	// 1. Enterprise NDA AllowHostedAI == false -> 403 + X-Dante-Quota-Charged: 0.
	ndaHandler := NewHandler(Config{
		GeminiAPIKey:    "AIzaSyTestSecretKeyForUnitTests12345",
		UpstreamBaseURL: upstream.URL,
		QuotaStore:      store,
		ExtractPrincipal: makePrincipalExtractor(PrincipalInfo{
			UserID:        "u_nda",
			OrgID:         "org_nda",
			Tier:          TierEnterprise,
			AllowHostedAI: false,
		}),
	})
	ndaRouter := mux.NewRouter()
	ndaHandler.RegisterRoutes(ndaRouter)

	req := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"hi"}]}]}}`))
	rec := httptest.NewRecorder()
	ndaRouter.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden || rec.Header().Get("X-Dante-Quota-Charged") != "0" {
		t.Fatalf("expected 403/0 for NDA AllowHostedAI=false, got %d charged=%q", rec.Code, rec.Header().Get("X-Dante-Quota-Charged"))
	}

	// 2. Pro tier requesting Studio-only models -> 403 + X-Dante-Quota-Charged: 0.
	proHandler := NewHandler(Config{
		GeminiAPIKey:             "AIzaSyTestSecretKeyForUnitTests12345",
		UpstreamBaseURL:          upstream.URL,
		QuotaStore:               store,
		MaxGenerateBodyBytes:     512,
		MaxGenerateResponseBytes: 512,
		ExtractPrincipal: makePrincipalExtractor(PrincipalInfo{
			UserID:        "u_pro",
			OrgID:         "org_pro",
			Tier:          TierPro,
			AllowHostedAI: true,
		}),
	})
	proRouter := mux.NewRouter()
	proHandler.RegisterRoutes(proRouter)

	for _, tc := range []struct {
		path  string
		model string
	}{
		{"/v1/ai/generate", "gemini-4-carbon"},
		{"/v1/ai/image", "gemini-3-pro-image"},
	} {
		body := fmt.Sprintf(`{"model":%q,"request":{"contents":[{"parts":[{"text":"hi"}]}]}}`, tc.model)
		r := httptest.NewRequest(http.MethodPost, tc.path, strings.NewReader(body))
		w := httptest.NewRecorder()
		proRouter.ServeHTTP(w, r)
		if w.Code != http.StatusForbidden || w.Header().Get("X-Dante-Quota-Charged") != "0" {
			t.Fatalf("model %s on pro tier: expected 403/0, got %d charged=%q", tc.model, w.Code, w.Header().Get("X-Dante-Quota-Charged"))
		}
	}

	// 3. Disallowed model & disallowed top-level request key -> 400.
	badModelReq := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"../evil-model","request":{"contents":[]}}`))
	w := httptest.NewRecorder()
	proRouter.ServeHTTP(w, badModelReq)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for disallowed model, got %d", w.Code)
	}

	badKeyReq := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"gemini-4-hydrogen","request":{"contents":[],"cachedContent":"evil"}}`))
	w = httptest.NewRecorder()
	proRouter.ServeHTTP(w, badKeyReq)
	if w.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for disallowed Gemini key, got %d", w.Code)
	}

	// 4. Oversized request body -> 413.
	bigReq := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", bytes.NewReader(bytes.Repeat([]byte("a"), 600)))
	w = httptest.NewRecorder()
	proRouter.ServeHTTP(w, bigReq)
	if w.Code != http.StatusRequestEntityTooLarge || w.Header().Get("X-Dante-Quota-Charged") != "0" {
		t.Fatalf("expected 413/0 for oversized request, got %d charged=%q", w.Code, w.Header().Get("X-Dante-Quota-Charged"))
	}

	if upstreamCalled.Load() != 0 {
		t.Fatalf("expected upstream never called for rejected requests, got %d calls", upstreamCalled.Load())
	}

	// 5. Oversized upstream response -> 502 and 0 units charged.
	okReq := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"hi"}]}]}}`))
	w = httptest.NewRecorder()
	proRouter.ServeHTTP(w, okReq)
	if w.Code != http.StatusBadGateway || w.Header().Get("X-Dante-Quota-Charged") != "0" {
		t.Fatalf("expected 502/0 for oversized upstream response, got %d charged=%q", w.Code, w.Header().Get("X-Dante-Quota-Charged"))
	}

	// 6. Status endpoint returns clean quota snapshot.
	statusReq := httptest.NewRequest(http.MethodGet, "/v1/ai/status", nil)
	w = httptest.NewRecorder()
	proRouter.ServeHTTP(w, statusReq)
	if w.Code != http.StatusOK {
		t.Fatalf("expected 200 from /v1/ai/status, got %d", w.Code)
	}
	var statusPayload map[string]any
	if err := json.Unmarshal(w.Body.Bytes(), &statusPayload); err != nil {
		t.Fatalf("unmarshal status: %v", err)
	}
	if statusPayload["status"] != "ready" {
		t.Fatalf("unexpected status payload: %+v", statusPayload)
	}
}

// mockSQLResult / mockPgRow / mockPgTx / mockPgDB verify PostgresQuotaStore's SQL and pg_advisory_xact_lock execution path.
type mockSQLResult int64

func (r mockSQLResult) LastInsertId() (int64, error) { return 0, nil }
func (r mockSQLResult) RowsAffected() (int64, error) { return int64(r), nil }

type mockPgRow struct {
	scanFn func(dest ...any) error
}

func (r mockPgRow) Scan(dest ...any) error { return r.scanFn(dest...) }

type mockPgTx struct {
	execSQLs  []string
	execArgs  [][]any
	committed bool
	queryStep int
}

func (tx *mockPgTx) ExecContext(_ context.Context, query string, args ...any) (sql.Result, error) {
	tx.execSQLs = append(tx.execSQLs, query)
	tx.execArgs = append(tx.execArgs, args)
	return mockSQLResult(1), nil
}

func (tx *mockPgTx) QueryRowContext(_ context.Context, _ string, _ ...any) SQLRow {
	tx.queryStep++
	if tx.queryStep == 1 {
		// First query checks existing scoped entry -> not found.
		return mockPgRow{scanFn: func(...any) error { return sql.ErrNoRows }}
	}
	// Second query sums active units -> 2 used.
	return mockPgRow{scanFn: func(dest ...any) error {
		ptr, ok := dest[0].(*int)
		if !ok {
			return errors.New("expected *int")
		}
		*ptr = 2
		return nil
	}}
}

func (tx *mockPgTx) Commit() error {
	tx.committed = true
	return nil
}

func (tx *mockPgTx) Rollback() error { return nil }

type mockPgDB struct {
	tx        *mockPgTx
	reapSQL   string
	reapCount int64
}

func (p *mockPgDB) BeginTx(_ context.Context, _ *sql.TxOptions) (SQLTx, error) { return p.tx, nil }
func (p *mockPgDB) ExecContext(_ context.Context, query string, _ ...any) (sql.Result, error) {
	p.reapSQL = query
	return mockSQLResult(p.reapCount), nil
}
func (p *mockPgDB) QueryRowContext(_ context.Context, _ string, _ ...any) SQLRow {
	return mockPgRow{scanFn: func(...any) error { return sql.ErrNoRows }}
}

func TestPostgresQuotaStoreUsesAdvisoryXactLock(t *testing.T) {
	tx := &mockPgTx{}
	db := &mockPgDB{tx: tx, reapCount: 3}
	pgStore := NewPostgresQuotaStore(db)

	now := time.Date(2026, 12, 13, 12, 0, 0, 0, time.UTC)
	out, err := pgStore.ReserveUnit(context.Background(), UsageLedgerEntry{
		OrgID:          "org_pg",
		Kind:           KindGenerate,
		IdempotencyKey: "pg-key-0001",
		UserID:         "u_pg",
		ModelID:        "gemini-4-hydrogen",
		RequestHash:    "abc123",
		BillingPeriod:  "2026-12",
		CreatedAt:      now,
	}, 5)
	if err != nil {
		t.Fatalf("PostgresQuotaStore.ReserveUnit: %v", err)
	}
	if !tx.committed {
		t.Fatalf("expected transaction to commit")
	}
	if out.Status != ReservationReserved || out.UsedUnits != 3 || out.RemainingUnits != 2 {
		t.Fatalf("unexpected postgres reservation outcome: %+v", out)
	}
	if len(tx.execSQLs) < 2 || !strings.Contains(tx.execSQLs[0], "pg_advisory_xact_lock") {
		t.Fatalf("expected pg_advisory_xact_lock as first statement in tx, got %v", tx.execSQLs)
	}
	if len(tx.execArgs[0]) != 1 || tx.execArgs[0][0] != "org_pg:generate" {
		t.Fatalf("unexpected advisory lock key args: %v", tx.execArgs[0])
	}

	reaped, err := pgStore.ReapStalePending(context.Background(), now.Add(-5*time.Minute))
	if err != nil || reaped != 3 {
		t.Fatalf("expected ReapStalePending=3, got %d err=%v", reaped, err)
	}
	if !strings.Contains(db.reapSQL, "state = 'released'") || !strings.Contains(db.reapSQL, "updated_at = now()") {
		t.Fatalf("expected reap SQL to release pending rows and bump updated_at, got %q", db.reapSQL)
	}

	if err := pgStore.SettleReservation(context.Background(), "org_pg", KindGenerate, "pg-key-0001", SettleOutcome{
		State:             StateCommitted,
		UnitsCharged:      1,
		HTTPStatus:        200,
		ExpectedCreatedAt: out.ReservedAt,
	}); err != nil {
		t.Fatalf("SettleReservation: %v", err)
	}
	if !strings.Contains(db.reapSQL, "updated_at = now()") || !strings.Contains(db.reapSQL, "created_at = $7") {
		t.Fatalf("expected settle SQL with updated_at and created_at guard, got %q", db.reapSQL)
	}
}

func TestAIProxyHardeningIdempotencyCandidateValidationAndSettlementGuard(t *testing.T) {
	// 1. Unified plan tier quotas ("creator_pro" canonical and "pro" alias match).
	if TierMonthlyLimit(TierCreatorPro, KindGenerate) != 300 || TierMonthlyLimit(TierPro, KindGenerate) != 300 {
		t.Fatalf("expected creator_pro and pro generate limit 300")
	}
	if TierMonthlyLimit(TierCreatorPro, KindImage) != 40 || TierMonthlyLimit(TierPro, KindImage) != 40 {
		t.Fatalf("expected creator_pro and pro image limit 40")
	}

	// 2. HasUsableGeminiCandidate rejects empty parts and blocked finish reasons.
	unusable := []string{
		`{"candidates":[{"finishReason":"STOP","content":{"parts":[{}]}}]}`,
		`{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"   \n\t "}]}}]}`,
		`{"candidates":[{"finishReason":"STOP","content":{"parts":[{"inlineData":{"mimeType":"image/png","data":""}}]}}]}`,
		`{"candidates":[{"finishReason":"RECITATION","content":{"parts":[{"text":"copied"}]}}]}`,
		`{"candidates":[{"finishReason":"IMAGE_SAFETY","content":{"parts":[{"inlineData":{"data":"abc"}}]}}]}`,
		`{"candidates":[{"finishReason":"IMAGE_PROHIBITED_CONTENT","content":{"parts":[{"inlineData":{"data":"abc"}}]}}]}`,
	}
	for _, raw := range unusable {
		if HasUsableGeminiCandidate([]byte(raw)) {
			t.Fatalf("expected unusable candidate to return false: %s", raw)
		}
	}
	usable := []string{
		`{"candidates":[{"finishReason":"STOP","content":{"parts":[{"text":"Hello"}]}}]}`,
		`{"candidates":[{"finishReason":"STOP","content":{"parts":[{"inlineData":{"mimeType":"image/png","data":"iVBORw=="}}]}}]}`,
		`{"candidates":[{"finishReason":"STOP","content":{"parts":[{"functionCall":{"name":"get_weather","args":{}}}]}}]}`,
	}
	for _, raw := range usable {
		if !HasUsableGeminiCandidate([]byte(raw)) {
			t.Fatalf("expected usable candidate to return true: %s", raw)
		}
	}

	// 3. Invalid non-empty X-Idempotency-Key MUST return 400 (never silently replaced).
	store := NewMemoryQuotaStore()
	h := NewHandler(Config{
		GeminiAPIKey:    "AIzaSyTestSecretKeyForUnitTests12345",
		UpstreamBaseURL: "http://127.0.0.1:1",
		QuotaStore:      store,
		ExtractPrincipal: makePrincipalExtractor(PrincipalInfo{
			UserID:        "u1",
			OrgID:         "org_hard",
			Tier:          TierCreatorPro,
			AllowHostedAI: true,
		}),
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	badKeyReq := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"hi"}]}]}}`))
	badKeyReq.Header.Set("X-Idempotency-Key", "bad") // < 8 chars
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, badKeyReq)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid X-Idempotency-Key, got %d: %s", rec.Code, rec.Body.String())
	}

	// 4. Upstream dial error returns generic 502 without leaking internal dial address.
	dialReq := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"hi"}]}]}}`))
	dialReq.Header.Set("X-Idempotency-Key", "dial-err-test-001")
	dialRec := httptest.NewRecorder()
	router.ServeHTTP(dialRec, dialReq)
	if dialRec.Code != http.StatusBadGateway {
		t.Fatalf("expected 502 on dial error, got %d", dialRec.Code)
	}
	if strings.Contains(dialRec.Body.String(), "127.0.0.1") || strings.Contains(dialRec.Body.String(), "connection refused") {
		t.Fatalf("502 error leaked raw internal dial details: %s", dialRec.Body.String())
	}

	// 5. Settlement guard prevents stale attempt from settling a re-created reservation.
	ctx := context.Background()
	t1 := time.Date(2026, 12, 13, 10, 0, 0, 0, time.UTC)
	t2 := t1.Add(6 * time.Minute)
	r1, err := store.ReserveUnit(ctx, UsageLedgerEntry{
		OrgID: "org_guard", Kind: KindGenerate, IdempotencyKey: "reused-key-001", BillingPeriod: "2026-12", CreatedAt: t1,
	}, 5)
	if err != nil || r1.Status != ReservationReserved {
		t.Fatalf("reserve 1 failed: %+v %v", r1, err)
	}
	_, _ = store.ReapStalePending(ctx, t1.Add(5*time.Minute))
	r2, err := store.ReserveUnit(ctx, UsageLedgerEntry{
		OrgID: "org_guard", Kind: KindGenerate, IdempotencyKey: "reused-key-001", BillingPeriod: "2026-12", CreatedAt: t2,
	}, 5)
	if err != nil || r2.Status != ReservationReserved {
		t.Fatalf("reserve 2 failed: %+v %v", r2, err)
	}
	// Stale attempt 1 tries to release -> MUST NOT clobber attempt 2!
	_ = store.SettleReservation(ctx, "org_guard", KindGenerate, "reused-key-001", SettleOutcome{
		State: StateReleased, UnitsCharged: 0, HTTPStatus: 502, ExpectedCreatedAt: r1.ReservedAt,
	})
	entry, _ := store.GetScopedEntry(ctx, "org_guard", KindGenerate, "reused-key-001")
	if entry.State != StatePending || !entry.CreatedAt.Equal(t2) {
		t.Fatalf("stale attempt clobbered newer reservation: %+v", entry)
	}
}

type flakySettleStore struct {
	*MemoryQuotaStore
	failRemaining atomic.Int32
	attempts      atomic.Int32
	sawCanceled   atomic.Bool
	onFirstSettle func()
}

func (f *flakySettleStore) SettleReservation(ctx context.Context, orgID string, kind QuotaKind, idempotencyKey string, outcome SettleOutcome) error {
	attempt := f.attempts.Add(1)
	if attempt == 1 && f.onFirstSettle != nil {
		f.onFirstSettle()
	}
	if ctx.Err() != nil {
		f.sawCanceled.Store(true)
		return ctx.Err()
	}
	if f.failRemaining.Add(-1) >= 0 {
		return errors.New("transient postgres connection reset")
	}
	return f.MemoryQuotaStore.SettleReservation(ctx, orgID, kind, idempotencyKey, outcome)
}

type uniqueViolationInsertTx struct {
	mockPgTx
}

func (tx *uniqueViolationInsertTx) ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error) {
	if strings.Contains(query, "INSERT INTO ai_usage_ledger") {
		return nil, &pgconn.PgError{Code: "23505", Message: "duplicate key value violates unique constraint"}
	}
	return tx.mockPgTx.ExecContext(ctx, query, args...)
}

type customTxPgDB struct {
	tx             SQLTx
	settleAffected int64
}

func (d *customTxPgDB) BeginTx(_ context.Context, _ *sql.TxOptions) (SQLTx, error) { return d.tx, nil }
func (d *customTxPgDB) ExecContext(_ context.Context, _ string, _ ...any) (sql.Result, error) {
	return mockSQLResult(d.settleAffected), nil
}
func (d *customTxPgDB) QueryRowContext(_ context.Context, _ string, _ ...any) SQLRow {
	return mockPgRow{scanFn: func(...any) error { return sql.ErrNoRows }}
}

func TestRound3AIProxySettlementRetryRowCountAndUnique23505(t *testing.T) {
	now := time.Date(2026, 12, 31, 23, 59, 59, 0, time.UTC)

	// 1. Postgres 23505 on insert maps cleanly to ReservationDuplicateConflict (not 503).
	dupTx := &uniqueViolationInsertTx{}
	dupDB := &customTxPgDB{tx: dupTx, settleAffected: 0}
	pgStore := NewPostgresQuotaStore(dupDB)
	out, err := pgStore.ReserveUnit(context.Background(), UsageLedgerEntry{
		OrgID:          "org_month_edge",
		Kind:           KindGenerate,
		IdempotencyKey: "month-boundary-key-01",
		BillingPeriod:  "2026-12",
		CreatedAt:      now,
	}, 5)
	if err != nil {
		t.Fatalf("expected nil error on Postgres 23505 duplicate conflict, got %v", err)
	}
	if out.Status != ReservationDuplicateConflict {
		t.Fatalf("expected ReservationDuplicateConflict on 23505, got %+v", out)
	}
	if len(dupTx.execArgs) == 0 || dupTx.execArgs[0][0] != "org_month_edge:generate" {
		t.Fatalf("expected advisory lock key without billing period, got %v", dupTx.execArgs)
	}

	// 2. PostgresQuotaStore.SettleReservation returns ErrReservationNotSettled when 0 rows affected.
	if err := pgStore.SettleReservation(context.Background(), "org_month_edge", KindGenerate, "month-boundary-key-01", SettleOutcome{
		State:        StateCommitted,
		UnitsCharged: 1,
		HTTPStatus:   200,
	}); !errors.Is(err, ErrReservationNotSettled) {
		t.Fatalf("expected ErrReservationNotSettled when 0 rows affected, got %v", err)
	}

	// 3. Handler retries transient SettleReservation errors with bounded backoff under context.WithoutCancel.
	reqCtx, cancelReq := context.WithCancel(context.Background())
	upstream := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, _ *http.Request) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(validTextResponse())
	}))
	defer upstream.Close()

	flaky := &flakySettleStore{
		MemoryQuotaStore: NewMemoryQuotaStore(),
		onFirstSettle:    cancelReq, // Cancel caller request context right as settlement begins.
	}
	flaky.failRemaining.Store(2) // fail attempts 1 & 2, succeed on attempt 3!

	h := NewHandler(Config{
		GeminiAPIKey:    "AIzaSyTestSecretKeyForUnitTests12345",
		UpstreamBaseURL: upstream.URL,
		QuotaStore:      flaky,
		ExtractPrincipal: makePrincipalExtractor(PrincipalInfo{
			UserID:        "u_retry",
			OrgID:         "org_retry_settle",
			Tier:          TierPro,
			AllowHostedAI: true,
		}),
		Now: func() time.Time { return now },
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	req := httptest.NewRequest(http.MethodPost, "/v1/ai/generate", strings.NewReader(`{"model":"gemini-4-hydrogen","request":{"contents":[{"parts":[{"text":"hi"}]}]}}`)).WithContext(reqCtx)
	req.Header.Set("X-Idempotency-Key", "settle-retry-key-001")
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, req)

	if rec.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", rec.Code, rec.Body.String())
	}
	if flaky.attempts.Load() != 3 {
		t.Fatalf("expected 3 settlement attempts (2 retries), got %d", flaky.attempts.Load())
	}
	if flaky.sawCanceled.Load() {
		t.Fatal("expected settlement retry to use context.WithoutCancel")
	}
	settled, err := flaky.GetScopedEntry(context.Background(), "org_retry_settle", KindGenerate, "settle-retry-key-001")
	if err != nil || settled == nil || settled.State != StateCommitted || settled.UnitsCharged != 1 {
		t.Fatalf("expected reservation committed after bounded retries, got %+v err=%v", settled, err)
	}
}

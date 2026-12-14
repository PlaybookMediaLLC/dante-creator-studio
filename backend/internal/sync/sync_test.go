// SPDX-License-Identifier: Apache-2.0

package sync

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	gosync "sync"
	"testing"
	"time"

	"github.com/gorilla/mux"
)

func newTestRouter(t *testing.T, principal Principal) (*mux.Router, *MemoryStore) {
	t.Helper()
	store := NewMemoryStore()
	h := NewHandler(store, func(r *http.Request) (Principal, error) {
		if r.Header.Get("X-Unauth") == "1" {
			return Principal{}, ErrUnauthorized
		}
		if ws := r.Header.Get("X-Workspace"); ws != "" {
			p := principal
			p.WorkspaceID = ws
			return p, nil
		}
		return principal, nil
	})
	router := mux.NewRouter()
	h.RegisterRoutes(router)
	return router, store
}

func doJSON(t *testing.T, router http.Handler, method, path string, body any, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if raw, ok := body.([]byte); ok {
			buf.Write(raw)
		} else if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode request body: %v", err)
		}
	}
	req := httptest.NewRequest(method, path, &buf)
	req.Header.Set("Content-Type", "application/json")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	rec := httptest.NewRecorder()
	router.ServeHTTP(rec, req)
	return rec
}

func TestSyncDeltaPullPushAndMonotonicSequence(t *testing.T) {
	router, _ := newTestRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"})
	t0 := time.Date(2026, 5, 1, 10, 0, 0, 0, time.UTC)

	push1 := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "script-1", Kind: "script", Payload: json.RawMessage(`{"title":"Intro","body":"Hello world"}`), UpdatedAt: t0, DeviceID: "mac-1"},
			{ID: "script-2", Kind: "script", Payload: json.RawMessage(`{"title":"Outro","body":"Thanks for watching"}`), UpdatedAt: t0.Add(time.Second), DeviceID: "mac-1"},
		},
	}, nil)
	if push1.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d: %s", push1.Code, push1.Body.String())
	}

	var resp1 PushResponse
	if err := json.Unmarshal(push1.Body.Bytes(), &resp1); err != nil {
		t.Fatalf("decode push1: %v", err)
	}
	if len(resp1.SavedIDs) != 2 || len(resp1.ServerWinners) != 0 || resp1.NextRevisionSeq != 2 {
		t.Fatalf("unexpected push1 response: %+v", resp1)
	}

	// Pull from since=0 returns both records in monotonic order.
	pullAll := doJSON(t, router, http.MethodGet, "/v1/sync?since=0", nil, nil)
	if pullAll.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", pullAll.Code)
	}
	var allResp PullResponse
	if err := json.Unmarshal(pullAll.Body.Bytes(), &allResp); err != nil {
		t.Fatalf("decode pullAll: %v", err)
	}
	if len(allResp.Records) != 2 || allResp.NextRevisionSeq != 2 {
		t.Fatalf("unexpected pullAll: %+v", allResp)
	}
	if allResp.Records[0].RevisionSeq != 1 || allResp.Records[1].RevisionSeq != 2 {
		t.Fatalf("expected monotonic revisionSeq 1,2 got %d,%d", allResp.Records[0].RevisionSeq, allResp.Records[1].RevisionSeq)
	}

	// Pull since=1 returns only revision 2.
	pullDelta := doJSON(t, router, http.MethodGet, "/v1/sync?since=1", nil, nil)
	var deltaResp PullResponse
	if err := json.Unmarshal(pullDelta.Body.Bytes(), &deltaResp); err != nil {
		t.Fatalf("decode pullDelta: %v", err)
	}
	if len(deltaResp.Records) != 1 || deltaResp.Records[0].ID != "script-2" {
		t.Fatalf("expected only script-2, got %+v", deltaResp.Records)
	}

	// Workspace isolation: ws-2 sees zero records from ws-1.
	pullOther := doJSON(t, router, http.MethodGet, "/v1/sync?since=0", nil, map[string]string{"X-Workspace": "ws-2"})
	var otherResp PullResponse
	if err := json.Unmarshal(pullOther.Body.Bytes(), &otherResp); err != nil {
		t.Fatalf("decode pullOther: %v", err)
	}
	if len(otherResp.Records) != 0 || otherResp.NextRevisionSeq != 0 {
		t.Fatalf("expected isolated empty workspace, got %+v", otherResp)
	}
}

func TestSyncDeterministicLWWConflictResolution(t *testing.T) {
	router, _ := newTestRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"})
	tBase := time.Date(2026, 5, 1, 12, 0, 0, 0, time.UTC)

	// Push initial record at tBase + 10s.
	res := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "script-1", Kind: "script", Payload: json.RawMessage(`{"body":"server-v2"}`), UpdatedAt: tBase.Add(10 * time.Second), DeviceID: "mac-a"},
		},
	}, nil)
	if res.Code != http.StatusOK {
		t.Fatalf("initial push failed: %d", res.Code)
	}

	// Push stale client edit (tBase + 5s) -> server wins.
	stale := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "script-1", Kind: "script", Payload: json.RawMessage(`{"body":"stale-v1"}`), UpdatedAt: tBase.Add(5 * time.Second), DeviceID: "ipad-b"},
		},
	}, nil)
	var staleResp PushResponse
	if err := json.Unmarshal(stale.Body.Bytes(), &staleResp); err != nil {
		t.Fatalf("decode stale: %v", err)
	}
	if len(staleResp.SavedIDs) != 0 || len(staleResp.ServerWinners) != 1 || staleResp.NextRevisionSeq != 1 {
		t.Fatalf("expected server winner without bumping seq, got %+v", staleResp)
	}
	if !strings.Contains(string(staleResp.ServerWinners[0].Payload), "server-v2") {
		t.Fatalf("expected server-v2 payload, got %s", string(staleResp.ServerWinners[0].Payload))
	}

	// Verify deterministic tie-breaking converges identically regardless of arrival order.
	recA := Record{ID: "tie-1", Kind: "script", Payload: json.RawMessage(`{"body":"branch-alpha"}`), UpdatedAt: tBase, DeviceID: "dev-a"}
	recB := Record{ID: "tie-1", Kind: "script", Payload: json.RawMessage(`{"body":"branch-beta"}`), UpdatedAt: tBase, DeviceID: "dev-b"}

	storeOrder1 := NewMemoryStore()
	_, _ = storeOrder1.Push(t.Context(), "ws", []Record{recA})
	_, _ = storeOrder1.Push(t.Context(), "ws", []Record{recB})
	recs1, _, _, _ := storeOrder1.Pull(t.Context(), "ws", 0, 10)

	storeOrder2 := NewMemoryStore()
	_, _ = storeOrder2.Push(t.Context(), "ws", []Record{recB})
	_, _ = storeOrder2.Push(t.Context(), "ws", []Record{recA})
	recs2, _, _, _ := storeOrder2.Pull(t.Context(), "ws", 0, 10)

	if string(recs1[0].Payload) != string(recs2[0].Payload) {
		t.Fatalf("LWW tie-break is non-deterministic: order1=%s order2=%s", recs1[0].Payload, recs2[0].Payload)
	}
}

func TestSyncSecretFirewallINV17(t *testing.T) {
	tNow := time.Date(2026, 5, 1, 14, 0, 0, 0, time.UTC)

	// Construct test credentials dynamically to avoid triggering static secret scanners in source.
	cases := []struct {
		name    string
		payload string
	}{
		{
			name:    "google_aiza_key",
			payload: fmt.Sprintf(`{"notes":"my key is %s%s"}`, "AIzaSy", "DummyTestKey1234567890abcd"),
		},
		{
			name:    "google_aiza_unicode_escaped",
			payload: fmt.Sprintf(`{"notes":"%s%s"}`, `\u0041IzaSy`, "EscapedBypass1234567890abcd"),
		},
		{
			name:    "sk_api_key",
			payload: fmt.Sprintf(`{"body":"token %s%s"}`, "sk-", "projTestSecretKey1234567890"),
		},
		{
			name:    "stripe_sk_live",
			payload: fmt.Sprintf(`{"body":"%s%s"}`, "sk_live_", "51DummyStripeKey99887766"),
		},
		{
			name:    "webhook_whsec",
			payload: fmt.Sprintf(`{"body":"%s%s"}`, "whsec_", "1234567890abcdef12345678"),
		},
		{
			name:    "bearer_header",
			payload: `{"header":"Bearer eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.test"}`,
		},
		{
			name: "pem_private_key",
			payload: fmt.Sprintf(
				`{"pem":"%s%s\nMIIEvQIBADANBgkqhkiG9w0BAQEFAASCBKcw\n%s%s"}`,
				"-----BEGIN ",
				"RSA PRIVATE KEY-----",
				"-----END ",
				"RSA PRIVATE KEY-----",
			),
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			router, store := newTestRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-sec"})
			res := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
				Records: []Record{
					{ID: "clean-sibling", Kind: "script", Payload: json.RawMessage(`{"body":"safe script text"}`), UpdatedAt: tNow},
					{ID: "secret-rec", Kind: "script", Payload: json.RawMessage(tc.payload), UpdatedAt: tNow},
				},
			}, nil)

			if res.Code != http.StatusBadRequest {
				t.Fatalf("case %s: expected 400 from INV-17 secret firewall, got %d: %s", tc.name, res.Code, res.Body.String())
			}
			if !strings.Contains(res.Body.String(), "secret_firewall_rejected") {
				t.Fatalf("case %s: expected secret_firewall_rejected error, got %s", tc.name, res.Body.String())
			}

			// Verify atomic rejection: neither the secret record nor the clean sibling was persisted.
			persisted, seq, _, err := store.Pull(t.Context(), "ws-sec", 0, 100)
			if err != nil {
				t.Fatalf("pull store: %v", err)
			}
			if len(persisted) != 0 || seq != 0 {
				t.Fatalf("case %s: expected zero persisted records after firewall block, got %d (seq=%d)", tc.name, len(persisted), seq)
			}
		})
	}
}

func TestSyncEnterpriseNDALocalOnlyEnforcement(t *testing.T) {
	router, store := newTestRouter(t, Principal{
		UserID:              "u-ent",
		WorkspaceID:         "ws-nda",
		OrgID:               "org-nda",
		EnforceLocalOnlyNDA: true,
	})
	tNow := time.Date(2026, 5, 1, 15, 0, 0, 0, time.UTC)

	// Text-only script sync is allowed under NDA.
	okRes := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "script-nda-1", Kind: "script", Payload: json.RawMessage(`{"title":"Confidential Keynote","body":"Top secret script"}`), UpdatedAt: tNow},
		},
	}, nil)
	if okRes.Code != http.StatusOK {
		t.Fatalf("expected 200 for text script under NDA, got %d: %s", okRes.Code, okRes.Body.String())
	}

	// Media and thumbnail records MUST be rejected with 403 before persisting.
	ndaBlockedCases := []Record{
		{ID: "thumb-1", Kind: "thumbnail", Payload: json.RawMessage(`{"width":1280}`), UpdatedAt: tNow},
		{ID: "media-1", Kind: "media", Payload: json.RawMessage(`{"mime":"video/mp4"}`), UpdatedAt: tNow},
		{ID: "inline-thumb", Kind: "script", Payload: json.RawMessage(`{"title":"Keynote","thumbnailData":"data:image/png;base64,iVBORw0KGgo="}`), UpdatedAt: tNow},
	}

	for _, rec := range ndaBlockedCases {
		res := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{Records: []Record{rec}}, nil)
		if res.Code != http.StatusForbidden {
			t.Fatalf("record %s: expected 403 for NDA violation, got %d: %s", rec.ID, res.Code, res.Body.String())
		}
	}

	persisted, seq, _, _ := store.Pull(t.Context(), "ws-nda", 0, 100)
	if len(persisted) != 1 || seq != 1 {
		t.Fatalf("expected only the 1 valid script persisted, got %d (seq=%d)", len(persisted), seq)
	}
}

func TestSyncBatchAndRecordLimits(t *testing.T) {
	router, _ := newTestRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-lim"})
	tNow := time.Date(2026, 5, 1, 16, 0, 0, 0, time.UTC)

	// 1. > 500 records rejected with 400.
	many := make([]Record, MaxBatchRecords+1)
	for i := range many {
		many[i] = Record{ID: fmt.Sprintf("rec-%d", i), Kind: "script", Payload: json.RawMessage(`{"n":1}`), UpdatedAt: tNow}
	}
	resMany := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{Records: many}, nil)
	if resMany.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for >500 records, got %d", resMany.Code)
	}

	// 2. Single record > 256 KiB rejected with 400.
	bigText := strings.Repeat("a", MaxRecordBytes+10)
	resBigRec := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "huge-rec", Kind: "script", Payload: json.RawMessage(fmt.Sprintf(`{"body":%q}`, bigText)), UpdatedAt: tNow},
		},
	}, nil)
	if resBigRec.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for >256KiB record, got %d: %s", resBigRec.Code, resBigRec.Body.String())
	}

	// 3. Batch > 2 MiB rejected with 413.
	oversizedBody := bytes.Repeat([]byte(" "), MaxBatchBytes+64)
	resBigBatch := doJSON(t, router, http.MethodPost, "/v1/sync", oversizedBody, nil)
	if resBigBatch.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >2MiB batch, got %d", resBigBatch.Code)
	}
}

func TestSyncConcurrentPushPullRaceSafe(t *testing.T) {
	router, _ := newTestRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-race"})
	tBase := time.Date(2026, 5, 1, 17, 0, 0, 0, time.UTC)

	var wg gosync.WaitGroup
	for g := range 8 {
		wg.Add(1)
		go func(worker int) {
			defer wg.Done()
			for i := range 20 {
				rec := Record{
					ID:        fmt.Sprintf("script-%d", i%5),
					Kind:      "script",
					Payload:   json.RawMessage(fmt.Sprintf(`{"worker":%d,"iter":%d}`, worker, i)),
					UpdatedAt: tBase.Add(time.Duration(worker*100+i) * time.Millisecond),
					DeviceID:  fmt.Sprintf("dev-%d", worker),
				}
				res := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{Records: []Record{rec}}, nil)
				if res.Code != http.StatusOK {
					t.Errorf("worker %d iter %d: unexpected status %d", worker, i, res.Code)
				}
				pull := doJSON(t, router, http.MethodGet, "/v1/sync?since=0", nil, nil)
				if pull.Code != http.StatusOK {
					t.Errorf("worker %d pull: unexpected status %d", worker, pull.Code)
				}
			}
		}(g)
	}
	wg.Wait()
}

func TestSyncKindIDKeyingFutureClockClampAndLiveNDAFailClosed(t *testing.T) {
	store := NewMemoryStore()
	fixedNow := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	h := NewHandler(store, func(_ *http.Request) (Principal, error) {
		return Principal{UserID: "u-1", WorkspaceID: "ws-1", EnforceLocalOnlyNDA: false}, nil
	})
	h.now = func() time.Time { return fixedNow }
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	// 1. Same ID with different kinds MUST NOT collide in MemoryStore.
	res := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "shared-1", Kind: "script", Payload: json.RawMessage(`{"body":"The ring bearer approached."}`), UpdatedAt: fixedNow},
			{ID: "shared-1", Kind: "take", Payload: json.RawMessage(`{"wpm":140}`), UpdatedAt: fixedNow},
		},
	}, nil)
	if res.Code != http.StatusOK {
		t.Fatalf("expected 200 for same ID different kinds, got %d: %s", res.Code, res.Body.String())
	}
	pulled, _, _, _ := store.Pull(t.Context(), "ws-1", 0, 100)
	if len(pulled) != 2 {
		t.Fatalf("expected 2 distinct (kind,id) records, got %d: %+v", len(pulled), pulled)
	}

	// 2. Far-future UpdatedAt MUST be clamped to now + MaxFutureClockSkew.
	farFuture := fixedNow.Add(365 * 24 * time.Hour)
	resClamp := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "clock-poison", Kind: "script", Payload: json.RawMessage(`{"body":"future"}`), UpdatedAt: farFuture},
		},
	}, nil)
	if resClamp.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", resClamp.Code)
	}
	pulled, _, _, _ = store.Pull(t.Context(), "ws-1", 2, 10)
	if len(pulled) != 1 || !pulled[0].UpdatedAt.Equal(fixedNow.Add(MaxFutureClockSkew)) {
		t.Fatalf("expected far-future UpdatedAt clamped to %v, got %+v", fixedNow.Add(MaxFutureClockSkew), pulled)
	}

	// 3. Underscore-prefixed secret & query API key blocked by consolidated firewall.
	for _, secretPayload := range []string{
		fmt.Sprintf(`{"note":"_%s%s"}`, "sk_live_", "51DummyStripeKey99887766"),
		`{"url":"https://api.example.com/v1?api_key=superSecretKey999"}`,
	} {
		secRes := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
			Records: []Record{{ID: "sec-1", Kind: "script", Payload: json.RawMessage(secretPayload), UpdatedAt: fixedNow}},
		}, nil)
		if secRes.Code != http.StatusBadRequest {
			t.Fatalf("expected 400 for %s, got %d", secretPayload, secRes.Code)
		}
	}

	// 4. Live NDA policy blocks media even when JWT EnforceLocalOnlyNDA == false.
	h.SetNDAPolicyChecker(func(_ context.Context, workspaceID string) (bool, error) {
		return workspaceID == "ws-1", nil
	})
	ndaRes := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{{ID: "thumb-live", Kind: "thumbnail", Payload: json.RawMessage(`{"w":1280}`), UpdatedAt: fixedNow}},
	}, nil)
	if ndaRes.Code != http.StatusForbidden {
		t.Fatalf("expected 403 when live NDA enabled, got %d", ndaRes.Code)
	}

	// 5. NDA policy store error MUST fail closed with 503.
	h.SetNDAPolicyChecker(func(_ context.Context, _ string) (bool, error) {
		return false, errors.New("db unreachable")
	})
	errRes := doJSON(t, router, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{{ID: "script-err", Kind: "script", Payload: json.RawMessage(`{"body":"ok"}`), UpdatedAt: fixedNow}},
	}, nil)
	if errRes.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 on NDA checker error, got %d", errRes.Code)
	}
}

func TestSyncPushDeleteRequiresCreatorRole(t *testing.T) {
	t0 := time.Date(2026, 8, 1, 10, 0, 0, 0, time.UTC)

	// Editor can push normal updates, but deleting ANY record in the batch fails atomically with 403.
	editorRouter, editorStore := newTestRouter(t, Principal{UserID: "u-ed", WorkspaceID: "ws-rbac", Role: "editor"})
	okPush := doJSON(t, editorRouter, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "s-1", Kind: "script", Payload: json.RawMessage(`{"body":"draft"}`), UpdatedAt: t0},
		},
	}, nil)
	if okPush.Code != http.StatusOK {
		t.Fatalf("editor non-delete push expected 200, got %d: %s", okPush.Code, okPush.Body.String())
	}

	delBlocked := doJSON(t, editorRouter, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "s-2", Kind: "script", Payload: json.RawMessage(`{"body":"other"}`), UpdatedAt: t0.Add(time.Second)},
			{ID: "s-1", Kind: "script", Payload: json.RawMessage(`{}`), UpdatedAt: t0.Add(2 * time.Second), Deleted: true},
		},
	}, nil)
	if delBlocked.Code != http.StatusForbidden {
		t.Fatalf("editor delete push expected 403, got %d: %s", delBlocked.Code, delBlocked.Body.String())
	}
	pulled, _, _, _ := editorStore.Pull(t.Context(), "ws-rbac", 0, 10)
	if len(pulled) != 1 || pulled[0].Deleted {
		t.Fatalf("blocked delete batch must not partially write or delete: %+v", pulled)
	}

	// Creator succeeds deleting records.
	creatorRouter, _ := newTestRouter(t, Principal{UserID: "u-cr", WorkspaceID: "ws-rbac", Role: "creator"})
	delOK := doJSON(t, creatorRouter, http.MethodPost, "/v1/sync", PushRequest{
		Records: []Record{
			{ID: "s-1", Kind: "script", Payload: json.RawMessage(`{}`), UpdatedAt: t0.Add(3 * time.Second), Deleted: true},
		},
	}, nil)
	if delOK.Code != http.StatusOK {
		t.Fatalf("creator delete push expected 200, got %d: %s", delOK.Code, delOK.Body.String())
	}
}

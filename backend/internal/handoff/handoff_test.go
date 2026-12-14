// SPDX-License-Identifier: Apache-2.0

package handoff

import (
	"bytes"
	"context"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"testing"
	"time"

	"github.com/gorilla/mux"
)

func testR2Config() R2Config {
	return R2Config{
		AccountID:       "acct123456",
		Bucket:          "dante-handoffs",
		AccessKeyID:     "R2ACCESSKEYEXAMPLE",
		SecretAccessKey: "R2SecretKeyExample0123456789abcdef",
		Region:          "auto",
		PresignTTL:      15 * time.Minute,
	}
}

func newTestHandoffRouter(t *testing.T, principal Principal, clock *time.Time) (*mux.Router, *Handler) {
	t.Helper()
	store := NewMemoryStore()
	h := NewHandler(store, testR2Config(), func(r *http.Request) (Principal, error) {
		if r.Header.Get("X-Unauth") == "1" {
			return Principal{}, ErrUnauthorized
		}
		p := principal
		if p.Role == "" {
			p.Role = "creator"
		}
		if role := r.Header.Get("X-Role"); role != "" {
			p.Role = role
		}
		if ws := r.Header.Get("X-Workspace"); ws != "" {
			p.WorkspaceID = ws
		}
		if r.Header.Get("X-NDA") == "1" {
			p.EnforceLocalOnlyMedia = true
		}
		return p, nil
	})
	h.now = func() time.Time { return *clock }
	router := mux.NewRouter()
	h.RegisterRoutes(router)
	return router, h
}

func doHandoffReq(t *testing.T, router http.Handler, method, path string, body any, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode body: %v", err)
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

func TestSanitizeFilenameStrictAllowlist(t *testing.T) {
	valid := []string{
		"timeline.fcpxml",
		"markers_01.edl",
		"premiere-cuts.csv",
		"captions.srt",
		"subtitles.vtt",
		"manifest.json",
		"UPPER.FCPXML",
	}
	for _, name := range valid {
		got, err := SanitizeFilename(name)
		if err != nil || got != name {
			t.Fatalf("expected %q to pass SanitizeFilename, got %q err=%v", name, got, err)
		}
	}

	rejected := []string{
		"",
		"../timeline.fcpxml",
		"dir/timeline.fcpxml",
		`dir\timeline.fcpxml`,
		"bad\x00.srt",
		"ctrl\n.srt",
		".hidden.json",
		"payload.html",
		"script.js",
		"evil.svg",
		"binary.exe",
		"clip.mp4",
		"noextension",
		".json",
		"foo..bar.json",
		" trailing.srt",
		"CON.srt",
		"NUL.json",
		"evil\u202Etxt.srt",
		string([]byte{0xff, 0xfe}) + ".json",
	}
	for _, name := range rejected {
		if got, err := SanitizeFilename(name); err == nil {
			t.Fatalf("expected %q to be rejected, but passed as %q", name, got)
		}
	}
}

func TestPresignR2GetURLSigV4Conformance(t *testing.T) {
	// Verify signing key derivation against official AWS SigV4 reference test vector
	// (20130524 / us-east-1 / s3 / aws4_request).
	derived := deriveSigV4SigningKey("wJalrXUtnFEMI/K7MDENG/bPxRfiCYEXAMPLEKEY", "20130524", "us-east-1", "s3")
	const expectedKeyHex = "dbb893acc010964918f1fd433add87c70e8b0db6be30c1fbeafefa5ec6ba8378"
	if got := hex.EncodeToString(derived); got != expectedKeyHex {
		t.Fatalf("AWS SigV4 signing key mismatch:\ngot:  %s\nwant: %s", got, expectedKeyHex)
	}

	// Verify Cloudflare R2 presigned URL generation and query-string structure.
	now := time.Date(2026, 6, 1, 12, 0, 0, 0, time.UTC)
	signed, err := PresignR2GetURL(testR2Config(), "ws-1/take-9/timeline.fcpxml", 15*time.Minute, now)
	if err != nil {
		t.Fatalf("PresignR2GetURL failed: %v", err)
	}

	u, err := url.Parse(signed)
	if err != nil {
		t.Fatalf("parse presigned URL: %v", err)
	}
	if u.Scheme != "https" || u.Host != "acct123456.r2.cloudflarestorage.com" {
		t.Fatalf("unexpected R2 URL origin: %s://%s", u.Scheme, u.Host)
	}
	if u.Path != "/dante-handoffs/ws-1/take-9/timeline.fcpxml" {
		t.Fatalf("unexpected R2 URL path: %s", u.Path)
	}

	q := u.Query()
	if q.Get("X-Amz-Algorithm") != "AWS4-HMAC-SHA256" {
		t.Fatalf("missing algorithm: %s", q.Get("X-Amz-Algorithm"))
	}
	if q.Get("X-Amz-Credential") != "R2ACCESSKEYEXAMPLE/20260601/auto/s3/aws4_request" {
		t.Fatalf("unexpected credential: %s", q.Get("X-Amz-Credential"))
	}
	if q.Get("X-Amz-Date") != "20260601T120000Z" {
		t.Fatalf("unexpected X-Amz-Date: %s", q.Get("X-Amz-Date"))
	}
	if q.Get("X-Amz-Expires") != "900" {
		t.Fatalf("unexpected X-Amz-Expires: %s", q.Get("X-Amz-Expires"))
	}
	if q.Get("X-Amz-SignedHeaders") != "host" {
		t.Fatalf("unexpected X-Amz-SignedHeaders: %s", q.Get("X-Amz-SignedHeaders"))
	}
	if len(q.Get("X-Amz-Signature")) != 64 {
		t.Fatalf("expected 64-char hex SigV4 signature, got %q", q.Get("X-Amz-Signature"))
	}

	// Deterministic output for identical inputs.
	signed2, err := PresignR2GetURL(testR2Config(), "ws-1/take-9/timeline.fcpxml", 15*time.Minute, now)
	if err != nil || signed != signed2 {
		t.Fatalf("expected deterministic SigV4 URL, got diff or err=%v", err)
	}

	// Path traversal in R2 object key must be rejected.
	if _, err := PresignR2GetURL(testR2Config(), "ws-1/../secret/timeline.fcpxml", 15*time.Minute, now); err == nil {
		t.Fatal("expected traversal object key to be rejected")
	}
}

func TestHandoffCreateZeroLoginDownloadAndRevoke(t *testing.T) {
	clock := time.Date(2026, 6, 1, 9, 0, 0, 0, time.UTC)
	router, _ := newTestHandoffRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"}, &clock)

	// Create handoff pack with inline files + R2 asset.
	createRes := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "script-10",
		ScriptTitle: "Product Demo",
		TakeID:      "take-3",
		InlineFiles: []InlineFile{
			{Filename: "captions.srt", Content: "1\n00:00:00,000 --> 00:00:02,000\nWelcome to Dante!\n"},
			{Filename: "manifest.json", Content: `{"fps":30,"takes":1}`},
		},
		R2Assets: []R2Asset{
			{Filename: "timeline.fcpxml", ObjectKey: "workspaces/ws-1/take-3/timeline.fcpxml", SizeBytes: 4096},
		},
	}, nil)
	if createRes.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", createRes.Code, createRes.Body.String())
	}

	var created CreateHandoffResponse
	if err := json.Unmarshal(createRes.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode create: %v", err)
	}
	if created.Token == "" {
		t.Fatal("expected non-empty token")
	}

	// Zero-login editor GET succeeds WITHOUT authentication.
	dlRes := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token, nil, map[string]string{"X-Unauth": "1"})
	if dlRes.Code != http.StatusOK {
		t.Fatalf("expected 200 zero-login download, got %d: %s", dlRes.Code, dlRes.Body.String())
	}
	var dl DownloadHandoffResponse
	if err := json.Unmarshal(dlRes.Body.Bytes(), &dl); err != nil {
		t.Fatalf("decode download: %v", err)
	}
	if len(dl.InlineFiles) != 2 || len(dl.R2Assets) != 1 {
		t.Fatalf("unexpected handoff contents: %+v", dl)
	}
	if !strings.Contains(dl.R2Assets[0].DownloadURL, "X-Amz-Signature=") {
		t.Fatalf("expected SigV4 presigned URL, got %q", dl.R2Assets[0].DownloadURL)
	}

	// Single inline file attachment download works.
	fileRes := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token+"?file=captions.srt", nil, map[string]string{"X-Unauth": "1"})
	if fileRes.Code != http.StatusOK || !strings.Contains(fileRes.Body.String(), "Welcome to Dante!") {
		t.Fatalf("expected captions.srt body, got %d: %s", fileRes.Code, fileRes.Body.String())
	}

	// Cross-workspace revoke MUST fail with 403.
	wrongWs := doHandoffReq(t, router, http.MethodDelete, "/v1/handoff/"+created.Token, nil, map[string]string{"X-Workspace": "ws-other"})
	if wrongWs.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for cross-workspace revoke, got %d", wrongWs.Code)
	}

	// Owner revokes handoff -> 204.
	revokeRes := doHandoffReq(t, router, http.MethodDelete, "/v1/handoff/"+created.Token, nil, nil)
	if revokeRes.Code != http.StatusNoContent {
		t.Fatalf("expected 204 on revoke, got %d", revokeRes.Code)
	}

	// Subsequent download returns 410 Gone.
	afterRevoke := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token, nil, nil)
	if afterRevoke.Code != http.StatusGone {
		t.Fatalf("expected 410 Gone after revoke, got %d", afterRevoke.Code)
	}
}

func TestHandoff30DayAutomaticExpiryReturns410Gone(t *testing.T) {
	clock := time.Date(2026, 6, 1, 9, 0, 0, 0, time.UTC)
	router, _ := newTestHandoffRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"}, &clock)

	createRes := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "script-exp",
		ScriptTitle: "Expiry Test",
		InlineFiles: []InlineFile{{Filename: "markers.edl", Content: "TITLE: EXPIRY\n"}},
	}, nil)
	var created CreateHandoffResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	// 29 days 23 hours later: still valid.
	clock = clock.Add(30*24*time.Hour - time.Hour)
	stillValid := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token, nil, nil)
	if stillValid.Code != http.StatusOK {
		t.Fatalf("expected 200 before 30-day expiry, got %d", stillValid.Code)
	}

	// Advance past 30 days -> 410 Gone.
	clock = clock.Add(2 * time.Hour)
	expired := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token, nil, nil)
	if expired.Code != http.StatusGone {
		t.Fatalf("expected 410 Gone after 30-day expiry, got %d: %s", expired.Code, expired.Body.String())
	}
}

func TestHandoffEnterpriseNDAEnforcement(t *testing.T) {
	clock := time.Date(2026, 6, 1, 9, 0, 0, 0, time.UTC)
	router, h := newTestHandoffRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"}, &clock)

	// Creation with EnforceLocalOnlyMedia == true MUST return 403.
	blocked := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-nda",
		ScriptTitle: "Secret Launch",
		InlineFiles: []InlineFile{{Filename: "captions.vtt", Content: "WEBVTT\n"}},
	}, map[string]string{"X-NDA": "1"})
	if blocked.Code != http.StatusForbidden {
		t.Fatalf("expected 403 when enforce_local_only_media=true, got %d: %s", blocked.Code, blocked.Body.String())
	}

	// Create while NDA off, then enable NDA policy -> download MUST return 403.
	okRes := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-nda-2",
		ScriptTitle: "Later NDA",
		InlineFiles: []InlineFile{{Filename: "takes.csv", Content: "take,wpm\n1,145\n"}},
	}, nil)
	var created CreateHandoffResponse
	_ = json.Unmarshal(okRes.Body.Bytes(), &created)

	h.SetNDAPolicyChecker(func(_ context.Context, workspaceID string) (bool, error) {
		return workspaceID == "ws-1", nil
	})

	blockedDL := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token, nil, nil)
	if blockedDL.Code != http.StatusForbidden {
		t.Fatalf("expected 403 on download after NDA enabled, got %d", blockedDL.Code)
	}

	// Creation MUST also fail closed with 403 when live org policy enforces NDA even if JWT says false.
	blockedCreateLive := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-nda-3",
		ScriptTitle: "Live NDA Block",
		InlineFiles: []InlineFile{{Filename: "takes.csv", Content: "take,wpm\n1,145\n"}},
	}, nil)
	if blockedCreateLive.Code != http.StatusForbidden {
		t.Fatalf("expected 403 on create when live NDA enabled, got %d", blockedCreateLive.Code)
	}

	// Store/lookup error in NDA checker MUST fail closed with 503 on both POST and GET.
	h.SetNDAPolicyChecker(func(_ context.Context, _ string) (bool, error) {
		return false, errors.New("postgres unavailable")
	})
	errCreate := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-nda-4",
		ScriptTitle: "NDA Err",
		InlineFiles: []InlineFile{{Filename: "takes.csv", Content: "take,wpm\n1,145\n"}},
	}, nil)
	if errCreate.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 on create when NDA checker errors, got %d", errCreate.Code)
	}
	errDL := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token, nil, nil)
	if errDL.Code != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 on download when NDA checker errors, got %d", errDL.Code)
	}
}

func TestHandoffInlineBundleSizeAndBadFilenameRejection(t *testing.T) {
	clock := time.Date(2026, 6, 1, 9, 0, 0, 0, time.UTC)
	router, _ := newTestHandoffRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"}, &clock)

	// Disallowed filename extension returns 400.
	badFile := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-1",
		ScriptTitle: "Bad Ext",
		InlineFiles: []InlineFile{{Filename: "evil.html", Content: "<script>alert(1)</script>"}},
	}, nil)
	if badFile.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for disallowed .html filename, got %d", badFile.Code)
	}

	// Inline bundle > 2 MiB returns 413.
	tooBig := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-big",
		ScriptTitle: "Huge Inline",
		InlineFiles: []InlineFile{{Filename: "manifest.json", Content: strings.Repeat("a", MaxInlineBundleBytes+16)}},
	}, nil)
	if tooBig.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >2MiB inline bundle, got %d: %s", tooBig.Code, tooBig.Body.String())
	}
}

func TestHandoffSecurityIDORLimitsSecretsAndTTLOverflow(t *testing.T) {
	clock := time.Date(2026, 6, 1, 9, 0, 0, 0, time.UTC)
	router, _ := newTestHandoffRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1"}, &clock)

	// 1. Cross-tenant R2 object key IDOR MUST be rejected with 403.
	for _, badKey := range []string{
		"workspaces/ws-other/take-1/timeline.fcpxml",
		"ws-1/take-1/timeline.fcpxml",
		"workspaces/ws-10/take-1/timeline.fcpxml",
	} {
		res := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
			ScriptID:    "s-idor",
			ScriptTitle: "IDOR Test",
			R2Assets:    []R2Asset{{Filename: "timeline.fcpxml", ObjectKey: badKey}},
		}, nil)
		if res.Code != http.StatusForbidden {
			t.Fatalf("objectKey %q: expected 403, got %d: %s", badKey, res.Code, res.Body.String())
		}
	}

	// 2. Cap len(R2Assets) to MaxR2Assets (64).
	manyAssets := make([]R2Asset, MaxR2Assets+1)
	for i := range manyAssets {
		manyAssets[i] = R2Asset{
			Filename:  fmt.Sprintf("file-%d.srt", i),
			ObjectKey: fmt.Sprintf("workspaces/ws-1/take-1/file-%d.srt", i),
		}
	}
	resMany := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-cap",
		ScriptTitle: "Asset Cap",
		R2Assets:    manyAssets,
	}, nil)
	if resMany.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 when r2Assets exceeds MaxR2Assets, got %d", resMany.Code)
	}

	// 3. InlineFiles content scanned for INV-17 secrets.
	secretRes := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-sec",
		ScriptTitle: "Secret Test",
		InlineFiles: []InlineFile{{
			Filename: "manifest.json",
			Content:  `{"key":"` + "AIza" + `SyD4ExampleKey1234567890abcdefghijk"}`,
		}},
	}, nil)
	if secretRes.Code != http.StatusBadRequest || !strings.Contains(secretRes.Body.String(), "secret_firewall_rejected") {
		t.Fatalf("expected 400 secret_firewall_rejected, got %d: %s", secretRes.Code, secretRes.Body.String())
	}

	// 4. TTLSeconds overflow MUST be rejected cleanly before multiplying by time.Second.
	overflowTTL := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-ttl",
		ScriptTitle: "TTL Overflow",
		TTLSeconds:  math.MaxInt64,
		InlineFiles: []InlineFile{{Filename: "manifest.json", Content: `{}`}},
	}, nil)
	if overflowTTL.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for MaxInt64 ttlSeconds, got %d: %s", overflowTTL.Code, overflowTTL.Body.String())
	}

	// 5. PresignR2GetURL lowercases host and scheme.
	upperCfg := testR2Config()
	upperCfg.Endpoint = "HTTPS://ACCT123456.R2.CloudflareStorage.COM"
	signed, err := PresignR2GetURL(upperCfg, "workspaces/ws-1/take-1/timeline.fcpxml", 15*time.Minute, clock)
	if err != nil {
		t.Fatalf("PresignR2GetURL upper host: %v", err)
	}
	if !strings.HasPrefix(signed, "https://acct123456.r2.cloudflarestorage.com/") {
		t.Fatalf("expected lowercased scheme and host in presigned URL, got %q", signed)
	}
}

func TestHandoffRBACAndFormatQueryAlias(t *testing.T) {
	clock := time.Date(2026, 8, 1, 9, 0, 0, 0, time.UTC)
	router, _ := newTestHandoffRouter(t, Principal{UserID: "u-1", WorkspaceID: "ws-1", Role: "creator"}, &clock)

	// 1. Editor cannot create handoff packs -> 403.
	edCreate := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-ed",
		ScriptTitle: "Blocked",
		InlineFiles: []InlineFile{{Filename: "timeline.fcpxml", Content: "<fcpxml/>"}},
	}, map[string]string{"X-Role": "editor"})
	if edCreate.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for editor POST /v1/handoff, got %d", edCreate.Code)
	}

	// 2. Creator creates pack with fcpxml, edl, csv, srt, vtt files.
	createRes := doHandoffReq(t, router, http.MethodPost, "/v1/handoff", CreateHandoffRequest{
		ScriptID:    "s-fmt",
		ScriptTitle: "Format Alias Test",
		InlineFiles: []InlineFile{
			{Filename: "cut.fcpxml", Content: "<fcpxml>v1</fcpxml>"},
			{Filename: "markers.edl", Content: "TITLE: MARKERS"},
			{Filename: "takes.csv", Content: "take,wpm\n1,150"},
			{Filename: "captions.srt", Content: "1\n00:00:00,000 --> 00:00:01,000\nHi"},
			{Filename: "captions.vtt", Content: "WEBVTT\n\nHi"},
		},
	}, nil)
	if createRes.Code != http.StatusCreated {
		t.Fatalf("expected 201 creating pack, got %d: %s", createRes.Code, createRes.Body.String())
	}
	var created CreateHandoffResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	// 3. ?format=<ext> serves matching inline file with Content-Disposition: attachment.
	for ext, wantBody := range map[string]string{
		"fcpxml": "<fcpxml>v1</fcpxml>",
		"edl":    "TITLE: MARKERS",
		"csv":    "take,wpm",
		"srt":    "00:00:00,000",
		"vtt":    "WEBVTT",
	} {
		res := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token+"?format="+ext, nil, map[string]string{"X-Unauth": "1"})
		if res.Code != http.StatusOK {
			t.Fatalf("?format=%s expected 200, got %d: %s", ext, res.Code, res.Body.String())
		}
		if !strings.HasPrefix(res.Header().Get("Content-Disposition"), "attachment;") {
			t.Fatalf("?format=%s expected Content-Disposition attachment, got %q", ext, res.Header().Get("Content-Disposition"))
		}
		if !strings.Contains(res.Body.String(), wantBody) {
			t.Fatalf("?format=%s body mismatch: %q", ext, res.Body.String())
		}
	}

	// Disallowed format returns 400.
	badFmt := doHandoffReq(t, router, http.MethodGet, "/v1/handoff/"+created.Token+"?format=html", nil, map[string]string{"X-Unauth": "1"})
	if badFmt.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for disallowed ?format=html, got %d", badFmt.Code)
	}

	// 4. Editor cannot revoke handoff pack -> 403; creator succeeds -> 204.
	edRevoke := doHandoffReq(t, router, http.MethodDelete, "/v1/handoff/"+created.Token, nil, map[string]string{"X-Role": "editor"})
	if edRevoke.Code != http.StatusForbidden {
		t.Fatalf("expected 403 for editor DELETE /v1/handoff, got %d", edRevoke.Code)
	}
	crRevoke := doHandoffReq(t, router, http.MethodDelete, "/v1/handoff/"+created.Token, nil, map[string]string{"X-Role": "creator"})
	if crRevoke.Code != http.StatusNoContent {
		t.Fatalf("expected 204 for creator DELETE /v1/handoff, got %d", crRevoke.Code)
	}
}

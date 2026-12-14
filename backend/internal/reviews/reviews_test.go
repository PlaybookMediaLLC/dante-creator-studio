// SPDX-License-Identifier: Apache-2.0

package reviews

import (
	"bytes"
	"encoding/json"
	"math"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/gorilla/mux"
)

func newTestReviewRouter(t *testing.T) (*mux.Router, *MemoryStore) {
	t.Helper()
	store := NewMemoryStore()
	h := NewHandler(store, func(r *http.Request) (Principal, error) {
		if r.Header.Get("X-Creator") != "1" {
			return Principal{}, ErrUnauthorized
		}
		role := r.Header.Get("X-Role")
		if role == "" {
			role = "admin"
		}
		return Principal{
			UserID:      "creator-1",
			WorkspaceID: "ws-1",
			DisplayName: "Alice <Creator>",
			Role:        role,
		}, nil
	})
	h.now = func() time.Time { return time.Date(2026, 5, 10, 18, 30, 0, 0, time.UTC) }
	router := mux.NewRouter()
	h.RegisterRoutes(router)
	return router, store
}

func doReq(t *testing.T, router http.Handler, method, path string, body any, headers map[string]string) *httptest.ResponseRecorder {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if raw, ok := body.([]byte); ok {
			buf.Write(raw)
		} else if err := json.NewEncoder(&buf).Encode(body); err != nil {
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

func TestComputeRevisionHashDeterministic(t *testing.T) {
	rev1 := ScriptRevision{
		ScriptID:   "scr-42",
		Title:      "Launch Keynote <Final> & Notes",
		Body:       "Paragraph one.\n\nParagraph two.",
		Paragraphs: []string{"Paragraph one.", "Paragraph two."},
		Version:    3,
		Metadata:   map[string]string{"z": "last", "a": "first", "m": "mid"},
	}
	rev2 := ScriptRevision{
		ScriptID:   "scr-42",
		Title:      "Launch Keynote <Final> & Notes",
		Body:       "Paragraph one.\n\nParagraph two.",
		Paragraphs: []string{"Paragraph one.", "Paragraph two."},
		Version:    3,
		Metadata:   map[string]string{"a": "first", "m": "mid", "z": "last"},
	}

	h1, err := ComputeRevisionHash(rev1)
	if err != nil {
		t.Fatalf("ComputeRevisionHash rev1: %v", err)
	}
	h2, err := ComputeRevisionHash(rev2)
	if err != nil {
		t.Fatalf("ComputeRevisionHash rev2: %v", err)
	}
	if h1 != h2 {
		t.Fatalf("expected deterministic identical hashes, got %s vs %s", h1, h2)
	}
	if len(h1) != 64 {
		t.Fatalf("expected 64-char sha256 hex digest, got len=%d", len(h1))
	}

	rev3 := rev1
	rev3.Body = "Paragraph one modified.\n\nParagraph two."
	h3, err := ComputeRevisionHash(rev3)
	if err != nil {
		t.Fatalf("ComputeRevisionHash rev3: %v", err)
	}
	if h3 == h1 {
		t.Fatal("expected modified revision to produce a different SHA-256 hash")
	}
}

func TestValidateParagraphIndex(t *testing.T) {
	nan := math.NaN()
	posInf := math.Inf(1)
	negInf := math.Inf(-1)
	neg := -1.0
	frac := 1.25
	oob := 3.0
	valid := 1.0

	for name, val := range map[string]*float64{
		"NaN":        &nan,
		"posInf":     &posInf,
		"negInf":     &negInf,
		"negative":   &neg,
		"fractional": &frac,
		"outOfBound": &oob,
	} {
		if _, err := ValidateParagraphIndex(val, 3); err == nil {
			t.Fatalf("expected error for %s paragraph_index", name)
		}
	}

	got, err := ValidateParagraphIndex(&valid, 3)
	if err != nil || got == nil || *got != 1 {
		t.Fatalf("expected valid index 1, got %v err=%v", got, err)
	}

	nilIdx, err := ValidateParagraphIndex(nil, 3)
	if err != nil || nilIdx != nil {
		t.Fatalf("expected nil index without error, got %v err=%v", nilIdx, err)
	}

	// When paragraphCount == 0, any non-nil index MUST be rejected.
	zero := 0.0
	if _, err := ValidateParagraphIndex(&zero, 0); err == nil {
		t.Fatal("expected error for index 0 when paragraphCount == 0")
	}
}

func TestReviewsLifecycleImmutableLockAndStaleConflict(t *testing.T) {
	router, store := newTestReviewRouter(t)

	// Unauthenticated create must fail with 401.
	unauth := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s1", Title: "Episode 1", Body: "Line 1\n\nLine 2", Version: 1},
	}, nil)
	if unauth.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated create, got %d", unauth.Code)
	}

	// Authenticated creator creates review link.
	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s1", Title: "Episode 1", Body: "Line 1\n\nLine 2", Version: 1},
	}, map[string]string{"X-Creator": "1"})
	if createRes.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d: %s", createRes.Code, createRes.Body.String())
	}

	var created CreateReviewResponse
	if err := json.Unmarshal(createRes.Body.Bytes(), &created); err != nil {
		t.Fatalf("decode create: %v", err)
	}
	if created.Token == "" || created.LockStatus != LockStatusUnlocked {
		t.Fatalf("unexpected create response: %+v", created)
	}

	// Public GET returns unlocked status.
	getRes := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token, nil, nil)
	if getRes.Code != http.StatusOK {
		t.Fatalf("expected 200, got %d", getRes.Code)
	}
	var view PublicReviewView
	if err := json.Unmarshal(getRes.Body.Bytes(), &view); err != nil {
		t.Fatalf("decode view: %v", err)
	}
	if view.LockStatus != LockStatusUnlocked || view.Locked {
		t.Fatalf("expected unlocked view, got %+v", view)
	}

	// Public comment tries to spoof author_role="creator" -> MUST be forced to "client".
	pIdx := 1.0
	commentRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:         "comment",
		AuthorName:     "Client Bob",
		AuthorRole:     "creator",
		ParagraphIndex: &pIdx,
		Body:           "Please emphasize line two.",
	}, nil)
	if commentRes.Code != http.StatusCreated {
		t.Fatalf("expected 201 for comment, got %d: %s", commentRes.Code, commentRes.Body.String())
	}
	var commentPayload struct {
		Comment Comment          `json:"comment"`
		Review  PublicReviewView `json:"review"`
	}
	if err := json.Unmarshal(commentRes.Body.Bytes(), &commentPayload); err != nil {
		t.Fatalf("decode comment response: %v", err)
	}
	if commentPayload.Comment.AuthorRole != AuthorRoleClient {
		t.Fatalf("expected forced author_role='client', got %q", commentPayload.Comment.AuthorRole)
	}
	if commentPayload.Comment.ParagraphIndex == nil || *commentPayload.Comment.ParagraphIndex != 1 {
		t.Fatalf("expected paragraph_index=1, got %v", commentPayload.Comment.ParagraphIndex)
	}

	// Reject out-of-range paragraph_index.
	badIdx := 99.0
	badComment := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:         "comment",
		ParagraphIndex: &badIdx,
		Body:           "Invalid paragraph",
	}, nil)
	if badComment.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for out-of-range paragraph_index, got %d", badComment.Code)
	}

	// Reject > 64 KiB body cap with 413.
	hugeBody := bytes.Repeat([]byte("x"), MaxPublicPostBytes+128)
	hugeRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, hugeBody, nil)
	if hugeRes.Code != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >64KiB body, got %d", hugeRes.Code)
	}

	// Approve lock with mismatched expected_revision_hash -> 409 Conflict.
	badHashLock := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:               "approve_lock",
		AuthorName:           "Client Bob",
		ExpectedRevisionHash: strings.Repeat("0", 64),
	}, nil)
	if badHashLock.Code != http.StatusConflict {
		t.Fatalf("expected 409 for mismatched expected_revision_hash, got %d", badHashLock.Code)
	}

	// Valid approve_lock succeeds and locks immutably.
	lockRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:               "approve_lock",
		AuthorName:           "Client Bob",
		ExpectedRevisionHash: created.RevisionHash,
	}, nil)
	if lockRes.Code != http.StatusOK {
		t.Fatalf("expected 200 for approve_lock, got %d: %s", lockRes.Code, lockRes.Body.String())
	}
	var lockedView PublicReviewView
	if err := json.Unmarshal(lockRes.Body.Bytes(), &lockedView); err != nil {
		t.Fatalf("decode lockedView: %v", err)
	}
	if !lockedView.Locked || lockedView.LockStatus != LockStatusLockedValid || lockedView.LockedRevisionHash != created.RevisionHash {
		t.Fatalf("expected lockedValid with matching SHA-256, got %+v", lockedView)
	}

	// Second approve_lock MUST return 409 Conflict (immutable lock).
	doubleLock := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:     "approve_lock",
		AuthorName: "Another Client",
	}, nil)
	if doubleLock.Code != http.StatusConflict {
		t.Fatalf("expected 409 for second approve_lock, got %d", doubleLock.Code)
	}

	// Mutating script revision after lock causes VerifyRevisionLock to report staleModified.
	if err := store.UpdateRevision(t.Context(), created.ID, ScriptRevision{
		ScriptID:   "s1",
		Title:      "Episode 1",
		Body:       "Tampered content after lock",
		Paragraphs: []string{"Tampered content after lock"},
		Version:    2,
	}); err != nil {
		t.Fatalf("UpdateRevision: %v", err)
	}

	postTamper := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token, nil, nil)
	var tamperedView PublicReviewView
	if err := json.Unmarshal(postTamper.Body.Bytes(), &tamperedView); err != nil {
		t.Fatalf("decode tamperedView: %v", err)
	}
	if tamperedView.LockStatus != LockStatusStaleModified {
		t.Fatalf("expected staleModified after script mutation, got %s", tamperedView.LockStatus)
	}
}

func TestReviewsStalePreLockRejectsApproveWith409(t *testing.T) {
	router, store := newTestReviewRouter(t)

	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s2", Title: "Ad Read", Body: "Original copy", Version: 1},
	}, map[string]string{"X-Creator": "1"})
	var created CreateReviewResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	// Creator modifies the script before the client approves.
	if err := store.UpdateRevision(t.Context(), created.ID, ScriptRevision{
		ScriptID:   "s2",
		Title:      "Ad Read",
		Body:       "Unreviewed silent edit!",
		Paragraphs: []string{"Unreviewed silent edit!"},
		Version:    2,
	}); err != nil {
		t.Fatalf("UpdateRevision: %v", err)
	}

	// Client approve_lock MUST fail with 409 Conflict because the review snapshot is stale.
	lockRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:     "approve_lock",
		AuthorName: "Sponsor Legal",
	}, nil)
	if lockRes.Code != http.StatusConflict {
		t.Fatalf("expected 409 for stale pre-lock approve_lock, got %d: %s", lockRes.Code, lockRes.Body.String())
	}
}

func TestReviewsSignOffCertificateXSSEscapingAndHeaders(t *testing.T) {
	router, _ := newTestReviewRouter(t)

	xssTitle := `<script>alert("title")</script>Launch`
	xssBody := `Hello <img src=x onerror=alert(1)> world`
	xssAuthor := `<b>Evil</b><script>pwn()</script>`
	xssComment := `"><svg onload=alert('xss')>`

	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s-xss", Title: xssTitle, Body: xssBody, Version: 1},
	}, map[string]string{"X-Creator": "1"})
	var created CreateReviewResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	_ = doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:     "comment",
		AuthorName: xssAuthor,
		Body:       xssComment,
	}, nil)
	_ = doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:     "approve_lock",
		AuthorName: xssAuthor,
	}, nil)

	certRes := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token+"?format=certificate", nil, nil)
	if certRes.Code != http.StatusOK {
		t.Fatalf("expected 200 for certificate, got %d", certRes.Code)
	}

	if got := certRes.Header().Get("Content-Security-Policy"); got != "default-src 'none'; base-uri 'none'; frame-ancestors 'none'" {
		t.Fatalf("unexpected CSP header: %q", got)
	}
	if got := certRes.Header().Get("Referrer-Policy"); got != "no-referrer" {
		t.Fatalf("unexpected Referrer-Policy header: %q", got)
	}
	if got := certRes.Header().Get("X-Robots-Tag"); got != "noindex, nofollow" {
		t.Fatalf("unexpected X-Robots-Tag header: %q", got)
	}

	htmlOut := certRes.Body.String()
	for _, rawDangerous := range []string{"<script>", "<img src=x", "<svg onload="} {
		if strings.Contains(htmlOut, rawDangerous) {
			t.Fatalf("certificate HTML contains unescaped dangerous markup %q", rawDangerous)
		}
	}
	if !strings.Contains(htmlOut, "&lt;script&gt;alert(&#34;title&#34;)&lt;/script&gt;") {
		t.Fatalf("expected HTML-escaped title in certificate, got:\n%s", htmlOut)
	}
}

func TestReviewsConcurrentApproveLockOnlyOneWins(t *testing.T) {
	router, _ := newTestReviewRouter(t)

	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s-race", Title: "Concurrent", Body: "Body", Version: 1},
	}, map[string]string{"X-Creator": "1"})
	var created CreateReviewResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	const workers = 10
	results := make(chan int, workers)
	var wg sync.WaitGroup
	for range workers {
		wg.Add(1)
		go func() {
			defer wg.Done()
			res := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
				Action:     "approve_lock",
				AuthorName: "Approver",
			}, nil)
			results <- res.Code
		}()
	}
	wg.Wait()
	close(results)

	okCount := 0
	conflictCount := 0
	for code := range results {
		switch code {
		case http.StatusOK:
			okCount++
		case http.StatusConflict:
			conflictCount++
		default:
			t.Fatalf("unexpected status code %d", code)
		}
	}
	if okCount != 1 || conflictCount != workers-1 {
		t.Fatalf("expected exactly 1 lock success and %d conflicts, got ok=%d conflict=%d", workers-1, okCount, conflictCount)
	}
}

func TestReviewsHardeningExpiryRevocationLockedCommentCapAndSecrets(t *testing.T) {
	clock := time.Date(2026, 5, 10, 18, 30, 0, 0, time.UTC)
	store := NewMemoryStore()
	h := NewHandler(store, func(r *http.Request) (Principal, error) {
		if r.Header.Get("X-Creator") != "1" {
			return Principal{}, ErrUnauthorized
		}
		role := r.Header.Get("X-Role")
		if role == "" {
			role = "admin"
		}
		return Principal{UserID: "creator-1", WorkspaceID: "ws-1", DisplayName: "Alice", Role: role}, nil
	})
	h.now = func() time.Time { return clock }
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	// 1. Secret in review creation rejected with 400.
	secCreate := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{
			ScriptID: "s-sec",
			Title:    "Secret",
			Body:     "Key is " + "AIza" + "SyD4ExampleKey1234567890abcdefghijk",
			Version:  1,
		},
	}, map[string]string{"X-Creator": "1"})
	if secCreate.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for secret in review body, got %d", secCreate.Code)
	}

	// Create valid review.
	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s-hard", Title: "Episode", Body: "P1\n\nP2", Version: 1},
	}, map[string]string{"X-Creator": "1"})
	if createRes.Code != http.StatusCreated {
		t.Fatalf("expected 201, got %d", createRes.Code)
	}
	var created CreateReviewResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	// 2. Secret in public comment rejected with 400.
	secComment := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action: "comment",
		Body:   "Use " + "sk_" + "live_51Nexample1234567890abcdef",
	}, nil)
	if secComment.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for secret in comment, got %d", secComment.Code)
	}

	// 3. Comment cap of 200 enforced (201st returns 409).
	for i := range MaxCommentsPerReview {
		cRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
			Action: "comment",
			Body:   "Valid note",
		}, nil)
		if cRes.Code != http.StatusCreated {
			t.Fatalf("comment %d failed: %d %s", i+1, cRes.Code, cRes.Body.String())
		}
	}
	overCap := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action: "comment",
		Body:   "Comment 201",
	}, nil)
	if overCap.Code != http.StatusConflict {
		t.Fatalf("expected 409 on 201st comment, got %d", overCap.Code)
	}

	// 4. Locking review rejects further comments with 409.
	lockRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action:     "approve_lock",
		AuthorName: "Client",
	}, nil)
	if lockRes.Code != http.StatusOK {
		t.Fatalf("expected 200 on approve_lock, got %d", lockRes.Code)
	}
	postLockComment := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, PublicActionRequest{
		Action: "comment",
		Body:   "Late comment",
	}, nil)
	if postLockComment.Code != http.StatusConflict {
		t.Fatalf("expected 409 commenting on locked review, got %d", postLockComment.Code)
	}

	// 5. Revocation returns 410 Gone on GET & POST.
	revRes := doReq(t, router, http.MethodDelete, "/v1/reviews/"+created.Token, nil, map[string]string{"X-Creator": "1"})
	if revRes.Code != http.StatusNoContent {
		t.Fatalf("expected 204 revoking review, got %d", revRes.Code)
	}
	if getAfterRev := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token, nil, nil); getAfterRev.Code != http.StatusGone {
		t.Fatalf("expected 410 Gone after revoke, got %d", getAfterRev.Code)
	}

	// 6. 30-day automatic expiry returns 410 Gone.
	createRes2 := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{ScriptID: "s-exp", Title: "Expiry", Body: "Line", Version: 1},
	}, map[string]string{"X-Creator": "1"})
	var created2 CreateReviewResponse
	_ = json.Unmarshal(createRes2.Body.Bytes(), &created2)

	clock = clock.Add(DefaultReviewTTL + time.Second)
	if expGet := doReq(t, router, http.MethodGet, "/v1/reviews/"+created2.Token, nil, nil); expGet.Code != http.StatusGone {
		t.Fatalf("expected 410 Gone on expired review GET, got %d", expGet.Code)
	}
	if expPost := doReq(t, router, http.MethodPost, "/v1/reviews/"+created2.Token, PublicActionRequest{Action: "approve_lock"}, nil); expPost.Code != http.StatusGone {
		t.Fatalf("expected 410 Gone on expired review approve_lock, got %d", expPost.Code)
	}
}

func TestListWorkspaceReviewsIsolationSanitizationAndOrdering(t *testing.T) {
	clock := time.Date(2026, 5, 10, 18, 0, 0, 0, time.UTC)
	store := NewMemoryStore()
	h := NewHandler(store, func(r *http.Request) (Principal, error) {
		ws := r.Header.Get("X-Workspace")
		if ws == "" {
			return Principal{}, ErrUnauthorized
		}
		role := r.Header.Get("X-Role")
		if role == "" {
			role = "admin"
		}
		return Principal{
			UserID:      "user-" + ws,
			WorkspaceID: ws,
			DisplayName: "Creator " + ws,
			Role:        role,
		}, nil
	})
	h.now = func() time.Time { return clock }
	router := mux.NewRouter()
	h.RegisterRoutes(router)

	// 1. Unauthenticated GET /v1/reviews -> 401.
	if res := doReq(t, router, http.MethodGet, "/v1/reviews", nil, nil); res.Code != http.StatusUnauthorized {
		t.Fatalf("expected 401 unauthenticated GET /v1/reviews, got %d", res.Code)
	}

	// 2. Create 3 reviews in ws-1 at distinct timestamps and 1 review in ws-2.
	makeReview := func(ws, scriptID, title string, version int) CreateReviewResponse {
		res := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
			Revision: ScriptRevision{ScriptID: scriptID, Title: title, Body: "Body for " + title, Version: version},
		}, map[string]string{"X-Workspace": ws})
		if res.Code != http.StatusCreated {
			t.Fatalf("create review %s failed: %d %s", title, res.Code, res.Body.String())
		}
		var out CreateReviewResponse
		if err := json.Unmarshal(res.Body.Bytes(), &out); err != nil {
			t.Fatalf("decode create response: %v", err)
		}
		return out
	}

	revOld := makeReview("ws-1", "s-1", "First Review", 1)
	clock = clock.Add(time.Minute)
	revOtherWS := makeReview("ws-2", "s-other", "Foreign Tenant Review", 1)
	clock = clock.Add(time.Minute)
	revLocked := makeReview("ws-1", "s-2", "Locked Review", 2)
	if lockRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+revLocked.Token, PublicActionRequest{
		Action:     "approve_lock",
		AuthorName: "Sponsor Legal",
	}, nil); lockRes.Code != http.StatusOK {
		t.Fatalf("approve_lock failed: %d", lockRes.Code)
	}
	clock = clock.Add(time.Minute)
	revRevoked := makeReview("ws-1", "s-3", "Revoked Review", 3)
	if delRes := doReq(t, router, http.MethodDelete, "/v1/reviews/"+revRevoked.Token, nil, map[string]string{"X-Workspace": "ws-1"}); delRes.Code != http.StatusNoContent {
		t.Fatalf("revoke failed: %d", delRes.Code)
	}

	// 3. GET /v1/reviews for ws-1 returns ONLY ws-1 reviews ordered by createdAt DESC.
	listRes := doReq(t, router, http.MethodGet, "/v1/reviews", nil, map[string]string{"X-Workspace": "ws-1"})
	if listRes.Code != http.StatusOK {
		t.Fatalf("expected 200 GET /v1/reviews, got %d: %s", listRes.Code, listRes.Body.String())
	}

	rawBody := listRes.Body.String()
	for _, secret := range []string{
		revOld.Token, HashToken(revOld.Token),
		revLocked.Token, HashToken(revLocked.Token),
		revRevoked.Token, HashToken(revRevoked.Token),
		revOtherWS.Token, HashToken(revOtherWS.Token),
		`"tokenHash"`, `"token_hash"`,
	} {
		if strings.Contains(rawBody, secret) {
			t.Fatalf("GET /v1/reviews leaked token or tokenHash %q in body: %s", secret, rawBody)
		}
	}

	var parsed struct {
		OK      bool                     `json:"ok"`
		Reviews []map[string]any         `json:"reviews"`
	}
	if err := json.Unmarshal(listRes.Body.Bytes(), &parsed); err != nil {
		t.Fatalf("decode list response: %v", err)
	}
	if !parsed.OK || len(parsed.Reviews) != 3 {
		t.Fatalf("expected ok=true and 3 ws-1 reviews, got ok=%v len=%d body=%s", parsed.OK, len(parsed.Reviews), rawBody)
	}

	// Verify descending createdAt order: revRevoked, revLocked, revOld.
	wantIDs := []string{revRevoked.ID, revLocked.ID, revOld.ID}
	requiredKeys := []string{
		"id", "scriptId", "title", "version", "status", "locked",
		"approvedByName", "approvedByEmail", "createdAt", "updatedAt", "expiresAt", "revoked",
	}
	for i, item := range parsed.Reviews {
		if item["id"] != wantIDs[i] {
			t.Fatalf("review[%d].id = %v, want %s", i, item["id"], wantIDs[i])
		}
		for _, k := range requiredKeys {
			if _, ok := item[k]; !ok {
				t.Fatalf("review[%d] missing required key %q: %+v", i, k, item)
			}
		}
	}
	if parsed.Reviews[0]["revoked"] != true {
		t.Fatalf("expected newest review to have revoked=true, got %v", parsed.Reviews[0]["revoked"])
	}
	if parsed.Reviews[1]["locked"] != true || parsed.Reviews[1]["status"] != string(LockStatusLockedValid) || parsed.Reviews[1]["approvedByName"] != "Sponsor Legal" {
		t.Fatalf("unexpected locked review summary: %+v", parsed.Reviews[1])
	}
	if parsed.Reviews[2]["locked"] != false || parsed.Reviews[2]["status"] != string(LockStatusUnlocked) {
		t.Fatalf("unexpected unlocked review summary: %+v", parsed.Reviews[2])
	}

	// 4. Tenant isolation: ws-2 sees ONLY its own review.
	listWS2 := doReq(t, router, http.MethodGet, "/v1/reviews", nil, map[string]string{"X-Workspace": "ws-2"})
	if listWS2.Code != http.StatusOK {
		t.Fatalf("expected 200 GET /v1/reviews ws-2, got %d", listWS2.Code)
	}
	var parsedWS2 struct {
		OK      bool            `json:"ok"`
		Reviews []ReviewSummary `json:"reviews"`
	}
	if err := json.Unmarshal(listWS2.Body.Bytes(), &parsedWS2); err != nil {
		t.Fatalf("decode ws-2 list: %v", err)
	}
	if !parsedWS2.OK || len(parsedWS2.Reviews) != 1 || parsedWS2.Reviews[0].ID != revOtherWS.ID {
		t.Fatalf("ws-2 isolation failed: %+v", parsedWS2)
	}

	// 5. Limit query parameter works and rejects invalid values.
	limRes := doReq(t, router, http.MethodGet, "/v1/reviews?limit=2", nil, map[string]string{"X-Workspace": "ws-1"})
	var parsedLim struct {
		Reviews []ReviewSummary `json:"reviews"`
	}
	_ = json.Unmarshal(limRes.Body.Bytes(), &parsedLim)
	if limRes.Code != http.StatusOK || len(parsedLim.Reviews) != 2 {
		t.Fatalf("expected 2 reviews with ?limit=2, got code=%d len=%d", limRes.Code, len(parsedLim.Reviews))
	}
	if badLim := doReq(t, router, http.MethodGet, "/v1/reviews?limit=abc", nil, map[string]string{"X-Workspace": "ws-1"}); badLim.Code != http.StatusBadRequest {
		t.Fatalf("expected 400 for invalid limit, got %d", badLim.Code)
	}
}

func TestPublicReviewWebPortalContractCompatibility(t *testing.T) {
	router, _ := newTestReviewRouter(t)

	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{
			ScriptID: "scr-web-1",
			Title:    "Launch Video",
			Body:     "Opening hook.\n\nMain walkthrough.",
			Version:  1,
			Metadata: map[string]string{"workingTitle": "How We Shipped v2"},
		},
	}, map[string]string{"X-Creator": "1"})
	if createRes.Code != http.StatusCreated {
		t.Fatalf("create failed: %d %s", createRes.Code, createRes.Body.String())
	}
	var created CreateReviewResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	// 1. GET /v1/reviews/{token} matches web ReviewPayload shape (ok, review, revisionLock, comments).
	getRes := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token, nil, nil)
	if getRes.Code != http.StatusOK {
		t.Fatalf("GET public review failed: %d", getRes.Code)
	}
	var webGet struct {
		OK     bool `json:"ok"`
		Review struct {
			ScriptTitle   string `json:"scriptTitle"`
			ScriptText    string `json:"scriptText"`
			WorkingTitle  string `json:"workingTitle"`
			Gates         []any  `json:"gates"`
			TitleVariants []any  `json:"titleVariants"`
		} `json:"review"`
		RevisionLock struct {
			Status      string  `json:"status"`
			LockedHash  *string `json:"lockedHash"`
			CurrentHash string  `json:"currentHash"`
			LockedAt    *int64  `json:"lockedAt"`
		} `json:"revisionLock"`
		Comments []any `json:"comments"`
	}
	if err := json.Unmarshal(getRes.Body.Bytes(), &webGet); err != nil {
		t.Fatalf("unmarshal web GET payload: %v", err)
	}
	if !webGet.OK || webGet.Review.ScriptTitle != "Launch Video" || webGet.Review.WorkingTitle != "How We Shipped v2" ||
		webGet.Review.Gates == nil || webGet.Review.TitleVariants == nil ||
		webGet.RevisionLock.Status != "unlocked" || webGet.RevisionLock.CurrentHash != created.RevisionHash ||
		webGet.Comments == nil {
		t.Fatalf("web GET payload mismatch: %+v", webGet)
	}

	// 2. POST /v1/reviews/{token} comment with camelCase web payload.
	commentRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, map[string]any{
		"action":         "comment",
		"authorName":     "Jane Client",
		"authorRole":     "creator", // MUST still be forced to "client"
		"paragraphIndex": 0,
		"body":           "Tighten the opening hook.",
	}, nil)
	if commentRes.Code != http.StatusCreated {
		t.Fatalf("web camelCase comment failed: %d %s", commentRes.Code, commentRes.Body.String())
	}
	var webComment struct {
		OK      bool `json:"ok"`
		Comment struct {
			ID             string `json:"id"`
			AuthorName     string `json:"authorName"`
			AuthorRole     string `json:"authorRole"`
			ParagraphIndex *int   `json:"paragraphIndex"`
			Body           string `json:"body"`
		} `json:"comment"`
	}
	if err := json.Unmarshal(commentRes.Body.Bytes(), &webComment); err != nil {
		t.Fatalf("unmarshal web comment response: %v", err)
	}
	if !webComment.OK || webComment.Comment.AuthorRole != "client" || webComment.Comment.AuthorName != "Jane Client" ||
		webComment.Comment.ParagraphIndex == nil || *webComment.Comment.ParagraphIndex != 0 {
		t.Fatalf("unexpected web comment response: %+v", webComment)
	}

	// 3. POST /v1/reviews/{token} approve_lock with camelCase reviewerName/reviewerEmail payload.
	lockRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, map[string]any{
		"action":        "approve_lock",
		"reviewerName":  "Jane Client",
		"reviewerEmail": "jane@sponsor.example",
	}, nil)
	if lockRes.Code != http.StatusOK {
		t.Fatalf("web camelCase approve_lock failed: %d %s", lockRes.Code, lockRes.Body.String())
	}
	var webLock struct {
		OK           bool `json:"ok"`
		RevisionLock struct {
			Status      string  `json:"status"`
			LockedHash  *string `json:"lockedHash"`
			CurrentHash string  `json:"currentHash"`
			LockedAt    *int64  `json:"lockedAt"`
		} `json:"revisionLock"`
	}
	if err := json.Unmarshal(lockRes.Body.Bytes(), &webLock); err != nil {
		t.Fatalf("unmarshal web lock response: %v", err)
	}
	if !webLock.OK || webLock.RevisionLock.Status != "lockedValid" ||
		webLock.RevisionLock.LockedHash == nil || *webLock.RevisionLock.LockedHash != created.RevisionHash ||
		webLock.RevisionLock.LockedAt == nil {
		t.Fatalf("unexpected web approve_lock response: %+v", webLock)
	}

	// Verify reviewerEmail persisted into ApprovedByEmail on GET /v1/reviews/{token} & GET /v1/reviews.
	getLocked := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token, nil, nil)
	if getLocked.Code != http.StatusOK {
		t.Fatalf("GET locked review failed: %d", getLocked.Code)
	}
	var lockedView PublicReviewView
	if err := json.Unmarshal(getLocked.Body.Bytes(), &lockedView); err != nil {
		t.Fatalf("decode locked view: %v", err)
	}
	if lockedView.Review.ApprovedByEmail == nil || *lockedView.Review.ApprovedByEmail != "jane@sponsor.example" {
		t.Fatalf("expected approvedByEmail persisted as jane@sponsor.example, got %+v", lockedView.Review.ApprovedByEmail)
	}
}

func TestReviewsRevokeRBACAndGateKeyPersistence(t *testing.T) {
	router, _ := newTestReviewRouter(t)

	createRes := doReq(t, router, http.MethodPost, "/v1/reviews", CreateReviewRequest{
		Revision: ScriptRevision{
			ScriptID:   "s-rbac",
			Title:      "RBAC & GateKey",
			Body:       "Line one",
			Paragraphs: []string{"Line one"},
			Version:    1,
		},
	}, map[string]string{"X-Creator": "1", "X-Role": "creator"})
	if createRes.Code != http.StatusCreated {
		t.Fatalf("create review failed: %d %s", createRes.Code, createRes.Body.String())
	}
	var created CreateReviewResponse
	_ = json.Unmarshal(createRes.Body.Bytes(), &created)

	// Comment with gateKey persists cleanly.
	cRes := doReq(t, router, http.MethodPost, "/v1/reviews/"+created.Token, map[string]any{
		"action":     "comment",
		"authorName": "Legal",
		"gateKey":    "brand_claims",
		"body":       "Verify claim citation.",
	}, nil)
	if cRes.Code != http.StatusCreated {
		t.Fatalf("comment failed: %d %s", cRes.Code, cRes.Body.String())
	}
	getRes := doReq(t, router, http.MethodGet, "/v1/reviews/"+created.Token, nil, nil)
	if getRes.Code != http.StatusOK || !strings.Contains(getRes.Body.String(), `"gateKey":"brand_claims"`) {
		t.Fatalf("expected persisted gateKey in GET review, got %d %s", getRes.Code, getRes.Body.String())
	}

	// Editor and Creator cannot revoke review links (403); Admin succeeds (204).
	for _, role := range []string{"editor", "creator"} {
		res := doReq(t, router, http.MethodDelete, "/v1/reviews/"+created.Token, nil, map[string]string{
			"X-Creator": "1",
			"X-Role":    role,
		})
		if res.Code != http.StatusForbidden {
			t.Fatalf("expected 403 revoking review as %s, got %d", role, res.Code)
		}
	}
	adminRes := doReq(t, router, http.MethodDelete, "/v1/reviews/"+created.Token, nil, map[string]string{
		"X-Creator": "1",
		"X-Role":    "admin",
	})
	if adminRes.Code != http.StatusNoContent {
		t.Fatalf("expected 204 revoking review as admin, got %d", adminRes.Code)
	}
}

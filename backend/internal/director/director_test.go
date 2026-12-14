// SPDX-License-Identifier: Apache-2.0

package director

import (
	"bytes"
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/alicebob/miniredis/v2"
	"github.com/gorilla/mux"
	"github.com/gorilla/websocket"
	"github.com/redis/go-redis/v9"
)

type testPod struct {
	hub     *Hub
	handler *Handler
	server  *httptest.Server
	wsURL   string
}

func startTestPod(t *testing.T, rdb *redis.Client, podID string) *testPod {
	t.Helper()
	hub := NewHub(rdb, podID)
	handler := NewHandler(hub, func(r *http.Request) (Principal, error) {
		if r.Header.Get("X-Host-Auth") != "1" {
			return Principal{}, ErrUnauthorized
		}
		role := r.Header.Get("X-Host-Role")
		if role == "" {
			role = "creator"
		}
		return Principal{UserID: "host-user-1", WorkspaceID: "ws-studio-1", Role: role}, nil
	})
	handler.SetClientIPExtractor(func(r *http.Request) string {
		if ip := r.Header.Get("X-Test-IP"); ip != "" {
			return ip
		}
		return defaultClientIP(r)
	})
	router := mux.NewRouter()
	handler.RegisterRoutes(router)
	srv := httptest.NewServer(router)
	t.Cleanup(func() {
		ctx, cancel := context.WithTimeout(context.Background(), 3*time.Second)
		defer cancel()
		_ = hub.Shutdown(ctx)
		srv.Close()
	})
	wsURL := "ws" + strings.TrimPrefix(srv.URL, "http")
	return &testPod{hub: hub, handler: handler, server: srv, wsURL: wsURL}
}

func httpJSON(t *testing.T, url, method string, body any, headers map[string]string) *http.Response {
	t.Helper()
	var buf bytes.Buffer
	if body != nil {
		if raw, ok := body.([]byte); ok {
			buf.Write(raw)
		} else if err := json.NewEncoder(&buf).Encode(body); err != nil {
			t.Fatalf("encode request: %v", err)
		}
	}
	req, err := http.NewRequestWithContext(t.Context(), method, url, &buf)
	if err != nil {
		t.Fatalf("new request: %v", err)
	}
	req.Header.Set("Content-Type", "application/json")
	for k, v := range headers {
		req.Header.Set(k, v)
	}
	resp, err := http.DefaultClient.Do(req)
	if err != nil {
		t.Fatalf("http %s %s: %v", method, url, err)
	}
	return resp
}

func dialWS(t *testing.T, url, bearerToken string) *websocket.Conn {
	t.Helper()
	hdr := http.Header{}
	if bearerToken != "" {
		hdr.Set("Authorization", "Bearer "+bearerToken)
	}
	conn, resp, err := websocket.DefaultDialer.DialContext(t.Context(), url, hdr)
	if resp != nil {
		_ = resp.Body.Close()
	}
	if err != nil {
		t.Fatalf("dial ws %s: %v", url, err)
	}
	t.Cleanup(func() { _ = conn.Close() })
	return conn
}

func readWireMessageOfType(t *testing.T, conn *websocket.Conn, wantType string) WireMessage {
	t.Helper()
	deadline := time.Now().Add(4 * time.Second)
	_ = conn.SetReadDeadline(deadline)
	for {
		_, raw, err := conn.ReadMessage()
		if err != nil {
			t.Fatalf("waiting for ws message type %q: %v", wantType, err)
		}
		var msg WireMessage
		if err := json.Unmarshal(raw, &msg); err != nil {
			t.Fatalf("unmarshal wire message: %v", err)
		}
		if msg.Type == wantType {
			return msg
		}
	}
}

func TestSanitizeProducerCueParity(t *testing.T) {
	// Normal cue passes.
	if got, ok := SanitizeProducerCue("  Slow   down\tplease\nnow!  "); !ok || got != "Slow down please now!" {
		t.Fatalf("unexpected normal cue result: %q ok=%v", got, ok)
	}

	// Strips SSML/XML <...> tags, [...] bracket directives, bidi overrides, and control characters.
	dirty := "<speak><break time=\"2s\"/>[PAUSE] \u202E\u2066Smile\x00 and\x07 breathe\u200F</speak>"
	if got, ok := SanitizeProducerCue(dirty); !ok || got != "Smile and breathe" {
		t.Fatalf("expected 'Smile and breathe', got %q ok=%v", got, ok)
	}

	// > 200 UTF-8 bytes rejected outright.
	if _, ok := SanitizeProducerCue(strings.Repeat("a", MaxCuePayloadUTF8Bytes+1)); ok {
		t.Fatal("expected >200 byte cue to be rejected")
	}

	// 120 Unicode rune cap enforced (within 200 UTF-8 bytes).
	longASCII := strings.Repeat("b", 150)
	got, ok := SanitizeProducerCue(longASCII)
	if !ok || len([]rune(got)) != MaxCueSpokenRunes {
		t.Fatalf("expected cue capped to %d runes, got len=%d ok=%v", MaxCueSpokenRunes, len([]rune(got)), ok)
	}

	// Markup-only or empty cue rejected.
	if _, ok := SanitizeProducerCue("<speak>[PAUSE]\u202E</speak>"); ok {
		t.Fatal("expected markup-only cue to be rejected")
	}
	if _, ok := SanitizeProducerCue("   "); ok {
		t.Fatal("expected whitespace-only cue to be rejected")
	}
}

func TestMultiPodCrossPodWebSocketExchange(t *testing.T) {
	mr := miniredis.RunT(t)
	rdbA := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	rdbB := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() {
		_ = rdbA.Close()
		_ = rdbB.Close()
	})

	podA := startTestPod(t, rdbA, "pod-a")
	podB := startTestPod(t, rdbB, "pod-b")

	// 1. macOS Host creates room on Pod A.
	createResp := httpJSON(t, podA.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "script-live-1",
		ScriptTitle: "Keynote Demo",
		InitialText: "Welcome everyone to the live keynote presentation today.",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	if createResp.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201 creating room on Pod A, got %d", createResp.StatusCode)
	}
	var room CreateRoomResult
	if err := json.NewDecoder(createResp.Body).Decode(&room); err != nil {
		t.Fatalf("decode CreateRoomResult: %v", err)
	}
	if len(room.PIN) != 6 || room.HostToken == "" {
		t.Fatalf("expected 6-digit PIN and hostToken, got %+v", room)
	}

	// 2. Remote browser producer pairs on Pod B using the 6-digit PIN created on Pod A.
	pairResp := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{
		PIN:   room.PIN,
		Label: "Producer Jane",
	}, map[string]string{"X-Test-IP": "198.51.100.20"})
	defer func() { _ = pairResp.Body.Close() }()
	if pairResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 pairing on Pod B, got %d", pairResp.StatusCode)
	}
	var paired PairResult
	if err := json.NewDecoder(pairResp.Body).Decode(&paired); err != nil {
		t.Fatalf("decode PairResult: %v", err)
	}
	if paired.ProducerToken == "" {
		t.Fatal("expected minted 256-bit producer token")
	}

	// 3. Connect Host WS to Pod A and Producer WS to Pod B.
	hostWS := dialWS(t, podA.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
	prodWS := dialWS(t, podB.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", paired.ProducerToken)

	// Drain initial state snapshots on both connections.
	_ = readWireMessageOfType(t, hostWS, "state")
	initProdState := readWireMessageOfType(t, prodWS, "state")
	if initProdState.State == nil || initProdState.State.ScriptTitle != "Keynote Demo" {
		t.Fatalf("expected initial Keynote Demo state on Pod B, got %+v", initProdState)
	}

	// 4. Live state fan-out: Host sends updateState on Pod A -> Producer receives on Pod B via Redis Pub/Sub.
	playing := true
	readChars := 17 // after "Welcome everyone "
	speed := 1.25
	if err := hostWS.WriteJSON(Command{
		Type:          "updateState",
		ReadCharCount: &readChars,
		IsPlaying:     &playing,
		Speed:         &speed,
	}); err != nil {
		t.Fatalf("host write updateState: %v", err)
	}
	liveState := readWireMessageOfType(t, prodWS, "state")
	if liveState.State == nil || !liveState.State.IsPlaying || liveState.State.ReadCharCount != 17 || liveState.State.Speed != 1.25 {
		t.Fatalf("Pod B producer did not receive live host state from Pod A: %+v", liveState.State)
	}

	// 5. Staged non-jumpy edit: Producer stages edit on Pod B -> Host receives staged_edit on Pod A without mutating live text.
	newText := "Welcome everyone to the updated keynote with live Q&A!"
	if err := prodWS.WriteJSON(Command{
		Type: "stageTextUpdate",
		Text: newText,
	}); err != nil {
		t.Fatalf("producer write stageTextUpdate: %v", err)
	}
	stagedMsg := readWireMessageOfType(t, hostWS, "staged_edit")
	if stagedMsg.StagedEdit == nil || stagedMsg.StagedEdit.ProposedText != newText {
		t.Fatalf("Pod A host did not receive staged edit from Pod B: %+v", stagedMsg)
	}
	if stagedMsg.State.ScriptText != "Welcome everyone to the live keynote presentation today." {
		t.Fatalf("live ScriptText must remain untouched while staged, got %q", stagedMsg.State.ScriptText)
	}

	// Host applies staged edit on Pod A -> Producer receives staged_edit_applied on Pod B with preserved offset 17 (zero jump!).
	if err := hostWS.WriteJSON(Command{Type: "applyStagedEdit"}); err != nil {
		t.Fatalf("host write applyStagedEdit: %v", err)
	}
	appliedMsg := readWireMessageOfType(t, prodWS, "staged_edit_applied")
	if appliedMsg.AppliedEdit == nil || appliedMsg.AppliedEdit.CommittedText != newText || appliedMsg.AppliedEdit.AnchoredReadCharCount != 17 {
		t.Fatalf("expected non-jumpy anchored offset 17, got %+v", appliedMsg.AppliedEdit)
	}

	// Stage another edit on Pod B, then discard on Pod A.
	if err := prodWS.WriteJSON(Command{Type: "stageTextUpdate", Text: "Draft to discard"}); err != nil {
		t.Fatalf("producer stage second edit: %v", err)
	}
	_ = readWireMessageOfType(t, hostWS, "staged_edit")
	if err := hostWS.WriteJSON(Command{Type: "discardStagedEdit"}); err != nil {
		t.Fatalf("host discardStagedEdit: %v", err)
	}
	discardedMsg := readWireMessageOfType(t, prodWS, "staged_edit_discarded")
	if discardedMsg.State == nil || discardedMsg.State.PendingStagedEdit != nil || discardedMsg.State.DiscardedEditCount != 1 {
		t.Fatalf("expected discarded staged edit, got %+v", discardedMsg.State)
	}

	// 6. Markers: Producer drops marker on Pod B -> Host receives marker on Pod A.
	if err := prodWS.WriteJSON(Command{Type: "dropMarker", Label: "Great take here"}); err != nil {
		t.Fatalf("producer dropMarker: %v", err)
	}
	markerMsg := readWireMessageOfType(t, hostWS, "marker")
	if markerMsg.Marker == nil || markerMsg.Marker.Label != "Great take here" || markerMsg.Marker.ReadCharCount != 17 {
		t.Fatalf("Pod A host did not receive marker from Pod B: %+v", markerMsg.Marker)
	}

	// 7. Sanitized IFB cue + 5s rate limit: Producer sends dirty cue on Pod B -> Host receives sanitized cue on Pod A.
	if err := prodWS.WriteJSON(Command{
		Type: "speakProducerCue",
		Text: "<speak>[IFB]\u202EWrap up in 30 seconds</speak>",
	}); err != nil {
		t.Fatalf("producer speakProducerCue: %v", err)
	}
	cueMsg := readWireMessageOfType(t, hostWS, "producer_cue")
	if cueMsg.Cue != "Wrap up in 30 seconds" {
		t.Fatalf("expected sanitized cue 'Wrap up in 30 seconds', got %q", cueMsg.Cue)
	}

	// Second cue immediately within 5 seconds MUST be rate-limited.
	if err := prodWS.WriteJSON(Command{
		Type:      "speakProducerCue",
		Text:      "Second cue too fast",
		RequestID: "req-fast",
	}); err != nil {
		t.Fatalf("producer second cue: %v", err)
	}
	errMsg := readWireMessageOfType(t, prodWS, "error")
	if errMsg.Error != "cue_rate_limited" {
		t.Fatalf("expected cue_rate_limited error frame, got %+v", errMsg)
	}

	// Fast-forward miniredis past 5s window -> cue succeeds again!
	mr.FastForward(6 * time.Second)
	if err := prodWS.WriteJSON(Command{
		Type: "speakProducerCue",
		Text: "Camera two ready",
	}); err != nil {
		t.Fatalf("producer third cue: %v", err)
	}
	cueMsg2 := readWireMessageOfType(t, hostWS, "producer_cue")
	if cueMsg2.Cue != "Camera two ready" {
		t.Fatalf("expected 'Camera two ready' after 5s rate-limit expiry, got %q", cueMsg2.Cue)
	}
}

func TestZeroUnauthenticatedAccessAndQueryTokenBlocked(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	pod := startTestPod(t, rdb, "pod-sec")

	createResp := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "secret-script",
		ScriptTitle: "Confidential Script",
		InitialText: "TOP_SECRET_TELEPROMPTER_COPY",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	// Unauthenticated GET /state MUST return 401 and leak ZERO script text.
	unauthGet := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/state", http.MethodGet, nil, nil)
	defer func() { _ = unauthGet.Body.Close() }()
	var rawBuf bytes.Buffer
	_, _ = rawBuf.ReadFrom(unauthGet.Body)
	if unauthGet.StatusCode != http.StatusUnauthorized || strings.Contains(rawBuf.String(), "TOP_SECRET_TELEPROMPTER_COPY") {
		t.Fatalf("unauthenticated GET leaked or returned %d: %s", unauthGet.StatusCode, rawBuf.String())
	}

	// Unauthenticated POST /command MUST return 401.
	unauthPost := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, Command{Type: "pause"}, nil)
	defer func() { _ = unauthPost.Body.Close() }()
	if unauthPost.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for unauthenticated POST command, got %d", unauthPost.StatusCode)
	}

	// Query-string token MUST be rejected per INV-17.
	queryTok := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/state?token="+room.HostToken, http.MethodGet, nil, nil)
	defer func() { _ = queryTok.Body.Close() }()
	if queryTok.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 for query-string token, got %d", queryTok.StatusCode)
	}

	// Query-string token on WS MUST be rejected with 401 per INV-17.
	_, qWSResp, qErr := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws?token="+room.HostToken, nil)
	if qWSResp != nil {
		_ = qWSResp.Body.Close()
	}
	if qErr == nil || qWSResp == nil || qWSResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on query-string WS dial, got err=%v resp=%v", qErr, qWSResp)
	}

	// Invalid Authorization header on WS upgrade MUST fail with 401 before upgrading.
	_, badHdrResp, badHdrErr := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", http.Header{
		"Authorization": {"Bearer invalid-token"},
	})
	if badHdrResp != nil {
		_ = badHdrResp.Body.Close()
	}
	if badHdrErr == nil || badHdrResp == nil || badHdrResp.StatusCode != http.StatusUnauthorized {
		t.Fatalf("expected 401 on invalid Authorization WS dial, got err=%v resp=%v", badHdrErr, badHdrResp)
	}

	// Unauthenticated browser WS upgrade enters pre-auth state: sending a non-auth frame MUST
	// close with 1008 Policy Violation and leak ZERO script content.
	wsUnauth, _, err := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", nil)
	if err != nil {
		t.Fatalf("expected browser pre-auth WS upgrade, got %v", err)
	}
	defer func() { _ = wsUnauth.Close() }()
	_ = wsUnauth.WriteJSON(map[string]string{"type": "pause"})
	_ = wsUnauth.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, msgBytes, readErr := wsUnauth.ReadMessage()
	if strings.Contains(string(msgBytes), "TOP_SECRET_TELEPROMPTER_COPY") {
		t.Fatalf("unauthenticated pre-auth WS leaked script content: %s", string(msgBytes))
	}
	var closeErr *websocket.CloseError
	if !errors.As(readErr, &closeErr) || closeErr.Code != websocket.ClosePolicyViolation {
		t.Fatalf("expected ClosePolicyViolation (1008) on non-auth first frame, got err=%v", readErr)
	}
}

func TestWebSocketHeaderAndFirstFrameBrowserAuth(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	pod := startTestPod(t, rdb, "pod-ws-auth")
	pod.handler.wsAuthTimeout = 150 * time.Millisecond

	createResp := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "ws-auth-script",
		ScriptTitle: "Browser Auth Demo",
		InitialText: "BROWSER_AUTH_SECRET_COPY",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	// 1. Native/CLI Authorization header auth still works on upgrade.
	nativeWS := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
	nativeState := readWireMessageOfType(t, nativeWS, "state")
	if nativeState.State == nil || nativeState.State.ScriptTitle != "Browser Auth Demo" {
		t.Fatalf("expected initial state over header-auth WS, got %+v", nativeState)
	}

	// 2. Browser first-frame {"type":"auth","token":"..."} authenticates and receives initial state.
	browserWS, _, err := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", nil)
	if err != nil {
		t.Fatalf("browser WS dial: %v", err)
	}
	t.Cleanup(func() { _ = browserWS.Close() })
	if err := browserWS.WriteJSON(map[string]string{
		"type":  "auth",
		"token": room.HostToken,
	}); err != nil {
		t.Fatalf("write auth frame: %v", err)
	}
	browserState := readWireMessageOfType(t, browserWS, "state")
	if browserState.State == nil || browserState.State.ScriptTitle != "Browser Auth Demo" {
		t.Fatalf("expected initial state after first-frame auth, got %+v", browserState)
	}

	// 3. Invalid token in first-frame auth closes with 1008 Policy Violation and sends zero room state.
	badAuthWS, _, err := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", nil)
	if err != nil {
		t.Fatalf("badAuthWS dial: %v", err)
	}
	t.Cleanup(func() { _ = badAuthWS.Close() })
	_ = badAuthWS.WriteJSON(map[string]string{
		"type":  "auth",
		"token": "wrong-room-token",
	})
	_ = badAuthWS.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, rawBad, badReadErr := badAuthWS.ReadMessage()
	if strings.Contains(string(rawBad), "BROWSER_AUTH_SECRET_COPY") {
		t.Fatalf("invalid first-frame auth leaked room state: %s", string(rawBad))
	}
	var badCloseErr *websocket.CloseError
	if !errors.As(badReadErr, &badCloseErr) || badCloseErr.Code != websocket.ClosePolicyViolation {
		t.Fatalf("expected 1008 ClosePolicyViolation on invalid auth token, got %v", badReadErr)
	}

	// 4. Silent pre-auth client times out after deadline with 1008 Policy Violation.
	silentWS, _, err := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", nil)
	if err != nil {
		t.Fatalf("silentWS dial: %v", err)
	}
	t.Cleanup(func() { _ = silentWS.Close() })
	_ = silentWS.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, rawSilent, silentErr := silentWS.ReadMessage()
	if strings.Contains(string(rawSilent), "BROWSER_AUTH_SECRET_COPY") {
		t.Fatalf("silent pre-auth WS leaked room state: %s", string(rawSilent))
	}
	var silentCloseErr *websocket.CloseError
	if !errors.As(silentErr, &silentCloseErr) || silentCloseErr.Code != websocket.ClosePolicyViolation {
		t.Fatalf("expected 1008 ClosePolicyViolation on auth timeout, got %v", silentErr)
	}
}

func TestPINPerIPLockoutAndCumulativeAutoRotation(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	pod := startTestPod(t, rdb, "pod-pin")

	createResp := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-pin",
		ScriptTitle: "PIN Security Test",
		InitialText: "Hello",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	// Connect Host WS so we observe pin_rotated event when cumulative failures hit 25.
	hostWS := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
	_ = readWireMessageOfType(t, hostWS, "state")

	badPIN := "000000"
	if room.PIN == badPIN {
		badPIN = "999999"
	}

	// 1. 5 failed PIN attempts from IP-1 trigger a 30s lockout.
	for i := range MaxFailedPINAttemptsPerIP {
		resp := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{PIN: badPIN}, map[string]string{"X-Test-IP": "203.0.113.10"})
		_ = resp.Body.Close()
		if i < MaxFailedPINAttemptsPerIP-1 && resp.StatusCode != http.StatusUnauthorized {
			t.Fatalf("attempt %d: expected 401, got %d", i+1, resp.StatusCode)
		}
		if i == MaxFailedPINAttemptsPerIP-1 && resp.StatusCode != http.StatusTooManyRequests {
			t.Fatalf("5th attempt: expected 429 lockout, got %d", resp.StatusCode)
		}
	}

	// Even with the CORRECT PIN, locked-out IP-1 MUST get 429 during the 30s window.
	lockedResp := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{PIN: room.PIN}, map[string]string{"X-Test-IP": "203.0.113.10"})
	_ = lockedResp.Body.Close()
	if lockedResp.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("expected 429 while IP locked out even with correct PIN, got %d", lockedResp.StatusCode)
	}

	// 2. Send 20 more bad PIN attempts across 5 other IPs (4 each -> total 25 cumulative fails) -> PIN auto-rotates!
	for ipIdx := range 5 {
		ip := fmt.Sprintf("203.0.113.%d", 20+ipIdx)
		for range 4 {
			resp := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{PIN: badPIN}, map[string]string{"X-Test-IP": ip})
			_ = resp.Body.Close()
		}
	}

	rotatedMsg := readWireMessageOfType(t, hostWS, "pin_rotated")
	if len(rotatedMsg.NewPIN) != 6 {
		t.Fatalf("expected 6-digit rotated PIN in host notification, got %+v", rotatedMsg)
	}
	currentPIN, err := pod.hub.CurrentPIN(t.Context(), room.RoomID)
	if err != nil || currentPIN != rotatedMsg.NewPIN {
		t.Fatalf("expected stored PIN %q to match rotated PIN %q (err=%v)", currentPIN, rotatedMsg.NewPIN, err)
	}

	// Fast-forward past 30s lockout -> IP-1 can now pair with the NEW rotated PIN.
	mr.FastForward(31 * time.Second)
	unlockedResp := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{PIN: currentPIN}, map[string]string{"X-Test-IP": "203.0.113.10"})
	_ = unlockedResp.Body.Close()
	if unlockedResp.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 after 30s lockout expired with rotated PIN, got %d", unlockedResp.StatusCode)
	}
}

func TestMaxFiveProducersAcrossPods(t *testing.T) {
	mr := miniredis.RunT(t)
	rdbA := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	rdbB := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() {
		_ = rdbA.Close()
		_ = rdbB.Close()
	})
	podA := startTestPod(t, rdbA, "pod-a")
	podB := startTestPod(t, rdbB, "pod-b")

	createResp := httpJSON(t, podA.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-cap",
		ScriptTitle: "Capacity Test",
		InitialText: "Hello",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	tokens := make([]string, 0, MaxProducersPerRoom)
	for i := range MaxProducersPerRoom {
		target := podA
		if i >= 3 {
			target = podB
		}
		resp := httpJSON(t, target.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{
			PIN:   room.PIN,
			Label: fmt.Sprintf("Producer %d", i+1),
		}, map[string]string{"X-Test-IP": fmt.Sprintf("198.51.100.%d", i+1)})
		var p PairResult
		_ = json.NewDecoder(resp.Body).Decode(&p)
		_ = resp.Body.Close()
		if resp.StatusCode != http.StatusOK {
			t.Fatalf("producer %d failed to pair: %d", i+1, resp.StatusCode)
		}
		tokens = append(tokens, p.ProducerToken)
	}

	// 6th producer MUST be rejected across pods with 429.
	sixth := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{
		PIN:   room.PIN,
		Label: "Producer 6",
	}, map[string]string{"X-Test-IP": "198.51.100.99"})
	_ = sixth.Body.Close()
	if sixth.StatusCode != http.StatusTooManyRequests {
		t.Fatalf("expected 429 for 6th producer, got %d", sixth.StatusCode)
	}

	// Revoking 1 producer session frees a slot so a new producer can pair.
	revoke := httpJSON(t, podA.server.URL+"/v1/director/rooms/"+room.RoomID+"/session", http.MethodDelete, nil, map[string]string{
		"Authorization": "Bearer " + tokens[0],
	})
	_ = revoke.Body.Close()
	if revoke.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 revoking producer session, got %d", revoke.StatusCode)
	}

	replacement := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{
		PIN:   room.PIN,
		Label: "Producer 6 Retry",
	}, map[string]string{"X-Test-IP": "198.51.100.99"})
	_ = replacement.Body.Close()
	if replacement.StatusCode != http.StatusOK {
		t.Fatalf("expected 200 after slot freed, got %d", replacement.StatusCode)
	}
}

func TestFrameCap64KiB(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	pod := startTestPod(t, rdb, "pod-frame")

	createResp := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-frame",
		ScriptTitle: "Frame Cap",
		InitialText: "Hello",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	// HTTP POST /command > 64 KiB -> 413.
	oversized := bytes.Repeat([]byte("a"), MaxWSFrameBytes+128)
	resp := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, oversized, map[string]string{
		"Authorization": "Bearer " + room.HostToken,
	})
	_ = resp.Body.Close()
	if resp.StatusCode != http.StatusRequestEntityTooLarge {
		t.Fatalf("expected 413 for >64KiB HTTP command, got %d", resp.StatusCode)
	}

	// WebSocket frame > 64 KiB -> connection closed by server read limit.
	ws := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
	_ = readWireMessageOfType(t, ws, "state")
	_ = ws.WriteMessage(websocket.TextMessage, bytes.Repeat([]byte("z"), MaxWSFrameBytes+512))
	_ = ws.SetReadDeadline(time.Now().Add(2 * time.Second))
	if _, _, err := ws.ReadMessage(); err == nil {
		t.Fatal("expected WebSocket read error after exceeding 64 KiB frame cap")
	}
}

func TestShutdownCleanWebSocketDrain(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })
	pod := startTestPod(t, rdb, "pod-drain")

	createResp := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-drain",
		ScriptTitle: "Drain Test",
		InitialText: "Draining cleanly",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	ws := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
	_ = readWireMessageOfType(t, ws, "state")

	ctx, cancel := context.WithTimeout(t.Context(), 3*time.Second)
	defer cancel()
	if err := pod.hub.Shutdown(ctx); err != nil {
		t.Fatalf("Shutdown returned error: %v", err)
	}

	// Connected client should observe a clean CloseGoingAway frame (or closed socket).
	_ = ws.SetReadDeadline(time.Now().Add(2 * time.Second))
	_, _, err := ws.ReadMessage()
	if err == nil {
		t.Fatal("expected WebSocket to close after Shutdown")
	}
	if closeErr, ok := err.(*websocket.CloseError); ok && closeErr.Code != websocket.CloseGoingAway {
		t.Fatalf("expected CloseGoingAway (1001), got code %d", closeErr.Code)
	}

	// Subsequent WS dials during/after shutdown receive 503 Service Unavailable.
	_, resp, dialErr := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", http.Header{
		"Authorization": {"Bearer " + room.HostToken},
	})
	if resp != nil {
		_ = resp.Body.Close()
	}
	if dialErr == nil || resp == nil || resp.StatusCode != http.StatusServiceUnavailable {
		t.Fatalf("expected 503 after Shutdown, got err=%v resp=%v", dialErr, resp)
	}
}

func TestCrossPodRevokeClosesLiveWebSocketHostOnlyStagedApplyAndCASConcurrency(t *testing.T) {
	mr := miniredis.RunT(t)
	rdbA := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	rdbB := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() {
		_ = rdbA.Close()
		_ = rdbB.Close()
	})
	podA := startTestPod(t, rdbA, "pod-a")
	podB := startTestPod(t, rdbB, "pod-b")

	createResp := httpJSON(t, podA.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-rev",
		ScriptTitle: "Revoke & CAS",
		InitialText: "Hello live studio.",
	}, map[string]string{"X-Host-Auth": "1"})
	defer func() { _ = createResp.Body.Close() }()
	var room CreateRoomResult
	_ = json.NewDecoder(createResp.Body).Decode(&room)

	pairResp := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/pair", http.MethodPost, PairRequest{
		PIN:   room.PIN,
		Label: "Producer Bob",
	}, map[string]string{"X-Test-IP": "198.51.100.77"})
	defer func() { _ = pairResp.Body.Close() }()
	var paired PairResult
	_ = json.NewDecoder(pairResp.Body).Decode(&paired)

	// Connect Producer WS to Pod B.
	prodWS := dialWS(t, podB.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", paired.ProducerToken)
	_ = readWireMessageOfType(t, prodWS, "state")

	// 1. Producer MUST be forbidden from calling applyStagedEdit or discardStagedEdit (host-only).
	stageResp := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, Command{
		Type: "stageTextUpdate",
		Text: "Updated draft",
	}, map[string]string{"Authorization": "Bearer " + paired.ProducerToken})
	_ = stageResp.Body.Close()
	if stageResp.StatusCode != http.StatusOK {
		t.Fatalf("producer stageTextUpdate failed: %d", stageResp.StatusCode)
	}
	for _, hostOnlyCmd := range []string{"applyStagedEdit", "discardStagedEdit"} {
		res := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, Command{
			Type: hostOnlyCmd,
		}, map[string]string{"Authorization": "Bearer " + paired.ProducerToken})
		_ = res.Body.Close()
		if res.StatusCode != http.StatusForbidden {
			t.Fatalf("producer %s: expected 403 Forbidden, got %d", hostOnlyCmd, res.StatusCode)
		}
	}

	// 2. Concurrent host updateState + producer dropMarker MUST NOT lose markers or staged edit (Redis WATCH/CAS).
	var wg sync.WaitGroup
	const markerCount = 15
	wg.Add(2)
	go func() {
		defer wg.Done()
		for i := range 20 {
			rc := i
			r := httpJSON(t, podA.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, Command{
				Type:          "updateState",
				ReadCharCount: &rc,
			}, map[string]string{"Authorization": "Bearer " + room.HostToken})
			_ = r.Body.Close()
		}
	}()
	go func() {
		defer wg.Done()
		for i := range markerCount {
			r := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, Command{
				Type:  "dropMarker",
				Label: fmt.Sprintf("M-%d", i),
			}, map[string]string{"Authorization": "Bearer " + paired.ProducerToken})
			_ = r.Body.Close()
		}
	}()
	wg.Wait()

	state, err := podA.hub.GetState(t.Context(), room.RoomID)
	if err != nil {
		t.Fatalf("GetState: %v", err)
	}
	if state.PendingStagedEdit == nil || state.PendingStagedEdit.ProposedText != "Updated draft" {
		t.Fatalf("concurrent telemetry clobbered PendingStagedEdit: %+v", state.PendingStagedEdit)
	}
	if len(state.Markers) != markerCount {
		t.Fatalf("concurrent telemetry lost markers: got %d, want %d", len(state.Markers), markerCount)
	}

	// 3. Revoking producer on Pod A MUST immediately close their live WebSocket on Pod B!
	revokeResp := httpJSON(t, podA.server.URL+"/v1/director/rooms/"+room.RoomID+"/session", http.MethodDelete, nil, map[string]string{
		"Authorization": "Bearer " + paired.ProducerToken,
	})
	_ = revokeResp.Body.Close()
	if revokeResp.StatusCode != http.StatusNoContent {
		t.Fatalf("expected 204 revoking producer, got %d", revokeResp.StatusCode)
	}

	_ = prodWS.SetReadDeadline(time.Now().Add(3 * time.Second))
	closed := false
	for range 50 {
		if _, _, err := prodWS.ReadMessage(); err != nil {
			closed = true
			break
		}
	}
	if !closed {
		t.Fatal("expected Pod B producer WebSocket to be closed immediately after Pod A revocation")
	}
}

func TestDirectorRBACAndINV17SecretFirewall(t *testing.T) {
	mr := miniredis.RunT(t)
	rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
	t.Cleanup(func() { _ = rdb.Close() })

	pod := startTestPod(t, rdb, "pod-sec")
	secretVal := "AIza" + "SyD4ExampleKey1234567890abcdefghijk"

	// 1. Editor role MUST be rejected with 403 on POST /v1/director/rooms.
	editorRes := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-rbac",
		ScriptTitle: "Blocked Room",
		InitialText: "Hello",
	}, map[string]string{"X-Host-Auth": "1", "X-Host-Role": "editor"})
	_ = editorRes.Body.Close()
	if editorRes.StatusCode != http.StatusForbidden {
		t.Fatalf("expected 403 for editor creating room, got %d", editorRes.StatusCode)
	}

	// 2. INV-17 secret firewall blocks CreateRoom across scriptId, scriptTitle, and initialText.
	for _, tc := range []CreateRoomRequest{
		{ScriptID: secretVal, ScriptTitle: "Title", InitialText: "Text"},
		{ScriptID: "s-1", ScriptTitle: "Title " + secretVal, InitialText: "Text"},
		{ScriptID: "s-1", ScriptTitle: "Title", InitialText: "Secret " + secretVal},
	} {
		secRes := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, tc, map[string]string{"X-Host-Auth": "1"})
		var errBody map[string]string
		_ = json.NewDecoder(secRes.Body).Decode(&errBody)
		_ = secRes.Body.Close()
		if secRes.StatusCode != http.StatusBadRequest || errBody["error"] != "secret_firewall_rejected" {
			t.Fatalf("expected 400 secret_firewall_rejected for CreateRoom %+v, got %d %+v", tc, secRes.StatusCode, errBody)
		}
	}

	// Create valid room as creator.
	okRes := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
		ScriptID:    "s-ok",
		ScriptTitle: "Clean Room",
		InitialText: "Clean intro script.",
	}, map[string]string{"X-Host-Auth": "1", "X-Host-Role": "creator"})
	if okRes.StatusCode != http.StatusCreated {
		t.Fatalf("expected 201 for creator creating room, got %d", okRes.StatusCode)
	}
	var created CreateRoomResult
	_ = json.NewDecoder(okRes.Body).Decode(&created)
	_ = okRes.Body.Close()

	// 3. INV-17 secret firewall blocks updateState, hostState, stageTextUpdate, and dropMarker.
	for _, cmd := range []Command{
		{Type: "updateState", Text: "Leaked " + secretVal},
		{Type: "hostState", ScriptTitle: "Leaked " + secretVal},
		{Type: "stageTextUpdate", Text: "Staged " + secretVal},
		{Type: "dropMarker", Label: "Marker " + secretVal},
	} {
		cmdRes := httpJSON(t, pod.server.URL+"/v1/director/rooms/"+created.RoomID+"/command", http.MethodPost, cmd, map[string]string{
			"Authorization": "Bearer " + created.HostToken,
		})
		var errBody map[string]string
		_ = json.NewDecoder(cmdRes.Body).Decode(&errBody)
		_ = cmdRes.Body.Close()
		if cmdRes.StatusCode != http.StatusBadRequest || errBody["error"] != "secret_firewall_rejected" {
			t.Fatalf("expected 400 secret_firewall_rejected for %s, got %d %+v", cmd.Type, cmdRes.StatusCode, errBody)
		}
	}
}

func TestRound3BDirectorConcurrencyAndHardening(t *testing.T) {
	t.Run("p1_3_producer_revocation_toctou_reverify_on_attach", func(t *testing.T) {
		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		t.Cleanup(func() { _ = rdb.Close() })
		pod := startTestPod(t, rdb, "pod-toctou")

		created, err := pod.hub.CreateRoom(t.Context(), "ws-1", "host-1", "s1", "TOCTOU", "Hello")
		if err != nil {
			t.Fatalf("CreateRoom: %v", err)
		}
		paired, err := pod.hub.PairWithPIN(t.Context(), created.RoomID, created.PIN, "198.51.100.1", "Producer 1")
		if err != nil {
			t.Fatalf("PairWithPIN: %v", err)
		}
		authCtx, err := pod.hub.AuthenticateBearer(t.Context(), created.RoomID, paired.ProducerToken)
		if err != nil {
			t.Fatalf("AuthenticateBearer: %v", err)
		}

		// Simulate cross-pod revocation deleting the Redis token AFTER AuthenticateBearer but BEFORE AttachWebSocket.
		if err := rdb.HDel(t.Context(), keyRoomTokens(created.RoomID), authCtx.TokenHash).Err(); err != nil {
			t.Fatalf("HDel: %v", err)
		}

		if err := pod.hub.AttachWebSocket(t.Context(), authCtx, nil); !errors.Is(err, ErrUnauthorized) {
			t.Fatalf("expected ErrUnauthorized on revoked producer AttachWebSocket, got %v", err)
		}
		if got := pod.hub.LocalConnectionCount(created.RoomID); got != 0 {
			t.Fatalf("expected revoked producer to be detached (count=0), got %d", got)
		}
	})

	t.Run("p1_4_dead_pubsub_loop_cleans_up_and_closes_clients_try_again_later", func(t *testing.T) {
		mr := miniredis.RunT(t)
		rdbA := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		rdbB := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		t.Cleanup(func() {
			_ = rdbA.Close()
			_ = rdbB.Close()
		})
		podA := startTestPod(t, rdbA, "pod-a")
		podB := startTestPod(t, rdbB, "pod-b")

		createResp := httpJSON(t, podA.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
			ScriptID:    "s-pubsub",
			ScriptTitle: "PubSub Recovery",
			InitialText: "Hello",
		}, map[string]string{"X-Host-Auth": "1"})
		var room CreateRoomResult
		_ = json.NewDecoder(createResp.Body).Decode(&room)
		_ = createResp.Body.Close()

		hostWS := dialWS(t, podA.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
		_ = readWireMessageOfType(t, hostWS, "state")

		// Force-close the underlying Redis Pub/Sub connection to simulate unexpected drop.
		podA.hub.mu.RLock()
		sub := podA.hub.roomSubs[room.RoomID]
		podA.hub.mu.RUnlock()
		if sub == nil {
			t.Fatal("expected active room subscription on podA")
		}
		_ = sub.pubsub.Close()

		// Local client MUST receive CloseTryAgainLater (1013) so it reconnects cleanly!
		_ = hostWS.SetReadDeadline(time.Now().Add(3 * time.Second))
		_, _, readErr := hostWS.ReadMessage()
		var closeErr *websocket.CloseError
		if !errors.As(readErr, &closeErr) || closeErr.Code != websocket.CloseTryAgainLater {
			t.Fatalf("expected CloseTryAgainLater (1013) on dead pubsub loop, got %v", readErr)
		}

		// Wait briefly for detach & pubsub defer cleanup, then verify h.roomSubs[roomID] is gone.
		deadline := time.Now().Add(2 * time.Second)
		for time.Now().Before(deadline) {
			podA.hub.mu.RLock()
			_, stillExists := podA.hub.roomSubs[room.RoomID]
			podA.hub.mu.RUnlock()
			if !stillExists && podA.hub.LocalConnectionCount(room.RoomID) == 0 {
				break
			}
			time.Sleep(10 * time.Millisecond)
		}
		podA.hub.mu.RLock()
		_, stillExists := podA.hub.roomSubs[room.RoomID]
		podA.hub.mu.RUnlock()
		if stillExists {
			t.Fatal("expected dead room subscription entry to be removed from h.roomSubs")
		}

		// Reconnecting client creates a fresh live Pub/Sub subscription and receives cross-pod updates from podB!
		reconnectedWS := dialWS(t, podA.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
		_ = readWireMessageOfType(t, reconnectedWS, "state")
		cmdResp := httpJSON(t, podB.server.URL+"/v1/director/rooms/"+room.RoomID+"/command", http.MethodPost, Command{
			Type:  "dropMarker",
			Label: "After PubSub Recovery",
		}, map[string]string{"Authorization": "Bearer " + room.HostToken})
		_ = cmdResp.Body.Close()
		marker := readWireMessageOfType(t, reconnectedWS, "marker")
		if marker.Marker == nil || marker.Marker.Label != "After PubSub Recovery" {
			t.Fatalf("expected cross-pod marker after pubsub reconnect, got %+v", marker)
		}
	})

	t.Run("p1_5_caps_preauth_guard_room_exists_and_shutdown_tracking", func(t *testing.T) {
		mr := miniredis.RunT(t)
		rdb := redis.NewClient(&redis.Options{Addr: mr.Addr()})
		t.Cleanup(func() { _ = rdb.Close() })
		pod := startTestPod(t, rdb, "pod-caps")

		if pod.handler.upgrader.HandshakeTimeout != wsHandshakeTimeout {
			t.Fatalf("expected HandshakeTimeout=%v, got %v", wsHandshakeTimeout, pod.handler.upgrader.HandshakeTimeout)
		}

		// 1. Unauthenticated browser WS to non-existent room MUST return HTTP 404 BEFORE TCP upgrade!
		_, notFoundResp, notFoundErr := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/does-not-exist/ws", nil)
		if notFoundResp != nil {
			_ = notFoundResp.Body.Close()
		}
		if notFoundErr == nil || notFoundResp == nil || notFoundResp.StatusCode != http.StatusNotFound {
			t.Fatalf("expected 404 before upgrade for missing room, got err=%v resp=%v", notFoundErr, notFoundResp)
		}

		createResp := httpJSON(t, pod.server.URL+"/v1/director/rooms", http.MethodPost, CreateRoomRequest{
			ScriptID:    "s-caps",
			ScriptTitle: "Caps Test",
			InitialText: "Hello",
		}, map[string]string{"X-Host-Auth": "1"})
		var room CreateRoomResult
		_ = json.NewDecoder(createResp.Body).Decode(&room)
		_ = createResp.Body.Close()

		// 2. Per-principal cap = 2: 3rd socket for the same host principal MUST close with 1008 Policy Violation.
		ws1 := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
		_ = readWireMessageOfType(t, ws1, "state")
		ws2 := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
		_ = readWireMessageOfType(t, ws2, "state")

		ws3 := dialWS(t, pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", room.HostToken)
		_ = ws3.SetReadDeadline(time.Now().Add(2 * time.Second))
		_, _, err3 := ws3.ReadMessage()
		var closeErr3 *websocket.CloseError
		if !errors.As(err3, &closeErr3) || closeErr3.Code != websocket.ClosePolicyViolation {
			t.Fatalf("expected 1008 ClosePolicyViolation on 3rd socket for same principal, got %v", err3)
		}
		if got := pod.hub.LocalConnectionCount(room.RoomID); got != maxSocketsPerPrincipal {
			t.Fatalf("expected local connection count %d, got %d", maxSocketsPerPrincipal, got)
		}

		// 3. Per-room cap = 16: filling room with 16 sockets rejects 17th with ErrRoomFull.
		dummyRoom := "room-cap-16"
		pod.hub.mu.Lock()
		pod.hub.rooms[dummyRoom] = make(map[string]*clientConn, maxSocketsPerRoom)
		for i := range maxSocketsPerRoom {
			id := fmt.Sprintf("c-%d", i)
			pod.hub.rooms[dummyRoom][id] = &clientConn{id: id, roomID: dummyRoom, principal: fmt.Sprintf("p-%d", i), done: make(chan struct{})}
		}
		pod.hub.mu.Unlock()
		if err := pod.hub.AttachWebSocket(t.Context(), AuthContext{RoomID: dummyRoom, Role: RoleHost, Principal: "p-overflow"}, nil); !errors.Is(err, ErrRoomFull) {
			t.Fatalf("expected ErrRoomFull on 17th room socket, got %v", err)
		}
		pod.hub.mu.Lock()
		delete(pod.hub.rooms, dummyRoom)
		pod.hub.mu.Unlock()

		// 4. Exhausted pre-auth WS semaphore returns HTTP 503 BEFORE upgrade!
		for range maxConcurrentPreAuthWS {
			pod.handler.preAuthSem <- struct{}{}
		}
		_, semResp, semErr := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", nil)
		if semResp != nil {
			_ = semResp.Body.Close()
		}
		for range maxConcurrentPreAuthWS {
			<-pod.handler.preAuthSem
		}
		if semErr == nil || semResp == nil || semResp.StatusCode != http.StatusServiceUnavailable {
			t.Fatalf("expected 503 when pre-auth WS semaphore is full, got err=%v resp=%v", semErr, semResp)
		}

		// 5. Pre-auth browser socket waiting on first-frame auth is tracked on hub.wg and closed immediately on Shutdown!
		pod.handler.wsAuthTimeout = 5 * time.Second
		preAuthWS, _, err := websocket.DefaultDialer.DialContext(t.Context(), pod.wsURL+"/v1/director/rooms/"+room.RoomID+"/ws", nil)
		if err != nil {
			t.Fatalf("dial pre-auth WS: %v", err)
		}
		defer func() { _ = preAuthWS.Close() }()

		// Give handler a brief moment to enter pre-auth ReadMessage.
		time.Sleep(30 * time.Millisecond)

		shutdownStart := time.Now()
		shutCtx, cancel := context.WithTimeout(t.Context(), 2*time.Second)
		defer cancel()
		if err := pod.hub.Shutdown(shutCtx); err != nil {
			t.Fatalf("Shutdown failed with pre-auth socket open: %v", err)
		}
		if elapsed := time.Since(shutdownStart); elapsed > 1500*time.Millisecond {
			t.Fatalf("Shutdown stalled waiting for pre-auth socket timeout: took %v", elapsed)
		}

		_ = preAuthWS.SetReadDeadline(time.Now().Add(2 * time.Second))
		_, _, preReadErr := preAuthWS.ReadMessage()
		if preReadErr == nil {
			t.Fatal("expected pre-auth WS to close immediately on Shutdown")
		}
		if ce, ok := preReadErr.(*websocket.CloseError); ok && ce.Code != websocket.CloseGoingAway {
			t.Fatalf("expected CloseGoingAway (1001) on pre-auth shutdown, got %d", ce.Code)
		}
	})

	t.Run("p2_slow_consumer_disconnect_and_cas_backoff_bounds", func(t *testing.T) {
		// Control frame overflow immediately closes slow consumer with CloseTryAgainLater.
		cControl := &clientConn{
			id:   "slow-ctrl",
			send: make(chan []byte, 1),
			done: make(chan struct{}),
		}
		cControl.send <- []byte(`{"type":"state"}`)
		if ok := cControl.enqueueFrame([]byte(`{"type":"command"}`), true); ok {
			t.Fatal("expected enqueueFrame to return false on full buffer")
		}
		if !cControl.isClosed() {
			t.Fatal("expected slow consumer to be closed on dropped control frame")
		}
		if code, _ := cControl.getCloseFrame(); code != websocket.CloseTryAgainLater {
			t.Fatalf("expected CloseTryAgainLater (1013), got %d", code)
		}

		// Sustained backpressure on non-critical state frames closes on maxConsecutiveSendDrops.
		cState := &clientConn{
			id:   "slow-state",
			send: make(chan []byte, 1),
			done: make(chan struct{}),
		}
		cState.send <- []byte(`{"type":"state"}`)
		for i := range maxConsecutiveSendDrops - 1 {
			cState.enqueueFrame([]byte(`{"type":"state"}`), false)
			if cState.isClosed() {
				t.Fatalf("closed too early on non-critical drop %d", i+1)
			}
		}
		cState.enqueueFrame([]byte(`{"type":"state"}`), false)
		if !cState.isClosed() {
			t.Fatal("expected slow consumer to close after sustained backpressure")
		}
		if code, _ := cState.getCloseFrame(); code != websocket.CloseTryAgainLater {
			t.Fatalf("expected CloseTryAgainLater (1013), got %d", code)
		}

		// CAS retry backoff must always remain within [2ms, 25ms].
		for attempt := range maxStateCASRetries {
			for range 20 {
				d := casRetryBackoff(attempt)
				if d < stateCASBackoffMin || d > stateCASBackoffMax {
					t.Fatalf("attempt %d: backoff %v outside [%v, %v]", attempt, d, stateCASBackoffMin, stateCASBackoffMax)
				}
			}
		}
	})
}

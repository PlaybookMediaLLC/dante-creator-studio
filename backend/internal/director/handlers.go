// SPDX-License-Identifier: Apache-2.0

package director

import (
	"bytes"
	"encoding/json"
	"errors"
	"io"
	"net"
	"net/http"
	"strings"
	"time"

	"github.com/gorilla/mux"
	"github.com/gorilla/websocket"
)

// wsFirstFrameAuthTimeout is the strict pre-auth read deadline for browser WebSocket connections
// that authenticate via a first-frame {"type":"auth","token":"..."} message.
const (
	wsFirstFrameAuthTimeout = 5 * time.Second
	wsHandshakeTimeout      = 5 * time.Second
	maxConcurrentPreAuthWS  = 64
)

// Principal identifies the authenticated host user creating a Remote Director room.
type Principal struct {
	UserID      string
	WorkspaceID string
	Role        string
}

func isCreatorOrHigher(role string) bool {
	switch strings.ToLower(strings.TrimSpace(role)) {
	case "owner", "admin", "creator":
		return true
	default:
		return false
	}
}

// PrincipalExtractor extracts the authenticated Principal from an HTTP request.
type PrincipalExtractor func(r *http.Request) (Principal, error)

// ClientIPExtractor resolves the caller IP address used for per-IP PIN brute-force lockouts.
type ClientIPExtractor func(r *http.Request) string

// CreateRoomRequest is the JSON payload for POST /v1/director/rooms.
type CreateRoomRequest struct {
	ScriptID    string `json:"scriptId"`
	ScriptTitle string `json:"scriptTitle"`
	InitialText string `json:"initialText"`
}

// PairRequest is the JSON payload for POST /v1/director/rooms/{roomID}/pair.
type PairRequest struct {
	PIN   string `json:"pin"`
	Label string `json:"label,omitempty"`
}

// Handler exposes HTTP and WebSocket endpoints for a Remote Director Hub pod.
type Handler struct {
	hub            *Hub
	principal      PrincipalExtractor
	clientIP       ClientIPExtractor
	allowedOrigins map[string]struct{}
	wsAuthTimeout  time.Duration
	preAuthSem     chan struct{}
	upgrader       websocket.Upgrader
}

// NewHandler constructs a director HTTP + WebSocket handler backed by hub.
func NewHandler(hub *Hub, extractor PrincipalExtractor) *Handler {
	h := &Handler{
		hub:           hub,
		principal:     extractor,
		clientIP:      defaultClientIP,
		wsAuthTimeout: wsFirstFrameAuthTimeout,
		preAuthSem:    make(chan struct{}, maxConcurrentPreAuthWS),
	}
	h.upgrader = websocket.Upgrader{
		HandshakeTimeout: wsHandshakeTimeout,
		ReadBufferSize:   4096,
		WriteBufferSize:  4096,
		CheckOrigin:      h.checkOrigin,
	}
	return h
}

func (h *Handler) checkOrigin(r *http.Request) bool {
	origin := strings.TrimSpace(r.Header.Get("Origin"))
	if origin == "" {
		// Native macOS/iOS clients and CLI/test dialers omit Origin.
		return true
	}
	if strings.EqualFold(origin, "https://"+r.Host) || strings.EqualFold(origin, "http://"+r.Host) {
		return true
	}
	if len(h.allowedOrigins) > 0 {
		_, ok := h.allowedOrigins[strings.ToLower(strings.TrimRight(origin, "/"))]
		return ok
	}
	return false
}

// SetAllowedOrigins configures additional exact browser Origin headers permitted to upgrade WebSockets.
func (h *Handler) SetAllowedOrigins(origins []string) {
	if len(origins) == 0 {
		h.allowedOrigins = nil
		return
	}
	m := make(map[string]struct{}, len(origins))
	for _, raw := range origins {
		norm := strings.ToLower(strings.TrimRight(strings.TrimSpace(raw), "/"))
		if norm != "" && norm != "*" {
			m[norm] = struct{}{}
		}
	}
	h.allowedOrigins = m
}

// SetClientIPExtractor overrides how client IPs are resolved (e.g., behind a trusted ingress proxy).
func (h *Handler) SetClientIPExtractor(fn ClientIPExtractor) {
	if fn != nil {
		h.clientIP = fn
	}
}

// RegisterRoutes attaches all Remote Director HTTP and WebSocket routes onto a gorilla/mux router.
func (h *Handler) RegisterRoutes(r *mux.Router) {
	r.HandleFunc("/v1/director/rooms", h.HandleCreateRoom).Methods(http.MethodPost)
	r.HandleFunc("/v1/director/rooms/{roomID}/pair", h.HandlePair).Methods(http.MethodPost)
	r.HandleFunc("/v1/director/rooms/{roomID}/state", h.HandleGetState).Methods(http.MethodGet)
	r.HandleFunc("/v1/director/rooms/{roomID}/command", h.HandlePostCommand).Methods(http.MethodPost)
	r.HandleFunc("/v1/director/rooms/{roomID}/session", h.HandleRevokeSession).Methods(http.MethodDelete)
	r.HandleFunc("/v1/director/rooms/{roomID}/ws", h.HandleWebSocket).Methods(http.MethodGet)
}

// HandleCreateRoom serves authenticated host POST /v1/director/rooms.
func (h *Handler) HandleCreateRoom(w http.ResponseWriter, r *http.Request) {
	if h.principal == nil {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}
	principal, err := h.principal(r)
	if err != nil {
		if errors.Is(err, ErrForbidden) {
			writeJSONError(w, http.StatusForbidden, "forbidden", "access denied")
			return
		}
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return
	}
	if !isCreatorOrHigher(principal.Role) {
		writeJSONError(w, http.StatusForbidden, "forbidden", "creator role or higher is required to create director rooms")
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, MaxWSFrameBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "body_too_large", "request body exceeds 64 KiB cap")
			return
		}
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read request body")
		return
	}

	var req CreateRoomRequest
	if len(bytes.TrimSpace(body)) > 0 {
		dec := json.NewDecoder(bytes.NewReader(body))
		dec.DisallowUnknownFields()
		if err := dec.Decode(&req); err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid_json", "invalid room creation payload")
			return
		}
	}

	created, err := h.hub.CreateRoom(r.Context(), principal.WorkspaceID, principal.UserID, req.ScriptID, req.ScriptTitle, req.InitialText)
	if err != nil {
		switch {
		case errors.Is(err, ErrShuttingDown):
			writeJSONError(w, http.StatusServiceUnavailable, "shutting_down", "director hub is shutting down")
		case errors.Is(err, ErrSecretDetected):
			writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "director room payload contains prohibited credential material (INV-17)")
		default:
			writeJSONError(w, http.StatusInternalServerError, "create_room_failed", "failed to create director room")
		}
		return
	}

	writeJSON(w, http.StatusCreated, created)
}

// HandlePair serves POST /v1/director/rooms/{roomID}/pair using the 6-digit Pairing PIN.
func (h *Handler) HandlePair(w http.ResponseWriter, r *http.Request) {
	roomID := strings.TrimSpace(mux.Vars(r)["roomID"])
	if roomID == "" {
		writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, 4096)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read pair request")
		return
	}

	var req PairRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "invalid pairing request")
		return
	}

	ip := h.clientIP(r)
	result, err := h.hub.PairWithPIN(r.Context(), roomID, strings.TrimSpace(req.PIN), ip, req.Label)
	if err != nil {
		switch {
		case errors.Is(err, ErrShuttingDown):
			writeJSONError(w, http.StatusServiceUnavailable, "shutting_down", "director hub is shutting down")
		case errors.Is(err, ErrRoomNotFound):
			writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
		case errors.Is(err, ErrPINLockedOut):
			w.Header().Set("Retry-After", "30")
			writeJSONError(w, http.StatusTooManyRequests, "pin_locked_out", "too many failed PIN attempts; locked out for 30 seconds")
		case errors.Is(err, ErrInvalidPIN):
			writeJSONError(w, http.StatusUnauthorized, "invalid_pin", "invalid pairing PIN")
		case errors.Is(err, ErrRoomFull):
			writeJSONError(w, http.StatusTooManyRequests, "room_full", "room has reached the maximum of 5 authenticated producers")
		default:
			writeJSONError(w, http.StatusInternalServerError, "pair_failed", "failed to pair producer")
		}
		return
	}

	writeJSON(w, http.StatusOK, result)
}

// HandleGetState serves GET /v1/director/rooms/{roomID}/state.
// Strictly requires a valid Bearer token — zero unauthenticated script leakage.
func (h *Handler) HandleGetState(w http.ResponseWriter, r *http.Request) {
	auth, ok := h.authenticateRoomBearer(w, r)
	if !ok {
		return
	}

	state, err := h.hub.GetState(r.Context(), auth.RoomID)
	if err != nil {
		if errors.Is(err, ErrRoomNotFound) {
			writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
			return
		}
		writeJSONError(w, http.StatusInternalServerError, "state_failed", "failed to read room state")
		return
	}

	writeJSON(w, http.StatusOK, state)
}

// HandlePostCommand serves POST /v1/director/rooms/{roomID}/command.
// Strictly requires a valid Bearer token and enforces the 64 KiB payload cap.
func (h *Handler) HandlePostCommand(w http.ResponseWriter, r *http.Request) {
	auth, ok := h.authenticateRoomBearer(w, r)
	if !ok {
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, MaxWSFrameBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "frame_too_large", "command payload exceeds 64 KiB cap")
			return
		}
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read command body")
		return
	}

	var cmd Command
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&cmd); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "invalid command payload")
		return
	}

	msg, err := h.hub.HandleCommand(r.Context(), auth, cmd)
	if err != nil {
		switch {
		case errors.Is(err, ErrShuttingDown):
			writeJSONError(w, http.StatusServiceUnavailable, "shutting_down", "director hub is shutting down")
		case errors.Is(err, ErrForbidden):
			writeJSONError(w, http.StatusForbidden, "forbidden", "command requires host authorization")
		case errors.Is(err, ErrCueRateLimited):
			w.Header().Set("Retry-After", "5")
			writeJSONError(w, http.StatusTooManyRequests, "cue_rate_limited", "producer cue rate limit is 1 cue every 5 seconds")
		case errors.Is(err, ErrInvalidCue):
			writeJSONError(w, http.StatusBadRequest, "invalid_cue", "producer cue was empty, oversized, or stripped by sanitizer")
		case errors.Is(err, ErrInvalidCommand):
			writeJSONError(w, http.StatusBadRequest, "invalid_command", err.Error())
		case errors.Is(err, ErrSecretDetected):
			writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "director command contains prohibited credential material (INV-17)")
		case errors.Is(err, ErrRoomNotFound):
			writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
		default:
			writeJSONError(w, http.StatusInternalServerError, "command_failed", "failed to process director command")
		}
		return
	}

	writeJSON(w, http.StatusOK, msg)
}

// HandleRevokeSession serves DELETE /v1/director/rooms/{roomID}/session for an authenticated producer.
func (h *Handler) HandleRevokeSession(w http.ResponseWriter, r *http.Request) {
	auth, ok := h.authenticateRoomBearer(w, r)
	if !ok {
		return
	}
	if err := h.hub.RevokeProducer(r.Context(), auth); err != nil {
		writeJSONError(w, http.StatusInternalServerError, "revoke_failed", "failed to revoke producer session")
		return
	}
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}

type wsAuthFrame struct {
	Type  string `json:"type"`
	Token string `json:"token"`
}

// HandleWebSocket upgrades host or producer connections to Gorilla WebSockets.
// Native/CLI clients authenticate via `Authorization: Bearer <token>` on upgrade.
// Browser clients (which cannot set custom WS upgrade headers) may omit Authorization to enter a
// strict pre-auth state with a 5-second read deadline requiring a first frame of
// `{"type":"auth","token":"<roomToken>"}` before any room state is transmitted.
// Query-string tokens are NEVER accepted (INV-17).
func (h *Handler) HandleWebSocket(w http.ResponseWriter, r *http.Request) {
	if h.hub.shuttingDown.Load() {
		writeJSONError(w, http.StatusServiceUnavailable, "shutting_down", "director hub is shutting down")
		return
	}

	// Enforce INV-17: never allow Bearer tokens in URL query strings.
	if r.URL.Query().Get("token") != "" || r.URL.Query().Get("access_token") != "" {
		writeJSONError(w, http.StatusUnauthorized, "query_token_forbidden", "Bearer tokens must be sent in the Authorization header or first-frame auth message, never in query strings")
		return
	}

	roomID := strings.TrimSpace(mux.Vars(r)["roomID"])
	if roomID == "" {
		writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
		return
	}

	var auth AuthContext
	authenticatedOnUpgrade := false
	if rawAuthHeader := strings.TrimSpace(r.Header.Get("Authorization")); rawAuthHeader != "" {
		token, ok := extractBearerToken(rawAuthHeader)
		if !ok {
			writeJSONError(w, http.StatusUnauthorized, "unauthorized", "Authorization: Bearer token required")
			return
		}
		var err error
		auth, err = h.hub.AuthenticateBearer(r.Context(), roomID, token)
		if err != nil {
			writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired Bearer token")
			return
		}
		authenticatedOnUpgrade = true
	}

	if !authenticatedOnUpgrade {
		// Bound global unauthenticated browser pre-auth WebSocket handshakes to prevent
		// connection-slot exhaustion floods.
		if h.preAuthSem != nil {
			select {
			case h.preAuthSem <- struct{}{}:
				defer func() { <-h.preAuthSem }()
			default:
				writeJSONError(w, http.StatusServiceUnavailable, "too_many_preauth_connections", "too many pending WebSocket authentication handshakes")
				return
			}
		}

		// Verify the target director room actually exists in Redis BEFORE upgrading TCP to WebSocket.
		exists, existsErr := h.hub.RoomExists(r.Context(), roomID)
		if existsErr != nil {
			writeJSONError(w, http.StatusServiceUnavailable, "room_lookup_failed", "unable to verify director room")
			return
		}
		if !exists {
			writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
			return
		}

		// Track pre-auth socket on hub WaitGroup so Shutdown closes and waits for it cleanly.
		if !h.hub.beginPreAuth() {
			writeJSONError(w, http.StatusServiceUnavailable, "shutting_down", "director hub is shutting down")
			return
		}
		defer h.hub.endPreAuth()
	}

	ws, err := h.upgrader.Upgrade(w, r, nil)
	if err != nil {
		return
	}

	if !authenticatedOnUpgrade {
		timeout := h.wsAuthTimeout
		if timeout <= 0 {
			timeout = wsFirstFrameAuthTimeout
		}
		ws.SetReadLimit(MaxWSFrameBytes)
		_ = ws.SetReadDeadline(time.Now().Add(timeout))

		if h.hub.shuttingDown.Load() {
			closeWithStatus(ws, websocket.CloseGoingAway, "server shutting down")
			return
		}

		// Interrupt pre-auth ReadMessage immediately if hub rootCtx is canceled during Shutdown.
		authDone := make(chan struct{})
		watchDone := make(chan struct{})
		go func() {
			defer close(watchDone)
			select {
			case <-h.hub.rootCtx.Done():
				_ = ws.SetReadDeadline(time.Now())
			case <-authDone:
			}
		}()

		msgType, data, readErr := ws.ReadMessage()
		close(authDone)
		<-watchDone

		if h.hub.shuttingDown.Load() {
			closeWithStatus(ws, websocket.CloseGoingAway, "server shutting down")
			return
		}
		if readErr != nil || msgType != websocket.TextMessage {
			closeWithPolicyViolation(ws, "first-frame auth required")
			return
		}
		var frame wsAuthFrame
		dec := json.NewDecoder(bytes.NewReader(data))
		dec.DisallowUnknownFields()
		if decErr := dec.Decode(&frame); decErr != nil ||
			!strings.EqualFold(strings.TrimSpace(frame.Type), "auth") ||
			strings.TrimSpace(frame.Token) == "" {
			closeWithPolicyViolation(ws, "invalid auth frame")
			return
		}
		var authErr error
		auth, authErr = h.hub.AuthenticateBearer(r.Context(), roomID, strings.TrimSpace(frame.Token))
		if authErr != nil {
			closeWithPolicyViolation(ws, "invalid or expired room token")
			return
		}
		_ = ws.SetReadDeadline(time.Time{})
	}

	if err := h.hub.AttachWebSocket(r.Context(), auth, ws); err != nil {
		closeCode := websocket.CloseTryAgainLater
		reason := "unable to attach connection"
		switch {
		case errors.Is(err, ErrRoomFull):
			closeCode = websocket.ClosePolicyViolation
			reason = "connection limit reached"
		case errors.Is(err, ErrUnauthorized):
			closeCode = websocket.ClosePolicyViolation
			reason = "producer session revoked"
		case errors.Is(err, ErrShuttingDown):
			closeCode = websocket.CloseGoingAway
			reason = "server shutting down"
		}
		closeWithStatus(ws, closeCode, reason)
		return
	}
}

func closeWithPolicyViolation(ws *websocket.Conn, reason string) {
	closeWithStatus(ws, websocket.ClosePolicyViolation, reason)
}

func closeWithStatus(ws *websocket.Conn, code int, reason string) {
	_ = ws.WriteControl(
		websocket.CloseMessage,
		websocket.FormatCloseMessage(code, reason),
		time.Now().Add(wsWriteWait),
	)
	_ = ws.Close()
}

func (h *Handler) authenticateRoomBearer(w http.ResponseWriter, r *http.Request) (AuthContext, bool) {
	// Enforce INV-17: never allow Bearer tokens in URL query strings.
	if r.URL.Query().Get("token") != "" || r.URL.Query().Get("access_token") != "" {
		writeJSONError(w, http.StatusUnauthorized, "query_token_forbidden", "Bearer tokens must be sent in the Authorization header, never in query strings")
		return AuthContext{}, false
	}

	roomID := strings.TrimSpace(mux.Vars(r)["roomID"])
	if roomID == "" {
		writeJSONError(w, http.StatusNotFound, "room_not_found", "director room not found")
		return AuthContext{}, false
	}

	token, ok := extractBearerToken(r.Header.Get("Authorization"))
	if !ok {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "Authorization: Bearer token required")
		return AuthContext{}, false
	}

	auth, err := h.hub.AuthenticateBearer(r.Context(), roomID, token)
	if err != nil {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid or expired Bearer token")
		return AuthContext{}, false
	}
	return auth, true
}

func extractBearerToken(header string) (string, bool) {
	parts := strings.SplitN(strings.TrimSpace(header), " ", 2)
	if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") {
		return "", false
	}
	tok := strings.TrimSpace(parts[1])
	if tok == "" {
		return "", false
	}
	return tok, true
}

func defaultClientIP(r *http.Request) string {
	host, _, err := net.SplitHostPort(strings.TrimSpace(r.RemoteAddr))
	if err == nil && host != "" {
		return host
	}
	return strings.TrimSpace(r.RemoteAddr)
}

func writeJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

func writeJSONError(w http.ResponseWriter, status int, code, message string) {
	writeJSON(w, status, map[string]string{
		"error":   code,
		"message": message,
	})
}

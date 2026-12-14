// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"container/list"
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/redis/go-redis/v9"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// AuthWebhookSignatureHeader carries "t=<unix>,v1=<hmac_sha256_hex>".
	AuthWebhookSignatureHeader = "X-Dante-Auth-Signature"

	defaultWebhookReplayWindow = 300 * time.Second
	defaultWebhookMaxBodyBytes = 256 << 10 // 256 KiB
	defaultWebhookMaxEvents    = 10_000
	defaultWebhookDedupTTL     = 15 * time.Minute
	redisWebhookSeenPrefix     = "dante:webhook:seen:"
)

// LifecycleWebhookConfig configures a LifecycleWebhookHandler.
type LifecycleWebhookConfig struct {
	WebhookSecret  string
	Revocation     RevocationStore
	BetterAuth     *BetterAuthClient
	Redis          redis.UniversalClient
	OrgSyncHandler func(ctx context.Context, ev LifecycleEvent) error
	Now            func() time.Time
	ReplayWindow   time.Duration
	MaxSeenEvents  int
}

// LifecycleEvent is the JSON payload pushed by Better Auth on security lifecycle transitions.
type LifecycleEvent struct {
	EventID     string `json:"event_id"`
	Type        string `json:"type"`
	UserID      string `json:"user_id,omitempty"`
	Email       string `json:"email,omitempty"`
	DisplayName string `json:"display_name,omitempty"`
	OrgID       string `json:"org_id,omitempty"`
	OrgName     string `json:"org_name,omitempty"`
	OrgSlug     string `json:"org_slug,omitempty"`
	TeamID      string `json:"team_id,omitempty"`
	Role        string `json:"role,omitempty"`
	SessionID   string `json:"session_id,omitempty"`
	TokenID     string `json:"token_id,omitempty"`
	APIKeyID    string `json:"api_key_id,omitempty"`
	APIKeyHash  string `json:"api_key_hash,omitempty"`
	OccurredAt  int64  `json:"occurred_at,omitempty"`
	Timestamp   string `json:"timestamp,omitempty"`
}

// SignLifecycleWebhook produces the X-Dante-Auth-Signature header value ("t=<unix>,v1=<hex>")
// using HMAC-SHA256 over "<unix>.<rawBody>".
func SignLifecycleWebhook(secret string, timestamp int64, rawBody []byte) string {
	mac := hmac.New(sha256.New, []byte(secret))
	_, _ = mac.Write([]byte(strconv.FormatInt(timestamp, 10)))
	_, _ = mac.Write([]byte("."))
	_, _ = mac.Write(rawBody)
	return fmt.Sprintf("t=%d,v1=%s", timestamp, hex.EncodeToString(mac.Sum(nil)))
}

type seenEventEntry struct {
	id        string
	expiresAt time.Time
}

// LifecycleWebhookHandler handles signed Better Auth lifecycle webhooks at POST /v1/internal/auth/events.
type LifecycleWebhookHandler struct {
	secret         string
	revocation     RevocationStore
	betterAuth     *BetterAuthClient
	redis          redis.UniversalClient
	orgSyncHandler func(ctx context.Context, ev LifecycleEvent) error
	now            func() time.Time
	replayWindow   time.Duration
	maxSeenEvents  int

	mu         sync.Mutex
	seenEvents map[string]*list.Element
	seenOrder  *list.List // front = oldest, back = newest
}

// NewLifecycleWebhookHandler creates a LifecycleWebhookHandler from cfg.
func NewLifecycleWebhookHandler(cfg LifecycleWebhookConfig) *LifecycleWebhookHandler {
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}
	replayWindow := cfg.ReplayWindow
	if replayWindow <= 0 {
		replayWindow = defaultWebhookReplayWindow
	}
	maxSeen := cfg.MaxSeenEvents
	if maxSeen <= 0 {
		maxSeen = defaultWebhookMaxEvents
	}
	return &LifecycleWebhookHandler{
		secret:         strings.TrimSpace(cfg.WebhookSecret),
		revocation:     cfg.Revocation,
		betterAuth:     cfg.BetterAuth,
		redis:          cfg.Redis,
		orgSyncHandler: cfg.OrgSyncHandler,
		now:            nowFn,
		replayWindow:   replayWindow,
		maxSeenEvents:  maxSeen,
		seenEvents:     make(map[string]*list.Element),
		seenOrder:      list.New(),
	}
}

// ServeHTTP verifies the webhook HMAC signature and replay window, deduplicates by event_id,
// and applies immediate session/token/user revocation or API-key cache eviction.
func (h *LifecycleWebhookHandler) ServeHTTP(w http.ResponseWriter, r *http.Request) {
	if r.Method != http.MethodPost {
		writeAuthError(w, http.StatusMethodNotAllowed, "method not allowed")
		return
	}
	if h.secret == "" {
		writeAuthError(w, http.StatusServiceUnavailable, "webhook_not_configured")
		return
	}
	if r.Body == nil {
		writeAuthError(w, http.StatusBadRequest, "request body is required")
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, defaultWebhookMaxBodyBytes)
	rawBody, err := io.ReadAll(r.Body)
	if err != nil {
		var maxBytesErr *http.MaxBytesError
		if errors.As(err, &maxBytesErr) {
			writeAuthError(w, http.StatusRequestEntityTooLarge, "request body too large")
			return
		}
		writeAuthError(w, http.StatusBadRequest, "failed to read request body")
		return
	}

	now := h.now().UTC()
	if err := h.verifySignature(r.Header.Get(AuthWebhookSignatureHeader), rawBody, now); err != nil {
		writeAuthError(w, http.StatusUnauthorized, "invalid_signature")
		return
	}

	var ev LifecycleEvent
	if err := json.Unmarshal(rawBody, &ev); err != nil {
		writeAuthError(w, http.StatusBadRequest, "invalid_event_payload")
		return
	}
	ev.EventID = strings.TrimSpace(ev.EventID)
	ev.Type = strings.TrimSpace(ev.Type)
	if ev.EventID == "" {
		writeAuthError(w, http.StatusBadRequest, "event_id is required")
		return
	}
	if ev.Type == "" {
		writeAuthError(w, http.StatusBadRequest, "event type is required")
		return
	}

	// Parse RFC3339Nano Timestamp first to preserve sub-second precision; fall back to
	// integer-second OccurredAt rounded up to 999_999_999ns (clamped to now) so tokens or
	// API keys issued earlier in the same second never survive revocation.
	cutoff := now
	switch {
	case strings.TrimSpace(ev.Timestamp) != "":
		occ, parseErr := parseISO8601(ev.Timestamp)
		if parseErr != nil {
			writeAuthError(w, http.StatusBadRequest, "invalid_event_timestamp")
			return
		}
		if occ.Before(now) {
			cutoff = occ
		}
	case ev.OccurredAt > 0:
		occ := time.Unix(ev.OccurredAt, 999_999_999).UTC()
		if occ.Before(now) {
			cutoff = occ
		}
	}

	userID := strings.TrimSpace(ev.UserID)
	sessionID := strings.TrimSpace(ev.SessionID)
	tokenID := strings.TrimSpace(ev.TokenID)
	keyID := strings.TrimSpace(ev.APIKeyID)
	keyHash := strings.TrimSpace(ev.APIKeyHash)

	if errMsg := validateRevocationTargets(ev.Type, userID, sessionID, tokenID, keyID, keyHash); errMsg != "" {
		writeAuthError(w, http.StatusBadRequest, errMsg)
		return
	}

	ctx := r.Context()
	claimed, claimErr := h.claimEventID(ctx, ev.EventID, now)
	if claimErr != nil {
		writeAuthError(w, http.StatusInternalServerError, "dedup_store_unavailable")
		return
	}
	if !claimed {
		writeWebhookJSON(w, http.StatusOK, map[string]string{"status": "duplicate"})
		return
	}

	failRevocation := func() {
		h.releaseEventID(ev.EventID)
		writeAuthError(w, http.StatusInternalServerError, "revocation_failed")
	}

	statusLabel := "processed"

	switch ev.Type {
	case "session.revoked", "user.signed_out":
		if h.revocation != nil {
			if sessionID != "" {
				if err := h.revocation.RevokeSession(ctx, sessionID, 20*time.Minute); err != nil {
					failRevocation()
					return
				}
			} else if userID != "" {
				if err := h.revocation.RevokeUserTokensBefore(ctx, userID, cutoff, 20*time.Minute); err != nil {
					failRevocation()
					return
				}
			}
		}
	case "token.revoked":
		if h.revocation != nil && tokenID != "" {
			if err := h.revocation.RevokeTokenID(ctx, tokenID, 20*time.Minute); err != nil {
				failRevocation()
				return
			}
		}
	case "user.banned", "user.password_changed", "scim.user_deprovisioned":
		if h.revocation != nil && userID != "" {
			if err := h.revocation.RevokeUserTokensBefore(ctx, userID, cutoff, 24*time.Hour); err != nil {
				failRevocation()
				return
			}
		}
		if h.betterAuth != nil && userID != "" && (ev.Type == "user.banned" || ev.Type == "scim.user_deprovisioned") {
			h.betterAuth.EvictAPIKeysByUserID(userID)
		}
	case "user.deleted":
		if h.revocation != nil {
			if userID != "" {
				if err := h.revocation.RevokeUserTokensBefore(ctx, userID, cutoff, 24*time.Hour); err != nil {
					failRevocation()
					return
				}
			}
			if keyID != "" {
				if err := h.revocation.RevokeAPIKeyID(ctx, keyID, 24*time.Hour); err != nil {
					failRevocation()
					return
				}
			}
			if keyHash != "" {
				if err := h.revocation.RevokeAPIKeyHash(ctx, keyHash, 24*time.Hour); err != nil {
					failRevocation()
					return
				}
			}
		}
		if h.betterAuth != nil {
			if keyHash != "" {
				h.betterAuth.EvictAPIKeyHash(keyHash)
			}
			if keyID != "" {
				h.betterAuth.EvictAPIKeyByID(keyID)
			}
			if userID != "" {
				h.betterAuth.EvictAPIKeysByUserID(userID)
			}
		}
	case "organization.created", "member.added":
		if h.orgSyncHandler != nil {
			if err := h.orgSyncHandler(ctx, ev); err != nil {
				failRevocation()
				return
			}
		}
	case "member.removed", "member.role_updated":
		if h.revocation != nil && userID != "" {
			if err := h.revocation.RevokeUserTokensBefore(ctx, userID, cutoff, 20*time.Minute); err != nil {
				failRevocation()
				return
			}
		}
		if h.orgSyncHandler != nil {
			if err := h.orgSyncHandler(ctx, ev); err != nil {
				failRevocation()
				return
			}
		}
	case "team.member_removed":
		if h.revocation != nil && userID != "" {
			if err := h.revocation.RevokeUserTokensBefore(ctx, userID, cutoff, 20*time.Minute); err != nil {
				failRevocation()
				return
			}
		}
	case "apikey.revoked":
		if h.revocation != nil {
			if keyID != "" {
				if err := h.revocation.RevokeAPIKeyID(ctx, keyID, 24*time.Hour); err != nil {
					failRevocation()
					return
				}
			}
			if keyHash != "" {
				if err := h.revocation.RevokeAPIKeyHash(ctx, keyHash, 24*time.Hour); err != nil {
					failRevocation()
					return
				}
			}
			if keyID == "" && keyHash == "" && userID != "" {
				if err := h.revocation.RevokeUserTokensBefore(ctx, userID, cutoff, 24*time.Hour); err != nil {
					failRevocation()
					return
				}
			}
		}
		if h.betterAuth != nil {
			if keyHash != "" {
				h.betterAuth.EvictAPIKeyHash(keyHash)
			}
			if keyID != "" {
				h.betterAuth.EvictAPIKeyByID(keyID)
			}
			if keyHash == "" && keyID == "" && userID != "" {
				h.betterAuth.EvictAPIKeysByUserID(userID)
			}
		}
	default:
		statusLabel = "ignored"
	}

	writeWebhookJSON(w, http.StatusOK, map[string]string{"status": statusLabel})
}

func validateRevocationTargets(eventType, userID, sessionID, tokenID, keyID, keyHash string) string {
	switch eventType {
	case "session.revoked", "user.signed_out":
		if sessionID == "" && userID == "" {
			return "session_id or user_id is required"
		}
	case "token.revoked":
		if tokenID == "" {
			return "token_id is required"
		}
	case "user.banned", "user.password_changed", "scim.user_deprovisioned",
		"member.removed", "member.role_updated", "team.member_removed":
		if userID == "" {
			return "user_id is required"
		}
	case "user.deleted", "apikey.revoked":
		if userID == "" && keyID == "" && keyHash == "" {
			return "api_key_id, api_key_hash, or user_id is required"
		}
	}
	return ""
}

func (h *LifecycleWebhookHandler) verifySignature(sigHeader string, rawBody []byte, now time.Time) error {
	header := strings.TrimSpace(sigHeader)
	if header == "" {
		return errors.New("missing signature header")
	}

	var tsStr, v1Hex string
	for _, part := range strings.Split(header, ",") {
		k, v, ok := strings.Cut(strings.TrimSpace(part), "=")
		if !ok {
			continue
		}
		switch strings.TrimSpace(k) {
		case "t":
			tsStr = strings.TrimSpace(v)
		case "v1":
			v1Hex = strings.TrimSpace(v)
		}
	}
	if tsStr == "" || len(v1Hex) != 64 {
		return errors.New("malformed signature header")
	}
	if _, err := hex.DecodeString(v1Hex); err != nil {
		return errors.New("invalid signature hex")
	}

	ts, err := strconv.ParseInt(tsStr, 10, 64)
	if err != nil {
		return errors.New("invalid signature timestamp")
	}
	diff := now.Unix() - ts
	if diff < 0 {
		diff = -diff
	}
	if diff > int64(h.replayWindow.Seconds()) {
		return errors.New("signature timestamp outside replay window")
	}

	mac := hmac.New(sha256.New, []byte(h.secret))
	_, _ = mac.Write([]byte(tsStr))
	_, _ = mac.Write([]byte("."))
	_, _ = mac.Write(rawBody)
	expectedHex := hex.EncodeToString(mac.Sum(nil))

	if !security.ConstantTimeEqual(strings.ToLower(v1Hex), expectedHex) {
		return errors.New("signature mismatch")
	}
	return nil
}

func (h *LifecycleWebhookHandler) dedupTTL() time.Duration {
	ttl := 2 * h.replayWindow
	if ttl < defaultWebhookDedupTTL {
		ttl = defaultWebhookDedupTTL
	}
	return ttl
}

// claimEventID atomically checks and records eventID across pods via Redis SET NX PX
// (falling back to a bounded O(1) in-memory cache when Redis is nil). Call releaseEventID if processing fails.
func (h *LifecycleWebhookHandler) claimEventID(ctx context.Context, eventID string, now time.Time) (bool, error) {
	if h.redis != nil {
		ttlMs := h.dedupTTL().Milliseconds()
		if ttlMs < 1 {
			ttlMs = 1
		}
		res, err := h.redis.Do(ctx, "SET", redisWebhookSeenPrefix+eventID, "1", "NX", "PX", ttlMs).Result()
		if errors.Is(err, redis.Nil) {
			return false, nil
		}
		if err != nil {
			return false, err
		}
		return res != nil, nil
	}

	h.mu.Lock()
	defer h.mu.Unlock()

	// Amortized O(1) lazy trim of expired entries from oldest end.
	for range lazyExpiryTrimBatch {
		front := h.seenOrder.Front()
		if front == nil {
			break
		}
		entry := front.Value.(*seenEventEntry)
		if now.Before(entry.expiresAt) {
			break
		}
		h.seenOrder.Remove(front)
		delete(h.seenEvents, entry.id)
	}

	if elem, exists := h.seenEvents[eventID]; exists {
		entry := elem.Value.(*seenEventEntry)
		if now.Before(entry.expiresAt) {
			return false, nil
		}
		h.seenOrder.Remove(elem)
		delete(h.seenEvents, eventID)
	}

	for len(h.seenEvents) >= h.maxSeenEvents {
		front := h.seenOrder.Front()
		if front == nil {
			break
		}
		entry := front.Value.(*seenEventEntry)
		h.seenOrder.Remove(front)
		delete(h.seenEvents, entry.id)
	}

	entry := &seenEventEntry{
		id:        eventID,
		expiresAt: now.Add(h.dedupTTL()),
	}
	h.seenEvents[eventID] = h.seenOrder.PushBack(entry)
	return true, nil
}

func (h *LifecycleWebhookHandler) releaseEventID(eventID string) {
	if h.redis != nil {
		delCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
		defer cancel()
		_ = h.redis.Del(delCtx, redisWebhookSeenPrefix+eventID).Err()
		return
	}
	h.mu.Lock()
	if elem, exists := h.seenEvents[eventID]; exists {
		h.seenOrder.Remove(elem)
		delete(h.seenEvents, eventID)
	}
	h.mu.Unlock()
}

func writeWebhookJSON(w http.ResponseWriter, status int, payload any) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(payload)
}

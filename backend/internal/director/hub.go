// SPDX-License-Identifier: Apache-2.0

// Package director implements the multi-pod Remote Director Hub backed by Redis
// Pub/Sub and Gorilla WebSockets, maintaining strict security parity with the
// macOS DirectorServer (6-digit pairing PIN with constant-time compare, per-IP
// 5-fail 30s lockout, 25-cumulative-fail PIN auto-rotation, 256-bit Bearer
// session tokens, max 5 producers per room, 64 KiB frame cap, non-jumpy staged
// edit buffer, sanitized IFB cues with 5s per-producer rate limit, and clean
// SIGTERM WebSocket draining).
package director

import (
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"math"
	"math/big"
	mathrand "math/rand/v2"
	"strings"
	"sync"
	"sync/atomic"
	"time"
	"unicode/utf8"

	"github.com/google/uuid"
	"github.com/gorilla/websocket"
	"github.com/redis/go-redis/v9"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// MaxWSFrameBytes caps inbound WebSocket frames and HTTP command bodies at 64 KiB.
	MaxWSFrameBytes = 64 * 1024
	// MaxProducersPerRoom caps authenticated producers per director room across all pods.
	MaxProducersPerRoom = 5
	// MaxMarkersPerRoom caps live timeline markers retained in a room state.
	MaxMarkersPerRoom = 500
	// MaxFailedPINAttemptsPerIP triggers a 30-second per-IP PIN lockout.
	MaxFailedPINAttemptsPerIP = 5
	// PINLockoutDuration is the per-IP lockout window after 5 consecutive failed PIN attempts.
	PINLockoutDuration = 30 * time.Second
	// MaxCumulativePINFailures triggers automatic 6-digit PIN rotation across the room.
	MaxCumulativePINFailures = 25
	// CueRateLimitInterval is the per-producer rate limit between IFB spoken cues.
	CueRateLimitInterval = 5 * time.Second
	// MaxCuePayloadUTF8Bytes caps raw IFB cue payloads before sanitization.
	MaxCuePayloadUTF8Bytes = security.MaxProducerCueUTF8Bytes
	// MaxCueSpokenRunes caps sanitized IFB cues to 120 Unicode runes.
	MaxCueSpokenRunes = security.MaxProducerCueRunes
	// MaxStagedScriptBytes caps staged script edits at 64 KiB.
	MaxStagedScriptBytes = 64 * 1024
	// MaxMarkerLabelRunes caps dropped marker labels.
	MaxMarkerLabelRunes = 120
	// MaxAuthorLabelRunes caps staged edit author labels.
	MaxAuthorLabelRunes = 48
	// RoomTTL is the default Redis expiry for inactive director rooms.
	RoomTTL = 12 * time.Hour

	RoleHost     = "host"
	RoleProducer = "producer"
	RoleSystem   = "system"

	controlProducerRevoked = "producer_revoked"
	maxStateCASRetries     = 16
	stateCASBackoffMin     = 2 * time.Millisecond
	stateCASBackoffMax     = 25 * time.Millisecond

	maxSocketsPerPrincipal  = 2
	maxSocketsPerRoom       = 16
	maxConsecutiveSendDrops = 8

	wsWriteWait      = 5 * time.Second
	wsPongWait       = 45 * time.Second
	wsPingPeriod     = 20 * time.Second
	wsCommandTimeout = 5 * time.Second
)

var (
	// ErrUnauthorized indicates missing or invalid Bearer credentials.
	ErrUnauthorized = errors.New("unauthorized")
	// ErrForbidden indicates insufficient privileges for the requested action.
	ErrForbidden = errors.New("forbidden")
	// ErrRoomNotFound indicates the requested director room does not exist.
	ErrRoomNotFound = errors.New("director room not found")
	// ErrInvalidPIN indicates a mismatched 6-digit pairing PIN.
	ErrInvalidPIN = errors.New("invalid pairing PIN")
	// ErrPINLockedOut indicates the caller IP is locked out for 30 seconds due to failed PIN attempts.
	ErrPINLockedOut = errors.New("pairing PIN locked out for IP")
	// ErrRoomFull indicates the room already has the maximum of 5 authenticated producers.
	ErrRoomFull = errors.New("director room producer limit reached")
	// ErrCueRateLimited indicates the producer exceeded the 5-second IFB cue rate limit.
	ErrCueRateLimited = errors.New("producer cue rate limit exceeded")
	// ErrInvalidCue indicates an empty, oversized, or markup-only IFB cue rejected by SanitizeProducerCue.
	ErrInvalidCue = errors.New("invalid producer cue")
	// ErrInvalidCommand indicates a malformed or unsupported director command.
	ErrInvalidCommand = errors.New("invalid director command")
	// ErrShuttingDown indicates the hub is draining connections for SIGTERM shutdown.
	ErrShuttingDown = errors.New("director hub is shutting down")
	// ErrSecretDetected indicates INV-17 secret material was detected in a room or command payload.
	ErrSecretDetected = errors.New("secret material detected (INV-17)")
)

// SanitizeProducerCue enforces parity with StudioProducerCueSanitizer in DirectorServer.swift
// by delegating to the canonical security.SanitizeProducerCue implementation.
func SanitizeProducerCue(raw string) (string, bool) {
	return security.SanitizeProducerCue(raw)
}

// StagedScriptEdit represents a queued non-jumpy producer script edit awaiting safe application.
type StagedScriptEdit struct {
	ID                     string    `json:"id"`
	ProposedText           string    `json:"proposedText"`
	AuthorLabel            string    `json:"authorLabel,omitempty"`
	StagedAt               time.Time `json:"stagedAt"`
	RequestedReadCharCount *int      `json:"requestedReadCharCount,omitempty"`
}

// AppliedStagedEditResult captures the committed script text and anchored reader offset.
type AppliedStagedEditResult struct {
	Edit                  StagedScriptEdit `json:"edit"`
	CommittedText         string           `json:"committedText"`
	AnchoredReadCharCount int              `json:"anchoredReadCharCount"`
}

// Marker represents a live timeline marker dropped during filming.
type Marker struct {
	ID            string    `json:"id"`
	Label         string    `json:"label"`
	ReadCharCount int       `json:"readCharCount"`
	AuthorID      string    `json:"authorId,omitempty"`
	CreatedAt     time.Time `json:"createdAt"`
}

// RoomMeta stores room identity, hashed host secret, and current 6-digit pairing PIN in Redis.
type RoomMeta struct {
	RoomID        string    `json:"roomId"`
	WorkspaceID   string    `json:"workspaceId"`
	HostUserID    string    `json:"hostUserId"`
	HostTokenHash string    `json:"hostTokenHash"`
	PIN           string    `json:"pin"`
	CreatedAt     time.Time `json:"createdAt"`
}

// ProducerSession represents an authenticated remote producer backed by a 256-bit Bearer token.
type ProducerSession struct {
	ProducerID string    `json:"producerId"`
	Label      string    `json:"label"`
	AuthTier   string    `json:"authTier"`
	CreatedAt  time.Time `json:"createdAt"`
}

// AuthContext identifies an authenticated host or producer caller on a room endpoint.
type AuthContext struct {
	RoomID     string
	Role       string // RoleHost or RoleProducer
	Principal  string // HostUserID or ProducerID
	Label      string
	TokenHash  string
}

// RoomState is the live synchronized teleprompter and staged-edit state shared across pods.
type RoomState struct {
	RoomID             string            `json:"roomId"`
	ScriptID           string            `json:"scriptId,omitempty"`
	ScriptTitle        string            `json:"scriptTitle,omitempty"`
	ScriptText         string            `json:"scriptText"`
	ReadCharCount      int               `json:"readCharCount"`
	IsPlaying          bool              `json:"isPlaying"`
	IsListening        bool              `json:"isListening"`
	Speed              float64           `json:"speed"`
	PendingStagedEdit  *StagedScriptEdit `json:"pendingStagedEdit,omitempty"`
	AppliedEditCount   int               `json:"appliedEditCount"`
	DiscardedEditCount int               `json:"discardedEditCount"`
	Markers            []Marker          `json:"markers"`
	UpdatedAt          time.Time         `json:"updatedAt"`
}

// Command is a wire command sent over WebSocket or POST /v1/director/rooms/{roomID}/command.
type Command struct {
	Type                   string   `json:"type"`
	ScriptID               string   `json:"scriptId,omitempty"`
	ScriptTitle            string   `json:"scriptTitle,omitempty"`
	Text                   string   `json:"text,omitempty"`
	ReadCharCount          *int     `json:"readCharCount,omitempty"`
	RequestedReadCharCount *int     `json:"requestedReadCharCount,omitempty"`
	IsPlaying              *bool    `json:"isPlaying,omitempty"`
	IsListening            *bool    `json:"isListening,omitempty"`
	Speed                  *float64 `json:"speed,omitempty"`
	Delta                  *float64 `json:"delta,omitempty"`
	Label                  string   `json:"label,omitempty"`
	AuthorLabel            string   `json:"authorLabel,omitempty"`
	IsSafeBoundary         *bool    `json:"isSafeBoundary,omitempty"`
	Force                  *bool    `json:"force,omitempty"`
	RequestID              string   `json:"requestId,omitempty"`
}

// WireMessage is the JSON envelope exchanged with WebSocket clients.
type WireMessage struct {
	Type        string                   `json:"type"`
	RoomID      string                   `json:"roomId"`
	SenderRole  string                   `json:"senderRole,omitempty"`
	SenderID    string                   `json:"senderId,omitempty"`
	State       *RoomState               `json:"state,omitempty"`
	StagedEdit  *StagedScriptEdit        `json:"stagedEdit,omitempty"`
	AppliedEdit *AppliedStagedEditResult `json:"appliedEdit,omitempty"`
	Marker      *Marker                  `json:"marker,omitempty"`
	Cue         string                   `json:"cue,omitempty"`
	Command     *Command                 `json:"command,omitempty"`
	NewPIN      string                   `json:"newPin,omitempty"`
	Error       string                   `json:"error,omitempty"`
	Message     string                   `json:"message,omitempty"`
	RequestID   string                   `json:"requestId,omitempty"`
	Timestamp   time.Time                `json:"timestamp"`
}

// PubSubEnvelope is broadcast over Redis Pub/Sub between pods.
type PubSubEnvelope struct {
	OriginPodID      string      `json:"originPodId"`
	RoomID           string      `json:"roomId"`
	TargetRole       string      `json:"targetRole,omitempty"` // "", RoleHost, or RoleProducer
	ControlType      string      `json:"controlType,omitempty"`
	RevokedPrincipal string      `json:"revokedPrincipal,omitempty"`
	RevokedTokenHash string      `json:"revokedTokenHash,omitempty"`
	Message          WireMessage `json:"message"`
}

// CreateRoomResult returns the newly created room ID, host Bearer token, and initial 6-digit PIN.
type CreateRoomResult struct {
	RoomID    string    `json:"roomId"`
	HostToken string    `json:"hostToken"`
	PIN       string    `json:"pin"`
	CreatedAt time.Time `json:"createdAt"`
}

// PairResult returns the minted 256-bit Bearer producer token upon successful PIN pairing.
type PairResult struct {
	RoomID        string    `json:"roomId"`
	ProducerID    string    `json:"producerId"`
	ProducerToken string    `json:"producerToken"`
	Label         string    `json:"label"`
	AuthTier      string    `json:"authTier"`
	CreatedAt     time.Time `json:"createdAt"`
}

// RealignReadOffset preserves the talent's reading anchor when a staged producer edit is committed.
// Parity port of StagedScriptEditBuffer.realignReadOffset in Swift.
func RealignReadOffset(oldText string, readCharCount int, newText string) int {
	oldRunes := []rune(oldText)
	newRunes := []rune(newText)
	safeOld := min(max(0, readCharCount), len(oldRunes))
	if len(newRunes) == 0 || safeOld == 0 {
		return 0
	}

	oldPrefix := string(oldRunes[:safeOld])
	// Fast path: prefix before cursor unchanged -> zero jump.
	if len(newRunes) >= safeOld && string(newRunes[:safeOld]) == oldPrefix {
		return safeOld
	}

	// Anchor search on upcoming 32-rune window nearest safeOld.
	upcomingEnd := min(len(oldRunes), safeOld+32)
	upcomingSlice := strings.TrimSpace(string(oldRunes[safeOld:upcomingEnd]))
	if len([]rune(upcomingSlice)) >= 6 {
		if nearest, ok := nearestRuneOffset(upcomingSlice, newText, safeOld, false); ok {
			return nearest
		}
	}

	// Anchor search on trailing 32-rune window nearest safeOld.
	trailingStart := max(0, safeOld-32)
	trailingSlice := strings.TrimSpace(string(oldRunes[trailingStart:safeOld]))
	if len([]rune(trailingSlice)) >= 6 {
		if nearest, ok := nearestRuneOffset(trailingSlice, newText, safeOld, true); ok {
			return nearest
		}
	}

	// Proportional fallback clamped to [0, len(newRunes)].
	ratio := float64(safeOld) / float64(len(oldRunes))
	anchored := int(math.Round(ratio * float64(len(newRunes))))
	return min(len(newRunes), max(0, anchored))
}

func nearestRuneOffset(needle, haystack string, targetOffset int, useUpperBound bool) (int, bool) {
	if needle == "" || haystack == "" {
		return 0, false
	}
	best := 0
	bestDist := math.MaxInt
	found := false

	needleRunes := len([]rune(needle))
	searchByte := 0
	for searchByte < len(haystack) {
		idx := strings.Index(haystack[searchByte:], needle)
		if idx < 0 {
			break
		}
		matchByte := searchByte + idx
		runeStart := utf8.RuneCountInString(haystack[:matchByte])
		candidate := runeStart
		if useUpperBound {
			candidate = runeStart + needleRunes
		}
		dist := candidate - targetOffset
		if dist < 0 {
			dist = -dist
		}
		if dist < bestDist {
			bestDist = dist
			best = candidate
			found = true
		}
		_, firstSize := utf8.DecodeRuneInString(haystack[matchByte:])
		if firstSize <= 0 {
			break
		}
		searchByte = matchByte + firstSize
	}
	return best, found
}

type roomSubscription struct {
	pubsub *redis.PubSub
	cancel context.CancelFunc
}

type clientConn struct {
	id               string
	roomID           string
	role             string
	principal        string
	label            string
	tokenHash        string
	ws               *websocket.Conn
	send             chan []byte
	done             chan struct{}
	closeOnce        sync.Once
	closeErrMu       sync.Mutex
	closeCode        int
	closeReason      string
	consecutiveDrops atomic.Int32
}

func (c *clientConn) isClosed() bool {
	select {
	case <-c.done:
		return true
	default:
		return false
	}
}

func (c *clientConn) close() {
	c.closeWithReason(websocket.CloseGoingAway, "server shutting down")
}

func (c *clientConn) closeWithReason(code int, reason string) {
	c.closeOnce.Do(func() {
		c.closeErrMu.Lock()
		c.closeCode = code
		c.closeReason = reason
		c.closeErrMu.Unlock()
		close(c.done)
	})
}

func (c *clientConn) getCloseFrame() (int, string) {
	c.closeErrMu.Lock()
	defer c.closeErrMu.Unlock()
	if c.closeCode == 0 {
		return websocket.CloseGoingAway, "server shutting down"
	}
	return c.closeCode, c.closeReason
}

func (c *clientConn) enqueue(payload []byte) bool {
	return c.enqueueFrame(payload, false)
}

func (c *clientConn) enqueueFrame(payload []byte, critical bool) bool {
	select {
	case <-c.done:
		return false
	default:
	}
	select {
	case c.send <- payload:
		c.consecutiveDrops.Store(0)
		return true
	case <-c.done:
		return false
	default:
		// Slow consumer: disconnect immediately on dropped control frames or sustained backpressure.
		if critical || c.consecutiveDrops.Add(1) >= maxConsecutiveSendDrops {
			c.closeWithReason(websocket.CloseTryAgainLater, "slow consumer backpressure")
		}
		return false
	}
}

// Hub manages multi-pod Remote Director rooms, WebSocket clients, and Redis Pub/Sub fan-out.
type Hub struct {
	podID string
	rdb   redis.UniversalClient
	now   func() time.Time

	shuttingDown atomic.Bool
	rootCtx      context.Context
	rootCancel   context.CancelFunc

	mu       sync.RWMutex
	rooms    map[string]map[string]*clientConn // roomID -> connID -> clientConn
	roomSubs map[string]*roomSubscription      // roomID -> active Redis Pub/Sub subscription
	wg       sync.WaitGroup
}

// NewHub initializes a multi-pod Remote Director Hub connected to Redis.
func NewHub(rdb redis.UniversalClient, podID string) *Hub {
	if strings.TrimSpace(podID) == "" {
		podID = "pod-" + uuid.NewString()
	}
	rootCtx, rootCancel := context.WithCancel(context.Background())
	return &Hub{
		podID:      podID,
		rdb:        rdb,
		now:        func() time.Time { return time.Now().UTC() },
		rootCtx:    rootCtx,
		rootCancel: rootCancel,
		rooms:      make(map[string]map[string]*clientConn),
		roomSubs:   make(map[string]*roomSubscription),
	}
}

// PodID returns this hub instance's unique pod identifier.
func (h *Hub) PodID() string {
	return h.podID
}

// CreateRoom provisions a new Remote Director room in Redis with a 256-bit host Bearer token and 6-digit PIN.
func (h *Hub) CreateRoom(ctx context.Context, workspaceID, hostUserID, scriptID, scriptTitle, initialText string) (CreateRoomResult, error) {
	if h.shuttingDown.Load() {
		return CreateRoomResult{}, ErrShuttingDown
	}
	if strings.TrimSpace(workspaceID) == "" || strings.TrimSpace(hostUserID) == "" {
		return CreateRoomResult{}, ErrUnauthorized
	}
	if security.ContainsSecret(scriptID) || security.ContainsSecret(scriptTitle) || security.ContainsSecret(initialText) {
		return CreateRoomResult{}, ErrSecretDetected
	}

	roomID := uuid.NewString()
	hostToken, err := generate256BitToken()
	if err != nil {
		return CreateRoomResult{}, err
	}
	pin, err := generateSixDigitPIN()
	if err != nil {
		return CreateRoomResult{}, err
	}

	now := h.now()
	meta := RoomMeta{
		RoomID:        roomID,
		WorkspaceID:   workspaceID,
		HostUserID:    hostUserID,
		HostTokenHash: hashSecret(hostToken),
		PIN:           pin,
		CreatedAt:     now,
	}
	state := RoomState{
		RoomID:      roomID,
		ScriptID:    scriptID,
		ScriptTitle: scriptTitle,
		ScriptText:  initialText,
		Speed:       1.0,
		Markers:     []Marker{},
		UpdatedAt:   now,
	}

	if err := h.saveRoomMeta(ctx, meta); err != nil {
		return CreateRoomResult{}, err
	}
	if err := h.saveRoomState(ctx, state); err != nil {
		return CreateRoomResult{}, err
	}

	return CreateRoomResult{
		RoomID:    roomID,
		HostToken: hostToken,
		PIN:       pin,
		CreatedAt: now,
	}, nil
}

// PairWithPIN validates a 6-digit Pairing PIN in constant time, enforces Redis-backed 5-fail per-IP 30s
// lockout and 25-cumulative-fail automatic PIN rotation, enforces the 5-producer room cap, and mints a
// 256-bit Bearer producer session token.
func (h *Hub) PairWithPIN(ctx context.Context, roomID, submittedPIN, clientIP, producerLabel string) (PairResult, error) {
	if h.shuttingDown.Load() {
		return PairResult{}, ErrShuttingDown
	}

	meta, err := h.loadRoomMeta(ctx, roomID)
	if err != nil {
		return PairResult{}, err
	}

	ipKey := normalizeClientIP(clientIP)
	lockKey := keyIPLockout(roomID, ipKey)
	locked, err := h.rdb.Exists(ctx, lockKey).Result()
	if err != nil {
		return PairResult{}, err
	}
	if locked > 0 {
		return PairResult{}, ErrPINLockedOut
	}

	pinMatches := len(submittedPIN) == 6 &&
		subtle.ConstantTimeCompare([]byte(submittedPIN), []byte(meta.PIN)) == 1
	if !pinMatches {
		return PairResult{}, h.recordPINFailure(ctx, meta, ipKey)
	}

	// Valid PIN: clear per-IP failure counter.
	_ = h.rdb.Del(ctx, keyIPFailures(roomID, ipKey)).Err()

	// Enforce max 5 authenticated producers per room across all pods.
	prodCount, err := h.rdb.SCard(ctx, keyRoomProducers(roomID)).Result()
	if err != nil {
		return PairResult{}, err
	}
	if prodCount >= MaxProducersPerRoom {
		return PairResult{}, ErrRoomFull
	}

	producerID := "prod-" + uuid.NewString()
	token, err := generate256BitToken()
	if err != nil {
		return PairResult{}, err
	}
	tokenHash := hashSecret(token)

	label := sanitizeLabel(producerLabel, MaxAuthorLabelRunes)
	if label == "" {
		label = "Remote Producer"
	}

	now := h.now()
	session := ProducerSession{
		ProducerID: producerID,
		Label:      label,
		AuthTier:   "pairingPIN",
		CreatedAt:  now,
	}
	sessionBytes, err := json.Marshal(session)
	if err != nil {
		return PairResult{}, err
	}

	// Atomically verify cap & register producer via Redis pipeline/check.
	added, err := h.registerProducerAtomic(ctx, roomID, producerID, tokenHash, string(sessionBytes))
	if err != nil {
		return PairResult{}, err
	}
	if !added {
		return PairResult{}, ErrRoomFull
	}

	return PairResult{
		RoomID:        roomID,
		ProducerID:    producerID,
		ProducerToken: token,
		Label:         label,
		AuthTier:      session.AuthTier,
		CreatedAt:     now,
	}, nil
}

func (h *Hub) registerProducerAtomic(ctx context.Context, roomID, producerID, tokenHash, sessionJSON string) (bool, error) {
	// Use a small Lua script (supported by Redis and miniredis) to guarantee strict max-5 producers across pods.
	const script = `
local setKey = KEYS[1]
local hashKey = KEYS[2]
local maxProducers = tonumber(ARGV[1])
local producerID = ARGV[2]
local tokenHash = ARGV[3]
local sessionJSON = ARGV[4]
local ttlSec = tonumber(ARGV[5])

if redis.call('SCARD', setKey) >= maxProducers then
	return 0
end
redis.call('SADD', setKey, producerID)
redis.call('EXPIRE', setKey, ttlSec)
redis.call('HSET', hashKey, tokenHash, sessionJSON)
redis.call('EXPIRE', hashKey, ttlSec)
return 1
`
	res, err := h.rdb.Eval(ctx, script,
		[]string{keyRoomProducers(roomID), keyRoomTokens(roomID)},
		MaxProducersPerRoom, producerID, tokenHash, sessionJSON, int(RoomTTL.Seconds()),
	).Int()
	if err != nil {
		return false, err
	}
	return res == 1, nil
}

func (h *Hub) recordPINFailure(ctx context.Context, meta RoomMeta, ipKey string) error {
	// Atomically increment per-IP and cumulative room PIN failure counters, set 30s IP lockout
	// at 5 failures, and return shouldRotate=1 to the exact single caller crossing 25 failures.
	const script = `
local ipFailKey = KEYS[1]
local ipLockKey = KEYS[2]
local cumFailKey = KEYS[3]
local maxIPFails = tonumber(ARGV[1])
local lockTTL = tonumber(ARGV[2])
local maxCumFails = tonumber(ARGV[3])
local roomTTL = tonumber(ARGV[4])

local ipFails = redis.call('INCR', ipFailKey)
if ipFails == 1 then
	redis.call('EXPIRE', ipFailKey, lockTTL)
end

local locked = 0
if ipFails >= maxIPFails then
	redis.call('SET', ipLockKey, '1', 'EX', lockTTL)
	redis.call('DEL', ipFailKey)
	locked = 1
end

local cumFails = redis.call('INCR', cumFailKey)
if cumFails == 1 then
	redis.call('EXPIRE', cumFailKey, roomTTL)
end

local shouldRotate = 0
if cumFails >= maxCumFails then
	redis.call('SET', cumFailKey, '0', 'EX', roomTTL)
	shouldRotate = 1
end

return {locked, shouldRotate}
`
	res, err := h.rdb.Eval(ctx, script,
		[]string{
			keyIPFailures(meta.RoomID, ipKey),
			keyIPLockout(meta.RoomID, ipKey),
			keyCumulativeFailures(meta.RoomID),
		},
		MaxFailedPINAttemptsPerIP,
		int(PINLockoutDuration.Seconds()),
		MaxCumulativePINFailures,
		int(RoomTTL.Seconds()),
	).Int64Slice()
	if err != nil {
		return err
	}

	lockedNow := len(res) > 0 && res[0] == 1
	shouldRotate := len(res) > 1 && res[1] == 1

	if shouldRotate {
		if newPIN, genErr := generateSixDigitPIN(); genErr == nil {
			meta.PIN = newPIN
			if saveErr := h.saveRoomMeta(ctx, meta); saveErr == nil {
				_ = h.broadcast(ctx, meta.RoomID, RoleHost, WireMessage{
					Type:       "pin_rotated",
					RoomID:     meta.RoomID,
					SenderRole: RoleSystem,
					NewPIN:     newPIN,
					Message:    "Pairing PIN automatically rotated after 25 failed attempts",
					Timestamp:  h.now(),
				})
			}
		}
	}

	if lockedNow {
		return ErrPINLockedOut
	}
	return ErrInvalidPIN
}

// AuthenticateBearer validates a Bearer token against the room's host token or minted producer sessions.
func (h *Hub) AuthenticateBearer(ctx context.Context, roomID, rawToken string) (AuthContext, error) {
	if strings.TrimSpace(rawToken) == "" {
		return AuthContext{}, ErrUnauthorized
	}

	meta, err := h.loadRoomMeta(ctx, roomID)
	if err != nil {
		if errors.Is(err, ErrRoomNotFound) {
			return AuthContext{}, ErrUnauthorized
		}
		return AuthContext{}, err
	}

	tokenHash := hashSecret(rawToken)
	if subtle.ConstantTimeCompare([]byte(tokenHash), []byte(meta.HostTokenHash)) == 1 {
		return AuthContext{
			RoomID:    roomID,
			Role:      RoleHost,
			Principal: meta.HostUserID,
			Label:     "macOS Host",
			TokenHash: tokenHash,
		}, nil
	}

	rawSession, err := h.rdb.HGet(ctx, keyRoomTokens(roomID), tokenHash).Result()
	if err != nil {
		if errors.Is(err, redis.Nil) {
			return AuthContext{}, ErrUnauthorized
		}
		return AuthContext{}, err
	}

	var session ProducerSession
	if err := json.Unmarshal([]byte(rawSession), &session); err != nil {
		return AuthContext{}, ErrUnauthorized
	}

	return AuthContext{
		RoomID:    roomID,
		Role:      RoleProducer,
		Principal: session.ProducerID,
		Label:     session.Label,
		TokenHash: tokenHash,
	}, nil
}

// CurrentPIN returns the room's active 6-digit PIN (host-authenticated callers only).
func (h *Hub) CurrentPIN(ctx context.Context, roomID string) (string, error) {
	meta, err := h.loadRoomMeta(ctx, roomID)
	if err != nil {
		return "", err
	}
	return meta.PIN, nil
}

// GetState loads the current room state from Redis.
func (h *Hub) GetState(ctx context.Context, roomID string) (RoomState, error) {
	return h.loadRoomState(ctx, roomID)
}

// RoomExists reports whether the director room metadata currently exists in Redis.
func (h *Hub) RoomExists(ctx context.Context, roomID string) (bool, error) {
	if strings.TrimSpace(roomID) == "" {
		return false, nil
	}
	n, err := h.rdb.Exists(ctx, keyRoomMeta(roomID)).Result()
	if err != nil {
		return false, err
	}
	return n > 0, nil
}

// beginPreAuth registers an in-progress pre-auth WebSocket handshake on h.wg under h.mu
// so Shutdown always waits for pre-auth sockets to close cleanly.
func (h *Hub) beginPreAuth() bool {
	h.mu.Lock()
	defer h.mu.Unlock()
	if h.shuttingDown.Load() {
		return false
	}
	h.wg.Add(1)
	return true
}

func (h *Hub) endPreAuth() {
	h.wg.Done()
}

// RevokeProducer removes a producer session from Redis, closes matching local WebSocket
// connections, and publishes a producer_revoked control event so all pods close matching sockets.
func (h *Hub) RevokeProducer(ctx context.Context, auth AuthContext) error {
	if auth.Role != RoleProducer {
		return nil
	}
	pipe := h.rdb.Pipeline()
	pipe.SRem(ctx, keyRoomProducers(auth.RoomID), auth.Principal)
	pipe.HDel(ctx, keyRoomTokens(auth.RoomID), auth.TokenHash)
	if _, err := pipe.Exec(ctx); err != nil {
		return err
	}

	h.closeLocalProducer(auth.RoomID, auth.Principal, auth.TokenHash)

	env := PubSubEnvelope{
		OriginPodID:      h.podID,
		RoomID:           auth.RoomID,
		ControlType:      controlProducerRevoked,
		RevokedPrincipal: auth.Principal,
		RevokedTokenHash: auth.TokenHash,
	}
	raw, err := json.Marshal(env)
	if err != nil {
		return err
	}
	return h.rdb.Publish(ctx, roomPubSubChannel(auth.RoomID), raw).Err()
}

func (h *Hub) closeLocalProducer(roomID, producerID, tokenHash string) {
	h.mu.RLock()
	roomConns := h.rooms[roomID]
	var victims []*clientConn
	for _, c := range roomConns {
		if c.role != RoleProducer {
			continue
		}
		if (producerID != "" && c.principal == producerID) || (tokenHash != "" && c.tokenHash == tokenHash) {
			victims = append(victims, c)
		}
	}
	h.mu.RUnlock()

	for _, c := range victims {
		c.closeWithReason(websocket.ClosePolicyViolation, "producer session revoked")
	}
}

// mutateRoomState performs an optimistic CAS (WATCH/MULTI/EXEC) update on room state in Redis
// with jittered context-aware retry backoff (2ms-25ms) so concurrent host telemetry updates
// never clobber staged edits or dropped markers.
func (h *Hub) mutateRoomState(ctx context.Context, roomID string, mutate func(*RoomState) error) (RoomState, error) {
	stateKey := keyRoomState(roomID)
	var updated RoomState
	for attempt := range maxStateCASRetries {
		err := h.rdb.Watch(ctx, func(tx *redis.Tx) error {
			raw, err := tx.Get(ctx, stateKey).Bytes()
			if err != nil {
				if errors.Is(err, redis.Nil) {
					return ErrRoomNotFound
				}
				return err
			}
			var state RoomState
			if err := json.Unmarshal(raw, &state); err != nil {
				return err
			}
			if state.Markers == nil {
				state.Markers = []Marker{}
			}
			if err := mutate(&state); err != nil {
				return err
			}
			if state.Markers == nil {
				state.Markers = []Marker{}
			}
			encoded, err := json.Marshal(state)
			if err != nil {
				return err
			}
			_, err = tx.TxPipelined(ctx, func(pipe redis.Pipeliner) error {
				pipe.Set(ctx, stateKey, encoded, RoomTTL)
				return nil
			})
			if err == nil {
				updated = state
			}
			return err
		}, stateKey)
		if err == nil {
			return updated, nil
		}
		if errors.Is(err, redis.TxFailedErr) {
			if attempt+1 < maxStateCASRetries {
				delay := casRetryBackoff(attempt)
				timer := time.NewTimer(delay)
				select {
				case <-ctx.Done():
					timer.Stop()
					return RoomState{}, ctx.Err()
				case <-timer.C:
				}
			}
			continue
		}
		return RoomState{}, err
	}
	return RoomState{}, fmt.Errorf("room state update conflict after %d retries", maxStateCASRetries)
}

func casRetryBackoff(attempt int) time.Duration {
	ceiling := stateCASBackoffMin << min(attempt, 4)
	if ceiling > stateCASBackoffMax {
		ceiling = stateCASBackoffMax
	}
	spread := ceiling - stateCASBackoffMin
	if spread <= 0 {
		return stateCASBackoffMin
	}
	return stateCASBackoffMin + time.Duration(mathrand.Int64N(int64(spread)+1))
}

// HandleCommand executes a director command (state update, staged edit buffer, marker, IFB cue, playback)
// and fans out the resulting event across all pods via Redis Pub/Sub.
func (h *Hub) HandleCommand(ctx context.Context, auth AuthContext, cmd Command) (WireMessage, error) {
	if h.shuttingDown.Load() {
		return WireMessage{}, ErrShuttingDown
	}

	now := h.now()
	switch strings.TrimSpace(cmd.Type) {
	case "updateState", "hostState":
		if auth.Role != RoleHost {
			return WireMessage{}, ErrForbidden
		}
		if cmd.Text != "" && len(cmd.Text) > MaxStagedScriptBytes {
			return WireMessage{}, fmt.Errorf("%w: script text exceeds 64 KiB cap", ErrInvalidCommand)
		}
		if security.ContainsSecret(cmd.ScriptID) || security.ContainsSecret(cmd.ScriptTitle) || security.ContainsSecret(cmd.Text) {
			return WireMessage{}, ErrSecretDetected
		}
		state, err := h.mutateRoomState(ctx, auth.RoomID, func(state *RoomState) error {
			if cmd.ScriptID != "" {
				state.ScriptID = cmd.ScriptID
			}
			if cmd.ScriptTitle != "" {
				state.ScriptTitle = cmd.ScriptTitle
			}
			if cmd.Text != "" {
				state.ScriptText = cmd.Text
			}
			if cmd.ReadCharCount != nil {
				state.ReadCharCount = max(0, *cmd.ReadCharCount)
			}
			if cmd.IsPlaying != nil {
				state.IsPlaying = *cmd.IsPlaying
			}
			if cmd.IsListening != nil {
				state.IsListening = *cmd.IsListening
			}
			if cmd.Speed != nil && !math.IsNaN(*cmd.Speed) && !math.IsInf(*cmd.Speed, 0) && *cmd.Speed > 0 {
				state.Speed = *cmd.Speed
			}
			state.UpdatedAt = now
			return nil
		})
		if err != nil {
			return WireMessage{}, err
		}
		msg := WireMessage{
			Type:       "state",
			RoomID:     auth.RoomID,
			SenderRole: auth.Role,
			SenderID:   auth.Principal,
			State:      &state,
			RequestID:  cmd.RequestID,
			Timestamp:  now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	case "stageTextUpdate":
		if strings.TrimSpace(cmd.Text) == "" {
			return WireMessage{}, fmt.Errorf("%w: stageTextUpdate requires non-empty text", ErrInvalidCommand)
		}
		if len(cmd.Text) > MaxStagedScriptBytes {
			return WireMessage{}, fmt.Errorf("%w: staged edit exceeds 64 KiB cap", ErrInvalidCommand)
		}
		if security.ContainsSecret(cmd.Text) || security.ContainsSecret(cmd.AuthorLabel) {
			return WireMessage{}, ErrSecretDetected
		}
		author := sanitizeLabel(cmd.AuthorLabel, MaxAuthorLabelRunes)
		if author == "" {
			author = auth.Label
		}
		var clampedReq *int
		if cmd.RequestedReadCharCount != nil {
			v := min(max(0, *cmd.RequestedReadCharCount), len([]rune(cmd.Text)))
			clampedReq = &v
		}
		edit := &StagedScriptEdit{
			ID:                     uuid.NewString(),
			ProposedText:           cmd.Text,
			AuthorLabel:            author,
			StagedAt:               now,
			RequestedReadCharCount: clampedReq,
		}
		state, err := h.mutateRoomState(ctx, auth.RoomID, func(state *RoomState) error {
			// Non-jumpy guarantee: staging queues the edit WITHOUT mutating live ScriptText.
			state.PendingStagedEdit = edit
			state.UpdatedAt = now
			return nil
		})
		if err != nil {
			return WireMessage{}, err
		}
		msg := WireMessage{
			Type:       "staged_edit",
			RoomID:     auth.RoomID,
			SenderRole: auth.Role,
			SenderID:   auth.Principal,
			StagedEdit: edit,
			State:      &state,
			RequestID:  cmd.RequestID,
			Timestamp:  now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	case "applyStagedEdit":
		if auth.Role != RoleHost {
			return WireMessage{}, ErrForbidden
		}
		isSafe := true
		if cmd.IsSafeBoundary != nil {
			isSafe = *cmd.IsSafeBoundary
		}
		force := false
		if cmd.Force != nil {
			force = *cmd.Force
		}
		if !isSafe && !force {
			return WireMessage{}, fmt.Errorf("%w: cannot apply staged edit outside safe boundary without force", ErrInvalidCommand)
		}

		var applied *AppliedStagedEditResult
		state, err := h.mutateRoomState(ctx, auth.RoomID, func(state *RoomState) error {
			if state.PendingStagedEdit == nil {
				return fmt.Errorf("%w: no pending staged edit to apply", ErrInvalidCommand)
			}
			edit := *state.PendingStagedEdit
			var anchored int
			if edit.RequestedReadCharCount != nil {
				anchored = min(max(0, *edit.RequestedReadCharCount), len([]rune(edit.ProposedText)))
			} else {
				anchored = RealignReadOffset(state.ScriptText, state.ReadCharCount, edit.ProposedText)
			}
			state.ScriptText = edit.ProposedText
			state.ReadCharCount = anchored
			state.PendingStagedEdit = nil
			state.AppliedEditCount++
			state.UpdatedAt = now
			applied = &AppliedStagedEditResult{
				Edit:                  edit,
				CommittedText:         edit.ProposedText,
				AnchoredReadCharCount: anchored,
			}
			return nil
		})
		if err != nil {
			return WireMessage{}, err
		}
		msg := WireMessage{
			Type:        "staged_edit_applied",
			RoomID:      auth.RoomID,
			SenderRole:  auth.Role,
			SenderID:    auth.Principal,
			AppliedEdit: applied,
			State:       &state,
			RequestID:   cmd.RequestID,
			Timestamp:   now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	case "discardStagedEdit":
		if auth.Role != RoleHost {
			return WireMessage{}, ErrForbidden
		}
		state, err := h.mutateRoomState(ctx, auth.RoomID, func(state *RoomState) error {
			if state.PendingStagedEdit == nil {
				return fmt.Errorf("%w: no pending staged edit to discard", ErrInvalidCommand)
			}
			state.PendingStagedEdit = nil
			state.DiscardedEditCount++
			state.UpdatedAt = now
			return nil
		})
		if err != nil {
			return WireMessage{}, err
		}
		msg := WireMessage{
			Type:       "staged_edit_discarded",
			RoomID:     auth.RoomID,
			SenderRole: auth.Role,
			SenderID:   auth.Principal,
			State:      &state,
			RequestID:  cmd.RequestID,
			Timestamp:  now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	case "dropMarker":
		if security.ContainsSecret(cmd.Label) {
			return WireMessage{}, ErrSecretDetected
		}
		label := sanitizeLabel(cmd.Label, MaxMarkerLabelRunes)
		if label == "" {
			label = "Marker"
		}
		var dropped Marker
		state, err := h.mutateRoomState(ctx, auth.RoomID, func(state *RoomState) error {
			if len(state.Markers) >= MaxMarkersPerRoom {
				return fmt.Errorf("%w: room marker limit (%d) reached", ErrInvalidCommand, MaxMarkersPerRoom)
			}
			dropped = Marker{
				ID:            uuid.NewString(),
				Label:         label,
				ReadCharCount: state.ReadCharCount,
				AuthorID:      auth.Principal,
				CreatedAt:     now,
			}
			state.Markers = append(state.Markers, dropped)
			state.UpdatedAt = now
			return nil
		})
		if err != nil {
			return WireMessage{}, err
		}
		msg := WireMessage{
			Type:       "marker",
			RoomID:     auth.RoomID,
			SenderRole: auth.Role,
			SenderID:   auth.Principal,
			Marker:     &dropped,
			State:      &state,
			RequestID:  cmd.RequestID,
			Timestamp:  now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	case "speakProducerCue":
		sanitized, ok := SanitizeProducerCue(cmd.Text)
		if !ok {
			return WireMessage{}, ErrInvalidCue
		}
		// Enforce 5-second per-producer rate limit in Redis across all pods.
		allowed, err := h.rdb.SetNX(ctx, keyCueRateLimit(auth.RoomID, auth.Principal), "1", CueRateLimitInterval).Result()
		if err != nil {
			return WireMessage{}, err
		}
		if !allowed {
			return WireMessage{}, ErrCueRateLimited
		}
		msg := WireMessage{
			Type:       "producer_cue",
			RoomID:     auth.RoomID,
			SenderRole: auth.Role,
			SenderID:   auth.Principal,
			Cue:        sanitized,
			RequestID:  cmd.RequestID,
			Timestamp:  now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	case "pause", "resume", "stop", "rewindSentence", "nextPage", "previousPage", "adjustSpeed", "toggleListening":
		msg := WireMessage{
			Type:       "command",
			RoomID:     auth.RoomID,
			SenderRole: auth.Role,
			SenderID:   auth.Principal,
			Command:    &cmd,
			RequestID:  cmd.RequestID,
			Timestamp:  now,
		}
		if err := h.broadcast(ctx, auth.RoomID, "", msg); err != nil {
			return WireMessage{}, err
		}
		return msg, nil

	default:
		return WireMessage{}, fmt.Errorf("%w: unsupported command type %q", ErrInvalidCommand, cmd.Type)
	}
}

// AttachWebSocket registers an authenticated WebSocket connection, subscribes the pod to the
// room's Redis Pub/Sub channel synchronously before returning, re-verifies producer session
// liveness to close the cross-pod revocation TOCTOU window, loads the initial state snapshot,
// and starts dedicated read/write pumps.
func (h *Hub) AttachWebSocket(ctx context.Context, auth AuthContext, ws *websocket.Conn) error {
	conn := &clientConn{
		id:        uuid.NewString(),
		roomID:    auth.RoomID,
		role:      auth.Role,
		principal: auth.Principal,
		label:     auth.Label,
		tokenHash: auth.TokenHash,
		ws:        ws,
		send:      make(chan []byte, 64),
		done:      make(chan struct{}),
	}

	// Register conn in h.rooms under h.mu (checking shuttingDown and per-room/per-principal caps)
	// BEFORE subscribing so concurrent Shutdown, revocation, or cleanup always observes this client.
	h.mu.Lock()
	if h.shuttingDown.Load() {
		h.mu.Unlock()
		return ErrShuttingDown
	}
	roomConns := h.rooms[auth.RoomID]
	if len(roomConns) >= maxSocketsPerRoom {
		h.mu.Unlock()
		return ErrRoomFull
	}
	principalCount := 0
	for _, existing := range roomConns {
		if existing.principal == auth.Principal {
			principalCount++
		}
	}
	if principalCount >= maxSocketsPerPrincipal {
		h.mu.Unlock()
		return ErrRoomFull
	}
	if roomConns == nil {
		roomConns = make(map[string]*clientConn)
		h.rooms[auth.RoomID] = roomConns
	}
	roomConns[conn.id] = conn
	h.mu.Unlock()

	if err := h.ensureRoomSubscription(ctx, auth.RoomID); err != nil {
		h.detachClient(conn)
		return err
	}

	// Close cross-pod producer revocation TOCTOU window: re-verify token hash still exists
	// in Redis AFTER registering conn and subscribing to the room's revocation channel.
	if auth.Role == RoleProducer {
		exists, err := h.rdb.HExists(ctx, keyRoomTokens(auth.RoomID), auth.TokenHash).Result()
		if err != nil || !exists {
			h.detachClient(conn)
			return ErrUnauthorized
		}
	}

	// Load initial room state snapshot BEFORE h.wg.Add(2) so Shutdown() never stalls
	// waiting on a slow initial Redis read.
	var initPayload []byte
	if state, err := h.loadRoomState(ctx, auth.RoomID); err == nil {
		initMsg := WireMessage{
			Type:       "state",
			RoomID:     auth.RoomID,
			SenderRole: RoleSystem,
			State:      &state,
			Timestamp:  h.now(),
		}
		if raw, marshalErr := json.Marshal(initMsg); marshalErr == nil {
			initPayload = raw
		}
	}

	// Atomically verify hub is still running and conn was not concurrently revoked/closed,
	// then register pump goroutines on h.wg while holding h.mu so Shutdown can never call
	// h.wg.Wait() concurrently with h.wg.Add(2).
	h.mu.Lock()
	if h.shuttingDown.Load() {
		h.mu.Unlock()
		h.detachClient(conn)
		return ErrShuttingDown
	}
	if activeConns, ok := h.rooms[auth.RoomID]; !ok || activeConns[conn.id] != conn {
		h.mu.Unlock()
		conn.close()
		return ErrShuttingDown
	}
	if conn.isClosed() {
		h.mu.Unlock()
		h.detachClient(conn)
		return ErrUnauthorized
	}
	h.wg.Add(2)
	h.mu.Unlock()

	if len(initPayload) > 0 {
		conn.enqueueFrame(initPayload, true)
	}

	go h.writePump(conn)
	go h.readPump(conn, auth)
	return nil
}

func (h *Hub) ensureRoomSubscription(ctx context.Context, roomID string) error {
	h.mu.Lock()
	if h.shuttingDown.Load() {
		h.mu.Unlock()
		return ErrShuttingDown
	}
	if _, exists := h.roomSubs[roomID]; exists {
		h.mu.Unlock()
		return nil
	}
	h.mu.Unlock()

	subCtx, cancel := context.WithCancel(h.rootCtx)
	pubsub := h.rdb.Subscribe(subCtx, roomPubSubChannel(roomID))

	// Synchronously wait for Redis SUBSCRIBE confirmation so cross-pod publishes are never missed.
	confirmCtx, confirmCancel := context.WithTimeout(ctx, 5*time.Second)
	defer confirmCancel()
	if _, err := pubsub.Receive(confirmCtx); err != nil {
		cancel()
		_ = pubsub.Close()
		return fmt.Errorf("subscribe director room %s: %w", roomID, err)
	}

	sub := &roomSubscription{
		pubsub: pubsub,
		cancel: cancel,
	}

	h.mu.Lock()
	if h.shuttingDown.Load() {
		h.mu.Unlock()
		cancel()
		_ = pubsub.Close()
		return ErrShuttingDown
	}
	if _, exists := h.roomSubs[roomID]; exists || len(h.rooms[roomID]) == 0 {
		h.mu.Unlock()
		cancel()
		_ = pubsub.Close()
		return nil
	}
	h.roomSubs[roomID] = sub
	h.wg.Add(1)
	h.mu.Unlock()

	go h.runRoomPubSubLoop(roomID, sub, subCtx)
	return nil
}

func (h *Hub) runRoomPubSubLoop(roomID string, sub *roomSubscription, ctx context.Context) {
	defer h.wg.Done()
	defer func() {
		sub.cancel()
		_ = sub.pubsub.Close()

		var clientsToClose []*clientConn
		h.mu.Lock()
		isActive := h.roomSubs[roomID] == sub
		if isActive {
			delete(h.roomSubs, roomID)
			if !h.shuttingDown.Load() && len(h.rooms[roomID]) > 0 {
				for _, c := range h.rooms[roomID] {
					clientsToClose = append(clientsToClose, c)
				}
			}
		}
		h.mu.Unlock()

		for _, c := range clientsToClose {
			c.closeWithReason(websocket.CloseTryAgainLater, "room pubsub disconnected")
		}
	}()

	ch := sub.pubsub.Channel()
	for {
		select {
		case <-ctx.Done():
			return
		case msg, ok := <-ch:
			if !ok {
				return
			}
			var env PubSubEnvelope
			if err := json.Unmarshal([]byte(msg.Payload), &env); err != nil {
				continue
			}
			// Skip messages originated by this pod (already handled locally).
			if env.OriginPodID == h.podID {
				continue
			}
			if env.ControlType == controlProducerRevoked {
				h.closeLocalProducer(roomID, env.RevokedPrincipal, env.RevokedTokenHash)
				continue
			}
			h.deliverLocal(roomID, env.TargetRole, env.Message)
		}
	}
}

func (h *Hub) readPump(conn *clientConn, auth AuthContext) {
	defer h.wg.Done()
	defer h.detachClient(conn)

	conn.ws.SetReadLimit(MaxWSFrameBytes)
	_ = conn.ws.SetReadDeadline(time.Now().Add(wsPongWait))
	conn.ws.SetPongHandler(func(string) error {
		return conn.ws.SetReadDeadline(time.Now().Add(wsPongWait))
	})

	for {
		_, payload, err := conn.ws.ReadMessage()
		if err != nil {
			return
		}
		if len(payload) > MaxWSFrameBytes {
			return
		}

		var cmd Command
		if err := json.Unmarshal(payload, &cmd); err != nil {
			h.sendErrorToClient(conn, "invalid_json", "command frame must be valid JSON", "")
			continue
		}

		cmdCtx, cancel := context.WithTimeout(h.rootCtx, wsCommandTimeout)
		_, cmdErr := h.HandleCommand(cmdCtx, auth, cmd)
		cancel()
		if cmdErr != nil {
			code := "command_failed"
			switch {
			case errors.Is(cmdErr, ErrForbidden):
				code = "forbidden"
			case errors.Is(cmdErr, ErrCueRateLimited):
				code = "cue_rate_limited"
			case errors.Is(cmdErr, ErrInvalidCue):
				code = "invalid_cue"
			case errors.Is(cmdErr, ErrInvalidCommand):
				code = "invalid_command"
			case errors.Is(cmdErr, ErrSecretDetected):
				code = "secret_firewall_rejected"
			}
			h.sendErrorToClient(conn, code, cmdErr.Error(), cmd.RequestID)
		}
	}
}

func (h *Hub) writePump(conn *clientConn) {
	defer h.wg.Done()
	ticker := time.NewTicker(wsPingPeriod)
	defer ticker.Stop()

	writeCloseAndExit := func() {
		code, reason := conn.getCloseFrame()
		_ = conn.ws.WriteControl(
			websocket.CloseMessage,
			websocket.FormatCloseMessage(code, reason),
			time.Now().Add(wsWriteWait),
		)
		_ = conn.ws.Close()
	}

	for {
		// Prioritize shutdown/revocation/backpressure close over draining buffered messages.
		select {
		case <-conn.done:
			writeCloseAndExit()
			return
		default:
		}

		select {
		case <-conn.done:
			writeCloseAndExit()
			return

		case payload := <-conn.send:
			_ = conn.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := conn.ws.WriteMessage(websocket.TextMessage, payload); err != nil {
				conn.close()
				_ = conn.ws.Close()
				return
			}

		case <-ticker.C:
			_ = conn.ws.SetWriteDeadline(time.Now().Add(wsWriteWait))
			if err := conn.ws.WriteMessage(websocket.PingMessage, nil); err != nil {
				conn.close()
				_ = conn.ws.Close()
				return
			}
		}
	}
}

func (h *Hub) detachClient(conn *clientConn) {
	conn.close()
	h.mu.Lock()
	if roomConns, ok := h.rooms[conn.roomID]; ok {
		delete(roomConns, conn.id)
		if len(roomConns) == 0 {
			delete(h.rooms, conn.roomID)
			if sub, hasSub := h.roomSubs[conn.roomID]; hasSub {
				sub.cancel()
				delete(h.roomSubs, conn.roomID)
			}
		}
	}
	h.mu.Unlock()
}

func (h *Hub) sendErrorToClient(conn *clientConn, code, message, requestID string) {
	msg := WireMessage{
		Type:       "error",
		RoomID:     conn.roomID,
		SenderRole: RoleSystem,
		Error:      code,
		Message:    message,
		RequestID:  requestID,
		Timestamp:  h.now(),
	}
	if raw, err := json.Marshal(msg); err == nil {
		conn.enqueueFrame(raw, true)
	}
}

func (h *Hub) broadcast(ctx context.Context, roomID, targetRole string, msg WireMessage) error {
	h.deliverLocal(roomID, targetRole, msg)

	env := PubSubEnvelope{
		OriginPodID: h.podID,
		RoomID:      roomID,
		TargetRole:  targetRole,
		Message:     msg,
	}
	raw, err := json.Marshal(env)
	if err != nil {
		return err
	}
	return h.rdb.Publish(ctx, roomPubSubChannel(roomID), raw).Err()
}

func (h *Hub) deliverLocal(roomID, targetRole string, msg WireMessage) {
	raw, err := json.Marshal(msg)
	if err != nil {
		return
	}

	h.mu.RLock()
	roomConns := h.rooms[roomID]
	targets := make([]*clientConn, 0, len(roomConns))
	for _, c := range roomConns {
		if targetRole != "" && c.role != targetRole {
			continue
		}
		targets = append(targets, c)
	}
	h.mu.RUnlock()

	isCritical := msg.Type != "state"
	for _, c := range targets {
		c.enqueueFrame(raw, isCritical)
	}
}

// LocalConnectionCount returns the number of active WebSocket connections hosted on this pod for a room.
func (h *Hub) LocalConnectionCount(roomID string) int {
	h.mu.RLock()
	defer h.mu.RUnlock()
	return len(h.rooms[roomID])
}

// Shutdown drains all local WebSocket connections with CloseGoingAway frames, cancels Redis
// Pub/Sub listeners, and waits for all background goroutines to exit before ctx expires.
func (h *Hub) Shutdown(ctx context.Context) error {
	// Set shuttingDown under h.mu so any concurrent AttachWebSocket / ensureRoomSubscription
	// either finishes h.wg.Add before we unlock or sees shuttingDown==true and skips h.wg.Add.
	h.mu.Lock()
	if !h.shuttingDown.CompareAndSwap(false, true) {
		h.mu.Unlock()
		return nil
	}
	h.rootCancel()

	var conns []*clientConn
	for _, roomConns := range h.rooms {
		for _, c := range roomConns {
			conns = append(conns, c)
		}
	}
	for roomID, sub := range h.roomSubs {
		sub.cancel()
		delete(h.roomSubs, roomID)
	}
	h.rooms = make(map[string]map[string]*clientConn)
	h.mu.Unlock()

	for _, c := range conns {
		c.close()
	}

	done := make(chan struct{})
	go func() {
		h.wg.Wait()
		close(done)
	}()

	select {
	case <-done:
		return nil
	case <-ctx.Done():
		return ctx.Err()
	}
}

// Redis storage helpers.

func (h *Hub) saveRoomMeta(ctx context.Context, meta RoomMeta) error {
	raw, err := json.Marshal(meta)
	if err != nil {
		return err
	}
	return h.rdb.Set(ctx, keyRoomMeta(meta.RoomID), raw, RoomTTL).Err()
}

func (h *Hub) loadRoomMeta(ctx context.Context, roomID string) (RoomMeta, error) {
	raw, err := h.rdb.Get(ctx, keyRoomMeta(roomID)).Bytes()
	if err != nil {
		if errors.Is(err, redis.Nil) {
			return RoomMeta{}, ErrRoomNotFound
		}
		return RoomMeta{}, err
	}
	var meta RoomMeta
	if err := json.Unmarshal(raw, &meta); err != nil {
		return RoomMeta{}, err
	}
	return meta, nil
}

func (h *Hub) saveRoomState(ctx context.Context, state RoomState) error {
	if state.Markers == nil {
		state.Markers = []Marker{}
	}
	raw, err := json.Marshal(state)
	if err != nil {
		return err
	}
	return h.rdb.Set(ctx, keyRoomState(state.RoomID), raw, RoomTTL).Err()
}

func (h *Hub) loadRoomState(ctx context.Context, roomID string) (RoomState, error) {
	raw, err := h.rdb.Get(ctx, keyRoomState(roomID)).Bytes()
	if err != nil {
		if errors.Is(err, redis.Nil) {
			return RoomState{}, ErrRoomNotFound
		}
		return RoomState{}, err
	}
	var state RoomState
	if err := json.Unmarshal(raw, &state); err != nil {
		return RoomState{}, err
	}
	if state.Markers == nil {
		state.Markers = []Marker{}
	}
	return state, nil
}

func roomPubSubChannel(roomID string) string {
	return "dante:director:room:" + roomID + ":events"
}

func keyRoomMeta(roomID string) string {
	return "dante:director:room:" + roomID + ":meta"
}

func keyRoomState(roomID string) string {
	return "dante:director:room:" + roomID + ":state"
}

func keyRoomTokens(roomID string) string {
	return "dante:director:room:" + roomID + ":tokens"
}

func keyRoomProducers(roomID string) string {
	return "dante:director:room:" + roomID + ":producers"
}

func keyIPFailures(roomID, ip string) string {
	return "dante:director:room:" + roomID + ":ipfail:" + ip
}

func keyIPLockout(roomID, ip string) string {
	return "dante:director:room:" + roomID + ":iplock:" + ip
}

func keyCumulativeFailures(roomID string) string {
	return "dante:director:room:" + roomID + ":cumfail"
}

func keyCueRateLimit(roomID, producerID string) string {
	return "dante:director:room:" + roomID + ":cuelimit:" + producerID
}

func hashSecret(raw string) string {
	sum := sha256.Sum256([]byte(raw))
	return hex.EncodeToString(sum[:])
}

func generate256BitToken() (string, error) {
	buf := make([]byte, 32)
	if _, err := rand.Read(buf); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(buf), nil
}

func generateSixDigitPIN() (string, error) {
	n, err := rand.Int(rand.Reader, big.NewInt(1_000_000))
	if err != nil {
		return "", err
	}
	return fmt.Sprintf("%06d", n.Int64()), nil
}

func sanitizeLabel(raw string, maxRunes int) string {
	cleaned := strings.Join(strings.Fields(strings.TrimSpace(raw)), " ")
	runes := []rune(cleaned)
	if len(runes) > maxRunes {
		return strings.TrimSpace(string(runes[:maxRunes]))
	}
	return cleaned
}

func normalizeClientIP(ip string) string {
	trimmed := strings.TrimSpace(ip)
	if trimmed == "" {
		return "unknown"
	}
	return trimmed
}

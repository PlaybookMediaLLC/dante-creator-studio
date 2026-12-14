// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"container/list"
	"context"
	"errors"
	"fmt"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/redis/go-redis/v9"
)

const (
	defaultRevocationTTL        = 20 * time.Minute
	defaultMaxRevocationEntries = 100_000
	defaultMaxUserCutoffs       = 50_000
	lazyExpiryTrimBatch         = 4

	redisRevokedSessionPrefix  = "dante:revoked:sid:"
	redisRevokedTokenPrefix    = "dante:revoked:jti:"
	redisRevokedAPIKeyPrefix   = "dante:revoked:apikey:"
	redisRevokedAPIKeyIDPrefix = "dante:revoked:apikeyid:"
	redisRevokedUserPrefix     = "dante:revoked:user:"
)

// ErrRevocationStoreUnavailable indicates the revocation backend (e.g. Redis) could not be reached
// or returned an unexpected transport/decode error. Callers MUST fail closed and may map this to HTTP 503.
var ErrRevocationStoreUnavailable = errors.New("revocation store unavailable")

// Atomic Lua script updating a user's monotonic Unix-nanosecond revocation cutoff and
// preserving the maximum TTL (PX milliseconds) without 53-bit Lua float precision loss.
var redisRevokeUserCutoffScript = redis.NewScript(`
local key = KEYS[1]
local newCutoff = ARGV[1]
local newTTL = tonumber(ARGV[2])

local cur = redis.call('GET', key)
local finalCutoff = newCutoff
if cur and string.match(cur, '^%d+$') then
  if #cur > #newCutoff or (#cur == #newCutoff and cur > newCutoff) then
    finalCutoff = cur
  end
end

local curPTTL = redis.call('PTTL', key)
local finalTTL = newTTL
if curPTTL and curPTTL > finalTTL then
  finalTTL = curPTTL
end

redis.call('SET', key, finalCutoff, 'PX', finalTTL)
return finalCutoff
`)

// RevocationStore tracks revoked Better Auth sessions, JWT IDs (jti), API key SHA-256 hashes,
// API key IDs, and per-user issued-before cutoffs so signed-out, banned, or deprovisioned tokens are rejected immediately.
type RevocationStore interface {
	RevokeSession(ctx context.Context, sessionID string, ttl time.Duration) error
	RevokeTokenID(ctx context.Context, jti string, ttl time.Duration) error
	RevokeAPIKeyHash(ctx context.Context, keyHash string, ttl time.Duration) error
	RevokeAPIKeyID(ctx context.Context, keyID string, ttl time.Duration) error
	RevokeUserTokensBefore(ctx context.Context, userID string, cutoff time.Time, ttl time.Duration) error
	IsRevoked(ctx context.Context, p Principal) (bool, string, error)
}

type expiryEntry struct {
	key       string
	expiresAt time.Time
}

type boundedExpirySet struct {
	entries map[string]*list.Element
	order   *list.List // front = oldest, back = newest
}

func newBoundedExpirySet() boundedExpirySet {
	return boundedExpirySet{
		entries: make(map[string]*list.Element),
		order:   list.New(),
	}
}

func (b *boundedExpirySet) put(key string, expiresAt, now time.Time, maxEntries int) {
	if maxEntries <= 0 {
		maxEntries = defaultMaxRevocationEntries
	}
	// Amortized O(1) lazy trim of already-expired entries from the oldest end.
	for range lazyExpiryTrimBatch {
		front := b.order.Front()
		if front == nil {
			break
		}
		node := front.Value.(*expiryEntry)
		if now.Before(node.expiresAt) {
			break
		}
		b.order.Remove(front)
		delete(b.entries, node.key)
	}

	if elem, ok := b.entries[key]; ok {
		node := elem.Value.(*expiryEntry)
		if expiresAt.After(node.expiresAt) {
			node.expiresAt = expiresAt
		}
		b.order.MoveToBack(elem)
		return
	}

	for len(b.entries) >= maxEntries {
		front := b.order.Front()
		if front == nil {
			break
		}
		node := front.Value.(*expiryEntry)
		b.order.Remove(front)
		delete(b.entries, node.key)
	}

	node := &expiryEntry{key: key, expiresAt: expiresAt}
	b.entries[key] = b.order.PushBack(node)
}

func (b *boundedExpirySet) isActive(key string, now time.Time) bool {
	elem, ok := b.entries[key]
	if !ok {
		return false
	}
	return now.Before(elem.Value.(*expiryEntry).expiresAt)
}

type userCutoffEntry struct {
	key       string
	cutoff    time.Time
	expiresAt time.Time
}

// MemoryRevocationStore is a thread-safe, memory-bounded in-memory RevocationStore
// suitable for single-node deployments, local development, and unit tests.
// User cutoffs are stored in a dedicated bounded O(1) LRU/FIFO map isolated from session/token/api-key churn.
type MemoryRevocationStore struct {
	mu              sync.RWMutex
	sessions        boundedExpirySet
	tokens          boundedExpirySet
	apiKeys         boundedExpirySet
	apiKeyIDs       boundedExpirySet
	userCutoffs     map[string]*list.Element
	userCutoffOrder *list.List // front = oldest, back = newest
	maxEntries      int
	maxUserCutoffs  int
	now             func() time.Time
}

// Compile-time check that MemoryRevocationStore implements RevocationStore.
var _ RevocationStore = (*MemoryRevocationStore)(nil)

// NewMemoryRevocationStore creates an initialized MemoryRevocationStore.
func NewMemoryRevocationStore() *MemoryRevocationStore {
	return NewMemoryRevocationStoreWithClock(nil)
}

// NewMemoryRevocationStoreWithClock creates a MemoryRevocationStore using custom clock nowFn.
func NewMemoryRevocationStoreWithClock(nowFn func() time.Time) *MemoryRevocationStore {
	if nowFn == nil {
		nowFn = time.Now
	}
	return &MemoryRevocationStore{
		sessions:        newBoundedExpirySet(),
		tokens:          newBoundedExpirySet(),
		apiKeys:         newBoundedExpirySet(),
		apiKeyIDs:       newBoundedExpirySet(),
		userCutoffs:     make(map[string]*list.Element),
		userCutoffOrder: list.New(),
		maxEntries:      defaultMaxRevocationEntries,
		maxUserCutoffs:  defaultMaxUserCutoffs,
		now:             nowFn,
	}
}

// RevokeSession marks sessionID as revoked for ttl.
func (s *MemoryRevocationStore) RevokeSession(_ context.Context, sessionID string, ttl time.Duration) error {
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return nil
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	now := s.now().UTC()
	exp := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.sessions.put(sid, exp, now, s.maxEntries)
	return nil
}

// RevokeTokenID marks a JWT jti as revoked for ttl.
func (s *MemoryRevocationStore) RevokeTokenID(_ context.Context, jti string, ttl time.Duration) error {
	id := strings.TrimSpace(jti)
	if id == "" {
		return nil
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	now := s.now().UTC()
	exp := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.tokens.put(id, exp, now, s.maxEntries)
	return nil
}

// RevokeAPIKeyHash marks an API key SHA-256 hex digest as revoked for ttl.
func (s *MemoryRevocationStore) RevokeAPIKeyHash(_ context.Context, keyHash string, ttl time.Duration) error {
	h := strings.ToLower(strings.TrimSpace(keyHash))
	if h == "" {
		return nil
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	now := s.now().UTC()
	exp := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.apiKeys.put(h, exp, now, s.maxEntries)
	return nil
}

// RevokeAPIKeyID marks an API key ID as revoked for ttl.
func (s *MemoryRevocationStore) RevokeAPIKeyID(_ context.Context, keyID string, ttl time.Duration) error {
	id := strings.TrimSpace(keyID)
	if id == "" {
		return nil
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	now := s.now().UTC()
	exp := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()
	s.apiKeyIDs.put(id, exp, now, s.maxEntries)
	return nil
}

// RevokeUserTokensBefore revokes all tokens for userID issued at or before cutoff for ttl.
func (s *MemoryRevocationStore) RevokeUserTokensBefore(_ context.Context, userID string, cutoff time.Time, ttl time.Duration) error {
	uid := strings.TrimSpace(userID)
	if uid == "" {
		return nil
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	now := s.now().UTC()
	if cutoff.IsZero() {
		cutoff = now
	} else {
		cutoff = cutoff.UTC()
	}
	exp := now.Add(ttl)

	s.mu.Lock()
	defer s.mu.Unlock()

	maxCutoffs := s.maxUserCutoffs
	if maxCutoffs <= 0 {
		maxCutoffs = defaultMaxUserCutoffs
	}

	// Amortized O(1) lazy expiry trim from the oldest end without scanning the entire map.
	for range lazyExpiryTrimBatch {
		front := s.userCutoffOrder.Front()
		if front == nil {
			break
		}
		node := front.Value.(*userCutoffEntry)
		if now.Before(node.expiresAt) {
			break
		}
		s.userCutoffOrder.Remove(front)
		delete(s.userCutoffs, node.key)
	}

	if elem, ok := s.userCutoffs[uid]; ok {
		node := elem.Value.(*userCutoffEntry)
		if now.Before(node.expiresAt) {
			if node.cutoff.After(cutoff) {
				cutoff = node.cutoff
			}
			if node.expiresAt.After(exp) {
				exp = node.expiresAt
			}
		}
		node.cutoff = cutoff
		node.expiresAt = exp
		s.userCutoffOrder.MoveToBack(elem)
		return nil
	}

	for len(s.userCutoffs) >= maxCutoffs {
		front := s.userCutoffOrder.Front()
		if front == nil {
			break
		}
		node := front.Value.(*userCutoffEntry)
		s.userCutoffOrder.Remove(front)
		delete(s.userCutoffs, node.key)
	}

	node := &userCutoffEntry{key: uid, cutoff: cutoff, expiresAt: exp}
	s.userCutoffs[uid] = s.userCutoffOrder.PushBack(node)
	return nil
}

// IsRevoked checks whether p's session, jti, api key hash, api key ID, or user issued-at cutoff is revoked.
// If a user has an active revocation cutoff and p.IssuedAt is zero, it fails closed.
func (s *MemoryRevocationStore) IsRevoked(_ context.Context, p Principal) (bool, string, error) {
	now := s.now().UTC()

	s.mu.RLock()
	defer s.mu.RUnlock()

	if sid := strings.TrimSpace(p.SessionID); sid != "" && s.sessions.isActive(sid, now) {
		return true, "session_revoked", nil
	}
	if jti := strings.TrimSpace(p.TokenID); jti != "" && s.tokens.isActive(jti, now) {
		return true, "token_revoked", nil
	}
	if keyHash := strings.ToLower(strings.TrimSpace(p.APIKeyHash)); keyHash != "" && s.apiKeys.isActive(keyHash, now) {
		return true, "api_key_revoked", nil
	}
	if keyID := strings.TrimSpace(p.APIKeyID); keyID != "" && s.apiKeyIDs.isActive(keyID, now) {
		return true, "api_key_revoked", nil
	}
	if uid := strings.TrimSpace(p.UserID); uid != "" {
		if elem, ok := s.userCutoffs[uid]; ok {
			entry := elem.Value.(*userCutoffEntry)
			if now.Before(entry.expiresAt) {
				if p.IssuedAt.IsZero() || !p.IssuedAt.UTC().After(entry.cutoff) {
					return true, "user_tokens_revoked", nil
				}
			}
		}
	}
	return false, "", nil
}

// RedisRevocationStore implements RevocationStore backed by Redis with fail-closed semantics.
type RedisRevocationStore struct {
	client redis.UniversalClient
	now    func() time.Time
}

// Compile-time check that RedisRevocationStore implements RevocationStore.
var _ RevocationStore = (*RedisRevocationStore)(nil)

// NewRedisRevocationStore constructs a RedisRevocationStore using client.
func NewRedisRevocationStore(client redis.UniversalClient) *RedisRevocationStore {
	return &RedisRevocationStore{
		client: client,
		now:    time.Now,
	}
}

// RevokeSession records a revoked session ID in Redis with TTL.
func (r *RedisRevocationStore) RevokeSession(ctx context.Context, sessionID string, ttl time.Duration) error {
	sid := strings.TrimSpace(sessionID)
	if sid == "" {
		return nil
	}
	if r.client == nil {
		return errors.New("redis revocation store not configured")
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	return r.client.Set(ctx, redisRevokedSessionPrefix+sid, "1", ttl).Err()
}

// RevokeTokenID records a revoked JWT jti in Redis with TTL.
func (r *RedisRevocationStore) RevokeTokenID(ctx context.Context, jti string, ttl time.Duration) error {
	id := strings.TrimSpace(jti)
	if id == "" {
		return nil
	}
	if r.client == nil {
		return errors.New("redis revocation store not configured")
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	return r.client.Set(ctx, redisRevokedTokenPrefix+id, "1", ttl).Err()
}

// RevokeAPIKeyHash records a revoked API key SHA-256 hex digest in Redis with TTL.
func (r *RedisRevocationStore) RevokeAPIKeyHash(ctx context.Context, keyHash string, ttl time.Duration) error {
	h := strings.ToLower(strings.TrimSpace(keyHash))
	if h == "" {
		return nil
	}
	if r.client == nil {
		return fmt.Errorf("%w: redis revocation store not configured", ErrRevocationStoreUnavailable)
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	return r.client.Set(ctx, redisRevokedAPIKeyPrefix+h, "1", ttl).Err()
}

// RevokeAPIKeyID records a revoked API key ID in Redis with TTL.
func (r *RedisRevocationStore) RevokeAPIKeyID(ctx context.Context, keyID string, ttl time.Duration) error {
	id := strings.TrimSpace(keyID)
	if id == "" {
		return nil
	}
	if r.client == nil {
		return fmt.Errorf("%w: redis revocation store not configured", ErrRevocationStoreUnavailable)
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	return r.client.Set(ctx, redisRevokedAPIKeyIDPrefix+id, "1", ttl).Err()
}

// RevokeUserTokensBefore atomically stores max(existingCutoff, cutoff) and max(existingPTTL, ttl)
// for userID in Redis via a single Lua script so concurrent events can never downgrade a cutoff or TTL.
func (r *RedisRevocationStore) RevokeUserTokensBefore(ctx context.Context, userID string, cutoff time.Time, ttl time.Duration) error {
	uid := strings.TrimSpace(userID)
	if uid == "" {
		return nil
	}
	if r.client == nil {
		return errors.New("redis revocation store not configured")
	}
	if ttl <= 0 {
		ttl = defaultRevocationTTL
	}
	if cutoff.IsZero() {
		cutoff = r.now().UTC()
	} else {
		cutoff = cutoff.UTC()
	}

	cutoffNano := cutoff.UnixNano()
	if cutoffNano < 0 {
		cutoffNano = 0
	}
	ttlMs := ttl.Milliseconds()
	if ttlMs < 1 {
		ttlMs = 1
	}

	key := redisRevokedUserPrefix + uid
	if err := redisRevokeUserCutoffScript.Run(ctx, r.client, []string{key}, strconv.FormatInt(cutoffNano, 10), ttlMs).Err(); err != nil {
		return fmt.Errorf("atomic user revocation cutoff update: %w", err)
	}
	return nil
}

// IsRevoked checks Redis for revoked session, jti, api key hash, api key ID, or user issued-at cutoff
// in a single pipelined Redis round-trip. Any Redis connectivity or decode error fails closed
// (returns revoked=true and an error wrapping ErrRevocationStoreUnavailable).
func (r *RedisRevocationStore) IsRevoked(ctx context.Context, p Principal) (bool, string, error) {
	if r.client == nil {
		return true, "revocation_store_unconfigured", fmt.Errorf("%w: redis revocation store not configured", ErrRevocationStoreUnavailable)
	}

	sid := strings.TrimSpace(p.SessionID)
	jti := strings.TrimSpace(p.TokenID)
	keyHash := strings.ToLower(strings.TrimSpace(p.APIKeyHash))
	keyID := strings.TrimSpace(p.APIKeyID)
	uid := strings.TrimSpace(p.UserID)

	if sid == "" && jti == "" && keyHash == "" && keyID == "" && uid == "" {
		return false, "", nil
	}

	pipe := r.client.Pipeline()
	var (
		sidCmd  *redis.IntCmd
		jtiCmd  *redis.IntCmd
		hashCmd *redis.IntCmd
		idCmd   *redis.IntCmd
		userCmd *redis.StringCmd
	)
	if sid != "" {
		sidCmd = pipe.Exists(ctx, redisRevokedSessionPrefix+sid)
	}
	if jti != "" {
		jtiCmd = pipe.Exists(ctx, redisRevokedTokenPrefix+jti)
	}
	if keyHash != "" {
		hashCmd = pipe.Exists(ctx, redisRevokedAPIKeyPrefix+keyHash)
	}
	if keyID != "" {
		idCmd = pipe.Exists(ctx, redisRevokedAPIKeyIDPrefix+keyID)
	}
	if uid != "" {
		userCmd = pipe.Get(ctx, redisRevokedUserPrefix+uid)
	}

	_, execErr := pipe.Exec(ctx)

	if sidCmd != nil {
		n, err := sidCmd.Result()
		if err != nil {
			return true, "revocation_store_error", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, err)
		}
		if n > 0 {
			return true, "session_revoked", nil
		}
	}
	if jtiCmd != nil {
		n, err := jtiCmd.Result()
		if err != nil {
			return true, "revocation_store_error", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, err)
		}
		if n > 0 {
			return true, "token_revoked", nil
		}
	}
	if hashCmd != nil {
		n, err := hashCmd.Result()
		if err != nil {
			return true, "revocation_store_error", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, err)
		}
		if n > 0 {
			return true, "api_key_revoked", nil
		}
	}
	if idCmd != nil {
		n, err := idCmd.Result()
		if err != nil {
			return true, "revocation_store_error", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, err)
		}
		if n > 0 {
			return true, "api_key_revoked", nil
		}
	}
	if userCmd != nil {
		rawCutoff, err := userCmd.Result()
		if err != nil && !errors.Is(err, redis.Nil) {
			return true, "revocation_store_error", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, err)
		}
		if err == nil {
			cutoffNano, parseErr := strconv.ParseInt(strings.TrimSpace(rawCutoff), 10, 64)
			if parseErr != nil {
				return true, "revocation_store_corrupt", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, parseErr)
			}
			// Fail closed if JWT omitted iat while user has an active revocation cutoff.
			if p.IssuedAt.IsZero() || p.IssuedAt.UTC().UnixNano() <= cutoffNano {
				return true, "user_tokens_revoked", nil
			}
		}
	}
	if execErr != nil && !errors.Is(execErr, redis.Nil) {
		return true, "revocation_store_error", fmt.Errorf("%w: %w", ErrRevocationStoreUnavailable, execErr)
	}

	return false, "", nil
}

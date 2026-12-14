// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"bytes"
	"container/list"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"slices"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultBetterAuthTimeout   = 5 * time.Second
	defaultAPIKeyCacheTTL      = 30 * time.Second
	defaultMaxAPIKeyCacheSize  = 4096
	defaultAPIKeyVerifyPath    = "/internal/api-key/verify"
	maxBetterAuthResponseBytes = 256 << 10 // 256 KiB
	// APIKeyPrefix is the required prefix for scoped Dante Cloud API keys.
	APIKeyPrefix               = "dante_"
	apiKeyPrefix               = APIKeyPrefix
	minAPIKeyLen               = 12
	maxAPIKeyLen               = 256
)

// HashAPIKey returns the lowercase SHA-256 hex digest of rawKey.
func HashAPIKey(rawKey string) string {
	sum := sha256.Sum256([]byte(rawKey))
	return hex.EncodeToString(sum[:])
}

// BetterAuthConfig configures a BetterAuthClient.
type BetterAuthConfig struct {
	AuthOrigin            string
	APIKeyVerifyPath      string
	InternalServiceSecret string
	HTTPClient            *http.Client
	APIKeyCacheTTL        time.Duration
	MaxCacheEntries       int
	Now                   func() time.Time
}

type apiKeyCacheEntry struct {
	keyHash   string
	principal Principal
	expiresAt time.Time
}

type apiKeyFlight struct {
	done      chan struct{}
	principal Principal
	err       error
}

// BetterAuthClient talks to Better Auth's API key verification and session introspection
// endpoints over a hardened SSRF-safe HTTP client with bounded O(1) SHA-256-keyed caching
// and per-keyHash single-flight request coalescing.
type BetterAuthClient struct {
	origin           string
	apiKeyVerifyPath string
	serviceSecret    string
	httpClient       *http.Client
	apiKeyCacheTTL   time.Duration
	maxCacheEntries  int
	now              func() time.Time

	mu             sync.RWMutex
	apiKeyCache    map[string]*list.Element
	apiKeyOrder    *list.List // front = oldest, back = newest
	apiKeyByID     map[string]map[string]struct{}
	apiKeyByUserID map[string]map[string]struct{}

	flightsMu sync.Mutex
	inFlight  map[string]*apiKeyFlight
}

// NewBetterAuthClient validates cfg and returns a hardened BetterAuthClient.
func NewBetterAuthClient(cfg BetterAuthConfig) (*BetterAuthClient, error) {
	origin := strings.TrimSuffix(strings.TrimSpace(cfg.AuthOrigin), "/")
	if err := ValidateRemoteURL(origin, true); err != nil {
		return nil, fmt.Errorf("invalid AuthOrigin: %w", err)
	}

	verifyPath := strings.TrimSpace(cfg.APIKeyVerifyPath)
	if verifyPath == "" {
		verifyPath = defaultAPIKeyVerifyPath
	} else if !strings.HasPrefix(verifyPath, "/") {
		verifyPath = "/" + verifyPath
	}

	ttl := cfg.APIKeyCacheTTL
	if ttl < 0 {
		ttl = 0
	} else if ttl == 0 {
		ttl = defaultAPIKeyCacheTTL
	}
	maxEntries := cfg.MaxCacheEntries
	if maxEntries <= 0 {
		maxEntries = defaultMaxAPIKeyCacheSize
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	return &BetterAuthClient{
		origin:           origin,
		apiKeyVerifyPath: verifyPath,
		serviceSecret:    strings.TrimSpace(cfg.InternalServiceSecret),
		httpClient:       hardenedHTTPClient(cfg.HTTPClient, defaultBetterAuthTimeout),
		apiKeyCacheTTL:   ttl,
		maxCacheEntries:  maxEntries,
		now:              nowFn,
		apiKeyCache:      make(map[string]*list.Element),
		apiKeyOrder:      list.New(),
		apiKeyByID:       make(map[string]map[string]struct{}),
		apiKeyByUserID:   make(map[string]map[string]struct{}),
		inFlight:         make(map[string]*apiKeyFlight),
	}, nil
}

type apiKeyVerifyRequest struct {
	Key string `json:"key"`
}

type apiKeyVerifyUser struct {
	ID                 string `json:"id"`
	Email              string `json:"email"`
	EmailVerified      bool   `json:"emailVerified"`
	EmailVerifiedSnake bool   `json:"email_verified"`
	Banned             bool   `json:"banned"`
}

type apiKeyVerifyResponse struct {
	Valid            bool                `json:"valid"`
	Error            any                 `json:"error,omitempty"`
	Key              *apiKeyVerifyData   `json:"key,omitempty"`
	User             *apiKeyVerifyUser   `json:"user,omitempty"`
	OrgID            string              `json:"orgId,omitempty"`
	OrgIDSnake       string              `json:"org_id,omitempty"`
	TeamID           string              `json:"teamId,omitempty"`
	TeamIDSnake      string              `json:"team_id,omitempty"`
	WorkspaceID      string              `json:"workspaceId,omitempty"`
	WorkspaceIDSnake string              `json:"workspace_id,omitempty"`
	Role             string              `json:"role,omitempty"`
	Scopes           []string            `json:"scopes,omitempty"`
	Permissions      map[string][]string `json:"permissions,omitempty"`
}

type apiKeyVerifyData struct {
	ID                 string              `json:"id"`
	ReferenceID        string              `json:"referenceId"`
	ReferenceIDSnake   string              `json:"reference_id"`
	UserID             string              `json:"userId"`
	UserIDSnake        string              `json:"user_id"`
	Enabled            *bool               `json:"enabled,omitempty"`
	CreatedAt          string              `json:"createdAt,omitempty"`
	CreatedAtSnake     string              `json:"created_at,omitempty"`
	ExpiresAt          *string             `json:"expiresAt,omitempty"`
	ExpiresAtSn        *string             `json:"expires_at,omitempty"`
	Email              string              `json:"email,omitempty"`
	EmailVerified      bool                `json:"emailVerified,omitempty"`
	EmailVerifiedSnake bool                `json:"email_verified,omitempty"`
	OrgID              string              `json:"orgId,omitempty"`
	OrgIDSnake         string              `json:"org_id,omitempty"`
	TeamID             string              `json:"teamId,omitempty"`
	TeamIDSnake        string              `json:"team_id,omitempty"`
	WorkspaceID        string              `json:"workspaceId,omitempty"`
	WorkspaceIDSnake   string              `json:"workspace_id,omitempty"`
	Role               string              `json:"role,omitempty"`
	Scopes             []string            `json:"scopes,omitempty"`
	Permissions        map[string][]string `json:"permissions,omitempty"`
	Metadata           map[string]any      `json:"metadata,omitempty"`
}

// VerifyAPIKey validates a scoped Better Auth API key prefixed with "dante_".
// Positive results are cached for up to APIKeyCacheTTL keyed strictly by SHA-256(rawKey);
// the raw API key is never persisted in memory. Concurrent cold-cache lookups for the same
// keyHash coalesce via per-keyHash single-flight.
func (c *BetterAuthClient) VerifyAPIKey(ctx context.Context, rawKey string) (Principal, error) {
	if !strings.HasPrefix(rawKey, apiKeyPrefix) ||
		len(rawKey) < minAPIKeyLen ||
		len(rawKey) > maxAPIKeyLen ||
		strings.ContainsAny(rawKey, " \t\r\n") {
		return Principal{}, ErrInvalidAPIKey
	}

	now := c.now().UTC()
	keyHash := HashAPIKey(rawKey)

	if p, ok := c.getCachedAPIKey(keyHash, now); ok {
		return p, nil
	}

	if err := ctx.Err(); err != nil {
		return Principal{}, fmt.Errorf("%w: %w", ErrInvalidAPIKey, err)
	}

	c.flightsMu.Lock()
	if flight, ok := c.inFlight[keyHash]; ok {
		c.flightsMu.Unlock()
		select {
		case <-flight.done:
			if flight.err != nil {
				return Principal{}, flight.err
			}
			return clonePrincipal(flight.principal), nil
		case <-ctx.Done():
			return Principal{}, fmt.Errorf("%w: %w", ErrInvalidAPIKey, ctx.Err())
		}
	}

	// Re-check cache after acquiring flightsMu in case a prior flight just finished.
	if p, ok := c.getCachedAPIKey(keyHash, c.now().UTC()); ok {
		c.flightsMu.Unlock()
		return p, nil
	}

	flight := &apiKeyFlight{done: make(chan struct{})}
	c.inFlight[keyHash] = flight
	c.flightsMu.Unlock()

	go func() {
		fetchTimeout := c.httpClient.Timeout
		if fetchTimeout <= 0 {
			fetchTimeout = defaultBetterAuthTimeout
		}
		fetchCtx, cancel := context.WithTimeout(context.Background(), fetchTimeout)
		defer cancel()

		p, err := c.verifyAPIKeyRemote(fetchCtx, rawKey, keyHash)

		c.flightsMu.Lock()
		flight.principal = p
		flight.err = err
		delete(c.inFlight, keyHash)
		close(flight.done)
		c.flightsMu.Unlock()
	}()

	select {
	case <-flight.done:
		if flight.err != nil {
			return Principal{}, flight.err
		}
		return clonePrincipal(flight.principal), nil
	case <-ctx.Done():
		return Principal{}, fmt.Errorf("%w: %w", ErrInvalidAPIKey, ctx.Err())
	}
}

func (c *BetterAuthClient) getCachedAPIKey(keyHash string, now time.Time) (Principal, bool) {
	if c.apiKeyCacheTTL <= 0 {
		return Principal{}, false
	}
	c.mu.RLock()
	elem, hit := c.apiKeyCache[keyHash]
	if hit {
		entry := elem.Value.(*apiKeyCacheEntry)
		if now.Before(entry.expiresAt) {
			p := clonePrincipal(entry.principal)
			c.mu.RUnlock()
			return p, true
		}
	}
	c.mu.RUnlock()
	return Principal{}, false
}

func (c *BetterAuthClient) verifyAPIKeyRemote(ctx context.Context, rawKey, keyHash string) (Principal, error) {
	now := c.now().UTC()

	reqBody, err := json.Marshal(apiKeyVerifyRequest{Key: rawKey})
	if err != nil {
		return Principal{}, fmt.Errorf("%w: marshal request", ErrInvalidAPIKey)
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodPost, c.origin+c.apiKeyVerifyPath, bytes.NewReader(reqBody))
	if err != nil {
		return Principal{}, fmt.Errorf("%w: %v", ErrInvalidAPIKey, err)
	}
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Accept", "application/json")
	if c.serviceSecret != "" {
		req.Header.Set("X-Internal-Service-Secret", c.serviceSecret)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return Principal{}, fmt.Errorf("%w: verify request failed", ErrInvalidAPIKey)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		return Principal{}, ErrInvalidAPIKey
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBetterAuthResponseBytes))
	if err != nil {
		return Principal{}, ErrInvalidAPIKey
	}

	var parsed apiKeyVerifyResponse
	if err := json.Unmarshal(body, &parsed); err != nil {
		return Principal{}, ErrInvalidAPIKey
	}
	if !parsed.Valid || parsed.Key == nil {
		return Principal{}, ErrInvalidAPIKey
	}

	kd := parsed.Key
	if kd.Enabled != nil && !*kd.Enabled {
		return Principal{}, ErrInvalidAPIKey
	}

	expStr := firstNonEmptyPtr(kd.ExpiresAt, kd.ExpiresAtSn)
	var keyExpiry time.Time
	if expStr != "" {
		parsedExp, err := parseISO8601(expStr)
		if err != nil {
			return Principal{}, ErrInvalidAPIKey
		}
		if !now.Before(parsedExp) {
			return Principal{}, ErrTokenExpired
		}
		keyExpiry = parsedExp
	}

	var topUserID, topEmail string
	var topEmailVerified bool
	if parsed.User != nil {
		if parsed.User.Banned {
			return Principal{}, ErrUserBanned
		}
		topUserID = parsed.User.ID
		topEmail = parsed.User.Email
		topEmailVerified = parsed.User.EmailVerified || parsed.User.EmailVerifiedSnake
	}

	// Strictly resolve identity and authorization fields from authoritative top-level response fields.
	// Client-writable kd.Metadata MUST NEVER be trusted for identity, tenant, role, plan, or email.
	userID := firstNonEmpty(kd.ReferenceID, kd.ReferenceIDSnake, kd.UserID, kd.UserIDSnake, topUserID)
	if userID == "" {
		return Principal{}, ErrInvalidAPIKey
	}
	orgID := firstNonEmpty(kd.OrgID, kd.OrgIDSnake, parsed.OrgID, parsed.OrgIDSnake)
	teamID := firstNonEmpty(kd.TeamID, kd.TeamIDSnake, parsed.TeamID, parsed.TeamIDSnake)
	workspaceID := firstNonEmpty(kd.WorkspaceID, kd.WorkspaceIDSnake, parsed.WorkspaceID, parsed.WorkspaceIDSnake)
	email := firstNonEmpty(kd.Email, topEmail)
	emailVerified := kd.EmailVerified || kd.EmailVerifiedSnake || topEmailVerified
	roleStr := strings.ToLower(firstNonEmpty(kd.Role, parsed.Role))
	var role Role
	if roleStr != "" {
		candidate := Role(roleStr)
		if !candidate.Valid() {
			return Principal{}, ErrInvalidAPIKey
		}
		role = candidate
	}
	scopes := extractAPIKeyScopes(kd, &parsed)

	// Parse authoritative key creation timestamp; leave zero if absent so user revocation cutoffs fail closed.
	var issuedAt time.Time
	if createdStr := firstNonEmpty(kd.CreatedAt, kd.CreatedAtSnake); createdStr != "" {
		if ts, parseErr := parseFlexibleTimestamp(createdStr); parseErr == nil {
			issuedAt = ts
		}
	}

	principal := Principal{
		UserID:        userID,
		Email:         email,
		OrgID:         orgID,
		TeamID:        teamID,
		WorkspaceID:   workspaceID,
		Role:          role,
		AuthMethod:    "api_key",
		EmailVerified: emailVerified,
		IssuedAt:      issuedAt,
		APIKeyID:      strings.TrimSpace(kd.ID),
		APIKeyHash:    keyHash,
		IsAPIKey:      true,
		Scopes:        scopes,
	}

	if c.apiKeyCacheTTL > 0 {
		cacheExp := now.Add(c.apiKeyCacheTTL)
		if !keyExpiry.IsZero() && keyExpiry.Before(cacheExp) {
			cacheExp = keyExpiry
		}
		c.putAPIKeyCache(keyHash, principal, cacheExp, now)
	}

	return clonePrincipal(principal), nil
}

// EvictAPIKeyHash removes a cached API key entry by its SHA-256 hex digest in O(1) time.
func (c *BetterAuthClient) EvictAPIKeyHash(keyHash string) {
	h := strings.ToLower(strings.TrimSpace(keyHash))
	if h == "" {
		return
	}
	c.mu.Lock()
	c.deleteCacheElemLocked(h)
	c.mu.Unlock()
}

// EvictAPIKeyByID removes cached API key entries matching Better Auth API key ID in O(1) time
// without affecting unrelated tenants' cached API keys.
func (c *BetterAuthClient) EvictAPIKeyByID(keyID string) {
	id := strings.TrimSpace(keyID)
	if id == "" {
		return
	}
	c.mu.Lock()
	if hashes, ok := c.apiKeyByID[id]; ok {
		toDelete := make([]string, 0, len(hashes))
		for h := range hashes {
			toDelete = append(toDelete, h)
		}
		for _, h := range toDelete {
			c.deleteCacheElemLocked(h)
		}
		delete(c.apiKeyByID, id)
	}
	c.mu.Unlock()
}

// EvictAPIKeysByUserID removes cached API key entries owned by userID in O(k) time
// without affecting unrelated users' cached API keys.
func (c *BetterAuthClient) EvictAPIKeysByUserID(userID string) {
	uid := strings.TrimSpace(userID)
	if uid == "" {
		return
	}
	c.mu.Lock()
	if hashes, ok := c.apiKeyByUserID[uid]; ok {
		toDelete := make([]string, 0, len(hashes))
		for h := range hashes {
			toDelete = append(toDelete, h)
		}
		for _, h := range toDelete {
			c.deleteCacheElemLocked(h)
		}
		delete(c.apiKeyByUserID, uid)
	}
	c.mu.Unlock()
}

// EvictAllAPIKeys clears the entire API key verification cache.
func (c *BetterAuthClient) EvictAllAPIKeys() {
	c.mu.Lock()
	clear(c.apiKeyCache)
	clear(c.apiKeyByID)
	clear(c.apiKeyByUserID)
	c.apiKeyOrder.Init()
	c.mu.Unlock()
}

func (c *BetterAuthClient) deleteCacheElemLocked(keyHash string) {
	elem, exists := c.apiKeyCache[keyHash]
	if !exists {
		return
	}
	entry := elem.Value.(*apiKeyCacheEntry)
	c.apiKeyOrder.Remove(elem)
	delete(c.apiKeyCache, keyHash)
	if entry.principal.APIKeyID != "" {
		if hashes, ok := c.apiKeyByID[entry.principal.APIKeyID]; ok {
			delete(hashes, keyHash)
			if len(hashes) == 0 {
				delete(c.apiKeyByID, entry.principal.APIKeyID)
			}
		}
	}
	if entry.principal.UserID != "" {
		if hashes, ok := c.apiKeyByUserID[entry.principal.UserID]; ok {
			delete(hashes, keyHash)
			if len(hashes) == 0 {
				delete(c.apiKeyByUserID, entry.principal.UserID)
			}
		}
	}
}

func (c *BetterAuthClient) putAPIKeyCache(keyHash string, p Principal, expiresAt, now time.Time) {
	c.mu.Lock()
	defer c.mu.Unlock()

	// Remove any existing entry for keyHash so its secondary index and list position stay consistent.
	c.deleteCacheElemLocked(keyHash)

	// Amortized O(1) lazy trim of already-expired entries from the oldest end.
	for range lazyExpiryTrimBatch {
		front := c.apiKeyOrder.Front()
		if front == nil {
			break
		}
		entry := front.Value.(*apiKeyCacheEntry)
		if now.Before(entry.expiresAt) {
			break
		}
		c.deleteCacheElemLocked(entry.keyHash)
	}

	for len(c.apiKeyCache) >= c.maxCacheEntries {
		front := c.apiKeyOrder.Front()
		if front == nil {
			break
		}
		entry := front.Value.(*apiKeyCacheEntry)
		c.deleteCacheElemLocked(entry.keyHash)
	}

	// Store a copy with empty Token so raw secrets are never retained in cache.
	cached := clonePrincipal(p)
	cached.Token = ""
	entry := &apiKeyCacheEntry{
		keyHash:   keyHash,
		principal: cached,
		expiresAt: expiresAt,
	}
	c.apiKeyCache[keyHash] = c.apiKeyOrder.PushBack(entry)
	if cached.APIKeyID != "" {
		hashes := c.apiKeyByID[cached.APIKeyID]
		if hashes == nil {
			hashes = make(map[string]struct{}, 1)
			c.apiKeyByID[cached.APIKeyID] = hashes
		}
		hashes[keyHash] = struct{}{}
	}
	if cached.UserID != "" {
		hashes := c.apiKeyByUserID[cached.UserID]
		if hashes == nil {
			hashes = make(map[string]struct{}, 1)
			c.apiKeyByUserID[cached.UserID] = hashes
		}
		hashes[keyHash] = struct{}{}
	}
}

type getSessionResponse struct {
	Session *betterAuthSession `json:"session"`
	User    *betterAuthUser    `json:"user"`
}

type betterAuthSession struct {
	ID                   string `json:"id"`
	UserID               string `json:"userId"`
	ExpiresAt            string `json:"expiresAt"`
	CreatedAt            string `json:"createdAt"`
	ActiveOrganizationID string `json:"activeOrganizationId"`
	ActiveTeamID         string `json:"activeTeamId"`
	WorkspaceID          string `json:"workspaceId"`
	AuthMethod           string `json:"authMethod"`
	SSOProvider          string `json:"ssoProvider"`
	MFAVerified          bool   `json:"mfaVerified"`
}

type betterAuthUser struct {
	ID            string `json:"id"`
	Email         string `json:"email"`
	EmailVerified bool   `json:"emailVerified"`
	Banned        bool   `json:"banned"`
	Role          string `json:"role"`
}

// VerifySessionToken introspects an opaque Better Auth session bearer token
// via GET <AuthOrigin>/api/auth/get-session and rejects banned or expired sessions.
func (c *BetterAuthClient) VerifySessionToken(ctx context.Context, bearerToken string) (Principal, error) {
	tok := strings.TrimSpace(bearerToken)
	if tok == "" || len(tok) > maxJWTBytes || strings.ContainsAny(tok, " \t\r\n") {
		return Principal{}, ErrMalformedToken
	}

	req, err := http.NewRequestWithContext(ctx, http.MethodGet, c.origin+"/api/auth/get-session", http.NoBody)
	if err != nil {
		return Principal{}, ErrMalformedToken
	}
	req.Header.Set("Accept", "application/json")
	req.Header.Set("Authorization", "Bearer "+tok)
	if c.serviceSecret != "" {
		req.Header.Set("X-Internal-Service-Secret", c.serviceSecret)
	}

	resp, err := c.httpClient.Do(req)
	if err != nil {
		return Principal{}, fmt.Errorf("%w: session lookup failed", ErrMalformedToken)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		return Principal{}, ErrMalformedToken
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxBetterAuthResponseBytes))
	if err != nil {
		return Principal{}, ErrMalformedToken
	}

	var parsed getSessionResponse
	if err := json.Unmarshal(body, &parsed); err != nil {
		return Principal{}, ErrMalformedClaims
	}
	if parsed.Session == nil || parsed.User == nil {
		return Principal{}, ErrMalformedClaims
	}
	if parsed.User.Banned {
		return Principal{}, ErrUserBanned
	}

	now := c.now().UTC()
	expStr := strings.TrimSpace(parsed.Session.ExpiresAt)
	if expStr == "" {
		return Principal{}, ErrMalformedClaims
	}
	exp, err := parseISO8601(expStr)
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	if !now.Before(exp) {
		return Principal{}, ErrTokenExpired
	}

	userID := strings.TrimSpace(parsed.User.ID)
	if userID == "" {
		return Principal{}, ErrMalformedClaims
	}
	sessionID := strings.TrimSpace(parsed.Session.ID)
	if sessionID == "" {
		return Principal{}, ErrMalformedClaims
	}
	if sessUserID := strings.TrimSpace(parsed.Session.UserID); sessUserID != "" && sessUserID != userID {
		return Principal{}, ErrMalformedClaims
	}

	var issuedAt time.Time
	if strings.TrimSpace(parsed.Session.CreatedAt) != "" {
		if ts, err := parseISO8601(parsed.Session.CreatedAt); err == nil {
			issuedAt = ts
		}
	}

	authMethod := strings.TrimSpace(parsed.Session.AuthMethod)
	if authMethod == "" {
		authMethod = "session"
	} else if strings.EqualFold(authMethod, "api_key") {
		return Principal{}, ErrMalformedClaims
	}

	var role Role
	if candidate := Role(strings.TrimSpace(parsed.User.Role)); candidate.Valid() {
		role = candidate
	}

	orgID := strings.TrimSpace(parsed.Session.ActiveOrganizationID)
	wsID := strings.TrimSpace(parsed.Session.WorkspaceID)
	if orgID == "" && wsID == "" {
		wsID = "personal:" + userID
	}

	return Principal{
		UserID:        userID,
		Email:         strings.TrimSpace(parsed.User.Email),
		OrgID:         orgID,
		TeamID:        strings.TrimSpace(parsed.Session.ActiveTeamID),
		WorkspaceID:   wsID,
		Role:          role,
		SessionID:     sessionID,
		AuthMethod:    authMethod,
		SSOProvider:   strings.TrimSpace(parsed.Session.SSOProvider),
		MFAVerified:   parsed.Session.MFAVerified,
		EmailVerified: parsed.User.EmailVerified,
		IssuedAt:      issuedAt,
	}, nil
}

// PolicySnapshot captures authoritative live organization membership and security posture.
type PolicySnapshot struct {
	OrgID               string
	DefaultWorkspaceID  string
	AllowedWorkspaces   []string
	Role                Role
	PlanTier            string
	EnforceLocalOnlyNDA bool
	AllowHostedAI       bool
	SSOEnforced         bool
	RequireMFA          bool
	ActiveMember        bool
}

// LivePolicyResolver resolves live organization membership and security policy from the database
// so stale JWT claims can never retain revoked roles, plans, or relaxed security settings.
type LivePolicyResolver func(ctx context.Context, p Principal) (PolicySnapshot, error)

// CompositeAuthenticatorConfig configures a CompositeAuthenticator.
type CompositeAuthenticatorConfig struct {
	JWKS                     TokenVerifier
	BetterAuth               *BetterAuthClient
	Revocation               RevocationStore
	LivePolicyResolver       LivePolicyResolver
	AllowOpaqueSessionTokens bool
}

// CompositeAuthenticator implements TokenVerifier by dispatching scoped API keys ("dante_..."),
// JWTs (3 dot-separated segments), and optional opaque Better Auth session tokens, then enforcing
// instant revocation and authoritative live org membership/MFA/SSO policies.
type CompositeAuthenticator struct {
	jwks                     TokenVerifier
	betterAuth               *BetterAuthClient
	revocation               RevocationStore
	livePolicyResolver       LivePolicyResolver
	allowOpaqueSessionTokens bool
}

// Compile-time check that CompositeAuthenticator implements TokenVerifier.
var _ TokenVerifier = (*CompositeAuthenticator)(nil)

// NewCompositeAuthenticator constructs a CompositeAuthenticator from cfg.
func NewCompositeAuthenticator(cfg CompositeAuthenticatorConfig) *CompositeAuthenticator {
	return &CompositeAuthenticator{
		jwks:                     cfg.JWKS,
		betterAuth:               cfg.BetterAuth,
		revocation:               cfg.Revocation,
		livePolicyResolver:       cfg.LivePolicyResolver,
		allowOpaqueSessionTokens: cfg.AllowOpaqueSessionTokens,
	}
}

// VerifyToken authenticates rawToken, enforces revocation, and applies live organization policy.
func (a *CompositeAuthenticator) VerifyToken(ctx context.Context, rawToken string) (Principal, error) {
	token := strings.TrimSpace(rawToken)
	if token == "" || len(token) > maxJWTBytes {
		return Principal{}, ErrMalformedToken
	}

	var (
		p   Principal
		err error
	)

	switch {
	case strings.HasPrefix(token, apiKeyPrefix):
		if a.betterAuth == nil {
			return Principal{}, ErrInvalidAPIKey
		}
		p, err = a.betterAuth.VerifyAPIKey(ctx, token)
	case strings.Count(token, ".") == 2:
		if a.jwks == nil {
			return Principal{}, ErrMalformedToken
		}
		p, err = a.jwks.VerifyToken(ctx, token)
	case a.betterAuth != nil && a.allowOpaqueSessionTokens:
		p, err = a.betterAuth.VerifySessionToken(ctx, token)
	default:
		return Principal{}, ErrMalformedToken
	}
	if err != nil {
		return Principal{}, err
	}

	if a.revocation != nil {
		revoked, reason, revErr := a.revocation.IsRevoked(ctx, p)
		if revErr != nil {
			return Principal{}, fmt.Errorf("%w: %w", ErrTokenRevoked, revErr)
		}
		if revoked {
			return Principal{}, fmt.Errorf("%w: %s", ErrTokenRevoked, reason)
		}
	}

	if a.livePolicyResolver != nil && strings.TrimSpace(p.OrgID) != "" {
		snap, polErr := a.livePolicyResolver(ctx, p)
		if polErr != nil {
			return Principal{}, polErr
		}
		if !snap.ActiveMember {
			return Principal{}, ErrMembershipRevoked
		}
		if snap.OrgID != "" {
			p.OrgID = snap.OrgID
		}
		wsID := strings.TrimSpace(p.WorkspaceID)
		defWS := strings.TrimSpace(snap.DefaultWorkspaceID)
		if wsID == "" || wsID == p.OrgID {
			if defWS != "" {
				p.WorkspaceID = defWS
			}
		} else if !isWorkspaceAllowed(wsID, p.OrgID, snap) {
			return Principal{}, ErrCrossTenantWorkspace
		}
		if p.IsAPIKey {
			if !p.Role.Valid() {
				return Principal{}, ErrInvalidAPIKey
			}
			if !snap.Role.Valid() {
				return Principal{}, ErrMembershipRevoked
			}
			if snap.Role.Rank() < p.Role.Rank() {
				p.Role = snap.Role
			}
		} else {
			p.Role = snap.Role
		}
		p.PlanTier = snap.PlanTier
		p.EnforceLocalOnlyNDA = snap.EnforceLocalOnlyNDA
		p.AllowHostedAI = snap.AllowHostedAI

		if snap.RequireMFA && !p.MFAVerified {
			return Principal{}, ErrMFARequired
		}
		if snap.SSOEnforced && p.AuthMethod != "sso" {
			return Principal{}, ErrSSORequired
		}
	}

	return p, nil
}

func clonePrincipal(p Principal) Principal {
	if p.Scopes != nil {
		p.Scopes = slices.Clone(p.Scopes)
	}
	return p
}

func firstNonEmpty(vals ...string) string {
	for _, v := range vals {
		if trimmed := strings.TrimSpace(v); trimmed != "" {
			return trimmed
		}
	}
	return ""
}

func firstNonEmptyPtr(vals ...*string) string {
	for _, v := range vals {
		if v != nil {
			if trimmed := strings.TrimSpace(*v); trimmed != "" {
				return trimmed
			}
		}
	}
	return ""
}

func isWorkspaceAllowed(wsID, orgID string, snap PolicySnapshot) bool {
	if wsID == "" {
		return true
	}
	if orgID != "" && wsID == orgID {
		return true
	}
	if defWS := strings.TrimSpace(snap.DefaultWorkspaceID); defWS != "" && wsID == defWS {
		return true
	}
	for _, allowed := range snap.AllowedWorkspaces {
		if strings.TrimSpace(allowed) == wsID {
			return true
		}
	}
	return false
}

func extractAPIKeyScopes(kd *apiKeyVerifyData, resp *apiKeyVerifyResponse) []string {
	seen := make(map[string]struct{})
	out := make([]string, 0)
	addScope := func(raw string) {
		trimmed := strings.TrimSpace(raw)
		if trimmed == "" {
			return
		}
		key := strings.ToLower(trimmed)
		if _, exists := seen[key]; exists {
			return
		}
		seen[key] = struct{}{}
		out = append(out, trimmed)
	}
	addPermissions := func(perms map[string][]string) {
		if len(perms) == 0 {
			return
		}
		resources := make([]string, 0, len(perms))
		for resource := range perms {
			resources = append(resources, resource)
		}
		slices.Sort(resources)
		for _, resource := range resources {
			res := strings.TrimSpace(resource)
			if res == "" {
				continue
			}
			actions := slices.Clone(perms[resource])
			slices.Sort(actions)
			for _, action := range actions {
				act := strings.TrimSpace(action)
				if act == "" {
					continue
				}
				addScope(res + ":" + act)
			}
		}
	}

	if kd != nil {
		for _, s := range kd.Scopes {
			addScope(s)
		}
		addPermissions(kd.Permissions)
	}
	if resp != nil {
		for _, s := range resp.Scopes {
			addScope(s)
		}
		addPermissions(resp.Permissions)
	}
	if len(out) == 0 {
		return nil
	}
	return out
}

func parseFlexibleTimestamp(raw string) (time.Time, error) {
	if t, err := parseISO8601(raw); err == nil {
		return t, nil
	}
	trimmed := strings.TrimSpace(raw)
	if n, err := strconv.ParseInt(trimmed, 10, 64); err == nil && n > 0 {
		if n > 1_000_000_000_000 { // Unix milliseconds
			return time.UnixMilli(n).UTC(), nil
		}
		if n <= maxNumericDateUnix {
			return time.Unix(n, 0).UTC(), nil
		}
	}
	return time.Time{}, errors.New("invalid timestamp")
}

func parseISO8601(raw string) (time.Time, error) {
	trimmed := strings.TrimSpace(raw)
	if t, err := time.Parse(time.RFC3339Nano, trimmed); err == nil {
		return t.UTC(), nil
	}
	if t, err := time.Parse(time.RFC3339, trimmed); err == nil {
		return t.UTC(), nil
	}
	return time.Time{}, errors.New("invalid iso8601 timestamp")
}

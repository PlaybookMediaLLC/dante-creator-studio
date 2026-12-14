// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

// Package auth provides pure-Go ES256 and EdDSA (Ed25519) JWKS JWT verification
// and HTTP authentication/RBAC middleware for Dante Cloud.
package auth

import (
	"context"
	"crypto/ecdh"
	"crypto/ecdsa"
	"crypto/ed25519"
	"crypto/elliptic"
	"crypto/sha256"
	"crypto/tls"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"math"
	"math/big"
	"net/http"
	"net/netip"
	"net/url"
	"strconv"
	"strings"
	"sync"
	"time"
)

const (
	defaultCacheTTL           = 5 * time.Minute
	defaultMaxStaleTTL        = 15 * time.Minute
	defaultMinRefreshInterval = 10 * time.Second
	defaultClockSkew          = 30 * time.Second
	defaultHTTPTimeout        = 10 * time.Second
	maxJWKSResponseBytes      = 1 << 20 // 1 MiB
	maxJWTBytes               = 16 * 1024
	maxNumericDateUnix        = 4102444800 // 2100-01-01T00:00:00Z
	es256CoordBytes           = 32
	es256SignatureBytes       = 64
)

// Sentinel errors returned by JWKSVerifier, BetterAuthClient, and CompositeAuthenticator.
var (
	ErrMalformedToken       = errors.New("malformed jwt")
	ErrUnsupportedAlgorithm = errors.New("unsupported jwt algorithm")
	ErrUnknownKeyID         = errors.New("unknown jwt key id")
	ErrInvalidSignature     = errors.New("invalid jwt signature")
	ErrTokenExpired         = errors.New("jwt expired")
	ErrTokenNotYetValid     = errors.New("jwt not yet valid")
	ErrInvalidIssuer        = errors.New("invalid jwt issuer")
	ErrInvalidAudience      = errors.New("invalid jwt audience")
	ErrMalformedClaims      = errors.New("malformed jwt claims")
	ErrJWKSFetchFailed      = errors.New("jwks fetch failed")
	ErrInvalidRemoteURL     = errors.New("invalid remote url")
	ErrTokenRevoked         = errors.New("token revoked")
	ErrMembershipRevoked    = errors.New("organization membership revoked")
	ErrMFARequired          = errors.New("mfa required by organization policy")
	ErrSSORequired          = errors.New("sso required by organization policy")
	ErrUserBanned           = errors.New("user account is banned")
	ErrInvalidAPIKey        = errors.New("invalid api key")
	ErrCrossTenantWorkspace = errors.New("workspace does not belong to organization")
	ErrInsufficientScope    = errors.New("insufficient api key scope")
)

// JWK represents an EC (P-256) or OKP (Ed25519) public JSON Web Key from Better Auth /api/auth/jwks.
type JWK struct {
	Kty string `json:"kty"`
	Crv string `json:"crv"`
	Alg string `json:"alg,omitempty"`
	Use string `json:"use,omitempty"`
	Kid string `json:"kid"`
	X   string `json:"x"`
	Y   string `json:"y,omitempty"`
}

// JWKS represents a JSON Web Key Set document.
type JWKS struct {
	Keys []JWK `json:"keys"`
}

// JWKSConfig configures a JWKSVerifier.
type JWKSConfig struct {
	JWKSURL            string
	Issuer             string
	Audience           string
	HTTPClient         *http.Client
	CacheTTL           time.Duration
	MaxStaleTTL        time.Duration
	MinRefreshInterval time.Duration
	ClockSkew          time.Duration
	Now                func() time.Time
	StaticKeys         []JWK
}

type parsedJWK struct {
	kid string
	alg string
	pub any // *ecdsa.PublicKey or ed25519.PublicKey
}

type jwksFlight struct {
	done chan struct{}
	err  error
}

// JWKSVerifier verifies ES256 and EdDSA (Ed25519) JWTs against a static or remote JWKS
// endpoint with single-flight caching, bounded stale-key grace, failure backoff,
// and automatic kid rotation handling.
type JWKSVerifier struct {
	jwksURL            string
	issuer             string
	audience           string
	httpClient         *http.Client
	cacheTTL           time.Duration
	maxStaleTTL        time.Duration
	minRefreshInterval time.Duration
	clockSkew          time.Duration
	now                func() time.Time

	mu            sync.RWMutex
	keys          map[string]parsedJWK
	staticKeys    map[string]parsedJWK
	fetchedAt     time.Time
	lastAttemptAt time.Time
	expiresAt     time.Time
	inFlight      *jwksFlight
}

var (
	ssrfBlockedPrefixes = []netip.Prefix{
		netip.MustParsePrefix("0.0.0.0/8"),       // Current network
		netip.MustParsePrefix("100.64.0.0/10"),   // Carrier-grade NAT (RFC 6598)
		netip.MustParsePrefix("198.18.0.0/15"),   // Benchmark / internal testing
		netip.MustParsePrefix("240.0.0.0/4"),     // Reserved / broadcast
		netip.MustParsePrefix("100::/64"),        // IPv6 discard-only
		netip.MustParsePrefix("64:ff9b::/96"),    // NAT64 well-known prefix
		netip.MustParsePrefix("64:ff9b:1::/48"),  // NAT64 local-use prefix
	}
	ssrfBlockedHostnames = map[string]struct{}{
		"metadata":                 {},
		"metadata.goog":            {},
		"metadata.google.internal": {},
		"instance-data":            {},
	}
)

// ValidateRemoteURL enforces HTTPS and SSRF host/IP hygiene for remote auth/JWKS endpoints,
// allowing plain HTTP ONLY for loopback hosts (127.0.0.1, localhost, ::1) used in local dev/tests.
// Non-loopback private, link-local, metadata, CGNAT, ULA, and multicast targets are blocked on all schemes.
// When requireOriginOnly is true, non-empty path, query, and fragment components are rejected.
func ValidateRemoteURL(rawURL string, requireOriginOnly bool) error {
	trimmed := strings.TrimSpace(rawURL)
	if trimmed == "" {
		return fmt.Errorf("%w: empty url", ErrInvalidRemoteURL)
	}
	u, err := url.Parse(trimmed)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidRemoteURL, err)
	}
	if u.User != nil || u.Opaque != "" {
		return fmt.Errorf("%w: userinfo or opaque url is not allowed", ErrInvalidRemoteURL)
	}
	if requireOriginOnly && (u.Path != "" || u.RawPath != "" || u.RawQuery != "" || u.Fragment != "") {
		return fmt.Errorf("%w: origin url must not include path, query, or fragment", ErrInvalidRemoteURL)
	}

	rawHost := strings.TrimSpace(u.Hostname())
	if rawHost == "" {
		return fmt.Errorf("%w: missing host", ErrInvalidRemoteURL)
	}
	host := strings.TrimRight(strings.ToLower(rawHost), ".")
	if host == "" {
		return fmt.Errorf("%w: missing host", ErrInvalidRemoteURL)
	}
	if isBlockedRemoteHost(host) {
		return fmt.Errorf("%w: host %q is blocked by ssrf policy", ErrInvalidRemoteURL, rawHost)
	}

	switch strings.ToLower(u.Scheme) {
	case "https":
		return nil
	case "http":
		if isLoopbackHost(host) {
			return nil
		}
		return fmt.Errorf("%w: http scheme is only allowed for loopback hosts", ErrInvalidRemoteURL)
	default:
		return fmt.Errorf("%w: unsupported scheme %q", ErrInvalidRemoteURL, u.Scheme)
	}
}

func isBlockedRemoteHost(host string) bool {
	if _, blocked := ssrfBlockedHostnames[host]; blocked {
		return true
	}
	if strings.HasSuffix(host, ".internal") || strings.HasSuffix(host, ".local") {
		return true
	}
	if strings.Contains(host, "%") {
		return true
	}

	if addr, err := netip.ParseAddr(host); err == nil {
		if addr.Zone() != "" {
			return true
		}
		addr = addr.Unmap()
		if addr.IsLoopback() {
			return false
		}
		if addr.IsPrivate() ||
			addr.IsLinkLocalUnicast() ||
			addr.IsLinkLocalMulticast() ||
			addr.IsInterfaceLocalMulticast() ||
			addr.IsMulticast() ||
			addr.IsUnspecified() {
			return true
		}
		for _, prefix := range ssrfBlockedPrefixes {
			if prefix.Contains(addr) {
				return true
			}
		}
		return false
	}

	// Reject ambiguous numeric/octal/hex IPv4 encodings (e.g. 2130706433, 0x7f000001, 0177.0.0.1).
	if isAmbiguousNumericHost(host) {
		return true
	}
	return false
}

func isAmbiguousNumericHost(host string) bool {
	if strings.HasPrefix(host, "0x") || strings.HasPrefix(host, "0X") {
		return true
	}
	if _, err := strconv.ParseUint(host, 0, 64); err == nil {
		return true
	}
	parts := strings.Split(host, ".")
	if len(parts) >= 2 && len(parts) <= 4 {
		allNumeric := true
		for _, p := range parts {
			if p == "" {
				allNumeric = false
				break
			}
			if _, err := strconv.ParseUint(p, 0, 64); err != nil {
				allNumeric = false
				break
			}
		}
		if allNumeric {
			return true
		}
	}
	return false
}

func isLoopbackHost(host string) bool {
	if host == "localhost" {
		return true
	}
	addr, err := netip.ParseAddr(host)
	return err == nil && addr.Zone() == "" && addr.Unmap().IsLoopback()
}

func enforceTransportMinTLS12(t *http.Transport) *http.Transport {
	cloned := t.Clone()
	if cloned.TLSClientConfig == nil {
		cloned.TLSClientConfig = &tls.Config{MinVersion: tls.VersionTLS12}
	} else {
		tlsCfg := cloned.TLSClientConfig.Clone()
		if tlsCfg.MinVersion < tls.VersionTLS12 {
			tlsCfg.MinVersion = tls.VersionTLS12
		}
		cloned.TLSClientConfig = tlsCfg
	}
	return cloned
}

func hardenedHTTPClient(base *http.Client, timeout time.Duration) *http.Client {
	if base != nil {
		cloned := *base
		if cloned.Timeout <= 0 {
			cloned.Timeout = timeout
		}
		if cloned.CheckRedirect == nil {
			cloned.CheckRedirect = blockRedirects
		}
		if cloned.Transport == nil {
			if dt, ok := http.DefaultTransport.(*http.Transport); ok {
				cloned.Transport = enforceTransportMinTLS12(dt)
			} else {
				cloned.Transport = &http.Transport{
					TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
				}
			}
		} else if tr, ok := cloned.Transport.(*http.Transport); ok {
			cloned.Transport = enforceTransportMinTLS12(tr)
		}
		return &cloned
	}
	var transport *http.Transport
	if dt, ok := http.DefaultTransport.(*http.Transport); ok {
		transport = enforceTransportMinTLS12(dt)
	} else {
		transport = &http.Transport{
			TLSClientConfig: &tls.Config{MinVersion: tls.VersionTLS12},
		}
	}
	return &http.Client{
		Timeout:       timeout,
		Transport:     transport,
		CheckRedirect: blockRedirects,
	}
}

func blockRedirects(_ *http.Request, _ []*http.Request) error {
	return http.ErrUseLastResponse
}

// NewJWKSVerifier creates a JWKSVerifier from cfg.
func NewJWKSVerifier(cfg JWKSConfig) (*JWKSVerifier, error) {
	jwksURL := strings.TrimSpace(cfg.JWKSURL)
	if jwksURL == "" && len(cfg.StaticKeys) == 0 {
		return nil, errors.New("either JWKSURL or StaticKeys must be configured")
	}
	if jwksURL != "" {
		if err := ValidateRemoteURL(jwksURL, false); err != nil {
			return nil, fmt.Errorf("invalid JWKSURL: %w", err)
		}
	}

	httpClient := hardenedHTTPClient(cfg.HTTPClient, defaultHTTPTimeout)

	cacheTTL := cfg.CacheTTL
	if cacheTTL <= 0 {
		cacheTTL = defaultCacheTTL
	}
	maxStaleTTL := cfg.MaxStaleTTL
	if maxStaleTTL < 0 {
		maxStaleTTL = 0
	} else if maxStaleTTL == 0 {
		maxStaleTTL = defaultMaxStaleTTL
	}
	minRefresh := cfg.MinRefreshInterval
	if minRefresh < 0 {
		minRefresh = 0
	} else if minRefresh == 0 {
		minRefresh = defaultMinRefreshInterval
	}
	clockSkew := cfg.ClockSkew
	if clockSkew < 0 {
		clockSkew = 0
	} else if clockSkew == 0 {
		clockSkew = defaultClockSkew
	}
	nowFn := cfg.Now
	if nowFn == nil {
		nowFn = time.Now
	}

	staticMap := make(map[string]parsedJWK, len(cfg.StaticKeys))
	for _, k := range cfg.StaticKeys {
		pk, err := parseJWK(k)
		if err != nil {
			return nil, fmt.Errorf("invalid static jwk %q: %w", k.Kid, err)
		}
		staticMap[pk.kid] = pk
	}

	keysCopy := make(map[string]parsedJWK, len(staticMap))
	for k, v := range staticMap {
		keysCopy[k] = v
	}

	return &JWKSVerifier{
		jwksURL:            jwksURL,
		issuer:             cfg.Issuer,
		audience:           cfg.Audience,
		httpClient:         httpClient,
		cacheTTL:           cacheTTL,
		maxStaleTTL:        maxStaleTTL,
		minRefreshInterval: minRefresh,
		clockSkew:          clockSkew,
		now:                nowFn,
		keys:               keysCopy,
		staticKeys:         staticMap,
	}, nil
}

type jwtHeader struct {
	Alg  string          `json:"alg"`
	Kid  string          `json:"kid"`
	Typ  string          `json:"typ"`
	Crit json.RawMessage `json:"crit"`
	B64  *bool           `json:"b64"`
}

// VerifyToken validates rawToken's size, header, typ, kid, algorithm, signature, and claims,
// returning the authenticated Principal on success.
func (v *JWKSVerifier) VerifyToken(ctx context.Context, rawToken string) (Principal, error) {
	if len(rawToken) == 0 || len(rawToken) > maxJWTBytes {
		return Principal{}, ErrMalformedToken
	}

	parts := strings.Split(rawToken, ".")
	if len(parts) != 3 || parts[0] == "" || parts[1] == "" || parts[2] == "" {
		return Principal{}, ErrMalformedToken
	}

	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return Principal{}, ErrMalformedToken
	}
	var hdr jwtHeader
	if err := json.Unmarshal(headerBytes, &hdr); err != nil {
		return Principal{}, ErrMalformedToken
	}
	// RFC 7515 Section 4.1.11 & RFC 7797: reject any JWS critical header extensions (including []/null)
	// and unencoded payload ("b64": false) headers.
	if len(hdr.Crit) > 0 {
		return Principal{}, ErrMalformedToken
	}
	if hdr.B64 != nil && !*hdr.B64 {
		return Principal{}, ErrMalformedToken
	}

	if hdr.Typ != "" && !strings.EqualFold(hdr.Typ, "JWT") && !strings.EqualFold(hdr.Typ, "at+jwt") {
		return Principal{}, ErrMalformedToken
	}
	if strings.TrimSpace(hdr.Kid) == "" {
		return Principal{}, ErrMalformedToken
	}
	if hdr.Alg != "ES256" && hdr.Alg != "EdDSA" {
		return Principal{}, ErrUnsupportedAlgorithm
	}

	key, err := v.resolveKey(ctx, hdr.Kid)
	if err != nil {
		return Principal{}, err
	}
	if key.alg != "" && key.alg != hdr.Alg {
		return Principal{}, ErrUnsupportedAlgorithm
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return Principal{}, ErrMalformedToken
	}

	signingInput := parts[0] + "." + parts[1]
	if err := verifySignature(hdr.Alg, key.pub, signingInput, sigBytes); err != nil {
		return Principal{}, err
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}

	return v.parseAndValidateClaims(payloadBytes, rawToken)
}

func (v *JWKSVerifier) resolveKey(ctx context.Context, kid string) (parsedJWK, error) {
	now := v.now()

	v.mu.RLock()
	if staticKey, isStatic := v.staticKeys[kid]; isStatic {
		v.mu.RUnlock()
		return staticKey, nil
	}
	key, found := v.keys[kid]
	cold := v.jwksURL != "" && v.expiresAt.IsZero() && v.lastAttemptAt.IsZero()
	expired := v.jwksURL != "" && (v.expiresAt.IsZero() || !now.Before(v.expiresAt))
	withinStaleGrace := found && !v.expiresAt.IsZero() && now.Before(v.expiresAt.Add(v.maxStaleTTL))
	canAttemptRefresh := v.jwksURL != "" && (v.lastAttemptAt.IsZero() || now.Sub(v.lastAttemptAt) >= v.minRefreshInterval)
	v.mu.RUnlock()

	if found && !expired {
		return key, nil
	}

	if v.jwksURL == "" {
		if found {
			return key, nil
		}
		return parsedJWK{}, ErrUnknownKeyID
	}

	// Refresh on cold cache, expired cache (subject to backoff), or unknown kid rotation (subject to backoff).
	if cold || (expired && canAttemptRefresh) || (!found && canAttemptRefresh) {
		if err := v.refreshSingleFlight(ctx, kid); err != nil {
			// Accept cached key ONLY within bounded stale grace window; never indefinitely.
			if found && withinStaleGrace {
				return key, nil
			}
			return parsedJWK{}, err
		}

		v.mu.RLock()
		key, found = v.keys[kid]
		v.mu.RUnlock()
		if !found {
			return parsedJWK{}, ErrUnknownKeyID
		}
		return key, nil
	}

	// Backoff window is active since the last refresh attempt.
	if found && withinStaleGrace {
		return key, nil
	}
	if expired {
		return parsedJWK{}, ErrJWKSFetchFailed
	}
	return parsedJWK{}, ErrUnknownKeyID
}

func (v *JWKSVerifier) refreshSingleFlight(ctx context.Context, kid string) error {
	v.mu.Lock()
	if v.inFlight != nil {
		flight := v.inFlight
		v.mu.Unlock()
		select {
		case <-flight.done:
			return flight.err
		case <-ctx.Done():
			return ctx.Err()
		}
	}

	now := v.now()
	// Double-check under write lock so concurrent callers racing past RLock cannot start
	// redundant outbound JWKS fetches once a fresh cache or recent backoff attempt exists.
	cacheFresh := !v.expiresAt.IsZero() && now.Before(v.expiresAt)
	if cacheFresh {
		if _, hasKid := v.keys[kid]; hasKid {
			v.mu.Unlock()
			return nil
		}
	}
	if !v.lastAttemptAt.IsZero() && now.Sub(v.lastAttemptAt) < v.minRefreshInterval {
		v.mu.Unlock()
		if cacheFresh {
			return ErrUnknownKeyID
		}
		return ErrJWKSFetchFailed
	}

	flight := &jwksFlight{done: make(chan struct{})}
	v.inFlight = flight
	v.mu.Unlock()

	// Run the HTTP fetch on a detached bounded context so one canceled caller
	// does not abort the shared single-flight fetch for other waiting goroutines.
	go func() {
		fetchCtx, cancel := context.WithTimeout(context.Background(), defaultHTTPTimeout)
		defer cancel()

		fetchedKeys, err := v.fetchRemoteJWKS(fetchCtx)

		v.mu.Lock()
		now := v.now()
		v.lastAttemptAt = now
		if err == nil {
			merged := make(map[string]parsedJWK, len(v.staticKeys)+len(fetchedKeys))
			for k, pk := range v.staticKeys {
				merged[k] = pk
			}
			for k, pk := range fetchedKeys {
				merged[k] = pk
			}
			v.keys = merged
			v.fetchedAt = now
			v.expiresAt = now.Add(v.cacheTTL)
		}
		flight.err = err
		v.inFlight = nil
		close(flight.done)
		v.mu.Unlock()
	}()

	select {
	case <-flight.done:
		return flight.err
	case <-ctx.Done():
		return ctx.Err()
	}
}

func (v *JWKSVerifier) fetchRemoteJWKS(ctx context.Context) (map[string]parsedJWK, error) {
	req, err := http.NewRequestWithContext(ctx, http.MethodGet, v.jwksURL, http.NoBody)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrJWKSFetchFailed, err)
	}
	req.Header.Set("Accept", "application/json")

	resp, err := v.httpClient.Do(req)
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrJWKSFetchFailed, err)
	}
	defer func() { _ = resp.Body.Close() }()

	if resp.StatusCode != http.StatusOK {
		return nil, fmt.Errorf("%w: status %d", ErrJWKSFetchFailed, resp.StatusCode)
	}

	body, err := io.ReadAll(io.LimitReader(resp.Body, maxJWKSResponseBytes))
	if err != nil {
		return nil, fmt.Errorf("%w: %w", ErrJWKSFetchFailed, err)
	}

	var doc JWKS
	if err := json.Unmarshal(body, &doc); err != nil {
		return nil, fmt.Errorf("%w: invalid jwks json", ErrJWKSFetchFailed)
	}

	out := make(map[string]parsedJWK, len(doc.Keys))
	for _, k := range doc.Keys {
		pk, err := parseJWK(k)
		if err != nil {
			// Skip unsupported key types (e.g., encryption keys) while retaining valid signing keys.
			continue
		}
		out[pk.kid] = pk
	}
	if len(out) == 0 {
		return nil, fmt.Errorf("%w: no supported signing keys", ErrJWKSFetchFailed)
	}
	return out, nil
}

func parseJWK(k JWK) (parsedJWK, error) {
	if strings.TrimSpace(k.Kid) == "" {
		return parsedJWK{}, errors.New("jwk kid is required")
	}
	if k.Use != "" && k.Use != "sig" {
		return parsedJWK{}, errors.New("jwk use is not sig")
	}

	switch k.Kty {
	case "EC":
		if k.Crv != "P-256" {
			return parsedJWK{}, fmt.Errorf("unsupported ec curve %q", k.Crv)
		}
		if k.Alg != "" && k.Alg != "ES256" {
			return parsedJWK{}, fmt.Errorf("mismatched ec alg %q", k.Alg)
		}
		xb, err := base64.RawURLEncoding.DecodeString(k.X)
		if err != nil || len(xb) == 0 || len(xb) > es256CoordBytes {
			return parsedJWK{}, errors.New("invalid ec x coordinate")
		}
		yb, err := base64.RawURLEncoding.DecodeString(k.Y)
		if err != nil || len(yb) == 0 || len(yb) > es256CoordBytes {
			return parsedJWK{}, errors.New("invalid ec y coordinate")
		}
		// Validate point is strictly on P-256 using crypto/ecdh (avoids deprecated elliptic.IsOnCurve).
		uncompressed := make([]byte, 1+2*es256CoordBytes)
		uncompressed[0] = 0x04
		copy(uncompressed[1+es256CoordBytes-len(xb):1+es256CoordBytes], xb)
		copy(uncompressed[1+2*es256CoordBytes-len(yb):], yb)
		if _, err := ecdh.P256().NewPublicKey(uncompressed); err != nil {
			return parsedJWK{}, errors.New("ec point not on P-256 curve")
		}
		pub := &ecdsa.PublicKey{
			Curve: elliptic.P256(),
			X:     new(big.Int).SetBytes(xb),
			Y:     new(big.Int).SetBytes(yb),
		}
		return parsedJWK{kid: k.Kid, alg: "ES256", pub: pub}, nil

	case "OKP":
		if k.Crv != "Ed25519" {
			return parsedJWK{}, fmt.Errorf("unsupported okp curve %q", k.Crv)
		}
		if k.Alg != "" && k.Alg != "EdDSA" {
			return parsedJWK{}, fmt.Errorf("mismatched okp alg %q", k.Alg)
		}
		xb, err := base64.RawURLEncoding.DecodeString(k.X)
		if err != nil || len(xb) != ed25519.PublicKeySize {
			return parsedJWK{}, errors.New("invalid ed25519 public key")
		}
		return parsedJWK{kid: k.Kid, alg: "EdDSA", pub: ed25519.PublicKey(xb)}, nil

	default:
		return parsedJWK{}, fmt.Errorf("unsupported jwk kty %q", k.Kty)
	}
}

func verifySignature(alg string, pub any, signingInput string, sig []byte) error {
	switch alg {
	case "ES256":
		ecPub, ok := pub.(*ecdsa.PublicKey)
		if !ok {
			return ErrUnsupportedAlgorithm
		}
		if len(sig) != es256SignatureBytes {
			return ErrInvalidSignature
		}
		r := new(big.Int).SetBytes(sig[:es256CoordBytes])
		s := new(big.Int).SetBytes(sig[es256CoordBytes:])
		if r.Sign() <= 0 || s.Sign() <= 0 {
			return ErrInvalidSignature
		}
		digest := sha256.Sum256([]byte(signingInput))
		if !ecdsa.Verify(ecPub, digest[:], r, s) {
			return ErrInvalidSignature
		}
		return nil

	case "EdDSA":
		edPub, ok := pub.(ed25519.PublicKey)
		if !ok {
			return ErrUnsupportedAlgorithm
		}
		if len(sig) != ed25519.SignatureSize {
			return ErrInvalidSignature
		}
		if !ed25519.Verify(edPub, []byte(signingInput), sig) {
			return ErrInvalidSignature
		}
		return nil

	default:
		return ErrUnsupportedAlgorithm
	}
}

func (v *JWKSVerifier) parseAndValidateClaims(payload []byte, rawToken string) (Principal, error) {
	var raw map[string]json.RawMessage
	if err := json.Unmarshal(payload, &raw); err != nil || raw == nil {
		return Principal{}, ErrMalformedClaims
	}

	now := v.now()

	// exp is mandatory and must be a valid finite JSON number.
	expRaw, hasExp := raw["exp"]
	if !hasExp {
		return Principal{}, ErrMalformedClaims
	}
	expTime, err := parseNumericDate(expRaw)
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	if now.After(expTime.Add(v.clockSkew)) {
		return Principal{}, ErrTokenExpired
	}

	// nbf is optional, but if present MUST be a valid finite JSON number (never silently ignored).
	if nbfRaw, hasNbf := raw["nbf"]; hasNbf {
		nbfTime, err := parseNumericDate(nbfRaw)
		if err != nil {
			return Principal{}, ErrMalformedClaims
		}
		if now.Add(v.clockSkew).Before(nbfTime) {
			return Principal{}, ErrTokenNotYetValid
		}
	}

	// iat is optional, but if present must be a valid finite JSON number.
	var issuedAt time.Time
	if iatRaw, hasIat := raw["iat"]; hasIat {
		iatTime, err := parseNumericDate(iatRaw)
		if err != nil {
			return Principal{}, ErrMalformedClaims
		}
		issuedAt = iatTime
	}

	// iss check.
	if v.issuer != "" {
		iss, ok, err := parseOptionalString(raw, "iss")
		if err != nil || !ok || iss != v.issuer {
			return Principal{}, ErrInvalidIssuer
		}
	} else if _, hasIss := raw["iss"]; hasIss {
		if _, _, err := parseOptionalString(raw, "iss"); err != nil {
			return Principal{}, ErrMalformedClaims
		}
	}

	// aud check (supports both string and []string per RFC 7519 Section 4.1.3).
	if v.audience != "" {
		audiences, err := parseAudience(raw["aud"])
		if err != nil {
			return Principal{}, ErrInvalidAudience
		}
		matched := false
		for _, a := range audiences {
			if a == v.audience {
				matched = true
				break
			}
		}
		if !matched {
			return Principal{}, ErrInvalidAudience
		}
	}

	sub, ok, err := parseOptionalString(raw, "sub")
	if err != nil || !ok || strings.TrimSpace(sub) == "" {
		return Principal{}, ErrMalformedClaims
	}

	email, _, err := parseOptionalString(raw, "email")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	orgID, err := parseFirstString(raw, "org_id", "orgId")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	teamID, err := parseFirstString(raw, "team_id", "teamId")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	workspaceID, err := parseFirstString(raw, "workspace_id", "workspaceId")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	roleStr, _, err := parseOptionalString(raw, "role")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	var role Role
	if roleStr != "" {
		role = Role(roleStr)
		if !role.Valid() {
			return Principal{}, ErrMalformedClaims
		}
	}
	planTier, err := parseFirstString(raw, "plan_tier", "planTier")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	enforceNDA, err := parseFirstBool(raw, "enforce_local_only_nda", "enforceLocalOnlyNda", "enforce_local_only_media")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	allowHostedAI, err := parseFirstBool(raw, "allow_hosted_ai", "allowHostedAi")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	sessionID, err := parseFirstString(raw, "sid", "session_id", "sessionId")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	tokenID, err := parseFirstString(raw, "jti")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	authMethod, err := parseFirstString(raw, "auth_method", "authMethod")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	// Never permit a JWT to masquerade as an API key principal.
	if strings.EqualFold(strings.TrimSpace(authMethod), "api_key") {
		return Principal{}, ErrMalformedClaims
	}
	ssoProvider, err := parseFirstString(raw, "sso_provider", "ssoProvider")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	mfaVerified, mfaExplicit, err := parseFirstBoolPresent(raw, "mfa_verified", "mfaVerified")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	if !mfaExplicit {
		amrHasMFA, err := parseAMRForMFA(raw["amr"])
		if err != nil {
			return Principal{}, ErrMalformedClaims
		}
		mfaVerified = amrHasMFA
	}
	emailVerified, err := parseFirstBool(raw, "email_verified", "emailVerified")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	apiKeyID, err := parseFirstString(raw, "api_key_id", "apiKeyId")
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}
	scopes, err := parseScopes(raw)
	if err != nil {
		return Principal{}, ErrMalformedClaims
	}

	return Principal{
		UserID:              sub,
		Email:               email,
		OrgID:               orgID,
		TeamID:              teamID,
		WorkspaceID:         workspaceID,
		Role:                role,
		PlanTier:            planTier,
		EnforceLocalOnlyNDA: enforceNDA,
		AllowHostedAI:       allowHostedAI,
		Token:               rawToken,
		SessionID:           sessionID,
		TokenID:             tokenID,
		AuthMethod:          authMethod,
		SSOProvider:         ssoProvider,
		MFAVerified:         mfaVerified,
		EmailVerified:       emailVerified,
		IssuedAt:            issuedAt,
		APIKeyID:            apiKeyID,
		Scopes:              scopes,
	}, nil
}

func parseAMRForMFA(raw json.RawMessage) (bool, error) {
	if len(raw) == 0 || strings.TrimSpace(string(raw)) == "null" {
		return false, nil
	}
	var methods []string
	if err := json.Unmarshal(raw, &methods); err != nil {
		return false, ErrMalformedClaims
	}
	distinctFactors := make(map[string]struct{}, len(methods))
	for _, m := range methods {
		norm := strings.ToLower(strings.TrimSpace(m))
		if norm == "" {
			continue
		}
		switch norm {
		case "mfa", "hwk", "webauthn":
			return true, nil
		default:
			distinctFactors[norm] = struct{}{}
		}
	}
	return len(distinctFactors) >= 2, nil
}

func parseScopes(raw map[string]json.RawMessage) ([]string, error) {
	if val, ok := raw["scopes"]; ok && strings.TrimSpace(string(val)) != "null" {
		var list []string
		if err := json.Unmarshal(val, &list); err != nil {
			return nil, ErrMalformedClaims
		}
		return list, nil
	}
	if s, ok, err := parseOptionalString(raw, "scope"); err != nil {
		return nil, ErrMalformedClaims
	} else if ok && strings.TrimSpace(s) != "" {
		return strings.Fields(s), nil
	}
	return nil, nil
}

func parseNumericDate(raw json.RawMessage) (time.Time, error) {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" {
		return time.Time{}, ErrMalformedClaims
	}
	// Reject quoted strings, objects, arrays, and booleans explicitly.
	first := trimmed[0]
	if first != '-' && (first < '0' || first > '9') {
		return time.Time{}, ErrMalformedClaims
	}
	var num float64
	if err := json.Unmarshal(raw, &num); err != nil {
		return time.Time{}, ErrMalformedClaims
	}
	if math.IsNaN(num) || math.IsInf(num, 0) || num < 0 || num > maxNumericDateUnix {
		return time.Time{}, ErrMalformedClaims
	}
	sec, frac := math.Modf(num)
	return time.Unix(int64(sec), int64(frac*float64(time.Second))).UTC(), nil
}

func parseAudience(raw json.RawMessage) ([]string, error) {
	if len(raw) == 0 {
		return nil, ErrInvalidAudience
	}
	var single string
	if err := json.Unmarshal(raw, &single); err == nil {
		if single == "" {
			return nil, ErrInvalidAudience
		}
		return []string{single}, nil
	}
	var list []string
	if err := json.Unmarshal(raw, &list); err == nil && len(list) > 0 {
		return list, nil
	}
	return nil, ErrInvalidAudience
}

func parseOptionalString(raw map[string]json.RawMessage, key string) (string, bool, error) {
	val, exists := raw[key]
	if !exists {
		return "", false, nil
	}
	if strings.TrimSpace(string(val)) == "null" {
		return "", false, nil
	}
	var s string
	if err := json.Unmarshal(val, &s); err != nil {
		return "", false, err
	}
	return s, true, nil
}

func parseFirstString(raw map[string]json.RawMessage, keys ...string) (string, error) {
	for _, k := range keys {
		val, ok, err := parseOptionalString(raw, k)
		if err != nil {
			return "", err
		}
		if ok {
			return val, nil
		}
	}
	return "", nil
}

func parseFirstBool(raw map[string]json.RawMessage, keys ...string) (bool, error) {
	b, _, err := parseFirstBoolPresent(raw, keys...)
	return b, err
}

func parseFirstBoolPresent(raw map[string]json.RawMessage, keys ...string) (bool, bool, error) {
	for _, k := range keys {
		val, exists := raw[k]
		if !exists || strings.TrimSpace(string(val)) == "null" {
			continue
		}
		var b bool
		if err := json.Unmarshal(val, &b); err != nil {
			return false, false, err
		}
		return b, true, nil
	}
	return false, false, nil
}

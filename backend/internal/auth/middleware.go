// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package auth

import (
	"context"
	"encoding/json"
	"errors"
	"net/http"
	"strings"
	"time"
)

// Role represents an organization RBAC role with strict hierarchy:
// owner(4) > admin(3) > creator(2) > editor(1).
type Role string

// Canonical organization roles.
const (
	RoleOwner   Role = "owner"
	RoleAdmin   Role = "admin"
	RoleCreator Role = "creator"
	RoleEditor  Role = "editor"
)

// Rank returns the numeric privilege rank for r (0 if unknown).
func (r Role) Rank() int {
	switch r {
	case RoleOwner:
		return 4
	case RoleAdmin:
		return 3
	case RoleCreator:
		return 2
	case RoleEditor:
		return 1
	default:
		return 0
	}
}

// Valid reports whether r is one of the canonical RBAC roles.
func (r Role) Valid() bool {
	return r.Rank() > 0
}

// AtLeast reports whether r is valid and meets or exceeds minRole in the RBAC hierarchy.
func (r Role) AtLeast(minRole Role) bool {
	return r.Valid() && minRole.Valid() && r.Rank() >= minRole.Rank()
}

// Principal holds the verified authentication and authorization claims for an API caller.
type Principal struct {
	UserID              string
	Email               string
	OrgID               string
	TeamID              string
	WorkspaceID         string
	Role                Role
	PlanTier            string
	EnforceLocalOnlyNDA bool
	AllowHostedAI       bool
	Token               string

	SessionID     string
	TokenID       string
	AuthMethod    string
	SSOProvider   string
	MFAVerified   bool
	EmailVerified bool
	IssuedAt      time.Time
	APIKeyID      string
	APIKeyHash    string
	IsAPIKey      bool
	Scopes        []string
}

// HasScope reports whether p holds the exact required scope (case-insensitive).
func (p Principal) HasScope(required string) bool {
	req := strings.TrimSpace(required)
	if req == "" {
		return false
	}
	for _, s := range p.Scopes {
		if strings.EqualFold(strings.TrimSpace(s), req) {
			return true
		}
	}
	return false
}

type principalContextKey struct{}
type clientIPHashContextKey struct{}

// WithPrincipal returns a child context carrying p.
func WithPrincipal(ctx context.Context, p Principal) context.Context {
	return context.WithValue(ctx, principalContextKey{}, p)
}

// PrincipalFromContext retrieves the authenticated Principal from ctx, if present.
func PrincipalFromContext(ctx context.Context) (Principal, bool) {
	if ctx == nil {
		return Principal{}, false
	}
	p, ok := ctx.Value(principalContextKey{}).(Principal)
	return p, ok
}

// WithClientIPHash attaches a trusted-proxy-derived client IP hash to ctx.
func WithClientIPHash(ctx context.Context, ipHash string) context.Context {
	if ctx == nil {
		ctx = context.Background()
	}
	return context.WithValue(ctx, clientIPHashContextKey{}, strings.TrimSpace(ipHash))
}

// ClientIPHashFromContext retrieves the trusted client IP hash from ctx, if present.
func ClientIPHashFromContext(ctx context.Context) string {
	if ctx == nil {
		return ""
	}
	v, _ := ctx.Value(clientIPHashContextKey{}).(string)
	return strings.TrimSpace(v)
}

// TokenVerifier verifies a raw bearer JWT and returns its authenticated Principal.
type TokenVerifier interface {
	VerifyToken(ctx context.Context, rawToken string) (Principal, error)
}

// ExtractCredential extracts a bearer token from Authorization: Bearer <token>,
// falling back to X-API-Key (strictly requiring the "dante_" API key prefix) when Authorization is absent.
func ExtractCredential(r *http.Request) (string, bool) {
	if r == nil {
		return "", false
	}
	authHeader := r.Header.Get("Authorization")
	if strings.TrimSpace(authHeader) != "" {
		return extractBearerToken(authHeader)
	}
	apiKey := strings.TrimSpace(r.Header.Get("X-API-Key"))
	if !strings.HasPrefix(apiKey, APIKeyPrefix) || strings.ContainsAny(apiKey, " \t\r\n") {
		return "", false
	}
	return apiKey, true
}

// RequireAuth returns an HTTP middleware that authenticates incoming requests via
// Authorization: Bearer <token> or X-API-Key: dante_..., stores the verified Principal
// in the request context, maps org policy violations (MFA/SSO/membership) to 403 Forbidden,
// and rejects unauthenticated requests with 401 Unauthorized.
func RequireAuth(verifier TokenVerifier) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			if verifier == nil {
				writeAuthError(w, http.StatusUnauthorized, "unauthorized")
				return
			}

			rawToken, ok := ExtractCredential(r)
			if !ok {
				w.Header().Set("WWW-Authenticate", `Bearer realm="dante-api"`)
				writeAuthError(w, http.StatusUnauthorized, "missing or invalid bearer token")
				return
			}

			principal, err := verifier.VerifyToken(r.Context(), rawToken)
			if err != nil {
				switch {
				case errors.Is(err, ErrRevocationStoreUnavailable):
					writeAuthError(w, http.StatusServiceUnavailable, "revocation_store_unavailable")
					return
				case errors.Is(err, ErrMFARequired):
					writeAuthError(w, http.StatusForbidden, "mfa_required")
					return
				case errors.Is(err, ErrSSORequired):
					writeAuthError(w, http.StatusForbidden, "sso_required")
					return
				case errors.Is(err, ErrMembershipRevoked):
					writeAuthError(w, http.StatusForbidden, "membership_revoked")
					return
				case errors.Is(err, ErrCrossTenantWorkspace):
					writeAuthError(w, http.StatusForbidden, "cross_tenant_workspace")
					return
				case errors.Is(err, ErrInsufficientScope):
					writeAuthError(w, http.StatusForbidden, "insufficient_scope")
					return
				default:
					w.Header().Set("WWW-Authenticate", `Bearer realm="dante-api", error="invalid_token"`)
					writeAuthError(w, http.StatusUnauthorized, "invalid or expired token")
					return
				}
			}

			next.ServeHTTP(w, r.WithContext(WithPrincipal(r.Context(), principal)))
		})
	}
}

// RequireMFA returns an HTTP middleware requiring that the authenticated Principal
// completed multi-factor authentication (MFAVerified == true).
func RequireMFA() func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			principal, ok := PrincipalFromContext(r.Context())
			if !ok {
				w.Header().Set("WWW-Authenticate", `Bearer realm="dante-api"`)
				writeAuthError(w, http.StatusUnauthorized, "authentication required")
				return
			}
			if !principal.MFAVerified {
				writeAuthError(w, http.StatusForbidden, "mfa_required")
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

// RequireEmailVerified returns an HTTP middleware requiring that the authenticated
// Principal has a verified email address (EmailVerified == true).
func RequireEmailVerified() func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			principal, ok := PrincipalFromContext(r.Context())
			if !ok {
				w.Header().Set("WWW-Authenticate", `Bearer realm="dante-api"`)
				writeAuthError(w, http.StatusUnauthorized, "authentication required")
				return
			}
			if !principal.EmailVerified {
				writeAuthError(w, http.StatusForbidden, "email_verification_required")
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

// RequireRole returns an HTTP middleware enforcing that the authenticated Principal's
// Role satisfies owner(4) > admin(3) > creator(2) > editor(1) at or above minRole.
func RequireRole(minRole Role) func(http.Handler) http.Handler {
	return func(next http.Handler) http.Handler {
		return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			principal, ok := PrincipalFromContext(r.Context())
			if !ok {
				w.Header().Set("WWW-Authenticate", `Bearer realm="dante-api"`)
				writeAuthError(w, http.StatusUnauthorized, "authentication required")
				return
			}
			if !principal.Role.AtLeast(minRole) {
				writeAuthError(w, http.StatusForbidden, "insufficient role permissions")
				return
			}
			next.ServeHTTP(w, r)
		})
	}
}

func extractBearerToken(authHeader string) (string, bool) {
	if authHeader == "" {
		return "", false
	}
	parts := strings.SplitN(strings.TrimSpace(authHeader), " ", 2)
	if len(parts) != 2 || !strings.EqualFold(parts[0], "Bearer") {
		return "", false
	}
	tok := strings.TrimSpace(parts[1])
	if tok == "" || strings.ContainsAny(tok, " \t\r\n") {
		return "", false
	}
	return tok, true
}

func writeAuthError(w http.ResponseWriter, status int, message string) {
	w.Header().Set("Content-Type", "application/json; charset=utf-8")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(status)
	_ = json.NewEncoder(w).Encode(map[string]string{"error": message})
}

// SPDX-License-Identifier: Apache-2.0

// Package handoff implements Zero-Drift Editor Handoff Packs with pure-Go AWS
// Signature Version 4 presigned URLs for Cloudflare R2, inline metadata bundles
// (<= 2 MiB), strict filename allowlisting, 30-day automatic expiry, and
// Enterprise NDA local-only media enforcement.
package handoff

import (
	"bytes"
	"context"
	"crypto/hmac"
	"crypto/rand"
	"crypto/sha256"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"mime"
	"net/http"
	"net/url"
	"path"
	"sort"
	"strconv"
	"strings"
	"sync"
	"time"

	"github.com/google/uuid"
	"github.com/gorilla/mux"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// MaxInlineBundleBytes caps inline handoff metadata bundles at 2 MiB.
	MaxInlineBundleBytes = 2 * 1024 * 1024
	// MaxRequestBodyBytes caps POST /v1/handoff HTTP requests at 2.5 MiB (bundle + JSON envelope).
	MaxRequestBodyBytes = MaxInlineBundleBytes + 512*1024
	// MaxInlineFiles caps the number of inline files per handoff pack.
	MaxInlineFiles = 64
	// MaxR2Assets caps the number of R2 object assets per handoff pack.
	MaxR2Assets = 64
	// MaxHandoffTTL is the automatic 30-day expiry ceiling for editor handoff packs.
	MaxHandoffTTL = 30 * 24 * time.Hour
	// maxHandoffTTLSeconds is the integer-seconds ceiling checked before multiplying by time.Second.
	maxHandoffTTLSeconds = int64(MaxHandoffTTL / time.Second)
	// DefaultPresignTTL is the default validity window for generated R2 SigV4 URLs.
	DefaultPresignTTL = 15 * time.Minute
	// MaxPresignTTL is the SigV4 query-string maximum (7 days).
	MaxPresignTTL = 7 * 24 * time.Hour
)

var (
	// ErrUnauthorized indicates missing or invalid caller credentials.
	ErrUnauthorized = errors.New("unauthorized")
	// ErrForbidden indicates workspace mismatch or Enterprise NDA local-only media restriction.
	ErrForbidden = errors.New("forbidden")
	// ErrNotFound indicates the handoff token does not exist.
	ErrNotFound = errors.New("handoff not found")
	// ErrGone indicates the handoff pack has expired (30-day TTL) or been revoked.
	ErrGone = errors.New("handoff expired or revoked")
	// ErrInvalidFilename indicates a rejected filename or disallowed extension.
	ErrInvalidFilename = errors.New("invalid filename")
)

var allowlistedExtensions = map[string]string{
	".fcpxml": "application/xml; charset=utf-8",
	".edl":    "text/plain; charset=utf-8",
	".csv":    "text/csv; charset=utf-8",
	".srt":    "application/x-subrip; charset=utf-8",
	".vtt":    "text/vtt; charset=utf-8",
	".json":   "application/json; charset=utf-8",
}

var allowlistedFormats = map[string]string{
	"fcpxml": ".fcpxml",
	"edl":    ".edl",
	"csv":    ".csv",
	"srt":    ".srt",
	"vtt":    ".vtt",
}

// Principal identifies the authenticated caller creating or revoking a handoff pack.
type Principal struct {
	UserID                string
	WorkspaceID           string
	Role                  string
	EnforceLocalOnlyMedia bool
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

// NDAPolicyChecker checks live workspace Enterprise NDA enforcement (fail-closed on error).
type NDAPolicyChecker func(ctx context.Context, workspaceID string) (bool, error)

// R2Config configures pure-Go AWS SigV4 presigning against Cloudflare R2 (or S3-compatible storage).
type R2Config struct {
	AccountID        string
	Endpoint         string // Optional override; defaults to https://<AccountID>.r2.cloudflarestorage.com
	Bucket           string
	AccessKeyID      string
	SecretAccessKey  string
	Region           string // Defaults to "auto" for Cloudflare R2
	PresignTTL       time.Duration
	UseVirtualHosted bool
}

// InlineFile is a single sanitized editor metadata file embedded in a handoff pack.
type InlineFile struct {
	Filename    string `json:"filename"`
	Content     string `json:"content"`
	ContentType string `json:"contentType,omitempty"`
	SizeBytes   int    `json:"sizeBytes,omitempty"`
	SHA256      string `json:"sha256,omitempty"`
}

// R2Asset describes a Cloudflare R2 object belonging to a handoff pack.
type R2Asset struct {
	Filename    string `json:"filename"`
	ObjectKey   string `json:"objectKey"`
	SizeBytes   int64  `json:"sizeBytes,omitempty"`
	ContentType string `json:"contentType,omitempty"`
	SHA256      string `json:"sha256,omitempty"`
}

// PresignedAsset is an R2Asset paired with a freshly signed SigV4 GET URL.
type PresignedAsset struct {
	R2Asset
	DownloadURL string    `json:"downloadUrl"`
	ExpiresAt   time.Time `json:"expiresAt"`
}

// HandoffPack is the persisted record for a Zero-Drift Editor Handoff Pack.
type HandoffPack struct {
	ID            string       `json:"id"`
	WorkspaceID   string       `json:"workspaceId"`
	CreatorID     string       `json:"creatorId"`
	TokenHash     string       `json:"-"`
	ScriptID      string       `json:"scriptId"`
	ScriptTitle   string       `json:"scriptTitle"`
	TakeID        string       `json:"takeId,omitempty"`
	InlineFiles   []InlineFile `json:"inlineFiles,omitempty"`
	R2Assets      []R2Asset    `json:"r2Assets,omitempty"`
	CreatedAt     time.Time    `json:"createdAt"`
	ExpiresAt     time.Time    `json:"expiresAt"`
	RevokedAt     *time.Time   `json:"revokedAt,omitempty"`
	TotalInlineSZ int          `json:"totalInlineBytes"`
}

// CreateHandoffRequest is the authenticated payload for POST /v1/handoff.
type CreateHandoffRequest struct {
	ScriptID    string       `json:"scriptId"`
	ScriptTitle string       `json:"scriptTitle"`
	TakeID      string       `json:"takeId,omitempty"`
	TTLSeconds  int64        `json:"ttlSeconds,omitempty"`
	InlineFiles []InlineFile `json:"inlineFiles,omitempty"`
	R2Assets    []R2Asset    `json:"r2Assets,omitempty"`
}

// CreateHandoffResponse returns the created handoff metadata and one-time raw capability token.
type CreateHandoffResponse struct {
	ID          string    `json:"id"`
	Token       string    `json:"token"`
	DownloadURL string    `json:"downloadPath"`
	CreatedAt   time.Time `json:"createdAt"`
	ExpiresAt   time.Time `json:"expiresAt"`
}

// DownloadHandoffResponse is returned to zero-login editors by GET /v1/handoff/{token}.
type DownloadHandoffResponse struct {
	ID          string           `json:"id"`
	ScriptID    string           `json:"scriptId"`
	ScriptTitle string           `json:"scriptTitle"`
	TakeID      string           `json:"takeId,omitempty"`
	InlineFiles []InlineFile     `json:"inlineFiles,omitempty"`
	R2Assets    []PresignedAsset `json:"r2Assets,omitempty"`
	CreatedAt   time.Time        `json:"createdAt"`
	ExpiresAt   time.Time        `json:"expiresAt"`
}

// SanitizeFilename enforces strict editor handoff filename rules.
// It delegates base filename safety to security.ValidateSafeFilename (rejecting traversal,
// path separators, null bytes, control chars, Bidi overrides, invalid UTF-8, hidden dotfiles,
// and Windows reserved device names) and enforces the strict extension allowlist
// (.fcpxml, .edl, .csv, .srt, .vtt, .json).
func SanitizeFilename(raw string) (string, error) {
	cleaned, ok := security.ValidateSafeFilename(raw)
	if !ok {
		return "", fmt.Errorf("%w: filename failed safety validation", ErrInvalidFilename)
	}

	ext := strings.ToLower(path.Ext(cleaned))
	if _, ok := allowlistedExtensions[ext]; !ok {
		return "", fmt.Errorf("%w: extension %q is not allowlisted", ErrInvalidFilename, ext)
	}
	base := strings.TrimSuffix(cleaned, path.Ext(cleaned))
	if base == "" {
		return "", fmt.Errorf("%w: filename missing base name", ErrInvalidFilename)
	}

	return cleaned, nil
}

// ContentTypeForFilename returns the safe MIME content type for an allowlisted filename.
func ContentTypeForFilename(filename string) string {
	ext := strings.ToLower(path.Ext(filename))
	if ct, ok := allowlistedExtensions[ext]; ok {
		return ct
	}
	return "application/octet-stream"
}

// ValidateR2ObjectKey validates an R2 object key against path traversal, null bytes, Bidi/control chars,
// Windows reserved names, invalid UTF-8, and disallowed extensions.
func ValidateR2ObjectKey(key string) (string, error) {
	if key == "" || len(key) > 512 {
		return "", fmt.Errorf("%w: objectKey length invalid", ErrInvalidFilename)
	}
	if strings.ContainsRune(key, '\x00') || strings.Contains(key, `\`) || strings.HasPrefix(key, "/") || strings.HasSuffix(key, "/") {
		return "", fmt.Errorf("%w: objectKey contains invalid separator or null byte", ErrInvalidFilename)
	}
	segments := strings.Split(key, "/")
	for i, seg := range segments {
		if _, ok := security.ValidateSafeFilename(seg); !ok {
			return "", fmt.Errorf("%w: objectKey contains unsafe segment", ErrInvalidFilename)
		}
		if i == len(segments)-1 {
			if _, err := SanitizeFilename(seg); err != nil {
				return "", err
			}
		}
	}
	return key, nil
}

// WorkspaceObjectKeyPrefix returns the mandatory tenant-isolated R2 object key prefix for workspaceID.
func WorkspaceObjectKeyPrefix(workspaceID string) string {
	return "workspaces/" + workspaceID + "/"
}

// PresignR2GetURL generates a pure-Go AWS Signature Version 4 presigned GET URL for Cloudflare R2.
func PresignR2GetURL(cfg R2Config, objectKey string, expires time.Duration, now time.Time) (string, error) {
	if strings.TrimSpace(cfg.AccessKeyID) == "" || strings.TrimSpace(cfg.SecretAccessKey) == "" {
		return "", errors.New("r2 credentials are required for SigV4 presigning")
	}
	if strings.TrimSpace(cfg.Bucket) == "" {
		return "", errors.New("r2 bucket is required")
	}
	if _, err := ValidateR2ObjectKey(objectKey); err != nil {
		return "", err
	}

	if expires <= 0 {
		if cfg.PresignTTL > 0 {
			expires = cfg.PresignTTL
		} else {
			expires = DefaultPresignTTL
		}
	}
	if expires > MaxPresignTTL {
		expires = MaxPresignTTL
	}
	expiresSec := int64(expires.Seconds())
	if expiresSec < 1 {
		expiresSec = 1
	}

	region := strings.TrimSpace(cfg.Region)
	if region == "" {
		region = "auto"
	}

	endpoint := strings.TrimSpace(cfg.Endpoint)
	if endpoint == "" {
		if strings.TrimSpace(cfg.AccountID) == "" {
			return "", errors.New("r2 accountId or endpoint is required")
		}
		endpoint = fmt.Sprintf("https://%s.r2.cloudflarestorage.com", strings.TrimSpace(cfg.AccountID))
	}
	parsedEndpoint, err := url.Parse(endpoint)
	if err != nil || parsedEndpoint.Scheme == "" || parsedEndpoint.Host == "" {
		return "", fmt.Errorf("invalid r2 endpoint: %q", endpoint)
	}

	scheme := strings.ToLower(parsedEndpoint.Scheme)
	host := strings.ToLower(parsedEndpoint.Host)
	var canonicalURI string
	if cfg.UseVirtualHosted {
		host = strings.ToLower(cfg.Bucket) + "." + host
		canonicalURI = "/" + encodeS3Path(objectKey)
	} else {
		canonicalURI = "/" + encodeS3Segment(cfg.Bucket) + "/" + encodeS3Path(objectKey)
	}

	utcNow := now.UTC()
	amzDate := utcNow.Format("20060102T150405Z")
	dateStamp := utcNow.Format("20060102")
	service := "s3"
	credentialScope := fmt.Sprintf("%s/%s/%s/aws4_request", dateStamp, region, service)
	credential := fmt.Sprintf("%s/%s", cfg.AccessKeyID, credentialScope)

	queryParams := [][2]string{
		{"X-Amz-Algorithm", "AWS4-HMAC-SHA256"},
		{"X-Amz-Credential", credential},
		{"X-Amz-Date", amzDate},
		{"X-Amz-Expires", strconv.FormatInt(expiresSec, 10)},
		{"X-Amz-SignedHeaders", "host"},
	}
	canonicalQuery := buildCanonicalQuery(queryParams)

	canonicalHeaders := "host:" + host + "\n"
	signedHeaders := "host"
	payloadHash := "UNSIGNED-PAYLOAD"

	canonicalRequest := strings.Join([]string{
		http.MethodGet,
		canonicalURI,
		canonicalQuery,
		canonicalHeaders,
		signedHeaders,
		payloadHash,
	}, "\n")

	crSum := sha256.Sum256([]byte(canonicalRequest))
	stringToSign := strings.Join([]string{
		"AWS4-HMAC-SHA256",
		amzDate,
		credentialScope,
		hex.EncodeToString(crSum[:]),
	}, "\n")

	signingKey := deriveSigV4SigningKey(cfg.SecretAccessKey, dateStamp, region, service)
	signature := hex.EncodeToString(hmacSHA256(signingKey, []byte(stringToSign)))

	return fmt.Sprintf("%s://%s%s?%s&X-Amz-Signature=%s",
		scheme,
		host,
		canonicalURI,
		canonicalQuery,
		signature,
	), nil
}

func deriveSigV4SigningKey(secretKey, dateStamp, region, service string) []byte {
	kDate := hmacSHA256([]byte("AWS4"+secretKey), []byte(dateStamp))
	kRegion := hmacSHA256(kDate, []byte(region))
	kService := hmacSHA256(kRegion, []byte(service))
	return hmacSHA256(kService, []byte("aws4_request"))
}

func hmacSHA256(key, data []byte) []byte {
	mac := hmac.New(sha256.New, key)
	_, _ = mac.Write(data)
	return mac.Sum(nil)
}

func buildCanonicalQuery(params [][2]string) string {
	encoded := make([][2]string, len(params))
	for i, kv := range params {
		encoded[i] = [2]string{awsURIEncode(kv[0]), awsURIEncode(kv[1])}
	}
	sort.Slice(encoded, func(i, j int) bool {
		if encoded[i][0] != encoded[j][0] {
			return encoded[i][0] < encoded[j][0]
		}
		return encoded[i][1] < encoded[j][1]
	})
	parts := make([]string, len(encoded))
	for i, kv := range encoded {
		parts[i] = kv[0] + "=" + kv[1]
	}
	return strings.Join(parts, "&")
}

func encodeS3Path(key string) string {
	segments := strings.Split(key, "/")
	for i, seg := range segments {
		segments[i] = encodeS3Segment(seg)
	}
	return strings.Join(segments, "/")
}

func encodeS3Segment(s string) string {
	return awsURIEncode(s)
}

// awsURIEncode implements RFC 3986 percent-encoding required by AWS SigV4 (unreserved: A-Z a-z 0-9 - _ . ~).
func awsURIEncode(s string) string {
	var b strings.Builder
	b.Grow(len(s))
	for i := range len(s) {
		c := s[i]
		if (c >= 'A' && c <= 'Z') ||
			(c >= 'a' && c <= 'z') ||
			(c >= '0' && c <= '9') ||
			c == '-' || c == '_' || c == '.' || c == '~' {
			b.WriteByte(c)
		} else {
			fmt.Fprintf(&b, "%%%02X", c)
		}
	}
	return b.String()
}

// Store persists editor handoff packs.
type Store interface {
	Create(ctx context.Context, pack *HandoffPack) error
	GetByTokenHash(ctx context.Context, tokenHash string) (*HandoffPack, error)
	Revoke(ctx context.Context, tokenHash string, workspaceID string, now time.Time) error
}

// MemoryStore is a concurrency-safe in-memory Store for handoff packs.
type MemoryStore struct {
	mu          sync.RWMutex
	byTokenHash map[string]*HandoffPack
}

// NewMemoryStore creates an initialized MemoryStore.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		byTokenHash: make(map[string]*HandoffPack),
	}
}

// Create stores a handoff pack indexed by its SHA-256 token hash.
func (s *MemoryStore) Create(_ context.Context, pack *HandoffPack) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	s.byTokenHash[pack.TokenHash] = clonePack(pack)
	return nil
}

// GetByTokenHash retrieves a clone of a handoff pack by token hash.
func (s *MemoryStore) GetByTokenHash(_ context.Context, tokenHash string) (*HandoffPack, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	pack, ok := s.byTokenHash[tokenHash]
	if !ok {
		return nil, ErrNotFound
	}
	return clonePack(pack), nil
}

// Revoke marks a handoff pack revoked after validating workspace ownership.
func (s *MemoryStore) Revoke(_ context.Context, tokenHash string, workspaceID string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	pack, ok := s.byTokenHash[tokenHash]
	if !ok {
		return ErrNotFound
	}
	if pack.WorkspaceID != workspaceID {
		return ErrForbidden
	}
	ts := now.UTC()
	pack.RevokedAt = &ts
	return nil
}

func clonePack(p *HandoffPack) *HandoffPack {
	cp := *p
	if p.RevokedAt != nil {
		t := *p.RevokedAt
		cp.RevokedAt = &t
	}
	if p.InlineFiles != nil {
		cp.InlineFiles = append([]InlineFile(nil), p.InlineFiles...)
	}
	if p.R2Assets != nil {
		cp.R2Assets = append([]R2Asset(nil), p.R2Assets...)
	}
	return &cp
}

// Handler serves Zero-Drift Editor Handoff Pack routes.
type Handler struct {
	store     Store
	principal PrincipalExtractor
	r2        R2Config
	ndaCheck  NDAPolicyChecker
	now       func() time.Time
}

// NewHandler constructs a handoff HTTP handler.
func NewHandler(store Store, r2 R2Config, extractor PrincipalExtractor) *Handler {
	if store == nil {
		store = NewMemoryStore()
	}
	return &Handler{
		store:     store,
		principal: extractor,
		r2:        r2,
		now:       func() time.Time { return time.Now().UTC() },
	}
}

// SetNDAPolicyChecker installs an optional live workspace NDA checker evaluated on zero-login downloads.
func (h *Handler) SetNDAPolicyChecker(fn NDAPolicyChecker) {
	h.ndaCheck = fn
}

// RegisterRoutes attaches handoff routes onto a gorilla/mux router.
func (h *Handler) RegisterRoutes(r *mux.Router) {
	r.HandleFunc("/v1/handoff", h.HandleCreate).Methods(http.MethodPost)
	r.HandleFunc("/v1/handoff/{token}", h.HandleDownload).Methods(http.MethodGet)
	r.HandleFunc("/v1/handoff/{token}", h.HandleRevoke).Methods(http.MethodDelete)
}

// HandleCreate serves authenticated POST /v1/handoff.
func (h *Handler) HandleCreate(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}
	if !isCreatorOrHigher(principal.Role) {
		writeJSONError(w, http.StatusForbidden, "forbidden", "creator role or higher is required to create handoff packs")
		return
	}

	// Enterprise NDA check: fail closed if JWT OR live org policy enforces local-only media,
	// or if live NDA policy lookup fails.
	if principal.EnforceLocalOnlyMedia {
		writeJSONError(w, http.StatusForbidden, "nda_local_only_media", "Enterprise NDA enforces local-only media; cloud handoff packs are disabled")
		return
	}
	if h.ndaCheck != nil {
		liveNDA, err := h.ndaCheck(r.Context(), principal.WorkspaceID)
		if err != nil {
			writeJSONError(w, http.StatusServiceUnavailable, "nda_policy_unavailable", "unable to verify Enterprise NDA policy")
			return
		}
		if liveNDA {
			writeJSONError(w, http.StatusForbidden, "nda_local_only_media", "Enterprise NDA enforces local-only media; cloud handoff packs are disabled")
			return
		}
	}

	r.Body = http.MaxBytesReader(w, r.Body, MaxRequestBodyBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "bundle_too_large", "handoff payload exceeds maximum size")
			return
		}
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read handoff request")
		return
	}

	var req CreateHandoffRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "invalid handoff creation payload")
		return
	}

	if strings.TrimSpace(req.ScriptID) == "" || strings.TrimSpace(req.ScriptTitle) == "" {
		writeJSONError(w, http.StatusBadRequest, "invalid_request", "scriptId and scriptTitle are required")
		return
	}
	if len(req.InlineFiles) == 0 && len(req.R2Assets) == 0 {
		writeJSONError(w, http.StatusBadRequest, "empty_handoff", "at least one inlineFile or r2Asset is required")
		return
	}
	if len(req.InlineFiles) > MaxInlineFiles {
		writeJSONError(w, http.StatusBadRequest, "too_many_files", fmt.Sprintf("inlineFiles exceeds limit of %d", MaxInlineFiles))
		return
	}
	if len(req.R2Assets) > MaxR2Assets {
		writeJSONError(w, http.StatusBadRequest, "too_many_assets", fmt.Sprintf("r2Assets exceeds limit of %d", MaxR2Assets))
		return
	}
	if security.ContainsSecret(req.ScriptTitle) || security.ContainsSecret(req.ScriptID) || security.ContainsSecret(req.TakeID) {
		writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "handoff metadata contains prohibited credential material (INV-17)")
		return
	}

	ttl := MaxHandoffTTL
	if req.TTLSeconds != 0 {
		if req.TTLSeconds < 60 || req.TTLSeconds > maxHandoffTTLSeconds {
			writeJSONError(w, http.StatusBadRequest, "invalid_ttl", "ttlSeconds must be between 60 seconds and 30 days")
			return
		}
		ttl = time.Duration(req.TTLSeconds) * time.Second
	}

	seenNames := make(map[string]struct{}, len(req.InlineFiles)+len(req.R2Assets))
	inlineFiles := make([]InlineFile, 0, len(req.InlineFiles))
	totalInlineBytes := 0
	for _, f := range req.InlineFiles {
		safeName, err := SanitizeFilename(f.Filename)
		if err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid_filename", err.Error())
			return
		}
		if _, dup := seenNames[strings.ToLower(safeName)]; dup {
			writeJSONError(w, http.StatusBadRequest, "duplicate_filename", fmt.Sprintf("duplicate filename %q", safeName))
			return
		}
		seenNames[strings.ToLower(safeName)] = struct{}{}

		size := len(f.Content)
		totalInlineBytes += size
		if totalInlineBytes > MaxInlineBundleBytes {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "inline_bundle_too_large", "inline metadata bundle exceeds 2 MiB limit")
			return
		}
		if security.ContainsSecret(f.Content) {
			writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "inline file contains prohibited credential material (INV-17)")
			return
		}

		sum := sha256.Sum256([]byte(f.Content))
		inlineFiles = append(inlineFiles, InlineFile{
			Filename:    safeName,
			Content:     f.Content,
			ContentType: ContentTypeForFilename(safeName),
			SizeBytes:   size,
			SHA256:      hex.EncodeToString(sum[:]),
		})
	}

	if _, ok := security.ValidateSafeFilename(principal.WorkspaceID); !ok {
		writeJSONError(w, http.StatusForbidden, "invalid_workspace", "workspace identifier is invalid")
		return
	}
	requiredPrefix := WorkspaceObjectKeyPrefix(principal.WorkspaceID)

	r2Assets := make([]R2Asset, 0, len(req.R2Assets))
	for _, a := range req.R2Assets {
		safeName, err := SanitizeFilename(a.Filename)
		if err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid_filename", err.Error())
			return
		}
		safeKey, err := ValidateR2ObjectKey(a.ObjectKey)
		if err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid_object_key", err.Error())
			return
		}
		if !strings.HasPrefix(safeKey, requiredPrefix) {
			writeJSONError(w, http.StatusForbidden, "forbidden_object_key", "objectKey must be scoped within the caller workspace")
			return
		}
		r2Assets = append(r2Assets, R2Asset{
			Filename:    safeName,
			ObjectKey:   safeKey,
			SizeBytes:   a.SizeBytes,
			ContentType: ContentTypeForFilename(safeName),
			SHA256:      a.SHA256,
		})
	}

	rawToken, err := generateToken()
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "token_failed", "failed to generate handoff token")
		return
	}

	now := h.now()
	pack := &HandoffPack{
		ID:            uuid.NewString(),
		WorkspaceID:   principal.WorkspaceID,
		CreatorID:     principal.UserID,
		TokenHash:     HashToken(rawToken),
		ScriptID:      req.ScriptID,
		ScriptTitle:   req.ScriptTitle,
		TakeID:        req.TakeID,
		InlineFiles:   inlineFiles,
		R2Assets:      r2Assets,
		CreatedAt:     now,
		ExpiresAt:     now.Add(ttl),
		TotalInlineSZ: totalInlineBytes,
	}

	if err := h.store.Create(r.Context(), pack); err != nil {
		switch {
		case errors.Is(err, ErrForbidden):
			writeJSONError(w, http.StatusForbidden, "forbidden", "insufficient permissions to create handoff pack")
		case errors.Is(err, ErrInvalidFilename):
			writeJSONError(w, http.StatusBadRequest, "invalid_filename", err.Error())
		default:
			writeJSONError(w, http.StatusInternalServerError, "create_failed", "failed to store handoff pack")
		}
		return
	}

	writeJSON(w, http.StatusCreated, CreateHandoffResponse{
		ID:          pack.ID,
		Token:       rawToken,
		DownloadURL: "/v1/handoff/" + rawToken,
		CreatedAt:   pack.CreatedAt,
		ExpiresAt:   pack.ExpiresAt,
	})
}

// HandleDownload serves zero-login editor GET /v1/handoff/{token}.
func (h *Handler) HandleDownload(w http.ResponseWriter, r *http.Request) {
	setDownloadSecurityHeaders(w)

	token := mux.Vars(r)["token"]
	if strings.TrimSpace(token) == "" {
		writeJSONError(w, http.StatusNotFound, "not_found", "handoff pack not found")
		return
	}

	pack, err := h.store.GetByTokenHash(r.Context(), HashToken(token))
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			writeJSONError(w, http.StatusNotFound, "not_found", "handoff pack not found")
			return
		}
		writeJSONError(w, http.StatusInternalServerError, "lookup_failed", "failed to load handoff pack")
		return
	}

	now := h.now()
	if pack.RevokedAt != nil {
		writeJSONError(w, http.StatusGone, "handoff_revoked", "handoff pack has been revoked")
		return
	}
	if !now.Before(pack.ExpiresAt) {
		writeJSONError(w, http.StatusGone, "handoff_expired", "handoff pack has expired after its 30-day lifetime")
		return
	}
	if h.ndaCheck != nil {
		liveNDA, err := h.ndaCheck(r.Context(), pack.WorkspaceID)
		if err != nil {
			writeJSONError(w, http.StatusServiceUnavailable, "nda_policy_unavailable", "unable to verify Enterprise NDA policy")
			return
		}
		if liveNDA {
			writeJSONError(w, http.StatusForbidden, "nda_local_only_media", "Enterprise NDA enforces local-only media")
			return
		}
	}

	// Optional direct single-file inline attachment download (?file=<filename> or ?format=<ext>).
	if requestedFile := r.URL.Query().Get("file"); requestedFile != "" {
		safeName, err := SanitizeFilename(requestedFile)
		if err != nil {
			writeJSONError(w, http.StatusBadRequest, "invalid_filename", err.Error())
			return
		}
		for _, f := range pack.InlineFiles {
			if f.Filename == safeName {
				serveInlineAttachment(w, f)
				return
			}
		}
		writeJSONError(w, http.StatusNotFound, "file_not_found", "requested file not found in handoff pack")
		return
	}
	if requestedFormat := strings.TrimSpace(r.URL.Query().Get("format")); requestedFormat != "" {
		normFmt := strings.ToLower(strings.TrimPrefix(requestedFormat, "."))
		ext, allowed := allowlistedFormats[normFmt]
		if !allowed {
			writeJSONError(w, http.StatusBadRequest, "invalid_format", "format must be one of fcpxml, edl, csv, srt, or vtt")
			return
		}
		for _, f := range pack.InlineFiles {
			if strings.HasSuffix(strings.ToLower(f.Filename), ext) {
				serveInlineAttachment(w, f)
				return
			}
		}
		writeJSONError(w, http.StatusNotFound, "file_not_found", "requested format not found in handoff pack")
		return
	}

	presigned := make([]PresignedAsset, 0, len(pack.R2Assets))
	if len(pack.R2Assets) > 0 {
		ttl := h.r2.PresignTTL
		if ttl <= 0 {
			ttl = DefaultPresignTTL
		}
		remaining := pack.ExpiresAt.Sub(now)
		if remaining < ttl {
			ttl = remaining
		}
		for _, a := range pack.R2Assets {
			signedURL, err := PresignR2GetURL(h.r2, a.ObjectKey, ttl, now)
			if err != nil {
				writeJSONError(w, http.StatusInternalServerError, "presign_failed", "failed to presign R2 handoff asset")
				return
			}
			presigned = append(presigned, PresignedAsset{
				R2Asset:     a,
				DownloadURL: signedURL,
				ExpiresAt:   now.Add(ttl),
			})
		}
	}

	writeJSON(w, http.StatusOK, DownloadHandoffResponse{
		ID:          pack.ID,
		ScriptID:    pack.ScriptID,
		ScriptTitle: pack.ScriptTitle,
		TakeID:      pack.TakeID,
		InlineFiles: pack.InlineFiles,
		R2Assets:    presigned,
		CreatedAt:   pack.CreatedAt,
		ExpiresAt:   pack.ExpiresAt,
	})
}

// HandleRevoke serves authenticated DELETE /v1/handoff/{token}.
func (h *Handler) HandleRevoke(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}
	if !isCreatorOrHigher(principal.Role) {
		writeJSONError(w, http.StatusForbidden, "forbidden", "creator role or higher is required to revoke handoff packs")
		return
	}

	token := mux.Vars(r)["token"]
	if strings.TrimSpace(token) == "" {
		writeJSONError(w, http.StatusNotFound, "not_found", "handoff pack not found")
		return
	}

	err := h.store.Revoke(r.Context(), HashToken(token), principal.WorkspaceID, h.now())
	if err != nil {
		switch {
		case errors.Is(err, ErrNotFound):
			writeJSONError(w, http.StatusNotFound, "not_found", "handoff pack not found")
		case errors.Is(err, ErrForbidden):
			writeJSONError(w, http.StatusForbidden, "forbidden", "cannot revoke handoff belonging to another workspace")
		default:
			writeJSONError(w, http.StatusInternalServerError, "revoke_failed", "failed to revoke handoff pack")
		}
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}

func (h *Handler) authenticate(w http.ResponseWriter, r *http.Request) (Principal, bool) {
	if h.principal == nil {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return Principal{}, false
	}
	principal, err := h.principal(r)
	if err != nil {
		if errors.Is(err, ErrForbidden) {
			writeJSONError(w, http.StatusForbidden, "forbidden", "access denied")
			return Principal{}, false
		}
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "authentication required")
		return Principal{}, false
	}
	if strings.TrimSpace(principal.WorkspaceID) == "" {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "workspace context missing")
		return Principal{}, false
	}
	return principal, true
}

// HashToken returns the SHA-256 hex digest of a raw handoff token.
func HashToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

func generateToken() (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

func serveInlineAttachment(w http.ResponseWriter, f InlineFile) {
	disposition := mime.FormatMediaType("attachment", map[string]string{"filename": f.Filename})
	if disposition == "" {
		disposition = "attachment"
	}
	w.Header().Set("Content-Type", f.ContentType)
	w.Header().Set("Content-Disposition", disposition)
	w.WriteHeader(http.StatusOK)
	_, _ = io.WriteString(w, f.Content)
}

func setDownloadSecurityHeaders(w http.ResponseWriter) {
	w.Header().Set("Referrer-Policy", "no-referrer")
	w.Header().Set("X-Robots-Tag", "noindex, nofollow")
	w.Header().Set("X-Content-Type-Options", "nosniff")
	w.Header().Set("Cache-Control", "no-store")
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

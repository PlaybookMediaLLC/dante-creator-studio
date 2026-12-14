// SPDX-License-Identifier: Apache-2.0

// Package reviews implements cryptographic client approval links, canonical JSON
// SHA-256 revision locking, anti-spoofing public review comments, and XSS-safe
// standalone HTML Sign-Off Certificates.
package reviews

import (
	"bytes"
	"context"
	"crypto/rand"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"html"
	"io"
	"math"
	"net/http"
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
	// MaxPublicPostBytes enforces the 64 KiB body cap on POST /v1/reviews/{token}.
	MaxPublicPostBytes = 64 * 1024
	// MaxCreateReviewBytes caps authenticated POST /v1/reviews bodies at 2 MiB.
	MaxCreateReviewBytes = 2 * 1024 * 1024
	// MaxCommentChars caps individual public comment length.
	MaxCommentChars = 16000
	// MaxCommentsPerReview caps the number of client comments accepted on a single review link.
	MaxCommentsPerReview = 200
	// DefaultReviewTTL is the automatic 30-day expiry window for client approval links.
	DefaultReviewTTL = 30 * 24 * time.Hour
	// MaxAuthorNameChars caps displayed client/reviewer names.
	MaxAuthorNameChars = 120
	// AuthorRoleClient is the sole role permitted on public review submissions.
	AuthorRoleClient = "client"
	// AuthorRoleCreator identifies the authenticated workspace creator.
	AuthorRoleCreator = "creator"
	// DefaultListReviewsLimit is the default page size for GET /v1/reviews.
	DefaultListReviewsLimit = 50
	// MaxListReviewsLimit is the maximum page size for GET /v1/reviews.
	MaxListReviewsLimit = 100
)

// LockStatus describes the cryptographic verification state of a review's revision lock.
type LockStatus string

const (
	// LockStatusUnlocked indicates the revision matches the review link snapshot and is not yet locked.
	LockStatusUnlocked LockStatus = "unlocked"
	// LockStatusLockedValid indicates the review is cryptographically locked and matches the current revision.
	LockStatusLockedValid LockStatus = "lockedValid"
	// LockStatusStaleModified indicates the script revision diverged from the expected or locked SHA-256 hash.
	LockStatusStaleModified LockStatus = "staleModified"
)

var (
	// ErrUnauthorized indicates missing or invalid creator credentials.
	ErrUnauthorized = errors.New("unauthorized")
	// ErrForbidden indicates the authenticated caller cannot access the resource.
	ErrForbidden = errors.New("forbidden")
	// ErrNotFound indicates the review token or ID does not exist.
	ErrNotFound = errors.New("review not found")
	// ErrGone indicates the review link has expired or been revoked.
	ErrGone = errors.New("review expired or revoked")
	// ErrConflict indicates an immutable lock violation, stale revision hash, or comment limit.
	ErrConflict = errors.New("review lock conflict")
	// ErrTooManyComments indicates the review has reached the 200-comment ceiling.
	ErrTooManyComments = errors.New("review comment limit reached")
	// ErrInvalidInput indicates malformed or out-of-range client input.
	ErrInvalidInput = errors.New("invalid review input")
)

// Principal identifies the authenticated creator for protected review management routes.
type Principal struct {
	UserID      string
	WorkspaceID string
	DisplayName string
	Email       string
	Role        string
}

func isAdminOrHigher(role string) bool {
	switch strings.ToLower(strings.TrimSpace(role)) {
	case "owner", "admin":
		return true
	default:
		return false
	}
}

// PrincipalExtractor extracts the authenticated Principal from an HTTP request.
type PrincipalExtractor func(r *http.Request) (Principal, error)

// ScriptRevision is the canonical content payload hashed for immutable approval locks.
type ScriptRevision struct {
	ScriptID   string            `json:"scriptId"`
	Title      string            `json:"title"`
	Body       string            `json:"body"`
	Paragraphs []string          `json:"paragraphs,omitempty"`
	Version    int               `json:"version"`
	Metadata   map[string]string `json:"metadata,omitempty"`
}

// Comment represents an inline or script-level client review comment.
type Comment struct {
	ID             string    `json:"id"`
	AuthorName     string    `json:"authorName"`
	AuthorRole     string    `json:"author_role"`
	ParagraphIndex *int      `json:"paragraph_index,omitempty"`
	GateKey        string    `json:"gateKey,omitempty"`
	Body           string    `json:"body"`
	CreatedAt      time.Time `json:"createdAt"`
}

// MarshalJSON emits both snake_case (Go/native clients) and camelCase (web client)
// comment field names for cross-client compatibility.
func (c Comment) MarshalJSON() ([]byte, error) {
	var gateKey *string
	if strings.TrimSpace(c.GateKey) != "" {
		gk := c.GateKey
		gateKey = &gk
	}
	wire := struct {
		ID             string    `json:"id"`
		AuthorName     string    `json:"authorName"`
		AuthorRole     string    `json:"author_role"`
		AuthorRoleC    string    `json:"authorRole"`
		ParagraphIndex *int      `json:"paragraph_index,omitempty"`
		ParagraphIdxC  *int      `json:"paragraphIndex"`
		GateKey        *string   `json:"gateKey"`
		Body           string    `json:"body"`
		CreatedAt      time.Time `json:"createdAt"`
	}{
		ID:             c.ID,
		AuthorName:     c.AuthorName,
		AuthorRole:     c.AuthorRole,
		AuthorRoleC:    c.AuthorRole,
		ParagraphIndex: c.ParagraphIndex,
		ParagraphIdxC:  c.ParagraphIndex,
		GateKey:        gateKey,
		Body:           c.Body,
		CreatedAt:      c.CreatedAt,
	}
	return json.Marshal(wire)
}

// Review stores the cryptographic approval link, revision snapshot, comments, and immutable lock state.
type Review struct {
	ID                   string         `json:"id"`
	WorkspaceID          string         `json:"workspaceId"`
	CreatorID            string         `json:"creatorId"`
	CreatorName          string         `json:"creatorName"`
	TokenHash            string         `json:"-"`
	ExpectedRevisionHash string         `json:"expectedRevisionHash"`
	CurrentRevision      ScriptRevision `json:"revision"`
	Locked               bool           `json:"locked"`
	LockedRevisionHash   string         `json:"lockedRevisionHash,omitempty"`
	LockedAt             *time.Time     `json:"lockedAt,omitempty"`
	LockedBy             string         `json:"lockedBy,omitempty"`
	ApprovedByEmail      string         `json:"approvedByEmail,omitempty"`
	LockedByRole         string         `json:"lockedByRole,omitempty"`
	CertificateID        string         `json:"certificateId,omitempty"`
	Comments             []Comment      `json:"comments"`
	CreatedAt            time.Time      `json:"createdAt"`
	UpdatedAt            time.Time      `json:"updatedAt,omitempty"`
	ExpiresAt            time.Time      `json:"expiresAt"`
	RevokedAt            *time.Time     `json:"revokedAt,omitempty"`
}

// ReviewSummary is the sanitized workspace review item returned by GET /v1/reviews.
// It intentionally excludes raw capability tokens and token hashes.
type ReviewSummary struct {
	ID              string     `json:"id"`
	ScriptID        string     `json:"scriptId"`
	Title           string     `json:"title"`
	Version         int        `json:"version"`
	Status          LockStatus `json:"status"`
	Locked          bool       `json:"locked"`
	ApprovedByName  string     `json:"approvedByName"`
	ApprovedByEmail string     `json:"approvedByEmail"`
	CreatedAt       time.Time  `json:"createdAt"`
	UpdatedAt       time.Time  `json:"updatedAt"`
	ExpiresAt       time.Time  `json:"expiresAt"`
	Revoked         bool       `json:"revoked"`
}

// ToReviewSummary converts a Review into a sanitized ReviewSummary without any token material.
func ToReviewSummary(review *Review) ReviewSummary {
	updatedAt := review.UpdatedAt
	if updatedAt.IsZero() {
		updatedAt = review.CreatedAt
		if review.LockedAt != nil && review.LockedAt.After(updatedAt) {
			updatedAt = *review.LockedAt
		}
		if review.RevokedAt != nil && review.RevokedAt.After(updatedAt) {
			updatedAt = *review.RevokedAt
		}
	}
	return ReviewSummary{
		ID:              review.ID,
		ScriptID:        review.CurrentRevision.ScriptID,
		Title:           review.CurrentRevision.Title,
		Version:         review.CurrentRevision.Version,
		Status:          VerifyRevisionLock(review),
		Locked:          review.Locked,
		ApprovedByName:  review.LockedBy,
		ApprovedByEmail: review.ApprovedByEmail,
		CreatedAt:       review.CreatedAt.UTC(),
		UpdatedAt:       updatedAt.UTC(),
		ExpiresAt:       review.ExpiresAt.UTC(),
		Revoked:         review.RevokedAt != nil,
	}
}

// CreateReviewRequest is the authenticated creator payload for POST /v1/reviews.
type CreateReviewRequest struct {
	Revision ScriptRevision `json:"revision"`
}

// CreateReviewResponse returns the created review and one-time raw capability token.
type CreateReviewResponse struct {
	ID           string     `json:"id"`
	Token        string     `json:"token"`
	ReviewPath   string     `json:"reviewPath"`
	RevisionHash string     `json:"revisionHash"`
	LockStatus   LockStatus `json:"lockStatus"`
	CreatedAt    time.Time  `json:"createdAt"`
	ExpiresAt    time.Time  `json:"expiresAt"`
}

// PublicRevisionLockView exposes the web review portal's `revisionLock` contract.
type PublicRevisionLockView struct {
	Status      LockStatus `json:"status"`
	LockedHash  *string    `json:"lockedHash"`
	CurrentHash string     `json:"currentHash"`
	LockedAt    *int64     `json:"lockedAt"`
}

// PublicReviewDetailView exposes the web review portal's `review` sub-object contract.
type PublicReviewDetailView struct {
	ScriptID        string  `json:"scriptId"`
	ScriptTitle     string  `json:"scriptTitle"`
	ScriptText      string  `json:"scriptText"`
	WorkingTitle    string  `json:"workingTitle"`
	BrandKitName    *string `json:"brandKitName"`
	Gates           []any   `json:"gates"`
	TitleVariants   []any   `json:"titleVariants"`
	ApprovedByName  *string `json:"approvedByName"`
	ApprovedByEmail *string `json:"approvedByEmail"`
	ApprovedAt      *int64  `json:"approvedAt"`
}

// PublicReviewView is the sanitized response returned by GET /v1/reviews/{token}
// and approve_lock on POST /v1/reviews/{token}.
type PublicReviewView struct {
	OK                   bool                   `json:"ok"`
	ID                   string                 `json:"id"`
	CreatorName          string                 `json:"creatorName"`
	Revision             ScriptRevision         `json:"revision"`
	Review               PublicReviewDetailView `json:"review"`
	RevisionLock         PublicRevisionLockView `json:"revisionLock"`
	CurrentRevisionHash  string                 `json:"currentRevisionHash"`
	ExpectedRevisionHash string                 `json:"expectedRevisionHash"`
	LockStatus           LockStatus             `json:"lockStatus"`
	Locked               bool                   `json:"locked"`
	LockedRevisionHash   string                 `json:"lockedRevisionHash,omitempty"`
	LockedAt             *time.Time             `json:"lockedAt,omitempty"`
	LockedBy             string                 `json:"lockedBy,omitempty"`
	LockedByRole         string                 `json:"lockedByRole,omitempty"`
	CertificateID        string                 `json:"certificateId,omitempty"`
	Comments             []Comment              `json:"comments"`
	CreatedAt            time.Time              `json:"createdAt"`
	ExpiresAt            time.Time              `json:"expiresAt"`
}

// PublicActionRequest is the body accepted by POST /v1/reviews/{token}.
// Supports both snake_case (Go/native) and camelCase (web review portal) field names.
type PublicActionRequest struct {
	Action                    string   `json:"action"`
	AuthorName                string   `json:"author_name,omitempty"`
	AuthorNameCamel           string   `json:"authorName,omitempty"`
	ReviewerName              string   `json:"reviewerName,omitempty"`
	ReviewerEmail             string   `json:"reviewerEmail,omitempty"`
	AuthorRole                string   `json:"author_role,omitempty"`
	AuthorRoleCamel           string   `json:"authorRole,omitempty"`
	ParagraphIndex            *float64 `json:"paragraph_index,omitempty"`
	ParagraphIndexCamel       *float64 `json:"paragraphIndex,omitempty"`
	GateKey                   string   `json:"gateKey,omitempty"`
	Body                      string   `json:"body,omitempty"`
	ExpectedRevisionHash      string   `json:"expected_revision_hash,omitempty"`
	ExpectedRevisionHashCamel string   `json:"expectedRevisionHash,omitempty"`
}

func (r PublicActionRequest) effectiveAuthorName() string {
	for _, candidate := range []string{r.AuthorName, r.AuthorNameCamel, r.ReviewerName} {
		if strings.TrimSpace(candidate) != "" {
			return candidate
		}
	}
	return ""
}

func (r PublicActionRequest) effectiveParagraphIndex() *float64 {
	if r.ParagraphIndex != nil {
		return r.ParagraphIndex
	}
	return r.ParagraphIndexCamel
}

func (r PublicActionRequest) effectiveExpectedHash() string {
	if s := strings.TrimSpace(r.ExpectedRevisionHash); s != "" {
		return s
	}
	return strings.TrimSpace(r.ExpectedRevisionHashCamel)
}

// ComputeRevisionHash computes a deterministic canonical JSON SHA-256 hex digest for a ScriptRevision.
func ComputeRevisionHash(rev ScriptRevision) (string, error) {
	canonical, err := canonicalRevisionJSON(rev)
	if err != nil {
		return "", err
	}
	sum := sha256.Sum256(canonical)
	return hex.EncodeToString(sum[:]), nil
}

func canonicalRevisionJSON(rev ScriptRevision) ([]byte, error) {
	var buf bytes.Buffer
	buf.WriteByte('{')

	// Emit keys in strict lexicographical order: body, metadata, paragraphs, scriptId, title, version.
	writeCanonicalKV(&buf, "body", rev.Body, true)
	buf.WriteByte(',')

	buf.WriteString(`"metadata":{`)
	if len(rev.Metadata) > 0 {
		keys := make([]string, 0, len(rev.Metadata))
		for k := range rev.Metadata {
			keys = append(keys, k)
		}
		sort.Strings(keys)
		for i, k := range keys {
			if i > 0 {
				buf.WriteByte(',')
			}
			writeCanonicalKV(&buf, k, rev.Metadata[k], false)
		}
	}
	buf.WriteString(`},`)

	buf.WriteString(`"paragraphs":[`)
	for i, p := range rev.Paragraphs {
		if i > 0 {
			buf.WriteByte(',')
		}
		if err := encodeCanonicalString(&buf, p); err != nil {
			return nil, err
		}
	}
	buf.WriteString(`],`)

	writeCanonicalKV(&buf, "scriptId", rev.ScriptID, false)
	buf.WriteByte(',')
	writeCanonicalKV(&buf, "title", rev.Title, false)
	buf.WriteByte(',')
	buf.WriteString(`"version":`)
	buf.WriteString(strconv.Itoa(rev.Version))

	buf.WriteByte('}')
	return buf.Bytes(), nil
}

func writeCanonicalKV(buf *bytes.Buffer, key, value string, _ bool) {
	_ = encodeCanonicalString(buf, key)
	buf.WriteByte(':')
	_ = encodeCanonicalString(buf, value)
}

func encodeCanonicalString(buf *bytes.Buffer, s string) error {
	var tmp bytes.Buffer
	enc := json.NewEncoder(&tmp)
	enc.SetEscapeHTML(false)
	if err := enc.Encode(s); err != nil {
		return err
	}
	encoded := bytes.TrimSuffix(tmp.Bytes(), []byte("\n"))
	_, err := buf.Write(encoded)
	return err
}

// VerifyRevisionLock verifies a review's current script content against its expected or locked SHA-256 hash.
func VerifyRevisionLock(review *Review) LockStatus {
	if review == nil {
		return LockStatusStaleModified
	}
	currentHash, err := ComputeRevisionHash(review.CurrentRevision)
	if err != nil {
		return LockStatusStaleModified
	}

	if review.Locked {
		if review.LockedRevisionHash != "" &&
			subtle.ConstantTimeCompare([]byte(currentHash), []byte(review.LockedRevisionHash)) == 1 {
			return LockStatusLockedValid
		}
		return LockStatusStaleModified
	}

	if review.ExpectedRevisionHash != "" &&
		subtle.ConstantTimeCompare([]byte(currentHash), []byte(review.ExpectedRevisionHash)) != 1 {
		return LockStatusStaleModified
	}
	return LockStatusUnlocked
}

// ValidateParagraphIndex validates that an optional paragraph index is finite, integral, non-negative,
// and within bounds of the revision's paragraphs.
func ValidateParagraphIndex(raw *float64, paragraphCount int) (*int, error) {
	if raw == nil {
		return nil, nil
	}
	v := *raw
	if math.IsNaN(v) || math.IsInf(v, 0) {
		return nil, fmt.Errorf("%w: paragraph_index must be finite", ErrInvalidInput)
	}
	if v < 0 || math.Trunc(v) != v {
		return nil, fmt.Errorf("%w: paragraph_index must be a non-negative integer", ErrInvalidInput)
	}
	if v > float64(math.MaxInt32) {
		return nil, fmt.Errorf("%w: paragraph_index out of range", ErrInvalidInput)
	}
	idx := int(v)
	if idx < 0 || idx >= paragraphCount {
		return nil, fmt.Errorf("%w: paragraph_index %d out of range for paragraph count %d", ErrInvalidInput, idx, paragraphCount)
	}
	return &idx, nil
}

// Store persists reviews, comments, revocations, and cryptographic lock transitions.
type Store interface {
	Create(ctx context.Context, review *Review) error
	GetByTokenHash(ctx context.Context, tokenHash string) (*Review, error)
	ListByWorkspace(ctx context.Context, workspaceID string, limit int) ([]ReviewSummary, error)
	UpdateRevision(ctx context.Context, reviewID string, newRevision ScriptRevision) error
	AddComment(ctx context.Context, tokenHash string, comment Comment) (*Review, error)
	ApproveLock(ctx context.Context, tokenHash string, approverName string, approverEmail string, expectedHash string, now time.Time) (*Review, error)
	Revoke(ctx context.Context, tokenHash string, workspaceID string, now time.Time) error
}

// MemoryStore is a concurrency-safe in-memory review store.
type MemoryStore struct {
	mu          sync.RWMutex
	byTokenHash map[string]*Review
	byID        map[string]*Review
}

// NewMemoryStore creates an initialized MemoryStore.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		byTokenHash: make(map[string]*Review),
		byID:        make(map[string]*Review),
	}
}

// Create stores a newly minted review.
func (s *MemoryStore) Create(_ context.Context, review *Review) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	cp := cloneReview(review)
	if cp.UpdatedAt.IsZero() {
		cp.UpdatedAt = cp.CreatedAt
	}
	s.byTokenHash[cp.TokenHash] = cp
	s.byID[cp.ID] = cp
	return nil
}

// GetByTokenHash retrieves a review clone by the SHA-256 hash of its capability token.
func (s *MemoryStore) GetByTokenHash(_ context.Context, tokenHash string) (*Review, error) {
	s.mu.RLock()
	defer s.mu.RUnlock()
	rev, ok := s.byTokenHash[tokenHash]
	if !ok {
		return nil, ErrNotFound
	}
	return cloneReview(rev), nil
}

// ListByWorkspace lists sanitized review summaries for workspaceID ordered by created_at DESC (capped at MaxListReviewsLimit).
func (s *MemoryStore) ListByWorkspace(_ context.Context, workspaceID string, limit int) ([]ReviewSummary, error) {
	wsID := strings.TrimSpace(workspaceID)
	if wsID == "" {
		return nil, ErrInvalidInput
	}
	if limit <= 0 {
		limit = DefaultListReviewsLimit
	}
	if limit > MaxListReviewsLimit {
		limit = MaxListReviewsLimit
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	matched := make([]*Review, 0)
	for _, rev := range s.byID {
		if rev.WorkspaceID == wsID {
			matched = append(matched, rev)
		}
	}
	sort.Slice(matched, func(i, j int) bool {
		if !matched[i].CreatedAt.Equal(matched[j].CreatedAt) {
			return matched[i].CreatedAt.After(matched[j].CreatedAt)
		}
		return matched[i].ID > matched[j].ID
	})
	if len(matched) > limit {
		matched = matched[:limit]
	}

	out := make([]ReviewSummary, 0, len(matched))
	for _, rev := range matched {
		out = append(out, ToReviewSummary(rev))
	}
	return out, nil
}

// UpdateRevision updates the live script revision associated with a review (e.g., when a creator edits the script).
func (s *MemoryStore) UpdateRevision(_ context.Context, reviewID string, newRevision ScriptRevision) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	rev, ok := s.byID[reviewID]
	if !ok {
		return ErrNotFound
	}
	rev.CurrentRevision = cloneScriptRevision(newRevision)
	rev.UpdatedAt = time.Now().UTC()
	return nil
}

// AddComment appends a client comment to an unlocked, active review (capped at MaxCommentsPerReview).
func (s *MemoryStore) AddComment(_ context.Context, tokenHash string, comment Comment) (*Review, error) {
	s.mu.Lock()
	defer s.mu.Unlock()
	rev, ok := s.byTokenHash[tokenHash]
	if !ok {
		return nil, ErrNotFound
	}
	now := comment.CreatedAt.UTC()
	if now.IsZero() {
		now = time.Now().UTC()
	}
	if rev.RevokedAt != nil || (!rev.ExpiresAt.IsZero() && !now.Before(rev.ExpiresAt)) {
		return nil, ErrGone
	}
	if rev.Locked {
		return nil, fmt.Errorf("%w: cannot add comments to a locked review", ErrConflict)
	}
	if len(rev.Comments) >= MaxCommentsPerReview {
		return nil, ErrTooManyComments
	}
	comment.AuthorRole = AuthorRoleClient
	rev.Comments = append(rev.Comments, comment)
	return cloneReview(rev), nil
}

// ApproveLock atomically applies an immutable SHA-256 approval lock.
// Already-locked or stale/modified revisions are rejected with ErrConflict (409 Conflict);
// expired or revoked links are rejected with ErrGone (410 Gone).
func (s *MemoryStore) ApproveLock(_ context.Context, tokenHash string, approverName string, approverEmail string, expectedHash string, now time.Time) (*Review, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	rev, ok := s.byTokenHash[tokenHash]
	if !ok {
		return nil, ErrNotFound
	}
	if rev.RevokedAt != nil || (!rev.ExpiresAt.IsZero() && !now.UTC().Before(rev.ExpiresAt)) {
		return nil, ErrGone
	}

	if rev.Locked {
		return nil, fmt.Errorf("%w: review is already cryptographically locked", ErrConflict)
	}

	status := VerifyRevisionLock(rev)
	if status != LockStatusUnlocked {
		return nil, fmt.Errorf("%w: revision is stale or modified", ErrConflict)
	}

	currentHash, err := ComputeRevisionHash(rev.CurrentRevision)
	if err != nil {
		return nil, err
	}
	if expectedHash != "" && subtle.ConstantTimeCompare([]byte(currentHash), []byte(expectedHash)) != 1 {
		return nil, fmt.Errorf("%w: client expected_revision_hash does not match current revision", ErrConflict)
	}

	lockedAt := now.UTC()
	rev.Locked = true
	rev.LockedRevisionHash = currentHash
	rev.LockedAt = &lockedAt
	rev.LockedBy = approverName
	rev.ApprovedByEmail = approverEmail
	rev.LockedByRole = AuthorRoleClient
	rev.CertificateID = uuid.NewString()
	rev.UpdatedAt = lockedAt

	return cloneReview(rev), nil
}

// Revoke marks a review link revoked after verifying workspace ownership.
func (s *MemoryStore) Revoke(_ context.Context, tokenHash string, workspaceID string, now time.Time) error {
	s.mu.Lock()
	defer s.mu.Unlock()
	rev, ok := s.byTokenHash[tokenHash]
	if !ok {
		return ErrNotFound
	}
	if rev.WorkspaceID != workspaceID {
		return ErrForbidden
	}
	ts := now.UTC()
	rev.RevokedAt = &ts
	rev.UpdatedAt = ts
	return nil
}

func cloneReview(r *Review) *Review {
	cp := *r
	cp.CurrentRevision = cloneScriptRevision(r.CurrentRevision)
	if r.LockedAt != nil {
		t := *r.LockedAt
		cp.LockedAt = &t
	}
	if r.RevokedAt != nil {
		t := *r.RevokedAt
		cp.RevokedAt = &t
	}
	cp.Comments = make([]Comment, len(r.Comments))
	for i, c := range r.Comments {
		cp.Comments[i] = c
		if c.ParagraphIndex != nil {
			idx := *c.ParagraphIndex
			cp.Comments[i].ParagraphIndex = &idx
		}
	}
	return &cp
}

func cloneScriptRevision(rev ScriptRevision) ScriptRevision {
	cp := rev
	if rev.Paragraphs != nil {
		cp.Paragraphs = append([]string(nil), rev.Paragraphs...)
	}
	if rev.Metadata != nil {
		cp.Metadata = make(map[string]string, len(rev.Metadata))
		for k, v := range rev.Metadata {
			cp.Metadata[k] = v
		}
	}
	return cp
}

// Handler serves creator and public cryptographic client approval endpoints.
type Handler struct {
	store     Store
	principal PrincipalExtractor
	now       func() time.Time
}

// NewHandler constructs a review HTTP handler.
func NewHandler(store Store, extractor PrincipalExtractor) *Handler {
	if store == nil {
		store = NewMemoryStore()
	}
	return &Handler{
		store:     store,
		principal: extractor,
		now:       func() time.Time { return time.Now().UTC() },
	}
}

// RegisterRoutes attaches review routes onto a gorilla/mux router.
func (h *Handler) RegisterRoutes(r *mux.Router) {
	r.HandleFunc("/v1/reviews", h.HandleListReviews).Methods(http.MethodGet)
	r.HandleFunc("/v1/reviews", h.HandleCreateReview).Methods(http.MethodPost)
	r.HandleFunc("/v1/reviews/{token}", h.HandleGetPublicReview).Methods(http.MethodGet)
	r.HandleFunc("/v1/reviews/{token}", h.HandlePostPublicAction).Methods(http.MethodPost)
	r.HandleFunc("/v1/reviews/{token}", h.HandleRevokeReview).Methods(http.MethodDelete)
}

// HandleListReviews serves authenticated GET /v1/reviews for the caller's workspace.
func (h *Handler) HandleListReviews(w http.ResponseWriter, r *http.Request) {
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
	if strings.TrimSpace(principal.WorkspaceID) == "" || strings.TrimSpace(principal.UserID) == "" {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid principal")
		return
	}

	limit := DefaultListReviewsLimit
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		parsed, parseErr := strconv.Atoi(rawLimit)
		if parseErr != nil || parsed <= 0 {
			writeJSONError(w, http.StatusBadRequest, "invalid_limit", "limit must be a positive integer")
			return
		}
		if parsed > MaxListReviewsLimit {
			parsed = MaxListReviewsLimit
		}
		limit = parsed
	}

	summaries, err := h.store.ListByWorkspace(r.Context(), principal.WorkspaceID, limit)
	if err != nil {
		switch {
		case errors.Is(err, ErrForbidden):
			writeJSONError(w, http.StatusForbidden, "forbidden", "insufficient permissions to list reviews")
		case errors.Is(err, ErrInvalidInput):
			writeJSONError(w, http.StatusBadRequest, "invalid_request", err.Error())
		default:
			writeJSONError(w, http.StatusInternalServerError, "list_failed", "failed to list workspace reviews")
		}
		return
	}
	if summaries == nil {
		summaries = []ReviewSummary{}
	}

	writeJSON(w, http.StatusOK, map[string]any{
		"ok":      true,
		"reviews": summaries,
	})
}

// HandleCreateReview serves POST /v1/reviews for authenticated creators.
func (h *Handler) HandleCreateReview(w http.ResponseWriter, r *http.Request) {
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
	if strings.TrimSpace(principal.WorkspaceID) == "" || strings.TrimSpace(principal.UserID) == "" {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid principal")
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, MaxCreateReviewBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "body_too_large", "request body exceeds limit")
			return
		}
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read request body")
		return
	}

	var req CreateReviewRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "invalid review creation payload")
		return
	}

	if strings.TrimSpace(req.Revision.ScriptID) == "" || strings.TrimSpace(req.Revision.Title) == "" {
		writeJSONError(w, http.StatusBadRequest, "invalid_revision", "revision scriptId and title are required")
		return
	}
	if revisionContainsSecret(req.Revision) {
		writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "review content contains prohibited credential material (INV-17)")
		return
	}
	if len(req.Revision.Paragraphs) == 0 && strings.TrimSpace(req.Revision.Body) != "" {
		req.Revision.Paragraphs = splitParagraphs(req.Revision.Body)
	}

	revHash, err := ComputeRevisionHash(req.Revision)
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "hash_failed", "failed to compute revision hash")
		return
	}

	rawToken, err := generateCapabilityToken()
	if err != nil {
		writeJSONError(w, http.StatusInternalServerError, "token_failed", "failed to mint review token")
		return
	}

	now := h.now()
	expiresAt := now.Add(DefaultReviewTTL)
	creatorName := strings.TrimSpace(principal.DisplayName)
	if creatorName == "" {
		creatorName = "Creator"
	}

	review := &Review{
		ID:                   uuid.NewString(),
		WorkspaceID:          principal.WorkspaceID,
		CreatorID:            principal.UserID,
		CreatorName:          truncateRunes(creatorName, MaxAuthorNameChars),
		TokenHash:            HashToken(rawToken),
		ExpectedRevisionHash: revHash,
		CurrentRevision:      req.Revision,
		Comments:             []Comment{},
		CreatedAt:            now,
		UpdatedAt:            now,
		ExpiresAt:            expiresAt,
	}

	if err := h.store.Create(r.Context(), review); err != nil {
		switch {
		case errors.Is(err, ErrForbidden):
			writeJSONError(w, http.StatusForbidden, "forbidden", "insufficient permissions to create review link")
		case errors.Is(err, ErrInvalidInput):
			writeJSONError(w, http.StatusBadRequest, "invalid_revision", err.Error())
		default:
			writeJSONError(w, http.StatusInternalServerError, "create_failed", "failed to create review link")
		}
		return
	}

	writeJSON(w, http.StatusCreated, CreateReviewResponse{
		ID:           review.ID,
		Token:        rawToken,
		ReviewPath:   "/v1/reviews/" + rawToken,
		RevisionHash: revHash,
		LockStatus:   LockStatusUnlocked,
		CreatedAt:    now,
		ExpiresAt:    expiresAt,
	})
}

// HandleRevokeReview serves authenticated DELETE /v1/reviews/{token}.
func (h *Handler) HandleRevokeReview(w http.ResponseWriter, r *http.Request) {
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
	if strings.TrimSpace(principal.WorkspaceID) == "" || strings.TrimSpace(principal.UserID) == "" {
		writeJSONError(w, http.StatusUnauthorized, "unauthorized", "invalid principal")
		return
	}
	if !isAdminOrHigher(principal.Role) {
		writeJSONError(w, http.StatusForbidden, "forbidden", "admin role or higher is required to revoke review links")
		return
	}

	token := mux.Vars(r)["token"]
	if strings.TrimSpace(token) == "" {
		writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
		return
	}

	if err := h.store.Revoke(r.Context(), HashToken(token), principal.WorkspaceID, h.now()); err != nil {
		switch {
		case errors.Is(err, ErrNotFound):
			writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
		case errors.Is(err, ErrForbidden):
			writeJSONError(w, http.StatusForbidden, "forbidden", "cannot revoke review belonging to another workspace")
		default:
			writeJSONError(w, http.StatusInternalServerError, "revoke_failed", "failed to revoke review")
		}
		return
	}

	w.Header().Set("Cache-Control", "no-store")
	w.WriteHeader(http.StatusNoContent)
}

func isReviewGone(review *Review, now time.Time) bool {
	if review.RevokedAt != nil {
		return true
	}
	if !review.ExpiresAt.IsZero() && !now.UTC().Before(review.ExpiresAt.UTC()) {
		return true
	}
	return false
}

func revisionContainsSecret(rev ScriptRevision) bool {
	if security.ContainsSecret(rev.ScriptID) || security.ContainsSecret(rev.Title) || security.ContainsSecret(rev.Body) {
		return true
	}
	for _, p := range rev.Paragraphs {
		if security.ContainsSecret(p) {
			return true
		}
	}
	for k, v := range rev.Metadata {
		if security.ContainsSecret(k) || security.ContainsSecret(v) {
			return true
		}
	}
	return false
}

// HandleGetPublicReview serves GET /v1/reviews/{token} and GET /v1/reviews/{token}?format=certificate.
func (h *Handler) HandleGetPublicReview(w http.ResponseWriter, r *http.Request) {
	setPublicReviewSecurityHeaders(w)

	token := mux.Vars(r)["token"]
	if strings.TrimSpace(token) == "" {
		writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
		return
	}

	review, err := h.store.GetByTokenHash(r.Context(), HashToken(token))
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
			return
		}
		writeJSONError(w, http.StatusInternalServerError, "lookup_failed", "failed to load review")
		return
	}
	if isReviewGone(review, h.now()) {
		writeJSONError(w, http.StatusGone, "review_gone", "review link has expired or been revoked")
		return
	}

	if strings.EqualFold(strings.TrimSpace(r.URL.Query().Get("format")), "certificate") {
		w.Header().Set("Content-Type", "text/html; charset=utf-8")
		w.Header().Set("Content-Security-Policy", "default-src 'none'; base-uri 'none'; frame-ancestors 'none'")
		w.WriteHeader(http.StatusOK)
		_, _ = io.WriteString(w, RenderSignOffCertificateHTML(review))
		return
	}

	writeJSON(w, http.StatusOK, toPublicView(review))
}

// HandlePostPublicAction serves POST /v1/reviews/{token} for comments and immutable approve_lock actions.
func (h *Handler) HandlePostPublicAction(w http.ResponseWriter, r *http.Request) {
	setPublicReviewSecurityHeaders(w)

	token := mux.Vars(r)["token"]
	if strings.TrimSpace(token) == "" {
		writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
		return
	}
	tokenHash := HashToken(token)

	r.Body = http.MaxBytesReader(w, r.Body, MaxPublicPostBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "body_too_large", "request body exceeds 64 KiB limit")
			return
		}
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read request body")
		return
	}

	var req PublicActionRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "invalid public review action payload")
		return
	}

	switch strings.TrimSpace(req.Action) {
	case "comment":
		h.handlePublicComment(w, r, tokenHash, req)
	case "approve_lock":
		h.handleApproveLock(w, r, tokenHash, req)
	default:
		writeJSONError(w, http.StatusBadRequest, "invalid_action", "action must be 'comment' or 'approve_lock'")
	}
}

func (h *Handler) handlePublicComment(w http.ResponseWriter, r *http.Request, tokenHash string, req PublicActionRequest) {
	existing, err := h.store.GetByTokenHash(r.Context(), tokenHash)
	if err != nil {
		if errors.Is(err, ErrNotFound) {
			writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
			return
		}
		writeJSONError(w, http.StatusInternalServerError, "lookup_failed", "failed to load review")
		return
	}
	if isReviewGone(existing, h.now()) {
		writeJSONError(w, http.StatusGone, "review_gone", "review link has expired or been revoked")
		return
	}
	if existing.Locked {
		writeJSONError(w, http.StatusConflict, "review_locked", "cannot comment on a cryptographically locked review")
		return
	}

	commentBody := strings.TrimSpace(req.Body)
	if commentBody == "" {
		writeJSONError(w, http.StatusBadRequest, "empty_comment", "comment body is required")
		return
	}
	if len([]rune(commentBody)) > MaxCommentChars {
		writeJSONError(w, http.StatusBadRequest, "comment_too_long", "comment exceeds maximum length")
		return
	}
	rawAuthor := req.effectiveAuthorName()
	if security.ContainsSecret(commentBody) || security.ContainsSecret(rawAuthor) || security.ContainsSecret(req.GateKey) {
		writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "comment contains prohibited credential material (INV-17)")
		return
	}

	paraIdx, err := ValidateParagraphIndex(req.effectiveParagraphIndex(), len(existing.CurrentRevision.Paragraphs))
	if err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_paragraph_index", err.Error())
		return
	}

	authorName := sanitizeAuthorName(rawAuthor)
	// Security invariant: public endpoints ALWAYS force author_role = "client" to prevent creator spoofing.
	comment := Comment{
		ID:             uuid.NewString(),
		AuthorName:     authorName,
		AuthorRole:     AuthorRoleClient,
		ParagraphIndex: paraIdx,
		GateKey:        truncateRunes(strings.TrimSpace(req.GateKey), 48),
		Body:           commentBody,
		CreatedAt:      h.now(),
	}

	updated, err := h.store.AddComment(r.Context(), tokenHash, comment)
	if err != nil {
		switch {
		case errors.Is(err, ErrNotFound):
			writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
		case errors.Is(err, ErrGone):
			writeJSONError(w, http.StatusGone, "review_gone", "review link has expired or been revoked")
		case errors.Is(err, ErrConflict):
			writeJSONError(w, http.StatusConflict, "review_locked", err.Error())
		case errors.Is(err, ErrTooManyComments):
			writeJSONError(w, http.StatusConflict, "comment_limit_reached", "review has reached the maximum of 200 comments")
		default:
			writeJSONError(w, http.StatusInternalServerError, "comment_failed", "failed to save comment")
		}
		return
	}

	writeJSON(w, http.StatusCreated, map[string]any{
		"ok":      true,
		"comment": comment,
		"review":  toPublicView(updated),
	})
}

func (h *Handler) handleApproveLock(w http.ResponseWriter, r *http.Request, tokenHash string, req PublicActionRequest) {
	rawAuthor := req.effectiveAuthorName()
	if security.ContainsSecret(rawAuthor) || security.ContainsSecret(req.ReviewerEmail) {
		writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", "approval metadata contains prohibited credential material (INV-17)")
		return
	}
	approverName := sanitizeAuthorName(rawAuthor)
	approverEmail := truncateRunes(strings.ToLower(strings.TrimSpace(req.ReviewerEmail)), 320)
	expectedHash := req.effectiveExpectedHash()

	updated, err := h.store.ApproveLock(r.Context(), tokenHash, approverName, approverEmail, expectedHash, h.now())
	if err != nil {
		switch {
		case errors.Is(err, ErrNotFound):
			writeJSONError(w, http.StatusNotFound, "not_found", "review not found")
		case errors.Is(err, ErrGone):
			writeJSONError(w, http.StatusGone, "review_gone", "review link has expired or been revoked")
		case errors.Is(err, ErrConflict):
			writeJSONError(w, http.StatusConflict, "revision_lock_conflict", err.Error())
		default:
			writeJSONError(w, http.StatusInternalServerError, "approve_failed", "failed to lock review revision")
		}
		return
	}

	writeJSON(w, http.StatusOK, toPublicView(updated))
}

// RenderSignOffCertificateHTML renders a standalone, XSS-escaped HTML Sign-Off Certificate.
func RenderSignOffCertificateHTML(review *Review) string {
	status := VerifyRevisionLock(review)
	currentHash, _ := ComputeRevisionHash(review.CurrentRevision)

	lockedAtStr := "Not yet locked"
	if review.LockedAt != nil {
		lockedAtStr = review.LockedAt.UTC().Format(time.RFC3339)
	}
	lockedByStr := "Unassigned"
	if strings.TrimSpace(review.LockedBy) != "" {
		lockedByStr = review.LockedBy
	}
	certID := review.CertificateID
	if certID == "" {
		certID = "PENDING-LOCK"
	}

	var b strings.Builder
	b.WriteString("<!DOCTYPE html>\n<html lang=\"en\">\n<head>\n")
	b.WriteString("<meta charset=\"utf-8\">\n")
	b.WriteString("<meta name=\"robots\" content=\"noindex, nofollow\">\n")
	b.WriteString("<meta name=\"referrer\" content=\"no-referrer\">\n")
	b.WriteString("<title>Dante Script Sign-Off Certificate — ")
	b.WriteString(html.EscapeString(review.CurrentRevision.Title))
	b.WriteString("</title>\n</head>\n<body>\n<main>\n")
	b.WriteString("<h1>Dante Cryptographic Script Sign-Off Certificate</h1>\n")
	b.WriteString("<dl>\n")
	writeCertField(&b, "Certificate ID", certID)
	writeCertField(&b, "Review ID", review.ID)
	writeCertField(&b, "Script Title", review.CurrentRevision.Title)
	writeCertField(&b, "Script ID", review.CurrentRevision.ScriptID)
	writeCertField(&b, "Revision Version", strconv.Itoa(review.CurrentRevision.Version))
	writeCertField(&b, "Creator", review.CreatorName)
	writeCertField(&b, "Verification Status", string(status))
	writeCertField(&b, "Expected Revision SHA-256", review.ExpectedRevisionHash)
	writeCertField(&b, "Locked Revision SHA-256", review.LockedRevisionHash)
	writeCertField(&b, "Current Revision SHA-256", currentHash)
	writeCertField(&b, "Approved By", lockedByStr)
	writeCertField(&b, "Approver Role", review.LockedByRole)
	writeCertField(&b, "Locked At (UTC)", lockedAtStr)
	b.WriteString("</dl>\n")

	b.WriteString("<section><h2>Script Snapshot</h2><pre>")
	b.WriteString(html.EscapeString(review.CurrentRevision.Body))
	b.WriteString("</pre></section>\n")

	b.WriteString("<section><h2>Client Comments</h2>\n")
	if len(review.Comments) == 0 {
		b.WriteString("<p>No comments recorded.</p>\n")
	} else {
		b.WriteString("<ul>\n")
		for _, c := range review.Comments {
			b.WriteString("<li><strong>")
			b.WriteString(html.EscapeString(c.AuthorName))
			b.WriteString(" (")
			b.WriteString(html.EscapeString(c.AuthorRole))
			b.WriteString(")</strong>")
			if c.ParagraphIndex != nil {
				b.WriteString(" [Paragraph ")
				b.WriteString(strconv.Itoa(*c.ParagraphIndex))
				b.WriteString("]")
			}
			b.WriteString(": ")
			b.WriteString(html.EscapeString(c.Body))
			b.WriteString("</li>\n")
		}
		b.WriteString("</ul>\n")
	}
	b.WriteString("</section>\n</main>\n</body>\n</html>\n")
	return b.String()
}

func writeCertField(b *strings.Builder, label, value string) {
	b.WriteString("<dt>")
	b.WriteString(html.EscapeString(label))
	b.WriteString("</dt><dd>")
	b.WriteString(html.EscapeString(value))
	b.WriteString("</dd>\n")
}

func toPublicView(review *Review) PublicReviewView {
	currentHash, _ := ComputeRevisionHash(review.CurrentRevision)
	lockStatus := VerifyRevisionLock(review)
	comments := review.Comments
	if comments == nil {
		comments = []Comment{}
	}

	workingTitle := review.CurrentRevision.Title
	var brandKitName *string
	if review.CurrentRevision.Metadata != nil {
		if wt := strings.TrimSpace(review.CurrentRevision.Metadata["workingTitle"]); wt != "" {
			workingTitle = wt
		}
		if bk := strings.TrimSpace(review.CurrentRevision.Metadata["brandKitName"]); bk != "" {
			brandKitName = &bk
		}
	}

	var lockedHash *string
	if strings.TrimSpace(review.LockedRevisionHash) != "" {
		lh := review.LockedRevisionHash
		lockedHash = &lh
	}
	var lockedAtUnix *int64
	if review.LockedAt != nil {
		ts := review.LockedAt.UTC().Unix()
		lockedAtUnix = &ts
	}
	var approvedByName *string
	if strings.TrimSpace(review.LockedBy) != "" {
		name := review.LockedBy
		approvedByName = &name
	}
	var approvedByEmail *string
	if strings.TrimSpace(review.ApprovedByEmail) != "" {
		email := review.ApprovedByEmail
		approvedByEmail = &email
	}

	return PublicReviewView{
		OK:          true,
		ID:          review.ID,
		CreatorName: review.CreatorName,
		Revision:    review.CurrentRevision,
		Review: PublicReviewDetailView{
			ScriptID:        review.CurrentRevision.ScriptID,
			ScriptTitle:     review.CurrentRevision.Title,
			ScriptText:      review.CurrentRevision.Body,
			WorkingTitle:    workingTitle,
			BrandKitName:    brandKitName,
			Gates:           []any{},
			TitleVariants:   []any{},
			ApprovedByName:  approvedByName,
			ApprovedByEmail: approvedByEmail,
			ApprovedAt:      lockedAtUnix,
		},
		RevisionLock: PublicRevisionLockView{
			Status:      lockStatus,
			LockedHash:  lockedHash,
			CurrentHash: currentHash,
			LockedAt:    lockedAtUnix,
		},
		CurrentRevisionHash:  currentHash,
		ExpectedRevisionHash: review.ExpectedRevisionHash,
		LockStatus:           lockStatus,
		Locked:               review.Locked,
		LockedRevisionHash:   review.LockedRevisionHash,
		LockedAt:             review.LockedAt,
		LockedBy:             review.LockedBy,
		LockedByRole:         review.LockedByRole,
		CertificateID:        review.CertificateID,
		Comments:             comments,
		CreatedAt:            review.CreatedAt,
		ExpiresAt:            review.ExpiresAt,
	}
}

// HashToken returns the SHA-256 hex digest of a raw capability token.
func HashToken(rawToken string) string {
	sum := sha256.Sum256([]byte(rawToken))
	return hex.EncodeToString(sum[:])
}

func generateCapabilityToken() (string, error) {
	raw := make([]byte, 32)
	if _, err := rand.Read(raw); err != nil {
		return "", err
	}
	return base64.RawURLEncoding.EncodeToString(raw), nil
}

func sanitizeAuthorName(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return "Client Reviewer"
	}
	return truncateRunes(trimmed, MaxAuthorNameChars)
}

func truncateRunes(s string, maxRunes int) string {
	runes := []rune(s)
	if len(runes) <= maxRunes {
		return s
	}
	return string(runes[:maxRunes])
}

func splitParagraphs(body string) []string {
	parts := strings.Split(strings.ReplaceAll(body, "\r\n", "\n"), "\n\n")
	out := make([]string, 0, len(parts))
	for _, p := range parts {
		if trimmed := strings.TrimSpace(p); trimmed != "" {
			out = append(out, trimmed)
		}
	}
	return out
}

func setPublicReviewSecurityHeaders(w http.ResponseWriter) {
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

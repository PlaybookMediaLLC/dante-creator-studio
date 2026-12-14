// SPDX-License-Identifier: Apache-2.0

// Package sync implements delta synchronization with monotonic workspace revision
// sequencing, deterministic last-write-wins (LWW) conflict resolution, server-side
// INV-17 secret firewalling, and Enterprise NDA local-only media enforcement.
package sync

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"io"
	"net/http"
	"sort"
	"strconv"
	"strings"
	gosync "sync"
	"time"

	"github.com/gorilla/mux"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/pkg/security"
)

const (
	// MaxBatchBytes caps POST /v1/sync request bodies at 2 MiB.
	MaxBatchBytes = 2 * 1024 * 1024
	// MaxBatchRecords caps the number of records in a single sync batch.
	MaxBatchRecords = 500
	// MaxRecordBytes caps any single record payload at 256 KiB.
	MaxRecordBytes = 256 * 1024
	// DefaultPullLimit is the default maximum number of records returned by GET /v1/sync.
	DefaultPullLimit = 500
	// MaxPullLimit is the upper bound for the GET /v1/sync limit query parameter.
	MaxPullLimit = 1000
	// MaxFutureClockSkew caps how far ahead of server time a client's UpdatedAt may be before clamping.
	MaxFutureClockSkew = 5 * time.Minute
)

var (
	// ErrUnauthorized indicates missing or invalid caller credentials.
	ErrUnauthorized = errors.New("unauthorized")
	// ErrForbidden indicates the authenticated caller lacks access to the workspace.
	ErrForbidden = errors.New("forbidden")
	// ErrSecretFirewallRejected indicates an INV-17 secret pattern was detected in a record.
	ErrSecretFirewallRejected = errors.New("secret firewall rejected record")
	// ErrNDALocalOnlyViolation indicates a media/thumbnail record was blocked by Enterprise NDA policy.
	ErrNDALocalOnlyViolation = errors.New("enterprise NDA enforces local-only media")
)

// Principal describes the authenticated caller extracted from an HTTP request.
type Principal struct {
	UserID              string
	WorkspaceID         string
	OrgID               string
	Role                string
	EnforceLocalOnlyNDA bool
}

func isCreatorOrHigher(role string) bool {
	switch strings.ToLower(strings.TrimSpace(role)) {
	case "owner", "admin", "creator":
		return true
	default:
		return false
	}
}

// PrincipalExtractor resolves the authenticated Principal for a request.
type PrincipalExtractor func(r *http.Request) (Principal, error)

// NDAPolicyChecker checks live workspace Enterprise NDA enforcement (fail-closed on error).
type NDAPolicyChecker func(ctx context.Context, workspaceID string) (bool, error)

// Record represents a versioned workspace entity participating in delta sync.
type Record struct {
	ID          string          `json:"id"`
	Kind        string          `json:"kind"`
	Payload     json.RawMessage `json:"payload"`
	UpdatedAt   time.Time       `json:"updatedAt"`
	Deleted     bool            `json:"deleted,omitempty"`
	DeviceID    string          `json:"deviceId,omitempty"`
	RevisionSeq int64           `json:"revisionSeq"`
	Checksum    string          `json:"checksum,omitempty"`
}

// PushRequest is the JSON body accepted by POST /v1/sync.
type PushRequest struct {
	Records []Record `json:"records"`
}

// PushResponse is returned by POST /v1/sync after deterministic LWW reconciliation.
type PushResponse struct {
	SavedIDs        []string `json:"savedIDs"`
	ServerWinners   []Record `json:"serverWinners"`
	NextRevisionSeq int64    `json:"nextRevisionSeq"`
}

// PullResponse is returned by GET /v1/sync?since=<revision_seq>.
type PullResponse struct {
	Records         []Record  `json:"records"`
	NextRevisionSeq int64     `json:"nextRevisionSeq"`
	HasMore         bool      `json:"hasMore"`
	ServerTime      time.Time `json:"serverTime"`
}

// SecretViolation describes an INV-17 secret firewall match without exposing the secret value.
type SecretViolation struct {
	RecordID string `json:"recordId"`
	Rule     string `json:"rule"`
}

// Store persists workspace sync records and monotonic revision sequences.
type Store interface {
	Pull(ctx context.Context, workspaceID string, since int64, limit int) (records []Record, currentSeq int64, hasMore bool, err error)
	Push(ctx context.Context, workspaceID string, incoming []Record) (PushResponse, error)
}

var ndaRestrictedKinds = map[string]struct{}{
	"media":       {},
	"thumbnail":   {},
	"thumbnails":  {},
	"video":       {},
	"audio":       {},
	"recording":   {},
	"take_media":  {},
	"media_asset": {},
	"image":       {},
	"attachment":  {},
}

var ndaRestrictedPayloadKeys = map[string]struct{}{
	"mediadata":       {},
	"thumbnaildata":   {},
	"thumbnailbase64": {},
	"thumbnailurl":    {},
	"thumbnail":       {},
	"mediaurl":        {},
	"audiodata":       {},
	"videodata":       {},
	"imagedata":       {},
	"media":           {},
}

// ScanRecordForSecrets enforces the server-side INV-17 Secret Firewall.
// It inspects record metadata, raw JSON, and recursively decoded JSON strings
// so escaped sequences (such as \u0041Iza...) cannot bypass detection.
func ScanRecordForSecrets(rec Record) (SecretViolation, bool) {
	candidates := []string{rec.ID, rec.Kind, rec.DeviceID, string(rec.Payload)}
	for _, s := range candidates {
		if rule, found := matchSecretRule(s); found {
			return SecretViolation{RecordID: rec.ID, Rule: rule}, true
		}
	}

	if len(rec.Payload) > 0 {
		var decoded any
		if err := json.Unmarshal(rec.Payload, &decoded); err == nil {
			if rule, found := scanJSONValueForSecrets(decoded); found {
				return SecretViolation{RecordID: rec.ID, Rule: rule}, true
			}
		}
	}

	return SecretViolation{}, false
}

func matchSecretRule(s string) (string, bool) {
	return security.DetectSecretRule(s)
}

func scanJSONValueForSecrets(v any) (string, bool) {
	switch val := v.(type) {
	case string:
		return matchSecretRule(val)
	case []any:
		for _, elem := range val {
			if rule, found := scanJSONValueForSecrets(elem); found {
				return rule, true
			}
		}
	case map[string]any:
		for k, elem := range val {
			if rule, found := matchSecretRule(k); found {
				return rule, true
			}
			if rule, found := scanJSONValueForSecrets(elem); found {
				return rule, true
			}
		}
	}
	return "", false
}

// IsNDARestrictedMediaRecord returns true when a record represents media or thumbnail
// content that must stay strictly local under Enterprise NDA enforcement.
func IsNDARestrictedMediaRecord(rec Record) bool {
	kind := strings.ToLower(strings.TrimSpace(rec.Kind))
	if _, restricted := ndaRestrictedKinds[kind]; restricted {
		return true
	}
	if strings.Contains(kind, "media") || strings.Contains(kind, "thumbnail") {
		return true
	}

	if len(rec.Payload) > 0 {
		var decoded any
		if err := json.Unmarshal(rec.Payload, &decoded); err == nil {
			if containsNDAMediaContent(decoded) {
				return true
			}
		}
	}

	return false
}

func containsNDAMediaContent(v any) bool {
	switch val := v.(type) {
	case string:
		lower := strings.ToLower(strings.TrimSpace(val))
		return strings.HasPrefix(lower, "data:image/") ||
			strings.HasPrefix(lower, "data:video/") ||
			strings.HasPrefix(lower, "data:audio/")
	case []any:
		for _, elem := range val {
			if containsNDAMediaContent(elem) {
				return true
			}
		}
	case map[string]any:
		for k, elem := range val {
			normKey := strings.ToLower(strings.ReplaceAll(strings.ReplaceAll(k, "_", ""), "-", ""))
			if _, restricted := ndaRestrictedPayloadKeys[normKey]; restricted {
				if isNonEmptyJSONValue(elem) {
					return true
				}
			}
			if containsNDAMediaContent(elem) {
				return true
			}
		}
	}
	return false
}

func isNonEmptyJSONValue(v any) bool {
	switch val := v.(type) {
	case nil:
		return false
	case string:
		return strings.TrimSpace(val) != ""
	case []any:
		return len(val) > 0
	case map[string]any:
		return len(val) > 0
	case bool:
		return val
	default:
		return true
	}
}

// ComputePayloadChecksum computes a deterministic SHA-256 hex digest for a JSON payload.
func ComputePayloadChecksum(payload json.RawMessage) string {
	var buf bytes.Buffer
	if err := json.Compact(&buf, payload); err == nil {
		sum := sha256.Sum256(buf.Bytes())
		return hex.EncodeToString(sum[:])
	}
	sum := sha256.Sum256(payload)
	return hex.EncodeToString(sum[:])
}

// incomingWinsLWW implements deterministic Last-Write-Wins conflict resolution.
// Ties on identical UpdatedAt timestamps are broken deterministically by:
// 1. Deleted tombstone precedence (deleted=true wins over deleted=false).
// 2. Lexicographically greater SHA-256 payload checksum.
// 3. Lexicographically greater DeviceID.
// When records are identical across all fields, the existing server copy is retained.
func incomingWinsLWW(existing, incoming Record) bool {
	if incoming.UpdatedAt.After(existing.UpdatedAt) {
		return true
	}
	if incoming.UpdatedAt.Before(existing.UpdatedAt) {
		return false
	}
	if incoming.Deleted != existing.Deleted {
		return incoming.Deleted
	}
	if incoming.Checksum != existing.Checksum {
		return incoming.Checksum > existing.Checksum
	}
	return incoming.DeviceID > existing.DeviceID
}

// MemoryStore is a concurrency-safe in-memory Store with per-workspace monotonic revision sequences.
type MemoryStore struct {
	mu         gosync.RWMutex
	workspaces map[string]*workspaceState
}

type recordKey struct {
	kind string
	id   string
}

type workspaceState struct {
	revisionSeq int64
	records     map[recordKey]Record
}

// NewMemoryStore creates an initialized MemoryStore.
func NewMemoryStore() *MemoryStore {
	return &MemoryStore{
		workspaces: make(map[string]*workspaceState),
	}
}

func (s *MemoryStore) workspaceLocked(workspaceID string) *workspaceState {
	ws, ok := s.workspaces[workspaceID]
	if !ok {
		ws = &workspaceState{
			records: make(map[recordKey]Record),
		}
		s.workspaces[workspaceID] = ws
	}
	return ws
}

// Pull returns all records for a workspace with RevisionSeq > since, ordered by RevisionSeq ASC, Kind ASC, ID ASC.
func (s *MemoryStore) Pull(_ context.Context, workspaceID string, since int64, limit int) ([]Record, int64, bool, error) {
	if limit <= 0 {
		limit = DefaultPullLimit
	}
	if limit > MaxPullLimit {
		limit = MaxPullLimit
	}

	s.mu.RLock()
	defer s.mu.RUnlock()

	ws, ok := s.workspaces[workspaceID]
	if !ok {
		return []Record{}, 0, false, nil
	}

	matched := make([]Record, 0, len(ws.records))
	for _, rec := range ws.records {
		if rec.RevisionSeq > since {
			matched = append(matched, cloneRecord(rec))
		}
	}

	sort.Slice(matched, func(i, j int) bool {
		if matched[i].RevisionSeq != matched[j].RevisionSeq {
			return matched[i].RevisionSeq < matched[j].RevisionSeq
		}
		if matched[i].Kind != matched[j].Kind {
			return matched[i].Kind < matched[j].Kind
		}
		return matched[i].ID < matched[j].ID
	})

	hasMore := false
	nextSeq := ws.revisionSeq
	if len(matched) > limit {
		hasMore = true
		matched = matched[:limit]
		nextSeq = matched[len(matched)-1].RevisionSeq
	}

	return matched, nextSeq, hasMore, nil
}

// Push applies deterministic LWW merge for incoming records keyed by (kind, id)
// and advances the workspace revision sequence.
func (s *MemoryStore) Push(_ context.Context, workspaceID string, incoming []Record) (PushResponse, error) {
	s.mu.Lock()
	defer s.mu.Unlock()

	ws := s.workspaceLocked(workspaceID)
	savedIDs := make([]string, 0, len(incoming))
	serverWinners := make([]Record, 0)

	for _, rec := range incoming {
		candidate := cloneRecord(rec)
		candidate.UpdatedAt = candidate.UpdatedAt.UTC()
		candidate.Checksum = ComputePayloadChecksum(candidate.Payload)

		rk := recordKey{kind: candidate.Kind, id: candidate.ID}
		existing, exists := ws.records[rk]
		if !exists || incomingWinsLWW(existing, candidate) {
			ws.revisionSeq++
			candidate.RevisionSeq = ws.revisionSeq
			ws.records[rk] = candidate
			savedIDs = append(savedIDs, candidate.ID)
			continue
		}

		serverWinners = append(serverWinners, cloneRecord(existing))
	}

	return PushResponse{
		SavedIDs:        savedIDs,
		ServerWinners:   serverWinners,
		NextRevisionSeq: ws.revisionSeq,
	}, nil
}

func cloneRecord(r Record) Record {
	cp := r
	if r.Payload != nil {
		cp.Payload = append(json.RawMessage(nil), r.Payload...)
	}
	return cp
}

// Handler serves GET /v1/sync and POST /v1/sync endpoints.
type Handler struct {
	store     Store
	principal PrincipalExtractor
	ndaCheck  NDAPolicyChecker
	now       func() time.Time
}

// NewHandler constructs a delta sync HTTP handler with the given store and principal extractor.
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

// SetNDAPolicyChecker installs a live fail-closed Enterprise NDA policy checker evaluated on POST /v1/sync.
func (h *Handler) SetNDAPolicyChecker(fn NDAPolicyChecker) {
	h.ndaCheck = fn
}

// RegisterRoutes attaches the delta sync endpoints onto a gorilla/mux router.
func (h *Handler) RegisterRoutes(r *mux.Router) {
	r.HandleFunc("/v1/sync", h.HandlePull).Methods(http.MethodGet)
	r.HandleFunc("/v1/sync", h.HandlePush).Methods(http.MethodPost)
}

// HandlePull serves GET /v1/sync?since=<revision_seq>.
func (h *Handler) HandlePull(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	since := int64(0)
	if rawSince := strings.TrimSpace(r.URL.Query().Get("since")); rawSince != "" {
		parsed, err := strconv.ParseInt(rawSince, 10, 64)
		if err != nil || parsed < 0 {
			writeJSONError(w, http.StatusBadRequest, "invalid_since", "since must be a non-negative integer")
			return
		}
		since = parsed
	}

	limit := DefaultPullLimit
	if rawLimit := strings.TrimSpace(r.URL.Query().Get("limit")); rawLimit != "" {
		parsed, err := strconv.Atoi(rawLimit)
		if err != nil || parsed <= 0 || parsed > MaxPullLimit {
			writeJSONError(w, http.StatusBadRequest, "invalid_limit", fmt.Sprintf("limit must be between 1 and %d", MaxPullLimit))
			return
		}
		limit = parsed
	}

	records, nextSeq, hasMore, err := h.store.Pull(r.Context(), principal.WorkspaceID, since, limit)
	if err != nil {
		if errors.Is(err, ErrForbidden) {
			writeJSONError(w, http.StatusForbidden, "forbidden", "access denied")
			return
		}
		writeJSONError(w, http.StatusInternalServerError, "sync_pull_failed", "failed to load delta sync records")
		return
	}

	writeJSON(w, http.StatusOK, PullResponse{
		Records:         records,
		NextRevisionSeq: nextSeq,
		HasMore:         hasMore,
		ServerTime:      h.now(),
	})
}

// HandlePush serves POST /v1/sync with batch limits, INV-17 secret firewall, Enterprise NDA checks, and LWW merge.
func (h *Handler) HandlePush(w http.ResponseWriter, r *http.Request) {
	principal, ok := h.authenticate(w, r)
	if !ok {
		return
	}

	r.Body = http.MaxBytesReader(w, r.Body, MaxBatchBytes)
	body, err := io.ReadAll(r.Body)
	if err != nil {
		var maxErr *http.MaxBytesError
		if errors.As(err, &maxErr) {
			writeJSONError(w, http.StatusRequestEntityTooLarge, "batch_too_large", "sync batch exceeds 2 MiB limit")
			return
		}
		writeJSONError(w, http.StatusBadRequest, "invalid_body", "failed to read request body")
		return
	}

	var req PushRequest
	dec := json.NewDecoder(bytes.NewReader(body))
	dec.DisallowUnknownFields()
	if err := dec.Decode(&req); err != nil {
		writeJSONError(w, http.StatusBadRequest, "invalid_json", "request body must be valid sync JSON")
		return
	}

	if len(req.Records) > MaxBatchRecords {
		writeJSONError(w, http.StatusBadRequest, "too_many_records", fmt.Sprintf("batch exceeds maximum of %d records", MaxBatchRecords))
		return
	}

	enforceNDA := principal.EnforceLocalOnlyNDA
	if h.ndaCheck != nil {
		liveNDA, err := h.ndaCheck(r.Context(), principal.WorkspaceID)
		if err != nil {
			writeJSONError(w, http.StatusServiceUnavailable, "nda_policy_unavailable", "unable to verify Enterprise NDA policy")
			return
		}
		if liveNDA {
			enforceNDA = true
		}
	}

	maxAllowedUpdatedAt := h.now().UTC().Add(MaxFutureClockSkew)

	// Validate all records atomically before persisting any record so blocked batches never partially write.
	for i := range req.Records {
		rec := req.Records[i]
		if strings.TrimSpace(rec.ID) == "" {
			writeJSONError(w, http.StatusBadRequest, "invalid_record", fmt.Sprintf("record at index %d is missing id", i))
			return
		}
		if len(rec.ID) > 128 {
			writeJSONError(w, http.StatusBadRequest, "invalid_record", "record id exceeds 128 bytes")
			return
		}
		if strings.TrimSpace(rec.Kind) == "" {
			writeJSONError(w, http.StatusBadRequest, "invalid_record", fmt.Sprintf("record %q is missing kind", rec.ID))
			return
		}
		if rec.UpdatedAt.IsZero() {
			writeJSONError(w, http.StatusBadRequest, "invalid_record", fmt.Sprintf("record %q is missing updatedAt", rec.ID))
			return
		}
		// Clamp far-future client clocks to prevent permanent LWW poisoning.
		if rec.UpdatedAt.UTC().After(maxAllowedUpdatedAt) {
			req.Records[i].UpdatedAt = maxAllowedUpdatedAt
		}
		if len(rec.Payload) == 0 || !json.Valid(rec.Payload) {
			writeJSONError(w, http.StatusBadRequest, "invalid_record", fmt.Sprintf("record %q has invalid JSON payload", rec.ID))
			return
		}
		if len(rec.Payload) > MaxRecordBytes {
			writeJSONError(w, http.StatusBadRequest, "record_too_large", fmt.Sprintf("record %q exceeds 256 KiB payload limit", rec.ID))
			return
		}

		// RBAC: deleting sync records requires creator role or higher.
		if rec.Deleted && !isCreatorOrHigher(principal.Role) {
			writeJSONError(w, http.StatusForbidden, "forbidden", "creator role or higher is required to delete sync records")
			return
		}

		// INV-17 Server-Side Secret Firewall: reject BEFORE persisting.
		if violation, found := ScanRecordForSecrets(rec); found {
			writeJSON(w, http.StatusBadRequest, map[string]any{
				"error":     "secret_firewall_rejected",
				"message":   "record contains prohibited credential material (INV-17)",
				"violation": violation,
			})
			return
		}

		// Enterprise NDA local-only media enforcement: reject BEFORE persisting.
		if enforceNDA && IsNDARestrictedMediaRecord(rec) {
			writeJSONError(w, http.StatusForbidden, "nda_local_only_violation", fmt.Sprintf("record %q blocked by Enterprise NDA local-only media policy", rec.ID))
			return
		}
	}

	resp, err := h.store.Push(r.Context(), principal.WorkspaceID, req.Records)
	if err != nil {
		switch {
		case errors.Is(err, ErrForbidden), errors.Is(err, ErrNDALocalOnlyViolation):
			writeJSONError(w, http.StatusForbidden, "forbidden", err.Error())
		case errors.Is(err, ErrSecretFirewallRejected):
			writeJSONError(w, http.StatusBadRequest, "secret_firewall_rejected", err.Error())
		default:
			writeJSONError(w, http.StatusInternalServerError, "sync_push_failed", "failed to persist sync batch")
		}
		return
	}

	writeJSON(w, http.StatusOK, resp)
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

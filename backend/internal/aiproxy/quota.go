// SPDX-License-Identifier: Apache-2.0

package aiproxy

import (
	"context"
	"crypto/sha256"
	"database/sql"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"regexp"
	"strings"
	"sync"
	"time"

	"github.com/jackc/pgx/v5/pgconn"
)

// ErrReservationNotSettled is returned by PostgresQuotaStore.SettleReservation when
// the UPDATE affects 0 rows (e.g. already settled, reaped, or timestamp mismatch).
var ErrReservationNotSettled = errors.New("ai quota reservation not settled (0 rows affected)")

// QuotaKind distinguishes text generation vs image generation quotas.
type QuotaKind string

const (
	// KindGenerate tracks text generation units.
	KindGenerate QuotaKind = "generate"
	// KindImage tracks image generation units.
	KindImage QuotaKind = "image"
)

// UsageState tracks the lifecycle state of a single ledger reservation.
type UsageState string

const (
	// StatePending marks an in-flight upstream call holding 1 reserved unit.
	StatePending UsageState = "pending"
	// StateCommitted marks a usable 2xx response charged 1 unit.
	StateCommitted UsageState = "committed"
	// StateReleased marks a failed, blocked, or timed-out call charged 0 units.
	StateReleased UsageState = "released"
)

// PlanTier enumerates workspace tiers for quota limits and Studio model gating.
type PlanTier string

const (
	// TierFree is the baseline free plan.
	TierFree PlanTier = "free"
	// TierLocalPro is the local-only pro plan.
	TierLocalPro PlanTier = "local_pro"
	// TierCreatorPro is the canonical Creator Pro plan.
	TierCreatorPro PlanTier = "creator_pro"
	// TierPro is a legacy alias for Creator Pro.
	TierPro PlanTier = "pro"
	// TierStudio is the Studio plan (unlocks Studio-only models).
	TierStudio PlanTier = "studio"
	// TierEnterprise is the Enterprise NDA plan (unlocks Studio-only models).
	TierEnterprise PlanTier = "enterprise"
)

// DefaultStalePendingTTL is the maximum age of a pending reservation before the reaper releases it.
const DefaultStalePendingTTL = 5 * time.Minute

// ReservationStatus classifies the atomic outcome of ReserveUnit.
type ReservationStatus string

const (
	// ReservationReserved indicates 1 unit was atomically reserved in state=pending.
	ReservationReserved ReservationStatus = "reserved"
	// ReservationQuotaExceeded indicates the org reached its monthly unit cap.
	ReservationQuotaExceeded ReservationStatus = "quota_exceeded"
	// ReservationDuplicateConflict indicates the scoped idempotency key is already pending or committed.
	ReservationDuplicateConflict ReservationStatus = "duplicate_conflict"
)

// UsageLedgerEntry represents a single row in ai_usage_ledger scoped to (OrgID, Kind, IdempotencyKey).
type UsageLedgerEntry struct {
	OrgID          string
	Kind           QuotaKind
	IdempotencyKey string
	UserID         string
	ModelID        string
	RequestHash    string
	State          UsageState
	UnitsCharged   int
	HTTPStatus     int
	BillingPeriod  string
	CreatedAt      time.Time
}

// ReservationOutcome returns the atomic result of ReserveUnit.
type ReservationOutcome struct {
	Status         ReservationStatus
	UsedUnits      int
	LimitUnits     int
	RemainingUnits int
	ReservedAt     time.Time
	ExistingEntry  *UsageLedgerEntry
}

// SettleOutcome carries the final Anti-"AI Casino" settlement for a pending reservation.
type SettleOutcome struct {
	State             UsageState
	UnitsCharged      int
	HTTPStatus        int
	ExpectedCreatedAt time.Time
}

// QuotaStore defines the ACID storage contract for the AI usage ledger.
type QuotaStore interface {
	GetScopedEntry(ctx context.Context, orgID string, kind QuotaKind, idempotencyKey string) (*UsageLedgerEntry, error)
	SumActiveUnits(ctx context.Context, orgID, billingPeriod string, kind QuotaKind) (int, error)
	ReserveUnit(ctx context.Context, entry UsageLedgerEntry, limitUnits int) (ReservationOutcome, error)
	SettleReservation(ctx context.Context, orgID string, kind QuotaKind, idempotencyKey string, outcome SettleOutcome) error
	ReapStalePending(ctx context.Context, olderThan time.Time) (int64, error)
}

// NormalizePlanTier canonicalizes tier aliases (e.g. "pro" -> "creator_pro").
func NormalizePlanTier(tier PlanTier) PlanTier {
	switch strings.ToLower(strings.TrimSpace(string(tier))) {
	case "creator_pro", "pro":
		return TierCreatorPro
	case "studio":
		return TierStudio
	case "enterprise":
		return TierEnterprise
	case "local_pro":
		return TierLocalPro
	case "free":
		return TierFree
	default:
		return TierFree
	}
}

// TierMonthlyLimit returns the monthly hosted AI unit limit for tier and kind.
func TierMonthlyLimit(tier PlanTier, kind QuotaKind) int {
	switch NormalizePlanTier(tier) {
	case TierCreatorPro:
		if kind == KindImage {
			return 40
		}
		return 300
	case TierStudio:
		if kind == KindImage {
			return 150
		}
		return 1200
	case TierEnterprise:
		if kind == KindImage {
			return 1000
		}
		return 10000
	default:
		if kind == KindImage {
			return 3
		}
		return 25
	}
}

// CurrentBillingPeriod returns the UTC YYYY-MM billing period for now.
func CurrentBillingPeriod(now time.Time) string {
	return now.UTC().Format("2006-01")
}

var idempotencyKeyPattern = regexp.MustCompile(`^[A-Za-z0-9._:-]+$`)

// SanitizeIdempotencyKey validates an X-Idempotency-Key header (8-128 safe ASCII chars).
func SanitizeIdempotencyKey(raw string) (string, bool) {
	trimmed := strings.TrimSpace(raw)
	if len(trimmed) < 8 || len(trimmed) > 128 {
		return "", false
	}
	if !idempotencyKeyPattern.MatchString(trimmed) {
		return "", false
	}
	return trimmed, true
}

// HashRequestPayload returns the hex SHA-256 digest of model + "\n" + canonicalBody.
func HashRequestPayload(model string, canonicalBody []byte) string {
	h := sha256.New()
	_, _ = h.Write([]byte(model))
	_, _ = h.Write([]byte("\n"))
	_, _ = h.Write(canonicalBody)
	return hex.EncodeToString(h.Sum(nil))
}

type geminiPartProbe struct {
	Text       string `json:"text"`
	InlineData *struct {
		Data string `json:"data"`
	} `json:"inlineData"`
	FunctionCall json.RawMessage `json:"functionCall"`
}

type geminiCandidateProbe struct {
	PromptFeedback *struct {
		BlockReason string `json:"blockReason"`
	} `json:"promptFeedback"`
	Candidates []struct {
		FinishReason string `json:"finishReason"`
		Content      *struct {
			Parts []geminiPartProbe `json:"parts"`
		} `json:"content"`
	} `json:"candidates"`
}

// HasUsableGeminiCandidate returns true only when a 2xx Gemini response contains at least one
// non-blocked candidate with at least one usable content part (non-empty trimmed text,
// non-empty inlineData.data, or non-empty functionCall).
func HasUsableGeminiCandidate(rawBytes []byte) bool {
	var probe geminiCandidateProbe
	if err := json.Unmarshal(rawBytes, &probe); err != nil {
		return false
	}
	if probe.PromptFeedback != nil && strings.TrimSpace(probe.PromptFeedback.BlockReason) != "" {
		return false
	}
	if len(probe.Candidates) == 0 {
		return false
	}
	for _, c := range probe.Candidates {
		switch strings.ToUpper(strings.TrimSpace(c.FinishReason)) {
		case "SAFETY", "RECITATION", "PROHIBITED_CONTENT", "BLOCKLIST", "SPII", "IMAGE_SAFETY", "IMAGE_PROHIBITED_CONTENT":
			continue
		}
		if c.Content == nil {
			continue
		}
		for _, part := range c.Content.Parts {
			if strings.TrimSpace(part.Text) != "" {
				return true
			}
			if part.InlineData != nil && strings.TrimSpace(part.InlineData.Data) != "" {
				return true
			}
			if isNonEmptyFunctionCall(part.FunctionCall) {
				return true
			}
		}
	}
	return false
}

func isNonEmptyFunctionCall(raw json.RawMessage) bool {
	trimmed := strings.TrimSpace(string(raw))
	if trimmed == "" || trimmed == "null" || trimmed == "{}" {
		return false
	}
	var obj map[string]any
	if err := json.Unmarshal(raw, &obj); err != nil {
		return false
	}
	return len(obj) > 0
}

// RunStalePendingReaper runs the stale pending reservation reaper loop synchronously
// until ctx is canceled. Callers managing graceful shutdown with a sync.WaitGroup
// should invoke RunStalePendingReaper inside a tracked goroutine.
func RunStalePendingReaper(ctx context.Context, store QuotaStore, interval, staleAfter time.Duration, onError func(error)) {
	if store == nil {
		return
	}
	if interval <= 0 {
		interval = time.Minute
	}
	if staleAfter <= 0 {
		staleAfter = DefaultStalePendingTTL
	}
	ticker := time.NewTicker(interval)
	defer ticker.Stop()
	for {
		select {
		case <-ctx.Done():
			return
		case now := <-ticker.C:
			if _, err := store.ReapStalePending(ctx, now.UTC().Add(-staleAfter)); err != nil && onError != nil {
				onError(err)
			}
		}
	}
}

// StartStalePendingReaper periodically releases pending reservations older than staleAfter
// in a background goroutine until ctx is canceled.
func StartStalePendingReaper(ctx context.Context, store QuotaStore, interval, staleAfter time.Duration, onError func(error)) {
	if store == nil {
		return
	}
	go RunStalePendingReaper(ctx, store, interval, staleAfter, onError)
}

// MemoryQuotaStore is a mutex-serialized ACID in-memory QuotaStore.
type MemoryQuotaStore struct {
	mu      sync.Mutex
	entries map[string]UsageLedgerEntry
}

// NewMemoryQuotaStore initializes an empty MemoryQuotaStore.
func NewMemoryQuotaStore() *MemoryQuotaStore {
	return &MemoryQuotaStore{
		entries: make(map[string]UsageLedgerEntry),
	}
}

func compositeLedgerKey(orgID string, kind QuotaKind, idempotencyKey string) string {
	return orgID + "::" + string(kind) + "::" + idempotencyKey
}

// GetScopedEntry returns the ledger entry for (orgID, kind, idempotencyKey) or nil.
func (m *MemoryQuotaStore) GetScopedEntry(_ context.Context, orgID string, kind QuotaKind, idempotencyKey string) (*UsageLedgerEntry, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	entry, ok := m.entries[compositeLedgerKey(orgID, kind, idempotencyKey)]
	if !ok {
		return nil, nil
	}
	cp := entry
	return &cp, nil
}

// SumActiveUnits returns the sum of units_charged for pending and committed entries in billingPeriod.
func (m *MemoryQuotaStore) SumActiveUnits(_ context.Context, orgID, billingPeriod string, kind QuotaKind) (int, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	return m.sumActiveLocked(orgID, billingPeriod, kind), nil
}

func (m *MemoryQuotaStore) sumActiveLocked(orgID, billingPeriod string, kind QuotaKind) int {
	total := 0
	for _, e := range m.entries {
		if e.OrgID == orgID && e.BillingPeriod == billingPeriod && e.Kind == kind &&
			(e.State == StatePending || e.State == StateCommitted) {
			total += e.UnitsCharged
		}
	}
	return total
}

// ReserveUnit atomically validates idempotency and monthly cap and inserts a pending 1-unit reservation.
func (m *MemoryQuotaStore) ReserveUnit(_ context.Context, entry UsageLedgerEntry, limitUnits int) (ReservationOutcome, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	key := compositeLedgerKey(entry.OrgID, entry.Kind, entry.IdempotencyKey)
	if existing, ok := m.entries[key]; ok {
		if existing.State != StateReleased {
			cp := existing
			return ReservationOutcome{
				Status:        ReservationDuplicateConflict,
				LimitUnits:    limitUnits,
				ExistingEntry: &cp,
			}, nil
		}
		delete(m.entries, key)
	}

	usedBefore := m.sumActiveLocked(entry.OrgID, entry.BillingPeriod, entry.Kind)
	if usedBefore >= limitUnits {
		return ReservationOutcome{
			Status:         ReservationQuotaExceeded,
			UsedUnits:      usedBefore,
			LimitUnits:     limitUnits,
			RemainingUnits: 0,
		}, nil
	}

	if entry.CreatedAt.IsZero() {
		entry.CreatedAt = time.Now().UTC()
	} else {
		entry.CreatedAt = entry.CreatedAt.UTC()
	}
	entry.State = StatePending
	entry.UnitsCharged = 1
	entry.HTTPStatus = 0
	m.entries[key] = entry

	usedAfter := usedBefore + 1
	return ReservationOutcome{
		Status:         ReservationReserved,
		UsedUnits:      usedAfter,
		LimitUnits:     limitUnits,
		RemainingUnits: max(0, limitUnits-usedAfter),
		ReservedAt:     entry.CreatedAt,
	}, nil
}

// SettleReservation transitions a pending reservation to committed (1) or released (0).
// If outcome.ExpectedCreatedAt is non-zero, only the matching reservation attempt is settled.
func (m *MemoryQuotaStore) SettleReservation(_ context.Context, orgID string, kind QuotaKind, idempotencyKey string, outcome SettleOutcome) error {
	m.mu.Lock()
	defer m.mu.Unlock()

	key := compositeLedgerKey(orgID, kind, idempotencyKey)
	existing, ok := m.entries[key]
	if !ok || existing.State != StatePending {
		return nil
	}
	if !outcome.ExpectedCreatedAt.IsZero() && !existing.CreatedAt.Equal(outcome.ExpectedCreatedAt.UTC()) {
		return nil
	}
	existing.State = outcome.State
	existing.UnitsCharged = outcome.UnitsCharged
	existing.HTTPStatus = outcome.HTTPStatus
	m.entries[key] = existing
	return nil
}

// ReapStalePending releases pending reservations created before olderThan back to 0 units charged.
func (m *MemoryQuotaStore) ReapStalePending(_ context.Context, olderThan time.Time) (int64, error) {
	m.mu.Lock()
	defer m.mu.Unlock()

	cutoff := olderThan.UTC()
	var reaped int64
	for k, e := range m.entries {
		if e.State == StatePending && e.CreatedAt.Before(cutoff) {
			e.State = StateReleased
			e.UnitsCharged = 0
			e.HTTPStatus = 504
			m.entries[k] = e
			reaped++
		}
	}
	return reaped, nil
}

// SQLRow abstracts a single scanned PostgreSQL row (satisfied by *sql.Row and pgx.Row).
type SQLRow interface {
	Scan(dest ...any) error
}

// SQLTx abstracts a PostgreSQL ACID transaction (satisfied by *sql.Tx via StdSQLDBAdapter or pgx adapters).
type SQLTx interface {
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
	QueryRowContext(ctx context.Context, query string, args ...any) SQLRow
	Commit() error
	Rollback() error
}

// SQLDB abstracts a PostgreSQL connection pool (satisfied by *sql.DB via NewStdSQLDBAdapter or pgx adapters).
type SQLDB interface {
	BeginTx(ctx context.Context, opts *sql.TxOptions) (SQLTx, error)
	ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error)
	QueryRowContext(ctx context.Context, query string, args ...any) SQLRow
}

// StdSQLDBAdapter adapts a standard *sql.DB (such as pgx/v5/stdlib) to SQLDB.
type StdSQLDBAdapter struct {
	DB *sql.DB
}

type stdSQLTxAdapter struct {
	tx *sql.Tx
}

func (a stdSQLTxAdapter) ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error) {
	return a.tx.ExecContext(ctx, query, args...)
}

func (a stdSQLTxAdapter) QueryRowContext(ctx context.Context, query string, args ...any) SQLRow {
	return a.tx.QueryRowContext(ctx, query, args...)
}

func (a stdSQLTxAdapter) Commit() error   { return a.tx.Commit() }
func (a stdSQLTxAdapter) Rollback() error { return a.tx.Rollback() }

// BeginTx starts a new database transaction on the underlying *sql.DB.
func (a StdSQLDBAdapter) BeginTx(ctx context.Context, opts *sql.TxOptions) (SQLTx, error) {
	tx, err := a.DB.BeginTx(ctx, opts)
	if err != nil {
		return nil, err
	}
	return stdSQLTxAdapter{tx: tx}, nil
}

// ExecContext executes a statement against the underlying *sql.DB.
func (a StdSQLDBAdapter) ExecContext(ctx context.Context, query string, args ...any) (sql.Result, error) {
	return a.DB.ExecContext(ctx, query, args...)
}

// QueryRowContext queries a single row against the underlying *sql.DB.
func (a StdSQLDBAdapter) QueryRowContext(ctx context.Context, query string, args ...any) SQLRow {
	return a.DB.QueryRowContext(ctx, query, args...)
}

// PostgresQuotaStore enforces ACID quota reservations in PostgreSQL using pg_advisory_xact_lock.
type PostgresQuotaStore struct {
	db SQLDB
}

// NewPostgresQuotaStore constructs a PostgresQuotaStore backed by db.
func NewPostgresQuotaStore(db SQLDB) *PostgresQuotaStore {
	return &PostgresQuotaStore{db: db}
}

// NewPostgresQuotaStoreFromStdDB constructs a PostgresQuotaStore from a standard *sql.DB (e.g. pgx/v5/stdlib).
func NewPostgresQuotaStoreFromStdDB(db *sql.DB) *PostgresQuotaStore {
	return NewPostgresQuotaStore(StdSQLDBAdapter{DB: db})
}

const (
	sqlAdvisoryLockQuota = `SELECT pg_advisory_xact_lock(hashtext($1))`
	sqlGetScopedEntry    = `SELECT org_id, kind, idempotency_key, user_id, model_id, request_hash, state,
	                               units_charged, http_status, billing_period, created_at
	                        FROM ai_usage_ledger
	                        WHERE org_id = $1 AND kind = $2 AND idempotency_key = $3`
	sqlDeleteReleasedStub = `DELETE FROM ai_usage_ledger
	                         WHERE org_id = $1 AND kind = $2 AND idempotency_key = $3 AND state = 'released'`
	sqlSumActiveUnits = `SELECT COALESCE(SUM(units_charged), 0)
	                     FROM ai_usage_ledger
	                     WHERE org_id = $1 AND billing_period = $2 AND kind = $3 AND state IN ('pending', 'committed')`
	sqlInsertPendingUnit = `INSERT INTO ai_usage_ledger
	                        (org_id, kind, idempotency_key, user_id, model_id, request_hash, state, units_charged, http_status, billing_period, created_at)
	                        VALUES ($1, $2, $3, $4, $5, $6, 'pending', 1, 0, $7, $8)`
	sqlSettleReservation = `UPDATE ai_usage_ledger
	                        SET state = $1, units_charged = $2, http_status = $3, updated_at = now()
	                        WHERE org_id = $4 AND kind = $5 AND idempotency_key = $6 AND state = 'pending'`
	sqlSettleReservationAt = `UPDATE ai_usage_ledger
	                          SET state = $1, units_charged = $2, http_status = $3, updated_at = now()
	                          WHERE org_id = $4 AND kind = $5 AND idempotency_key = $6 AND state = 'pending' AND created_at = $7`
	sqlReapStalePending = `UPDATE ai_usage_ledger
	                       SET state = 'released', units_charged = 0, http_status = 504, updated_at = now()
	                       WHERE state = 'pending' AND created_at < $1`
)

// GetScopedEntry fetches a single ledger row scoped to (orgID, kind, idempotencyKey).
func (p *PostgresQuotaStore) GetScopedEntry(ctx context.Context, orgID string, kind QuotaKind, idempotencyKey string) (*UsageLedgerEntry, error) {
	var e UsageLedgerEntry
	var kindStr, stateStr string
	var userID sql.NullString
	err := p.db.QueryRowContext(ctx, sqlGetScopedEntry, orgID, string(kind), idempotencyKey).Scan(
		&e.OrgID,
		&kindStr,
		&e.IdempotencyKey,
		&userID,
		&e.ModelID,
		&e.RequestHash,
		&stateStr,
		&e.UnitsCharged,
		&e.HTTPStatus,
		&e.BillingPeriod,
		&e.CreatedAt,
	)
	if errors.Is(err, sql.ErrNoRows) {
		return nil, nil
	}
	if err != nil {
		return nil, fmt.Errorf("get scoped ai_usage_ledger entry: %w", err)
	}
	if userID.Valid {
		e.UserID = userID.String
	}
	e.Kind = QuotaKind(kindStr)
	e.State = UsageState(stateStr)
	return &e, nil
}

// SumActiveUnits sums pending and committed units for an org, billing period, and kind.
func (p *PostgresQuotaStore) SumActiveUnits(ctx context.Context, orgID, billingPeriod string, kind QuotaKind) (int, error) {
	var total int
	if err := p.db.QueryRowContext(ctx, sqlSumActiveUnits, orgID, billingPeriod, string(kind)).Scan(&total); err != nil {
		return 0, fmt.Errorf("sum active ai_usage_ledger units: %w", err)
	}
	return total, nil
}

// ReserveUnit executes an ACID PostgreSQL transaction guarded by pg_advisory_xact_lock so concurrent bursts
// can never overshoot limitUnits or bypass duplicate idempotency checks.
func (p *PostgresQuotaStore) ReserveUnit(ctx context.Context, entry UsageLedgerEntry, limitUnits int) (ReservationOutcome, error) {
	tx, err := p.db.BeginTx(ctx, &sql.TxOptions{Isolation: sql.LevelReadCommitted})
	if err != nil {
		return ReservationOutcome{}, fmt.Errorf("begin quota reservation tx: %w", err)
	}
	defer func() {
		_ = tx.Rollback()
	}()

	// Lock per (org_id, kind) without billing_period so concurrent requests straddling
	// a UTC month boundary with the same idempotency key serialize cleanly.
	lockKey := entry.OrgID + ":" + string(entry.Kind)
	if _, err := tx.ExecContext(ctx, sqlAdvisoryLockQuota, lockKey); err != nil {
		return ReservationOutcome{}, fmt.Errorf("acquire quota advisory lock: %w", err)
	}

	var existing UsageLedgerEntry
	var kindStr, stateStr string
	var userID sql.NullString
	err = tx.QueryRowContext(ctx, sqlGetScopedEntry, entry.OrgID, string(entry.Kind), entry.IdempotencyKey).Scan(
		&existing.OrgID,
		&kindStr,
		&existing.IdempotencyKey,
		&userID,
		&existing.ModelID,
		&existing.RequestHash,
		&stateStr,
		&existing.UnitsCharged,
		&existing.HTTPStatus,
		&existing.BillingPeriod,
		&existing.CreatedAt,
	)
	if err != nil && !errors.Is(err, sql.ErrNoRows) {
		return ReservationOutcome{}, fmt.Errorf("check existing idempotency key: %w", err)
	}
	if err == nil {
		if userID.Valid {
			existing.UserID = userID.String
		}
		existing.Kind = QuotaKind(kindStr)
		existing.State = UsageState(stateStr)
		if existing.State != StateReleased {
			return ReservationOutcome{
				Status:        ReservationDuplicateConflict,
				LimitUnits:    limitUnits,
				ExistingEntry: &existing,
			}, nil
		}
		if _, err := tx.ExecContext(ctx, sqlDeleteReleasedStub, entry.OrgID, string(entry.Kind), entry.IdempotencyKey); err != nil {
			return ReservationOutcome{}, fmt.Errorf("clear released stub: %w", err)
		}
	}

	var usedBefore int
	if err := tx.QueryRowContext(ctx, sqlSumActiveUnits, entry.OrgID, entry.BillingPeriod, string(entry.Kind)).Scan(&usedBefore); err != nil {
		return ReservationOutcome{}, fmt.Errorf("sum active units in tx: %w", err)
	}
	if usedBefore >= limitUnits {
		return ReservationOutcome{
			Status:         ReservationQuotaExceeded,
			UsedUnits:      usedBefore,
			LimitUnits:     limitUnits,
			RemainingUnits: 0,
		}, nil
	}

	createdAt := entry.CreatedAt.UTC()
	if createdAt.IsZero() {
		createdAt = time.Now().UTC()
	}
	var nullableUID any
	if strings.TrimSpace(entry.UserID) != "" {
		nullableUID = entry.UserID
	}
	if _, err := tx.ExecContext(
		ctx,
		sqlInsertPendingUnit,
		entry.OrgID,
		string(entry.Kind),
		entry.IdempotencyKey,
		nullableUID,
		entry.ModelID,
		entry.RequestHash,
		entry.BillingPeriod,
		createdAt,
	); err != nil {
		if isPGUniqueViolation(err) {
			return ReservationOutcome{
				Status:     ReservationDuplicateConflict,
				LimitUnits: limitUnits,
			}, nil
		}
		return ReservationOutcome{}, fmt.Errorf("insert pending quota unit: %w", err)
	}

	if err := tx.Commit(); err != nil {
		return ReservationOutcome{}, fmt.Errorf("commit quota reservation tx: %w", err)
	}

	usedAfter := usedBefore + 1
	return ReservationOutcome{
		Status:         ReservationReserved,
		UsedUnits:      usedAfter,
		LimitUnits:     limitUnits,
		RemainingUnits: max(0, limitUnits-usedAfter),
		ReservedAt:     createdAt,
	}, nil
}

// SettleReservation transitions a pending PostgreSQL ledger row to committed (1) or released (0).
// When outcome.ExpectedCreatedAt is non-zero, only the matching reservation attempt is settled.
// Returns ErrReservationNotSettled if 0 rows were affected.
func (p *PostgresQuotaStore) SettleReservation(ctx context.Context, orgID string, kind QuotaKind, idempotencyKey string, outcome SettleOutcome) error {
	var (
		res sql.Result
		err error
	)
	if !outcome.ExpectedCreatedAt.IsZero() {
		res, err = p.db.ExecContext(
			ctx,
			sqlSettleReservationAt,
			string(outcome.State),
			outcome.UnitsCharged,
			outcome.HTTPStatus,
			orgID,
			string(kind),
			idempotencyKey,
			outcome.ExpectedCreatedAt.UTC(),
		)
	} else {
		res, err = p.db.ExecContext(
			ctx,
			sqlSettleReservation,
			string(outcome.State),
			outcome.UnitsCharged,
			outcome.HTTPStatus,
			orgID,
			string(kind),
			idempotencyKey,
		)
	}
	if err != nil {
		return fmt.Errorf("settle ai_usage_ledger reservation: %w", err)
	}
	if res != nil {
		affected, rowsErr := res.RowsAffected()
		if rowsErr != nil {
			return fmt.Errorf("read settled ai_usage_ledger rows affected: %w", rowsErr)
		}
		if affected == 0 {
			return fmt.Errorf("%w: org=%s kind=%s key=%s", ErrReservationNotSettled, orgID, kind, idempotencyKey)
		}
	}
	return nil
}

func isPGUniqueViolation(err error) bool {
	if err == nil {
		return false
	}
	var pgErr *pgconn.PgError
	return errors.As(err, &pgErr) && pgErr.Code == "23505"
}

// ReapStalePending releases pending rows older than olderThan back to released (0 units charged).
func (p *PostgresQuotaStore) ReapStalePending(ctx context.Context, olderThan time.Time) (int64, error) {
	res, err := p.db.ExecContext(ctx, sqlReapStalePending, olderThan.UTC())
	if err != nil {
		return 0, fmt.Errorf("reap stale pending reservations: %w", err)
	}
	if res == nil {
		return 0, nil
	}
	affected, err := res.RowsAffected()
	if err != nil {
		return 0, fmt.Errorf("read reaped rows affected: %w", err)
	}
	return affected, nil
}

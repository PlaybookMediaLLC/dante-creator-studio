// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"sync"
	"time"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/predicate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/syncrecord"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/workspace"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
)

// Compile-time check that EntSyncStore satisfies dantesync.Store.
var _ dantesync.Store = (*EntSyncStore)(nil)

// EntSyncStore implements dantesync.Store backed by an Ent client (SQLite or Postgres).
type EntSyncStore struct {
	client *ent.Client
	mu     sync.Mutex
}

// NewEntSyncStore constructs an EntSyncStore backed by client.
func NewEntSyncStore(client *ent.Client) *EntSyncStore {
	return &EntSyncStore{client: client}
}

func syncStoreContext(ctx context.Context) context.Context {
	return SkipSoftDelete(SkipQueryLimit(ctx))
}

func forUpdateWorkspace() predicate.Workspace {
	return predicate.Workspace(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

func forUpdateSyncRecord() predicate.SyncRecord {
	return predicate.SyncRecord(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

// resolveOrgIDForWorkspaceTx resolves the authoritative org_id owning workspaceID,
// locking the Workspace row on Postgres when lockWorkspace is true. Tenant isolation is
// bypassed solely for this ownership lookup so cross-tenant writes targeting a foreign
// workspace still pass the foreign org_id into Ent hooks and fail closed with ErrCrossTenantDenied.
func resolveOrgIDForWorkspaceTx(ctx context.Context, tx *ent.Tx, workspaceID string, lockWorkspace bool) (string, error) {
	wsID := strings.TrimSpace(workspaceID)
	if wsID != "" {
		preds := []predicate.Workspace{workspace.IDEQ(wsID)}
		if lockWorkspace {
			preds = append(preds, forUpdateWorkspace())
		}
		ws, err := tx.Workspace.Query().Where(preds...).Only(SkipTenantIsolation(SkipSoftDelete(ctx)))
		if err == nil && ws != nil && strings.TrimSpace(ws.OrgID) != "" {
			return strings.TrimSpace(ws.OrgID), nil
		}
		if err != nil && !ent.IsNotFound(err) {
			return "", err
		}
	}
	if p, ok := PrincipalFromContext(ctx); ok && strings.TrimSpace(p.OrgID) != "" {
		return strings.TrimSpace(p.OrgID), nil
	}
	return wsID, nil
}

// Pull returns all records (including tombstones) for workspaceID with RevisionSeq > since,
// ordered deterministically by RevisionSeq ASC, Kind ASC, ID ASC, within a snapshot-consistent
// read-only transaction.
func (s *EntSyncStore) Pull(ctx context.Context, workspaceID string, since int64, limit int) ([]dantesync.Record, int64, bool, error) {
	if limit <= 0 {
		limit = dantesync.DefaultPullLimit
	}
	if limit > dantesync.MaxPullLimit {
		limit = dantesync.MaxPullLimit
	}

	sctx := syncStoreContext(ctx)
	wsID := strings.TrimSpace(workspaceID)

	var out []dantesync.Record
	var nextSeq int64
	var hasMore bool

	err := WithReadOnlyTx(sctx, s.client, func(tx *ent.Tx) error {
		latest, err := tx.SyncRecord.Query().
			Where(syncrecord.WorkspaceIDEQ(wsID)).
			Order(ent.Desc(syncrecord.FieldRevisionSeq)).
			First(sctx)
		if err != nil {
			if ent.IsNotFound(err) {
				out = []dantesync.Record{}
				nextSeq = 0
				hasMore = false
				return nil
			}
			return mapEntSyncError(err)
		}
		currentSeq := latest.RevisionSeq

		rows, err := tx.SyncRecord.Query().
			Where(
				syncrecord.WorkspaceIDEQ(wsID),
				syncrecord.RevisionSeqGT(since),
			).
			Order(
				ent.Asc(syncrecord.FieldRevisionSeq),
				ent.Asc(syncrecord.FieldRecordType),
				ent.Asc(syncrecord.FieldRecordID),
			).
			Limit(limit + 1).
			All(sctx)
		if err != nil {
			return mapEntSyncError(err)
		}

		hasMore = false
		if len(rows) > limit {
			hasMore = true
			rows = rows[:limit]
			nextSeq = rows[len(rows)-1].RevisionSeq
		} else {
			nextSeq = currentSeq
			if len(rows) > 0 && rows[len(rows)-1].RevisionSeq > nextSeq {
				nextSeq = rows[len(rows)-1].RevisionSeq
			}
		}

		out = make([]dantesync.Record, 0, len(rows))
		for _, row := range rows {
			out = append(out, mapEntSyncRecord(row))
		}
		return nil
	})
	if err != nil {
		return nil, 0, false, err
	}
	return out, nextSeq, hasMore, nil
}

// Push atomically reconciles incoming records against workspaceID using deterministic LWW
// and strictly monotonic per-workspace revision sequences.
func (s *EntSyncStore) Push(ctx context.Context, workspaceID string, incoming []dantesync.Record) (dantesync.PushResponse, error) {
	sctx := syncStoreContext(ctx)
	wsID := strings.TrimSpace(workspaceID)
	savedIDs := make([]string, 0, len(incoming))
	serverWinners := make([]dantesync.Record, 0)
	var nextRevisionSeq int64

	isPG := isPostgresClient(sctx, s.client)
	if !isPG {
		s.mu.Lock()
		defer s.mu.Unlock()
	}

	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		if isPG {
			if _, err := tx.ExecContext(sctx, "SELECT pg_advisory_xact_lock(hashtext('sync:' || $1))", wsID); err != nil {
				return err
			}
		}

		orgID, err := resolveOrgIDForWorkspaceTx(sctx, tx, wsID, true)
		if err != nil {
			return err
		}

		// Determine current workspace high-water revision_seq inside the transaction.
		var maxSeq int64
		latest, err := tx.SyncRecord.Query().
			Where(syncrecord.WorkspaceIDEQ(wsID), forUpdateSyncRecord()).
			Order(ent.Desc(syncrecord.FieldRevisionSeq)).
			First(sctx)
		if err != nil && !ent.IsNotFound(err) {
			return mapEntSyncError(err)
		}
		if latest != nil {
			maxSeq = latest.RevisionSeq
		}

		maxAllowedUpdatedAt := time.Now().UTC().Add(maxClockSkewFuture)

		for _, rec := range incoming {
			candidate := cloneSyncRecord(rec)
			candidate.UpdatedAt = candidate.UpdatedAt.UTC()
			if candidate.UpdatedAt.After(maxAllowedUpdatedAt) {
				candidate.UpdatedAt = maxAllowedUpdatedAt
			}
			if len(candidate.Payload) == 0 {
				candidate.Payload = json.RawMessage("{}")
			}
			candidate.Checksum = dantesync.ComputePayloadChecksum(candidate.Payload)

			existingRow, err := tx.SyncRecord.Query().
				Where(
					syncrecord.WorkspaceIDEQ(wsID),
					syncrecord.RecordTypeEQ(candidate.Kind),
					syncrecord.RecordIDEQ(candidate.ID),
					forUpdateSyncRecord(),
				).
				Only(sctx)
			if err != nil && !ent.IsNotFound(err) {
				return mapEntSyncError(err)
			}

			if existingRow == nil {
				maxSeq++
				create := tx.SyncRecord.Create().
					SetOrgID(orgID).
					SetWorkspaceID(wsID).
					SetRecordType(candidate.Kind).
					SetRecordID(candidate.ID).
					SetRevisionSeq(maxSeq).
					SetPayloadJSON(string(candidate.Payload)).
					SetDeviceID(candidate.DeviceID).
					SetChecksum(candidate.Checksum).
					SetClientUpdatedAt(candidate.UpdatedAt)
				if candidate.Deleted {
					delAt := candidate.UpdatedAt
					if delAt.IsZero() {
						delAt = time.Now().UTC()
					}
					create.SetDeletedAt(delAt)
				}
				if _, err := create.Save(sctx); err != nil {
					return mapEntSyncError(err)
				}
				savedIDs = append(savedIDs, candidate.ID)
				continue
			}

			existingRec := mapEntSyncRecord(existingRow)
			if !incomingWinsSyncLWW(existingRec, candidate) {
				serverWinners = append(serverWinners, existingRec)
				continue
			}

			maxSeq++
			delta := maxSeq - existingRow.RevisionSeq
			if delta < 1 {
				delta = 1
				maxSeq = existingRow.RevisionSeq + 1
			}
			// Pass positive delta via AddRevisionSeq so RevisionAndClockSkewHook preserves
			// the exact monotonic workspace-wide next revision_seq.
			upd := tx.SyncRecord.UpdateOneID(existingRow.ID).
				AddRevisionSeq(delta).
				SetPayloadJSON(string(candidate.Payload)).
				SetDeviceID(candidate.DeviceID).
				SetChecksum(candidate.Checksum).
				SetClientUpdatedAt(candidate.UpdatedAt)
			if candidate.Deleted {
				delAt := candidate.UpdatedAt
				if delAt.IsZero() {
					delAt = time.Now().UTC()
				}
				upd.SetDeletedAt(delAt)
			} else {
				upd.ClearDeletedAt()
			}
			savedRow, err := upd.Save(sctx)
			if err != nil {
				return mapEntSyncError(err)
			}
			if savedRow.RevisionSeq > maxSeq {
				maxSeq = savedRow.RevisionSeq
			}
			savedIDs = append(savedIDs, candidate.ID)
		}

		nextRevisionSeq = maxSeq
		return nil
	})
	if err != nil {
		return dantesync.PushResponse{}, err
	}

	return dantesync.PushResponse{
		SavedIDs:        savedIDs,
		ServerWinners:   serverWinners,
		NextRevisionSeq: nextRevisionSeq,
	}, nil
}

// incomingWinsSyncLWW mirrors dantesync.MemoryStore's deterministic LWW tie-breaking:
// UpdatedAt -> Deleted tombstone precedence -> Checksum -> DeviceID.
func incomingWinsSyncLWW(existing, incoming dantesync.Record) bool {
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

func mapEntSyncRecord(row *ent.SyncRecord) dantesync.Record {
	payload := json.RawMessage(row.PayloadJSON)
	if len(payload) == 0 {
		payload = json.RawMessage("{}")
	}
	checksum := row.Checksum
	if checksum == "" {
		checksum = dantesync.ComputePayloadChecksum(payload)
	}
	return dantesync.Record{
		ID:          row.RecordID,
		Kind:        row.RecordType,
		Payload:     append(json.RawMessage(nil), payload...),
		UpdatedAt:   row.ClientUpdatedAt.UTC(),
		Deleted:     row.DeletedAt != nil,
		DeviceID:    row.DeviceID,
		RevisionSeq: row.RevisionSeq,
		Checksum:    checksum,
	}
}

func cloneSyncRecord(r dantesync.Record) dantesync.Record {
	cp := r
	if r.Payload != nil {
		cp.Payload = append(json.RawMessage(nil), r.Payload...)
	}
	return cp
}

func mapEntSyncError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, ErrSecretFirewallBlocked) {
		return dantesync.ErrSecretFirewallRejected
	}
	if errors.Is(err, ErrNDALocalOnlyBlocked) {
		return dantesync.ErrNDALocalOnlyViolation
	}
	if errors.Is(err, ErrRBACDenied) || errors.Is(err, ErrCrossTenantDenied) || errors.Is(err, ErrTenantRequired) {
		return dantesync.ErrForbidden
	}
	return err
}

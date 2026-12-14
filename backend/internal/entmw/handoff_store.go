// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"encoding/json"
	"errors"
	"strings"
	"time"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"
	"github.com/google/uuid"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/handoffpack"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/predicate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/handoff"
)

// Compile-time check that EntHandoffStore satisfies handoff.Store.
var _ handoff.Store = (*EntHandoffStore)(nil)

// EntHandoffStore implements handoff.Store backed by an Ent client (SQLite or Postgres).
type EntHandoffStore struct {
	client *ent.Client
}

// NewEntHandoffStore constructs an EntHandoffStore backed by client.
func NewEntHandoffStore(client *ent.Client) *EntHandoffStore {
	return &EntHandoffStore{client: client}
}

// handoffAuthenticatedContext keeps TenantIsolation, RBACPolicy, EnterpriseNDA,
// SecretFirewall, InputSanitization, and AutoAuditTrail hooks active on authenticated operations.
func handoffAuthenticatedContext(ctx context.Context) context.Context {
	return SkipQueryLimit(ctx)
}

// handoffPublicTokenContext bypasses only tenant/RBAC on unauthenticated public
// capability-token download lookups.
func handoffPublicTokenContext(ctx context.Context) context.Context {
	return SkipTenantIsolation(SkipRBAC(SkipQueryLimit(ctx)))
}

func forUpdateHandoffPack() predicate.HandoffPack {
	return predicate.HandoffPack(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

// Create persists an editor handoff pack with its inline files and R2 asset descriptors.
func (s *EntHandoffStore) Create(ctx context.Context, pack *handoff.HandoffPack) error {
	if pack == nil {
		return handoff.ErrNotFound
	}
	sctx := handoffAuthenticatedContext(ctx)

	filesJSON := "[]"
	if len(pack.InlineFiles) > 0 {
		b, err := json.Marshal(pack.InlineFiles)
		if err != nil {
			return err
		}
		filesJSON = string(b)
	}
	r2JSON := "[]"
	if len(pack.R2Assets) > 0 {
		b, err := json.Marshal(pack.R2Assets)
		if err != nil {
			return err
		}
		r2JSON = string(b)
	}

	packID := strings.TrimSpace(pack.ID)
	if packID == "" {
		packID = uuid.NewString()
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		orgID, err := resolveOrgIDForWorkspaceTx(sctx, tx, pack.WorkspaceID, false)
		if err != nil {
			return err
		}

		create := tx.HandoffPack.Create().
			SetID(packID).
			SetOrgID(orgID).
			SetWorkspaceID(pack.WorkspaceID).
			SetCreatorID(pack.CreatorID).
			SetScriptID(pack.ScriptID).
			SetTitle(pack.ScriptTitle).
			SetTakeID(pack.TakeID).
			SetTokenHash(pack.TokenHash).
			SetFilesJSON(filesJSON).
			SetR2AssetsJSON(r2JSON).
			SetTotalInlineBytes(pack.TotalInlineSZ).
			SetExpiresAt(pack.ExpiresAt.UTC())
		if !pack.CreatedAt.IsZero() {
			create.SetCreatedAt(pack.CreatedAt.UTC())
		}
		if pack.RevokedAt != nil {
			t := pack.RevokedAt.UTC()
			create.SetRevokedAt(t)
		}
		_, err = create.Save(sctx)
		return mapEntHandoffError(err)
	})
}

// GetByTokenHash retrieves a handoff pack by the SHA-256 hash of its capability token.
func (s *EntHandoffStore) GetByTokenHash(ctx context.Context, tokenHash string) (*handoff.HandoffPack, error) {
	sctx := handoffPublicTokenContext(ctx)
	row, err := s.client.HandoffPack.Query().
		Where(handoffpack.TokenHashEQ(tokenHash)).
		Only(sctx)
	if err != nil {
		return nil, mapEntHandoffError(err)
	}
	return mapEntHandoffPack(row), nil
}

// Revoke marks a handoff pack revoked after validating tenant/workspace ownership and RBAC (creator+).
func (s *EntHandoffStore) Revoke(ctx context.Context, tokenHash string, workspaceID string, now time.Time) error {
	sctx := handoffAuthenticatedContext(ctx)
	p, ok := PrincipalFromContext(sctx)
	callerTenantID, hasTenant := resolveEffectiveTenantID(p, ent.TypeHandoffPack)
	if !ok || !hasTenant {
		return handoff.ErrForbidden
	}
	ts := now.UTC()
	if ts.IsZero() {
		ts = time.Now().UTC()
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		row, err := tx.HandoffPack.Query().
			Where(handoffpack.TokenHashEQ(tokenHash), forUpdateHandoffPack()).
			Only(SkipTenantIsolation(sctx))
		if err != nil {
			return mapEntHandoffError(err)
		}
		if row.WorkspaceID != workspaceID || row.OrgID != callerTenantID {
			return handoff.ErrForbidden
		}
		_, err = tx.HandoffPack.UpdateOneID(row.ID).
			SetRevokedAt(ts).
			Save(sctx)
		return mapEntHandoffError(err)
	})
}

func mapEntHandoffPack(row *ent.HandoffPack) *handoff.HandoffPack {
	var inlineFiles []handoff.InlineFile
	if trimmed := strings.TrimSpace(row.FilesJSON); trimmed != "" && trimmed != "[]" {
		_ = json.Unmarshal([]byte(trimmed), &inlineFiles)
	}
	var r2Assets []handoff.R2Asset
	if trimmed := strings.TrimSpace(row.R2AssetsJSON); trimmed != "" && trimmed != "[]" {
		_ = json.Unmarshal([]byte(trimmed), &r2Assets)
	}

	out := &handoff.HandoffPack{
		ID:            row.ID,
		WorkspaceID:   row.WorkspaceID,
		CreatorID:     row.CreatorID,
		TokenHash:     row.TokenHash,
		ScriptID:      row.ScriptID,
		ScriptTitle:   row.Title,
		TakeID:        row.TakeID,
		InlineFiles:   inlineFiles,
		R2Assets:      r2Assets,
		CreatedAt:     row.CreatedAt.UTC(),
		ExpiresAt:     row.ExpiresAt.UTC(),
		TotalInlineSZ: row.TotalInlineBytes,
	}
	if row.RevokedAt != nil {
		t := row.RevokedAt.UTC()
		out.RevokedAt = &t
	}
	return out
}

func mapEntHandoffError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, handoff.ErrNotFound) ||
		errors.Is(err, handoff.ErrForbidden) ||
		errors.Is(err, handoff.ErrGone) ||
		errors.Is(err, handoff.ErrInvalidFilename) {
		return err
	}
	if ent.IsNotFound(err) {
		return handoff.ErrNotFound
	}
	if errors.Is(err, ErrNDALocalOnlyBlocked) ||
		errors.Is(err, ErrRBACDenied) ||
		errors.Is(err, ErrCrossTenantDenied) ||
		errors.Is(err, ErrTenantRequired) {
		return handoff.ErrForbidden
	}
	if errors.Is(err, ErrInvalidMutation) {
		return handoff.ErrInvalidFilename
	}
	return err
}

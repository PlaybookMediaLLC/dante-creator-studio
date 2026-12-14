// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"crypto/subtle"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"
	"github.com/google/uuid"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/approvalreview"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/predicate"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/reviewcomment"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/reviews"
)

// Compile-time check that EntReviewStore satisfies reviews.Store.
var _ reviews.Store = (*EntReviewStore)(nil)

// EntReviewStore implements reviews.Store backed by an Ent client (SQLite or Postgres).
type EntReviewStore struct {
	client *ent.Client
}

// NewEntReviewStore constructs an EntReviewStore backed by client.
func NewEntReviewStore(client *ent.Client) *EntReviewStore {
	return &EntReviewStore{client: client}
}

// reviewAuthenticatedContext keeps TenantIsolation, RBACPolicy, ApprovalLockGuard,
// SecretFirewall, and AutoAuditTrail hooks fully active on authenticated creator operations.
func reviewAuthenticatedContext(ctx context.Context) context.Context {
	return SkipQueryLimit(ctx)
}

// reviewPublicTokenContext bypasses only tenant/RBAC on genuinely unauthenticated public
// capability-token review routes while keeping AutoAuditTrail, SecretFirewall, and
// ApprovalLockGuard active.
func reviewPublicTokenContext(ctx context.Context) context.Context {
	return SkipTenantIsolation(SkipRBAC(SkipQueryLimit(ctx)))
}

func forUpdateApprovalReview() predicate.ApprovalReview {
	return predicate.ApprovalReview(func(s *entsql.Selector) {
		if s.Dialect() != dialect.SQLite {
			s.ForUpdate()
		}
	})
}

// Create persists a newly minted cryptographic approval review.
func (s *EntReviewStore) Create(ctx context.Context, review *reviews.Review) error {
	if review == nil {
		return reviews.ErrInvalidInput
	}
	sctx := reviewAuthenticatedContext(ctx)

	paragraphsJSON, err := marshalParagraphsJSON(review.CurrentRevision.Paragraphs)
	if err != nil {
		return err
	}
	metadataJSON, err := marshalMetadataJSON(review.CurrentRevision.Metadata)
	if err != nil {
		return err
	}

	reviewID := strings.TrimSpace(review.ID)
	if reviewID == "" {
		reviewID = uuid.NewString()
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		orgID, err := resolveOrgIDForWorkspaceTx(sctx, tx, review.WorkspaceID, false)
		if err != nil {
			return err
		}

		create := tx.ApprovalReview.Create().
			SetID(reviewID).
			SetOrgID(orgID).
			SetWorkspaceID(review.WorkspaceID).
			SetCreatorID(review.CreatorID).
			SetCreatorName(review.CreatorName).
			SetScriptID(review.CurrentRevision.ScriptID).
			SetScriptTitle(review.CurrentRevision.Title).
			SetScriptBody(review.CurrentRevision.Body).
			SetScriptVersion(review.CurrentRevision.Version).
			SetParagraphsJSON(paragraphsJSON).
			SetMetadataJSON(metadataJSON).
			SetScriptSha256(review.ExpectedRevisionHash).
			SetTokenHash(review.TokenHash).
			SetLocked(review.Locked).
			SetLockedRevisionHash(review.LockedRevisionHash).
			SetApprovedBy(review.LockedBy).
			SetApprovedByEmail(review.ApprovedByEmail).
			SetLockedByRole(review.LockedByRole).
			SetCertificateID(review.CertificateID).
			SetExpiresAt(review.ExpiresAt.UTC())
		if !review.CreatedAt.IsZero() {
			create.SetCreatedAt(review.CreatedAt.UTC())
		}
		if review.LockedAt != nil {
			t := review.LockedAt.UTC()
			create.SetApprovedAt(t)
		}
		if review.RevokedAt != nil {
			t := review.RevokedAt.UTC()
			create.SetRevokedAt(t)
		}
		if _, err := create.Save(sctx); err != nil {
			return mapEntReviewError(err)
		}
		for _, c := range review.Comments {
			cID := strings.TrimSpace(c.ID)
			if cID == "" {
				cID = uuid.NewString()
			}
			role := strings.TrimSpace(c.AuthorRole)
			if role == "" {
				role = reviews.AuthorRoleClient
			}
			cc := tx.ReviewComment.Create().
				SetID(cID).
				SetOrgID(orgID).
				SetReviewID(reviewID).
				SetAuthorName(c.AuthorName).
				SetAuthorRole(role).
				SetNillableParagraphIndex(c.ParagraphIndex).
				SetGateKey(c.GateKey).
				SetBody(c.Body)
			if !c.CreatedAt.IsZero() {
				cc.SetCreatedAt(c.CreatedAt.UTC())
			}
			if _, err := cc.Save(sctx); err != nil {
				return mapEntReviewError(err)
			}
		}
		return nil
	})
}

// GetByTokenHash retrieves a review and all its ordered comments by SHA-256 token hash.
func (s *EntReviewStore) GetByTokenHash(ctx context.Context, tokenHash string) (*reviews.Review, error) {
	sctx := reviewPublicTokenContext(ctx)
	row, err := s.client.ApprovalReview.Query().
		Where(approvalreview.TokenHashEQ(tokenHash)).
		Only(sctx)
	if err != nil {
		return nil, mapEntReviewError(err)
	}
	comments, err := s.client.ReviewComment.Query().
		Where(reviewcomment.ReviewIDEQ(row.ID)).
		Order(ent.Asc(reviewcomment.FieldCreatedAt), ent.Asc(reviewcomment.FieldID)).
		All(sctx)
	if err != nil {
		return nil, mapEntReviewError(err)
	}
	return mapEntReview(row, comments), nil
}

// ListByWorkspace lists sanitized review summaries for workspaceID ordered by created_at DESC (capped at MaxListReviewsLimit).
// Keeps TenantIsolation and RBAC hooks active — never bypasses tenant isolation or RBAC.
func (s *EntReviewStore) ListByWorkspace(ctx context.Context, workspaceID string, limit int) ([]reviews.ReviewSummary, error) {
	wsID := strings.TrimSpace(workspaceID)
	if wsID == "" {
		return nil, reviews.ErrInvalidInput
	}
	p, ok := PrincipalFromContext(ctx)
	callerTenantID, hasTenant := resolveEffectiveTenantID(p, ent.TypeApprovalReview)
	if !ok || !hasTenant {
		return nil, reviews.ErrForbidden
	}
	if isPersonalTenantID(callerTenantID) && wsID != callerTenantID {
		return nil, reviews.ErrForbidden
	}
	if callerWS := strings.TrimSpace(p.WorkspaceID); callerWS != "" && callerWS != callerTenantID && callerWS != wsID {
		return nil, reviews.ErrForbidden
	}
	if limit <= 0 {
		limit = reviews.DefaultListReviewsLimit
	}
	if limit > reviews.MaxListReviewsLimit {
		limit = reviews.MaxListReviewsLimit
	}

	rows, err := s.client.ApprovalReview.Query().
		Where(approvalreview.WorkspaceIDEQ(wsID)).
		Order(ent.Desc(approvalreview.FieldCreatedAt), ent.Desc(approvalreview.FieldID)).
		Limit(limit).
		All(ctx)
	if err != nil {
		return nil, mapEntReviewError(err)
	}

	out := make([]reviews.ReviewSummary, 0, len(rows))
	for _, row := range rows {
		mapped := mapEntReview(row, nil)
		mapped.TokenHash = ""
		out = append(out, reviews.ToReviewSummary(mapped))
	}
	return out, nil
}

// UpdateRevision updates the live script revision snapshot associated with reviewID.
// Enforces caller tenant/workspace ownership, RBAC (creator+), and ApprovalLockGuardHook.
func (s *EntReviewStore) UpdateRevision(ctx context.Context, reviewID string, newRevision reviews.ScriptRevision) error {
	sctx := reviewAuthenticatedContext(ctx)
	p, ok := PrincipalFromContext(sctx)
	callerTenantID, hasTenant := resolveEffectiveTenantID(p, ent.TypeApprovalReview)
	if !ok || !hasTenant {
		return reviews.ErrForbidden
	}

	paragraphsJSON, err := marshalParagraphsJSON(newRevision.Paragraphs)
	if err != nil {
		return err
	}
	metadataJSON, err := marshalMetadataJSON(newRevision.Metadata)
	if err != nil {
		return err
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		row, err := tx.ApprovalReview.Query().
			Where(approvalreview.IDEQ(reviewID), forUpdateApprovalReview()).
			Only(SkipTenantIsolation(sctx))
		if err != nil {
			return mapEntReviewError(err)
		}
		if row.OrgID != callerTenantID {
			return reviews.ErrForbidden
		}
		if isPersonalTenantID(callerTenantID) && row.WorkspaceID != callerTenantID {
			return reviews.ErrForbidden
		}
		if wsID := strings.TrimSpace(p.WorkspaceID); wsID != "" && wsID != callerTenantID && row.WorkspaceID != wsID {
			return reviews.ErrForbidden
		}
		if row.Locked {
			return fmt.Errorf("%w: cannot update revision on a locked review", reviews.ErrConflict)
		}
		_, err = tx.ApprovalReview.UpdateOneID(row.ID).
			SetScriptID(newRevision.ScriptID).
			SetScriptTitle(newRevision.Title).
			SetScriptBody(newRevision.Body).
			SetScriptVersion(newRevision.Version).
			SetParagraphsJSON(paragraphsJSON).
			SetMetadataJSON(metadataJSON).
			Save(sctx)
		return mapEntReviewError(err)
	})
}

// AddComment atomically appends a client comment to an active, unlocked review (capped at MaxCommentsPerReview).
func (s *EntReviewStore) AddComment(ctx context.Context, tokenHash string, comment reviews.Comment) (*reviews.Review, error) {
	sctx := reviewPublicTokenContext(ctx)
	now := comment.CreatedAt.UTC()
	if now.IsZero() {
		now = time.Now().UTC()
	}

	var result *reviews.Review
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		row, err := tx.ApprovalReview.Query().
			Where(approvalreview.TokenHashEQ(tokenHash), forUpdateApprovalReview()).
			Only(sctx)
		if err != nil {
			return mapEntReviewError(err)
		}
		if row.RevokedAt != nil || (!row.ExpiresAt.IsZero() && !now.Before(row.ExpiresAt.UTC())) {
			return reviews.ErrGone
		}
		if row.Locked {
			return fmt.Errorf("%w: cannot add comments to a locked review", reviews.ErrConflict)
		}

		count, err := tx.ReviewComment.Query().
			Where(reviewcomment.ReviewIDEQ(row.ID)).
			Count(sctx)
		if err != nil {
			return err
		}
		if count >= reviews.MaxCommentsPerReview {
			return reviews.ErrTooManyComments
		}

		cID := strings.TrimSpace(comment.ID)
		if cID == "" {
			cID = uuid.NewString()
		}
		if _, err := tx.ReviewComment.Create().
			SetID(cID).
			SetOrgID(row.OrgID).
			SetReviewID(row.ID).
			SetAuthorName(comment.AuthorName).
			SetAuthorRole(reviews.AuthorRoleClient).
			SetNillableParagraphIndex(comment.ParagraphIndex).
			SetGateKey(comment.GateKey).
			SetBody(comment.Body).
			SetCreatedAt(now).
			Save(sctx); err != nil {
			return mapEntReviewError(err)
		}

		comments, err := tx.ReviewComment.Query().
			Where(reviewcomment.ReviewIDEQ(row.ID)).
			Order(ent.Asc(reviewcomment.FieldCreatedAt), ent.Asc(reviewcomment.FieldID)).
			All(sctx)
		if err != nil {
			return err
		}
		result = mapEntReview(row, comments)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// ApproveLock atomically verifies the canonical SHA-256 revision hash and locks the review immutably.
func (s *EntReviewStore) ApproveLock(ctx context.Context, tokenHash string, approverName string, approverEmail string, expectedHash string, now time.Time) (*reviews.Review, error) {
	sctx := reviewPublicTokenContext(ctx)
	ts := now.UTC()
	if ts.IsZero() {
		ts = time.Now().UTC()
	}

	var result *reviews.Review
	err := WithTx(sctx, s.client, func(tx *ent.Tx) error {
		row, err := tx.ApprovalReview.Query().
			Where(approvalreview.TokenHashEQ(tokenHash), forUpdateApprovalReview()).
			Only(sctx)
		if err != nil {
			return mapEntReviewError(err)
		}
		if row.RevokedAt != nil || (!row.ExpiresAt.IsZero() && !ts.Before(row.ExpiresAt.UTC())) {
			return reviews.ErrGone
		}
		if row.Locked {
			return fmt.Errorf("%w: review is already cryptographically locked", reviews.ErrConflict)
		}

		comments, err := tx.ReviewComment.Query().
			Where(reviewcomment.ReviewIDEQ(row.ID)).
			Order(ent.Asc(reviewcomment.FieldCreatedAt), ent.Asc(reviewcomment.FieldID)).
			All(sctx)
		if err != nil {
			return err
		}

		mapped := mapEntReview(row, comments)
		if reviews.VerifyRevisionLock(mapped) != reviews.LockStatusUnlocked {
			return fmt.Errorf("%w: revision is stale or modified", reviews.ErrConflict)
		}

		currentHash, err := reviews.ComputeRevisionHash(mapped.CurrentRevision)
		if err != nil {
			return err
		}
		if expectedHash != "" && subtle.ConstantTimeCompare([]byte(currentHash), []byte(expectedHash)) != 1 {
			return fmt.Errorf("%w: client expected_revision_hash does not match current revision", reviews.ErrConflict)
		}

		certID := uuid.NewString()
		updated, err := tx.ApprovalReview.UpdateOneID(row.ID).
			SetLocked(true).
			SetLockedRevisionHash(currentHash).
			SetApprovedAt(ts).
			SetApprovedBy(approverName).
			SetApprovedByEmail(approverEmail).
			SetLockedByRole(reviews.AuthorRoleClient).
			SetCertificateID(certID).
			Save(sctx)
		if err != nil {
			return mapEntReviewError(err)
		}
		result = mapEntReview(updated, comments)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return result, nil
}

// Revoke marks a review revoked after verifying tenant/workspace ownership and RBAC (creator+).
func (s *EntReviewStore) Revoke(ctx context.Context, tokenHash string, workspaceID string, now time.Time) error {
	sctx := reviewAuthenticatedContext(ctx)
	p, ok := PrincipalFromContext(sctx)
	callerTenantID, hasTenant := resolveEffectiveTenantID(p, ent.TypeApprovalReview)
	if !ok || !hasTenant {
		return reviews.ErrForbidden
	}
	ts := now.UTC()
	if ts.IsZero() {
		ts = time.Now().UTC()
	}

	return WithTx(sctx, s.client, func(tx *ent.Tx) error {
		row, err := tx.ApprovalReview.Query().
			Where(approvalreview.TokenHashEQ(tokenHash), forUpdateApprovalReview()).
			Only(SkipTenantIsolation(sctx))
		if err != nil {
			return mapEntReviewError(err)
		}
		if row.WorkspaceID != workspaceID || row.OrgID != callerTenantID {
			return reviews.ErrForbidden
		}
		_, err = tx.ApprovalReview.UpdateOneID(row.ID).
			SetRevokedAt(ts).
			Save(sctx)
		return mapEntReviewError(err)
	})
}

func marshalParagraphsJSON(paragraphs []string) (string, error) {
	if len(paragraphs) == 0 {
		return "[]", nil
	}
	b, err := json.Marshal(paragraphs)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func marshalMetadataJSON(metadata map[string]string) (string, error) {
	if len(metadata) == 0 {
		return "{}", nil
	}
	b, err := json.Marshal(metadata)
	if err != nil {
		return "", err
	}
	return string(b), nil
}

func mapEntReview(row *ent.ApprovalReview, commentRows []*ent.ReviewComment) *reviews.Review {
	var paragraphs []string
	if strings.TrimSpace(row.ParagraphsJSON) != "" && strings.TrimSpace(row.ParagraphsJSON) != "[]" {
		_ = json.Unmarshal([]byte(row.ParagraphsJSON), &paragraphs)
	}
	var metadata map[string]string
	if strings.TrimSpace(row.MetadataJSON) != "" && strings.TrimSpace(row.MetadataJSON) != "{}" {
		_ = json.Unmarshal([]byte(row.MetadataJSON), &metadata)
	}

	comments := make([]reviews.Comment, 0, len(commentRows))
	for _, cr := range commentRows {
		role := cr.AuthorRole
		if role == "" {
			role = reviews.AuthorRoleClient
		}
		c := reviews.Comment{
			ID:         cr.ID,
			AuthorName: cr.AuthorName,
			AuthorRole: role,
			GateKey:    cr.GateKey,
			Body:       cr.Body,
			CreatedAt:  cr.CreatedAt.UTC(),
		}
		if cr.ParagraphIndex != nil {
			idx := *cr.ParagraphIndex
			c.ParagraphIndex = &idx
		}
		comments = append(comments, c)
	}

	out := &reviews.Review{
		ID:                   row.ID,
		WorkspaceID:          row.WorkspaceID,
		CreatorID:            row.CreatorID,
		CreatorName:          row.CreatorName,
		TokenHash:            row.TokenHash,
		ExpectedRevisionHash: row.ScriptSha256,
		CurrentRevision: reviews.ScriptRevision{
			ScriptID:   row.ScriptID,
			Title:      row.ScriptTitle,
			Body:       row.ScriptBody,
			Paragraphs: paragraphs,
			Version:    row.ScriptVersion,
			Metadata:   metadata,
		},
		Locked:             row.Locked,
		LockedRevisionHash: row.LockedRevisionHash,
		LockedBy:           row.ApprovedBy,
		ApprovedByEmail:    row.ApprovedByEmail,
		LockedByRole:       row.LockedByRole,
		CertificateID:      row.CertificateID,
		Comments:           comments,
		CreatedAt:          row.CreatedAt.UTC(),
		UpdatedAt:          row.UpdatedAt.UTC(),
		ExpiresAt:          row.ExpiresAt.UTC(),
	}
	if row.ApprovedAt != nil {
		t := row.ApprovedAt.UTC()
		out.LockedAt = &t
	}
	if row.RevokedAt != nil {
		t := row.RevokedAt.UTC()
		out.RevokedAt = &t
	}
	return out
}

func mapEntReviewError(err error) error {
	if err == nil {
		return nil
	}
	if errors.Is(err, reviews.ErrNotFound) ||
		errors.Is(err, reviews.ErrForbidden) ||
		errors.Is(err, reviews.ErrGone) ||
		errors.Is(err, reviews.ErrConflict) ||
		errors.Is(err, reviews.ErrTooManyComments) ||
		errors.Is(err, reviews.ErrInvalidInput) {
		return err
	}
	if ent.IsNotFound(err) {
		return reviews.ErrNotFound
	}
	if errors.Is(err, ErrRBACDenied) || errors.Is(err, ErrCrossTenantDenied) || errors.Is(err, ErrTenantRequired) {
		return fmt.Errorf("%w: %v", reviews.ErrForbidden, err)
	}
	if errors.Is(err, ErrApprovalLocked) || isUniqueConstraintErr(err) {
		return fmt.Errorf("%w: %v", reviews.ErrConflict, err)
	}
	if errors.Is(err, ErrSecretFirewallBlocked) {
		return fmt.Errorf("%w: %v", reviews.ErrInvalidInput, err)
	}
	return err
}

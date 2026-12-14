package schema

import (
	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// ApprovalReview stores an immutable SHA-256 Revision-Locked client review bundle.
type ApprovalReview struct {
	ent.Schema
}

func (ApprovalReview) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
		TimeMixin{},
	}
}

func (ApprovalReview) Fields() []ent.Field {
	return []ent.Field{
		field.String("workspace_id").NotEmpty().Immutable(),
		field.String("creator_id").Default(""),
		field.String("creator_name").Default(""),
		field.String("script_id").NotEmpty(),
		field.String("script_title").NotEmpty(),
		field.Text("script_body").Default(""),
		field.Int("script_version").Default(0),
		field.Text("paragraphs_json").Default("[]"),
		field.Text("metadata_json").Default("{}"),
		field.String("script_sha256").NotEmpty(),
		field.String("token_hash").NotEmpty().Unique(),
		field.Bool("locked").Default(false),
		field.String("locked_revision_hash").Default(""),
		field.String("approved_by").Default(""),
		field.String("approved_by_email").Optional().Default(""),
		field.String("locked_by_role").Default(""),
		field.Time("approved_at").Optional().Nillable(),
		field.String("certificate_id").Default(""),
		field.Time("expires_at"),
		field.Time("revoked_at").Optional().Nillable(),
	}
}

func (ApprovalReview) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "workspace_id"),
	}
}

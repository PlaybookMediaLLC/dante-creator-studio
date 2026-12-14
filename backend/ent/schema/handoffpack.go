package schema

import (
	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// HandoffPack stores an expiring NLE/R2 editor handoff bundle blocked when Enterprise NDA is active.
type HandoffPack struct {
	ent.Schema
}

func (HandoffPack) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
		TimeMixin{},
	}
}

func (HandoffPack) Fields() []ent.Field {
	return []ent.Field{
		field.String("workspace_id").NotEmpty().Immutable(),
		field.String("creator_id").Default(""),
		field.String("script_id").NotEmpty(),
		field.String("title").NotEmpty(),
		field.String("take_id").Default(""),
		field.String("token_hash").NotEmpty().Unique(),
		field.Text("files_json").Default("[]"),
		field.Text("r2_assets_json").Default("[]"),
		field.Int("total_inline_bytes").Default(0),
		field.Time("expires_at"),
		field.Time("revoked_at").Optional().Nillable(),
	}
}

func (HandoffPack) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "workspace_id"),
	}
}

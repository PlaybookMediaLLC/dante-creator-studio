package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// ReviewComment stores paragraph-anchored client feedback on an ApprovalReview.
type ReviewComment struct {
	ent.Schema
}

func (ReviewComment) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
	}
}

func (ReviewComment) Fields() []ent.Field {
	return []ent.Field{
		field.String("review_id").NotEmpty().Immutable(),
		field.String("author_name").NotEmpty(),
		field.String("author_role").Default("client"),
		field.Int("paragraph_index").NonNegative().Optional().Nillable(),
		field.String("gate_key").Optional().Default(""),
		field.Text("body").NotEmpty(),
		field.Time("created_at").
			Default(func() time.Time { return time.Now().UTC() }).
			Immutable(),
	}
}

func (ReviewComment) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("review_id", "created_at"),
	}
}

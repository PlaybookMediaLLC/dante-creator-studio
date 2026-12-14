package schema

import (
	"entgo.io/ent"
	"entgo.io/ent/schema/field"
)

// Organization represents a Dante Cloud creator studio or enterprise tenant.
type Organization struct {
	ent.Schema
}

func (Organization) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TimeMixin{},
	}
}

func (Organization) Fields() []ent.Field {
	return []ent.Field{
		field.String("slug").NotEmpty().Unique(),
		field.String("name").NotEmpty(),
		field.String("plan_tier").Default("free"),
		field.Int("seat_limit").Default(1).Positive(),
		field.Bool("enforce_local_only_media").Default(false),
		field.Bool("allow_hosted_ai").Default(true),
		field.Bool("sso_enforced").Default(false),
		field.Bool("require_mfa").Default(false),
		field.String("stripe_customer_id").Default(""),
	}
}

func (Organization) Indexes() []ent.Index {
	return nil
}

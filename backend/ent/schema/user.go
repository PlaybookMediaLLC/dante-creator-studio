package schema

import (
	"entgo.io/ent"
	"entgo.io/ent/schema/field"
)

// User holds a Better Auth creator or enterprise user profile.
type User struct {
	ent.Schema
}

func (User) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TimeMixin{},
	}
}

func (User) Fields() []ent.Field {
	return []ent.Field{
		field.String("email").NotEmpty().Unique(),
		field.String("display_name").Default(""),
		field.String("avatar_url").Default(""),
	}
}

func (User) Indexes() []ent.Index {
	return nil
}

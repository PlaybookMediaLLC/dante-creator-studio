package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// OrgInvite stores hashed single-use organization invitation tokens.
type OrgInvite struct {
	ent.Schema
}

func (OrgInvite) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
	}
}

func (OrgInvite) Fields() []ent.Field {
	return []ent.Field{
		field.String("email").NotEmpty(),
		field.Enum("role").Values("owner", "admin", "creator", "editor").Default("editor"),
		field.String("token_hash").NotEmpty().Unique(),
		field.String("invited_by").NotEmpty(),
		field.Time("expires_at"),
		field.Time("accepted_at").Optional().Nillable(),
		field.Time("created_at").
			Default(func() time.Time { return time.Now().UTC() }).
			Immutable(),
	}
}

func (OrgInvite) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "email"),
	}
}

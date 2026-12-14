package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// OrgAuditEvent is an immutable, append-only enterprise security audit trail entry.
// Updates and deletes are blocked both by Ent AppendOnlyAuditGuardHook and Postgres triggers.
type OrgAuditEvent struct {
	ent.Schema
}

func (OrgAuditEvent) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
	}
}

func (OrgAuditEvent) Fields() []ent.Field {
	return []ent.Field{
		field.String("actor_user_id").Default("").Immutable(),
		field.String("action").NotEmpty().Immutable(),
		field.String("resource_type").NotEmpty().Immutable(),
		field.String("resource_id").Default("").Immutable(),
		field.Text("metadata_json").Default("{}").Immutable(),
		field.String("ip_hash").Default("").Immutable(),
		field.Time("created_at").
			Default(func() time.Time { return time.Now().UTC() }).
			Immutable(),
	}
}

func (OrgAuditEvent) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "created_at"),
		index.Fields("action"),
	}
}

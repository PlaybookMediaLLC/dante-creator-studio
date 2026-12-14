package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// SyncRecord stores monotonic delta-sync records (scripts, projects, brand kits) guarded by INV-17.
type SyncRecord struct {
	ent.Schema
}

func (SyncRecord) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
		TimeMixin{},
		SoftDeleteMixin{},
	}
}

func (SyncRecord) Fields() []ent.Field {
	return []ent.Field{
		field.String("workspace_id").NotEmpty().Immutable(),
		field.String("record_type").NotEmpty().Immutable(),
		field.String("record_id").NotEmpty().Immutable(),
		field.Int64("revision_seq").Default(1).Positive(),
		field.Text("payload_json").Default("{}"),
		field.String("device_id").Default(""),
		field.String("checksum").Default(""),
		field.Time("client_updated_at").
			Default(func() time.Time { return time.Now().UTC() }),
	}
}

func (SyncRecord) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("workspace_id", "record_type", "record_id").Unique(),
		index.Fields("workspace_id", "revision_seq"),
	}
}

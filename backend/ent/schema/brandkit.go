package schema

import (
	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// BrandKit stores one of up to 16 channel BrandKitProfiles (slots 0..15) per Organization.
type BrandKit struct {
	ent.Schema
}

func (BrandKit) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
		TimeMixin{},
		SoftDeleteMixin{},
	}
}

func (BrandKit) Fields() []ent.Field {
	return []ent.Field{
		field.Int("slot_index").Min(0).Max(15),
		field.String("name").NotEmpty(),
		field.Text("payload_json").Default("{}"),
	}
}

func (BrandKit) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "slot_index").Unique(),
	}
}

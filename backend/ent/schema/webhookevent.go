package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// WebhookEvent ensures idempotent processing of Stripe and Apple StoreKit 2 webhooks.
type WebhookEvent struct {
	ent.Schema
}

func (WebhookEvent) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
	}
}

func (WebhookEvent) Fields() []ent.Field {
	return []ent.Field{
		field.String("provider").NotEmpty().Immutable(),
		field.String("event_id").NotEmpty().Immutable(),
		field.String("event_type").Default(""),
		field.String("org_id").Default(""),
		field.Time("processed_at").
			Default(func() time.Time { return time.Now().UTC() }).
			Immutable(),
	}
}

func (WebhookEvent) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("provider", "event_id").Unique(),
	}
}

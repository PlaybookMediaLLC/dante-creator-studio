package schema

import (
	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// BillingAccount tracks an Organization's authoritative Stripe or StoreKit 2 subscription state.
type BillingAccount struct {
	ent.Schema
}

func (BillingAccount) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TimeMixin{},
	}
}

func (BillingAccount) Fields() []ent.Field {
	return []ent.Field{
		field.String("org_id").NotEmpty().Immutable().Unique(),
		field.String("plan_tier").Default("free"),
		field.String("status").Default("active"),
		field.Int("seat_limit").Default(1).Positive(),
		field.String("provider").Default("stripe"),
		field.String("external_sub_id").Default(""),
		field.String("stripe_customer_id").Default(""),
		field.String("stripe_subscription_id").Default(""),
		field.String("apple_original_tx_id").Default(""),
		field.String("billing_cycle").Default("none"),
		field.String("billing_email").Default(""),
		field.Bool("cancel_at_period_end").Default(false),
		field.Time("current_period_end").Optional().Nillable(),
		field.Time("renewal_notified_at").Optional().Nillable(),
	}
}

func (BillingAccount) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("stripe_customer_id"),
		index.Fields("stripe_subscription_id"),
		index.Fields("apple_original_tx_id"),
	}
}

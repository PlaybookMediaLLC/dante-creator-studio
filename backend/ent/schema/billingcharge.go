package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
)

// BillingCharge records verifiable subscription and renewal charges for 14-day self-serve refunds.
type BillingCharge struct {
	ent.Schema
}

func (BillingCharge) Mixin() []ent.Mixin {
	return []ent.Mixin{
		IDMixin{},
		TenantMixin{},
	}
}

func (BillingCharge) Fields() []ent.Field {
	return []ent.Field{
		field.String("provider").NotEmpty(),
		field.String("external_charge_id").NotEmpty().Unique(),
		field.Int64("amount_cents").NonNegative(),
		field.String("currency").Default("usd"),
		field.Bool("is_renewal").Default(false),
		field.String("billing_reason").Default(""),
		field.Time("charged_at"),
		field.Time("refunded_at").Optional().Nillable(),
		field.String("refund_id").Default(""),
		field.String("refund_reason").Default(""),
		field.Time("created_at").
			Default(func() time.Time { return time.Now().UTC() }).
			Immutable(),
	}
}

func (BillingCharge) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "charged_at"),
	}
}

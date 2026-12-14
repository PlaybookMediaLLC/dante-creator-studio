package schema

import (
	"time"

	"entgo.io/ent"
	"entgo.io/ent/dialect"
	"entgo.io/ent/dialect/entsql"
	"entgo.io/ent/schema"
	"entgo.io/ent/schema/field"
	"entgo.io/ent/schema/index"
	"github.com/google/uuid"
)

// AIUsageLedger enforces atomic reserve/commit/release anti-"AI casino" quota accounting.
// Its table name, columns, defaults, and unique key are aligned with PostgresQuotaStore
// and migrations/0001_initial_schema.sql.
type AIUsageLedger struct {
	ent.Schema
}

func (AIUsageLedger) Annotations() []schema.Annotation {
	return []schema.Annotation{
		entsql.Annotation{Table: "ai_usage_ledger"},
	}
}

func (AIUsageLedger) Mixin() []ent.Mixin {
	return []ent.Mixin{
		TenantMixin{},
	}
}

func (AIUsageLedger) Fields() []ent.Field {
	return []ent.Field{
		field.String("id").
			DefaultFunc(uuid.NewString).
			NotEmpty().
			Immutable().
			Annotations(entsql.DefaultExprs(map[string]string{
				dialect.Postgres: "gen_random_uuid()::text",
				dialect.SQLite:   "(lower(hex(randomblob(16))))",
			})),
		field.String("user_id").Optional().Nillable(),
		field.Enum("kind").Values("generate", "image"),
		field.String("billing_period").NotEmpty(),
		field.String("idempotency_key").NotEmpty(),
		field.String("request_hash").NotEmpty(),
		field.Enum("state").Values("pending", "committed", "released").Default("pending"),
		field.Int("units_charged").Default(0).NonNegative(),
		field.Int("http_status").Default(0).NonNegative(),
		field.String("model_id").Default(""),
		field.Time("created_at").
			Default(func() time.Time { return time.Now().UTC() }).
			Immutable().
			Annotations(entsql.DefaultExpr("CURRENT_TIMESTAMP")),
		field.Time("updated_at").
			Default(func() time.Time { return time.Now().UTC() }).
			UpdateDefault(func() time.Time { return time.Now().UTC() }).
			Annotations(entsql.DefaultExpr("CURRENT_TIMESTAMP")),
	}
}

func (AIUsageLedger) Indexes() []ent.Index {
	return []ent.Index{
		index.Fields("org_id", "kind", "idempotency_key").Unique(),
		index.Fields("org_id", "billing_period", "kind", "state"),
		index.Fields("state", "created_at"),
	}
}

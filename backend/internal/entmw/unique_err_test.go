// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"testing"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"
	"github.com/jackc/pgx/v5/pgconn"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
)

func TestIsUniqueConstraintErrStrict(t *testing.T) {
	if !isUniqueConstraintErr(&pgconn.PgError{Code: "23505"}) {
		t.Fatal("expected Postgres SQLSTATE 23505 to match isUniqueConstraintErr")
	}
	if !isUniqueConstraintErr(fmt.Errorf("wrap: %w", &pgconn.PgError{Code: "23505"})) {
		t.Fatal("expected wrapped Postgres SQLSTATE 23505 to match isUniqueConstraintErr")
	}
	if !isUniqueConstraintErr(errors.New("constraint failed: UNIQUE constraint failed: billing_accounts.org_id (2067)")) {
		t.Fatal("expected SQLite UNIQUE constraint failed to match isUniqueConstraintErr")
	}

	nonUnique := []error{
		nil,
		&pgconn.PgError{Code: "23503"}, // foreign_key_violation
		&pgconn.PgError{Code: "23502"}, // not_null_violation
		&pgconn.PgError{Code: "23514"}, // check_violation
		errors.New("FOREIGN KEY constraint failed"),
		errors.New("NOT NULL constraint failed: billing_accounts.org_id"),
		errors.New("CHECK constraint failed"),
	}
	for _, err := range nonUnique {
		if isUniqueConstraintErr(err) {
			t.Fatalf("did NOT expect %v to match isUniqueConstraintErr", err)
		}
	}
}

func TestIsPostgresClientDoesNotPoisonCacheOnCanceledContext(t *testing.T) {
	sqlDB, err := sql.Open("sqlite", "file:ent_dialect_probe_test?mode=memory&cache=shared")
	if err != nil {
		t.Fatalf("sql.Open sqlite: %v", err)
	}
	defer func() { _ = sqlDB.Close() }()

	// Construct a non-factory Ent client so clientDialects does NOT already hold an entry.
	drv := entsql.OpenDB(dialect.SQLite, sqlDB)
	client := ent.NewClient(ent.Driver(drv))
	defer func() { _ = client.Close() }()

	canceledCtx, cancel := context.WithCancel(context.Background())
	cancel()

	if isPG := isPostgresClient(canceledCtx, client); isPG {
		t.Fatal("expected canceled ctx probe on SQLite client to return false, not poison cache with Postgres")
	}
	if _, cached := clientDialects.Load(client); cached {
		t.Fatal("expected canceled ctx probe to NEVER populate clientDialects cache")
	}

	// Live context probe detects SQLite and caches dialect.SQLite.
	if isPG := isPostgresClient(context.Background(), client); isPG {
		t.Fatal("expected live ctx probe on SQLite client to return false")
	}
	v, cached := clientDialects.Load(client)
	if !cached || v != dialect.SQLite {
		t.Fatalf("expected dialect.SQLite cached after live probe, got cached=%v val=%v", cached, v)
	}
}

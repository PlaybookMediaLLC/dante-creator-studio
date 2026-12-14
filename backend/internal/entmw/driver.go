// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

package entmw

import (
	"context"
	"database/sql"
	"errors"
	"fmt"
	"strings"
	"sync"
	"time"

	"entgo.io/ent/dialect"
	entsql "entgo.io/ent/dialect/sql"
	"entgo.io/ent/dialect/sql/schema"
	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgconn"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"
	_ "modernc.org/sqlite"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/ent/migrate"
)

var clientDialects sync.Map // map[*ent.Client]string

func registerClientDialect(client *ent.Client, d string) {
	if client != nil && d != "" {
		clientDialects.Store(client, d)
	}
}

func isPostgresClient(ctx context.Context, client *ent.Client) bool {
	if client == nil {
		return false
	}
	if v, ok := clientDialects.Load(client); ok {
		return v == dialect.Postgres
	}
	// Never poison the dialect cache if the caller's context is already canceled/expired;
	// probe with a fresh bounded background context and cache only positive confirmations.
	if ctx != nil && ctx.Err() != nil {
		return false
	}
	probeCtx, cancel := context.WithTimeout(context.Background(), 2*time.Second)
	defer cancel()

	rows, err := client.QueryContext(probeCtx, "SELECT sqlite_version()")
	if err == nil {
		_ = rows.Close()
		clientDialects.Store(client, dialect.SQLite)
		return false
	}
	if probeCtx.Err() != nil || errors.Is(err, context.Canceled) || errors.Is(err, context.DeadlineExceeded) {
		return false
	}

	pgRows, pgErr := client.QueryContext(probeCtx, "SELECT current_setting('server_version_num')")
	if pgErr == nil {
		_ = pgRows.Close()
		clientDialects.Store(client, dialect.Postgres)
		return true
	}
	// Do not cache transient/connectivity/canceled probe failures.
	return false
}

// isUniqueConstraintErr strictly matches PostgreSQL SQLSTATE 23505 (unique_violation)
// and SQLite UNIQUE constraint failures, never broad FK/CHECK/NOT NULL constraint errors.
func isUniqueConstraintErr(err error) bool {
	if err == nil {
		return false
	}
	var pgErr *pgconn.PgError
	if errors.As(err, &pgErr) {
		return pgErr.Code == "23505"
	}
	return strings.Contains(err.Error(), "UNIQUE constraint failed")
}

// OpenSQLiteMemory opens a race-free, isolated in-memory SQLite Ent client backed by
// pure-Go modernc.org/sqlite and runs auto-migration for all schemas.
func OpenSQLiteMemory(ctx context.Context) (*ent.Client, error) {
	id := strings.ReplaceAll(uuid.NewString(), "-", "")
	dsn := fmt.Sprintf(
		"file:ent_%s?mode=memory&cache=shared&_pragma=foreign_keys(1)&_pragma=busy_timeout(5000)",
		id,
	)

	sqlDB, err := sql.Open("sqlite", dsn)
	if err != nil {
		return nil, fmt.Errorf("open sqlite memory db: %w", err)
	}
	// Single connection eliminates SQLITE_BUSY races on shared in-memory DBs under -race.
	sqlDB.SetMaxOpenConns(1)
	sqlDB.SetMaxIdleConns(1)

	drv := entsql.OpenDB(dialect.SQLite, sqlDB)
	client := ent.NewClient(ent.Driver(drv))
	registerClientDialect(client, dialect.SQLite)
	if err := migrate.Create(ctx, client.Schema, deduplicatedSchemaTables()); err != nil {
		_ = client.Close()
		return nil, fmt.Errorf("create ent sqlite schema: %w", err)
	}
	return client, nil
}

// deduplicatedSchemaTables returns a safe copy of migrate.Tables where any duplicate
// index name on the same table (e.g. TenantMixin org_id index + Unique org_id index)
// collapses to the stricter unique index without mutating global migrate.Tables.
func deduplicatedSchemaTables() []*schema.Table {
	out := make([]*schema.Table, len(migrate.Tables))
	for i, tbl := range migrate.Tables {
		if len(tbl.Indexes) <= 1 {
			out[i] = tbl
			continue
		}
		seen := make(map[string]int, len(tbl.Indexes))
		dedup := make([]*schema.Index, 0, len(tbl.Indexes))
		hasDup := false
		for _, idx := range tbl.Indexes {
			if pos, exists := seen[idx.Name]; exists {
				hasDup = true
				if idx.Unique && !dedup[pos].Unique {
					dedup[pos] = idx
				}
				continue
			}
			seen[idx.Name] = len(dedup)
			dedup = append(dedup, idx)
		}
		if !hasDup {
			out[i] = tbl
			continue
		}
		cloned := *tbl
		cloned.Indexes = dedup
		out[i] = &cloned
	}
	return out
}

// OpenPostgresPool wraps an existing pgx/v5 connection pool in an Ent client.
func OpenPostgresPool(ctx context.Context, pool *pgxpool.Pool) (*ent.Client, error) {
	if pool == nil {
		return nil, errors.New("entmw: pgxpool.Pool is required")
	}
	if ctx != nil {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	sqlDB := stdlib.OpenDBFromPool(pool)
	return OpenPostgresDB(ctx, sqlDB)
}

// OpenPostgresDB wraps an existing PostgreSQL *sql.DB (e.g. from stdlib.OpenDBFromPool)
// in an Ent client so callers can share a single *sql.DB adapter across Ent and raw SQL stores.
func OpenPostgresDB(ctx context.Context, sqlDB *sql.DB) (*ent.Client, error) {
	if sqlDB == nil {
		return nil, errors.New("entmw: sql.DB is required")
	}
	if ctx != nil {
		if err := ctx.Err(); err != nil {
			return nil, err
		}
	}
	drv := entsql.OpenDB(dialect.Postgres, sqlDB)
	client := ent.NewClient(ent.Driver(drv))
	registerClientDialect(client, dialect.Postgres)
	return client, nil
}

// WithReadOnlyTx executes fn inside a read-only Ent transaction for snapshot-consistent reads.
func WithReadOnlyTx(ctx context.Context, client *ent.Client, fn func(tx *ent.Tx) error) (err error) {
	if client == nil {
		return errors.New("entmw: ent.Client is required")
	}
	if fn == nil {
		return errors.New("entmw: transaction callback is required")
	}

	var tx *ent.Tx
	if isPostgresClient(ctx, client) {
		tx, err = client.BeginTx(ctx, &sql.TxOptions{
			Isolation: sql.LevelRepeatableRead,
			ReadOnly:  true,
		})
	} else {
		tx, err = client.BeginTx(ctx, &sql.TxOptions{ReadOnly: true})
	}
	if err != nil {
		return fmt.Errorf("begin read-only ent tx: %w", err)
	}

	defer func() {
		if r := recover(); r != nil {
			_ = tx.Rollback()
			panic(r)
		}
		if err != nil {
			if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
				err = fmt.Errorf("%w (rollback error: %v)", err, rbErr)
			}
		}
	}()

	if err = fn(tx); err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return fmt.Errorf("commit read-only ent tx: %w", err)
	}
	return nil
}

// WithTx executes fn inside an ACID Ent transaction, rolling back cleanly on error or panic.
func WithTx(ctx context.Context, client *ent.Client, fn func(tx *ent.Tx) error) (err error) {
	if client == nil {
		return errors.New("entmw: ent.Client is required")
	}
	if fn == nil {
		return errors.New("entmw: transaction callback is required")
	}

	tx, err := client.Tx(ctx)
	if err != nil {
		return fmt.Errorf("begin ent tx: %w", err)
	}

	defer func() {
		if r := recover(); r != nil {
			_ = tx.Rollback()
			panic(r)
		}
		if err != nil {
			if rbErr := tx.Rollback(); rbErr != nil && !errors.Is(rbErr, sql.ErrTxDone) {
				err = fmt.Errorf("%w (rollback error: %v)", err, rbErr)
			}
		}
	}()

	if err = fn(tx); err != nil {
		return err
	}
	if err = tx.Commit(); err != nil {
		return fmt.Errorf("commit ent tx: %w", err)
	}
	return nil
}

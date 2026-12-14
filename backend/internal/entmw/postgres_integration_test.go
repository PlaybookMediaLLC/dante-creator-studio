// Copyright 2026 Playbook Media LLC.
// SPDX-License-Identifier: Apache-2.0

//go:build postgres_integration

package entmw_test

import (
	"context"
	"encoding/json"
	"errors"
	"fmt"
	"os"
	"sync"
	"testing"
	"time"

	"github.com/google/uuid"
	"github.com/jackc/pgx/v5/pgxpool"
	"github.com/jackc/pgx/v5/stdlib"

	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/aiproxy"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/auth"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/billing"
	"github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/entmw"
	dantesync "github.com/PlaybookMediaLLC/dante-creator-studio/backend/internal/sync"
)

func TestPostgres16EntSchemaQuotaBillingAndSyncIntegration(t *testing.T) {
	dbURL := os.Getenv("DANTE_TEST_DATABASE_URL")
	if dbURL == "" {
		t.Fatal("DANTE_TEST_DATABASE_URL must be set when running -tags=postgres_integration")
	}

	ctx, cancel := context.WithTimeout(context.Background(), 30*time.Second)
	defer cancel()

	cfg, err := pgxpool.ParseConfig(dbURL)
	if err != nil {
		t.Fatalf("pgxpool.ParseConfig: %v", err)
	}
	pool, err := pgxpool.NewWithConfig(ctx, cfg)
	if err != nil {
		t.Fatalf("pgxpool.NewWithConfig: %v", err)
	}
	defer pool.Close()

	sqlDB := stdlib.OpenDBFromPool(pool)
	client, err := entmw.OpenPostgresDB(ctx, sqlDB)
	if err != nil {
		_ = sqlDB.Close()
		t.Fatalf("OpenPostgresDB: %v", err)
	}
	defer func() { _ = client.Close() }()

	if err := client.Schema.Create(ctx); err != nil {
		t.Fatalf("Ent Schema.Create on Postgres 16: %v", err)
	}
	entmw.InstallAll(client, entmw.Config{})

	// 1. Verify PostgresQuotaStore works directly against Ent-migrated ai_usage_ledger table.
	quotaStore := aiproxy.NewPostgresQuotaStoreFromStdDB(sqlDB)
	orgID := uuid.NewString()
	now := time.Now().UTC().Truncate(time.Microsecond)
	res, err := quotaStore.ReserveUnit(ctx, aiproxy.UsageLedgerEntry{
		OrgID:          orgID,
		Kind:           aiproxy.KindGenerate,
		IdempotencyKey: "pg-idem-" + uuid.NewString(),
		UserID:         uuid.NewString(),
		ModelID:        "gemini-2.5-flash",
		RequestHash:    "sha256-test",
		BillingPeriod:  aiproxy.CurrentBillingPeriod(now),
		CreatedAt:      now,
	}, 25)
	if err != nil || res.Status != aiproxy.ReservationReserved {
		t.Fatalf("PostgresQuotaStore.ReserveUnit failed against Ent schema: res=%+v err=%v", res, err)
	}
	if used, err := quotaStore.SumActiveUnits(ctx, orgID, aiproxy.CurrentBillingPeriod(now), aiproxy.KindGenerate); err != nil || used != 1 {
		t.Fatalf("SumActiveUnits: used=%d err=%v", used, err)
	}

	// 2. Verify concurrent first-insert UpsertOrgBilling serializes cleanly via pg_advisory_xact_lock.
	billingStore := entmw.NewEntBillingStore(client)
	billOrgID := uuid.NewString()
	const workers = 6
	var wg sync.WaitGroup
	for i := range workers {
		wg.Add(1)
		go func(idx int) {
			defer wg.Done()
			if err := billingStore.UpsertOrgBilling(ctx, &billing.OrgBillingState{
				OrgID:                billOrgID,
				PlanTier:             billing.TierStudio,
				SeatLimit:            10,
				Provider:             billing.ProviderStripe,
				StripeCustomerID:     fmt.Sprintf("cus_pg_%s", billOrgID),
				StripeSubscriptionID: fmt.Sprintf("sub_pg_%s", billOrgID),
				BillingStatus:        billing.StatusActive,
				BillingCycle:         billing.CycleAnnual,
				UpdatedAt:            now.Add(time.Duration(idx) * time.Millisecond),
			}); err != nil {
				t.Errorf("concurrent UpsertOrgBilling %d: %v", idx, err)
			}
		}(i)
	}
	wg.Wait()

	// Verify duplicate MarkChargeRefunded fails with ErrAlreadyRefunded on Postgres.
	chargeID := "ch_pg_" + uuid.NewString()
	if err := billingStore.RecordCharge(ctx, &billing.BillingCharge{
		ChargeID:      chargeID,
		OrgID:         billOrgID,
		BillingReason: "subscription_cycle",
		AmountCents:   29900,
		Currency:      "usd",
		ChargedAt:     now.Add(-time.Hour),
	}); err != nil {
		t.Fatalf("RecordCharge: %v", err)
	}
	if err := billingStore.MarkChargeRefunded(ctx, chargeID, now, "pg_test"); err != nil {
		t.Fatalf("MarkChargeRefunded: %v", err)
	}
	if err := billingStore.MarkChargeRefunded(ctx, chargeID, now, "dup"); !errors.Is(err, billing.ErrAlreadyRefunded) {
		t.Fatalf("expected ErrAlreadyRefunded on Postgres, got %v", err)
	}

	// 3. Verify EntSyncStore concurrent pushes on a virtual workspace serialize via pg_advisory_xact_lock.
	syncOrgID, syncWSID := seedOrgAndWorkspace(t, client, "pg-sync-"+uuid.NewString()[:6], false)
	syncCtx := entmw.WithPrincipal(ctx, entmw.Principal{
		UserID:      "u-pg-sync",
		OrgID:       syncOrgID,
		WorkspaceID: syncWSID,
		Role:        auth.RoleCreator,
	})
	syncStore := entmw.NewEntSyncStore(client)
	var swg sync.WaitGroup
	for i := range workers {
		swg.Add(1)
		go func(idx int) {
			defer swg.Done()
			if _, err := syncStore.Push(syncCtx, syncWSID, []dantesync.Record{
				{
					ID:        fmt.Sprintf("pg-rec-%d", idx),
					Kind:      "script",
					Payload:   json.RawMessage(fmt.Sprintf(`{"idx":%d}`, idx)),
					UpdatedAt: now.Add(time.Duration(idx) * time.Second),
					DeviceID:  "dev-pg",
				},
			}); err != nil {
				t.Errorf("concurrent Postgres Push %d: %v", idx, err)
			}
		}(i)
	}
	swg.Wait()

	recs, nextSeq, hasMore, err := syncStore.Pull(syncCtx, syncWSID, 0, 50)
	if err != nil || hasMore || len(recs) != workers || nextSeq != int64(workers) {
		t.Fatalf("unexpected Postgres Pull result: len=%d nextSeq=%d hasMore=%v err=%v", len(recs), nextSeq, hasMore, err)
	}
}

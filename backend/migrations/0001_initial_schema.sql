-- Copyright 2026 Playbook Media LLC.
-- SPDX-License-Identifier: Apache-2.0
--
-- Migration: 0001_initial_schema.sql
-- Target: PostgreSQL 16+
-- Description: Initial multi-tenant schema for Dante Cloud SaaS backend,
--              100% aligned with backend/ent/migrate/schema.go (all 15 Ent tables)
--              plus the append-only trigger on org_audit_events.

BEGIN;

CREATE EXTENSION IF NOT EXISTS pgcrypto;

-- ---------------------------------------------------------------------------
-- 1. Identity, Organizations, Workspaces, RBAC, Invites, Brand Kits & Audit
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS users (
    id CHARACTER VARYING PRIMARY KEY,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    email CHARACTER VARYING NOT NULL UNIQUE,
    display_name CHARACTER VARYING NOT NULL DEFAULT '',
    avatar_url CHARACTER VARYING NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS organizations (
    id CHARACTER VARYING PRIMARY KEY,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    slug CHARACTER VARYING NOT NULL UNIQUE,
    name CHARACTER VARYING NOT NULL,
    plan_tier CHARACTER VARYING NOT NULL DEFAULT 'free',
    seat_limit BIGINT NOT NULL DEFAULT 1,
    enforce_local_only_media BOOLEAN NOT NULL DEFAULT FALSE,
    allow_hosted_ai BOOLEAN NOT NULL DEFAULT TRUE,
    sso_enforced BOOLEAN NOT NULL DEFAULT FALSE,
    require_mfa BOOLEAN NOT NULL DEFAULT FALSE,
    stripe_customer_id CHARACTER VARYING NOT NULL DEFAULT ''
);

CREATE TABLE IF NOT EXISTS workspaces (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    deleted_at TIMESTAMPTZ NULL,
    name CHARACTER VARYING NOT NULL,
    slug CHARACTER VARYING NOT NULL
);

CREATE INDEX IF NOT EXISTS workspace_org_id
    ON workspaces (org_id);
CREATE INDEX IF NOT EXISTS workspace_deleted_at
    ON workspaces (deleted_at);
CREATE UNIQUE INDEX IF NOT EXISTS workspace_org_id_slug
    ON workspaces (org_id, slug);

CREATE TABLE IF NOT EXISTS org_members (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    user_id CHARACTER VARYING NOT NULL,
    role CHARACTER VARYING NOT NULL DEFAULT 'creator'
);

CREATE INDEX IF NOT EXISTS orgmember_org_id
    ON org_members (org_id);
CREATE UNIQUE INDEX IF NOT EXISTS orgmember_org_id_user_id
    ON org_members (org_id, user_id);
CREATE INDEX IF NOT EXISTS orgmember_user_id
    ON org_members (user_id);

CREATE TABLE IF NOT EXISTS org_invites (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    email CHARACTER VARYING NOT NULL,
    role CHARACTER VARYING NOT NULL DEFAULT 'editor',
    token_hash CHARACTER VARYING NOT NULL UNIQUE,
    invited_by CHARACTER VARYING NOT NULL,
    expires_at TIMESTAMPTZ NOT NULL,
    accepted_at TIMESTAMPTZ NULL,
    created_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS orginvite_org_id
    ON org_invites (org_id);
CREATE INDEX IF NOT EXISTS orginvite_org_id_email
    ON org_invites (org_id, email);

CREATE TABLE IF NOT EXISTS brand_kits (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    deleted_at TIMESTAMPTZ NULL,
    slot_index BIGINT NOT NULL,
    name CHARACTER VARYING NOT NULL,
    payload_json TEXT NOT NULL DEFAULT '{}'
);

CREATE INDEX IF NOT EXISTS brandkit_org_id
    ON brand_kits (org_id);
CREATE INDEX IF NOT EXISTS brandkit_deleted_at
    ON brand_kits (deleted_at);
CREATE UNIQUE INDEX IF NOT EXISTS brandkit_org_id_slot_index
    ON brand_kits (org_id, slot_index);

-- Append-only compliance audit log.
CREATE TABLE IF NOT EXISTS org_audit_events (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    actor_user_id CHARACTER VARYING NOT NULL DEFAULT '',
    action CHARACTER VARYING NOT NULL,
    resource_type CHARACTER VARYING NOT NULL,
    resource_id CHARACTER VARYING NOT NULL DEFAULT '',
    metadata_json TEXT NOT NULL DEFAULT '{}',
    ip_hash CHARACTER VARYING NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS orgauditevent_org_id
    ON org_audit_events (org_id);
CREATE INDEX IF NOT EXISTS orgauditevent_org_id_created_at
    ON org_audit_events (org_id, created_at);
CREATE INDEX IF NOT EXISTS orgauditevent_action
    ON org_audit_events (action);

CREATE OR REPLACE FUNCTION prevent_org_audit_event_mutation()
RETURNS TRIGGER
LANGUAGE plpgsql
AS $$
BEGIN
    RAISE EXCEPTION 'org_audit_events is append-only; % is not permitted', TG_OP;
END;
$$;

DROP TRIGGER IF EXISTS trg_org_audit_events_append_only ON org_audit_events;
CREATE TRIGGER trg_org_audit_events_append_only
    BEFORE UPDATE OR DELETE ON org_audit_events
    FOR EACH ROW
    EXECUTE FUNCTION prevent_org_audit_event_mutation();

-- ---------------------------------------------------------------------------
-- 2. Anti-Dark-Pattern Billing (Accounts, Charges & Idempotent Webhook Events)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS billing_accounts (
    id CHARACTER VARYING PRIMARY KEY,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    org_id CHARACTER VARYING NOT NULL UNIQUE,
    plan_tier CHARACTER VARYING NOT NULL DEFAULT 'free',
    status CHARACTER VARYING NOT NULL DEFAULT 'active',
    seat_limit BIGINT NOT NULL DEFAULT 1,
    provider CHARACTER VARYING NOT NULL DEFAULT 'stripe',
    external_sub_id CHARACTER VARYING NOT NULL DEFAULT '',
    stripe_customer_id CHARACTER VARYING NOT NULL DEFAULT '',
    stripe_subscription_id CHARACTER VARYING NOT NULL DEFAULT '',
    apple_original_tx_id CHARACTER VARYING NOT NULL DEFAULT '',
    billing_cycle CHARACTER VARYING NOT NULL DEFAULT 'none',
    billing_email CHARACTER VARYING NOT NULL DEFAULT '',
    cancel_at_period_end BOOLEAN NOT NULL DEFAULT FALSE,
    current_period_end TIMESTAMPTZ NULL,
    renewal_notified_at TIMESTAMPTZ NULL
);

CREATE INDEX IF NOT EXISTS billingaccount_stripe_customer_id
    ON billing_accounts (stripe_customer_id);
CREATE INDEX IF NOT EXISTS billingaccount_stripe_subscription_id
    ON billing_accounts (stripe_subscription_id);
CREATE INDEX IF NOT EXISTS billingaccount_apple_original_tx_id
    ON billing_accounts (apple_original_tx_id);

CREATE TABLE IF NOT EXISTS billing_charges (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    provider CHARACTER VARYING NOT NULL,
    external_charge_id CHARACTER VARYING NOT NULL UNIQUE,
    amount_cents BIGINT NOT NULL,
    currency CHARACTER VARYING NOT NULL DEFAULT 'usd',
    is_renewal BOOLEAN NOT NULL DEFAULT FALSE,
    billing_reason CHARACTER VARYING NOT NULL DEFAULT '',
    charged_at TIMESTAMPTZ NOT NULL,
    refunded_at TIMESTAMPTZ NULL,
    refund_id CHARACTER VARYING NOT NULL DEFAULT '',
    refund_reason CHARACTER VARYING NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS billingcharge_org_id
    ON billing_charges (org_id);
CREATE INDEX IF NOT EXISTS billingcharge_org_id_charged_at
    ON billing_charges (org_id, charged_at);

CREATE TABLE IF NOT EXISTS webhook_events (
    id CHARACTER VARYING PRIMARY KEY,
    provider CHARACTER VARYING NOT NULL,
    event_id CHARACTER VARYING NOT NULL,
    event_type CHARACTER VARYING NOT NULL DEFAULT '',
    org_id CHARACTER VARYING NOT NULL DEFAULT '',
    processed_at TIMESTAMPTZ NOT NULL
);

CREATE UNIQUE INDEX IF NOT EXISTS webhookevent_provider_event_id
    ON webhook_events (provider, event_id);

-- ---------------------------------------------------------------------------
-- 3. ACID AI Usage Quota Ledger (Zero-Charge Errors & Stale Pending Reaper)
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS ai_usage_ledger (
    id CHARACTER VARYING PRIMARY KEY DEFAULT gen_random_uuid()::text,
    org_id CHARACTER VARYING NOT NULL,
    user_id CHARACTER VARYING NULL,
    kind CHARACTER VARYING NOT NULL,
    billing_period CHARACTER VARYING NOT NULL,
    idempotency_key CHARACTER VARYING NOT NULL,
    request_hash CHARACTER VARYING NOT NULL,
    state CHARACTER VARYING NOT NULL DEFAULT 'pending',
    units_charged BIGINT NOT NULL DEFAULT 0,
    http_status BIGINT NOT NULL DEFAULT 0,
    model_id CHARACTER VARYING NOT NULL DEFAULT '',
    created_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP,
    updated_at TIMESTAMPTZ NOT NULL DEFAULT CURRENT_TIMESTAMP
);

CREATE INDEX IF NOT EXISTS aiusageledger_org_id
    ON ai_usage_ledger (org_id);
CREATE UNIQUE INDEX IF NOT EXISTS aiusageledger_org_id_kind_idempotency_key
    ON ai_usage_ledger (org_id, kind, idempotency_key);
CREATE INDEX IF NOT EXISTS aiusageledger_org_id_billing_period_kind_state
    ON ai_usage_ledger (org_id, billing_period, kind, state);
CREATE INDEX IF NOT EXISTS aiusageledger_state_created_at
    ON ai_usage_ledger (state, created_at);

-- ---------------------------------------------------------------------------
-- 4. Delta Sync (INV-17 Secret-Free Records), Approvals & Editor Handoffs
-- ---------------------------------------------------------------------------

CREATE TABLE IF NOT EXISTS sync_records (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    deleted_at TIMESTAMPTZ NULL,
    workspace_id CHARACTER VARYING NOT NULL,
    record_type CHARACTER VARYING NOT NULL,
    record_id CHARACTER VARYING NOT NULL,
    revision_seq BIGINT NOT NULL DEFAULT 1,
    payload_json TEXT NOT NULL DEFAULT '{}',
    device_id CHARACTER VARYING NOT NULL DEFAULT '',
    checksum CHARACTER VARYING NOT NULL DEFAULT '',
    client_updated_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS syncrecord_org_id
    ON sync_records (org_id);
CREATE INDEX IF NOT EXISTS syncrecord_deleted_at
    ON sync_records (deleted_at);
CREATE UNIQUE INDEX IF NOT EXISTS syncrecord_workspace_id_record_type_record_id
    ON sync_records (workspace_id, record_type, record_id);
CREATE INDEX IF NOT EXISTS syncrecord_workspace_id_revision_seq
    ON sync_records (workspace_id, revision_seq);

CREATE TABLE IF NOT EXISTS approval_reviews (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    workspace_id CHARACTER VARYING NOT NULL,
    creator_id CHARACTER VARYING NOT NULL DEFAULT '',
    creator_name CHARACTER VARYING NOT NULL DEFAULT '',
    script_id CHARACTER VARYING NOT NULL,
    script_title CHARACTER VARYING NOT NULL,
    script_body TEXT NOT NULL DEFAULT '',
    script_version BIGINT NOT NULL DEFAULT 0,
    paragraphs_json TEXT NOT NULL DEFAULT '[]',
    metadata_json TEXT NOT NULL DEFAULT '{}',
    script_sha256 CHARACTER VARYING NOT NULL,
    token_hash CHARACTER VARYING NOT NULL UNIQUE,
    locked BOOLEAN NOT NULL DEFAULT FALSE,
    locked_revision_hash CHARACTER VARYING NOT NULL DEFAULT '',
    approved_by CHARACTER VARYING NOT NULL DEFAULT '',
    approved_by_email CHARACTER VARYING NULL DEFAULT '',
    locked_by_role CHARACTER VARYING NOT NULL DEFAULT '',
    approved_at TIMESTAMPTZ NULL,
    certificate_id CHARACTER VARYING NOT NULL DEFAULT '',
    expires_at TIMESTAMPTZ NOT NULL,
    revoked_at TIMESTAMPTZ NULL
);

CREATE INDEX IF NOT EXISTS approvalreview_org_id
    ON approval_reviews (org_id);
CREATE INDEX IF NOT EXISTS approvalreview_org_id_workspace_id
    ON approval_reviews (org_id, workspace_id);

CREATE TABLE IF NOT EXISTS review_comments (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    review_id CHARACTER VARYING NOT NULL,
    author_name CHARACTER VARYING NOT NULL,
    author_role CHARACTER VARYING NOT NULL DEFAULT 'client',
    paragraph_index BIGINT NULL,
    gate_key CHARACTER VARYING NULL DEFAULT '',
    body TEXT NOT NULL,
    created_at TIMESTAMPTZ NOT NULL
);

CREATE INDEX IF NOT EXISTS reviewcomment_org_id
    ON review_comments (org_id);
CREATE INDEX IF NOT EXISTS reviewcomment_review_id_created_at
    ON review_comments (review_id, created_at);

CREATE TABLE IF NOT EXISTS handoff_packs (
    id CHARACTER VARYING PRIMARY KEY,
    org_id CHARACTER VARYING NOT NULL,
    created_at TIMESTAMPTZ NOT NULL,
    updated_at TIMESTAMPTZ NOT NULL,
    workspace_id CHARACTER VARYING NOT NULL,
    creator_id CHARACTER VARYING NOT NULL DEFAULT '',
    script_id CHARACTER VARYING NOT NULL,
    title CHARACTER VARYING NOT NULL,
    take_id CHARACTER VARYING NOT NULL DEFAULT '',
    token_hash CHARACTER VARYING NOT NULL UNIQUE,
    files_json TEXT NOT NULL DEFAULT '[]',
    r2_assets_json TEXT NOT NULL DEFAULT '[]',
    total_inline_bytes BIGINT NOT NULL DEFAULT 0,
    expires_at TIMESTAMPTZ NOT NULL,
    revoked_at TIMESTAMPTZ NULL
);

CREATE INDEX IF NOT EXISTS handoffpack_org_id
    ON handoff_packs (org_id);
CREATE INDEX IF NOT EXISTS handoffpack_org_id_workspace_id
    ON handoff_packs (org_id, workspace_id);

COMMIT;

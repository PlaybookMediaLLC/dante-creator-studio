-- Dante Cloud SaaS Core Schema (Cloudflare D1 / SQLite)
-- Strictly preserves INV-17: zero upstream API keys or raw Keychain secrets are persisted.

CREATE TABLE IF NOT EXISTS users (
  id TEXT PRIMARY KEY,
  email TEXT UNIQUE NOT NULL,
  display_name TEXT NOT NULL,
  auth_provider TEXT NOT NULL DEFAULT 'apple',
  stripe_customer_id TEXT UNIQUE,
  apple_original_tx_id TEXT UNIQUE,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS workspaces (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  owner_user_id TEXT NOT NULL REFERENCES users(id),
  plan_tier TEXT NOT NULL DEFAULT 'free',
  seat_limit INTEGER NOT NULL DEFAULT 1,
  enforce_local_only_media INTEGER NOT NULL DEFAULT 0,
  billing_status TEXT NOT NULL DEFAULT 'active',
  current_period_end INTEGER,
  renewal_reminder_sent_at INTEGER,
  created_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS workspace_members (
  workspace_id TEXT NOT NULL REFERENCES workspaces(id),
  user_id TEXT NOT NULL REFERENCES users(id),
  role TEXT NOT NULL,
  PRIMARY KEY (workspace_id, user_id)
);

-- Anti-"AI Casino" idempotent quota ledger:
-- Primary key is strictly scoped to (workspace_id, kind, idempotency_key) with a SHA-256
-- request_hash to prevent cross-tenant collision and replay tampering.
-- Upstream 429/5xx, timeouts, or empty/blocked Gemini candidates settle at units_charged = 0.
CREATE TABLE IF NOT EXISTS ai_usage_ledger (
  workspace_id TEXT NOT NULL,
  kind TEXT NOT NULL,
  idempotency_key TEXT NOT NULL,
  user_id TEXT NOT NULL,
  model_id TEXT NOT NULL,
  request_hash TEXT NOT NULL,
  state TEXT NOT NULL DEFAULT 'pending', -- 'pending' | 'committed' | 'released'
  units_charged INTEGER NOT NULL,
  http_status INTEGER NOT NULL,
  billing_period TEXT NOT NULL,
  created_at INTEGER NOT NULL,
  PRIMARY KEY (workspace_id, kind, idempotency_key)
);
CREATE INDEX IF NOT EXISTS idx_ai_usage_workspace_period
  ON ai_usage_ledger(workspace_id, billing_period, kind, state);

-- Cryptographic Client Approval Links (mirrors ScriptPublishingBundle + RevisionLockStatus)
CREATE TABLE IF NOT EXISTS approval_links (
  token_hash TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL,
  script_id TEXT NOT NULL,
  script_title TEXT NOT NULL,
  script_text TEXT NOT NULL,
  working_title TEXT NOT NULL,
  snapshot_hash TEXT NOT NULL,
  gates_json TEXT NOT NULL,
  title_variants_json TEXT NOT NULL,
  brand_kit_name TEXT,
  status TEXT NOT NULL DEFAULT 'open',
  approved_by_name TEXT,
  approved_by_email TEXT,
  approved_at INTEGER,
  approved_ip_hash TEXT,
  expires_at INTEGER,
  created_at INTEGER NOT NULL,
  updated_at INTEGER NOT NULL
);

CREATE TABLE IF NOT EXISTS approval_comments (
  id TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL REFERENCES approval_links(token_hash) ON DELETE CASCADE,
  author_name TEXT NOT NULL,
  author_role TEXT NOT NULL,
  paragraph_index INTEGER,
  gate_key TEXT,
  body TEXT NOT NULL,
  resolved_at INTEGER,
  created_at INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_approval_comments_token
  ON approval_comments(token_hash, created_at);

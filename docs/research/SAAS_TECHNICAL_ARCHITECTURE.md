# Dante Cloud: Codebase-Grounded SaaS Technical Architecture

**Target Stack:** Swift 6 (`Textream/Shared`, `Textream`, `TextreamiOS`) + TanStack Start / React 19 on Cloudflare Workers (`web/` at `creators.usedante.app`)  
**Companion Strategy:** [`SAAS_PRODUCT_STRATEGY.md`](./SAAS_PRODUCT_STRATEGY.md) · [`COMPETITOR_COMPLAINTS_SYNOPSIS.md`](./COMPETITOR_COMPLAINTS_SYNOPSIS.md)

---

## 1. Architectural Principles & Preserved Repository Invariants

Every SaaS extension MUST preserve Dante's existing engineering invariants (`AGENTS.md`, `docs/adr/`, `verification/invariants.json`):
1. **Zero Secret Leakage (`INV-17`):** API keys, Stripe tokens, and Keychain credentials NEVER enter `DanteScript`, `ScriptPublishingBundle`, CloudKit, D1 sync payloads, or R2 export bundles.
2. **`Textream/Shared/` Purity (`ADR-003`, `ADR-014`):** All new SaaS DTOs, sync merge logic, rational timebase math, and staged-edit state machines stay strictly `Foundation`-only, `nonisolated`, `Sendable`, zero `AppKit`/`UIKit`/`SwiftUI`, and zero `FluidAudio`.
3. **Offline-First Authoritative Local Store:** The local macOS/iOS store remains the primary read/write surface during filming. Network failures, token expirations, or Cloudflare outages can NEVER block `Start Prompter`, `PromptMatcher`, or local take saving.
4. **App Sandbox & Privacy Compliance:** `Textream-AppStore.entitlements` and `Textream-DeveloperID.entitlements` already hold `com.apple.security.network.client` (outbound HTTPS/WSS to `creators.usedante.app` requires **zero new entitlements**!). `NSPrivacyTracking = false` remains intact (zero third-party ad/behavioral trackers).

---

## 2. Cloudflare Edge Architecture (`web/wrangler.jsonc`)

Your `web/` directory already runs **TanStack Start + Cloudflare Workers** on `creators.usedante.app`. Expanding it to a full multi-tenant SaaS backend requires **zero external cloud vendors** and keeps monthly infrastructure COGS near $0.10–$0.48/user:

```mermaid
flowchart LR
    subgraph Clients["Native & Web Clients"]
        MAC["Dante macOS (DMG)\nSwiftUI + Offline ASR"]
        IOS["Dante iOS / iPadOS\nCamera Capture + Remote"]
        WEB["Dante Web Workspace\nWindows/Mac/Mobile Browser"]
    end

    subgraph CF["Cloudflare Edge (creators.usedante.app)"]
        WORKER["TanStack Start Worker\nAuth · Billing · API v1"]
        D1[("Cloudflare D1\nUsers · Workspaces · Scripts\nApprovals · Quota Ledger")]
        R2[("Cloudflare R2 ($0 Egress)\nThumbnails · Handoff Zips\nBrand Assets")]
        DO["Durable Objects\nDirectorRoomDO (WSS Relay)\nScriptCollabDO (CRDT/Presence)"]
        KV[("Cloudflare KV\nJWT JWKS · Rate Limits")]
    end

    subgraph External["External APIs"]
        GEMINI["Google Gemini API\n(geminiProxy.ts)"]
        STRIPE["Stripe Billing\n(Mac/Web 96.8% Net)"]
        APPLE["App Store Server API\n(iOS StoreKit 2)"]
    end

    MAC & IOS & WEB -->|HTTPS + JWT| WORKER
    MAC & WEB <-->|WSS Outbound Relay| DO
    WORKER --> D1 & R2 & KV
    WORKER --> GEMINI & STRIPE & APPLE
```

### Target `web/wrangler.jsonc` Bindings
- `DB` (**D1 Database**): Relational metadata, workspace membership, script revisions, approval audit logs, idempotent AI usage ledger, Stripe/StoreKit entitlements.
- `STUDIO_BUCKET` (**R2 Bucket**): Thumbnail JPEG/PNG assets, `BrandKit` reference images, and 30-day auto-expiring **Editor Handoff Packs** (`<2 MB` `.zip` of `.fcpxml`/`.edl`/`.csv`/`.srt`/`.vtt` + manifest).
- `DIRECTOR_ROOMS` (**Durable Object Namespace — Hibernation API**): Global WebSocket relay rooms bridging macOS `DirectorServer` with remote browser producers/clients.
- `RATE_LIMIT_KV` (**KV Namespace**): Per-IP brute-force PIN lockout (mirroring `DirectorServer.swift`'s 5-failure lockout) and short-lived review link metadata cache.

---

## 3. Multi-Tenant Cloudflare D1 Core Schema

```sql
-- 1. Identity & Unified Entitlements (Stripe + StoreKit 2)
CREATE TABLE users (
  id TEXT PRIMARY KEY,              -- UUIDv7
  email TEXT UNIQUE NOT NULL,
  display_name TEXT NOT NULL,
  auth_provider TEXT NOT NULL,      -- 'apple' | 'google' | 'magic_link' | 'saml'
  stripe_customer_id TEXT UNIQUE,
  apple_original_tx_id TEXT UNIQUE,
  created_at INTEGER NOT NULL
);

CREATE TABLE workspaces (
  id TEXT PRIMARY KEY,
  name TEXT NOT NULL,
  owner_user_id TEXT NOT NULL REFERENCES users(id),
  plan_tier TEXT NOT NULL DEFAULT 'free', -- 'free' | 'local_lifetime' | 'pro' | 'studio' | 'enterprise'
  seat_limit INTEGER NOT NULL DEFAULT 1,
  enforce_local_only_media INTEGER NOT NULL DEFAULT 0, -- Enterprise NDA policy flag
  billing_status TEXT NOT NULL DEFAULT 'active',       -- 'active' | 'past_due' | 'canceled'
  current_period_end INTEGER,
  renewal_reminder_sent_at INTEGER,                    -- Enforces 7-day Anti-Dark-Pattern pledge!
  created_at INTEGER NOT NULL
);

CREATE TABLE workspace_members (
  workspace_id TEXT NOT NULL REFERENCES workspaces(id),
  user_id TEXT NOT NULL REFERENCES users(id),
  role TEXT NOT NULL,               -- 'owner' | 'admin' | 'creator' | 'editor'
  PRIMARY KEY (workspace_id, user_id)
);

-- 2. Delta-Synced Script & Publishing Metadata (Matches ScriptSyncEngine + AISyncRecords)
CREATE TABLE synced_records (
  workspace_id TEXT NOT NULL REFERENCES workspaces(id),
  record_type TEXT NOT NULL,        -- 'script' | 'folder' | 'snippet' | 'brand_kit' | 'approval' | 'pronunciation'
  record_id TEXT NOT NULL,          -- Swift UUID string
  payload_json TEXT NOT NULL,       -- Validated <= 256 KiB, INV-17 secret-free
  revision_seq INTEGER NOT NULL,    -- Monotonic workspace change token (replaces CKServerChangeToken)
  updated_at INTEGER NOT NULL,
  deleted_at INTEGER,
  PRIMARY KEY (workspace_id, record_type, record_id)
);
CREATE INDEX idx_synced_delta ON synced_records(workspace_id, revision_seq);

-- 3. Cryptographic Client Approval Links (Weaponizes ScriptPublishingBundle + RevisionLockStatus)
CREATE TABLE approval_links (
  token_hash TEXT PRIMARY KEY,      -- SHA-256 of unguessable 256-bit URL token
  workspace_id TEXT NOT NULL REFERENCES workspaces(id),
  script_id TEXT NOT NULL,
  snapshot_hash TEXT NOT NULL,      -- Exact SHA-256 from ScriptPublishingBundle.computeRevisionHash()
  expires_at INTEGER,
  status TEXT NOT NULL DEFAULT 'open', -- 'open' | 'approved_locked' | 'stale_modified' | 'revoked'
  approved_by_name TEXT,
  approved_by_email TEXT,
  approved_at INTEGER,
  approved_ip_hash TEXT,
  created_at INTEGER NOT NULL
);

CREATE TABLE approval_comments (
  id TEXT PRIMARY KEY,
  token_hash TEXT NOT NULL REFERENCES approval_links(token_hash),
  author_name TEXT NOT NULL,
  author_role TEXT NOT NULL,        -- 'client' | 'creator'
  paragraph_index INTEGER,
  gate_key TEXT,                    -- Maps to one of the 8 publishing readiness gates
  body TEXT NOT NULL,
  resolved_at INTEGER,
  created_at INTEGER NOT NULL
);

-- 4. Editor Handoff Bundles (R2 Ephemeral Packs)
CREATE TABLE handoff_bundles (
  token_hash TEXT PRIMARY KEY,
  workspace_id TEXT NOT NULL REFERENCES workspaces(id),
  script_id TEXT NOT NULL,
  r2_object_key TEXT NOT NULL,      -- Auto-expired via R2 lifecycle rule (30 days)
  frame_rate_label TEXT NOT NULL,   -- '23.976' | '24' | '25' | '29.97_df' | '29.97_ndf' | '30' | '59.94' | '60'
  start_timecode TEXT NOT NULL,     -- e.g. '01:00:00:00'
  rough_cut_saved_sec REAL NOT NULL,
  created_at INTEGER NOT NULL,
  expires_at INTEGER NOT NULL
);

-- 5. Anti-"AI Casino" Idempotent Quota Ledger (Upgrades geminiProxy.ts)
CREATE TABLE ai_usage_ledger (
  idempotency_key TEXT PRIMARY KEY, -- Client UUID per request; retries never double-charge!
  workspace_id TEXT NOT NULL REFERENCES workspaces(id),
  user_id TEXT NOT NULL REFERENCES users(id),
  kind TEXT NOT NULL,               -- 'generate' | 'image'
  model_id TEXT NOT NULL,
  units_charged INTEGER NOT NULL,   -- 0 if upstream 429/5xx, timeout, or schema failure!
  http_status INTEGER NOT NULL,
  input_tokens INTEGER,
  output_tokens INTEGER,
  billing_period TEXT NOT NULL,     -- 'YYYY-MM'
  created_at INTEGER NOT NULL
);
CREATE INDEX idx_ai_quota ON ai_usage_ledger(workspace_id, billing_period, kind);
```

---

## 4. Exact Codebase Integration Map (5 Surgical Engineering Upgrades)

### Upgrade 1: Multi-Tenant Idempotent AI Gateway (`web/src/server/geminiProxy.ts`)
- **Current state (`geminiProxy.ts:160-240`):** Single static `DANTE_PROXY_AUTH_TOKEN`, zero metering, zero idempotency.
- **Upgrade design:**
  1. Replace static token comparison in `authenticateRequest()` with **ES256 JWT verification** (short-lived 15-min access token + rotating refresh token stored in Apple Keychain via `GeminiKeychainStore.swift`).
  2. Require `X-Idempotency-Key` header on `/api/v1/ai/generate` and `/api/v1/ai/image`.
  3. **Pre-flight check:** Query `ai_usage_ledger` for `(workspace_id, billing_period, kind)` against plan tier cap (`pro`: 300 text / 40 2K images; `studio`: 1,200 text / 150 2K-4K images). Enforce `ALLOWED_IMAGE_MODELS` per tier (`gemini-3-pro-image` 4K gated to `studio`/`enterprise`).
  4. **Post-flight zero-loss settlement:** Only record `units_charged = 1` when `upstreamResponse.ok === true` AND response body parses as valid non-empty JSON/image payload. If Gemini returns `429`/`5xx`, times out, or returns a blocked/empty candidate → record `units_charged = 0` and return clear error with `X-Dante-Quota-Charged: 0`.
  5. **Keep BYOK first-class:** `GeminiProviderMode.byok` continues bypassing `creators.usedante.app` completely.

### Upgrade 2: Cloud Sync Transport Plugin (`Textream/Shared/ScriptSyncEngine.swift`)
- **Current state:** `ScriptSyncTransport` protocol (`ScriptSyncEngine.swift:172`) already defines `fetchChanges()`, `pushWithResult()`, `fetchSnapshot()`, `pushThumbnailsWithOutcome()`, `fetchThumbnails()`.
- **Upgrade design:**
  1. Implement `DanteCloudSyncTransport: ScriptSyncTransport` in `Textream/Shared/Cloud/DanteCloudSyncTransport.swift`.
  2. Replace `CKServerChangeToken` with monotonic integer `revision_seq` stored per workspace in `UserDefaults` (delta fetch: `GET /api/v1/sync/changes?since=<revision_seq>`).
  3. Reuse existing deterministic LWW merge engines (`PublishingApprovalSyncPayload.merge`, `BrandKitProfile.merge`, script merge) + add **mutually exclusive `ScriptSyncBackend` selector** (`localOnly` | `iCloudPrivate` | `danteCloud(workspaceID)`) to eliminate CloudKit↔Dante split-brain.
  4. Upload thumbnails via short-lived R2 presigned PUT URLs (`POST /api/v1/sync/assets/presign`), keeping `synced_records` payloads strictly metadata-only and fast.

### Upgrade 3: Global Remote Director Relay & Non-Jumpy Staged Edits (`DirectorServer.swift` + `StudioRemoteProtocol.swift`)
- **Current state:** `DirectorServer.swift` binds LAN `NWListener` and processes `StudioRemoteCommand` (`setText`, `updateText`, `dropMarker`, `speakProducerCue`, etc.).
- **Upgrade design:**
  1. Add **Cloudflare Durable Object (`DirectorRoomDO`)** implementing the **exact same `StudioRemoteCommand` and `BrowserState` JSON wire frames** (`StudioRemoteProtocol.swift`, `BrowserServer.swift`) over WebSocket Hibernation API.
  2. On macOS, add `RemoteDirectorRelayClient.swift` that opens an outbound `URLSessionWebSocketTask` to `wss://creators.usedante.app/api/v1/director/rooms/<roomId>/host` and bridges received frames straight into `DirectorServer`'s existing callbacks (`onDropMarker`, `onSpeakProducerCue`, `onPause`, `onRewindSentence`, etc.) — **zero duplicate protocol logic!**
  3. **Add `.stageTextUpdate` to `StudioRemoteAction` (kills `C-504`):** Remote producer text edits enter a `pendingStagedEdit` buffer on macOS instead of mutating live `OverlayContent` mid-sentence. Talent sees a non-intrusive pill (`"Producer edit ready · Press ⌥⏎ or pause to apply"`) and Dante auto-applies cleanly at the next quiet-gap pause or paragraph boundary without shifting the current line under the reader's eyes!
  4. Retain `DirectorServer`'s security guarantees at the edge: 6-digit PIN + 5-failure lockout + `StudioProducerCueSanitizer` run both server-side in `DirectorRoomDO` and client-side on macOS (defense-in-depth).

### Upgrade 4: Zero-Drift Rational Frame-Rate & Timecode Engine (`Textream/Shared/TakeExporters.swift` & `RoughCutBuilder.swift`)
- **Current gap (`TakeExporters.swift:27`):** `supportedFrameRates: [Int] = [24, 25, 30, 60]` — causes progressive drift on NTSC `23.976` and `29.97` camera timelines (`C-476`).
- **Upgrade design:**
  1. Introduce `nonisolated enum ExportFrameRate: String, CaseIterable, Codable, Sendable`:
     - `.fps23_976` (`frameDuration = 1001/24000s`, non-drop)
     - `.fps24` (`1/24s`)
     - `.fps25` (`1/25s`)
     - `.fps29_97Drop` (`1001/30000s`, SMPTE drop-frame `;` separator)
     - `.fps29_97NonDrop` (`1001/30000s`, `:` separator)
     - `.fps30` (`1/30s`)
     - `.fps59_94Drop` (`1001/60000s`)
     - `.fps60` (`1/60s`)
  2. Add `startTimecodeSeconds: Double` (default `0.0`, presets for `3600.0` = `01:00:00:00`) so FCPXML `sequence tcStart`, DaVinci CMX 3600 EDL `01:00:00:00`, Premiere CSV, and SRT/VTT offsets align to the exact frame with Sony/Canon/RED/Blackmagic cameras.
  3. Add golden-path unit tests in `TextreamTests` asserting 0-frame drift over a 60-minute `23.976` and `29.97 DF` timeline (verifying exact `1001/24000s` FCPXML rational fractions and SMPTE drop-frame skipping on non-10th minutes).

### Upgrade 5: macOS CFR Clean-Feed Capture (`Textream/Textream/Studio/Camera/MacCameraSessionCoordinator.swift`)
- **Current state:** `MacCameraSessionCoordinator` manages exclusive single-owner `AVCaptureSession` framing preview (`.filmPreflight` vs. `.prompterOverlay`) with ordered async handoff.
- **Upgrade design:**
  1. Add an opt-in `AVAssetWriter` recording pipeline (`MacCleanFeedRecorder.swift`) attached to the existing `AVCaptureSession` (using hardware Apple Silicon VideoToolbox HEVC/H.264/ProRes encoding with strict **Constant Frame Rate (CFR)** sample timing — completely eliminating Riverside/Teleprompter.com VFR drift `C-326`).
  2. Sync recording start/stop monotonically with `TakeTimelineRecorder` (exact PTS zero-anchor), so `RoughCutBuilder` generates frame-accurate FCPXML/EDL cuts pointing directly at the local `.mov` file!
  3. Store video strictly locally (`~/Movies/Dante Takes/` or user-selected folder) — zero forced cloud uploads, zero Wi-Fi aborts, zero R2 bandwidth bills.

---

## 5. Security, Compliance & Trust Engineering Checklist

- **Anti-Dark-Pattern Automated Cron (Cloudflare Cron Trigger):** Daily Worker job queries `workspaces` where `current_period_end - now <= 7 days` AND `billing_cycle == 'annual'` AND `renewal_reminder_sent_at IS NULL`, sends a clear plain-text email with a 1-click manage/cancel link, and logs `renewal_reminder_sent_at`.
- **Self-Serve 14-Day Renewal Refund Endpoint:** `POST /api/v1/billing/refund-recent-renewal` automatically verifies charge age <= 14 days via Stripe API and issues an instant full refund with zero human ticket friction.
- **Cryptographic Approval Audit Trail:** `approval_links` computes and verifies the exact SHA-256 digest from `ScriptPublishingBundle.computeRevisionHash(scriptText:winningTitle:)` on both client and server; exports an immutable PDF/HTML Sign-Off Certificate (`PublishBundleExporter.escapeHTML` XSS-hardened).
- **Enterprise NDA Enforcement:** When `workspaces.enforce_local_only_media == 1`, clients enforce offline GGUF ASR only (blocking Apple cloud speech), disable R2 asset uploads, and route any AI calls strictly through Zero-Data-Retention endpoints (or disable AI completely).

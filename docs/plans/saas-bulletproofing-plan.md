# Dante Cloud SaaS Architecture & Bulletproofing Plan
## Cloudflare Vite Web App (`web/`) + Go `podinfo`-Derived Microservice (`backend/`)

**Status:** Draft Plan for Approval *(No implementation changes made yet)*  
**Baseline:** Verified v1 local/edge capabilities (rational NTSC timecodes, Elgato Prompter Software Brain, macOS CFR Clean-Feed Recorder, Staged Non-Jumpy Edits + `RemoteDirectorRelayClient`, initial TS prototypes, passing macOS XCTest + 78/78 Vitest + Guardrails)  
**Target Architecture:**  
- **Frontend & Edge (`web/` → Cloudflare Workers + Vite / TanStack Start at `creators.usedante.app`):** Public marketing/docs/appcast + **Full Authenticated Org/Studio Web App UI (`/app/*`)** + Zero-login Client Approval / Remote Director / Editor Handoff portals + Cloudflare WAF/Edge Proxy.  
- **Stateful Backend (`backend/` → Hardened Go Microservice forked from `stefanprodan/podinfo` at `api.usedante.app`):** PostgreSQL + Redis + Cloudflare R2 (`$0` egress), single ~15 MB distroless Go container deployable on Cloud Run / Fly.io / Kubernetes (and self-hostable in Enterprise NDA VPCs).  
- **Native Studio Clients (`Textream/`):** Offline-first macOS & iOS/iPadOS flagship apps syncing cleanly against the Go API.

---

## 1. High-Level System Architecture

```mermaid
flowchart TB
    subgraph Clients["Native & Browser Clients"]
        MAC["Dante macOS (Developer ID DMG)\nSmart Follow · Offline ASR · Elgato Brain · CFR Capture"]
        IOS["Dante iOS / iPadOS\nCamera Capture · Multi-Take · Studio Remote"]
        WEBUI["Dante Web App (Vite / TanStack Start)\nOrg Admin · Billing · Studio Writer · /review · /director · /handoff"]
    end

    subgraph Edge["Cloudflare Edge (creators.usedante.app)"]
        CFW["Cloudflare Workers (web/)\nSSR Marketing · Appcast · Vite Web App Shell\nWAF · DDoS · Edge Rate Limit · /api/v1/* Proxy"]
        R2[("Cloudflare R2 ($0 Egress)\nThumbnails · Brand Assets\n30-Day Editor Handoff Zips")]
    end

    subgraph Backend["Go Microservice — podinfo Fork (backend/ -> api.usedante.app)"]
        GO["dante-api (Go 1.24 · podinfo SRE Spine)\nPrometheus /metrics · OTel · zap · /healthz · Graceful Drain"]
        AUTH["internal/auth\nES256 JWT · kid JWKS · Apple/MagicLink · Cookie+Bearer"]
        ORG["internal/org\nOrgs · Workspaces · RBAC · Invites · NDA · Audit Log"]
        BILL["internal/billing\nStripe HMAC · StoreKit 2 · 7d Cron · 14d Refund"]
        AI["internal/aiproxy\nStreaming Gemini · ACID Quota · 0-Charge Errors"]
        SYNC["internal/sync\nDelta revision_seq · LWW · INV-17 Secret Firewall"]
        REV["internal/reviews & handoff\nSHA-256 Lock · Certificates · R2 Presign"]
        DIR["internal/director\nWSS Hub · PIN Lockout · Staged Edits · IFB Cues"]
    end

    subgraph Data["Stateful Data Plane"]
        PG[("PostgreSQL 16 (pgx/v5)\nACID Transactions · Row Locks · Migrations")]
        REDIS[("Redis 7 (go-redis/v9)\nDirector Pub/Sub · PIN Lockouts · Rate Limits")]
    end

    MAC & IOS -->|HTTPS + Bearer JWT / WSS| CFW
    WEBUI --> CFW
    CFW -->|Origin Proxy + X-Request-ID| GO
    GO --> AUTH & ORG & BILL & AI & SYNC & REV & DIR
    GO --> PG & REDIS
    GO -->|S3 Presigned PUT/GET| R2
    WEBUI & MAC & IOS -->|Direct Presigned Asset Transfer| R2
```

---

## 2. Clean Responsibility Boundary

### A. Cloudflare Vite / TanStack Start App (`web/`)
**Owns presentation, edge caching, and web-native workflows — zero heavy database/stateful logic in Workers:**
1. **Public Edge Routes (Unchanged `GP-09` & `GP-10` invariants):**
   - `/`, `/ios`, `/docs`, `/changelog`, `/appcast.xml`, `/sitemap.xml`, `/llms.txt`, `/privacy`, `/support`.
   - Zero `INV-04` leakage (keep public Mac marketing copy strictly scoped to shipping releases).
2. **Authenticated Organization & Studio Web App (`/app/*`):**
   - `/app` — Workspace Switcher & Studio Overview (active scripts, pending client approvals, recent takes, live Director rooms).
   - `/app/org/members` — Organization & Workspace Member Management, Role Assignment (`owner`, `admin`, `creator`, `editor`), Email Invitations, Seat Count Enforcement.
   - `/app/org/security` — **Enterprise NDA Policy (`enforce_local_only_media`)**, Allowed Auth Methods (Sign in with Apple / Magic Link / SAML SSO), Active Session Revocation, and **Immutable Org Audit Log Viewer** (who approved, exported, invited, or changed billing).
   - `/app/org/brand-kits` — Manage up to 16 Channel `BrandKitProfile`s, shared `PronunciationDictionary` entries, and reference thumbnails across the org.
   - `/app/billing` — Plan Tier Management (`Free` / `Local Pro` / `Creator Pro` / `Studio` / `Enterprise`), Real-Time Monthly AI Quota Breakdown (explicitly showing `0 charged` failed/safety-blocked retries!), Stripe Customer Portal, **1-Click Cancel**, **7-Day Annual Renewal Notice Status**, and **1-Click Self-Serve 14-Day Renewal Refund**.
   - `/app/studio` & `/app/studio/$scriptId` — Cross-OS Web Script Library & Editor (Windows/Mac/iPad scriptwriters edit `[stage cues]`, A/B Hooks, Anti-Clickbait Titles, and Publish Packs with zero Notion/Docs copy-paste breakage).
3. **External Zero-Login / PIN Portals:**
   - `/review/$token` — Cryptographic Client Approval Review Portal (8 gates, inline client comments, immutable SHA-256 Revision Lock, standalone XSS-safe Sign-Off Certificate).
   - `/director/$roomId` — Cross-OS Web Remote Director Console (6-digit PIN auth → live prompter follow → Staged Non-Jumpy Edit box → IFB Whisper Cue → Good Take / Retake markers).
   - `/handoff/$token` — Zero-Drift Editor Handoff Pack Downloader (preview rough-cut savings + 1-click download of `FCPXML`/`EDL`/`Premiere CSV`/`SRT`/`VTT`).
4. **Thin Edge API Reverse Proxy (`/api/v1/*`):**
   - Forwards `/api/v1/*` from `creators.usedante.app` to `DANTE_GO_API_ORIGIN` (`https://api.usedante.app`), injecting `X-Request-ID` & `X-Forwarded-For` so browser cookies stay strictly **first-party `SameSite=Lax; HttpOnly; Secure`** (zero CORS preflight headaches!).
   - Keeps `web/src/server/geminiProxy.ts` backward-compatible for existing standalone Worker tests until full cutover.

### B. Go Microservice (`backend/` — Hardened `podinfo` Fork)
**Owns all authentication, org/RBAC state, ACID billing/AI quotas, delta sync, R2 presigning, and multi-pod Director WebSockets:**

#### Day-1 `podinfo` Hardening Checklist (Mandatory Before Adding Features)
Stock `stefanprodan/podinfo` includes demo/chaos endpoints that MUST be **deleted immediately** on fork:
- **REMOVE:** `/env` *(leaks env vars/secrets!)*, `/panic` *(remote crash DoS)*, `/delay/{seconds}` *(slowloris DoS)*, `/status/{code}`, `/echo`, `/chunked/{seconds}`, `/token`, `/store`, `/cache/{key}`, `/configs`, `/ws/echo`, and embedded podinfo demo HTML/UI.
- **KEEP & EXTEND:**
  - `pkg/signals` graceful SIGTERM shutdown (upgraded to drain active Director WebSockets + in-flight Gemini requests cleanly within 25s).
  - `pkg/api/http` Chi/Mux middleware stack: `zap` structured JSON logging (with mandatory `RedactSecrets` sanitizer), Prometheus `/metrics`, OpenTelemetry tracing, `/healthz` + `/readyz` (checking Postgres + Redis reachability), `http.MaxBytesReader` body caps (`CWE-400`), and security response headers (`X-Content-Type-Options: nosniff`, `Cache-Control: no-store`, `Referrer-Policy: no-referrer`).
  - `go-redis/v9` client wiring (repurposed for Remote Director Pub/Sub fan-out, distributed PIN brute-force lockouts, and burst rate limits).
  - Multi-stage distroless `Dockerfile`, `Makefile`, and `charts/dante-api` Helm chart (so Enterprise/NDA customers can deploy into their own VPC/Kubernetes cluster!).

---

## 3. Proposed Monorepo & Go Package Layout

```text
dante-creator-studio/
├── Textream/                          # Native macOS + iOS/iPadOS Swift 6 apps
│   └── Shared/Cloud/
│       ├── DanteCloudSyncTransport.swift   # Conforms to ScriptSyncTransport + offline outbox
│       └── EnterpriseNDAPolicy.swift       # Local-only ASR/media enforcement shield
├── web/                               # Cloudflare Workers Vite / TanStack Start Web App
│   └── src/
│       ├── lib/apiClient.ts           # Typed fetch client against /api/v1/* (first-party cookies)
│       ├── routes/
│       │   ├── app.tsx                # Authenticated Org/Studio App Shell + Workspace Switcher
│       │   ├── app.index.tsx          # Studio Overview Dashboard
│       │   ├── app.org.members.tsx    # Org Members, RBAC Roles & Invites
│       │   ├── app.org.security.tsx   # Enterprise NDA Policy, Sessions & Audit Logs
│       │   ├── app.org.brand-kits.tsx # Channel Brand Kits & Pronunciation Dictionaries
│       │   ├── app.billing.tsx        # Plan, AI Quota Ledger, 1-Click Cancel & 14d Refund
│       │   ├── app.studio.tsx         # Cross-OS Web Script Library & Writer
│       │   ├── review.$token.tsx      # Cryptographic Client Approval Portal
│       │   ├── director.$roomId.tsx   # Cross-OS Web Remote Director Console
│       │   └── handoff.$token.tsx     # Zero-Drift Editor Handoff Downloader
│       └── server/
│           └── apiProxy.ts            # Thin edge proxy forwarding /api/v1/* -> Go backend
└── backend/                           # Hardened Go Microservice (podinfo fork)
    ├── go.mod                         # module github.com/PlaybookMediaLLC/dante-creator-studio/backend
    ├── Dockerfile                     # Multi-stage static Go binary -> gcr.io/distroless/static-debian12
    ├── cmd/dante-api/main.go          # Viper/pflag config, graceful shutdown, background workers
    ├── migrations/
    │   └── 0001_initial_schema.sql    # PostgreSQL 16 schema (orgs, workspaces, RBAC, quota, sync, billing, audit)
    ├── pkg/
    │   ├── observability/             # podinfo zap logger (with secret redaction), Prometheus, OTel
    │   └── security/                  # Constant-time compare, SSRF/URL guards, INV-17 secret scanner, ProducerCue sanitizer
    └── internal/
        ├── store/                     # pgx/v5 pool, migrations runner, Redis client, R2 S3 presigner
        ├── auth/                      # ES256 JWT + kid JWKS rotation, Apple OIDC, Magic Link, Cookie+Bearer middleware
        ├── org/                       # Orgs, Workspaces, RBAC, Invites, NDA Policy, Audit Log service
        ├── billing/                   # Stripe HMAC webhook, StoreKit 2 JWS, 7d Renewal Worker, 14d Self-Serve Refund
        ├── aiproxy/                   # Streaming Gemini proxy + Postgres ACID quota reservation + 5m stale reaper
        ├── sync/                      # Delta revision_seq sync + LWW merge + INV-17 secret firewall
        ├── reviews/                   # Cryptographic Client Approval Links + immutable SHA-256 lock + HTML cert
        ├── handoff/                   # Zero-Drift Editor Handoff Packs + 30d R2 presigned URLs
        └── director/                  # Multi-pod WSS Director Hub (Redis Pub/Sub) + PIN lockout + Staged Edit Buffer
```

---

## 4. PostgreSQL 16 Core Data Model (`backend/migrations/0001_initial_schema.sql`)

Key tables powering Org Management + Anti-Dark-Pattern SaaS:

1. **Identity, Orgs & RBAC:**
   - `users` (`id UUID`, `email`, `display_name`, `auth_provider`, `apple_sub`, `created_at`)
   - `organizations` (`id UUID`, `slug`, `name`, `plan_tier`, `seat_limit`, `stripe_customer_id`, `stripe_subscription_id`, `apple_original_tx_id`, `billing_status`, `billing_cycle`, `current_period_end`, `renewal_reminder_sent_at`, `enforce_local_only_media BOOLEAN`, `allow_hosted_ai BOOLEAN`, `created_at`)
   - `org_members` (`org_id`, `user_id`, `role CHECK (role IN ('owner','admin','creator','editor'))`, `joined_at`)
   - `org_invites` (`id`, `org_id`, `email`, `role`, `token_hash`, `invited_by`, `expires_at`, `accepted_at`)
   - `workspaces` (`id UUID`, `org_id`, `name`, `default_timebase`, `default_start_tc`)
   - `org_audit_events` (`id`, `org_id`, `actor_user_id`, `action`, `target_type`, `target_id`, `metadata_json`, `ip_hash`, `created_at`) — append-only compliance log visible in `/app/org/security`.
2. **Anti-"AI Casino" Atomic Quota Ledger:**
   - `ai_usage_ledger` (`org_id`, `kind`, `idempotency_key`, `user_id`, `model_id`, `request_hash`, `state CHECK (state IN ('pending','committed','released'))`, `units_charged`, `http_status`, `billing_period`, `created_at`, `PRIMARY KEY (org_id, kind, idempotency_key)`).
   - **ACID Reservation:** Runs inside a Postgres transaction with `pg_advisory_xact_lock(hashtext(org_id || ':' || billing_period || ':' || kind))` so 100 parallel requests **cannot** overshoot the monthly cap by even 1 unit!
   - **Stale Pending Reaper:** Go background goroutine runs every 60s releasing `state = 'pending'` rows older than 5 minutes (`units_charged = 0`), preventing crashed pods from leaking creator quota.
3. **Anti-Dark-Pattern Billing:**
   - `stripe_webhook_events` (`event_id PRIMARY KEY`, `event_type`, `org_id`, `processed_at`) — exact idempotency.
   - `billing_charges` (`charge_id PRIMARY KEY`, `org_id`, `billing_reason`, `amount_cents`, `charged_at`, `refunded_at`, `refund_reason`) — backs the 1-click **14-day self-serve renewal refund** in `/app/billing`.
4. **Sync, Approvals & Editor Handoffs:**
   - `synced_records` (`workspace_id`, `record_type`, `record_id`, `payload_json`, `revision_seq BIGINT`, `updated_at`, `deleted_at`) with server-side `INV-17` secret rejection.
   - `approval_links` & `approval_comments` (immutable SHA-256 lock once `approved_locked`, `409` on re-lock).
   - `handoff_bundles` (`token_hash`, `workspace_id`, `r2_object_key`, `frame_rate_label`, `start_timecode`, `rough_cut_saved_sec`, `expires_at`, `revoked_at`).

---

## 5. Phased Execution Plan & Verification Gates

| Phase | Scope | Concrete Deliverables | Verification Gate |
| --- | --- | --- | --- |
| **Phase 1: Go `podinfo` Skeleton & Security Spine** | `backend/` core | Fork/scaffold stripped `podinfo` Go service (zero demo routes), Postgres `pgx/v5` + `0001_initial_schema.sql`, Redis client, `zap` secret-redacting logger, Prometheus `/metrics`, `/healthz`/`/readyz`, graceful SIGTERM drain, Dockerfile, `kid` ES256 JWT + JWKS + RBAC middleware | `go test -race ./...`, security route-denylist test (asserting `/env` & `/panic` are 404), Docker build |
| **Phase 2: Org Management, Billing & ACID AI Gateway** | `internal/org`, `internal/billing`, `internal/aiproxy` | Orgs/Workspaces/RBAC/Invites/Audit Log/NDA endpoints; Stripe HMAC webhook + StoreKit 2 + 7d renewal worker + 14d self-serve refund; Streaming Gemini proxy with Postgres advisory-locked atomic quota + 5m stale reaper | `go test -race` including 50-goroutine concurrent quota burst test (0 overshoot), Stripe replay/tamper tests, refund window tests |
| **Phase 3: Delta Sync, Approvals, Handoff & Multi-Pod Director Hub** | `internal/sync`, `internal/reviews`, `internal/handoff`, `internal/director` | `/v1/sync` with `INV-17` secret firewall; `/v1/reviews/*` immutable SHA-256 lock + XSS-safe certificate; `/v1/handoff/*` with R2 presigned URLs; Redis Pub/Sub multi-pod WSS `DirectorHub` (PIN lockout, staged edits, `SanitizeProducerCue` parity) | `go test -race` multi-hub Redis Pub/Sub tests, XSS/path-traversal/secret-firewall fuzz tests |
| **Phase 4: Cloudflare Vite Web App UI (`/app/*` + Portals)** | `web/` | First-party `/api/v1/*` edge proxy; authenticated `/app/*` Org Console (Members/RBAC, Security/NDA/Audit Logs, Brand Kits, Billing & 14d Self-Serve Refund, Cross-OS Script Studio); upgraded `/review/$token`, `/director/$roomId`, `/handoff/$token` | `npm --prefix web run build && lint && depcruise && typecheck && test` + `web-budgets` (10/10 passing) |
| **Phase 5: Swift Client Integration & Formal/Guardrail Verification** | `Textream/Shared/Cloud/` + `verification/` | `DanteCloudSyncTransport.swift` (offline outbox + logout local-file safety), `EnterpriseNDAPolicy.swift`, wire `RemoteDirectorRelayClient` to Go WSS hub, `AIQuotaAndApprovalLock.tla` formal spec, update `verification/golden-paths.json`, independent senior security review | macOS `xcodebuild test`, `guardrails static`, `go test -race ./...`, Vitest, 0 P0/P1 findings on independent re-review |

---

## 6. Key Guardrails Preserved Throughout
- **`AGENTS.md` / `ADR-002` / `ADR-003`:** Every new critical route/module registered in `verification/golden-paths.json`; `web/src/components` never imports `web/src/server`; `Textream/Shared` remains pure Foundation.
- **`INV-04`:** Public Mac marketing site (`/`, `/changelog`, `/appcast.xml`) untouched by unreleased SaaS copy.
- **`INV-05` & `INV-06`:** Strict PIN/Bearer isolation on both LAN `DirectorServer` and Go `DirectorHub`; zero `eval`/`innerHTML` sinks.
- **`INV-17`:** Zero API keys or Keychain secrets ever cross into Postgres, Redis, R2, or logs (enforced on both Swift client AND Go server).
- **Web Bundle Budgets:** All `/app/*` org routes lazy-loaded by TanStack Router so landing page client JS stays well below the 200 KB gzip budget!

---

## 7. Quick Confirmation Before I Start Phase 1

Please confirm these 3 details so Phase 1 starts cleanly:
1. **Go `podinfo` Sourcing:** Should I scaffold `backend/` cleanly inside this monorepo modeling `podinfo`'s exact architecture/middleware/observability/Helm layout (with all demo routes already stripped, zero upstream bloat), or clone `stefanprodan/podinfo` directly into `backend/` and strip it? *(Scaffolding clean `podinfo`-idiomatic Go directly in `backend/` avoids carrying 100+ unused demo/UI/gRPC files and keeps git history super clean!)*
2. **Auth Mode for `/app/*` Login:** Built-in **Sign in with Apple + Email Magic Link** (ES256 JWT + `HttpOnly` cookie sessions) inside `backend/internal/auth`, or external IdP (Clerk / WorkOS)?
3. **Start Scope:** Proceed through **all 5 phases** sequentially (with tests & verification at each phase), or pause for your review after **Phase 1 + Phase 2** (Go backend core + Org/Billing/AI)?

# `@dante/dev-seed-cli` — Unified 1-Command Clack Local Dev Control Center

Single-command interactive [`@clack/prompts`](https://github.com/bombshell-dev/clack) Control Center that starts, diagnoses, inspects, tests, and seeds your entire local **Dante Cloud SaaS** stack (`PostgreSQL 16` + `Redis 7` + `dante-auth` + Go `dante-api` + Vite web app) from one entrypoint—with zero manual setup even on a fresh clone.

## 1-Command Quickstart

```bash
npm run dev
```

*(Alias: `npm run dev:seed`)*

On first run, `tooling/dante-seed/bin/bootstrap.mjs` automatically installs `@clack/prompts` if missing, displays a live preflight status bar (`Docker · Auth · Go API · Vite`), and opens the interactive Control Center menu where **every** workflow stems from one place:

1. **Express Start — Start Stack + Seed Full Studio (1-Click)** — zero extra prompts: starts Docker Compose (auto-picking free Postgres/Redis host ports if `5432`/`6379` are busy), non-destructively upserts `web/.dev.vars`, launches Vite on `127.0.0.1:4173`, seeds the full workspace, caches the reference snapshot, prints all clickable URLs & credentials, and offers to open Studio in your browser.
2. **Custom Start & Seed** — choose preset (`full` / `agency` / `solo`), toggle modules, Docker `--build`, fresh review links, redaction, dry-run, or custom loopback endpoints.
3. **Show Last Seeded Links & Credentials (Instant)** — instantaneously reprints your last seeded URLs, accounts, room PIN, and handoff/review links from the user-private cache.
4. **Open Studio / Seeded Links in Browser** — jump directly to `/app`, `/app/studio`, `/app/org`, `/app/security`, `/app/billing`, or seeded `/review`, `/handoff`, and `/director` URLs.
5. **Mint Fresh Clickable Review, Handoff & Director Links** — one-click refresh of `/review/<token>`, `/handoff/<token>`, and `/director/<roomId>` (+ 6-digit PIN).
6. **Dev Doctor** — checks Node 22+, Docker Engine & Compose, Go toolchain, `web/node_modules`, `web/.dev.vars`, local TCP port status, and `/readyz` probes with exact 1-line fixes.
7. **View Service Logs** — inspect the last 60 lines of `dante-auth`, `dante-api`, `postgres`, `redis`, `vite`, or `all` right inside the CLI.
8. **Run Local Test Suite** — run Clack CLI tests, Web Vitest, Go `-race` tests, or fast repository guardrails directly from the menu.
9. **Check Local Stack Status & Health** — Docker containers + HTTP readiness probes.
10. **Reset & Wipe Local Dev DB, Then Re-Seed Clean Slate** — confirmed `docker compose down -v`, restart, and fresh seed (`--confirm-reset` required non-interactively).
11. **Stop Full Local Stack (Docker + Managed Vite)** — stops Docker Compose (preserving volumes) AND cleanly terminates the CLI-managed background Vite process.

### Non-Interactive & CI Usage

```bash
# 1-command non-interactive Express Start (Docker + Vite + Full Studio seed + open browser)
npm run dev -- --yes --action express --open

# Run Dev Doctor diagnostics (human or pure JSON)
npm run dev -- --yes --action doctor
npm -s run dev -- --json --action doctor | jq .

# Inspect service logs or check stack status
npm run dev -- --yes --action logs --service dante-api
npm -s run dev -- --json --action status | jq .

# Seed against an already-running stack and mint fresh clickable review links
npm run dev -- --yes --preset full --fresh-reviews

# Mask sensitive tokens/password/PIN when recording a demo or sharing terminal output
npm run dev -- --yes --preset full --redact-secrets

# Dry-run preview (no writes)
npm -s run dev -- --json --dry-run --preset agency | jq .
```

## What Gets Seeded

| Module | Behavior | Resources Created |
| --- | --- | --- |
| **Users** | Idempotent | `alex.owner@studio.local` (`owner`), `maya.producer@studio.local` (`admin`), `sam.editor@studio.local` (`editor`) |
| **Organizations & Teams** | Idempotent | `Playbook Flagship Studio` (`Production Crew`, `Editing Desk`) & `Acme Agency Sandbox` (`Client Review Pod`) |
| **Channel Brand Kits** | Idempotent | `YouTube Flagship 4K`, `Shorts Vertical Lab`, `Enterprise Keynote Desk` |
| **Synced Scripts** | Idempotent | 3 multi-cue teleprompter scripts with A/B hooks and Anti-Clickbait title variants |
| **Client Approval Links** | Idempotent (`--fresh-reviews` mints new) | 1 open review with client comment + 1 cryptographically locked SHA-256 Revision Lock |
| **Org Automation API Key** | Idempotent | Reuses existing `Local Dev Automation Key` (`scripts:read`, `director:control`) or mints once |
| **Editor Handoff Pack** | Ephemeral per run | Fresh rational `23.976fps` (`1001/24000s`, `01:00:00:00` start TC) `.fcpxml`, `.edl`, `.csv`, `.srt`, `.vtt` |
| **Remote Director Room** | Ephemeral per run | Fresh live WebSocket room with 6-digit pairing PIN |

## Fail-Closed Production Safety Guard

`src/safety.mjs` strictly validates every origin (`--web-origin`, `--auth-origin`, `--api-origin`), optional `--database-url`, browser launch URLs, and resolved DNS IP addresses (`localhost` DNS rebinding protection), refusing to run against any non-loopback host, port `0`, trailing dot (`localhost.`), embedded credential URL, path-smuggling URL, or production domain (`*.usedante.app`).

## Tests

```bash
npm run dev:seed:test
```

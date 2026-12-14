# `@dante/dev-seed-cli` — Unified 1-Command Clack Local Dev CLI

Single-command interactive [`@clack/prompts`](https://github.com/bombshell-dev/clack) control center that manages and seeds your entire local **Dante Cloud SaaS** stack (`PostgreSQL 16` + `Redis 7` + `dante-auth` + Go `dante-api` + Vite web app) from one entrypoint—with zero manual setup even on a fresh clone.

## 1-Command Quickstart

```bash
npm run dev
```

*(Alias: `npm run dev:seed`)*

On first run, `tooling/dante-seed/bin/bootstrap.mjs` automatically installs `@clack/prompts` if missing and launches the interactive Clack menu where **all** options stem from one place:

1. **Start full local stack & seed workspace (Recommended)** — starts Docker Compose (`postgres`, `redis`, `dante-auth`, `dante-api`, auto-picking free Postgres/Redis host ports if `5432`/`6379` are busy), writes gitignored `web/.dev.vars`, ensures Vite (`127.0.0.1:4173`) is running, seeds your chosen preset/modules, and prints the complete clickable workspace reference.
2. **Seed workspace (stack already running)** — pick preset (`full` / `agency` / `solo`), toggle modules, choose fresh review links / redaction / dry-run / custom local endpoints, and print every link & credential.
3. **Mint fresh clickable Review, Handoff & Director links** — one-click refresh of `/review/<token>`, `/handoff/<token>`, and `/director/<roomId>` (+ 6-digit PIN).
4. **Check local stack status & health** — inspects Docker containers and `/readyz` probes across `dante-auth`, `dante-api`, and Vite.
5. **Reset & wipe local dev database, then re-seed clean slate** — confirmed `docker compose down -v`, restart, and fresh seed.
6. **Stop local Docker Compose stack** — runs `docker compose down` preserving database volumes.

### Non-Interactive & CI Usage

```bash
# Start full local stack (Docker + Vite) and seed everything non-interactively
npm run dev -- --yes --action start --preset full

# Seed against an already-running stack and mint fresh review links
npm run dev -- --yes --preset full --fresh-reviews

# Check stack status as JSON
npm -s run dev -- --json --action status | jq .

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

> **Local email verification for org invitations:** Better Auth enforces `requireEmailVerificationOnInvitation: true` across all environments. When inviting synthetic `*@studio.local` dev accounts, the seeder marks ONLY those `@studio.local` rows verified in the local Docker Compose PostgreSQL container (or loopback `--database-url`) so invitation acceptance and Go seat-limit webhook sync execute end-to-end without weakening production auth policy.

## Fail-Closed Production Safety Guard

`src/safety.mjs` strictly validates every origin (`--web-origin`, `--auth-origin`, `--api-origin`), optional `--database-url`, and resolved DNS IP addresses (`localhost` DNS rebinding protection), refusing to run against any non-loopback host, port `0`, trailing dot (`localhost.`), embedded credential URL, path-smuggling URL, or production domain (`*.usedante.app`).

## Tests

```bash
npm run dev:seed:test
```

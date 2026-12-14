# `@dante/dev-seed-cli` — Clack Local Workspace Seeder

Interactive [`@clack/prompts`](https://github.com/bombshell-dev/clack) CLI that populates a fresh local **Dante Cloud SaaS** stack (`PostgreSQL 16` + `Redis 7` + `dante-auth` + Go `dante-api` + Vite web app) with realistic, ready-to-develop studio data via real API calls.

## Quickstart

```bash
# 1. Install the standalone seeder CLI dependency (fresh clone)
npm run dev:seed:install

# 2. Start PostgreSQL, Redis, dante-auth (9899), and dante-api (9898)
#    (Override POSTGRES_HOST_PORT=5434 if port 5432 is already in use locally)
docker compose up -d --build

# 3. Start Vite web app locally (4173)
npm run web:dev

# 4. Run the interactive Clack workspace seeder
npm run dev:seed
```

### Non-Interactive & CI Usage

```bash
# Seed the full preset and print all clickable local links, accounts, teams, scripts, PINs & IDs
npm run dev:seed -- --yes --preset full

# Re-run and mint fresh clickable /review/<token> approval links
npm run dev:seed -- --yes --preset full --fresh-reviews

# Mask sensitive tokens/password/PIN when recording a demo or sharing terminal output
npm run dev:seed -- --yes --preset full --redact-secrets

# Preview planned seed operations without writing
npm run dev:seed -- --yes --dry-run

# Machine-readable JSON output (redacts secrets by default; pass --show-secrets to include)
npm -s run dev:seed -- --json --preset agency | jq .
```

## What Gets Seeded

| Module | Behavior | Resources Created |
| --- | --- | --- |
| **Users** | Idempotent | `alex.owner@studio.local` (`owner`), `maya.producer@studio.local` (`admin`), `sam.editor@studio.local` (`editor`) |
| **Organizations & Teams** | Idempotent | `Playbook Flagship Studio` (`Production Crew`, `Editing Desk`) & `Acme Agency Sandbox` (`Client Review Pod`) |
| **Channel Brand Kits** | Idempotent | `YouTube Flagship 4K`, `Shorts Vertical Lab`, `Enterprise Keynote Desk` |
| **Synced Scripts** | Idempotent | 3 multi-cue teleprompter scripts with A/B hooks and Anti-Clickbait title variants |
| **Client Approval Links** | Idempotent | 1 open review with client comment + 1 cryptographically locked SHA-256 Revision Lock |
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

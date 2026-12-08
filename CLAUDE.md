# CLAUDE.md — Dante for Creators (`PlaybookMediaLLC/dante-creator-studio`)

Follow [AGENTS.md](./AGENTS.md) as the single source of truth for engineering standards, Golden Path protection, independent review requirements, and mandatory PR verification.

Before starting implementation, run `python3 -B tooling/guardrails/cli.py context --files <paths...>` to load only the affected Golden Paths, invariants, ADRs, and open risks. Before declaring any implementation complete or marking a pull request ready for review, you **MUST** invoke [`.agents/skills/pr-video-evidence/SKILL.md`](./.agents/skills/pr-video-evidence/SKILL.md) and satisfy every verification and evidence requirement for the exact head commit SHA.

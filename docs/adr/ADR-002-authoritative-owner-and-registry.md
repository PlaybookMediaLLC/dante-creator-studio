# ADR-002: One Authoritative Owner per Concept & Registry Governance

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Every golden user path and critical system capability MUST have exactly one authoritative owner registered in `verification/golden-paths.json`. No two golden paths may claim duplicate canonical ownership of the same implementation file, and no new critical route, server module, persistence store, or release script may exist unregistered.

## Why It Exists

Unregistered modules silently escape change-impact analysis, formal specification review, and regression gates, causing verification coverage to decay as new features are added.

## What Violates It

- Adding a new file under `web/src/routes/`, `web/src/server/`, `scripts/*.py`, or `Textream/Textream/*Server*.swift` without registering it under an owning golden path in `verification/golden-paths.json`.
- Listing the same canonical implementation file in two different golden paths.
- Referencing deleted or renamed files, specs, ADRs, or tests in the registry.

## How It Is Mechanically Enforced

- `ARCH-002` via `tooling/guardrails/registry.py` validates `verification/golden-paths.json` and `verification/invariants.json` on every run of `cli.py static`, `cli.py registry`, and CI `guardrails.yml`.
- Scans critical source globs to detect unregistered critical implementations.

## Verifying Tests

- `tests/test_golden_path_protection.py` (tests missing files, duplicate canonical ownership, unregistered route/server/script detection, and valid registry pass).

## Change Authorization

Adding, splitting, or retiring a golden path requires updating `verification/golden-paths.json`, `verification/invariants.json`, and `CODEOWNERS` review.

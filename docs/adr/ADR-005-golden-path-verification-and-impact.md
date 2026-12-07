# ADR-005: Golden Path Verification & Tiered Change-Impact Execution

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Every change MUST be analyzed by `tooling/guardrails/impact.py` to determine direct and transitive impact across golden paths, invariants, contracts, and formal specifications. Verification runs in deterministic tiers (Tier 0–Tier 5):
- **Tier 0 (Every change):** Static guardrails, architecture rules, registry validation, verification integrity.
- **Tier 1 (Localized implementation):** Impacted unit, property, and integration tests.
- **Tier 2 (Golden path changes):** Impacted formal specs (TLC/BFS), contracts, mutation checks, and E2E tests.
- **Tier 3 (Shared or critical infrastructure):** Full relevant regression suite.
- **Tier 4 (Release candidates):** Full release signing, notarization, compliance, and platform verification.
- **Tier 5 (Scheduled):** Extended fuzzing, full mutation suite, resilience, and performance benchmarks.

When impact cannot be determined confidently, the analyzer MUST **fail closed** to Tier 3. Unrelated documentation changes stay at Tier 0.

## Why It Exists

Unfocused CI wastes developer time on unrelated docs edits while blind path filters silently skip critical regressions when shared dependencies change.

## What Violates It

- Adding CI `paths:` filters that exclude transitive dependencies of a golden path.
- Bypassing `impact.py` or silently excluding impacted tests to speed up CI.
- Failing open (running fewer checks) when a modified file's dependency impact is unknown.

## How It Is Mechanically Enforced

- `tooling/guardrails/impact.py` builds the dependency graph (`verification/dependency-graph.json`) and computes exact impacted paths and tier commands.
- `.github/workflows/guardrails.yml` executes Tier 0 unconditionally and runs impact-selected Tier 1–3 suites, plus scheduled Tier 5 verification in `.github/workflows/verification-scheduled.yml`.

## Verifying Tests

- `tests/test_golden_path_protection.py` (verifies shared dependency fan-out, unrelated docs Tier 0 fast-path, verification-infra Tier 3 escalation, and unknown-file fail-closed behavior).

## Change Authorization

Changing tier mapping rules requires updating `tooling/guardrails/impact.py`, this ADR, and `CODEOWNERS` approval.

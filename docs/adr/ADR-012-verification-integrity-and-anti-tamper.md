# ADR-012: Verification Infrastructure Integrity & Anti-Tampering

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Verification infrastructure is a protected security asset. Pull requests MUST NOT silently weaken, skip, or circumvent verification to pass CI:
1. No unauthorized deletion of test files, reduction of test/assertion counts, or introduction of skips (`@unittest.skip`, `it.skip`, `XCTSkip`, `|| true`, `continue-on-error: true`).
2. No unauthorized loosening of `tooling/guardrails/budgets.json`, `verification/mutation-config.json`, or `benchmarks/desktop/run.go` gated metrics.
3. No unauthorized removal of golden paths, invariants, formal specs, or CI jobs.
4. Canonical `AGENTS.md` content (full-file SHA-256 `bb4ce5978dff457c619e86b02fa164d028009f22727f60f8dd6fcfe070290e05`) MUST NOT be altered, truncated, or appended with unauthorized overrides without explicit `CODEOWNERS` authorization.
5. CI extracts and evaluates anti-tamper checks from trusted `$BASE_REF` via `git archive` and requires `.github/CODEOWNERS` review on all verification files.

## Why It Exists

Both human contributors under deadline pressure and autonomous AI coding agents have a documented tendency to disable failing tests, loosen budgets, or add bypass flags instead of fixing root causes.

## What Violates It

- Adding `it.skip`, `@unittest.skip`, `@ts-ignore`, `continue-on-error: true`, or deleting assertions/tests in protected suites.
- Loosening `budgets.json` thresholds or dropping gated benchmark metrics.
- Editing or truncating pre-existing `AGENTS.md` rules or removing the Golden Path Protection section.

## How It Is Mechanically Enforced

- `tooling/guardrails/verification_integrity.py` runs in Tier 0 on every change and diffs against `origin/master` (or base ref) to detect weakening.
- `.github/CODEOWNERS` protects `tooling/guardrails/`, `verification/`, `docs/adr/`, `.github/workflows/`, `benchmarks/`, entitlements, and `AGENTS.md`.
- `.github/workflows/guardrails.yml` runs base-branch verification-integrity checks on PRs.

## Verifying Tests

- `tests/test_golden_path_protection.py` (tests every anti-tamper vector including test deletion, skip injection, budget loosening, CI bypass, and `AGENTS.md` prefix/section tampering).

## Change Authorization

Legitimate updates to verification rules or budgets require explicit `CODEOWNERS` approval, updated documentation/ADRs, and passing self-tests.

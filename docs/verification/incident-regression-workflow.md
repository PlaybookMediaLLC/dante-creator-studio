# Production Incident Regression Workflow (`ADR-011`)

Every confirmed production bug, security finding, or audit-discovered defect MUST permanently strengthen the verification system so the entire **class** of defect cannot re-enter the codebase.

## Mandatory 9-Step Loop

1. **Reproduce the defect** deterministically in an isolated test harness or minimal trace.
2. **Identify the root cause** (not just the symptom) and determine which golden path(s) (`verification/golden-paths.json`) and invariant(s) (`verification/invariants.json`) were violated.
3. **Write a failing regression test first** that fails reliably against the defective implementation.
4. **Correct the implementation** at the authoritative canonical owner (`ADR-001`) without weakening any existing guarantee.
5. **Prove the regression test passes** (and add a targeted mutant in `verification/mutation-config.json` when the defect affects critical security, concurrency, or release logic).
6. **Diagnose the verification blind spot**: explain why existing unit, property, formal, static, or E2E checks missed the defect.
7. **Audit sibling modules** across macOS, iOS, Shared Swift, Web, Python scripts, and CI workflows for the exact same failure mechanism.
8. **Extend protection across the class** (canonical consolidation, mechanical rule in `tooling/guardrails/architecture_rules.py`, formal TLA+ spec/counterexample, or property/fuzz generator).
9. **Register the incident permanently** in [`verification/incidents.json`](../../verification/incidents.json) with its `id`, `golden_paths`, `invariants`, `regression_test_file`, and `regression_test_symbol`.

## Mechanical Enforcement

- `ARCH-007` (`tooling/guardrails/architecture_rules.py`) runs in Tier 0 on every change and verifies that every entry in `verification/incidents.json`:
  - References valid `GP-*` golden paths and `INV-*` invariants.
  - Points to an existing `regression_test_file` that actually contains `regression_test_symbol`.
- `tooling/guardrails/verification_integrity.py` blocks deleting or skipping registered incident regression tests without maintainer `CODEOWNERS` review.

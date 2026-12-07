# ADR-011: Mandatory Production Incident Regression Loop

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Every confirmed production or audit-discovered defect MUST produce a permanent improvement to the verification system recorded in `verification/incidents.json`:
1. Reproduce the defect and identify the root cause.
2. Add a permanent regression test that fails on the defective behavior and passes on the fix.
3. Audit sibling modules for the same failure class and extend verification/static rules across the class.
4. Register the incident in `verification/incidents.json` linked to its owning golden path(s), violated invariant(s), and regression test identifier.

## Why It Exists

One-off bug fixes without class-level regression tests allow identical failure modes (e.g., weakened URL allowlists, missing `inflightFetch`, multi-scope leaks) to re-enter the codebase repeatedly.

## What Violates It

- Closing a confirmed defect without a linked regression test in `verification/incidents.json`.
- Deleting or skipping a registered incident regression test.

## How It Is Mechanically Enforced

- `ARCH-007` (`architecture_rules.py`) validates `verification/incidents.json`: every incident must reference existing golden path IDs, invariant IDs, and an existing test file containing the named regression test symbol.

## Verifying Tests

- `tests/test_golden_path_protection.py` (validates `ARCH-007` positive & negative checks).
- Every regression test registered in `verification/incidents.json`.

## Change Authorization

Incident entries are append-only; retiring an entry requires proving the entire subsystem was deleted and `CODEOWNERS` approval.

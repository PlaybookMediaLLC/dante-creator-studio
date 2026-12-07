# ADR-006: Formal Specification-to-Implementation Conformance

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Critical concurrent state machines (`AppcastProxyCache`, `DirectorAuthAndSession`, `OBSSyncStateMachine`, `ScriptTrashAndSync`) MUST have machine-checked formal TLA+ specifications in `verification/specs/tla/`, paired with:
1. Deliberately defective counterexample models (`*_Buggy.tla`) that MUST fail verification with documented counterexamples.
2. Explicit model bounds and assumptions documented in `verification/specs/spec-map.json`.
3. Implementation-level conformance tests that exercise real state transitions against the modeled invariants.
4. A CI reconsideration check whenever a mapped implementation file changes.

## Why It Exists

Proving properties of an abstract model does not prove the implementation conforms to it, and unmaintained specs drift into stale documentation. Requiring both real model checking (TLC + bounded BFS), negative counterexample checks, and executable implementation conformance tests closes both gaps.

## What Violates It

- Modifying a spec-mapped implementation file without passing formal verification and implementation conformance tests.
- Shipping a `*_Buggy.tla` counterexample model that stops failing (indicating a weakened invariant).
- Satisfying spec reconsideration with whitespace-only or comment-only edits to `.tla` files.

## How It Is Mechanically Enforced

- `tooling/guardrails/formal_verifier.py` runs TLC (when `tla2tools.jar` + Java are available) and deterministic bounded BFS state exploration against every valid and deliberately defective model, verifying exact expected failure invariants.
- `formal_verifier.py` validates `verification/specs/spec-map.json` normalized hashes and requires passing conformance tests whenever protected implementation files change.

## Verifying Tests

- `tests/test_golden_path_protection.py` (verifies valid specs pass, buggy specs fail with expected invariant violation, and invalid transitions are caught).
- `web/tests/golden_paths_properties.test.ts` (implementation-level trace conformance for `AppcastProxyCache`).

## Change Authorization

Intentional behavioral state-machine changes require updating the `.tla` specification, `spec-map.json`, conformance tests, and obtaining `CODEOWNERS` approval.

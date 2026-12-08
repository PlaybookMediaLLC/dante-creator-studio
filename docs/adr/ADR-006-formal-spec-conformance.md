# ADR-006: Formal Specification-to-Implementation Conformance

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Critical concurrent state machines (`AppcastProxyCache`, `DirectorAuthAndSession`, `OBSSyncStateMachine`, `ScriptTrashAndSync`, `LocalFileSync`, `SpeechResourceArbiter`, `ModelDownloadLifecycle`, `TakePersistenceCrashSafety`) MUST have machine-checked formal TLA+ specifications in `verification/specs/tla/`, paired with:
1. Deliberately defective counterexample models (`*_Buggy.tla` extending the real spec via single-action overrides) that MUST fail verification with documented counterexamples.
2. Explicit model bounds, temporal liveness properties, and assumptions documented in `verification/specs/spec-map.json`.
3. Implementation-level conformance & trace-validation tests that exercise real state transitions against the modeled invariants.
4. A CI reconsideration check whenever a mapped implementation file changes.

## Why It Exists

Proving properties of an abstract model does not prove the implementation conforms to it, and unmaintained specs drift into stale documentation. Requiring real model checking (TLC with deadlock & temporal liveness checking), `EXTENDS`-based negative counterexamples, trace validation against runtime logs, and Z3 SMT arithmetic/policy proofs closes both gaps.

## What Violates It

- Modifying a spec-mapped implementation file without passing formal verification and implementation conformance tests.
- Shipping a `*_Buggy.tla` counterexample model that stops failing (indicating a weakened invariant).
- Satisfying spec reconsideration with whitespace-only or comment-only edits to `.tla` files.

## How It Is Mechanically Enforced

- `tooling/guardrails/formal_verifier.py` runs `tlc2.TLC` (with deadlock detection enabled, safety invariants, temporal liveness properties, and `EXTENDS` counterexample models), verifies runtime NDJSON execution traces against trace-validation specs, and runs Z3 SMT proofs in `verification/smt/`.
- `formal_verifier.py` validates `verification/specs/spec-map.json` normalized hashes and requires passing conformance tests whenever protected implementation files change.

## Verifying Tests

- `tests/test_golden_path_protection.py` (verifies valid specs pass, buggy specs fail with expected invariant violation, and invalid transitions are caught).
- `web/tests/golden_paths_properties.test.ts` (implementation-level trace conformance for `AppcastProxyCache`).

## Change Authorization

Intentional behavioral state-machine changes require updating the `.tla` specification, `spec-map.json`, conformance tests, and obtaining `CODEOWNERS` approval.

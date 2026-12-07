# ADR-004: Business Invariant Preservation at Trust Boundaries

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Every critical business invariant MUST be registered in `verification/invariants.json`, enforced at the strongest authoritative boundary (domain logic, persistence/serialization, server handler, or static/CI verifier), and backed by both **positive** and **negative** automated verification. Invariants MUST hold even when the UI is bypassed.

## Why It Exists

UI-only validation can be bypassed by direct HTTP/WebSocket calls, malformed files, corrupted caches, or upstream redirects. Authoritative boundary enforcement prevents silent data corruption, SSRF, XSS, and policy drift.

## What Violates It

- Relying solely on React/SwiftUI UI validation for URL allowlists, Ed25519 signatures, LAN PIN authorization, or payload caps.
- Registering an invariant without both positive (valid input succeeds) and negative (violating input is rejected) tests.
- Weakening or removing invariant checks to make a failing change pass.

## How It Is Mechanically Enforced

- `tooling/guardrails/registry.py` enforces that every invariant in `verification/invariants.json` maps to valid golden paths and existing positive + negative test files.
- `tooling/guardrails/mutation_runner.py` injects deliberate invariant-breaking mutations and requires tests to kill them.

## Verifying Tests

- `web/tests/golden_paths_properties.test.ts` (property-based & adversarial invariant tests).
- `tests/test_security_fuzz_and_migration.py` (adversarial fuzzing, contract & migration invariant tests).
- `tests/test_mutation_suite.py` (proves invariant tests detect injected defects).

## Change Authorization

Modifying an invariant requires updating `verification/invariants.json`, any linked TLA+ specification, and receiving `CODEOWNERS` sign-off.

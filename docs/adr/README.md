# Architecture Decision Records — Dante for Creators

This directory establishes the foundational architectural laws of **Dante for Creators** (`PlaybookMediaLLC/dante-creator-studio`). Every ADR below is concise, actionable, and backed by executable mechanical enforcement in [`tooling/guardrails/`](../../tooling/guardrails/) and CI workflows.

| ADR | Architectural Law | Mechanical Enforcement |
| --- | --- | --- |
| [ADR-001](./ADR-001-canonical-implementation.md) | One Canonical Implementation per Business Capability | `ARCH-001` (`architecture_rules.py`), `urlPolicy.ts` |
| [ADR-002](./ADR-002-authoritative-owner-and-registry.md) | One Authoritative Owner per Concept & Registry Governance | `ARCH-002` (`registry.py`), `verification/golden-paths.json` |
| [ADR-003](./ADR-003-architectural-boundaries.md) | Explicit Architectural Boundaries & Cross-Platform Purity | `ARCH-003` (`architecture_rules.py`), `static_guardrails.py` |
| [ADR-004](./ADR-004-business-invariant-preservation.md) | Business Invariant Preservation at Trust Boundaries | `verification/invariants.json`, `golden_paths_properties.test.ts`, `test_security_fuzz_and_migration.py` |
| [ADR-005](./ADR-005-golden-path-verification-and-impact.md) | Golden Path Verification & Tiered Change-Impact Execution | `impact.py`, `guardrails.yml` |
| [ADR-006](./ADR-006-formal-spec-conformance.md) | Formal Specification-to-Implementation Conformance | `formal_verifier.py` (TLA+ TLC + trace validation + Z3 SMT), `verification/specs/spec-map.json` |
| [ADR-007](./ADR-007-persistence-and-migration-integrity.md) | Persistence, Schema Evolution & Migration Integrity | `test_security_fuzz_and_migration.py`, `TakeHistoryPersistence`, `ScriptLibraryPersistence` |
| [ADR-008](./ADR-008-authorization-at-trusted-boundaries.md) | Authorization & Least Privilege at Trusted Boundaries | `ARCH-004`, `DirectorAuthAndSession.tla`, `verification/smt/`, `verify_bundle_compliance.py` |
| [ADR-009](./ADR-009-idempotency-and-concurrency.md) | Idempotency, Concurrency & Request Coalescing | `ARCH-005`, `AppcastProxyCache.tla`, `OBSSyncStateMachine.tla`, `perf.test.ts` |
| [ADR-010](./ADR-010-backward-compatibility-and-contracts.md) | Backward Compatibility & Release Artifact Contracts | `ARCH-006`, `test_appcast_generator.py`, `test_security_fuzz_and_migration.py` |
| [ADR-011](./ADR-011-mandatory-incident-regression-loop.md) | Mandatory Production Incident Regression Loop | `ARCH-007`, `verification/incidents.json` |
| [ADR-012](./ADR-012-verification-integrity-and-anti-tamper.md) | Verification Infrastructure Integrity & Anti-Tampering | `verification_integrity.py`, `.github/CODEOWNERS`, trusted `$BASE_REF` CI evaluation |
| [ADR-013](./ADR-013-safe-dependency-and-catalog-management.md) | Safe Dependency, Model Catalog & Supply-Chain Management | `verify_synthesis_catalog_sync.py`, `verify_bundle_compliance.py`, `static_guardrails.py` |
| [ADR-014](./ADR-014-fluidaudio-kokoro-tts.md) | On-Device Neural Speech Synthesis via Pinned FluidAudio Kokoro v3 | `verify_synthesis_catalog_sync.py`, `static_guardrails.py`, `DanteSynthesisKit` |
| [ADR-015](./ADR-015-broader-fluidaudio-evaluation.md) | Broader FluidAudio Module Evaluation & Measured Platform Expansion | `benchmarks/speech-synthesis/run.go`, `evaluation_matrix.json`, `test_phase_d_benchmarks_and_docs.py` |

## Authorizing an Intentional Architectural Change

An architectural law may only be amended through an explicit pull request that:
1. Updates the relevant ADR document with rationale and migration impact.
2. Updates the corresponding executable rule, formal specification, and positive/negative test cases in the same change.
3. Obtains independent human `CODEOWNERS` approval (never self-approved by an agent or weakened silently).

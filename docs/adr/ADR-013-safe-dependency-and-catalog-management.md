# ADR-013: Safe Dependency, Model Catalog & Supply-Chain Management

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

External dependencies, speech/synthesis model catalogs, and CI actions MUST obey strict supply-chain pinning and licensing rules:
1. All local speech (`SpeechModelCatalog.json`) and synthesis (`SynthesisModelCatalog.json`) models MUST pin immutable 40-char commit SHAs and 64-char SHA-256 digests.
2. Copyleft GPL assets (`LuxTtsG2pResources`, `*luxtts*`, `*espeak*`) and banned broken repos (`handy-computer/moonshine-streaming-tiny-gguf`) are strictly excluded across catalogs, Swift packages, and app bundles.
3. SwiftPM `Package.swift` / `Package@swift-6.2.swift` active (non-comment) code MUST stay in lockstep with `SynthesisModelCatalog.json`.
4. GitHub Actions workflows MUST never interpolate untrusted event context (`github.event.pull_request.title`, `github.head_ref`, etc.) into `run:` or `script:` blocks.

## Why It Exists

Unpinned model artifacts allow silent supply-chain tampering; GPL resources invalidate App Store / proprietary licensing compliance; workflow expression injection enables arbitrary CI code execution.

## What Violates It

- Adding floating branch refs or missing SHA-256 digests to `SpeechModelCatalog.json` or `SynthesisModelCatalog.json`.
- Referencing `LuxTtsG2pResources` or GPL packs in active Swift/JSON code, or commenting out required revisions to spoof naive substring checks.
- Using untrusted `${{ github.event.* }}` expressions inside workflow shell commands.

## How It Is Mechanically Enforced

- `scripts/verify_synthesis_catalog_sync.py` (with string-aware Swift comment stripping).
- `scripts/verify_bundle_compliance.py`.
- `check_plists_entitlements_and_catalog` & `check_github_workflows_security` in `tooling/guardrails/static_guardrails.py`.

## Verifying Tests

- `tests/test_synthesis_catalog_sync.py`, `tests/test_bundle_compliance.py`, `tests/test_guardrails.py`, `tests/test_spm_resolution.py`.

## Change Authorization

Model catalog updates require verified SHA-1/SHA-256 pins, permissive SPDX license attribution, and passing compliance/lockstep tests.

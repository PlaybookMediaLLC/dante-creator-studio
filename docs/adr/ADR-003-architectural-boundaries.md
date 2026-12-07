# ADR-003: Explicit Architectural Boundaries & Cross-Platform Purity

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Module boundaries are strictly directional and platform-pure:
1. `Textream/Shared/` MUST remain cross-platform (`AppKit` and `UIKit` imports forbidden unless guarded by `#if canImport(...)` / `#if os(...)`).
2. `web/src/data/` is pure data/parsing and MUST NOT import `web/src/server/`, `web/src/routes/`, or `web/src/components/`.
3. `web/src/components/` MUST NOT import server-only proxy modules (`web/src/server/appcast`, `web/src/server/urlPolicy`).
4. `tooling/guardrails/` MUST NOT import test harnesses from `tests/`.
5. Decomposed `Textream/Textream/Studio/` views remain <= 1,000 lines per file and follow the 4-stage placement law (`AGENTS.md` §6).

## Why It Exists

Uncontrolled cross-layer imports break macOS/iOS shared compilation, leak server-only logic into browser bundles (violating web size budgets and exposing internals), and create cyclic dependencies that defeat change-impact analysis.

## What Violates It

- Unguarded `import AppKit` or `import UIKit` in `Textream/Shared/`.
- Importing `../server/appcast` or `../components/...` from `web/src/data/`.
- Importing `../server/appcast` or `../server/urlPolicy` directly from `web/src/components/`.
- Exceeding `swift_studio_max_file_lines` (1,000) in `Textream/Textream/Studio/`.

## How It Is Mechanically Enforced

- `ARCH-003` in `tooling/guardrails/architecture_rules.py` parses TypeScript and Python imports against the directional boundary matrix.
- `check_swift_safety_and_concurrency` in `tooling/guardrails/static_guardrails.py` enforces `Shared/` `#if canImport` purity and Studio file line caps.

## Verifying Tests

- `tests/test_golden_path_protection.py` (positive & negative boundary violation tests for `ARCH-003`).
- `tests/test_guardrails.py` (Swift Shared purity & Studio decomposition cap tests).

## Change Authorization

Boundary exceptions require an ADR amendment, explicit allowlist update in `architecture_rules.py`, and `CODEOWNERS` approval.

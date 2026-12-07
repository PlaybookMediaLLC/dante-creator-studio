# ADR-001: One Canonical Implementation per Business Capability

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Every shared business rule, security allowlist, validation schema, serialization codec, and release contract MUST have **one canonical implementation**. Callers MUST delegate to that canonical owner rather than copy-pasting or maintaining weakened subsets.

## Why It Exists

During the comprehensive codebase audit, duplicated URL validation between `web/src/server/appcast.ts` and `web/src/server/releases.ts` caused `releases.ts` to omit repository-prefix, port, userinfo, and path-traversal checks that `appcast.ts` enforced. Similarly, duplicated changelog filtering between `web/src/data/changelog.ts` and `scripts/generate_appcast.py` drifted on multi-scope entries.

## What Violates It

- Defining duplicate `ALLOWED_*_HOSTS` or `GITHUB_REPO_PREFIXES` constants in `web/src/server/` outside `web/src/server/urlPolicy.ts`.
- Implementing ad-hoc `new URL(...)` host checks in `web/src/server/` instead of delegating to `urlPolicy.ts`.
- Diverging cross-language constants (e.g., `INTERNAL_SCOPES`, repo slugs, preset WPMs) without automated parity tests.

## How It Is Mechanically Enforced

- `ARCH-001` in `tooling/guardrails/architecture_rules.py` scans `web/src/server/` and fails if duplicate host/repo allowlists or bypassed URL host checks appear outside `urlPolicy.ts`.
- `ARCH-006` enforces lockstep parity across `web/src/data/site.ts`, `web/src/data/changelog.ts`, `web/src/server/urlPolicy.ts`, `scripts/generate_appcast.py`, and `scripts/provision-sparkle-keys.sh`.
- Cross-language parity assertions in `tests/test_security_fuzz_and_migration.py` and `web/tests/site.test.tsx`.

## Verifying Tests

- `tests/test_golden_path_protection.py` (positive & negative cases for `ARCH-001` and `ARCH-006`).
- `web/tests/golden_paths_properties.test.ts` (verifying `appcast.ts` and `releases.ts` share identical URL boundary rejection).

## Change Authorization

Consolidation or intentional split of a canonical implementation requires updating this ADR, `verification/golden-paths.json`, `architecture_rules.py`, and obtaining `CODEOWNERS` approval.

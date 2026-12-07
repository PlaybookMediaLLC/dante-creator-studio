# ADR-010: Backward Compatibility & Release Artifact Contracts

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

External wire protocols, URL contracts, Sparkle appcast feeds, and cross-language constants MUST preserve backward compatibility:
1. Both `PlaybookMediaLLC/dante-creator-studio` and historical `PlaybookMediaLLC/textream` GitHub release URLs remain accepted in Sparkle appcast history.
2. Retired web routes (`/compare/*`) permanently return `301 Location: /`; legacy legal routes (`/privacy.html`, `/support.html`) and Creator Guide anchors remain resolvable.
3. Cross-language contracts (`INTERNAL_SCOPES` & URL allowlists between TypeScript and Python; `CREATOR_PRESETS` WPMs between TypeScript and Swift; `DanteAppLinks` URLs) MUST remain in lockstep.
4. Direct macOS releases MUST remain Universal (`arm64 + x86_64`), Developer ID signed, Apple notarized (`REQUIRE_NOTARIZATION=1`), and Sparkle Ed25519 signed.

## Why It Exists

Existing macOS installations poll `/appcast.xml` and rely on continuous Sparkle feed compatibility, Ed25519 signatures, and stable release-notes anchors. Breaking wire or URL contracts strands users on older versions.

## What Violates It

- Breaking `/appcast.xml` RSS/Sparkle schema, dropping `textream` historical release support, or allowing divergent TypeScript vs Python changelog/URL rules.
- Removing `REQUIRE_NOTARIZATION=1` or single-arch Mach-O rejection in `Textream/build.sh`.

## How It Is Mechanically Enforced

- `ARCH-006` (`architecture_rules.py`), `test_appcast_generator.py`, `test_release_signing.py`, `test_security_fuzz_and_migration.py`, `web/tests/routes.test.tsx`, `web/tests/site.test.tsx`.

## Verifying Tests

- `tests/test_security_fuzz_and_migration.py` (cross-language TS <-> Python contract tests).
- `tests/test_appcast_generator.py`, `tests/test_release_signing.py`, `web/tests/routes.test.tsx`.

## Change Authorization

Contract changes require versioning/deprecation plan, contract-test updates, and `CODEOWNERS` sign-off.

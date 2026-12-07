# ADR-008: Authorization & Least Privilege at Trusted Boundaries

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

Every network, IPC, deep-link, file-import, and entitlement trust boundary MUST enforce least privilege server-side / at the authoritative boundary:
1. `DirectorServer` strictly isolates `.webDirector` (HTML token) from `.studioRemotePIN` (6-digit pairing PIN) commands, enforces constant-time token/PIN comparison, and locks out/rotates PINs on brute force.
2. `BrowserServer` and `DirectorServer` enforce strict `Host`/`Origin` checks, frame byte caps, and XSS-safe DOM updates (zero `innerHTML`/`eval`).
3. App Store entitlements keep `com.apple.security.app-sandbox = true`; all builds ban forbidden JIT/debug/dyld entitlements and keep `NSPrivacyTracking = false`.
4. All debug/test launch flags (`-Dante*`, `DANTE_DISABLE_CLOUDKIT`) MUST be guarded inside `#if DEBUG`.
5. Server routes emit strict security headers (`X-Content-Type-Options: nosniff`, `X-Frame-Options: DENY` on HTML) and reject untrusted redirects/SSRF hosts.

## Why It Exists

Local LAN servers, Cloudflare Worker proxies, and macOS/iOS permissions handle microphone access, private scripts, and signed binary updates. Weakening any trust boundary exposes creators to LAN takeover, SSRF, XSS, or notarization/App Store rejection.

## What Violates It

- Allowing `.webDirector` tokens to execute PIN-only commands (`syncScripts`, `speakProducerCue`, `listScripts`, `startScript`).
- Adding forbidden entitlements, disabling App Sandbox on App Store plists, or leaking `#if DEBUG` launch flags into Release builds.
- Serving dynamic HTML via `innerHTML` in embedded servers or omitting `X-Content-Type-Options: nosniff` on web server routes.

## How It Is Mechanically Enforced

- `ARCH-004` (`architecture_rules.py`), `static_guardrails.py`, `verify_bundle_compliance.py`, and `DirectorAuthAndSession.tla` (`formal_verifier.py`).

## Verifying Tests

- `tests/test_golden_path_protection.py`, `tests/test_security_fuzz_and_migration.py`, `tests/test_bundle_compliance.py`, `tests/test_release_signing.py`, `web/tests/golden_paths_properties.test.ts`.

## Change Authorization

Any trust-boundary expansion requires a security review, updated formal model/invariants, and explicit `CODEOWNERS` approval.

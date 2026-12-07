# ADR-009: Idempotency, Concurrency & Request Coalescing

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

All concurrent, retryable, or externally triggered workflows MUST preserve the same invariants under concurrent/reordered/duplicate execution as under sequential execution:
1. Cached server fetchers (`appcast.ts`, `releases.ts`) MUST coalesce concurrent cold/expired requests via `inflightFetch` (at most 1 upstream request per TTL expiry) and fall back to validated stale cache on transient errors.
2. Cross-device script/folder LWW merges (`DanteScript.merge`, `DanteFolder.merge`) MUST be commutative, associative, and idempotent.
3. OBS sync (`OBSSyncCoordinator`) and local file sync (`LocalFileSyncCoordinator`) MUST prevent re-entrant feedback loops (`S-6` no-remote-write-back, 6-state loop-free OBS machine).
4. Swift production code MUST strictly respect `budgets.json` concurrency ratchets (`@unchecked Sendable`, `try!`, `fatalError`, zero `DispatchQueue.main.sync`).

## Why It Exists

Concurrent Sparkle update polls cause origin stampedes and GitHub rate-limit outages; re-entrant OBS/sync events cause infinite start/stop or disk-write loops; unsynchronized Swift state causes data races and crashes.

## What Violates It

- Removing `inflightFetch` coalescing from `appcast.ts` or `releases.ts`.
- Using `redirect: 'follow'` on upstream proxy fetches in `web/src/server/`.
- Increasing Swift concurrency ratchets in `budgets.json` or adding `DispatchQueue.main.sync`.

## How It Is Mechanically Enforced

- `ARCH-005` (`architecture_rules.py`), `AppcastProxyCache.tla`, `OBSSyncStateMachine.tla`, `ScriptTrashAndSync.tla` (`formal_verifier.py`), and `static_guardrails.py`.

## Verifying Tests

- `web/tests/golden_paths_properties.test.ts` (100-way concurrent stampede & state-machine trace tests).
- `web/tests/perf.test.ts`, `tests/test_security_fuzz_and_migration.py`, `benchmarks/speech-tracking` & `benchmarks/desktop` `go test -race`.

## Change Authorization

Concurrency-model changes require updating the relevant TLA+ model, passing race/concurrency tests, and `CODEOWNERS` review.

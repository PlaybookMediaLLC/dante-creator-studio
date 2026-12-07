# ADR-007: Persistence, Schema Evolution & Migration Integrity

- **Status:** Accepted (Enforced)
- **Date:** 2026-12-07

## Architectural Law

All persistent stores (`scripts.json`, `folders.json`, `snippets.json`, `linked-files.json`, `TakeHistory/index.json`, `TakeSidecars/`, `Thumbnails/`, Sparkle `appcast.xml` history, and `SpeechModelCatalog.json`) MUST:
1. Preserve backward compatibility with historical schemas and never wipe user data on corrupt/unreadable input.
2. Write crash-safely with strict ordering (sidecar before index on write; index before sidecar on delete) and `0o600`/`0o700` permissions.
3. Reject symlinks, path traversal, and oversized files before parsing.
4. Test migrations against representative historical and malformed datasets, not empty stores.

## Why It Exists

Dante for Creators stores creator scripts, takes, thumbnails, and release feeds directly on disk and in private CloudKit zones. A destructive migration or silent read-error wipe causes irreversible creator data loss.

## What Violates It

- Removing or renaming persisted JSON/XML fields without backward-compatible decoding defaults.
- Dropping valid historical Sparkle appcast items or failing when legacy `PlaybookMediaLLC/textream` URLs appear in prior feeds.
- Deleting/truncating corrupt data files without backup or read-only protection on unsupported future schema versions.

## How It Is Mechanically Enforced

- `tests/test_security_fuzz_and_migration.py` verifies historical schema compatibility, legacy `textream` -> `dante-creator-studio` appcast migration, malformed-record resilience, destructive schema diff detection, and sidecar/index contracts.
- `TakeHistoryPersistence` and `ScriptLibraryPersistence` tests (`TextreamTests`) verify crash-safe ordering and lossy per-element decoding.

## Verifying Tests

- `tests/test_security_fuzz_and_migration.py`
- `tests/test_appcast_generator.py`
- `Textream/TextreamTests/ScriptTrashTests.swift`, `TakeExportTests.swift`, `LocalFileSyncTests.swift` (macOS CI)

## Change Authorization

Breaking schema migrations require an explicit migration guide, historical fixture tests, rollback/forward-repair strategy, and `CODEOWNERS` approval.

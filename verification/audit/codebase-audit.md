# Comprehensive Codebase Audit — Dante for Creators

**Audit Date:** 2026-12-07
**Repository:** `PlaybookMediaLLC/dante-creator-studio` (base commit `907e607`)
**Methodology:** Five independent parallel deep-audit agents inspected actual implementations across Shared Swift core, macOS/iOS apps, LAN servers/integrations, Web/Cloudflare Workers/Sparkle release scripts, and CI/guardrails infrastructure.

---

## 1. Golden Paths Audited (`GP-01` – `GP-12`)

| ID | Golden Path | Primary Surface | Executable Locally (Linux VM) | Executable on macOS CI |
| --- | --- | --- | --- | --- |
| `GP-01` | Smart Follow Voice-Synced Teleprompter & Speech Alignment | Shared Swift + macOS/iOS + Go benchmark | Static + Go runner tests | Full `xcodebuild test` + `speech-tracking -check` |
| `GP-02` | Script Library, Projects, Packaging, Trash & Cross-Device Sync | Shared Swift + macOS/iOS + TLA+ | TLC formal verification + Static | Full `TextreamTests` + `TextreamiOSTests` |
| `GP-03` | Two-Way Linked Local Files & Document/URL Script Import | Shared Swift + macOS/iOS | Static + Architecture rules | Full `LocalFileSync*`, `ScriptImporter`, `URLArticleImporter` |
| `GP-04` | LAN Browser Monitor, Director Console & iOS Studio Remote | macOS/iOS + Embedded Web + TLA+ | TLC + Live Playwright WS E2E + 50k-word perf + JS XSS static | Full Swift unit tests |
| `GP-05` | OBS WebSocket v5 Recording Sync, Hotkeys & Deep Links | Shared Swift + macOS + TLA+ | TLC + Web link parity + Static | Full `StudioIntegrationsTests` + `GlobalHotkeyAndPreRollTests` |
| `GP-06` | Rehearsal, Speakability, Runtime Budgeting, Smart Text Fit & Ramble | Shared Swift + macOS/iOS + Browser | Live Playwright Smart Text Fit + Preset WPM parity + Static | Full Swift tests + `test_dictation.py` |
| `GP-07` | Take Recording, Crash-Safe Persistence & NLE/Caption Exports | Shared Swift + macOS/iOS | Static + Schema contract checks | Full `TakeExportTests` + `RoughCutBuilderTests` |
| `GP-08` | Local AI Speech Models, Voiceover Synthesis & GPL-Free Compliance | Python + JSON catalogs + Swift | Full Python lockstep + mutation + fuzz tests | Full + `DanteSynthesisKit` `swift test` |
| `GP-09` | Sparkle 2 Appcast Generation, Proxy & GitHub Releases Distribution | TypeScript Worker + Python + TLA+ | Full Vitest + PBT + Fuzz + TLC + Mutation + Live SSR E2E | Full + `AppUpdateControllerTests` |
| `GP-10` | Web Marketing, Creator Guide, Changelog & Interactive SSR Site | TypeScript/React + Cloudflare Worker | Full Typecheck + Vitest + Bundle Budgets + Live Playwright E2E/Vitals | Same |
| `GP-11` | macOS/iOS Release Signing, Notarization, App Sandbox & Compliance | Bash + Python + Entitlements/Plists | Full stubbed signing, compliance, SPM & mutation tests | Real codesign/archive compliance |
| `GP-12` | Verification Infrastructure, Guardrails, Formal Specs & PR Evidence | Python + Workflows + CODEOWNERS | Full self-tests, anti-tamper, 17 acceptance scenarios | Same |

---

## 2. Critical Findings Resolved Immediately in This Initiative

1. **Weakened Duplicate URL Sanitization (`web/src/server/releases.ts`) — FIXED (`INC-002`):**
   `releases.ts` maintained its own `ALLOWED_DOWNLOAD_HOSTS` and omitted repo-prefix, port, userinfo, and path-traversal checks. Consolidated onto one canonical `web/src/server/urlPolicy.ts` enforced by `ARCH-001`.
2. **Sparkle Appcast Cache Stampede (`web/src/server/appcast.ts`) — FIXED (`INC-001`):**
   `appcast.ts` lacked `inflightFetch` coalescing. Added single-flight coalescing, verified via `AppcastProxyCache.tla` (TLC) + 100-way concurrency Vitest test + `ARCH-005` + `MUT-06`.
3. **Appcast XML Regex Bypasses (`web/src/server/appcast.ts`) — FIXED (`INC-003`):**
   `\burl=` matched `data-url=`; `<sparkle:releaseNotesLink>` was bypassed by alternate namespace prefixes (`<s:releaseNotesLink>`); `<![CDATA[` and `<description>` scripts were unchecked; UTF-16 `.length` differed from UTF-8 bytes. Hardened and covered by adversarial/property tests + `MUT-07`/`MUT-08`/`MUT-09`.
4. **Live Internal Changelog Leaks (`web/src/data/changelog.ts`, `scripts/generate_appcast.py`) — FIXED (`INC-004`):**
   `tooling` was absent from `INTERNAL_SCOPES` and comma-separated scopes (`**web,tooling:**`) bypassed filtering. Aligned both TS and Python parsers with cross-language parity tests.
5. **Unhandled `ValueError` Crash on Malformed Port (`scripts/generate_appcast.py`) — FIXED (`INC-005`):**
   Added `ValueError` handling, `previous_xml` byte cap, and duplicate `sparkle:version` rejection.
6. **Comment-Bypassable Synthesis Catalog Check (`scripts/verify_synthesis_catalog_sync.py`) — FIXED (`INC-006`):**
   Implemented string-literal-aware Swift comment stripping before revision/repo validation and required non-empty SPDX licenses on every pack.
7. **Desktop Benchmark Metric-Rename / Gate-Flip Bypass (`benchmarks/desktop/run.go`) — FIXED (`INC-007`):**
   `compare()` now iterates `base.Metrics`, fails closed on dropped/renamed gated metrics, and enforces `b.Gate || c.Gate` (verified by `TestCompareFailsOnDroppedOrWeakenedGatedMetric`).
8. **CI Zero-Execution & Anti-Tamper Blind Spots (`.github/workflows/*`, missing `CODEOWNERS`) — FIXED:**
   Added `.github/CODEOWNERS`, base-branch anti-tamper & `AGENTS.md` preservation checks, change-impact engine, `pyyaml` enforcement, Playwright execution of `test_smart_text_fit.py` in CI, `test_dictation.py` in macOS CI, `TranscribeCpp` path trigger in `speech-tracking.yml`, and scheduled Tier 5 verification workflow.

---

## 3. Prioritized Remaining Limitations & Open Native-Swift Risks

Tracked with exact `file:line` references in [`verification/audit/risk-inventory.json`](./risk-inventory.json). Because this verification environment runs on Linux without Xcode/`swiftc`, native Swift runtime changes are tracked for macOS-verified follow-up PRs rather than modified blind without Swift compilation:

1. **`ModelRepositoryStore.swift` / `ModelDownloadManager.swift` / `SpeechModelCatalog.swift` (High):** Untrusted Hugging Face `rfilename` path traversal, force-unwrapped `downloadURL`, cancel/restart `tasks[filename]` race, and `@unchecked Sendable` `PartialFileWriter` continuation race.
2. **`ScriptLibrary.swift` / `ScriptLibraryStore.swift` / `AppModel.swift` (High):** Unreadable/corrupt `scripts.json` collapses to `[]` and overwrites with `[welcome]` without backup (unlike `snippets.json`'s 4-state `SnippetLoadResult`).
3. **`DirectorServer.swift` (High):** `.webDirector` scraped LAN token permits `.stop` followed by `.setText` while a local take is active, and shared `maxAuthenticatedConnections = 5` pool allows web sockets to starve iOS Studio Remote clients.
4. **`SectionRuntimeBudget.swift:733-775` (High):** `SectionRuntimeScanner.countSpokenWords` skips `[LOCKED: ...]` sponsor read blocks as 0 words, diverging from `PromptScript`.
5. **`TakeTimelineRecorder.swift:646-763` & `TakeExporters.swift:532,1117,1279` (High):** Multi-page revisit + mid-take inline expansion can collide `wordIndex` with next page; several exporter sort paths lack `!isFinite` (`NaN`) guards.
6. **`Textream.xcodeproj/project.pbxproj:777` (High):** `Textream` target's `AppStore` build configuration still references `Info.plist` instead of `Info-AppStore.plist` (distinct from the `TextreamAppStore` target).
7. **`ScriptImporter.swift` / `KeynoteIWAReader.swift` (Medium-High):** Oversized local imports (>512 KiB / >200 pages) are not clamped at library insertion and can wedge LAN sync; missing `O_NOFOLLOW | O_NONBLOCK` FIFO guards.
8. **`ScriptSyncEngine.swift` (Medium-High):** `DanteFolder` push uses `.changedKeys` instead of `.ifServerRecordUnchanged`; APNs silent push skips `fetchAllFolders()`; >30-day offline tombstone pruning can resurrect deleted scripts (modeled in `ScriptTrashAndSync_Buggy.tla`).
9. **`OBSSyncCoordinator.swift:136-142` & `OBSWebSocketClient.swift:120-125, 469-473` (Medium-High):** Disconnect callback fires before `recordingState = .unknownDisconnected` reset; `beginPrompterLaunch` in `.syncedRecording` drops ownership (modeled in `OBSSyncStateMachine_Buggy.tla`).
10. **Platform & Administrative Limitations:**
    - `xcodebuild`, `swift test`, and `benchmarks/speech-tracking -check` require Apple macOS runners (`macos-26`) and cannot execute on Linux VMs.
    - Repository-level GitHub branch protection rules, merge queues, and admin bypass restrictions are controlled in GitHub repository settings outside Git; `.github/CODEOWNERS` and CI checks enforce what is verifiable in-repo.

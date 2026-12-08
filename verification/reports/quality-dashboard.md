# Engineering Quality & Verification Posture Dashboard

- **Generated (UTC):** `2026-12-08T15:34:51.495781+00:00`
- **Registered / Protected Golden Paths:** `12 / 12`
- **Business Invariants (Pos + Neg Verified):** `16 / 16`
- **Registered Incident Regressions:** `7`
- **Unprotected Critical Files:** `0`
- **Architectural Violations:** `0`
- **Verification Integrity Violations:** `0`
- **Dependency Graph:** `167` nodes, `496` edges
- **Change-Impact Analysis Accuracy:** `100.0%`

## 1. Measured Guarantees (Executed Live)

| Check | Status | Duration | Details |
| --- | --- | --- | --- |
| Static Guardrails | **PASS** | `12.99s` | `0` error(s) |
| Golden Path Registry | **PASS** | `0.02s` | `0` error(s) |
| Architectural ADR Rules | **PASS** | `0.33s` | `0` violation(s) |
| Verification Integrity & AGENTS.md | **PASS** | `1.45s` | `0` violation(s) |
| Formal TLA+ (TLC) | **PASS** | `33.32s` | Executed=`True`, Specs=`8` |
| Mutation Testing | *Not run in fast mode* | `0s` | Run `cli.py mutate` or `cli.py dashboard --with-mutations` |

## 2. Inferred / Platform-Gated Coverage

- Swift static concurrency & cross-platform purity scanned: `292` Swift files.
- macOS-runner-only Golden Paths (`xcodebuild` / `speech-tracking`): `GP-01, GP-03, GP-06, GP-07`.

## 3. Unverified Behavior & Prioritized Open Risks

- Audit risks fixed in this initiative: `9`
- Remaining open/platform-limited risks: `11`

| Risk ID | Severity | Golden Path | Status | Summary |
| --- | --- | --- | --- | --- |
| `RISK-009` | `high` | `GP-08` | `open-macos-verified-followup` | Untrusted HF rfilename path traversal, force-unwrapped downloadURL, and cancel/restart PartialFileWriter race |
| `RISK-010` | `high` | `GP-02` | `open-macos-verified-followup` | Unreadable or corrupt scripts.json collapses to [] and overwrites library with welcome script without backup |
| `RISK-011` | `high` | `GP-04` | `open-macos-verified-followup` | Scraped .webDirector token allows .stop + .setText local-take takeover and shares 5-slot pool with iOS PIN clients |
| `RISK-012` | `high` | `GP-06` | `open-macos-verified-followup` | [LOCKED: ...] sponsor blocks undercounted as 0 words in SectionRuntimeScanner and ScriptMetrics |
| `RISK-013` | `high` | `GP-07` | `open-macos-verified-followup` | Multi-page revisit + inline expansion can collide wordIndex across pages; unfiltered NaN sort in exporters |
| `RISK-015` | `medium` | `GP-03` | `open-macos-verified-followup` | Oversized local imports (>512 KiB / >200 pages) can wedge LAN sync; missing O_NOFOLLOW/O_NONBLOCK FIFO guards |
| `RISK-016` | `medium` | `GP-02` | `open-macos-verified-followup` | DanteFolder push uses .changedKeys, APNs skips folder merge, and >30d offline tombstone pruning can resurrect scripts |
| `RISK-017` | `medium` | `GP-05` | `open-macos-verified-followup` | OBS disconnect callback fires before safety state reset; beginPrompterLaunch during syncedRecording drops ownership |
| `RISK-018` | `medium` | `GP-11` | `open-macos-verified-followup` | notarytool --password visible in process args; OBS password stored in plaintext UserDefaults |
| `RISK-019` | `low` | `GP-12` | `accepted-platform-limitation` | Branch protection rules, required status checks, merge queues, and admin bypass controls require GitHub repository admin configuration |
| `RISK-020` | `medium` | `GP-01` | `open-macos-verified-followup` | Standalone swiftc dictation regression harness is missing newer HighlightingTextEditor dependencies (SectionFocusTargetResolver, SpeakabilityUTF16Range, SlashCommandDetector, StageCueParser) and fails compilation on macOS CI |

# Implementation Plan — Issue #35: Instant Auto-Rough-Cut Timeline Export (`.FCPXML` / `.EDL`)

- **Issue:** [PlaybookMediaLLC/dante-creator-studio#35](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/35)
- **Target Branch:** `feat/issue-35-auto-rough-cut-export` (branched from `master`)
- **Policy Compliance:** Follows `AGENTS.md`, `CLAUDE.md`, and `.agents/skills/pr-video-evidence/SKILL.md`
- **Status:** Revised after 9-reviewer council review (see Section 10 Decision Log)

---

## 1. Problem Statement

Creators spend 1–3 hours per video scrubbing raw A-roll footage to manually slice out stumbled takes and long dead-air silences, while post-hoc AI transcription tools still misidentify which repeated line was the intended clean pass. Because Dante for Creators already captures word-level timestamps with monotonic retake pass indices (`TakeTimelineRecorder` / `TakeTranscriptRecord.wordTimings`) and timeline markers live during filming, Dante can deterministically solve the clean-pass cut list (`RoughCutBuilder`), quantify exact time saved (`retakes + silence removed`), surface a preview savings badge in post-take summary UI (`StudioTakeSummaryView`, `SavedRecordingsGallery`, and `TakesHistoryView`), and export ready-to-import `.FCPXML` v1.10 (with optional non-destructive disabled retake clips) and CMX 3600 `.EDL` rough-cut timelines for Final Cut Pro, DaVinci Resolve, and Premiere Pro.

---

## 2. Testable Acceptance Criteria

1. **AC-1 (Deterministic Clean-Pass Solver & Breath Padding):**
   - `RoughCutBuilder.build(from:options:)` deterministically removes stumbled/overwritten retake spans (even when shorter than `minSilenceToCutSeconds`) and dead-air silences `>= minSilenceToCutSeconds` (default `1.2s`) while preserving configurable `prePadSeconds` (default `0.12s`) and `postPadSeconds` (default `0.18s`) breath padding without clipping consonant attacks, overlapping adjacent clips, or leaking discarded retake speech into kept clips.
   - Runs in strictly $O(N \log N + C + R)$ time with index-based clean/discarded partitioning, pre-sort `NaN`/non-finite/negative/inverted timestamp sanitization, and backfill-overlap clamping (`clipStart = min(rawStart, max(rawStart - prePad, prevBarrier))`, `clipEnd = max(rawEnd, min(rawEnd + postPad, nextBarrier))`).
   - Verified with comprehensive unit tests and real `TakeTimelineRecorder` + `PromptMatcher` integration tests (`RoughCutBuilderTests.swift`, `CreatorFeaturesTests.swift`, `PerformanceAndQueryGuardrailTests.swift`).

2. **AC-2 (Valid `.FCPXML` v1.10 & CMX 3600 `.EDL` Rough-Cut Timelines):**
   - Both exporters share a single internal `RoughCutQuantizedTimeline` frame-quantization & marker-ownership pass so FCPXML and EDL produce frame-identical cuts.
   - `.FCPXML` v1.10 exporter emits DTD-valid XML (`<?xml version="1.0" encoding="UTF-8"?>`, `<!DOCTYPE fcpxml>`, `<fcpxml version="1.10">`) with rational `VideoTimebase` frame durations (all 10 cases: `23.976` through `60`), `<asset id="r2" ... format="r1" hasVideo="1" hasAudio="1" audioSources="1" audioChannels="2" audioRate="48000">` + `<media-rep kind="original-media" src="file:///<strictRFC3986EncodedBasename>"/>` (sanitized via `OBSWebSocketProtocol.sanitizeOutputFilename`, never leaking local paths or non-`file` URIs), monotonic post-quantization `<spine>` of `<asset-clip>` segments (`offset` strictly contiguous, `duration >= 1` frame, `start + duration <= asset.duration`, `sum(durations) == sequence.duration`), and kind-aware remapped `<chapter-marker>` (`posterOffset="0s"`, winning-chapter deduplication after clamping) and `<marker>` children strictly within `[clipStart, clipEnd - 1 frame]`.
   - CMX 3600 `.EDL` exporter emits valid header (`TITLE:`, `FCM: NON-DROP FRAME` / `DROP FRAME`), sequential 3-digit edit events (`001`..`999`, strict CMX 999-event cap) with aligned columns (`001  AX       AA/V  C        SRC_IN SRC_OUT REC_IN REC_OUT`), exact SMPTE ST 12-1 timecodes clamped below 24 hours (`00..23` hours, `frameDuration(SRC) == frameDuration(REC) >= 1`, `REC_IN[i] == REC_OUT[i-1]`), `* FROM CLIP NAME:` (extension-preserving sanitization), and `* COMMENT:` lines for owning clip markers.
   - Verified via an `XMLParserDelegate` DOM/DTD-order/rational-math validator (`shouldResolveExternalEntities = false`) and an independent inverse `parseSMPTE(_:timebase:)` decoder across all 10 `VideoTimebase` cases including 1-min and 10-min drop boundaries in `29.97 DF` and `59.94 DF`.

3. **AC-3 (Non-Destructive Disabled Retake Clips in `.FCPXML`):**
   - When `options.keepRetakesAsDisabledClips == true`, discarded retake passes (never pure silence gaps) are emitted in `.FCPXML` as connected `<asset-clip ref="r2" lane="\(lane)" offset="\(parentLocalOffset)" ... enabled="0"/>` children inside the anchor primary `<asset-clip>` **before** `<marker>` / `<chapter-marker>` children (exact FCPXML v1.10 DTD order).
   - Connected clip `offset` is strictly in the parent clip's **local media coordinate system** (`[parent.start, parent.start + parent.duration - 1 frame]`).
   - Lane assignment tracks **global sequence-timeline occupancy** (`laneOccupiedUntilSeqFrame: [Int: Int64]`) across the entire `<spine>` so disabled clips anchored to different primary clips can NEVER collide on the same lane; trailing retakes after the final clean clip anchor to the last primary clip.
   - Exposed both programmatically (`RoughCutOptions(keepRetakesAsDisabledClips: true)`) and via one-click `.roughCutFCPXMLKeepRetakes` export actions across macOS (`StudioTakeSummaryView`, `TakesHistoryView`, `TextreamApp`) and iOS (`SavedRecordingsGallery` context menu & `SavedRecordingPlayer`).

4. **AC-4 (Exact Time Saved in Post-Take Summary UI):**
   - `RoughCutSummary` partitions the exact complement `[0, effectiveOriginalDuration] \ keptClips` into disjoint cut gaps so `retakeSecondsRemoved + silenceSecondsRemoved == totalSavedSeconds` holds without drift (retake-adjacent transition pauses `< minSilenceToCutSeconds` belong to `retakeSecondsRemoved`; sub-gaps `>= minSilenceToCutSeconds` belong to `silenceSecondsRemoved`; 0-word takes return `isAvailable = false`, `0` saved, `0%`).
   - Single-sourced badge formatting on `RoughCutSummary`:
     - `badgeText`: `"Rough Cut ready · Cuts 4m 18s of retakes & silence (34% faster)"` (adapting to `"retakes"`, `"silence"`, `"<1s"` / `"<1%"` edge cases, or `"Rough Cut ready · Clean take (no cuts needed)"` when `totalSavedSeconds < 0.05`).
     - `compactBadgeText`: `"Rough Cut · -4m 18s (34%)"` for narrow rows/overlays.
     - `tilePillText`: `"-4m 18s"` (only when `hasCuts`) for compact iOS 2-column grid tiles.
     - `accessibilityDescription`: spoken full words (`"Rough cut ready. Cuts 4 minutes 18 seconds of retakes and silence, 34 percent faster."`) for VoiceOver.
   - Displayed in `StudioTakeSummaryView` (macOS post-take overlay summary), `TakesHistoryView` (macOS persisted take cards via lazy in-memory `TakeHistoryStore` cache), and `SavedRecordingsGallery` + `SavedRecordingPlayer` (iOS).

---

## 3. Out of Scope

- Direct binary video re-encoding / transcoding of rough-cut MP4/MOV files on device.
- Modifying `TakeTimelineRecorder`'s live word-timing capture heuristic or `VoiceActivityDetector` audio gating thresholds.
- Speculative `NotchSettings` numeric sliders for silence/pad thresholds (no Settings UI panel is requested by issue #35; `RoughCutOptions` carries all configurable defaults and bounds cleanly as a pure Shared API — logged as a follow-up if a Settings panel is later desired).
- Persisting derived `RoughCutSummary` into `TakeHistoryPersistence` `index.json` (kept strictly derived & cached in memory in `TakeHistoryStore` / `SavedRecordingsStore` so `index.json` stays lean, never goes stale, and works identically for pre-existing historical takes).
- Arbitrary external `mediaFileURL: URL` probing or `FCPXMLShotMarker` bridging (no issue #35 production caller supplies either; `obsOutputFilename` / sanitized basename covers 1-click NLE relink safely under App Sandbox).
- Altering App Sandbox entitlements, signing scripts, privacy manifests, or silent marketing assets (`docs/video.mp4`, `docs/video.gif`).

---

## 4. Open Questions & Recorded Sensible Defaults

No open questions conflict with the codebase or require design clarification. Sensible defaults:

1. **Default `RoughCutOptions`:** `minSilenceToCutSeconds = 1.2`, `prePadSeconds = 0.12`, `postPadSeconds = 0.18`, `keepRetakesAsDisabledClips = false` (all clamped & finite-sanitized inside `RoughCutOptions.init`).
2. **One-click UX for disabled retakes (`AC-3`):** Modeled as 3 explicit `TakeExportFormat` cases (`.roughCutFCPXML`, `.roughCutFCPXMLKeepRetakes`, `.roughCutEDL`) with distinct filenames (`-RoughCut.fcpxml`, `-RoughCut-WithRetakes.fcpxml`, `-RoughCut.edl`), keeping `NotchSettings`, `TextreamService`, `TakeHistoryPersistence`, and all existing `onRequestExport` callback signatures completely unchanged and consistent across macOS & iOS.
3. **Media filename & relink URI:** Resolved via single shared `resolveSafeMediaFilename(record:mediaFilename:)`: uses `OBSWebSocketProtocol.sanitizeOutputFilename(mediaFilename ?? record.obsOutputFilename)`, falling back to `"\(TakeExportFormat.sanitizedFilenameStem(from: record.scriptTitle))-Source.mov"`. FCPXML `<media-rep src>` percent-encodes the basename using strict RFC 3986 unreserved characters (`A-Za-z0-9-._~`) + `NLEMarkerExporter.xmlEscape` as `file:///<encoded>` (zero local path/username leakage, zero traversal or XML breakage).
4. **Disabled retake lanes in `.FCPXML`:** Positive lanes (`lane="1"`, `lane="2"`, ...) allocated via global sequence-timeline occupancy tracking across the entire `<spine>`, keeping above the primary storyline (Track V2+) and never colliding with synthetic audio lanes `-1`/`-2`.
5. **CMX 3600 `.EDL` format:** Record timeline starts at `00:00:00:00` (`00:00:00;00` for DF), hardcoded reel `AX` padded to 8 chars (`AX      `), track `AA/V`, hard cut `C`, SMPTE timecodes clamped `< 24h`, `* FROM CLIP NAME:` (preserving extension if length-capped), and `* COMMENT:` lines for remapped markers.
6. **Leading/trailing silence below threshold:** Kept to `0.0` / `effectiveOriginalDuration` when `< minSilenceToCutSeconds` and no discarded retake lies in the margin.
7. **Zero-cut clean take & 0-word takes:** Clean takes (`keptClipCount > 0`, `totalSavedSeconds < 0.05`) render `"Rough Cut ready · Clean take (no cuts needed)"`. 0-word takes return `isAvailable = false`, `0` saved, disable Rough Cut UI actions, and fall back to a valid `>= 1`-frame `<gap>` if `exportFCPXML` is called programmatically.

---

## 5. Files to Change

| Action | File | Purpose |
| --- | --- | --- |
| **Modify** | `Textream/Shared/OBSWebSocketProtocol.swift` | Mark `sanitizeOutputFilename(_:)` and its private helper `stripControlAndBidiScalars(_:)` `nonisolated` so Swift 6 `nonisolated` shared exporters can call them without actor-isolation errors. |
| **Create** | `Textream/Shared/RoughCutBuilder.swift` | `nonisolated` + `Sendable` types (`RoughCutOptions`, `RoughCutClip`, `RoughCutDiscardedClip`, `RoughCutSummary`, `RoughCutPlan`), $O(N \log N)$ clean-pass solver (`RoughCutBuilder.build`), shared internal `RoughCutQuantizedTimeline`, `.FCPXML` v1.10 exporter (`exportFCPXML`), and CMX 3600 `.EDL` exporter (`exportEDL`) separated cleanly with `// MARK:` sections. |
| **Modify** | `Textream/Shared/TakeExporters.swift` | Add `.roughCutFCPXML`, `.roughCutFCPXMLKeepRetakes`, `.roughCutEDL` to `TakeExportFormat` with centralized capability metadata (`isRoughCutFormat`, `requiresWordTimings`, `markerAndCaptionFormats`, `roughCutFormats`, `isEnabled(hasCaptions:hasMarkers:)`, `disabledHelpText(hasCaptions:hasMarkers:)`, `sanitizedFilenameStem(from:)`, `-RoughCut` / `-RoughCut-WithRetakes` filename suffixes, backward-compatible `render(record:frameRate:roughCutOptions:)`). Move `forIntegerFPS(_:)` onto `VideoTimebase`. Widen `NLEMarkerExporter.chapterPriority(for:)` + shared winning-chapter helper & `sanitizeEDLField` (with bidi/FFFE/FFFF stripping). Harden `TakeSidecarPersistence` (`maxSidecarBytes = 16 MB`, symlink rejection, iOS file protection on `save`, cleanup on failure in `writeTemporaryExport`, `pruneStaleTemporaryExports`). |
| **Modify** | `Textream/Textream/TakeSessionController.swift` | Compute `roughCutSummary: RoughCutSummary?` once on `FinalizedTake` during `finalizeAndPersist` so `StudioTakeSummaryView` never re-runs the solver in SwiftUI `body`. |
| **Modify** | `Textream/Textream/TakeHistoryStore.swift` | Add lightweight `@ObservationIgnored` / published in-memory `[UUID: RoughCutSummary]` cache populated on `saveTake`, hydrated asynchronously on `backgroundIOQueue` (never blocking `@MainActor` or writing to disk), and evicted on `deleteTake` / `deleteTakes`. |
| **Modify** | `Textream/Textream/NotchOverlayController.swift` | Update `StudioTakeSummaryView` (preserving backward-compatible initializer order & signature) with compact/standard layout, WCAG AA `DantePalette` Preview Savings Badge, and single compact `Rough Cut ▾` menu (`FCPXML`, `FCPXML + Disabled Retakes`, `EDL`). Clamp `NotchOverlayView.effectiveTextAreaHeight` during `isDone`, hide unclickable chips when `followingCursor`, and fix `scheduleAutoDismiss()` to respect VoiceOver, menu interaction, and readable dwell time (4.5s when rough cut actions exist). |
| **Modify** | `Textream/Textream/TextreamService.swift` | Defer `format.render(...)` in `exportTake` until `NSSavePanel` confirmation (`response == .OK`) so canceling never stalls `@MainActor` or wastes memory on large takes. |
| **Modify** | `Textream/Textream/TextreamApp.swift` | Update `Menu("Export Last Take")` to use `format.isEnabled(hasCaptions:hasMarkers:)` with visual divider between Captions/Markers and Rough Cut timelines. |
| **Modify** | `Textream/Textream/TakesHistoryView.swift` | Keep existing 396pt chip bar on `TakeExportFormat.markerAndCaptionFormats`, update `isFormatDisabled` / `helpText` to delegate to `TakeExportFormat`, and add a compact Rough Cut row (WCAG AA badge + `Rough Cut ▾` menu or `Cut XML`/`Cut EDL` buttons, muted/hidden when `isMissingSidecar || !entry.hasCaptions`). |
| **Modify** | `Textream/TextreamiOS/Capture/SavedRecordingsStore.swift` | Inject `sidecarPersistence: TakeSidecarPersistence = TakeSidecarPersistence()` into initializers. Replace synchronous disk I/O with lightweight `@MainActor` metadata cache (`SidecarBadgeMetadata`: `hasSidecar`, `hasWordTimings`, `roughCutSummary`, ~80 bytes/entry — zero full-record RAM bloat) hydrated asynchronously off `@MainActor`, invalidated on `saveTakeRecord` / `forget`, plus `pruneStaleTemporaryExports` on init and lazy export helper for `Transferable`. |
| **Modify** | `Textream/TextreamiOS/Views/SavedRecordingsGallery.swift` | Replace eager `ForEach(TakeExportFormat.allCases)` disk-writing `ShareLink`s with lazy `Transferable` (`TakeExportTransferable`) + `markerAndCaptionFormats` grouped under `"Captions & Markers"` submenu and `Section(summary.badgeText)` for Rough Cut exports. Add top-trailing high-contrast `tilePillText` (`!isSelecting && summary.hasCuts`) + VoiceOver `.accessibilityValue` on `recordingTile`, and top safe-area full Preview Savings Badge + toolbar export menu in `SavedRecordingPlayer`. |
| **Create** | `Textream/TextreamTests/RoughCutBuilderTests.swift` | Comprehensive XCTest suite covering AC-1..AC-4, real `TakeTimelineRecorder` + `PromptMatcher` integration, `XMLParserDelegate` DOM/DTD/rational validator, independent inverse `parseSMPTE` EDL validator across all 10 timebases + 999 cap, hostile security/URI/bidi/NaN inputs, `TakeExportFormat` contract, and constrained-width `StudioTakeSummaryView` / `TakesHistoryView` hosting. |
| **Modify** | `Textream/TextreamTests/PerformanceAndQueryGuardrailTests.swift` | Add 2k vs 20k word `RoughCutBuilder` build + FCPXML (with disabled retakes) + EDL throughput & sub-quadratic scaling guardrail test. |
| **Modify** | `Textream/TextreamTests/EndToEndWorkflowGuardrailTests.swift` | Extend E2E workflow guardrail to verify rough-cut `.fcpxml` (clean + disabled retakes) and `.edl` export from persisted take records. |
| **Modify** | `Textream/TextreamiOSTests/CreatorFeaturesTests.swift` | Add isolated Swift Testing `@Test` cases for `RoughCutBuilder` on iOS and `SavedRecordingsStore` metadata hydration, cache invalidation, and lazy rough-cut `.fcpxml`/`.edl` export URLs. |

---

## 6. Existing Code Reused (and Why Close Matches Don't Fit As-Is)

- **Reused directly:**
  - Clean-pass winner rule matching `TakeTranscriptRecord.resolvedWordTimings(cleanPassOnly: true)` (`TakeTimelineRecorder.swift`), implemented in a single $O(N)$ index-based partition pass with pre-sort `NaN` sanitization.
  - `VideoTimebase` (`TakeExporters.swift`) + `VideoTimebase.forIntegerFPS(_:)` for exact GCD-reduced rational FCPXML times and frame snapping.
  - `NLEMarkerExporter.formatSMPTE(frameNumber:timebase:)`, `xmlEscape(_:)`, `sanitizeEDLField(_:maxLength:)`, `chapterPriority(for:)`, and shared winning-chapter selection helper (`TakeExporters.swift`).
  - `OBSWebSocketProtocol.sanitizeOutputFilename(_:)` (marked `nonisolated` in `OBSWebSocketProtocol.swift`).
  - `TakeExportFormat.sanitizedFilenameStem(from:)`, `TakeExportFormat.suggestedFilename(...)`, and `TakeSidecarPersistence.writeTemporaryExport(...)`.
- **Why close matches don't fit as-is:**
  - `NLEMarkerExporter.exportFCPXML` emits a single uncut `<gap>` with markers (no trimmed `<asset-clip>` spine, no `<asset>` video/audio resource, no disabled retake B-lanes); keeping it untouched preserves 100% compatibility with existing marker exports and tests.
  - `NLEMarkerExporter.exportDaVinciEDL` emits 1-frame `V`-only marker events; rough-cut `.EDL` requires contiguous `AA/V` cut events with exact `SRC` == `REC` frame durations starting at `00:00:00:00`.
  - `CaptionExporter.buildCues` splits speech every 42 columns / 4.5s for readability, which would shatter continuous takes into artificial jump cuts; `RoughCutBuilder` cuts strictly on retakes and dead-air gaps `>= minSilenceToCutSeconds`.

---

## 7. Implementation Steps (In Order)

1. **Create branch:** `git checkout -b feat/issue-35-auto-rough-cut-export` from `master`.
2. **Core Solver, Shared Helpers & Exporters (`OBSWebSocketProtocol.swift`, `TakeExporters.swift`, `RoughCutBuilder.swift`):**
   - Mark `OBSWebSocketProtocol.sanitizeOutputFilename` & helper `nonisolated`.
   - Update `TakeExporters.swift` with shared helpers (`VideoTimebase.forIntegerFPS`, `chapterPriority`, winning-chapter helper, bidi-safe `xmlEscape` & `sanitizeEDLField`, `sanitizedFilenameStem`), new `TakeExportFormat` cases + metadata, and hardened `TakeSidecarPersistence`.
   - Implement `Textream/Shared/RoughCutBuilder.swift` (`RoughCutOptions`, `RoughCutClip`, `RoughCutDiscardedClip`, `RoughCutSummary`, `RoughCutPlan`, $O(N \log N)$ solver, shared `RoughCutQuantizedTimeline`, FCPXML v1.10 & CMX 3600 EDL exporters).
   - Run `python3 -B tooling/guardrails/cli.py static`.
   - Commit: `feat(rough-cut): add RoughCutBuilder solver and FCPXML/EDL rough-cut exporters`.
3. **macOS Session, History Cache, Service & UI (`TakeSessionController.swift`, `TakeHistoryStore.swift`, `TextreamService.swift`, `NotchOverlayController.swift`, `TextreamApp.swift`, `TakesHistoryView.swift`):**
   - Precompute `roughCutSummary` on `FinalizedTake`, add background-hydrated summary cache on `TakeHistoryStore`, defer `format.render` in `TextreamService.exportTake` until Save confirmation.
   - Update `StudioTakeSummaryView` (compact/standard density, WCAG AA badge, `Rough Cut ▾` menu, `isDone` height floor, `scheduleAutoDismiss` VoiceOver/menu safety), `TextreamApp`, and `TakesHistoryView`.
   - Run `python3 -B tooling/guardrails/cli.py static`.
   - Commit: `feat(macos): add Rough Cut savings badge and FCPXML/EDL export UI`.
4. **iOS Store Caching & Gallery UI (`SavedRecordingsStore.swift`, `SavedRecordingsGallery.swift`):**
   - Add injectable `sidecarPersistence`, lightweight async-hydrated `SidecarBadgeMetadata` cache (zero full-record RAM bloat, zero disk I/O in `body`), and lazy `TakeExportTransferable`.
   - Update `SavedRecordingsGallery` (`recordingTile` pill + VoiceOver value, lazy grouped `.contextMenu` with `Section(summary.badgeText)`, and `SavedRecordingPlayer` top savings banner + export menu).
   - Run `python3 -B tooling/guardrails/cli.py static`.
   - Commit: `feat(ios): add Rough Cut savings badge and lazy exports in SavedRecordingsGallery`.
5. **Comprehensive Unit, Integration, Security & Performance Tests (`RoughCutBuilderTests.swift`, `PerformanceAndQueryGuardrailTests.swift`, `EndToEndWorkflowGuardrailTests.swift`, `CreatorFeaturesTests.swift`):**
   - Implement all test suites mapped in Section 8.
   - Run `python3 -B tooling/guardrails/cli.py static` and `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`.
   - Commit: `test(rough-cut): add solver, FCPXML/EDL validator, security, perf, and iOS tests`.
6. **Independent Engineering Review (`AGENTS.md` §2.1):**
   - Dispatch `senior-code-critic`, `review-changes`, `ponytail-review`, plus domain specialists (SwiftUI/UI/Accessibility & NLE/Security).
   - Resolve every blocking finding and verify independently.
7. **Draft PR, Remote macOS/iOS CI & Narrated PR Video Evidence (`AGENTS.md` §2.2):**
   - Push branch and open draft PR with `Closes #35`, watch `ci-apple.yml` (`macos-26` `TextreamTests`, `TextreamiOSTests`, AppStore archive, Intel build) and `guardrails.yml` until 100% green on the exact head commit SHA.
   - Generate narrated PR video evidence (`tooling/pr-video-evidence/cli.py`), validate with `cli.py validate`, inspect `ffprobe` streams & keyframes visually, and update draft PR description with decision log, check results, and `pr-video-evidence` block.

---

## 8. Test Plan by Acceptance Criterion

| AC | Verification Tests |
| --- | --- |
| **AC-1** | `RoughCutBuilderTests`: (1) single & 3-pass nested retakes cut even when `< minSilenceToCutSeconds`; (2) real `PromptMatcher` + `TakeTimelineRecorder` Smart Retake, partial page revisit, and forward/backward OBS `anchorStart` rebase; (3) leading/internal/trailing silence cuts vs `< threshold` preservation; (4) `prePad`/`postPad` clamping without clipping consonant attacks, bleeding into discarded retakes, or inverting overlapping backfill words; (5) short-threshold merge for silence-only without merging across retakes; (6) hostile `NaN`/`.infinity`/negative/inverted/0-word/1-word inputs; (7) `PerformanceAndQueryGuardrailTests` 2k vs 20k word linear-scaling & wall-clock guardrail. |
| **AC-2** | `RoughCutBuilderTests`: (1) `XMLParserDelegate` DOM validator (`shouldResolveExternalEntities = false`) across all 10 `VideoTimebase` cases verifying `<fcpxml version="1.10">`, `<asset hasVideo="1" format="r1" hasAudio="1">`, `asset.duration >= max(end)`, strict rational continuity, and `sum(clip.duration) == sequence.duration`; (2) kind-aware marker remapping (`0.0s` chapters in cut leading silence, inter-page chapters, exact boundary clamping `[start, end - 1]`, winning-chapter deduplication, `.retake` omission); (3) independent inverse `parseSMPTE(_:timebase:)` verifying every CMX 3600 `.EDL` line across all 10 timebases (including `29.97 DF` & `59.94 DF` across 1-min and 10-min drop marks), `SRC == REC` duration parity, contiguous `REC_IN`, `AX`/`AA/V` alignment, `< 24h` clamping, 999-event cap & marker scoping, `* FROM CLIP NAME:` & `* COMMENT:`; (4) hostile XML/URI/EDL/bidi/path-traversal security tests; (5) `TakeExportFormat` contract test. |
| **AC-3** | `RoughCutBuilderTests`: (1) `keepRetakesAsDisabledClips == false` emits zero `enabled="0"` clips; (2) `keepRetakesAsDisabledClips == true` emits `<asset-clip lane="1" enabled="0"/>` with `offset` strictly in parent clip's local media range `[parent.start, parent.start + parent.duration - 1]` and BEFORE `<marker>`/`<chapter-marker>` children; (3) cross-clip overlapping retakes (long Retake 1 on Clip 1 + Retake 2 on Clip 2) allocate distinct global lanes (`lane="1"`, `lane="2"`); (4) trailing retakes after final clean clip anchor safely to last primary clip; (5) pure silence gaps never emit disabled clips; (6) `.roughCutFCPXMLKeepRetakes` end-to-end dispatch test. |
| **AC-4** | `RoughCutBuilderTests`, `EndToEndWorkflowGuardrailTests`, `CreatorFeaturesTests`: (1) conservation law `retakeSecondsRemoved + silenceSecondsRemoved == totalSavedSeconds` & `kept + saved ≈ original` across hybrid pause+retake takes; (2) exact badge copy (`"Rough Cut ready · Cuts 4m 18s of retakes & silence (34% faster)"`, retake-only, silence-only, `<1s`/`<1%`, clean-take, `compactBadgeText`, `tilePillText`, spoken `accessibilityDescription`); (3) `TakeHistoryStore` background summary cache & eviction; (4) `StudioTakeSummaryView` / `TakesHistoryView` constrained-width hosting & enablement checks; (5) isolated `SavedRecordingsStore` metadata hydration, cache invalidation on `saveTakeRecord`/`forget`, and lazy rough-cut `.fcpxml`/`.edl` export URLs. |

---

## 9. Risks & Rollback Plan

### Risks
1. **FCPXML DTD ordering, local-coordinate offsets, or global lane collisions:** Mitigated by shared `RoughCutQuantizedTimeline`, global `laneOccupiedUntilSeqFrame` tracking, explicit `(connectedClips + markerLines)` emission order, and the `XMLParserDelegate` DOM validator in tests.
2. **Swift 6 strict concurrency (`SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on iOS):** Mitigated by explicitly marking all `RoughCutBuilder.swift` types and `OBSWebSocketProtocol.sanitizeOutputFilename` as `nonisolated` + `Sendable`, keeping caches `@MainActor`-isolated with zero new `@unchecked Sendable`, and verifying on `macos-26` CI (`ci-apple.yml`).
3. **UI clipping or auto-dismiss regression in macOS Notch/Floating overlays & iOS tiles:** Mitigated by responsive compact/standard `StudioTakeSummaryView` (`Rough Cut ▾` menu), `isDone` height floor, VoiceOver/menu-aware `scheduleAutoDismiss()`, WCAG AA `DantePalette` tokens, and top-trailing iOS tile pill only when `!isSelecting && summary.hasCuts`.
4. **No local `xcodebuild` on Linux VM:** Mitigated by running static guardrails + Python tests locally after every step and validating full `TextreamTests`, `TextreamiOSTests`, AppStore archive, and Intel `x86_64` Release build on GitHub Actions `macos-26` runners before completing.

### Rollback Plan
- Zero schema changes to `index.json` (`TakeHistoryPersistence.swift` untouched) and zero new `UserDefaults` keys (`NotchSettings.swift` untouched).
- All core logic is isolated in `Textream/Shared/RoughCutBuilder.swift`.
- Rolling back is a clean `git revert` with zero data migration or downgrade risk.

---

## 10. Council Review Decision Log

| Recommendation | Reviewer | Verdict | Reason |
| --- | --- | --- | --- |
| Fix FCPXML connected clip `offset` (parent-local media coordinates) and global cross-clip lane occupancy tracking | Correctness (#1), Failure Modes (#2) | **Accept** | P0 correctness fix: prevents FCP/Resolve validation rejection on connected clip offsets and cross-clip `lane="1"` collisions. |
| Mark `OBSWebSocketProtocol.sanitizeOutputFilename` (+ helper) and all `RoughCutBuilder.swift` types `nonisolated` + `Sendable` | Correctness (#2), API (#1), Maintainability (#8) | **Accept** | P0 Swift 6 strict-concurrency compile fix required by `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on iOS/test targets. |
| Index-based clean/discarded partitioning, pre-sort `NaN` sanitization, and backfill-overlap clamping in solver | Correctness (#3), Failure Modes (#1, #6) | **Accept** | P0/P1 correctness fix: prevents `Array.sorted` UB on `NaN`, duplicate-sample misclassification, and inverted/bleeding clip bounds. |
| Partition exact complement cut gaps for `retakeSecondsRemoved + silenceSecondsRemoved == totalSavedSeconds`, 0-word guard, and `<1s`/`<1%` badge formatting | Correctness (#4), Failure Modes (#5, #6) | **Accept** | P1 correctness fix: guarantees AC-4 exact additive math and avoids false `"100% faster"` or `"Cuts 0s"` badges. |
| Enforce `<asset format="r1" hasVideo="1" hasAudio="1">`, `assetDuration >= max(end)`, and post-quantization monotonicity | Correctness (#5), Failure Modes (#2) | **Accept** | P0/P1 FCPXML correctness fix: prevents audio-only imports, asset-bounds overruns, and duplicated frames. |
| Kind-aware marker remapping (`0s` & inter-page chapters forward to next clip, omit `.retake`, clamp before chapter dedup) | Correctness (#6), Failure Modes (#7) | **Accept** | P1 correctness fix: preserves opening and inter-page chapters when leading/inter-page silence is cut. |
| Fix CMX 3600 `AX`/`AA/V` column alignment, `<24h` SMPTE clamping, and strict 999-event marker scoping | Correctness (#7), Security (#6), Failure Modes (#9) | **Accept** | P1/P2 EDL correctness & safety fix: prevents 4-digit NDF hour overflow, DF 24h wraparound, and column misalignment. |
| Single `resolveSafeMediaFilename` helper with strict RFC 3986 unreserved single-segment encoding + `xmlEscape`; drop unused `mediaFileURL: URL?` | Security (#1), Simplicity (#5) | **Accept** | P1 security & simplicity win: prevents path traversal, `&`/`'` XML breakage, and local path/username PII leakage by design. |
| Strip Unicode bidi & `U+FFFE`/`U+FFFF` in `xmlEscape` & `sanitizeEDLField`, preserve `.ext` on EDL filename cap, hardcode `AX` reel | Security (#2, #5) | **Accept** | P1/P2 security fix: blocks EDL line-break injection, bidi UI spoofing, and extension stripping. |
| Eliminate eager disk writes in `SavedRecordingsGallery` `.contextMenu` via lazy `Transferable`, prune stale `DanteTakeExports/`, clean up failed writes | Performance (#1), Security (#3), Failure Modes (#8), UX (#8) | **Accept** | P0/P1 perf & privacy fix: stops writing 8 temp files on menu open and prevents orphaned transcript files in `tmp/`. |
| Cap `TakeSidecarPersistence.load` at 16 MB, reject symlinks, add iOS file protection on `save` | Security (#4, #7) | **Accept** | P1/P2 defense-in-depth hardening against corrupt/oversized sidecars and consistent iOS at-rest protection. |
| Keep `RoughCutBuilder` strictly pure/in-memory (no `FileManager` probing) and zero new `@unchecked Sendable` / `try!` / `fatalError` | Security (#7, #8), Test Coverage (#10) | **Accept** | Preserves App Sandbox entitlements and static guardrail ratchets. |
| Enforce $O(N \log N + C + R + M \log M)$ two-pointer solver & exporters + add 2k vs 20k scaling guardrail test | Performance (#2, #5), Test Coverage (#7) | **Accept** | P0/P1 performance guarantee for 2-hour / 50k-word takes. |
| Replace unbounded full `TakeTranscriptRecord` cache in `SavedRecordingsStore` with lightweight async-hydrated `SidecarBadgeMetadata` cache (~80 B/entry) + injectable `sidecarPersistence` | Performance (#3), Maintainability (#7), Test Coverage (#5), API (#5) | **Accept** | P1 memory/UX/testability fix: avoids 125–500 MB iOS Jetsam OOM and main-thread scroll I/O, and enables isolated Swift Testing. |
| Precompute `RoughCutSummary` once on `TakeSessionController.FinalizedTake` and never run solver in SwiftUI `body` | Performance (#4), Maintainability (#6) | **Accept** | P1 performance fix: eliminates redundant solver runs on hover/copy/animation frames. |
| Defer `format.render(...)` in `TextreamService.exportTake` until `NSSavePanel` `response == .OK` and hoist loop escaping | Performance (#6) | **Accept** | P2 perf win: avoids main-thread stall when opening/canceling Save Panel on large takes. |
| Keep `TakeHistoryStore` summary lookup $O(1)$ via in-memory cache populated on `saveTake` / background-hydrated (avoiding `PersistedTakeEntry` / `index.json` schema change) | Simplicity (#2), Performance (#5, #7), Failure Modes (#3, #4), Maintainability (#4), API (#4) | **Accept** | P1 simplicity, reliability & compatibility win: zero `index.json` schema/bloat/corruption risk, zero stale threshold drift, and works for pre-existing takes. |
| Remove speculative `NotchSettings` numeric sliders and model disabled-retakes export as `.roughCutFCPXMLKeepRetakes` on `TakeExportFormat` | Simplicity (#1), API (#2, #6, #7, #8) | **Accept** | P1 simplicity & API compatibility win: eliminates 3 dead UserDefaults settings without UI, preserves all existing callback signatures, and gives consistent one-click AC-3 UX. (Follow-up: add Settings UI sliders if users request custom silence/pad tuning.) |
| Separate timeline solving, shared `RoughCutQuantizedTimeline`, and FCPXML/EDL serialization cleanly; reuse `VideoTimebase.forIntegerFPS`, `chapterPriority`, winning-chapter helper, `sanitizedFilenameStem` | Maintainability (#1, #2), Simplicity (#6) | **Accept** | P1 maintainability fix: eliminates duplicate helpers and guarantees FCPXML/EDL frame-quantization parity. |
| Centralize `TakeExportFormat` capability metadata & update all 3 `allCases` UI loops (`TakesHistoryView`, `TextreamApp`, `SavedRecordingsGallery`) | Maintainability (#3), API (#3), Test Coverage (#1), Correctness (#8) | **Accept** | P1 correctness & contract fix: prevents duplicate iOS menu entries and compile errors on exhaustive switches. |
| Drop unused `FCPXMLShotMarker` parameter on `RoughCutBuilder`; keep `.stageCue` marker remapping from `record.markers` | Simplicity (#5), Test Coverage (#4) | **Accept** | Removes dead #105 parameter while still preserving B-roll/stage-cue markers recorded in `TakeTranscriptRecord.markers`. |
| Responsive compact/standard `StudioTakeSummaryView` with single `Rough Cut ▾` menu, `isDone` height floor, read-only `followingCursor`, and VoiceOver/menu-safe `scheduleAutoDismiss()` | UX (#1, #2, #4), Simplicity (#4) | **Accept** | P0 UX/a11y fix: prevents clipping in 278–308pt overlays and stops 1.5s auto-dismiss from breaking VoiceOver & export menus. |
| Tiered badge copy (`badgeText`, `compactBadgeText`, `tilePillText`, spoken `accessibilityDescription`) + WCAG AA `DantePalette` tokens + `recordingTile` VoiceOver updates | UX (#3, #5, #6), Maintainability (#8) | **Accept** | P1 UX/a11y fix: prevents truncation, dark-mode contrast failures, and VoiceOver reading `"4 meters 18 seconds"`. |
| Drop `SavedRecordingPlayer` export toolbar and `recordingTile` savings pill | Simplicity (#3) | **Modify** | Keep the compact top-trailing `tilePillText` (only when `!isSelecting && hasCuts`, ~10 lines) AND lightweight `SavedRecordingPlayer` top savings banner + export menu (~25 lines) so AC-4 is visibly surfaced on tap in `SavedRecordingsGallery` without requiring a hidden long-press, while still eliminating the duplicate cache and eager disk writes. |
| Keep `RoughCutSummary` minimal (drop `Codable` conformance) | Simplicity (#7) | **Accept** | Since `PersistedTakeEntry` is unchanged, dropping `Codable` on `RoughCutSummary` removes unused serialization surface while keeping `Equatable, Hashable, Sendable`. |
| Add `XMLParserDelegate` DOM/DTD/rational validator, independent inverse `parseSMPTE` DF/NDF decoder, real `TakeTimelineRecorder`+`PromptMatcher` integration tests, `TakeExportFormat` contract tests, security tests, and E2E/perf guardrail tests | Test Coverage (#1–#9) | **Accept** | P0/P1 test quality fix: replaces shallow substring checks with non-tautological structural & frame-math verification. |
| Keep `TakeExportFormat.supportedFrameRates` unchanged while providing both `VideoTimebase` and integer-FPS overloads on `RoughCutBuilder` | API (#9) | **Accept** | P3 contract preservation: avoids breaking `TakeExportTests` frame-rate assertions while supporting all 10 `VideoTimebase` cases. |
| Add custom silence/breath-pad Settings UI panel in macOS/iOS Settings | *(Follow-up from Simplicity #1)* | **Reject** | Out of scope for issue #35 (no Settings UI requested); `RoughCutOptions` already exposes all parameters cleanly for future Settings wiring. |

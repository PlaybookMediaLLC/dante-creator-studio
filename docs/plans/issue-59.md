# Implementation Plan — Issue #59: Exact-Spelling Premiere / Descript Word-Aligned Transcript Export (JSON)

- **Issue:** [PlaybookMediaLLC/dante-creator-studio#59](https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/59)
- **Target Branch:** `feat/issue-59-word-aligned-transcript-json` (branched from `master`)
- **Primary UI Home (`AGENTS.md` §6.1):** **Review (`⌘4`)** (`StudioReviewStageView` + `TakesHistoryView`), with macOS menu parity in `File → Export Last Take` (`TextreamApp.swift`) and iOS Review parity in `SavedRecordingsGallery.swift`. Zero new controls in Write, Rehearse, Film, Script Inspector, or Settings.
- **Policy Compliance:** Follows `AGENTS.md`, `CLAUDE.md`, and `.agents/skills/pr-video-evidence/SKILL.md`
- **Status:** Audited by 3 independent plan-review auditors (Schema/Correctness, Swift 6/Platform Integration, Security/Perf/Simplicity — see Section 11 Decision Log)

---

## 1. Problem Statement & Key Architectural Findings

Creators editing scripted footage in Adobe Premiere Pro (Text-Based Editing), Descript, and WhisperX-based post-production pipelines lose time re-transcribing audio and fixing misspelled product names, brand terms, and technical acronyms. Because Dante for Creators already captures exact script words (`PromptWord.text`) with live speech-aligned timestamps and retake `passIndex` values in `TakeTimelineRecorder` / `TakeTranscriptRecord`, Dante can export deterministic, word-aligned JSON transcripts preserving 100% accurate script casing, punctuation, and custom `PronunciationDictionary` spelling.

### Critical Findings from Codebase & Spec Inspection
1. **Existing `TranscriptJSONDocument` (`TakeExporters.swift:826`, `#105`) MUST remain untouched:**
   `VoiceoverExporter.swift` actively uses `TranscriptJSONDocument` for synthetic voiceover `.transcript.json` provenance bundles (`timingProvenance == "segmentEstimated"`, `words: []`), verified in `PhaseCProductionTests.swift:215-221`. Issue #59 therefore introduces dedicated word-aligned models in a new sibling Shared file `Textream/Shared/TranscriptJSONExporter.swift` (mirroring `RoughCutBuilder.swift`; `Textream/Shared` is a `PBXFileSystemSynchronizedRootGroup` across macOS and iOS targets, requiring zero `.pbxproj` changes).
2. **Adobe Premiere Pro Static Transcript JSON (`v1.0.0`) enforces `"additionalProperties": false`:**
   Adobe's official `transcript_format_spec.json` (`https://schemas.adobe.com/transcript/v1.0.0`, used by Premiere Pro *Text Panel → Overflow (…) → Import → Import Static Transcript*) strictly forbids extra properties on root, `Segment`, `Word`, and `Speaker`. Meanwhile, Issue #59 explicitly specifies `{ word, start, end, confidence, passIndex }` + WhisperX-compatible structure.
   **Resolution:** Provide **both** cleanly in `TranscriptJSONExporter` and expose them as three 1-click `TakeExportFormat` cases grouped in `TakeExportFormat.transcriptFormats`:
   - `.transcriptJSON` — Clean-pass WhisperX-compatible word-aligned JSON with exact `{ word, start, end, confidence, passIndex }` word entries (`-Transcript.json`).
   - `.transcriptJSONFullTake` — Full-take word-aligned JSON retaining all retake passes and pass-boundary segments (`-Transcript-FullTake.json`).
   - `.premiereTranscriptJSON` — Strict Adobe Premiere Pro Audio Transcript Format `v1.0.0` (`additionalProperties: false`) ready for direct *Import Static Transcript* (`-PremiereTranscript.json`).
3. **Preserve existing layout budgets & callback contracts:**
   `TakesHistoryView.swift` popover is fixed at `396pt` (`352pt` inner card width), and `StudioTakeSummaryView` is tested at `278pt` (`compact: true` Notch overlay) and `384pt` (`compact: false` Review card). Keeping `TakeExportFormat.markerAndCaptionFormats` at its existing 5 items and surfacing `TakeExportFormat.transcriptFormats` via a compact `JSON ▾` menu keeps all existing `onRequestExport` callback signatures untouched and avoids UI clipping.

---

## 2. Testable Acceptance Criteria

1. **AC-1 (Valid Word-Aligned JSON with Exact Script Spelling, Custom Dictionary & Millisecond Timestamps):**
   - `TakeExportFormat.transcriptJSON` (and `TranscriptJSONExporter.exportWordAlignedJSON(from:options:)`) emits deterministic, valid UTF-8 JSON (`WordAlignedTranscriptDocument`) with structured `speakers`, `segments`, and word-level `{ word, start, end, confidence, passIndex }` entries (plus integer millisecond fields `startMs`, `endMs`, WhisperX `score`, `wordIndex`, and `eos`).
   - Exact millisecond quantization invariants: `startMs >= 0`, `endMs >= startMs`, `start == Double(startMs) / 1000.0`, `end == Double(endMs) / 1000.0`, `segment.startMs == segment.words.first.startMs`, `segment.endMs == segment.words.map(\.endMs).max()`, `segment.durationMs == segment.endMs - segment.startMs`, and `root.durationMs == max(quantizeMs(record.durationSeconds), maxWordEndMs)`. All `duration` floats are computed via integer-ms subtraction (`Double(endMs - startMs) / 1000.0`).
   - Preserves verbatim script casing (`iPhone`, `OAuth2`, `Next.js`, `SQLite`, `C++`, `.NET`), attached punctuation (`"Smart Follow,"`, `world!`, `Dr. Müller`, `$99/mo`, `Inc.`), CJK/Hangul/RTL spacing (`CaptionWrapPolicy.joinTokens`), and ZWJ/ZWNJ sequences (`U+200C`/`U+200D`), while stripping unsafe controls and bidi-override spoofing scalars. Enforces `PronunciationDictionary` canonical term spelling in $O(W)$ worst-case time via a bounded token trie (zero regex, project-over-personal precedence, wrapper punctuation & possessive `'s`/`’s` preserved, never rewriting prose via `asrRecognitionAliases`).
   - `TakeExportFormat.premiereTranscriptJSON` emits strict Adobe Premiere Pro Audio Transcript `v1.0.0` JSON (`additionalProperties: false` on root, `Speaker`, `Segment`, `Word`), valid 30-code Adobe `LanguageCode` enum, deterministic RFC 4122 UUID v4 speaker IDs referenced by every segment, non-overlapping clean-pass segment/word ranges, and accurate `type` (`"word"` vs `"punctuation"`).

2. **AC-2 (Clean-Pass-Only & Full-Take Modes + Edge-Case Resilience):**
   - `TranscriptExportMode.cleanPass` (`"clean_pass"`, forced by `.transcriptJSON` and `.premiereTranscriptJSON`) deduplicates retaken words using the latest `(passIndex, safeStartSeconds, originalIndex)` winner per `wordIndex`, sorted chronologically.
   - `TranscriptExportMode.fullTake` (`"full_take"`, forced by `.transcriptJSONFullTake`) retains every recorded sample across all retake passes sorted deterministically by `(startMs, passIndex, wordIndex, originalIndex)` and breaks segments at `passIndex` transitions.
   - Handles 0-word takes, 1-word takes, multi-page revisits, OBS forward/backward `anchorStart` rebases, multi-speaker turns, overlapping speech bursts, legacy sidecars, and hostile inputs (`NaN`, `±.infinity`, `1e20`, negative/inverted timestamps, control/bidi chars, hostile `obsOutputFilename` paths) with zero crashes and zero PII/path leakage.

3. **AC-3 (Round-Trip Codable, Schema, Contract, Perf & Cross-Platform Tests):**
   - Covered in `TakeExportTests.swift`, `RoughCutBuilderTests.swift`, `EndToEndWorkflowGuardrailTests.swift`, `PerformanceAndQueryGuardrailTests.swift`, and `CreatorFeaturesTests.swift` (iOS Swift Testing).

---

## 3. Core Architecture & Swift 6 Concurrency Invariants

- All top-level types, nested `Codable` structs (`Speaker`, `Word`, `Segment`), and private helpers in `Textream/Shared/TranscriptJSONExporter.swift` are explicitly annotated `nonisolated` + `Sendable` (required under `SWIFT_VERSION = 6.0` + `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on iOS/test targets).
- `WordTimingSample` gains optional `speaker: String? = nil` and `confidence: Double? = nil` (finite-clamped to `[0, 1]` in `init`; `startSeconds`/`endSeconds` kept pass-through so hostile-timestamp resilience tests remain intact).
- `TakeTranscriptRecord` gains optional `localeIdentifier: String? = nil` preserved through `withOBSOutputFilename`, `withScriptTitle`, `TakeHistoryPersistence.mergeUpsert`, and `KineticCaptionPlan`.
- `TakeExportFormat` adds `.transcriptJSON`, `.transcriptJSONFullTake`, and `.premiereTranscriptJSON` in `transcriptFormats` with `render(...)` and direct UTF-8 `renderData(...)` forcing each format's canonical mode.
- `WordAlignedTranscriptDocument.createdAt` is quantized to whole seconds for lossless `.iso8601` round-trip equality.
- Adobe Premiere Pro `v1.0.0` `PremiereLanguageCodeMapper` validates against the exact verified 30-code enum (`en-us`, `en-gb`, `zh-hk`, `cmn-hans`, `cmn-hant`, `es-es`, `de-de`, `fr-fr`, `ja-jp`, `pt-pt`, `pt-br`, `ko-kr`, `it-it`, `ru-ru`, `hi-in`, `nb-no`, `sv-se`, `nl-nl`, `da-dk`, `id-id`, `th-th`, `vi-vn`, `ms-my`, `tr-tr`, `pl-pl`, `fil-ph`, `te-in`, `ml-in`, `pa-in`, `??-??`).
- Speaker deduplication and deterministic RFC 4122 UUID v4 generation share one canonical lowercased key (SHA-256 via `CryptoKit`, 16-byte dual-seed FNV-1a fallback when `!canImport(CryptoKit)`).
- iOS `TakeExportTransferable` resolves `PronunciationDictionary` lazily inside `FileRepresentation`'s `async throws` closure via a lightweight `@Sendable` provider (zero `O(D)` SwiftUI diffing per grid tile) and exports `UTType.json`.

---

## 4. Out of Scope

- Mutating `TranscriptJSONDocument` (`TakeExporters.swift:826`) or `VoiceoverExporter.swift` (`#105`).
- Live multi-speaker `HOST:`/`GUEST:` prefix stripping inside `PromptScript` / `TakeTimelineRecorder` (deferred to `#46`).
- Adding new `NotchSettings` / `UserDefaults` preference toggles or Settings UI panels.
- Changing `TakeHistoryPersistence` `index.json` schema (`PersistedTakeEntry` untouched).
- Modifying `PromptMatcher`, `benchmarks/speech-tracking/`, `benchmarks/desktop/`, entitlements, signing, `PrivacyInfo.xcprivacy`, or silent marketing media (`docs/video.mp4`, `docs/video.gif`).

---

## 5. Files to Change

- **Create:** `docs/plans/issue-59.md`, `Textream/Shared/TranscriptJSONExporter.swift`
- **Modify (Shared):** `Textream/Shared/TakeTimelineRecorder.swift`, `Textream/Shared/TakeHistoryPersistence.swift`, `Textream/Shared/KineticCaptionPlan.swift`, `Textream/Shared/TakeExporters.swift`
- **Modify (macOS):** `Textream/Textream/TakeSessionController.swift`, `Textream/Textream/NotchOverlayController.swift`, `Textream/Textream/TextreamService.swift`, `Textream/Textream/TextreamApp.swift`, `Textream/Textream/TakesHistoryView.swift`, `Textream/Textream/Studio/Views/StudioTakeSummaryView.swift`, `Textream/Textream/Studio/Stages/StudioReviewStageView.swift`
- **Modify (iOS):** `Textream/TextreamiOS/Models/PromptSessionController.swift`, `Textream/TextreamiOS/Capture/SavedRecordingsStore.swift`, `Textream/TextreamiOS/Views/SavedRecordingsGallery.swift`, `Textream/TextreamiOS/Views/RootView.swift`, `Textream/TextreamiOS/Views/PromptSessionView.swift`
- **Modify (Tests & Docs):** `Textream/TextreamTests/TakeExportTests.swift`, `Textream/TextreamTests/RoughCutBuilderTests.swift`, `Textream/TextreamTests/EndToEndWorkflowGuardrailTests.swift`, `Textream/TextreamTests/PerformanceAndQueryGuardrailTests.swift`, `Textream/TextreamiOSTests/CreatorFeaturesTests.swift`, `web/src/routes/docs/index.tsx`

---

## 6. Pre-Implementation Audit Decision Log

| Finding | Auditor | Verdict | Resolution |
| --- | --- | --- | --- |
| Explicit `nonisolated` on nested `Codable` structs (`Speaker`, `Word`, `Segment`) under Swift 6 SE-0466 | Swift 6 (#1) | **Accept** | Mark all outer, nested, and helper types `nonisolated` + `Sendable`. |
| Force format `mode` inside `TakeExportFormat.render` / `renderData` | All 3 Auditors | **Accept** | `.transcriptJSON` → `.cleanPass`, `.transcriptJSONFullTake` → `.fullTake`, `.premiereTranscriptJSON` → `.cleanPass`. |
| Whole-second `createdAt` quantization for lossless `.iso8601` round-trip | All 3 Auditors | **Accept** | Floor `createdAt` to whole seconds in `WordAlignedTranscriptDocument`. |
| Sanitize `scriptTitle`, `TakeMarker`, `WordTimingSample.confidence`; preserve ZWNJ/ZWJ; guaranteed-valid non-throwing fallback (zero `try!`) | All 3 Auditors | **Accept** | Unified sanitizer + throwing `Data` / non-throwing valid-JSON fallback. |
| Pass `scriptID` + `localeIdentifier` in iOS `PromptSessionController.makeTakeRecord()` & propagate in `KineticCaptionPlan` | All 3 Auditors | **Accept** | Enables project-scoped `PronunciationDictionary` overrides on iOS. |
| Drop premature `configuredSpeakerRoles` recorder plumbing & dead `TakeTranscriptRecord.defaultSpeaker` | All 3 Auditors | **Accept** | Keep clean optional `WordTimingSample.speaker` + `TranscriptExportOptions.defaultSpeaker`; defer live role stripping to `#46`. |
| Lazy `@Sendable` dictionary provider on `TakeExportTransferable` + direct `renderData` write path | Security/Perf (#6) | **Accept** | Zero per-tile `PronunciationDictionary` diffing and avoids triple-copy RAM spikes. |
| Bounded token trie (`<= 8` tokens) + `PromptMarkupParser` tokenization + raw-match-first `.NET`/`Inc.`/`Dante's` + clean-pass mid-brand retake | Schema (#9), Perf (#7) | **Accept** | Guaranteed worst-case $O(W)$ matching even under 2,000 shared-prefix terms. |
| Overlapping burst bounds (`max(words.endMs)`), Premiere non-overlapping clamp, integer-ms `duration`, drop non-finite `startSeconds` | Schema (#4, #10), Perf (#8) | **Accept** | Eliminates inverted segment bounds and IEEE-754 decimal drift. |
| Allocation-free `isEndOfSentence` with abbreviation allowlist (`Dr.`, `U.S.`, etc.) + Arabic `؟` / Hindi `।`, leaving `CaptionExporter.endsSentence` untouched | All 3 Auditors | **Accept** | Prevents `"Dr. Müller"` splits and preserves SRT/VTT behavior. |
| Drop redundant per-word `speaker` on `WordAlignedTranscriptDocument.Word` (lives on `Segment`) | Simplicity/Perf (#8) | **Modify** | Trims ~1.5 MB on 50k-word JSON while retaining `{ word, start, end, startMs, endMs, confidence, score, passIndex, wordIndex, eos }`. |
| Strict `TextreamService.exportTake` locale precedence, injectable providers for XCTest isolation, and `NotchOverlayController.swift:952` restart locale | Swift 6 (#4, #5, #6), Perf (#10) | **Accept** | Never leaks unrelated `activeScript` locale or touches real `ScriptLibraryStore.shared` in XCTest. |
| Fix `SavedRecordingPlayer` toolbar gate (`hasRoughCut || hasTranscript`), VoiceOver labels, dual `RootView` call sites, and `recordingTile` hint | Swift 6 (#7), Perf (#10) | **Accept** | Full iPhone & iPad parity. |
| Verified 30-code Adobe `v1.0.0` `LanguageCode` enum (`pl-pl` & `tr-tr` present; `ar-sa` → `"??-??"`), unified speaker dedup/UUID key, 16-byte fallback hash, `Word.type` | Schema (#8), Perf (#9), Swift 6 (#13) | **Accept** | Verified directly against official `AdobeDocs/uxp-premiere-pro-samples/.../transcript_format_spec.json`. |

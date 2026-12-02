# Implementation Plan — Issue #38: 30-Second Personal WPM Calibration Test

## 1. Analysis

### Problem Statement
Dante for Creators currently relies on a hardcoded 150 WPM baseline (`ScriptMetrics.defaultWPM`) and fixed preset targets (`CreatorPreset.targetWPM`: YouTube 150, Shorts 165, Podcast 140, Keynote 135), so creators whose natural speaking pace is slower (e.g., ~125 WPM calm explainers) or faster (e.g., ~185 WPM energetic Shorts) receive inaccurate script duration estimates (`ScriptMetrics`) and miscalibrated live Pacing Coach targets (`PacingCoachEngine`). Creators need a guided 30-second read-aloud **Calibrate My Pace** modal in macOS and iOS Settings and the onboarding checklist that reads live speech progress against a balanced ~80-word passage via `PromptMatcher` and `PacingCoachEngine` (excluding pauses > 2 seconds), computes their true natural speaking WPM, and persists that personal baseline WPM in `NotchSettings` (macOS) and `AppModel` (iOS) with relative preset offsets so default script duration estimates and Pacing Coach targets update across both platforms.

### Testable Acceptance Criteria
- **AC-1 (Guided 30-second calibration & live WPM math):** A **Calibrate My Pace** modal opens in an explicit Ready state with a balanced 80-word calibration passage, begins listening only after user tap, tracks live spoken progress word-by-word via `PromptMatcher` and `PacingCoachEngine`, excludes pauses strictly `> 2.0s` (with `1e-9` float tolerance) and backward retakes without `targetWPM`-seeding bias, enforces a minimum speech threshold (`>= 15` measured unique forward words and `>= 5.0s` active speaking), auto-completes when the final word is reached or the 30-second window expires (freezing timestamps at stop), and computes accurate natural WPM clamped to `90...240`.
- **AC-2 (Persistence, preset offsets, duration estimates & Pacing Coach targets across macOS and iOS):** Saving a calibration persists `calibratedBaselineWPM` in `NotchSettings` (macOS) and `AppModel` (iOS), applies relative preset offsets (`YouTube +0`, `Shorts +15`, `Podcast -10`, `Keynote -15`, clamped to `90...240`), updates default script duration estimates (`ScriptMetrics`, new scripts, template scripts, preset selection/labels, Quick Composer, active & default-target library scripts via one shared `PaceCalibrationPolicy`) and Pacing Coach targets (`TextreamService.activeTargetWPM` / `TakeSessionController` on macOS, `AppModel.activeTargetWPM` / `PromptSessionController` on iOS), and supports resetting back to the 150 WPM factory default.
- **AC-3 (Settings & onboarding entry points + audio/privacy safety):** **Calibrate My Pace** is reachable from macOS Settings (General → Live session + Settings Search Index), macOS sidebar Setup Checklist, macOS WPM popover, macOS Onboarding sheet, and iOS Settings (placed near Reading/Pacing controls), iOS Script Library WPM card, and iOS Onboarding sheet—using local nested `.sheet` presentation on iOS, enforcing `#101a` audio isolation (`AudioRoutingCoordinator`, `AudioInputGate`, `SpeechResourceArbiter`), preferring on-device recognition with explicit privacy disclosure, overriding to an English recognition locale for the English passage, and guarding against active prompter/OBS/remote contention.
- **AC-4 (Automated unit tests):** Non-tautological unit tests in `TextreamTests` (XCTest) and `TextreamiOSTests` (Swift Testing) validate calibration WPM math, `> 2.0s` outlier pause boundary & heartbeat filtering, post-pause re-anchoring, retake/duplicate/non-finite timestamp safety, minimum-evidence corners, end-to-end `PaceCalibrationEngine.processTranscript`, Swift 6 off-`MainActor` core safety, `CreatorPreset` offsets, `NotchSettings` / `AppModel` persistence/corrupt-input/reset reload, `PaceCalibrationPolicy` multi-step library propagation (protecting tombstones & Welcome seed), and actual `TakeSessionController` / `PromptSessionController` Pacing Coach target behavior.

### Out of Scope (Follow-ups)
- Syncing `calibratedBaselineWPM` across devices via CloudKit/Bonjour (device-local preference; synced `DanteScript.targetWPM` values continue to sync normally).
- Multi-language localized calibration passages beyond the balanced English 80-word script (follow-up).
- Scaling Classic/Voice-Activated `scrollSpeed` (`recommendedScrollWordsPerSecond`) from calibrated WPM (outside AC-2; follow-up).
- Feeding calibration sessions into multi-take `DeliveryProfile` statistical forecasting (#99 owns multi-take profiles).
- Altering silent marketing media (`docs/video.mp4`, `docs/video.gif`) or `PromptMatcher` alignment heuristics (`benchmarks/speech-tracking`).

### Sensible Defaults
1. **Calibration passage:** 80 plain space-separated spoken English words (basic punctuation only—no `[brackets]`, `**bold**`, unspaced em-dashes, digits, or contractions) so `prompt.words.count == metrics.spokenWordCount == PromptMatcher.canonicalTokens(passage).count == 80`.
2. **Pause exclusion rule:** Strictly `dt > 2.0 + 1e-9` seconds (`PacingCoachEngine.defaultCalibrationPauseThresholdSeconds = 2.0`). First forward event anchors `(t0, w0)` with `0` credited words and `0` seconds (zero `targetWPM` bias). On `dt > 2.0 + 1e-9`, discard both `dt` and `wordsDelta`, increment `excludedPauseCount`, add `dt` to `excludedPauseSeconds`, and re-anchor at `(t, currentWordCount)`. Zero-word ticks (`wordsDelta == 0`) never advance the anchor timestamp. Non-finite or out-of-order (`timestamp < anchor`) timestamps and `dt == 0` duplicate bursts never credit free words or trap. Retakes (`isRetake || offset < lastOffset`) and re-reads at/below the high-water mark (`calibrationMaxWordCount`) re-anchor without inflating `measuredWords`.
3. **Minimum evidence to save:** `measuredWords >= 15` AND `activeSpeakingSeconds >= 5.0`. UI shows `— WPM` until minimum evidence is reached.
4. **Shared baseline propagation policy (`PaceCalibrationPolicy`):** Single `nonisolated Sendable` implementation in `Shared/` used by both macOS `ScriptLibraryStore` and iOS `AppModel`:
   - Skips soft-deleted tombstones (`isDeleted`).
   - Updates the active script to `effectiveTargetWPM(for: script.presetID, baselineWPM: newBaseline)` (bumping `updatedAt` only if `targetWPM` changed AND the script is NOT an untouched built-in Welcome seed at `welcomeSeedEpoch`).
   - Updates other non-deleted scripts whose `targetWPM` matched `effectiveTargetWPM(for: script.presetID, baselineWPM: previousBaseline)` in-place in a single O(N) pass WITHOUT bumping their `updatedAt` (preserving library recency order, Welcome seed sentinel, and avoiding CloudKit LWW storms against concurrent edits on other devices).
   - Preserves non-active manually customized scripts untouched.
5. **Resetting calibration:** Supported in macOS & iOS Settings (removing `UserDefaults` key via `removeObject(forKey:)`) and in `NotchSettings.resetToDefaults()` (kept pure; `SettingsView` Reset All Settings also propagates library revert via `PaceCalibrationPolicy`).

---

## 2. Files to Change

Note: `Textream.xcodeproj` uses `PBXFileSystemSynchronizedRootGroup` for `Shared/`, `Textream/`, `TextreamiOS/`, `TextreamTests/`, and `TextreamiOSTests/`, so new Swift files compile automatically into matching targets (`Textream`, `TextreamAppStore`, `TextreamiOS`, `TextreamTests`, `TextreamiOSTests`) without modifying `project.pbxproj`.

### New Files
1. `Textream/Shared/PaceCalibrationEngine.swift`
   - Foundation-only file containing:
     - `nonisolated struct PaceCalibrationSnapshot: Equatable, Sendable` (live UI state, `canSave`, `calibratedWPM`, `excludedPauseCount`, `excludedPauseSeconds`, preset preview rows, guidance copy).
     - `nonisolated struct PaceCalibrationPresetPreview: Identifiable, Equatable, Sendable`.
     - `nonisolated enum PaceCalibrationPolicy` (shared baseline clamping, preset target resolution, English recognition locale resolution, and `applyingBaselineChange(to:activeScriptID:previousBaselineWPM:newBaselineWPM:)`).
     - `@MainActor struct PaceCalibrationEngine` (wraps `PromptMatcher(smartRetakeEnabled: false)` + `PacingCoachEngine`, exposes static 80-word `defaultPassage`, `processTranscript(_:at:)`, `pauseInterval()`, `finish(at:)`, `reset()`, bounded trailing-word slicing for O(1) per-partial matching).
2. `Textream/Textream/PaceCalibrationSheet.swift`
   - macOS **Calibrate My Pace** modal sheet (explicit Ready → Preparing → Listening → Review/Error flow, leaf-isolated `PaceCalibrationWaveformView` & timer, `DantePalette` WCAG AA tokens, non-color spoken/active/upcoming word styling, pre-start privacy badge, local-model fallback & Settings deep-links, immediate `dictation.stop()` on cancel/dismiss) + compact `PaceCalibrationSettingsRow` helper to avoid bloating `SettingsView.swift`.
3. `Textream/TextreamiOS/Speech/IOSPaceCalibrationCaptureController.swift`
   - Concise Swift 6 `@MainActor` capture controller composing the parameterized internal `nonisolated` primitives from `IOSRambleCaptureController.swift` (`RambleAudioTapBridge`, `RambleObserverRegistry`, `RambleAudioEngineBox`, `RambleAudioLevelStore`), adding `#101a` `AudioRoutingCoordinator` + `AudioInputGate` + `SpeechResourceArbiter` enforcement, `requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition`, `permissionSettingsURL`, mutex-drained 20 Hz metering (zero realtime `Task` allocations), and full `AVAudioSession` deactivation on stop/cancel/`deinit`.
4. `Textream/TextreamiOS/Views/PaceCalibrationSheet.swift`
   - iOS / iPadOS **Calibrate My Pace** modal sheet (explicit Ready → Listening → Review/Error flow, leaf-isolated waveform/timer, `DantePalette`, Dynamic Type AX1–AX5 adaptive stacking, 44pt targets, silent VoiceOver during active mic capture with milestone announcements only, `.interactiveDismissDisabled` during active capture/unsaved result, `scenePhase == .background` pause only) + compact `PaceCalibrationSettingsSection` helper.
5. `Textream/TextreamTests/PaceCalibrationTests.swift`
   - macOS XCTest suite covering all calibration math, `> 2.0s` pause boundary/heartbeat/re-anchor/retake edge cases, `PaceCalibrationEngine.processTranscript`, `PacingCoachEngine` non-regression & `reset()`, `CreatorPreset` offsets, `NotchSettings` persistence/corrupt-input/reset reload, `PaceCalibrationPolicy` multi-step library matrix, `TakeSessionController` live Pacing Coach behavior, `CreatorSetupChecklistState`, `SettingsModalSheet`, and `SettingsSearchIndex`.
6. `Textream/TextreamiOSTests/PaceCalibrationiOSTests.swift`
   - iOS Swift Testing (`@Test`) suite covering `PaceCalibrationPolicy` / `PacingCoachEngine` off-`MainActor` Swift 6 execution (`Task.detached`), `PaceCalibrationEngine` parity, `IOSPaceCalibrationCaptureController` Simulator isolation, `AppModel` persistence/corrupt-input/reset/script-creation/template/preset propagation, and `PromptSessionController` Pacing Coach target updates across page switches and Talking Points.

### Modified Files
1. `Textream/Shared/PacingCoachEngine.swift`
   - Add `nonisolated struct PaceCalibrationMetrics: Equatable, Sendable`, trailing defaulted `pauseExclusionThresholdSeconds: TimeInterval = 2.0` on `init`, O(1) scalar unbiased calibration accumulators (`calibrationAnchorTimestamp`, `calibrationAnchorWordCount`, `calibrationMaxWordCount`, `calibrationMeasuredWords`, `calibrationActiveSeconds`, `calibrationExcludedPauseCount`, `calibrationExcludedPauseSeconds`), `pauseCalibrationInterval()`, and `calibrationMetrics(at:)`. Preserve 100% of existing `PacingCoachEngine` `snapshot(at:)`, `makeSummary(at:)`, `reset(...)`, `anchorStart`, `switchToPage`, `updateLiveScript`, `updateScript`, and `recordRetake` behavior.
2. `Textream/Shared/CreatorPreset.swift`
   - Add `baselineWPMOffset`, `targetWPM(forBaseline:)`, `badgeLabel(forBaseline:)`, and static `effectiveTargetWPM(for presetID: CreatorPresetID?, baseline: Int?) -> Int` (with existing `badgeLabel` delegating to `badgeLabel(forBaseline: nil)`).
3. `Textream/Shared/DanteTheme.swift`
   - Extend `CreatorSetupChecklistState.evaluate(...)` with trailing optional `hasCalibratedPace: Bool? = nil` and `static let calibratePaceStepID = "calibratePace"`.
4. `Textream/Textream/DictationManager.swift`
   - Add optional `localeIdentifier: String? = nil` parameter to `start(engine:requireOnDevice:localeIdentifier:)` (defaults to `nil` → `NotchSettings.shared.speechLocale`, 100% backwards compatible).
5. `Textream/Textream/NotchSettings.swift`
   - Add `calibratedBaselineWPM: Int?` (`dante.mac.calibratedBaselineWPM`, strict read validation rejecting missing/non-int/`CFBoolean`/out-of-range as `nil`, `didSet` clamping with recursion guard & `removeObject(forKey:)` on `nil`), `effectiveBaselineWPM`, `hasCalibratedPace`, `effectiveTargetWPM(for:)`, and clear in `resetToDefaults()`.
6. `Textream/Textream/ScriptLibraryStore.swift`
   - Inject trailing defaulted `baselineWPMProvider: () -> Int? = { NotchSettings.shared.calibratedBaselineWPM }` in `init`, resolve default WPM in `createScript(...)` via `CreatorPreset.effectiveTargetWPM`, and add single-pass `applyCalibratedBaselineWPM(_:previousBaseline:)` delegating to `PaceCalibrationPolicy`.
7. `Textream/Textream/SettingsCatalog.swift`
   - Add `general.calibratePace` entry to `SettingsSearchIndex.allItems`.
8. `Textream/Textream/SettingsView.swift`
   - Add `.paceCalibration` to `SettingsModalSheet`, embed `PaceCalibrationSettingsRow` in General → Live session, update General preset picker to use `settings.effectiveTargetWPM(for:)`, dismiss `.paceCalibration` if `service.isPrompterActive` becomes `true`, and revert default-target scripts when Reset All Settings runs.
9. `Textream/Textream/ContentView.swift`
   - Add `showPaceCalibration` state + guarded `openPaceCalibration()` helper (blocking when prompter/Director/Rehearsal/Voiceover active, stopping `tableRead` & editor dictation), add `!showPaceCalibration` to shortcut/OBS/remote guards, dismiss on `service.isPrompterActive`, pass `hasCalibratedPace: settings.hasCalibratedPace` into `setupChecklist`, make the calibration checklist step clickable, add "Calibrate My Pace…" in WPM popover (dismissing popover first, memoizing `let metrics = activeMetrics`), and update preset WPM displays (`ContentView.swift:326, 1044, 1064, 1082, 2297, 2663, 3937`).
10. `Textream/Textream/CreatorOnboardingView.swift`
    - Wrap `permissionsStep` in a `ScrollView`, add an optional **Calibrate My Pace (30s)** card opening `PaceCalibrationSheet` as a nested sheet, and display calibrated preset badges (`preset.badgeLabel(forBaseline: settings.calibratedBaselineWPM)`), preserving trailing-closure `onApplyPreset` initializer signature.
11. `Textream/Textream/QuickComposerOverlay.swift`
    - Use `settings.effectiveTargetWPM(for: selectedPreset)` for `draftMetrics` and preset labels.
12. `Textream/TextreamiOS/Speech/IOSRambleCaptureController.swift`
    - Parameterize `RambleAudioTapBridge.startRecognitionTask` with `requiresOnDeviceRecognition: Bool = true` and `taskHint: SFSpeechRecognitionTaskHint = .dictation`, construct `SFSpeechRecognizer`/request/task outside `speechState.withLock`, support optional `AudioInputGate` check in `installTap`, and widen `RambleObserverRegistry` / `RambleAudioEngineBox` from `private` to `internal` (zero behavior change for `IOSRambleCaptureController` / Ramble #28).
13. `Textream/TextreamiOS/Models/AppModel.swift`
    - Add persisted `calibratedBaselineWPM: Int?` (`ios.calibratedBaselineWPM`, strict read validation, `removeObject(forKey:)` on `nil`), `effectiveBaselineWPM`, `hasCalibratedPace`, `effectiveTargetWPM(for:)`, `applyCalibratedBaselineWPM(_:)` (single-pass via `PaceCalibrationPolicy`, skipping `folders.json` rewrite); update `activeTargetWPM` fallback, `apply(preset:preserveScriptTargetWPM:)`, `createNewScript` (aligning clamp to `ScriptMetrics.clampedWPM`), and `createScriptFromTemplate` (passing calibrated `targetWPM` at construction).
14. `Textream/TextreamiOS/Views/SettingsView.swift`, `CreatorOnboardingSheet.swift`, `QuickComposerSheet.swift`, `ScriptLibrarySheet.swift`
    - Embed `PaceCalibrationSettingsSection` near top/Reading section of iOS `SettingsView` with local `@State` `.sheet` presentation; add local `.sheet` calibration card in `CreatorOnboardingSheet`; add quick **Calibrate** button in `ScriptLibrarySheet.wpmEstimatorCard`; update preset WPM labels (`QuickComposerSheet`, `CreatorOnboardingSheet`, `ScriptLibrarySheet` templates) to use `model.effectiveTargetWPM(for:)` / `badgeLabel(forBaseline:)`.
15. `Textream/TextreamiOS-Info.plist`
    - Clarify `NSSpeechRecognitionUsageDescription` that audio may be processed by Apple when on-device recognition is unavailable (matching macOS disclosure).
16. `Textream/TextreamTests/SettingsModernizationTests.swift`
    - Verify `calibratedBaselineWPM` persists across reload before `resetToDefaults()` and clears on reload after `resetToDefaults()`.

---

## 3. Existing Code to Reuse (and Why Close Matches Don't Fit)

| Component | Decision | Rationale |
| --- | --- | --- |
| `PacingCoachEngine` (`Shared/PacingCoachEngine.swift`) | **Reuse & extend with O(1) scalar accumulators** | Issue #38 specifies measuring via `PacingCoachEngine` ignoring pauses `> 2s`. Adding O(1) scalar accumulators (`pauseExclusionThresholdSeconds = 2.0`, decoupled from `maxActiveGapSeconds = 4.0`) keeps live-take math bit-for-bit unchanged while eliminating `targetWPM`-seeding bias for calibration. |
| `PromptMatcher` & `PromptScript` (`Shared/PromptMatcher.swift`) | **Reuse directly (`smartRetakeEnabled: false`)** | Battle-tested word alignment for live passage highlighting; untouched so `benchmarks/speech-tracking` cannot regress. Kept on `@MainActor` inside `PaceCalibrationEngine` to satisfy Swift 6 strict concurrency. |
| `ScriptMetrics` & `CreatorPreset` (`Shared/ScriptLibrary.swift`, `CreatorPreset.swift`) | **Reuse & extend** | Defines `90...240` WPM bounds and preset offsets (`0, +15, -10, -15`). Centralizing `effectiveTargetWPM(for:baseline:)` prevents macOS/iOS drift. |
| `DictationManager` (`Textream/DictationManager.swift`) | **Reuse directly on macOS** | Works regardless of `listeningMode` (including Classic), handles Apple Speech + Local AI Models, `SpeechResourceArbiter` lease, permissions + `permissionSettingsURL`, and `audioLevels`. Adding optional `localeIdentifier: String? = nil` enables English-passage recognition for non-English global locales. |
| `RambleAudioTapBridge` / `RambleObserverRegistry` / `RambleAudioEngineBox` (`IOSRambleCaptureController.swift`) | **Parameterize & compose in `IOSPaceCalibrationCaptureController`** | Reusing the nonisolated `Mutex` / `AVAudioEngine` primitives avoids duplicating Swift 6 CoreAudio boilerplate while letting calibration prefer on-device recognition (`requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition`) AND add `#101a` `AudioRoutingCoordinator` / `AudioInputGate` / `SpeechResourceArbiter` guards without modifying Ramble #28's rollover state machine. |
| `SpeechFollower` & `DeliveryProfile` | **Do not modify / do not mix** | `SpeechFollower` requires `CaptureController` CMSampleBuffers; `DeliveryProfile` models multi-take historical takes (`n >= 5`). |

---

## 4. Implementation Steps (in Order)

1. **Step 1 — Shared Core (`PacingCoachEngine`, `PaceCalibrationEngine`, `CreatorPreset`, `DanteTheme`):**
   - Extend `PacingCoachEngine.swift` with O(1) scalar calibration accumulators (`PaceCalibrationMetrics`, `pauseExclusionThresholdSeconds = 2.0`, `pauseCalibrationInterval()`, `calibrationMetrics(at:)`).
   - Create `PaceCalibrationEngine.swift` (`PaceCalibrationSnapshot`, `PaceCalibrationPresetPreview`, `PaceCalibrationPolicy`, `@MainActor PaceCalibrationEngine` with 80-word passage and bounded transcript slicing).
   - Extend `CreatorPreset.swift` (`baselineWPMOffset`, `targetWPM(forBaseline:)`, `badgeLabel(forBaseline:)`, `effectiveTargetWPM(for:baseline:)`).
   - Extend `DanteTheme.swift` (`CreatorSetupChecklistState.evaluate(..., hasCalibratedPace: Bool? = nil)`).
   - Run `python3 -B tooling/guardrails/cli.py static`.

2. **Step 2 — macOS Persistence, Library Propagation & Calibration UI:**
   - Add optional `localeIdentifier: String? = nil` to `DictationManager.swift`.
   - Add `calibratedBaselineWPM` & helpers to `NotchSettings.swift` (and reset in `resetToDefaults()`).
   - Update `ScriptLibraryStore.swift` (injectable `baselineWPMProvider`, `applyCalibratedBaselineWPM` via `PaceCalibrationPolicy`).
   - Create `Textream/Textream/PaceCalibrationSheet.swift` (with leaf-isolated waveform/timer & `PaceCalibrationSettingsRow`).
   - Wire into `SettingsCatalog.swift`, `SettingsView.swift`, `ContentView.swift`, `CreatorOnboardingView.swift`, and `QuickComposerOverlay.swift`.
   - Run `python3 -B tooling/guardrails/cli.py static`.

3. **Step 3 — iOS Persistence, Audio Capture & Calibration UI:**
   - Parameterize `RambleAudioTapBridge` and expose internal primitives in `IOSRambleCaptureController.swift`.
   - Create `Textream/TextreamiOS/Speech/IOSPaceCalibrationCaptureController.swift` (with `#101a` audio isolation, lock-free task creation, mutex-drained 20 Hz metering, and full `AVAudioSession` teardown).
   - Update `AppModel.swift` (`calibratedBaselineWPM`, `applyCalibratedBaselineWPM`, aligned `ScriptMetrics.clampedWPM`, `createScriptFromTemplate`, `apply(preset:)`).
   - Create `Textream/TextreamiOS/Views/PaceCalibrationSheet.swift` (with `PaceCalibrationSettingsSection`).
   - Wire into `TextreamiOS/Views/SettingsView.swift`, `CreatorOnboardingSheet.swift`, `QuickComposerSheet.swift`, `ScriptLibrarySheet.swift`, and `TextreamiOS-Info.plist`.
   - Run `python3 -B tooling/guardrails/cli.py static`.

4. **Step 4 — Comprehensive Unit Tests (macOS & iOS):**
   - Create `Textream/TextreamTests/PaceCalibrationTests.swift` and update `SettingsModernizationTests.swift`.
   - Create `Textream/TextreamiOSTests/PaceCalibrationiOSTests.swift`.
   - Run `python3 -B tooling/guardrails/cli.py static` and `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`.

5. **Step 5 — Independent Engineering Review, PR Video Evidence, Draft PR & CI Verification:**
   - Dispatch mandatory `AGENTS.md` core reviewers (`senior-code-critic`, `review-changes`, `ponytail-review`) + SwiftUI/Audio/Security specialists on the implemented diff, fix all blocking defects, re-verify.
   - Generate and validate narrated PR video evidence (`tooling/pr-video-evidence/cli.py`) bound to exact head SHA.
   - Push `feat/issue-38-wpm-calibration`, open **draft** PR with `Closes #38`, decision log, and `pr-video-evidence` block, monitor GitHub Actions (`ci-apple.yml`, `ios-tests.yml`, `guardrails.yml`, `pr-video-evidence.yml`), and fix any Apple CI issues until green.

---

## 5. Test Plan per Acceptance Criterion

| Acceptance Criterion | Verification Tests |
| --- | --- |
| **AC-1: Guided 30s calibration reads live speech progress and computes natural WPM accurately (ignoring pauses > 2s)** | `PaceCalibrationTests` & `PaceCalibrationiOSTests`: (1) 80-word passage integrity (`prompt.words.count == metrics.spokenWordCount == canonicalTokens.count == 80`, zero annotations); (2) steady 125 WPM and 185 WPM simulated streams yield exact WPM (`±2 WPM`, zero 150 WPM seed bias); (3) exact boundary (`dt == 2.0` included, `dt == 2.001` excluded), multi-word post-pause re-anchor, `wordsDelta == 0` heartbeat ticks across a 4.0s pause, pre-speech 10s lead-in & trailing 10s silence; (4) implicit backward offset, explicit retake, re-reading words below high-water mark (cannot bypass 15-word gate), `dt == 0`, out-of-order, and non-finite (`NaN`/`Inf`) timestamps; (5) all 4 minimum-evidence corners (`14w/6s`, `15w/4.99s`, `15w/5s`, `>30s` wall clock with `<5s` active); (6) clamping at `90` and `240`; (7) end-to-end `PaceCalibrationEngine.processTranscript(_:at:)` with pause & self-correction reaching progress `1.0`. |
| **AC-2: Saving calibration updates default script duration estimates and Pacing Coach targets across macOS and iOS** | `PaceCalibrationTests` (macOS) & `PaceCalibrationiOSTests` (iOS): (1) `CreatorPreset.targetWPM(forBaseline:)` & `badgeLabel(forBaseline:)` across `nil`, `90`, `125`, `185`, `240`; (2) `NotchSettings` & `AppModel` persist `calibratedBaselineWPM`, reject corrupt/zero/negative/bool/out-of-range `UserDefaults` values, and verify reload-after-reset; (3) multi-step `PaceCalibrationPolicy` matrix (`150 → 180 → 120 → Reset 150`) updating active + default-target scripts (`presetID != nil` and `nil`), preserving custom non-active scripts, preserving Welcome seed `welcomeSeedEpoch`, and skipping tombstones; (4) `ScriptMetrics` / `AppModel.scriptMetrics` duration estimate updates (`150w @ 150 WPM = 60s` → `@ 180 WPM = 50s`); (5) non-tautological `TakeSessionController` (macOS: 150 WPM stream reports `.slow` against calibrated `185 WPM` vs `.onPace` at `150`) and `PromptSessionController` (iOS: `takeSummary.targetWPM` verified on page 0, after `goToPage(1)`, and in Talking Points mode); (6) `DanteScript` JSON round-trip & `StudioRemoteScriptSummary` unchanged. |
| **AC-3: Settings, onboarding checklist, Swift 6 concurrency & audio safety** | (1) `CreatorSetupChecklistState.evaluate` 4-arg backwards compatibility (`totalCount == 4`) and 5-arg `hasCalibratedPace` false/true; (2) `SettingsModalSheet.paceCalibration.id` uniqueness & `SettingsSearchIndex.search` for `"calibrate pace"`, `"30-second wpm"`, `"pacing coach"`; (3) Swift 6 off-`MainActor` `Task.detached` test for shared core types (`PaceCalibrationiOSTests`); (4) `IOSPaceCalibrationCaptureController` Simulator isolation & idempotent cancel test; (5) `PacingCoachEngine` live-take non-regression & `reset()` zeroing test. |
| **AC-4: Repository guardrails & CI** | Local: `python3 -B tooling/guardrails/cli.py static`, `python3 -B -m unittest discover -s tests -p 'test_*.py' -v`, `tooling/pr-video-evidence/cli.py validate`. Remote GitHub Actions: `ci-apple.yml` (`TextreamTests`, App Store archive compliance, x86_64 release build), `ios-tests.yml` (`TextreamiOSTests`), `guardrails.yml`, `pr-video-evidence.yml`. |

---

## 6. Risks & Rollback Plan

### Risks
1. **Swift 6 Actor Isolation / CoreAudio Realtime Thread Crash on iOS:** Mitigated by keeping `PromptMatcher`-owning `PaceCalibrationEngine` on `@MainActor`, keeping DTOs/`PaceCalibrationPolicy`/`PacingCoachEngine` `nonisolated Sendable`, composing parameterized `nonisolated` `RambleAudioTapBridge` + `Mutex` with mutex-drained 20 Hz metering, and testing off-`MainActor` + Simulator CI.
2. **Audio Session / Mic Contention & Privacy:** Mitigated by enforcing `#101a` `AudioRoutingCoordinator` / `AudioInputGate` / `SpeechResourceArbiter` on iOS, stopping `tableRead`/`DictationManager.stopAllActive()` on macOS, dismissing on `service.isPrompterActive`, preferring on-device speech with explicit privacy badge, and always deactivating `AVAudioSession` on dismiss/cancel/`deinit`.
3. **CloudKit/LAN LWW Sync & Welcome Seed Protection:** Mitigated by `PaceCalibrationPolicy` skipping tombstones, preserving `welcomeSeedEpoch` on untouched Welcome seeds, and updating non-active default-target scripts in-place without bumping `updatedAt`.
4. **No Local `xcodebuild` on Linux VM:** Mitigated by running all local guardrails/Python tests and verifying full macOS + iOS `xcodebuild test` suites on GitHub Actions `macos-26` CI before declaring done.

### Rollback Plan
- All work lives in small, logical commits on `feat/issue-38-wpm-calibration`.
- `UserDefaults` keys (`dante.mac.calibratedBaselineWPM`, `ios.calibratedBaselineWPM`) are purely additive with zero `DanteScript` schema changes. Rolling back is a clean `git revert` with zero data loss.

---

## 7. Council Review Decision Log

| Recommendation | Reviewer | Verdict | Reason |
| --- | --- | --- | --- |
| Keep `PaceCalibrationEngine` on `@MainActor` (DTOs & math `nonisolated Sendable`) so `PromptMatcher` compiles under Swift 6 `MainActor` isolation | Correctness #1 | **Accept** | Prevents guaranteed Swift 6 iOS compile error (`PromptMatcher` is implicitly `@MainActor`). |
| Anchor-only first event & post-pause re-anchor dropping `dt` & `wordsDelta`; ignore out-of-order / `dt == 0` / non-finite; epsilon `1e-9` at `2.0s`; cover all `PacingCoachEngine` mutators | Correctness #2, Failure Modes #7, Test Coverage #2 | **Accept** | Guarantees unbiased WPM math, prevents `NaN`/spikes, and avoids IEEE-754 boundary misclassification. |
| Guard `dt > 2.0s` against slow multi-word local Whisper chunks via per-word timestamps or chunk heuristic | Correctness #2 (part 2), Failure Modes #7 (part 2) | **Modify** | Keep the strict `dt > 2.0s` pause filter required by Issue #38 & unit tests; add an inline UX retry hint if `>50%` of progress updates were excluded due to slow local-model batching so users can switch to Apple Speech without changing the 2.0s contract. |
| Add optional `localeIdentifier: String? = nil` override to `DictationManager.start` & iOS capture so English passage uses an English locale | Correctness #3, UX #6, Failure Modes #4 | **Accept** | Prevents 0%-match calibration failure for creators whose global `speechLocale` is non-English. |
| Parameterize `RambleAudioTapBridge` (`requiresOnDeviceRecognition`, `taskHint`) & widen `RambleObserverRegistry`/`RambleAudioEngineBox` to `internal` instead of duplicating CoreAudio boilerplate | Correctness #4, Failure Modes #1, Maintainability #2, Simplicity #1 | **Modify** | Parameterize and reuse the low-level primitives in a concise `IOSPaceCalibrationCaptureController` (rather than adding calibration flags into Ramble's 999-line rollover state machine), avoiding duplication while preserving Ramble #28 zero-regression. |
| Enforce `#101a` `AudioRoutingCoordinator`, `AudioInputGate`, and `SpeechResourceArbiter` in iOS calibration capture + stop `tableRead` / active dictation + dismiss on `service.isPrompterActive` | Security #1, #4; Failure Modes #2; API #5 | **Accept** | Critical P0 audio-isolation and mic-contention safety invariant across macOS and iOS. |
| Prefer on-device recognition (`requiresOnDeviceRecognition = recognizer.supportsOnDeviceRecognition`), show pre-start privacy badge, and clarify iOS `NSSpeechRecognitionUsageDescription` | Security #2 | **Accept** | Ensures privacy-first on-device preference and App Store 5.1.1 transparency when network fallback is used. |
| Open modal in explicit Ready state (never auto-start on `.onAppear`), start 30s timer only when live, auto-complete on final word with bounded `<= 1.0s` flush & frozen timestamps | Security #3, UX #3, Failure Modes #5, #6, Correctness #5 | **Accept** | Prevents surprise mic activation, model-load timer erosion, and post-stop latency bias. |
| Fix iOS sheet-on-sheet collision by presenting `PaceCalibrationSheet` locally via `@State` inside `SettingsView`, `ScriptLibrarySheet`, and `CreatorOnboardingSheet`; add `.interactiveDismissDisabled` & `scenePhase == .background` teardown; wrap macOS onboarding `permissionsStep` in `ScrollView` | UX #1, Failure Modes #3, Maintainability #4 | **Accept** | Fixes P0 SwiftUI dropped-sheet bug on iOS and prevents layout clipping on macOS onboarding. |
| Isolate 20 Hz waveform and timer into dedicated leaf subviews; avoid 40-bar per-bar animation; bound transcript slice fed to `PromptMatcher` (`smartRetakeEnabled: false`); memoize `activeMetrics` in `ContentView` | Performance #1, #4, #7; UX #4 | **Accept** | Prevents 20 Hz full-sheet SwiftUI redraws and keeps per-partial alignment O(1). |
| Construct `SFSpeechRecognizer`/request/task outside `speechState.withLock` and drain 20 Hz audio levels from `@MainActor` (zero realtime `Task` allocations) | Performance #3 | **Accept** | Eliminates CoreAudio realtime-thread priority inversion and heap allocation. |
| Centralize baseline resolution & default-target library propagation in `Shared/PaceCalibrationPolicy`; single-pass O(N) write/sort; skip tombstones; preserve `welcomeSeedEpoch` & non-active `updatedAt` | Maintainability #1, Performance #2, API #1, Security #6 | **Accept** | Prevents macOS/iOS drift, protects Welcome seed & CloudKit LWW sync, and guarantees O(N) single disk write. |
| Drop bulk rewriting of non-active default-target library scripts | Simplicity #3 | **Modify** | Keep updating non-active default-target scripts locally in-place (preserving `updatedAt` and skipping tombstones/custom scripts) so AC-2 ("updates default script duration estimates") holds across the library without triggering CloudKit LWW churn. |
| Leave `PacingCoachEngine.swift` completely untouched | Simplicity #2, Maintainability #3 | **Reject** | Issue #38 explicitly specifies *"Measure actual spoken words per minute via `PacingCoachEngine`, ignoring pauses > 2s"*; instead we accept Performance #5 & API #3 to add minimal O(1) scalar accumulators with zero overhead on live takes. |
| Cut onboarding checklist & onboarding sheet entry points | Simplicity #4 | **Reject** | Issue #38 explicitly requests *"in macOS & iOS Settings (and onboarding checklist)"*; keeping the optional trailing `hasCalibratedPace: Bool? = nil` preserves 100% 4-step test compatibility while fulfilling the issue. |
| Collapse `PaceCalibrationPassage` & `PaceCalibrationResult` into `PaceCalibrationEngine` + `PaceCalibrationSnapshot` | Simplicity #5 | **Accept** | Reduces type ceremony cleanly without losing any invariant or testability. |
| Drop `recommendedScrollWordsPerSecond(forBaseline:)` | Simplicity #6 | **Accept** | Classic auto-scroll speed is outside Issue #38 AC-2; recorded as a follow-up to keep scope minimal. |
| Drop unused `lastPaceCalibrationDate` `UserDefaults` key & unify `calibratedBaselineWPM: Int?` property API | Simplicity #7 | **Accept** | No AC reads the calibration date; removes extra key/validation boilerplate across both platforms. |
| Strict `UserDefaults` read sanitization (reject missing/non-int/`CFBoolean`/out-of-range as `nil`), `removeObject(forKey:)` on reset, and align `AppModel.createNewScript` clamp to `ScriptMetrics.clampedWPM` (`90...240`) | Security #5, Failure Modes #8, API #4, Correctness #6 | **Accept** | Prevents `0 -> 90 WPM` silent corruption and unifies `90...240` bounds across platforms. |
| Inject `baselineWPMProvider` into `ScriptLibraryStore.init` (no `NotchSettings.shared` singleton leak) & keep `NotchSettings.resetToDefaults()` pure (wiring library revert in `SettingsView`) | Maintainability #7, API #2, Correctness #6 | **Accept** | Keeps unit tests fully isolated and ensures Reset All Settings reverts library targets cleanly. |
| Update all missed hardcoded `preset.targetWPM` / `preset.badgeLabel` sites across macOS & iOS + `TextreamService.activeTargetWPM` for file-backed docs | UX #2, Maintainability #6, API #5, Correctness #6 | **Accept** | Eliminates visible WPM mismatches between calibrated duration estimates and preset badges/menus. |
| Add `DantePalette` WCAG AA tokens, non-color active-word cue, Dynamic Type AX1–AX5 stacking, silent VoiceOver during live recording, distinct no-audio/no-match/too-few-words states, Settings deep-links, and interactive checklist row | UX #4, #5, #7, #8; Failure Modes #4, #7, #9 | **Accept** | Ensures accessible, trustworthy UX and graceful error recovery in Light & Dark mode. |
| Keep `PaceCalibrationEngine.swift` Foundation-only (`nonisolated` DTOs/policy), keep `CreatorOnboardingView` trailing-closure signature intact, keep zero `DanteScript` Codable/CloudKit/StudioRemote wire changes, and enforce `static_guardrails.py` ratchets | Maintainability #5, API #7, #8, Security #7, #8 | **Accept** | Protects cross-target Swift 6 compilation, wire compatibility, and static safety gates. |
| Add non-tautological `TakeSessionController` & `PromptSessionController` Pacing Coach tests, full boundary/heartbeat/retake math tests, reload-after-reset & multi-step library matrix tests, Swift 6 `Task.detached` test, and Simulator capture isolation test | Test Coverage #1–#7 | **Accept** | Ensures every AC and edge case is rigorously verified without tautological assertions. |
| Plain 80-word calibration passage (no brackets, bold, em-dashes, digits, contractions) & verify exact token count parity | Correctness #7 | **Accept** | Eliminates tokenization discrepancies between `PromptScript`, `ScriptMetrics`, and `PromptMatcher`. |
| Place iOS Settings calibration section higher (near Reading/Pacing controls instead of bottom) & extract small `PaceCalibrationSettingsRow` / `PaceCalibrationSettingsSection` views | UX #8, Maintainability #4 | **Accept** | Improves discoverability on iOS and keeps `SettingsView` readable. |

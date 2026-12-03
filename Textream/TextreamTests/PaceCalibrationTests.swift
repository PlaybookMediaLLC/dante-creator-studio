//
//  PaceCalibrationTests.swift
//  TextreamTests
//
//  Unit tests for Issue #38 (30-Second Personal WPM Calibration Test):
//  - Balanced 80-word calibration passage integrity
//  - Unbiased calibration WPM math & > 2.0s outlier pause filtering
//  - Boundary, heartbeat, post-pause batch, retake, duplicate/out-of-order/non-finite timestamp edge cases
//  - Minimum speech evidence gate & clamping
//  - End-to-end PaceCalibrationEngine.processTranscript alignment
//  - PacingCoachEngine live-take non-regression & reset() isolation
//  - CreatorPreset baseline offsets, NotchSettings persistence/sanitization/reset
//  - PaceCalibrationPolicy multi-step library propagation (Welcome seed & tombstone safety)
//  - Non-tautological TakeSessionController Pacing Coach target behavior
//  - CreatorSetupChecklistState 4/5-step compatibility, SettingsModalSheet & SettingsSearchIndex
//

import XCTest
@testable import Textream

@MainActor
final class PaceCalibrationTests: XCTestCase {

    // MARK: - Passage Integrity

    func testDefaultCalibrationPassageIsBalanced80SpokenWordsWithExactTokenParity() {
        let passage = PaceCalibrationEngine.defaultPassage
        let prompt = PromptScript(passage)
        let metrics = ScriptMetrics.measure(text: passage, wordsPerMinute: ScriptMetrics.defaultWPM)
        let tokens = PromptMatcher.canonicalTokens(passage)

        XCTAssertEqual(prompt.words.count, 80)
        XCTAssertEqual(prompt.words.filter { $0.isAnnotation }.count, 0)
        XCTAssertEqual(metrics.spokenWordCount, 80)
        XCTAssertEqual(tokens.count, 80)
        XCTAssertTrue((28...36).contains(metrics.estimatedSeconds))
    }

    // MARK: - Unbiased WPM Math & Outlier Pause Filtering

    func testSteady125And185WPMMeasureAccuratelyWithout150WPMSeedingBias() {
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }

        // Calm explainer: 125 WPM (1 word every 0.48s)
        var slowCoach = PacingCoachEngine(script: script, targetWPM: 150)
        for idx in 0..<40 {
            _ = slowCoach.recordProgress(characterOffset: offsets[idx], at: Double(idx + 1) * 0.48)
        }
        let slowMetrics = slowCoach.calibrationMetrics()
        XCTAssertTrue(slowMetrics.isReadyToSave)
        XCTAssertEqual(slowMetrics.measuredWords, 39) // First word anchors without targetWPM bias
        XCTAssertEqual(slowMetrics.excludedPauseCount, 0)
        XCTAssertEqual(slowMetrics.clampedWPM, 125)
        XCTAssertEqual(slowMetrics.rawWPM ?? 0, 125.0, accuracy: 0.5)

        // Energetic Shorts: 185 WPM (3 words every 0.97297s)
        var fastCoach = PacingCoachEngine(script: script, targetWPM: 150)
        let stepDuration = 3.0 / (185.0 / 60.0)
        for step in 1...15 {
            let wordIdx = step * 3 - 1
            _ = fastCoach.recordProgress(characterOffset: offsets[wordIdx], at: Double(step) * stepDuration)
        }
        let fastMetrics = fastCoach.calibrationMetrics()
        XCTAssertTrue(fastMetrics.isReadyToSave)
        XCTAssertEqual(fastMetrics.excludedPauseCount, 0)
        XCTAssertEqual(fastMetrics.clampedWPM, 185)
        XCTAssertEqual(fastMetrics.rawWPM ?? 0, 185.0, accuracy: 0.5)
    }

    func testOutlierPauseThresholdBoundaryAndPostPauseMultiWordReAnchor() {
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }

        // Exact boundary: dt == 2.0s included; dt == 2.001s excluded
        var boundaryCoach = PacingCoachEngine(script: script, targetWPM: 150, calibrationPauseThresholdSeconds: 2.0)
        _ = boundaryCoach.recordProgress(characterOffset: offsets[0], at: 10.0) // anchor
        _ = boundaryCoach.recordProgress(characterOffset: offsets[4], at: 12.0) // dt = 2.0s (4 words -> 120 WPM)
        XCTAssertEqual(boundaryCoach.calibrationMetrics().excludedPauseCount, 0)
        XCTAssertEqual(boundaryCoach.calibrationMetrics().measuredWords, 4)

        _ = boundaryCoach.recordProgress(characterOffset: offsets[6], at: 14.001) // dt = 2.001s -> excluded!
        let afterBoundary = boundaryCoach.calibrationMetrics()
        XCTAssertEqual(afterBoundary.excludedPauseCount, 1)
        XCTAssertEqual(afterBoundary.excludedPauseSeconds, 2.001, accuracy: 0.001)
        // Boundary words after >2s pause must not inflate measuredWords without time
        XCTAssertEqual(afterBoundary.measuredWords, 4)

        // Full 140 WPM read with a 5.0s pause followed by a 6-word resume jump
        var steadyCoach = PacingCoachEngine(script: script, targetWPM: 150)
        let secPer2Words = 2.0 / (140.0 / 60.0)
        var t = 1.0
        _ = steadyCoach.recordProgress(characterOffset: offsets[1], at: t) // anchor at word 2
        for idx in stride(from: 3, through: 21, by: 2) {
            t += secPer2Words
            _ = steadyCoach.recordProgress(characterOffset: offsets[idx], at: t)
        }
        // 5.0s outlier pause, then ASR resumes with a 6-word batch jump
        t += 5.0
        _ = steadyCoach.recordProgress(characterOffset: offsets[27], at: t)
        // Continue at steady 140 WPM
        for idx in stride(from: 29, through: 49, by: 2) {
            t += secPer2Words
            _ = steadyCoach.recordProgress(characterOffset: offsets[idx], at: t)
        }

        let metrics = steadyCoach.calibrationMetrics()
        XCTAssertTrue(metrics.isReadyToSave)
        XCTAssertEqual(metrics.excludedPauseCount, 1)
        XCTAssertEqual(metrics.excludedPauseSeconds, 5.0, accuracy: 0.01)
        XCTAssertEqual(metrics.clampedWPM, 140)
    }

    func testZeroWordHeartbeatsPreSpeechLeadInAndTrailingSilenceDoNotDistortWPM() {
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }
        var coach = PacingCoachEngine(script: script, targetWPM: 150)

        // 10s pre-speech lead-in before first word batch (6 words)
        coach.anchorStart(at: 0.0)
        var t = 10.0
        _ = coach.recordProgress(characterOffset: offsets[5], at: t) // anchor only
        XCTAssertEqual(coach.calibrationMetrics().excludedPauseCount, 0)
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, 0)

        // Speak 10 words at 160 WPM (2 words every 0.75s)
        for idx in stride(from: 7, through: 15, by: 2) {
            t += 0.75
            _ = coach.recordProgress(characterOffset: offsets[idx], at: t)
        }

        // Emit repeated wordsDelta == 0 heartbeat callbacks every 0.5s across a 4.0s pause
        let pauseStartOffset = offsets[15]
        for _ in 1...7 {
            t += 0.5
            _ = coach.recordProgress(characterOffset: pauseStartOffset, at: t)
        }
        // Next word arrives after 4.0s total silence
        t += 0.5
        _ = coach.recordProgress(characterOffset: offsets[17], at: t)
        XCTAssertEqual(coach.calibrationMetrics().excludedPauseCount, 1)
        XCTAssertEqual(coach.calibrationMetrics().excludedPauseSeconds, 4.0, accuracy: 0.01)

        // Resume at 160 WPM for 12 more words
        for idx in stride(from: 19, through: 29, by: 2) {
            t += 0.75
            _ = coach.recordProgress(characterOffset: offsets[idx], at: t)
        }

        let beforeTrailingSilence = coach.calibrationMetrics()
        // Wait 10s of trailing silence after final word
        _ = coach.recordProgress(characterOffset: offsets[29], at: t + 10.0)
        let afterTrailingSilence = coach.calibrationMetrics()

        XCTAssertEqual(beforeTrailingSilence, afterTrailingSilence)
        XCTAssertTrue(afterTrailingSilence.isReadyToSave)
        XCTAssertEqual(afterTrailingSilence.clampedWPM, 160)
    }

    func testRetakesReReadsDuplicateOutOfOrderAndNonFiniteTimestampsRemainSafe() {
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }
        var coach = PacingCoachEngine(script: script, targetWPM: 150)

        // Non-finite timestamp at entry must be ignored safely
        _ = coach.recordProgress(characterOffset: offsets[3], at: .nan)
        _ = coach.recordProgress(characterOffset: offsets[3], at: .infinity)
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, 0)

        // Speak words 1..6 (5 measured words)
        _ = coach.recordProgress(characterOffset: offsets[0], at: 1.0)
        for idx in 1...5 {
            _ = coach.recordProgress(characterOffset: offsets[idx], at: 1.0 + Double(idx) * 0.4)
        }
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, 5)

        // Implicit backward offset (isRetake: false) + re-reading words 1..6 three times
        // must NOT inflate measuredWords to bypass the 15-word minimum gate.
        for round in 0..<3 {
            let base = 5.0 + Double(round) * 4.0
            _ = coach.recordProgress(characterOffset: offsets[1], at: base, isRetake: false)
            for idx in 2...5 {
                _ = coach.recordProgress(characterOffset: offsets[idx], at: base + Double(idx) * 0.4)
            }
        }
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, 5)
        XCTAssertFalse(coach.calibrationMetrics().isReadyToSave)

        // Duplicate timestamp (dt == 0) & out-of-order timestamp must not credit free words
        _ = coach.recordProgress(characterOffset: offsets[6], at: 20.0) // advances past high-water
        let afterAdvance = coach.calibrationMetrics().measuredWords
        _ = coach.recordProgress(characterOffset: offsets[9], at: 20.0) // dt == 0 -> absorbed into anchor
        _ = coach.recordProgress(characterOffset: offsets[12], at: 19.5) // out-of-order -> ignored
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, afterAdvance)
        XCTAssertTrue(coach.calibrationMetrics().activeSpeakingSeconds.isFinite)
    }

    func testMinimumEvidenceCornersAndWPMClamping() {
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }

        // Corner 1: 14 words over 6.0s -> not ready
        var c1 = PacingCoachEngine(script: script)
        _ = c1.recordProgress(characterOffset: offsets[0], at: 1.0)
        for i in 1...14 {
            _ = c1.recordProgress(characterOffset: offsets[i], at: 1.0 + Double(i) * (6.0 / 14.0))
        }
        XCTAssertEqual(c1.calibrationMetrics().measuredWords, 14)
        XCTAssertFalse(c1.calibrationMetrics().isReadyToSave)

        // Corner 2: 15 words over 4.95s -> not ready (< 5.0s active)
        var c2 = PacingCoachEngine(script: script)
        _ = c2.recordProgress(characterOffset: offsets[0], at: 1.0)
        for i in 1...15 {
            _ = c2.recordProgress(characterOffset: offsets[i], at: 1.0 + Double(i) * 0.33)
        }
        XCTAssertEqual(c2.calibrationMetrics().measuredWords, 15)
        XCTAssertLessThan(c2.calibrationMetrics().activeSpeakingSeconds, 5.0)
        XCTAssertFalse(c2.calibrationMetrics().isReadyToSave)

        // Corner 3: 15 words over 5.0s -> ready (180 WPM)
        var c3 = PacingCoachEngine(script: script)
        _ = c3.recordProgress(characterOffset: offsets[0], at: 1.0)
        for i in 1...15 {
            _ = c3.recordProgress(characterOffset: offsets[i], at: 1.0 + Double(i) * (5.0 / 15.0))
        }
        XCTAssertTrue(c3.calibrationMetrics().isReadyToSave)
        XCTAssertEqual(c3.calibrationMetrics().clampedWPM, 180)

        // Corner 4: >30s wall clock filled with >2s pauses -> active < 5.0s -> not ready
        var c4 = PacingCoachEngine(script: script)
        for i in 0..<12 {
            _ = c4.recordProgress(characterOffset: offsets[i], at: Double(i) * 3.0)
        }
        XCTAssertFalse(c4.calibrationMetrics().isReadyToSave)
        XCTAssertGreaterThanOrEqual(c4.calibrationMetrics().excludedPauseCount, 10)

        // Clamping extremes: ultra-slow (~60 WPM -> 90) and ultra-fast (~320 WPM -> 240)
        var ultraSlow = PacingCoachEngine(script: script)
        _ = ultraSlow.recordProgress(characterOffset: offsets[0], at: 1.0)
        for i in 1...16 {
            _ = ultraSlow.recordProgress(characterOffset: offsets[i], at: 1.0 + Double(i) * 1.0)
        }
        XCTAssertEqual(ultraSlow.calibrationMetrics().clampedWPM, ScriptMetrics.minWPM)

        var ultraFast = PacingCoachEngine(script: script)
        _ = ultraFast.recordProgress(characterOffset: offsets[0], at: 1.0)
        for i in 1...30 {
            _ = ultraFast.recordProgress(characterOffset: offsets[i], at: 1.0 + Double(i) * 0.1875)
        }
        XCTAssertEqual(ultraFast.calibrationMetrics().clampedWPM, ScriptMetrics.maxWPM)
    }

    func testEndToEndPaceCalibrationEngineProcessTranscriptWithPauseReachesCompletion() {
        var engine = PaceCalibrationEngine()
        let words = PaceCalibrationEngine.defaultPassage.split(separator: " ").map(String.init)
        XCTAssertEqual(words.count, 80)

        // Simulate incremental ASR transcript at 160 WPM (2 words every 0.75s) with one 3.5s pause
        var spoken: [String] = []
        var t: TimeInterval = 1.0
        var latest = engine.currentSnapshot()
        for startIdx in stride(from: 0, to: words.count, by: 2) {
            if startIdx == 30 {
                t += 3.5 // 3.5s natural cough/drink pause
            } else if startIdx > 0 {
                t += 0.75
            }
            let endIdx = min(words.count, startIdx + 2)
            spoken.append(contentsOf: words[startIdx..<endIdx])
            latest = engine.processTranscript(spoken.joined(separator: " "), at: t)
        }

        XCTAssertTrue(latest.isPassageComplete)
        XCTAssertEqual(latest.progress, 1.0, accuracy: 0.001)
        XCTAssertTrue(latest.canSave)
        XCTAssertEqual(latest.metrics.excludedPauseCount, 1)
        if let wpm = latest.displayWPM {
            XCTAssertTrue((152...168).contains(wpm), "Expected ~160 WPM, got \(wpm)")
        } else {
            XCTFail("Expected displayWPM to be present after full 80-word passage")
        }

        // Verify reset zeroes all state cleanly for Try Again
        engine.reset()
        let afterReset = engine.currentSnapshot()
        XCTAssertEqual(afterReset.recognizedCharacterCount, 0)
        XCTAssertEqual(afterReset.spokenWordsCompleted, 0)
        XCTAssertEqual(afterReset.metrics.measuredWords, 0)
        XCTAssertEqual(afterReset.metrics.excludedPauseCount, 0)
        XCTAssertFalse(afterReset.canSave)
    }

    func testPacingCoachEngineResetClearsCalibrationAndPreservesLiveTakeBehavior() {
        let script = PromptScript((1...30).map { "word\($0)" }.joined(separator: " "))
        var coach = PacingCoachEngine(script: script, targetWPM: 150)

        // Live take behavior at 150 WPM (5 words every 2.0s) remains intact
        var snap = coach.snapshot(at: 0)
        for step in 1...6 {
            let offset = script.words[step * 5 - 1].characterRange.upperBound
            snap = coach.recordProgress(characterOffset: offset, at: Double(step) * 2.0)
        }
        XCTAssertEqual(snap.status, .onPace)
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, 25)
        XCTAssertEqual(coach.calibrationMetrics().clampedWPM, 150)

        // In-place reset zeroes calibration accumulators
        coach.reset()
        XCTAssertEqual(coach.calibrationMetrics().measuredWords, 0)
        XCTAssertEqual(coach.calibrationMetrics().activeSpeakingSeconds, 0)
        XCTAssertEqual(coach.calibrationMetrics().excludedPauseCount, 0)
    }

    // MARK: - Preset Offsets, Persistence, Library Propagation & Pacing Coach Target

    func testCreatorPresetBaselineOffsetsAndClamping() {
        // Uncalibrated returns factory defaults verbatim
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).targetWPM(forBaseline: nil), 150)
        XCTAssertEqual(CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: nil), 165)
        XCTAssertEqual(CreatorPreset.preset(for: .podcastInterview).targetWPM(forBaseline: nil), 140)
        XCTAssertEqual(CreatorPreset.preset(for: .keynoteLive).targetWPM(forBaseline: nil), 135)

        // 125 WPM calm explainer
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).targetWPM(forBaseline: 125), 125)
        XCTAssertEqual(CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: 125), 140)
        XCTAssertEqual(CreatorPreset.preset(for: .podcastInterview).targetWPM(forBaseline: 125), 115)
        XCTAssertEqual(CreatorPreset.preset(for: .keynoteLive).targetWPM(forBaseline: 125), 110)

        // 185 WPM energetic Shorts creator
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).targetWPM(forBaseline: 185), 185)
        XCTAssertEqual(CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: 185), 200)
        XCTAssertEqual(CreatorPreset.preset(for: .podcastInterview).targetWPM(forBaseline: 185), 175)
        XCTAssertEqual(CreatorPreset.preset(for: .keynoteLive).targetWPM(forBaseline: 185), 170)

        // Clamping at bounds (90 & 240)
        XCTAssertEqual(CreatorPreset.preset(for: .keynoteLive).targetWPM(forBaseline: 90), 90)
        XCTAssertEqual(CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: 240), 240)
        XCTAssertEqual(CreatorPreset.preset(for: .keynoteLive).targetWPM(forBaseline: 300), 225)
        XCTAssertTrue(CreatorPreset.preset(for: .shortsReels).badgeLabel(forBaseline: 185).contains("200 WPM"))
    }

    func testNotchSettingsCalibratedBaselinePersistenceSanitizationAndReloadAfterReset() throws {
        let suiteName = "com.dante.tests.paceCalibration.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Default uncalibrated state
        let initial = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertNil(initial.calibratedBaselineWPM)
        XCTAssertFalse(initial.hasCalibratedPace)
        XCTAssertEqual(initial.effectiveBaselineWPM, 150)

        // Save calibrated value & reload
        initial.calibratedBaselineWPM = 178
        let reloaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(reloaded.calibratedBaselineWPM, 178)
        XCTAssertTrue(reloaded.hasCalibratedPace)
        XCTAssertEqual(reloaded.effectiveBaselineWPM, 178)

        // Out-of-bounds write clamps
        reloaded.calibratedBaselineWPM = 320
        XCTAssertEqual(reloaded.calibratedBaselineWPM, 240)

        // Reset removes key cleanly across reload
        reloaded.calibratedBaselineWPM = nil
        let afterClear = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertNil(afterClear.calibratedBaselineWPM)
        XCTAssertFalse(afterClear.hasCalibratedPace)
        XCTAssertEqual(afterClear.effectiveBaselineWPM, 150)

        // Corrupt / wrong-type / boolean / non-finite / out-of-range stored values decode strictly as nil
        for corrupt: Any in [
            0, -10, 50, 400, "fast", true, false, 155.5,
            Double.nan, Double.infinity, -Double.infinity, Double.greatestFiniteMagnitude
        ] {
            defaults.set(corrupt, forKey: NotchSettings.calibratedBaselineWPMKey)
            let check = NotchSettings(defaults: defaults, notifyServices: false)
            XCTAssertNil(check.calibratedBaselineWPM, "Corrupt value \(corrupt) must decode as nil")
        }
    }

    func testMultiStepLibraryPropagationProtectsCustomTargetsTombstonesAndWelcomeSeed() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DantePaceLibrary-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))

        let welcome = DanteScript.welcomeScript(forMac: true)
        let activeNoPreset = DanteScript(
            title: "Active Explainer",
            pages: [Array(repeating: "word", count: 150).joined(separator: " ")],
            presetID: nil,
            targetWPM: 150
        )
        let defaultShorts = DanteScript(
            title: "Default Shorts",
            pages: ["Quick vertical tip"],
            presetID: .shortsReels,
            targetWPM: 165,
            createdAt: Date(timeIntervalSince1970: 500),
            updatedAt: Date(timeIntervalSince1970: 500)
        )
        let customNonActive = DanteScript(
            title: "Custom Rapid Read",
            pages: ["Fast ad read"],
            presetID: .youtubeStudio,
            targetWPM: 205,
            createdAt: Date(timeIntervalSince1970: 400),
            updatedAt: Date(timeIntervalSince1970: 400)
        )
        let tombstone = DanteScript(
            title: "Deleted Script",
            pages: ["Gone"],
            presetID: .podcastInterview,
            targetWPM: 140,
            deletedAt: Date().addingTimeInterval(-3600)
        )
        XCTAssertTrue(persistence.save([activeNoPreset, defaultShorts, customNonActive, welcome, tombstone]))

        var currentBaseline: Int? = nil
        let store = ScriptLibraryStore(
            persistence: persistence,
            notifyService: false,
            baselineWPMProvider: { currentBaseline }
        )
        store.selectScript(activeNoPreset)

        // Step 1: Calibrate 150 -> 180 WPM
        currentBaseline = 180
        _ = store.applyCalibratedBaselineWPM(180, previousBaselineWPM: nil)

        let activeAfter180 = try XCTUnwrap(store.scripts.first { $0.id == activeNoPreset.id })
        let shortsAfter180 = try XCTUnwrap(store.scripts.first { $0.id == defaultShorts.id })
        let customAfter180 = try XCTUnwrap(store.scripts.first { $0.id == customNonActive.id })
        let welcomeAfter180 = try XCTUnwrap(store.scripts.first { $0.id == welcome.id })

        XCTAssertEqual(activeAfter180.targetWPM, 180)
        XCTAssertEqual(ScriptMetrics.measure(pages: activeAfter180.pages, wordsPerMinute: activeAfter180.targetWPM).estimatedSeconds, 50)
        XCTAssertEqual(shortsAfter180.targetWPM, 195) // 180 + 15
        XCTAssertGreaterThan(shortsAfter180.updatedAt, defaultShorts.updatedAt, "Mutated non-active default script must bump updatedAt monotonically for CloudKit/LAN LWW safety")
        XCTAssertGreaterThan(activeAfter180.updatedAt, shortsAfter180.updatedAt, "Active script stays newest among mutated scripts")
        XCTAssertEqual(customAfter180.targetWPM, 205, "Custom non-active target must be preserved")
        XCTAssertEqual(customAfter180.updatedAt, customNonActive.updatedAt, "Unmodified custom script must keep original updatedAt")
        XCTAssertEqual(welcomeAfter180.syncTimestamp, DanteScript.welcomeSeedEpoch, "Untouched Welcome seed must keep welcomeSeedEpoch")

        // Creating a new script picks up calibrated baseline + preset offset
        let createdPodcast = store.createScript(title: "Calibrated Podcast", pages: ["Hello"], presetID: .podcastInterview)
        XCTAssertEqual(createdPodcast.targetWPM, 170) // 180 - 10

        // Step 2: Re-calibrate 180 -> 120 WPM
        store.selectScript(activeAfter180)
        currentBaseline = 120
        _ = store.applyCalibratedBaselineWPM(120, previousBaselineWPM: 180)
        XCTAssertEqual(store.scripts.first { $0.id == activeNoPreset.id }?.targetWPM, 120)
        XCTAssertEqual(store.scripts.first { $0.id == defaultShorts.id }?.targetWPM, 135) // 120 + 15
        XCTAssertEqual(store.scripts.first { $0.id == customNonActive.id }?.targetWPM, 205)

        // Step 3: Reset back to factory default (nil -> 150)
        currentBaseline = nil
        _ = store.applyCalibratedBaselineWPM(nil, previousBaselineWPM: 120)
        XCTAssertEqual(store.scripts.first { $0.id == activeNoPreset.id }?.targetWPM, 150)
        XCTAssertEqual(store.scripts.first { $0.id == defaultShorts.id }?.targetWPM, 165)
        XCTAssertEqual(store.scripts.first { $0.id == customNonActive.id }?.targetWPM, 205)

        // Soft-deleted tombstone remained deleted and untouched on disk
        let persistedAll = persistence.load()
        let persistedTombstone = try XCTUnwrap(persistedAll.first { $0.id == tombstone.id })
        XCTAssertTrue(persistedTombstone.isDeleted)
        XCTAssertEqual(persistedTombstone.targetWPM, 140)
    }

    func testTakeSessionControllerReflectsCalibratedTargetInLivePacingCoachStatus() {
        let words = (1...30).map { "word\($0)" }.joined(separator: " ")
        let script = PromptScript(words)
        let offsets = script.words.map { $0.characterRange.upperBound }

        // Default 150 WPM target -> speaking at 150 WPM reports .onPace
        let defaultController = TakeSessionController()
        defaultController.beginSession(
            script: script,
            scriptID: UUID(),
            scriptTitle: "Default Target",
            targetWPM: 150
        )
        for step in 1...6 {
            defaultController.recordProgress(characterOffset: offsets[step * 5 - 1], at: Double(step) * 2.0)
        }
        XCTAssertEqual(defaultController.targetWPM, 150)
        XCTAssertEqual(defaultController.paceSnapshot?.targetWPM, 150)
        XCTAssertEqual(defaultController.paceSnapshot?.status, .onPace)

        // Calibrated 185 WPM target -> exact same 150 WPM stream reports .slow
        let calibratedController = TakeSessionController()
        calibratedController.beginSession(
            script: script,
            scriptID: UUID(),
            scriptTitle: "Calibrated Target",
            targetWPM: 185
        )
        for step in 1...6 {
            calibratedController.recordProgress(characterOffset: offsets[step * 5 - 1], at: Double(step) * 2.0)
        }
        XCTAssertEqual(calibratedController.targetWPM, 185)
        XCTAssertEqual(calibratedController.paceSnapshot?.targetWPM, 185)
        XCTAssertEqual(calibratedController.paceSnapshot?.status, .slow)
        XCTAssertEqual(calibratedController.currentSummary(at: 12.0).targetWPM, 185)
    }

    // MARK: - Checklist, Settings Search, Locale Resolution & Wire Compatibility

    func testSetupChecklist5StepCalibrationAnd4StepBackwardsCompatibility() {
        let legacy4 = CreatorSetupChecklistState.evaluate(
            hasChosenPreset: true,
            hasConfiguredGuidance: true,
            hasCustomScript: true,
            hasRunSession: true
        )
        XCTAssertEqual(legacy4.totalCount, 4)
        XCTAssertTrue(legacy4.isAllComplete)

        let incomplete5 = CreatorSetupChecklistState.evaluate(
            hasChosenPreset: true,
            hasConfiguredGuidance: true,
            hasCustomScript: true,
            hasRunSession: true,
            hasCalibratedPace: false
        )
        XCTAssertEqual(incomplete5.totalCount, 5)
        XCTAssertEqual(incomplete5.completedCount, 4)
        XCTAssertEqual(incomplete5.progressLabel, "4 of 5")
        XCTAssertFalse(incomplete5.isAllComplete)
        XCTAssertEqual(incomplete5.steps.last?.id, CreatorSetupChecklistState.calibratePaceStepID)

        let complete5 = CreatorSetupChecklistState.evaluate(
            hasChosenPreset: true,
            hasConfiguredGuidance: true,
            hasCustomScript: true,
            hasRunSession: true,
            hasCalibratedPace: true
        )
        XCTAssertEqual(complete5.totalCount, 5)
        XCTAssertTrue(complete5.isAllComplete)
    }

    func testSettingsSearchIndexAndModalSheetIdentityAndLocaleResolution() {
        XCTAssertTrue(SettingsSearchIndex.search("calibrate pace").contains { $0.id == "general.calibratePace" && $0.tab == .general })
        XCTAssertTrue(SettingsSearchIndex.search("30-second wpm").contains { $0.id == "general.calibratePace" })
        XCTAssertTrue(SettingsSearchIndex.search("pacing coach").contains { $0.id == "general.calibratePace" })

        let modalIDs = [
            SettingsModalSheet.guidanceTest(.apple).id,
            SettingsModalSheet.guidanceTest(.local).id,
            SettingsModalSheet.paceCalibration.id,
            SettingsModalSheet.modelManager.id,
            SettingsModalSheet.acknowledgements.id
        ]
        XCTAssertEqual(Set(modalIDs).count, modalIDs.count)
        XCTAssertFalse(SettingsModalSheet.paceCalibration.id.isEmpty)

        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "en-GB"), "en-GB")
        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "es-ES"), "es-ES")
        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "fr-CA"), "fr-CA")
        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "de-DE"), "de-DE")
        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "pt_BR"), "pt-BR")
        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "it-IT"), "it-IT")
        XCTAssertEqual(PaceCalibrationPolicy.calibrationLocaleIdentifier(preferredLocaleIdentifier: "ja_JP"), "en-US")
        XCTAssertFalse(PaceCalibrationPolicy.usesEnglishFallback(forPreferredLocale: "es-MX"))
        XCTAssertTrue(PaceCalibrationPolicy.usesEnglishFallback(forPreferredLocale: "ja_JP"))
        XCTAssertFalse(PaceCalibrationPolicy.isNonEnglishPreferredLocale("en-AU"))
        XCTAssertTrue(PaceCalibrationPolicy.isNonEnglishPreferredLocale("fr-FR"))
    }

    func testRetakeStraddlingHighWaterMarkPreservesAccurateSteadyWPM() {
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }
        var coach = PacingCoachEngine(script: script, targetWPM: 150)

        // Speak words 1..15 at 150 WPM (1 word every 0.4s)
        var t = 1.0
        _ = coach.recordProgress(characterOffset: offsets[0], at: t)
        for idx in 1..<15 {
            t += 0.4
            _ = coach.recordProgress(characterOffset: offsets[idx], at: t)
        }
        // Retake back to word 10 and re-read to word 13 (below high-water 15)
        t += 0.4
        _ = coach.recordProgress(characterOffset: offsets[9], at: t, isRetake: true)
        t += 1.2
        _ = coach.recordProgress(characterOffset: offsets[12], at: t)

        // Multi-word batch jumps across high-water mark 15 to word 18 (5 words in 2.0s)
        t += 2.0
        _ = coach.recordProgress(characterOffset: offsets[17], at: t)

        // Continue speaking at 150 WPM for 10 more words
        for idx in 18..<28 {
            t += 0.4
            _ = coach.recordProgress(characterOffset: offsets[idx], at: t)
        }

        let metrics = coach.calibrationMetrics()
        XCTAssertTrue(metrics.isReadyToSave)
        XCTAssertEqual(metrics.clampedWPM, 150)
        XCTAssertEqual(metrics.rawWPM ?? 0, 150.0, accuracy: 0.5)
    }

    func testPauseIntervalSpeechRolloverFreezeTimestampAndHighExclusionRatio() {
        var engine = PaceCalibrationEngine()
        let words = PaceCalibrationEngine.defaultPassage.split(separator: " ").map(String.init)

        // Speak first 12 words at 150 WPM (2 words every 0.8s)
        var spoken: [String] = []
        var t: TimeInterval = 1.0
        for startIdx in stride(from: 0, to: 12, by: 2) {
            if startIdx > 0 { t += 0.8 }
            spoken.append(contentsOf: words[startIdx..<(startIdx + 2)])
            _ = engine.processTranscript(spoken.joined(separator: " "), at: t)
        }

        // 1. Hardware route rebuild (pauseInterval) across 4.0s must NOT add active time or count a user pause
        engine.pauseInterval()
        t += 4.0
        var postRouteSpoken: [String] = []
        for startIdx in stride(from: 12, to: 24, by: 2) {
            if startIdx > 12 { t += 0.8 }
            postRouteSpoken.append(contentsOf: words[startIdx..<(startIdx + 2)])
            _ = engine.processTranscript(postRouteSpoken.joined(separator: " "), at: t)
        }
        XCTAssertEqual(engine.currentSnapshot().metrics.excludedPauseCount, 0)

        // 2. Speech task rollover across a genuine 3.5s user pause MUST re-sync matcher AND exclude the pause
        engine.resetTranscriptCursorForSpeechRollover()
        t += 3.5
        var postRolloverSpoken: [String] = []
        for startIdx in stride(from: 24, to: 38, by: 2) {
            if startIdx > 24 { t += 0.8 }
            postRolloverSpoken.append(contentsOf: words[startIdx..<(startIdx + 2)])
            _ = engine.processTranscript(postRolloverSpoken.joined(separator: " "), at: t)
        }
        let beforeFreeze = engine.currentSnapshot()
        XCTAssertEqual(beforeFreeze.metrics.excludedPauseCount, 1)
        XCTAssertTrue(beforeFreeze.canSave)
        XCTAssertTrue((145...155).contains(beforeFreeze.displayWPM ?? 0))

        // 3. Freezing capture timestamp prevents 3.0s post-stop flush latency from depressing WPM or adding pauses
        let stopTime = t
        engine.freezeCaptureTimestamp(at: stopTime)
        postRolloverSpoken.append(contentsOf: words[38..<40])
        let afterLateFlush = engine.processTranscript(postRolloverSpoken.joined(separator: " "), at: stopTime + 3.0)
        XCTAssertEqual(afterLateFlush.metrics.excludedPauseCount, 1)
        XCTAssertEqual(afterLateFlush.displayWPM, beforeFreeze.displayWPM)

        // 4. High exclusion ratio flag triggers when totalProgressEvents >= 4 and > 50% are excluded pauses
        let script = PromptScript(PaceCalibrationEngine.defaultPassage)
        let offsets = script.words.map { $0.characterRange.upperBound }
        var slowBatchCoach = PacingCoachEngine(script: script)
        _ = slowBatchCoach.recordProgress(characterOffset: offsets[0], at: 1.0) // first-word anchor (0 events)
        _ = slowBatchCoach.recordProgress(characterOffset: offsets[4], at: 3.5) // event 1: excluded (>2s)
        _ = slowBatchCoach.recordProgress(characterOffset: offsets[8], at: 6.2) // event 2: excluded (>2s)
        _ = slowBatchCoach.recordProgress(characterOffset: offsets[10], at: 7.0) // event 3: included
        XCTAssertFalse(slowBatchCoach.calibrationMetrics().hasHighExclusionRatio, "Requires at least 4 progress events")
        _ = slowBatchCoach.recordProgress(characterOffset: offsets[14], at: 9.6) // event 4: excluded (>2s)
        let highExclusion = slowBatchCoach.calibrationMetrics()
        XCTAssertEqual(highExclusion.totalProgressEvents, 4)
        XCTAssertEqual(highExclusion.excludedPauseCount, 3)
        XCTAssertTrue(highExclusion.hasHighExclusionRatio)
    }

    func testCalibrateDownAndUpStayDeterministicUnderCloudKitAndLANMergeAndProtectActiveWelcomeSeed() throws {
        // 1. Calibrating while untouched Welcome seed is active preserves welcomeSeedEpoch & sets shouldTriggerSync == false
        let welcome = DanteScript.welcomeScript(forMac: true)
        let welcomeUpdate = PaceCalibrationPolicy.applyingBaselineChange(
            to: [welcome],
            activeScriptID: welcome.id,
            previousBaselineWPM: nil,
            newBaselineWPM: 180
        )
        XCTAssertTrue(welcomeUpdate.activeScriptChanged)
        XCTAssertFalse(welcomeUpdate.shouldTriggerSync, "Untouched Welcome seed alone must never trigger CloudKit push")
        let updatedWelcome = try XCTUnwrap(welcomeUpdate.scripts.first)
        XCTAssertEqual(updatedWelcome.targetWPM, 180)
        XCTAssertEqual(updatedWelcome.syncTimestamp, DanteScript.welcomeSeedEpoch)
        XCTAssertTrue(
            ScriptSyncCoordinator.scriptsNeedingPush(merged: welcomeUpdate.scripts, cloudBaseline: [:]).isEmpty,
            "Untouched Welcome seed must remain excluded from CloudKit push"
        )

        // 2. Calibrating DOWN (150 -> 125 WPM) must win deterministically over stale 150 WPM peer copy in DanteScript.merge
        let olderNonActive = DanteScript(
            title: "Older Explainer",
            pages: ["Intro body"],
            presetID: .youtubeStudio,
            targetWPM: 150,
            createdAt: Date(timeIntervalSince1970: 100),
            updatedAt: Date(timeIntervalSince1970: 100)
        )
        let newerNonActive = DanteScript(
            title: "Newer Short",
            pages: ["Hook body"],
            presetID: .shortsReels,
            targetWPM: 165,
            createdAt: Date(timeIntervalSince1970: 200),
            updatedAt: Date(timeIntervalSince1970: 200)
        )
        let remotePeerSnapshot = [olderNonActive, newerNonActive]

        let calibratedDown = PaceCalibrationPolicy.applyingBaselineChange(
            to: remotePeerSnapshot,
            activeScriptID: nil,
            previousBaselineWPM: nil,
            newBaselineWPM: 125
        )
        XCTAssertTrue(calibratedDown.shouldTriggerSync)
        let localOlder = try XCTUnwrap(calibratedDown.scripts.first { $0.id == olderNonActive.id })
        let localNewer = try XCTUnwrap(calibratedDown.scripts.first { $0.id == newerNonActive.id })
        XCTAssertEqual(localOlder.targetWPM, 125)
        XCTAssertEqual(localNewer.targetWPM, 140)
        XCTAssertGreaterThan(localNewer.updatedAt, localOlder.updatedAt, "Relative library recency order must be preserved")

        let mergedAfterDown = DanteScript.merge(local: calibratedDown.scripts, remote: remotePeerSnapshot)
        XCTAssertEqual(mergedAfterDown.first { $0.id == olderNonActive.id }?.targetWPM, 125)
        XCTAssertEqual(mergedAfterDown.first { $0.id == newerNonActive.id }?.targetWPM, 140)
    }

    func testRambleTargetFormatAndDraftSessionHonorCalibratedBaselineOffsets() {
        let defaultShorts = RambleTargetFormat(presetID: .shortsReels)
        XCTAssertEqual(defaultShorts.targetWPM, 165)

        let calibratedShorts = RambleTargetFormat(presetID: .shortsReels, baselineWPM: 180)
        XCTAssertEqual(calibratedShorts.targetWPM, 195)

        var session = RambleDraftSession(
            rawTranscript: "Quick test script",
            format: calibratedShorts
        )
        session.selectPreset(.keynoteLive, baselineWPM: 180)
        XCTAssertEqual(session.format.targetWPM, 165) // 180 - 15
    }

    // MARK: - Follow-Ups: Classic Auto-Scroll Speed, Localized Passages & CloudKit Sync

    func testClassicAutoScrollSpeedMappingAndManualOverridePreservation() throws {
        // Uncalibrated preserves exact factory preset scroll speeds
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).recommendedScrollWordsPerSecond(forBaseline: nil), 2.5)
        XCTAssertEqual(CreatorPreset.preset(for: .shortsReels).recommendedScrollWordsPerSecond(forBaseline: nil), 3.0)

        // Calibrated baselines map cleanly onto 0.5 wps steps within 0.5...8.0
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).recommendedScrollWordsPerSecond(forBaseline: 120), 2.0)
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).recommendedScrollWordsPerSecond(forBaseline: 180), 3.0)
        XCTAssertEqual(CreatorPreset.preset(for: .youtubeStudio).recommendedScrollWordsPerSecond(forBaseline: 240), 4.0)
        XCTAssertEqual(CreatorPreset.preset(for: .shortsReels).recommendedScrollWordsPerSecond(forBaseline: 195), 3.5) // 210 WPM -> 3.5 wps
        XCTAssertEqual(CreatorPreset.preset(for: .keynoteLive).recommendedScrollWordsPerSecond(forBaseline: 90), 1.5)

        let suiteName = "com.dante.tests.paceScrollSpeed.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        settings.apply(preset: CreatorPreset.preset(for: .youtubeStudio))
        XCTAssertEqual(settings.scrollSpeed, 2.5)

        // Calibrating to 210 WPM updates Classic scrollSpeed from 2.5 -> 3.5 wps
        _ = settings.applyCalibratedBaselineWPM(210, activePresetID: .youtubeStudio)
        XCTAssertEqual(settings.scrollSpeed, 3.5)

        // Resetting back to nil reverts default Classic scrollSpeed from 3.5 -> 2.5 wps
        _ = settings.applyCalibratedBaselineWPM(nil, activePresetID: .youtubeStudio)
        XCTAssertEqual(settings.scrollSpeed, 2.5)

        // Re-calibrate to 210 WPM (3.5 wps), then manually drag slider to 3.0 wps (equals factory default!).
        // A subsequent recalibration must preserve the user's intentional manual 3.0 wps override.
        _ = settings.applyCalibratedBaselineWPM(210, activePresetID: .youtubeStudio)
        XCTAssertEqual(settings.scrollSpeed, 3.5)
        settings.scrollSpeed = 3.0
        _ = settings.applyCalibratedBaselineWPM(120, activePresetID: .youtubeStudio)
        XCTAssertEqual(settings.scrollSpeed, 3.0)

        // Applying Shorts preset while calibrated at 120 WPM maps 135 WPM -> 2.5 wps
        settings.apply(preset: CreatorPreset.preset(for: .shortsReels))
        XCTAssertEqual(settings.scrollSpeed, 2.5)

        // Manual slider customization (e.g., 5.5 wps) must be preserved across recalibration
        settings.scrollSpeed = 5.5
        _ = settings.applyCalibratedBaselineWPM(180, activePresetID: .shortsReels)
        XCTAssertEqual(settings.scrollSpeed, 5.5)
    }

    func testAllLocalizedCalibrationPassagesHaveExact80WordParityAndEndToEndSpanishTracking() throws {
        for lang in PaceCalibrationPolicy.supportedPassageLanguageCodes {
            let passage = try XCTUnwrap(PaceCalibrationPolicy.passage(forLanguageCode: lang))
            let prompt = PromptScript(passage)
            let metrics = ScriptMetrics.measure(text: passage, wordsPerMinute: ScriptMetrics.defaultWPM)
            let tokens = PromptMatcher.canonicalTokens(passage)

            XCTAssertEqual(prompt.words.count, 80, "Language '\(lang)' PromptScript word count must be 80")
            XCTAssertEqual(prompt.words.filter { $0.isAnnotation }.count, 0, "Language '\(lang)' must have zero annotations")
            XCTAssertEqual(metrics.spokenWordCount, 80, "Language '\(lang)' ScriptMetrics spokenWordCount must be 80")
            XCTAssertEqual(tokens.count, 80, "Language '\(lang)' PromptMatcher canonicalTokens count must be 80")
        }

        // Bare primary codes and ICU @keyword suffixes resolve cleanly to SFSpeechRecognizer-compatible locales
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "es").recognitionLocaleIdentifier, "es-ES")
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "fr").recognitionLocaleIdentifier, "fr-FR")
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "de").recognitionLocaleIdentifier, "de-DE")
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "pt").recognitionLocaleIdentifier, "pt-BR")
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "it").recognitionLocaleIdentifier, "it-IT")
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "es@calendar=gregorian").recognitionLocaleIdentifier, "es-ES")
        XCTAssertFalse(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "es@calendar=gregorian").usedEnglishFallback)
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "fr_CA@rg=cazzzz").recognitionLocaleIdentifier, "fr-CA")
        XCTAssertEqual(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "es-419").recognitionLocaleIdentifier, "es-419")

        // End-to-end Spanish calibration tracks natively at 150 WPM (2 words every 0.8s)
        var spanishEngine = PaceCalibrationEngine(preferredLocaleIdentifier: "es-MX")
        let spanishWords = spanishEngine.script.text.split(separator: " ").map(String.init)
        XCTAssertEqual(spanishWords.count, 80)

        var spoken: [String] = []
        var t: TimeInterval = 1.0
        var snapshot = spanishEngine.currentSnapshot()
        for startIdx in stride(from: 0, to: spanishWords.count, by: 2) {
            if startIdx > 0 { t += 0.8 }
            spoken.append(contentsOf: spanishWords[startIdx..<(startIdx + 2)])
            snapshot = spanishEngine.processTranscript(spoken.joined(separator: " "), at: t)
        }
        XCTAssertTrue(snapshot.isPassageComplete)
        XCTAssertTrue(snapshot.canSave)
        XCTAssertTrue((145...155).contains(snapshot.displayWPM ?? 0))
    }

    func testCloudKitPaceCalibrationSyncLWWConvergesSavesAndResets() async throws {
        let t1 = Date(timeIntervalSince1970: 1_000.250)
        let t2 = Date(timeIntervalSince1970: 1_000.400)
        let t3 = SyncedPaceCalibration.nextMonotonicTimestamp(after: t2, now: t2)

        // Deterministic commutative LWW merge including sub-second monotonic reset
        let p1 = SyncedPaceCalibration(baselineWPM: 165, updatedAt: t1)
        let p2 = SyncedPaceCalibration(baselineWPM: 130, updatedAt: t2)
        let pReset = SyncedPaceCalibration(baselineWPM: nil, updatedAt: t3)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: p1, remote: p2), p2)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: p2, remote: p1), p2)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: p2, remote: pReset), pReset)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: pReset, remote: p2), pReset)

        // Sub-second JSON payload round-trip preserves fractional seconds and tolerance equivalence
        let encoded = try SyncedPaceCalibration.encodePayload(pReset)
        let decoded = try XCTUnwrap(SyncedPaceCalibration.decodePayload(encoded))
        XCTAssertTrue(decoded.isSyncEquivalent(to: pReset))
        XCTAssertEqual(SyncedPaceCalibration.merge(local: p2, remote: decoded)?.baselineWPM, nil)

        // Within-tolerance tie-breakers are commutative (calibrated > nil, higher WPM > lower WPM)
        let tieNil = SyncedPaceCalibration(baselineWPM: nil, updatedAt: t1)
        let tieLow = SyncedPaceCalibration(baselineWPM: 140, updatedAt: t1.addingTimeInterval(0.001))
        let tieHigh = SyncedPaceCalibration(baselineWPM: 175, updatedAt: t1.addingTimeInterval(0.0005))
        XCTAssertEqual(SyncedPaceCalibration.merge(local: tieNil, remote: tieLow)?.baselineWPM, 140)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: tieLow, remote: tieNil)?.baselineWPM, 140)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: tieLow, remote: tieHigh)?.baselineWPM, 175)
        XCTAssertEqual(SyncedPaceCalibration.merge(local: tieHigh, remote: tieLow)?.baselineWPM, 175)

        // Corrupt JSON, oversized JSON, out-of-bounds epochs, and out-of-range WPMs are handled safely
        XCTAssertNil(SyncedPaceCalibration.decodePayload(Data("not-json".utf8)))
        XCTAssertNil(SyncedPaceCalibration.decodePayload(Data(repeating: 0x20, count: 5_000)))
        let outOfRangeWPMJSON = Data(#"{"baselineWPM":999,"updatedAt":"2026-01-01T12:00:00.500Z"}"#.utf8)
        XCTAssertEqual(SyncedPaceCalibration.decodePayload(outOfRangeWPMJSON)?.baselineWPM, ScriptMetrics.maxWPM)
        let futureEpochJSON = Data(#"{"baselineWPM":160,"updatedAt":99999999999}"#.utf8)
        XCTAssertNil(SyncedPaceCalibration.decodePayload(futureEpochJSON))

        // End-to-end coordinator + NotchSettings sync with idempotent pushCount verification
        let suiteName = "com.dante.tests.paceCloudSync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = InMemoryPaceCalibrationSyncTransport()
        let coordinator = PaceCalibrationSyncCoordinator(transport: transport)
        let settings = NotchSettings(defaults: defaults, notifyServices: false)

        // Resetting an uncalibrated Mac must NOT fabricate a reset tombstone
        settings.resetToDefaults()
        XCTAssertNil(settings.paceCalibrationPreference)

        // Local Mac saves 185 WPM -> pushes once to CloudKit; repeated syncs do NOT re-push
        _ = settings.applyCalibratedBaselineWPM(185, activePresetID: .youtubeStudio)
        let pushed = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: true)
        XCTAssertEqual(pushed?.baselineWPM, 185)
        XCTAssertEqual(transport.currentStored()?.baselineWPM, 185)
        XCTAssertEqual(transport.pushCount, 1)

        _ = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: true)
        XCTAssertEqual(transport.pushCount, 1, "Idempotent sync must not re-push equivalent fractional timestamps")

        // Corrupt remote payload is self-healed by valid local state
        transport.seedRawPayload(Data("corrupt".utf8))
        let healed = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: true)
        XCTAssertEqual(healed?.baselineWPM, 185)
        XCTAssertEqual(transport.currentStored()?.baselineWPM, 185)
        XCTAssertEqual(transport.pushCount, 2)

        // Disabled / offline / throwing transport preserves local state without pushing
        let disabledResult = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: false)
        XCTAssertEqual(disabledResult?.baselineWPM, 185)
        XCTAssertEqual(transport.pushCount, 2)

        transport.shouldThrowOnFetch = true
        let errorResult = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: true)
        XCTAssertEqual(errorResult?.baselineWPM, 185)
        transport.shouldThrowOnFetch = false

        // Remote iPhone calibrates newer 130 WPM -> Mac pulls & updates baseline + scrollSpeed
        let remoteNewer = SyncedPaceCalibration(
            baselineWPM: 130,
            updatedAt: Date().addingTimeInterval(60)
        )
        transport.seed(remoteNewer)
        let pulled = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: true)
        let unwrappedPulled = try XCTUnwrap(pulled)
        let applyResult = settings.applySyncedPaceCalibration(unwrappedPulled, activePresetID: .youtubeStudio)
        XCTAssertTrue(applyResult.changed)
        XCTAssertEqual(applyResult.previousBaselineWPM, 185)
        XCTAssertEqual(settings.calibratedBaselineWPM, 130)
        XCTAssertEqual(settings.scrollSpeed, 2.0)

        // Remote iPhone explicitly resets to default (nil) -> Mac pulls & clears baseline cleanly
        let remoteReset = SyncedPaceCalibration(
            baselineWPM: nil,
            updatedAt: Date().addingTimeInterval(120)
        )
        transport.seed(remoteReset)
        let pulledResetRaw = await coordinator.synchronize(local: settings.paceCalibrationPreference, enabled: true)
        let pulledReset = try XCTUnwrap(pulledResetRaw)
        let resetResult = settings.applySyncedPaceCalibration(pulledReset, activePresetID: .youtubeStudio)
        XCTAssertTrue(resetResult.changed)
        XCTAssertNil(settings.calibratedBaselineWPM)
        XCTAssertEqual(settings.scrollSpeed, 2.5)
    }

    func testCorruptUpdatedAtAndLegacyBaselineUpgradeAndMacScriptLibraryStoreSync() async throws {
        let suiteName = "com.dante.tests.paceLegacyMacStore.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Legacy upgrade: baseline stored without updatedAt loads with legacyBaselineTimestamp
        defaults.set(172, forKey: NotchSettings.calibratedBaselineWPMKey)
        let legacyLoaded = NotchSettings(defaults: defaults, notifyServices: false)
        XCTAssertEqual(legacyLoaded.calibratedBaselineWPM, 172)
        XCTAssertEqual(legacyLoaded.calibratedBaselineUpdatedAt, PaceCalibrationPolicy.legacyBaselineTimestamp)

        // Corrupt updatedAt values are rejected cleanly
        let corruptTimestamps: [Any] = [true, false, -5.0, 0.0, Double.nan, Double.infinity, Double.greatestFiniteMagnitude, "not-a-date"]
        for corrupt in corruptTimestamps {
            defaults.removeObject(forKey: NotchSettings.calibratedBaselineWPMKey)
            defaults.set(corrupt, forKey: NotchSettings.calibratedBaselineUpdatedAtKey)
            let check = NotchSettings(defaults: defaults, notifyServices: false)
            XCTAssertNil(check.paceCalibrationPreference, "Corrupt timestamp \(corrupt) must be ignored")
        }

        // End-to-end macOS ScriptLibraryStore.syncWithCloud() + handleRemoteCloudKitNotification()
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("PaceCalibrationMacSync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        let paceTransport = InMemoryPaceCalibrationSyncTransport()
        let scriptTransport = InMemoryScriptSyncTransport()
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json")),
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            notifyService: false,
            baselineWPMProvider: { settings.calibratedBaselineWPM },
            paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator(transport: paceTransport),
            paceCalibrationPreferenceProvider: { settings.paceCalibrationPreference },
            applySyncedPaceCalibrationHandler: { synced, presetID in
                settings.applySyncedPaceCalibration(synced, activePresetID: presetID)
            },
            iCloudSyncEnabledProvider: { true }
        )

        // Create one default-target script and one manually customized active script
        let defaultScript = store.createScript(title: "Default Target", presetID: .youtubeStudio)
        let customActive = store.createScript(title: "Custom Active", presetID: .youtubeStudio, targetWPM: 195)
        store.selectScript(customActive)

        // Seed remote 180 WPM calibration -> syncWithCloud updates default script, preserves custom active script
        paceTransport.seed(SyncedPaceCalibration(baselineWPM: 180, updatedAt: Date().addingTimeInterval(30)))
        await store.syncWithCloud()

        XCTAssertEqual(settings.calibratedBaselineWPM, 180)
        XCTAssertEqual(store.scripts.first(where: { $0.id == defaultScript.id })?.targetWPM, 180)
        XCTAssertEqual(store.scripts.first(where: { $0.id == customActive.id })?.targetWPM, 195)
        XCTAssertEqual(paceTransport.pushCount, 0)

        // Silent CloudKit push notification pulls a newer remote baseline without echoing a push
        paceTransport.seed(SyncedPaceCalibration(baselineWPM: 135, updatedAt: Date().addingTimeInterval(90)))
        await store.handleRemoteCloudKitNotification()
        XCTAssertEqual(settings.calibratedBaselineWPM, 135)
        XCTAssertEqual(store.scripts.first(where: { $0.id == defaultScript.id })?.targetWPM, 135)
        XCTAssertEqual(store.scripts.first(where: { $0.id == customActive.id })?.targetWPM, 195)
        XCTAssertEqual(paceTransport.pushCount, 0)
    }
}

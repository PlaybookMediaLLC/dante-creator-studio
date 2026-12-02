//
//  PaceCalibrationiOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing suite for Issue #38 (30-Second Personal WPM Calibration Test) on iOS/iPadOS:
//  - Swift 6 off-MainActor safety for shared PacingCoachEngine, PaceCalibrationPolicy & CreatorPreset
//  - Calibration WPM math, > 2.0s outlier pause exclusion & end-to-end PaceCalibrationEngine parity
//  - IOSPaceCalibrationCaptureController Simulator isolation & #101a audio gate fail-closed guard
//  - AppModel persistence, corrupt UserDefaults sanitization, reset reload, script duration updates,
//    template/new-script creation, preserveScriptTargetWPM parity & multi-step library propagation
//  - Non-tautological PromptSessionController Pacing Coach target updates across pages & Talking Points
//

import Foundation
import Testing
@testable import TextreamiOS

struct PaceCalibrationiOSTests {

    @Test
    func sharedPaceCalibrationCoreExecutesOffMainActorInSwift6() async {
        let result = await Task.detached(priority: .userInitiated) { () -> (Int?, Int, Int) in
            let script = PromptScript(PaceCalibrationEngine.defaultPassage)
            var coach = PacingCoachEngine(script: script, targetWPM: 150)
            let offsets = script.words.map { $0.characterRange.upperBound }

            // 130 WPM read with a 3.2s pause excluded
            let stepSec = 2.0 / (130.0 / 60.0)
            var t = 1.0
            _ = coach.recordProgress(characterOffset: offsets[1], at: t)
            for idx in stride(from: 3, through: 21, by: 2) {
                t += stepSec
                _ = coach.recordProgress(characterOffset: offsets[idx], at: t)
            }
            t += 3.2
            _ = coach.recordProgress(characterOffset: offsets[25], at: t)
            for idx in stride(from: 27, through: 45, by: 2) {
                t += stepSec
                _ = coach.recordProgress(characterOffset: offsets[idx], at: t)
            }
            let metrics = coach.calibrationMetrics()
            let shortsWPM = CreatorPreset.preset(for: .shortsReels).targetWPM(forBaseline: metrics.clampedWPM)
            return (metrics.clampedWPM, metrics.excludedPauseCount, shortsWPM)
        }.value

        #expect(result.0 == 130)
        #expect(result.1 == 1)
        #expect(result.2 == 145)
    }

    @MainActor
    @Test
    func paceCalibrationEngineTracksLiveTranscriptAndExcludesOutlierPauses() {
        var engine = PaceCalibrationEngine()
        let words = PaceCalibrationEngine.defaultPassage.split(separator: " ").map(String.init)
        #expect(words.count == 80)

        var spoken: [String] = []
        var t: TimeInterval = 2.0
        var snapshot = engine.currentSnapshot()

        // Speak at 180 WPM (3 words every 1.0s) with a 4.0s pause mid-passage
        for startIdx in stride(from: 0, to: words.count, by: 3) {
            if startIdx == 36 {
                t += 4.0
            } else if startIdx > 0 {
                t += 1.0
            }
            let endIdx = min(words.count, startIdx + 3)
            spoken.append(contentsOf: words[startIdx..<endIdx])
            snapshot = engine.processTranscript(spoken.joined(separator: " "), at: t)
        }

        #expect(snapshot.isPassageComplete)
        #expect(snapshot.canSave)
        #expect(snapshot.metrics.excludedPauseCount == 1)
        #expect((172...188).contains(snapshot.displayWPM ?? 0))
    }

    @MainActor
    @Test
    func iosCaptureControllerInitializesIsolatedAndFailsClosedWhenGateClosed() async {
        let (controller, coordinator) = IOSPaceCalibrationCaptureController.makeIsolatedForTesting()
        #expect(controller.state == .idle)
        #expect(!controller.hasActiveLiveASRLease)

        // Idempotent cancel when idle must stay clean
        await controller.cancel()
        #expect(controller.state == .idle)

        // Close AudioInputGate (#101a synthesis playback) -> start() must fail-closed immediately
        let holdToken = UUID()
        _ = coordinator.inputGate.close(token: holdToken)
        await controller.start(localeIdentifier: "en-US", preferredAudioInputUID: nil)
        #expect(controller.state.errorMessage != nil)
        #expect(!controller.hasActiveLiveASRLease)

        // Repeated start() while gate remains closed must stay in error cleanly without hanging or leaking leases
        await controller.start(localeIdentifier: "en-US", preferredAudioInputUID: nil)
        #expect(controller.state.errorMessage != nil)
        #expect(!controller.hasActiveLiveASRLease)
        _ = coordinator.inputGate.open(token: holdToken)

        // Active camera capture recording (#101a) must also fail-closed
        coordinator.setCaptureRecordingActive(true)
        await controller.start(localeIdentifier: "en-US", preferredAudioInputUID: nil)
        #expect(controller.state.errorMessage != nil)
        #expect(!controller.hasActiveLiveASRLease)
        coordinator.setCaptureRecordingActive(false)
    }

    @MainActor
    @Test
    func appModelPersistsCalibratedBaselineUpdatesDurationEstimatesAndPropagatesCleanly() throws {
        let suiteName = "PaceCalibrationiOSTests.AppModel.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteiOSPaceCal-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let filePersistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))

        let model = AppModel(defaults: defaults, filePersistence: filePersistence)
        #expect(model.calibratedBaselineWPM == nil)
        #expect(!model.hasCalibratedPace)
        #expect(model.effectiveBaselineWPM == 150)

        let body150Words = Array(repeating: "creator", count: 150).joined(separator: " ")
        let defaultYouTube = model.createNewScript(
            title: "Explainer",
            text: body150Words,
            presetID: .youtubeStudio
        )
        let customScript = model.createNewScript(
            title: "Custom Ad",
            text: "Fast sponsor spot",
            presetID: .shortsReels,
            targetWPM: 210
        )
        let defaultShorts = model.createNewScript(
            title: "Daily Short",
            text: body150Words,
            presetID: .shortsReels
        )
        model.selectScript(defaultYouTube)
        #expect(model.scriptMetrics.estimatedSeconds == 60)

        // Save 180 WPM calibration
        model.applyCalibratedBaselineWPM(180)
        #expect(model.calibratedBaselineWPM == 180)
        #expect(model.hasCalibratedPace)
        #expect(model.activeTargetWPM == 180)
        #expect(model.scriptMetrics.estimatedSeconds == 50) // 150 words @ 180 WPM = 50s

        #expect(model.scripts.first { $0.id == defaultShorts.id }?.targetWPM == 195) // 180 + 15
        #expect(model.scripts.first { $0.id == customScript.id }?.targetWPM == 210) // preserved

        // Reload from disk & UserDefaults
        let reloaded = AppModel(defaults: defaults, filePersistence: filePersistence)
        #expect(reloaded.calibratedBaselineWPM == 180)
        #expect(reloaded.activeTargetWPM == 180)

        // Template & new script creation respect calibrated baseline + preset offsets & 90...240 clamp
        let keynoteTemplate = reloaded.createScriptFromTemplate(CreatorPreset.preset(for: .keynoteLive))
        #expect(keynoteTemplate.targetWPM == 165) // 180 - 15
        let clampedNew = reloaded.createNewScript(title: "Too Fast", text: "Hi", targetWPM: 260)
        #expect(clampedNew.targetWPM == ScriptMetrics.maxWPM)

        // RambleTargetFormat honors calibrated baseline + preset offsets
        let rambleShorts = RambleTargetFormat(presetID: .shortsReels, baselineWPM: reloaded.calibratedBaselineWPM)
        #expect(rambleShorts.targetWPM == 195)

        // preserveScriptTargetWPM: true stays intact under calibration
        reloaded.setActiveTargetWPM(192)
        reloaded.apply(preset: CreatorPreset.preset(for: .podcastInterview), preserveScriptTargetWPM: true)
        #expect(reloaded.activeTargetWPM == 192)

        // Reset calibration to nil -> restores 150 default & reverts default-target scripts across reload
        reloaded.selectScript(defaultYouTube)
        reloaded.applyCalibratedBaselineWPM(nil)
        let afterReset = AppModel(defaults: defaults, filePersistence: filePersistence)
        #expect(afterReset.calibratedBaselineWPM == nil)
        #expect(!afterReset.hasCalibratedPace)
        #expect(afterReset.scripts.first { $0.id == defaultYouTube.id }?.targetWPM == 150)
        #expect(afterReset.scripts.first { $0.id == defaultShorts.id }?.targetWPM == 165)
        #expect(afterReset.scripts.first { $0.id == customScript.id }?.targetWPM == 210)
    }

    @MainActor
    @Test
    func appModelRejectsCorruptStoredCalibrationValues() throws {
        let suiteName = "PaceCalibrationiOSTests.Corrupt.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        for corrupt: Any in [
            0, -20, 45, 500, "180", true, false, 155.5,
            Double.nan, Double.infinity, -Double.infinity, Double.greatestFiniteMagnitude
        ] {
            defaults.set(corrupt, forKey: "ios.calibratedBaselineWPM")
            let model = AppModel(defaults: defaults)
            #expect(model.calibratedBaselineWPM == nil)
            #expect(model.effectiveBaselineWPM == 150)
        }
    }

    @MainActor
    @Test
    func promptSessionControllerAppliesCalibratedPacingCoachTargetAcrossPagesAndTalkingPoints() throws {
        let suiteName = "PaceCalibrationiOSTests.Controller.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        _ = model.createNewScript(
            title: "Multi-Page Shoot",
            pages: [
                "First page opening hook for our creator studio guide today.",
                "Second page main walkthrough explaining the pacing calibration workflow clearly."
            ],
            presetID: .shortsReels
        )
        model.applyCalibratedBaselineWPM(180)
        #expect(model.activeTargetWPM == 195) // 180 + 15 Shorts offset

        let config = model.configuration()
        #expect(config.targetWPM == 195)
        let controller = PromptSessionController(configuration: config)
        defer { controller.shutdown() }

        #expect(controller.takeSummary.targetWPM == 195)
        controller.goToPage(1)
        #expect(controller.currentPageIndex == 1)
        #expect(controller.takeSummary.targetWPM == 195)

        // Talking Points mode also honors calibrated targetWPM
        model.displayMode = .talkingPoints
        let tpConfig = model.configuration()
        #expect(tpConfig.targetWPM == 195)
        let tpController = PromptSessionController(configuration: tpConfig)
        defer { tpController.shutdown() }
        #expect(tpController.takeSummary.targetWPM == 195)
    }

    @MainActor
    @Test
    func appModelUpdatesClassicScrollSpeedAndSyncsCalibratedBaselineAcrossDevices() async throws {
        let suiteA = "PaceCalibrationiOSTests.SyncA.\(UUID().uuidString)"
        let suiteB = "PaceCalibrationiOSTests.SyncB.\(UUID().uuidString)"
        let defaultsA = try #require(UserDefaults(suiteName: suiteA))
        let defaultsB = try #require(UserDefaults(suiteName: suiteB))
        defer {
            defaultsA.removePersistentDomain(forName: suiteA)
            defaultsB.removePersistentDomain(forName: suiteB)
        }

        let sharedPaceTransport = InMemoryPaceCalibrationSyncTransport()
        let scriptTransport = InMemoryScriptSyncTransport()

        let deviceA = AppModel(
            defaults: defaultsA,
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator(transport: sharedPaceTransport)
        )
        let deviceB = AppModel(
            defaults: defaultsB,
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            paceCalibrationSyncCoordinator: PaceCalibrationSyncCoordinator(transport: sharedPaceTransport)
        )

        // Uncalibrated Device B calling applyCalibratedBaselineWPM(nil) must NOT mint a tombstone
        deviceB.applyCalibratedBaselineWPM(nil)
        #expect(deviceB.paceCalibrationPreference == nil)

        // Device A calibrates to 210 WPM -> updates Classic scrollSpeed & pushes once to CloudKit
        deviceA.apply(preset: CreatorPreset.preset(for: .youtubeStudio))
        #expect(deviceA.scrollSpeed == 2.5)
        deviceA.applyCalibratedBaselineWPM(210)
        #expect(deviceA.scrollSpeed == 3.5)
        await deviceA.syncWithCloud()
        #expect(sharedPaceTransport.pushCount == 1)

        // Repeated sync on Device A is idempotent (no fractional-second re-push storm)
        await deviceA.syncWithCloud()
        #expect(sharedPaceTransport.pushCount == 1)

        // Device B syncs from CloudKit -> pulls 210 WPM baseline, scrollSpeed, and default script target
        deviceB.apply(preset: CreatorPreset.preset(for: .youtubeStudio))
        await deviceB.syncWithCloud()
        #expect(deviceB.calibratedBaselineWPM == 210)
        #expect(deviceB.scrollSpeed == 3.5)
        #expect(deviceB.activeTargetWPM == 210)
        #expect(sharedPaceTransport.pushCount == 1)

        // Manually customized active script on Device B (distinct UUID from Welcome) must NOT
        // be clobbered by a silent remote pace pull or Device A's Welcome reset.
        _ = deviceB.createScriptFromTemplate(CreatorPreset.preset(for: .youtubeStudio))
        deviceB.setActiveTargetWPM(195)
        #expect(deviceB.activeTargetWPM == 195)

        // Manual scrollSpeed override on Device B is preserved when Device A resets to default
        deviceB.scrollSpeed = 6.0
        deviceA.applyCalibratedBaselineWPM(nil)
        await deviceA.syncWithCloud()
        #expect(sharedPaceTransport.pushCount == 2)

        let pullResult = await deviceB.handleRemoteCloudKitNotification()
        #expect(pullResult == .newData)
        #expect(deviceB.calibratedBaselineWPM == nil)
        #expect(deviceB.scrollSpeed == 6.0)
        #expect(deviceB.activeTargetWPM == 195)
        #expect(sharedPaceTransport.pushCount == 2)
    }

    @MainActor
    @Test
    func localizedCalibrationPassagesResolveNativelyAndFallbackCleanlyForCJK() {
        for lang in PaceCalibrationPolicy.supportedPassageLanguageCodes {
            let selection = PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "\(lang)-XX")
            #expect(selection.languageCode == lang)
            #expect(!selection.usedEnglishFallback)
            #expect(PromptScript(selection.passage).words.count == 80)
        }

        // Bare codes and ICU keywords map to canonical regional locales
        #expect(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "es").recognitionLocaleIdentifier == "es-ES")
        #expect(PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "de@calendar=gregorian").recognitionLocaleIdentifier == "de-DE")
        #expect(!PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "de@calendar=gregorian").usedEnglishFallback)

        let japanese = PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: "ja-JP")
        #expect(japanese.languageCode == "en")
        #expect(japanese.recognitionLocaleIdentifier == "en-US")
        #expect(japanese.usedEnglishFallback)
    }
}

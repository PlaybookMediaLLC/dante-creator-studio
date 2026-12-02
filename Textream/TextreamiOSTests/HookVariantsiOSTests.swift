//
//  HookVariantsiOSTests.swift
//  TextreamiOSTests
//
//  Deterministic Swift Testing suite for Issue #32 on iOS / iPadOS:
//  - AppModel hook CRUD, active-hook-only metrics, canStart on hook-only scripts (including
//    Talking Points gating), duplicateScript hook preservation, CAS updateHookVariant, and
//    Multi-Take suppression during Film All Hooks.
//  - PromptSessionController stage progression (Hook A -> 2s reset cue -> Hook B -> 0s Main Body),
//    deferred marker placement after 2s reset cue, early skip, cancel/interruption recovery
//    without timeline desync, inline hook editing isolation, restart to stage 0, and NLE exports.
//

import Foundation
import Testing
@testable import TextreamiOS

@MainActor
private final class HookVariantsMockCaptureController: PromptCaptureControlling {
    var recordingState: CaptureRecordingState = .idle
    var isCameraAvailable = true
    var isAudioAvailable = true
    var isPhotosAccessReady = true
    var isSwitchingCamera = false
    var canRetrySave = false
    var isInterrupted = false
    var elapsedRecordingTime: TimeInterval = 0
    var errorMessage: String?
    var onInterrupted: (() -> Void)?
    var stagedTakeHandler: (@MainActor (URL, TimeInterval) -> Void)?
    var stagedTakeFailureHandler: (@MainActor (URL, String?) -> Void)?
    private(set) var isPausedForReview = false

    var startRecordingShouldSucceed = true
    private(set) var startRecordingCallCount = 0
    private(set) var startStagedTakeCallCount = 0
    private(set) var stopRecordingCallCount = 0

    var isRecording: Bool {
        recordingState == .starting || recordingState == .recording || recordingState == .stopping
    }

    var isActivelyRecording: Bool {
        recordingState == .recording || recordingState == .stopping
    }

    var isSaving: Bool { recordingState == .saving }

    func connectSpeechFollower(_ follower: SpeechFollower) {}

    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraRequired: Bool
    ) async -> Bool {
        true
    }

    func preparePhotosAccessForRecording() async -> Bool {
        isPhotosAccessReady
    }

    func startRecording() async -> Bool {
        startRecordingCallCount += 1
        guard startRecordingShouldSucceed else { return false }
        recordingState = .recording
        return true
    }

    func startStagedTakeRecording(to destinationURL: URL) async -> Bool {
        startStagedTakeCallCount += 1
        guard startRecordingShouldSucceed else { return false }
        recordingState = .recording
        return true
    }

    func stopRecording() {
        stopRecordingCallCount += 1
        recordingState = .idle
    }

    func retrySaving() async {}
    func discardPendingRecording() {}
    func switchCamera() {}

    func pauseSessionForReview() {
        isPausedForReview = true
    }

    func resumeSessionAfterReview() {
        isPausedForReview = false
    }

    func stopSession() {
        recordingState = .idle
        isPausedForReview = false
    }
}

@Suite("A/B Hook Variants iOS")
struct HookVariantsiOSTests {

    private func makeConfiguration(
        sessionMode: SessionMode = .read,
        hookVariants: [String],
        activeHookVariantIndex: Int = 0,
        filmAllHookVariants: Bool = true,
        pages: [String] = ["Main body sentence one. Main body sentence two."],
        scrollSpeed: Double = 8.0
    ) -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: pages.first ?? "",
            sessionMode: sessionMode,
            cameraEnabled: sessionMode == .record,
            followMode: .classic,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: scrollSpeed,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .white,
            cueBrightness: .dim,
            overlayOpacity: 0.5,
            speechLocaleIdentifier: "en-US",
            pages: pages,
            preRollDuration: .off,
            preRollAudioCueEnabled: false,
            hookVariants: hookVariants,
            activeHookVariantIndex: activeHookVariantIndex,
            filmAllHookVariants: filmAllHookVariants
        )
    }

    @MainActor
    @Test
    func appModelHookCRUDMetricsCanStartDuplicateAndMultiTakeSuppression() throws {
        let suiteName = "HookVariantsiOSTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        model.sessionMode = .record
        model.multiTakeEnabled = false

        // Clear body text to prove hook-only script is startable in Teleprompter mode,
        // but NOT in Talking Points mode (where hooks are disabled)
        model.updatePages([""])
        #expect(!model.canStart)

        #expect(model.addHookVariant(initialText: "One two three four five six."))
        #expect(model.activeHookVariants.count == 1)
        #expect(model.canStart)
        #expect(!model.canFilmAllHookVariants)

        model.displayMode = .talkingPoints
        #expect(!model.canStart)
        model.displayMode = .teleprompter
        #expect(model.canStart)

        #expect(model.addHookVariant(initialText: "Alpha beta gamma delta epsilon zeta eta theta."))
        #expect(model.activeHookVariants.count == 2)
        #expect(model.canFilmAllHookVariants)

        // Metrics reflect only the active hook (8 words) + body (0 words) = 8 words, not 6 + 8 = 14
        #expect(model.scriptMetrics.spokenWordCount == 8)

        #expect(model.selectHookVariant(at: 0))
        #expect(model.scriptMetrics.spokenWordCount == 6)

        // Enabling Film All Hook Variants suppresses multiTakeEnabled in configuration()
        model.multiTakeEnabled = true
        model.filmAllHookVariants = true
        let config = model.configuration()
        #expect(config.filmAllHookVariants == true)
        #expect(config.multiTakeEnabled == false)
        #expect(config.hookVariants.count == 2)
        #expect(config.activeHookVariantIndex == 0)

        // Targeted CAS updateHookVariant updates only variant 0 without clobbering variant 1
        let activeID = try #require(model.activeScript?.id)
        #expect(model.updateHookVariant(scriptID: activeID, at: 0, replacing: "One two three four five six.", with: "Updated Hook A."))
        #expect(model.activeHookVariants == ["Updated Hook A.", "Alpha beta gamma delta epsilon zeta eta theta."])
        // Stale CAS expectedText is rejected safely
        #expect(!model.updateHookVariant(scriptID: activeID, at: 0, replacing: "Stale text", with: "Should fail"))

        // Duplicate preserves hook variants and active index
        let copy = try #require(model.duplicateScript(scriptID: activeID))
        #expect(copy.hookVariants == model.activeHookVariants)
        #expect(copy.activeHookVariantIndex == 0)
        // Switching to the duplicated script resets session-scoped filmAllHookVariants
        #expect(model.filmAllHookVariants == false)
    }

    @MainActor
    @Test
    func controllerRollsAllHooksWith2sResetCue0sMainBodyAndExportsNLEMarkers() async throws {
        let capture = HookVariantsMockCaptureController()
        let coordinator = PreRollCountdownCoordinator(sleep: { _ in
            try await Task.sleep(for: .milliseconds(20))
        })
        var fakeTime: TimeInterval = 100.0
        let config = makeConfiguration(
            sessionMode: .record,
            hookVariants: ["Hook A alpha beta.", "Hook B gamma delta."],
            activeHookVariantIndex: 0,
            filmAllHookVariants: true,
            pages: ["Main body epsilon zeta."],
            scrollSpeed: 8.0
        )

        let controller = PromptSessionController(
            configuration: config,
            captureBridge: capture,
            preRollCoordinator: coordinator,
            clock: { fakeTime }
        )

        await controller.prepare()
        #expect(controller.hookStageBadge == "HOOK 1 OF 2")
        #expect(controller.prompt.text == "Hook A alpha beta.")

        // Start recording -> Hook A rolls at t = 100.0
        await controller.toggleRecording()
        #expect(capture.isRecording)
        #expect(controller.isPromptRunning)

        // Drive classic timer through Hook A (4 words at 8 w/s = 0.5s; step in 0.2s increments)
        for _ in 0..<4 {
            fakeTime += 0.2
            controller.tick()
            if controller.isHookResetCueActive { break }
        }

        // Entering 2s reset cue between Hook A and Hook B while recording stays live
        #expect(controller.isHookResetCueActive)
        #expect(controller.isPreRollActive)
        #expect(capture.isRecording)
        #expect(controller.hookStageBadge == "HOOK 2 OF 2")
        #expect(controller.prompt.text == "Hook B gamma delta.")

        // Advance clock by 2.0s and skip reset cue -> Hook B marker lands on live start
        fakeTime += 2.0
        controller.skipPreRoll()
        #expect(!controller.isHookResetCueActive)
        #expect(controller.isPromptRunning)

        // Drive classic timer through Hook B -> seamless 0s transition directly into Main Body
        for _ in 0..<4 {
            fakeTime += 0.2
            controller.tick()
            if controller.hookStageBadge == "MAIN BODY" { break }
        }

        #expect(!controller.isHookResetCueActive)
        #expect(controller.hookStageBadge == "MAIN BODY")
        #expect(controller.prompt.text == "Main body epsilon zeta.")
        #expect(controller.isPromptRunning)

        // Finish Main Body
        for _ in 0..<4 {
            fakeTime += 0.2
            controller.tick()
        }
        #expect(controller.isFinished)

        // Stop recording and inspect exported NLE markers
        await controller.toggleRecording()
        #expect(!capture.isRecording)

        let record = controller.makeTakeRecord()
        let hookMarkers = record.markers.filter { $0.kind == .hookVariant }
        let bodyMarkers = record.markers.filter { $0.kind == .mainBodyStart }
        #expect(hookMarkers.map(\.label) == ["Hook A", "Hook B"])
        #expect(bodyMarkers.map(\.label) == ["Main Body"])
        #expect(hookMarkers[1].timestampSeconds >= 2.0)

        let fcpxml = NLEMarkerExporter.exportFCPXML(from: record, timebase: .fps30)
        #expect(fcpxml.contains("value=\"Hook A\""))
        #expect(fcpxml.contains("value=\"Hook B\""))
        #expect(fcpxml.contains("value=\"Main Body\""))

        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, timebase: .fps30)
        #expect(edl.contains("|M:Hook A"))
        #expect(edl.contains("|M:Hook B"))
        #expect(edl.contains("|M:Main Body"))

        let csv = NLEMarkerExporter.exportPremiereCSV(from: record, timebase: .fps30)
        #expect(csv.contains("Hook A"))
        #expect(csv.contains("Hook B"))
        #expect(csv.contains("Main Body"))

        controller.shutdown()
    }

    @MainActor
    @Test
    func controllerCancelsResetCueSafelySyncsTimelineOnResumeAndIsolatesInlineHookEdits() async throws {
        let capture = HookVariantsMockCaptureController()
        let coordinator = PreRollCountdownCoordinator(sleep: { _ in
            try await Task.sleep(for: .seconds(5))
        })
        var fakeTime: TimeInterval = 50.0
        var persistedHooks: [String]?
        var targetedUpdate: (Int, String, String)?
        var pagesUpdatedCount = 0

        let config = makeConfiguration(
            sessionMode: .read,
            hookVariants: ["Original hook line.", "Second hook line."],
            activeHookVariantIndex: 0,
            filmAllHookVariants: true,
            pages: ["Untouched body page."],
            scrollSpeed: 8.0
        )

        let controller = PromptSessionController(
            configuration: config,
            captureBridge: capture,
            preRollCoordinator: coordinator,
            clock: { fakeTime }
        )
        controller.onHookVariantsDidUpdate = { hooks, _ in
            persistedHooks = hooks
        }
        controller.onHookVariantDidUpdate = { _, index, original, updated in
            targetedUpdate = (index, original, updated)
        }
        controller.onPagesDidUpdate = { _, _ in
            pagesUpdatedCount += 1
        }

        await controller.prepare()

        // Inline edit during Hook A updates only hookVariants[0], never body pages
        let ctx = try #require(controller.beginInlineEdit())
        #expect(ctx.segmentText == "Original hook line.")
        #expect(controller.commitInlineEdit(editedText: "Revised hook line.", resumeAfterSave: true))
        #expect(persistedHooks == ["Revised hook line.", "Second hook line."])
        #expect(targetedUpdate?.0 == 0)
        #expect(targetedUpdate?.1 == "Original hook line.")
        #expect(targetedUpdate?.2 == "Revised hook line.")
        #expect(pagesUpdatedCount == 0)
        #expect(controller.sessionPages == ["Untouched body page."])

        // Advance into 2s reset cue between Hook A and Hook B
        for _ in 0..<4 {
            fakeTime += 0.2
            controller.tick()
            if controller.isHookResetCueActive { break }
        }
        #expect(controller.isHookResetCueActive)

        // Capture interruption cancels the reset cue cleanly without emitting zombie state
        controller.handleCaptureInterrupted()
        #expect(!controller.isHookResetCueActive)
        #expect(!controller.isPreRollActive)
        #expect(!controller.isPromptRunning)

        // Resuming after a cancelled reset cue flushes pendingTimelineStageSync so Hook B marker is still emitted
        fakeTime += 1.0
        controller.toggleReadPause()
        #expect(controller.isPromptRunning)
        fakeTime += 0.2
        controller.tick()
        let resumedRecord = controller.makeTakeRecord()
        #expect(resumedRecord.markers.contains { $0.kind == .hookVariant && $0.label == "Hook B" })

        // Pause and restart rewinds cleanly back to stage 0 (Hook A)
        controller.toggleReadPause()
        controller.restartScriptToTop()
        #expect(controller.currentStageIndex == 0)
        #expect(controller.hookStageBadge == "HOOK 1 OF 2")
        #expect(controller.prompt.text == "Revised hook line.")

        controller.shutdown()
    }
}

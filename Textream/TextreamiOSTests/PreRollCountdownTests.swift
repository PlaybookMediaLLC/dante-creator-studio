//
//  PreRollCountdownTests.swift
//  TextreamiOSTests
//
//  Deterministic Swift Testing suite for Issue #23 on iOS: AppModel persistence,
//  RecordControlPresentation states, PreRollCountdownCoordinator, and Read/Record
//  PromptSessionController pre-roll + multi-take + interruption workflows.
//

import Foundation
import Testing
@testable import TextreamiOS

@MainActor
private final class MockCaptureController: PromptCaptureControlling {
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
    private(set) var switchCameraCallCount = 0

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

    func switchCamera() {
        switchCameraCallCount += 1
    }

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

@Suite("Pre-roll countdown")
struct PreRollCountdownTests {

    private func makeConfiguration(
        sessionMode: SessionMode,
        preRollDuration: PreRollCountdownDuration,
        script: String = "First sentence here. Second sentence follows."
    ) -> PromptSessionConfiguration {
        PromptSessionConfiguration(
            script: script,
            sessionMode: sessionMode,
            cameraEnabled: sessionMode == .record,
            followMode: .classic,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            readingPosition: .nearCamera,
            scrollSpeed: 3.0,
            fontFamily: .sans,
            fontSize: .lg,
            textColor: .white,
            cueColor: .white,
            cueBrightness: .dim,
            overlayOpacity: 0.5,
            speechLocaleIdentifier: "en-US",
            preRollDuration: preRollDuration,
            preRollAudioCueEnabled: true
        )
    }

    @MainActor
    @Test
    func appModelPersistsPreRollSettingsAndPropagatesToConfiguration() throws {
        let suiteName = "PreRollCountdownTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        #expect(model.preRollCountdown == .off)
        #expect(model.preRollAudioCueEnabled == true)

        model.preRollCountdown = .fiveSeconds
        model.preRollAudioCueEnabled = false

        let reloaded = AppModel(defaults: defaults)
        #expect(reloaded.preRollCountdown == .fiveSeconds)
        #expect(reloaded.preRollAudioCueEnabled == false)

        let config = reloaded.configuration()
        #expect(config.preRollDuration == .fiveSeconds)
        #expect(config.preRollAudioCueEnabled == false)
    }

    @MainActor
    @Test
    func recordControlPresentationReflectsCountdownAndLaunchingStates() {
        let countdown = RecordControlPresentation(
            recordingState: .idle,
            canStartRecording: true,
            isCountingDown: true,
            countdownRemaining: 3
        )
        #expect(countdown.isCountingDown)
        #expect(countdown.countdownRemaining == 3)
        #expect(countdown.isEnabled)
        #expect(!countdown.showsStopShape)
        #expect(countdown.accessibilityLabel == "Cancel countdown")
        #expect(countdown.accessibilityValue == "Starting in 3 seconds")

        let launching = RecordControlPresentation(
            recordingState: .idle,
            canStartRecording: true,
            isCountingDown: false,
            countdownRemaining: 0,
            isLaunchingRecording: true
        )
        #expect(launching.showsActivity)
        #expect(!launching.isEnabled)
        #expect(launching.accessibilityLabel == "Preparing recording")
    }

    @MainActor
    @Test
    func readModePreRollCountsDownAndAllowsImmediateSkip() async {
        let mockCapture = MockCaptureController()
        let coordinator = PreRollCountdownCoordinator(sleep: { _ in
            try await Task.sleep(for: .seconds(60))
        })
        let controller = PromptSessionController(
            configuration: makeConfiguration(sessionMode: .read, preRollDuration: .threeSeconds),
            captureBridge: mockCapture,
            preRollCoordinator: coordinator
        )
        defer { controller.shutdown() }

        await controller.prepare()

        #expect(controller.isPreRollActive)
        #expect(controller.preRollRemaining == 3)
        #expect(!controller.isPromptRunning)
        #expect(controller.statusText == "Starting in 3…")

        controller.toggleReadPause()

        #expect(!controller.isPreRollActive)
        #expect(controller.isPromptRunning)
    }

    @MainActor
    @Test
    func recordModePreRollCancelBlocksCaptureAndCompletionStartsRecording() async {
        let mockCapture = MockCaptureController()
        let fastCoordinator = PreRollCountdownCoordinator(sleep: { _ in
            await Task.yield()
        })
        let blockingCoordinator = PreRollCountdownCoordinator(sleep: { _ in
            try await Task.sleep(for: .seconds(60))
        })

        // 1. Tap Record -> enters countdown; tapping Record again cancels cleanly without capture
        let cancelController = PromptSessionController(
            configuration: makeConfiguration(sessionMode: .record, preRollDuration: .threeSeconds),
            captureBridge: mockCapture,
            preRollCoordinator: blockingCoordinator
        )
        defer { cancelController.shutdown() }

        await cancelController.prepare()
        #expect(!cancelController.isPreRollActive)
        #expect(cancelController.canSwitchCamera)

        await cancelController.toggleRecording()
        #expect(cancelController.isPreRollActive)
        #expect(cancelController.preRollRemaining == 3)
        #expect(!cancelController.canSwitchCamera)
        #expect(mockCapture.startRecordingCallCount == 0)

        await cancelController.toggleRecording()
        #expect(!cancelController.isPreRollActive)
        #expect(cancelController.canSwitchCamera)
        #expect(mockCapture.startRecordingCallCount == 0)

        // 2. Full countdown completion starts recording and prompt playback
        let mockCapture2 = MockCaptureController()
        let runController = PromptSessionController(
            configuration: makeConfiguration(sessionMode: .record, preRollDuration: .threeSeconds),
            captureBridge: mockCapture2,
            preRollCoordinator: fastCoordinator
        )
        defer { runController.shutdown() }

        await runController.prepare()
        await runController.toggleRecording()

        // Allow fast coordinator & launchRecordingTask to settle deterministically
        for _ in 0..<40 where mockCapture2.startRecordingCallCount == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }

        #expect(!runController.isPreRollActive)
        #expect(mockCapture2.startRecordingCallCount == 1)
        #expect(runController.isPromptRunning)

        // Stop recording cleanly
        await runController.toggleRecording()
        #expect(mockCapture2.stopRecordingCallCount == 1)
        #expect(!runController.isPromptRunning)
    }

    @MainActor
    @Test
    func recordModeAutoRewindsCompletedScriptBeforePreRollAndCancelsOnInterruption() async {
        let mockCapture = MockCaptureController()
        let blockingCoordinator = PreRollCountdownCoordinator(sleep: { _ in
            try await Task.sleep(for: .seconds(60))
        })
        let controller = PromptSessionController(
            configuration: makeConfiguration(sessionMode: .record, preRollDuration: .threeSeconds),
            captureBridge: mockCapture,
            preRollCoordinator: blockingCoordinator
        )
        defer { controller.shutdown() }

        await controller.prepare()
        controller.jump(to: controller.prompt.characterCount)
        #expect(controller.isFinished)

        // Starting another take when script is complete auto-rewinds to top BEFORE pre-roll
        await controller.toggleRecording()
        #expect(controller.effectiveCharacterCount == 0)
        #expect(!controller.isFinished)
        #expect(controller.isPreRollActive)

        // Interruption cancels pre-roll and never starts recording
        mockCapture.isInterrupted = true
        mockCapture.onInterrupted?()
        #expect(!controller.isPreRollActive)
        #expect(mockCapture.startRecordingCallCount == 0)

        // Manual restart-to-top resets position cleanly
        mockCapture.isInterrupted = false
        controller.jump(to: 10)
        #expect(controller.effectiveCharacterCount > 0)
        controller.restartScriptToTop()
        #expect(controller.effectiveCharacterCount == 0)
    }
}

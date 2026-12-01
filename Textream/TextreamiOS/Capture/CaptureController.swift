@preconcurrency import AVFoundation
import CoreGraphics
import CoreMedia
import CoreVideo
import DanteSynthesisKit
import Foundation
import Observation
import os
import Photos
import UIKit

private final class SavedAssetIdentifier: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var storedValue: String?

    nonisolated var value: String? {
        get { lock.withLock { storedValue } }
        set { lock.withLock { storedValue = newValue } }
    }
}

nonisolated final class AudioLevelCoalescer: @unchecked Sendable {
    private let lock = NSLock()
    nonisolated(unsafe) private var maximumLevel: CGFloat = 0
    nonisolated(unsafe) private var lastPublicationTime = -TimeInterval.infinity

    func levelToPublish(_ level: CGFloat, at timestamp: TimeInterval) -> CGFloat? {
        lock.withLock {
            maximumLevel = max(maximumLevel, level)
            guard timestamp - lastPublicationTime >= 1.0 / 15.0 else { return nil }
            lastPublicationTime = timestamp
            defer { maximumLevel = 0 }
            return maximumLevel
        }
    }

    nonisolated func reset() {
        lock.withLock {
            maximumLevel = 0
            lastPublicationTime = -TimeInterval.infinity
        }
    }
}

nonisolated private struct SampleQueueAudioFlags: Sendable {
    var analysisEnabled = false
    var meteringEnabled = false
}

nonisolated private final class FocusSettlementWorkBox: @unchecked Sendable {
    private let lock = NSLock()
    private var workItem: DispatchWorkItem?

    func replace(with newItem: DispatchWorkItem?) {
        let previous: DispatchWorkItem? = lock.withLock {
            let old = workItem
            workItem = newItem
            return old
        }
        previous?.cancel()
    }

    func cancel() {
        replace(with: nil)
    }
}

nonisolated private struct CameraHardwareSnapshot: Sendable {
    let supportedResolutions: [CaptureResolution]
    let supportedFrameRates: [CaptureFrameRate]
    let activeResolution: CaptureResolution
    let activeFrameRate: CaptureFrameRate
    let availableZoomPresets: [CameraZoomPreset]
    let activeZoomPreset: CameraZoomPreset
    let exposureBiasRange: ClosedRange<Float>
}

nonisolated private struct AudioRouteSnapshot: Sendable {
    let availableInputs: [AudioInputDevice]
    let activeInput: AudioInputDevice?
}

nonisolated private struct SessionSetupSnapshot: @unchecked Sendable {
    let device: AVCaptureDevice?
    let audioConfigured: Bool
    let cameraSnapshot: CameraHardwareSnapshot?
    let audioRouteSnapshot: AudioRouteSnapshot?
}

enum CaptureRecordingState: Equatable {
    case idle
    case starting
    case recording
    case stopping
    case saving

    /// A recording owns an additional idle-timer lease while media capture is
    /// actively starting or running. It shares the process-wide coordinator
    /// with the fullscreen prompter, so overlapping owners restore safely.
    var preventsIdleSleep: Bool {
        self == .starting || self == .recording
    }
}

enum CaptureIssue: LocalizedError {
    case cameraPermissionDenied
    case microphonePermissionDenied
    case cameraUnavailable
    case microphoneUnavailable
    case configurationFailed(String)
    case recordingUnavailable
    case photosPermissionDenied
    case saveFailed(String)

    var errorDescription: String? {
        switch self {
        case .cameraPermissionDenied:
            "Camera access is turned off for Dante for Creators."
        case .microphonePermissionDenied:
            "Microphone access is turned off for Dante for Creators."
        case .cameraUnavailable:
            "A camera is not available on this device."
        case .microphoneUnavailable:
            "A microphone is not available on this device."
        case .configurationFailed(let detail):
            "Camera setup failed: \(detail)"
        case .recordingUnavailable:
            "Video recording is not available."
        case .photosPermissionDenied:
            "Photos access is required to save this video."
        case .saveFailed(let detail):
            "The video could not be saved: \(detail)"
        }
    }
}

@Observable
@MainActor
final class CaptureController: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate,
    AVCaptureFileOutputRecordingDelegate, @unchecked Sendable
{
    private(set) var isSessionRunning = false
    private(set) var isCameraAvailable = false
    private(set) var isAudioAvailable = false
    private(set) var recordingState: CaptureRecordingState = .idle {
        didSet {
            idleTimerCoordinator.update(
                isActive: recordingState.preventsIdleSleep,
                owner: recordingIdleTimerOwner
            )
            // Keep AVAudioSession immutable and .recording lease held through .stopping until file finalize completes
            let activeCapture = isRecording
            AudioRoutingCoordinator.shared.setCaptureRecordingActive(activeCapture)
            if activeCapture {
                let needsLease = recordingLeaseLock.withLock { $0 == nil }
                if needsLease,
                   let acquired = SpeechResourceArbiter.shared.acquireLease(
                       priority: .recording,
                       label: "ios-camera-recording"
                   ) {
                    recordingLeaseLock.withLock { $0 = acquired }
                }
            } else if let lease = recordingLeaseLock.withLock({ lease -> SpeechResourceLease? in
                defer { lease = nil }
                return lease
            }) {
                SpeechResourceArbiter.shared.releaseLease(lease)
            }
            let isTransitioningOrRecording = recordingState == .starting
                || recordingState == .recording
                || recordingState == .stopping
            recordingActiveLock.withLock { $0 = isTransitioningOrRecording }
        }
    }
    private(set) var cameraPosition: AVCaptureDevice.Position = .front
    private(set) var activeVideoDevice: AVCaptureDevice?
    private(set) var elapsedRecordingTime: TimeInterval = 0
    private(set) var lastSavedMessage: String?
    private(set) var errorMessage: String?
    private(set) var isInterrupted = false
    private(set) var failedRecordingURL: URL?
    private(set) var isPhotosAccessReady = false
    private(set) var lastSavedRecording: SavedRecording?
    private(set) var isSwitchingCamera = false
    private(set) var isAudioAnalysisEnabled = false

    // MARK: - Pro Camera & Audio Rig State

    private(set) var supportedResolutions: [CaptureResolution] = [.hd1080]
    private(set) var supportedFrameRates: [CaptureFrameRate] = [.fps30]
    private(set) var activeResolution: CaptureResolution = .hd1080
    private(set) var activeFrameRate: CaptureFrameRate = .fps30
    private(set) var availableZoomPresets: [CameraZoomPreset] = [.wide]
    private(set) var activeZoomPreset: CameraZoomPreset = .wide
    private(set) var focusExposureState = FocusExposureState()
    private(set) var exposureBiasRange: ClosedRange<Float> = FocusExposureStateMachine.defaultExposureBiasRange
    private(set) var availableAudioInputs: [AudioInputDevice] = []
    private(set) var activeAudioInput: AudioInputDevice?
    private(set) var audioRouteToastMessage: String?
    private(set) var sessionNoticeMessage: String?
    private(set) var isAudioMeteringEnabled = false
    private(set) var isConfiguringFormat = false

    /// Isolated leaf store for 15 Hz audio peak metering. Held as `@ObservationIgnored`
    /// so meter ticks invalidate only tiny HUD/panel meter views and never trigger
    /// `PromptSessionView` body re-evaluation.
    @ObservationIgnored let audioMeterStore = AudioMeterStore()
    @ObservationIgnored let savedRecordingsStore = SavedRecordingsStore()
    @ObservationIgnored var onInterrupted: (() -> Void)?

    var isRecording: Bool {
        switch recordingState {
        case .starting, .recording, .stopping: true
        case .idle, .saving: false
        }
    }

    var isActivelyRecording: Bool {
        recordingState == .recording || recordingState == .stopping
    }

    private enum CaptureOutputDestination: Equatable {
        case photoLibrary
        case stagedFile
    }

    private struct ActiveRecordingAttempt {
        let url: URL
        let destination: CaptureOutputDestination
    }

    private(set) var isPausedForReview = false
    @ObservationIgnored var stagedTakeHandler: (@MainActor (URL, TimeInterval) -> Void)?
    @ObservationIgnored var stagedTakeFailureHandler: (@MainActor (URL, String?) -> Void)?

    var isSaving: Bool { recordingState == .saving }
    var canRetrySave: Bool { failedRecordingURL != nil && recordingState == .idle }

    @ObservationIgnored nonisolated let session = AVCaptureSession()
    @ObservationIgnored nonisolated private let sessionQueue = DispatchQueue(
        label: "com.playbookinteractivemediallc.app.ios.capture.session",
        qos: .userInitiated
    )
    @ObservationIgnored nonisolated private let sampleQueue = DispatchQueue(
        label: "com.playbookinteractivemediallc.app.ios.capture.samples",
        qos: .userInitiated
    )
    @ObservationIgnored nonisolated(unsafe) private let movieOutput = AVCaptureMovieFileOutput()
    @ObservationIgnored nonisolated(unsafe) private let audioDataOutput = AVCaptureAudioDataOutput()
    @ObservationIgnored nonisolated(unsafe) private var videoInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var audioInput: AVCaptureDeviceInput?
    @ObservationIgnored nonisolated(unsafe) private var captureRotationAngle: CGFloat = 90
    @ObservationIgnored nonisolated(unsafe) private weak var speechFollower: SpeechFollower?
    @ObservationIgnored nonisolated private let audioLevelCoalescer = AudioLevelCoalescer()
    @ObservationIgnored nonisolated private let audioMeterCoalescer = AudioMeterCoalescer()
    @ObservationIgnored nonisolated private let sampleQueueFlags = OSAllocatedUnfairLock(
        initialState: SampleQueueAudioFlags()
    )
    @ObservationIgnored nonisolated private let recordingActiveLock = OSAllocatedUnfairLock(
        initialState: false
    )
    @ObservationIgnored nonisolated private let focusSettlementBox = FocusSettlementWorkBox()

    // Session-queue-only hardware state
    @ObservationIgnored nonisolated(unsafe) private var preferredResolutionOnSessionQueue: CaptureResolution = .hd1080
    @ObservationIgnored nonisolated(unsafe) private var preferredFrameRateOnSessionQueue: CaptureFrameRate = .fps30
    @ObservationIgnored nonisolated(unsafe) private var preferredAudioInputUIDOnSessionQueue: String?
    @ObservationIgnored nonisolated(unsafe) private var activeResolutionOnSessionQueue: CaptureResolution = .hd1080
    @ObservationIgnored nonisolated(unsafe) private var activeFrameRateOnSessionQueue: CaptureFrameRate = .fps30
    @ObservationIgnored nonisolated(unsafe) private var activeZoomPresetOnSessionQueue: CameraZoomPreset = .wide
    @ObservationIgnored nonisolated(unsafe) private var currentZoomMapperOnSessionQueue = CameraZoomMapper(
        hasUltraWideConstituent: false,
        wideSwitchOverFactor: 1.0,
        minZoomFactor: 1.0,
        maxZoomFactor: 1.0
    )
    @ObservationIgnored nonisolated(unsafe) private var isFocusExposureLockedOnSessionQueue = false
    @ObservationIgnored nonisolated(unsafe) private var focusOperationGenerationOnSessionQueue: UInt64 = 0
    @ObservationIgnored nonisolated(unsafe) private var isAudioSessionManagedOnSessionQueue = false
    @ObservationIgnored nonisolated(unsafe) private var lastKnownAvailableInputUIDsOnSessionQueue: Set<String> = []
    @ObservationIgnored nonisolated(unsafe) private var lastActiveAudioInputIDOnSessionQueue: String?

    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var recordingStartedAt: Date?
    @ObservationIgnored private var notificationTokens: [NSObjectProtocol] = []
    @ObservationIgnored private var configurationGeneration: UInt64 = 0
    @ObservationIgnored private var stopRequested = false
    @ObservationIgnored private var activeRecordingAttempt: ActiveRecordingAttempt?
    @ObservationIgnored private var pausedForReviewGeneration: UInt64?
    @ObservationIgnored private var pendingResumeAfterReviewOnActive = false
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    @ObservationIgnored private var audioToastDismissTask: Task<Void, Never>?
    @ObservationIgnored private var sessionNoticeDismissTask: Task<Void, Never>?
    @ObservationIgnored private let idleTimerCoordinator = PromptSessionIdleTimerCoordinator.shared
    @ObservationIgnored private let recordingIdleTimerOwner = UUID()
    @ObservationIgnored nonisolated private let recordingLeaseLock = OSAllocatedUnfairLock<SpeechResourceLease?>(initialState: nil)

    override init() {
        super.init()
        // Never touch AVAudioSession in init() so Simulator parallel unit tests stay isolated.
        failedRecordingURL = Self.recoverablePendingRecordingURL()
        installSessionObservers()
    }

    deinit {
        focusSettlementBox.cancel()
        if let lease = recordingLeaseLock.withLock({ lease -> SpeechResourceLease? in
            defer { lease = nil }
            return lease
        }) {
            SpeechResourceArbiter.shared.releaseLease(lease)
            Task { @MainActor in
                AudioRoutingCoordinator.shared.setCaptureRecordingActive(false)
            }
        }
        for token in notificationTokens { NotificationCenter.default.removeObserver(token) }
    }

    func connectSpeechFollower(_ follower: SpeechFollower) {
        speechFollower = follower
    }

    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        cameraRequired: Bool = false
    ) async -> Bool {
        await prepare(
            cameraEnabled: cameraEnabled,
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled,
            audioMeteringEnabled: false,
            cameraRequired: cameraRequired,
            preferredResolution: .hd1080,
            preferredFrameRate: .fps30,
            preferredAudioInputUID: nil
        )
    }

    @discardableResult
    func prepare(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        audioMeteringEnabled: Bool,
        cameraRequired: Bool,
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate,
        preferredAudioInputUID: String?
    ) async -> Bool {
        configurationGeneration &+= 1
        let generation = configurationGeneration
        isConfiguringFormat = false
        isSwitchingCamera = false
        isPausedForReview = false
        pausedForReviewGeneration = nil
        pendingResumeAfterReviewOnActive = false
        errorMessage = nil
        lastSavedMessage = nil
        sessionNoticeMessage = nil
        focusSettlementBox.cancel()

        var mayUseCamera = cameraEnabled
        var mayUseAudio = audioEnabled
        var mayAnalyzeAudio = Self.shouldInstallAudioAnalysisOutput(
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled
        )
        var mayMeterAudio = audioEnabled && (audioMeteringEnabled || mayAnalyzeAudio)

        if !cameraEnabled, !audioEnabled {
            return await disableCaptureSession(generation: generation)
        }

        if cameraEnabled {
            let cameraExists = Self.cameraDevice(position: cameraPosition) != nil
                || Self.cameraDevice(position: cameraPosition == .front ? .back : .front) != nil
            if cameraExists {
                let granted = await Self.requestCaptureAccess(for: .video)
                guard generation == configurationGeneration, !Task.isCancelled else { return false }
                if !granted {
                    errorMessage = CaptureIssue.cameraPermissionDenied.localizedDescription
                    mayUseCamera = false
                }
            } else {
                errorMessage = CaptureIssue.cameraUnavailable.localizedDescription
                mayUseCamera = false
            }
        }

        if cameraRequired, !mayUseCamera {
            _ = await disableCaptureSession(generation: generation)
            return false
        }

        if audioEnabled {
            guard AVCaptureDevice.default(for: .audio) != nil else {
                errorMessage = CaptureIssue.microphoneUnavailable.localizedDescription
                mayUseAudio = false
                mayAnalyzeAudio = false
                mayMeterAudio = false
                _ = await configureAndStart(
                    cameraEnabled: mayUseCamera,
                    audioEnabled: false,
                    audioAnalysisEnabled: false,
                    audioMeteringEnabled: false,
                    preferredResolution: preferredResolution,
                    preferredFrameRate: preferredFrameRate,
                    preferredAudioInputUID: preferredAudioInputUID,
                    generation: generation
                )
                return false
            }
            let granted = await Self.requestCaptureAccess(for: .audio)
            guard generation == configurationGeneration, !Task.isCancelled else { return false }
            if !granted {
                errorMessage = CaptureIssue.microphonePermissionDenied.localizedDescription
                mayUseAudio = false
                mayAnalyzeAudio = false
                mayMeterAudio = false
            }
        }

        guard generation == configurationGeneration, !Task.isCancelled else { return false }
        let configured = await configureAndStart(
            cameraEnabled: mayUseCamera,
            audioEnabled: mayUseAudio,
            audioAnalysisEnabled: mayAnalyzeAudio,
            audioMeteringEnabled: mayMeterAudio,
            preferredResolution: preferredResolution,
            preferredFrameRate: preferredFrameRate,
            preferredAudioInputUID: preferredAudioInputUID,
            generation: generation
        )
        return configured
            && (!cameraEnabled || isCameraAvailable)
            && (!audioEnabled || isAudioAvailable)
    }

    func stopSession() {
        configurationGeneration &+= 1
        isConfiguringFormat = false
        isSwitchingCamera = false
        isPausedForReview = false
        pausedForReviewGeneration = nil
        pendingResumeAfterReviewOnActive = false
        focusSettlementBox.cancel()
        audioToastDismissTask?.cancel()
        audioToastDismissTask = nil
        sessionNoticeDismissTask?.cancel()
        sessionNoticeDismissTask = nil
        audioMeterCoalescer.reset()
        audioMeterStore.reset()
        sampleQueueFlags.withLock {
            $0.analysisEnabled = false
            $0.meteringEnabled = false
        }
        if isRecording { stopRecording() }
        idleTimerCoordinator.release(owner: recordingIdleTimerOwner)
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.isAudioSessionManagedOnSessionQueue = false
            self.lastKnownAvailableInputUIDsOnSessionQueue = []
            self.lastActiveAudioInputIDOnSessionQueue = nil
            self.focusOperationGenerationOnSessionQueue &+= 1
            self.isFocusExposureLockedOnSessionQueue = false
            if self.session.isRunning { self.session.stopRunning() }
            Task { @MainActor [weak self] in self?.isSessionRunning = false }
        }
    }

    func pauseSessionForReview() {
        guard recordingState == .idle, !isPausedForReview else { return }
        let generation = configurationGeneration
        pausedForReviewGeneration = generation
        pendingResumeAfterReviewOnActive = false
        isPausedForReview = true
        isSessionRunning = false
        speechFollower?.pause()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            if self.session.isRunning {
                self.session.stopRunning()
            }
            let audioSession = AVAudioSession.sharedInstance()
            try? audioSession.setCategory(.playback, mode: .moviePlayback)
            try? audioSession.setActive(true)
        }
    }

    func resumeSessionAfterReview() {
        guard isPausedForReview else { return }
        if UIApplication.shared.applicationState != .active {
            pendingResumeAfterReviewOnActive = true
            return
        }
        performResumeAfterReview()
    }

    func handleSceneDidBecomeActiveIfPendingReviewResume() {
        guard pendingResumeAfterReviewOnActive, isPausedForReview else { return }
        performResumeAfterReview()
    }

    private func performResumeAfterReview() {
        guard isPausedForReview,
              let expectedGeneration = pausedForReviewGeneration,
              configurationGeneration == expectedGeneration else {
            isPausedForReview = false
            pausedForReviewGeneration = nil
            pendingResumeAfterReviewOnActive = false
            return
        }
        isPausedForReview = false
        pausedForReviewGeneration = nil
        pendingResumeAfterReviewOnActive = false

        sessionQueue.async { [weak self] in
            guard let self else { return }
            let audioSession = AVAudioSession.sharedInstance()
            try? audioSession.setActive(false, options: .notifyOthersOnDeactivation)
            if !self.session.isRunning {
                self.session.startRunning()
            }
            let running = self.session.isRunning
            let audioSnapshot = self.isAudioSessionManagedOnSessionQueue
                ? self.refreshAndApplyAudioInputRouteOnSessionQueue(
                    preferredUID: self.preferredAudioInputUIDOnSessionQueue,
                    isSessionSetup: true,
                    isNewDeviceAvailable: false,
                    emitToastIfChanged: false
                )
                : nil
            Task { @MainActor [weak self] in
                guard let self, self.configurationGeneration == expectedGeneration else { return }
                self.isSessionRunning = running
                if let audioSnapshot {
                    self.applyAudioRouteSnapshot(audioSnapshot)
                }
            }
        }
    }

    func preparePhotosAccessForRecording() async -> Bool {
        let ready = await requestPhotosAddPermission()
        guard !Task.isCancelled else { return false }
        isPhotosAccessReady = ready
        if !ready { errorMessage = CaptureIssue.photosPermissionDenied.localizedDescription }
        return ready
    }

    func switchCamera() {
        guard recordingState == .idle,
              isCameraAvailable,
              !isSwitchingCamera,
              !isConfiguringFormat,
              !isPausedForReview else { return }
        isSwitchingCamera = true
        isConfiguringFormat = true
        let generation = configurationGeneration
        let target: AVCaptureDevice.Position = cameraPosition == .front ? .back : .front
        focusSettlementBox.cancel()

        sessionQueue.async { [weak self] in
            guard let self else { return }
            guard !self.movieOutput.isRecording,
                  let device = Self.cameraDevice(position: target),
                  let newInput = try? AVCaptureDeviceInput(device: device) else {
                Task { @MainActor [weak self] in
                    guard let self, self.configurationGeneration == generation else { return }
                    self.isSwitchingCamera = false
                    self.isConfiguringFormat = false
                }
                return
            }

            self.focusOperationGenerationOnSessionQueue &+= 1
            self.isFocusExposureLockedOnSessionQueue = false

            self.session.beginConfiguration()
            let previousInput = self.videoInput
            if let previousInput { self.session.removeInput(previousInput) }
            if self.session.canAddInput(newInput) {
                self.session.addInput(newInput)
                self.videoInput = newInput
                let cameraSnapshot = self.applyVideoFormatOnSessionQueue(
                    device: device,
                    preferredResolution: self.preferredResolutionOnSessionQueue,
                    preferredFrameRate: self.preferredFrameRateOnSessionQueue,
                    preserveZoomPreset: false
                )
                self.applyMovieConnectionSettings(resolution: self.activeResolutionOnSessionQueue)
                self.session.commitConfiguration()
                let audioSnapshot = self.isAudioSessionManagedOnSessionQueue
                    ? self.refreshAndApplyAudioInputRouteOnSessionQueue(
                        preferredUID: self.preferredAudioInputUIDOnSessionQueue,
                        isSessionSetup: false,
                        isNewDeviceAvailable: false,
                        emitToastIfChanged: false
                    )
                    : nil
                Task { @MainActor [weak self] in
                    guard let self, self.configurationGeneration == generation else { return }
                    self.isSwitchingCamera = false
                    self.isConfiguringFormat = false
                    self.cameraPosition = target
                    self.activeVideoDevice = device
                    self.focusExposureState = FocusExposureStateMachine.resetForCameraSwitch(
                        state: self.focusExposureState
                    )
                    self.applyCameraHardwareSnapshot(cameraSnapshot)
                    if let audioSnapshot {
                        self.applyAudioRouteSnapshot(audioSnapshot)
                    }
                    self.evaluateThermalAdvisory()
                }
            } else {
                if let previousInput, self.session.canAddInput(previousInput) {
                    self.session.addInput(previousInput)
                }
                self.applyMovieConnectionSettings(resolution: self.activeResolutionOnSessionQueue)
                self.session.commitConfiguration()
                Task { @MainActor [weak self] in
                    guard let self, self.configurationGeneration == generation else { return }
                    self.isSwitchingCamera = false
                    self.isConfiguringFormat = false
                }
            }
        }
    }

    @discardableResult
    func setResolution(_ resolution: CaptureResolution) -> Bool {
        guard recordingState == .idle, isCameraAvailable, !isSwitchingCamera, !isConfiguringFormat, !isPausedForReview else { return false }
        isConfiguringFormat = true
        let generation = configurationGeneration
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.preferredResolutionOnSessionQueue = resolution
            guard !self.movieOutput.isRecording, let device = self.videoInput?.device else {
                Task { @MainActor [weak self] in
                    guard let self, self.configurationGeneration == generation else { return }
                    self.isConfiguringFormat = false
                }
                return
            }

            self.session.beginConfiguration()
            let cameraSnapshot = self.applyVideoFormatOnSessionQueue(
                device: device,
                preferredResolution: resolution,
                preferredFrameRate: self.preferredFrameRateOnSessionQueue,
                preserveZoomPreset: true
            )
            self.applyMovieConnectionSettings(resolution: self.activeResolutionOnSessionQueue)
            self.session.commitConfiguration()
            let audioSnapshot = self.isAudioSessionManagedOnSessionQueue
                ? self.refreshAndApplyAudioInputRouteOnSessionQueue(
                    preferredUID: self.preferredAudioInputUIDOnSessionQueue,
                    isSessionSetup: false,
                    isNewDeviceAvailable: false,
                    emitToastIfChanged: false
                )
                : nil

            Task { @MainActor [weak self] in
                guard let self, self.configurationGeneration == generation else { return }
                self.isConfiguringFormat = false
                self.applyCameraHardwareSnapshot(cameraSnapshot)
                if let audioSnapshot {
                    self.applyAudioRouteSnapshot(audioSnapshot)
                }
                self.evaluateThermalAdvisory()
            }
        }
        return true
    }

    @discardableResult
    func setFrameRate(_ frameRate: CaptureFrameRate) -> Bool {
        guard recordingState == .idle, isCameraAvailable, !isSwitchingCamera, !isConfiguringFormat, !isPausedForReview else { return false }
        isConfiguringFormat = true
        let generation = configurationGeneration
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.preferredFrameRateOnSessionQueue = frameRate
            guard !self.movieOutput.isRecording, let device = self.videoInput?.device else {
                Task { @MainActor [weak self] in
                    guard let self, self.configurationGeneration == generation else { return }
                    self.isConfiguringFormat = false
                }
                return
            }

            self.session.beginConfiguration()
            let cameraSnapshot = self.applyVideoFormatOnSessionQueue(
                device: device,
                preferredResolution: self.preferredResolutionOnSessionQueue,
                preferredFrameRate: frameRate,
                preserveZoomPreset: true
            )
            self.applyMovieConnectionSettings(resolution: self.activeResolutionOnSessionQueue)
            self.session.commitConfiguration()
            let audioSnapshot = self.isAudioSessionManagedOnSessionQueue
                ? self.refreshAndApplyAudioInputRouteOnSessionQueue(
                    preferredUID: self.preferredAudioInputUIDOnSessionQueue,
                    isSessionSetup: false,
                    isNewDeviceAvailable: false,
                    emitToastIfChanged: false
                )
                : nil

            Task { @MainActor [weak self] in
                guard let self, self.configurationGeneration == generation else { return }
                self.isConfiguringFormat = false
                self.applyCameraHardwareSnapshot(cameraSnapshot)
                if let audioSnapshot {
                    self.applyAudioRouteSnapshot(audioSnapshot)
                }
                self.evaluateThermalAdvisory()
            }
        }
        return true
    }

    func selectZoomPreset(_ preset: CameraZoomPreset) {
        guard isCameraAvailable, !isSwitchingCamera, !isConfiguringFormat else { return }
        let generation = configurationGeneration
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            guard !device.isCenterStageActive else { return }
            guard let targetFactor = self.currentZoomMapperOnSessionQueue.hardwareZoomFactor(for: preset) else {
                return
            }
            let maxFactor = min(
                device.maxAvailableVideoZoomFactor,
                device.activeFormat.videoMaxZoomFactor
            )
            let minFactor = max(1.0, device.minAvailableVideoZoomFactor)
            let clamped = min(max(minFactor, maxFactor), max(minFactor, targetFactor))
            do {
                try device.lockForConfiguration()
                if device.isRampingVideoZoom {
                    device.cancelVideoZoomRamp()
                }
                device.ramp(toVideoZoomFactor: clamped, withRate: 8.0)
                device.unlockForConfiguration()
                self.activeZoomPresetOnSessionQueue = preset
                Task { @MainActor [weak self] in
                    guard let self, self.configurationGeneration == generation else { return }
                    self.activeZoomPreset = preset
                }
            } catch {
                // Keep previous zoom state if hardware lock failed.
            }
        }
    }

    // MARK: - Tap-to-Focus, AE/AF Lock & Exposure Bias

    func focusAndExpose(atDevicePoint point: CGPoint, lock: Bool) {
        guard isCameraAvailable, !isSwitchingCamera, !isConfiguringFormat else { return }
        let clampedPoint = FocusExposureStateMachine.clampedDevicePoint(point)
        focusExposureState = lock
            ? FocusExposureStateMachine.lockFocusAndExposure(
                state: focusExposureState,
                devicePoint: clampedPoint
            )
            : FocusExposureStateMachine.tapToFocus(
                state: focusExposureState,
                devicePoint: clampedPoint
            )

        focusSettlementBox.cancel()
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            self.focusOperationGenerationOnSessionQueue &+= 1
            let opGeneration = self.focusOperationGenerationOnSessionQueue
            self.isFocusExposureLockedOnSessionQueue = lock

            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = clampedPoint
                }
                if device.isFocusModeSupported(.autoFocus) {
                    device.focusMode = .autoFocus
                } else if lock && device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                } else if !lock && device.isFocusModeSupported(.continuousAutoFocus) {
                    device.focusMode = .continuousAutoFocus
                }

                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = clampedPoint
                }
                if device.isExposureModeSupported(.autoExpose) {
                    device.exposureMode = .autoExpose
                } else if lock && device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                } else if !lock && device.isExposureModeSupported(.continuousAutoExposure) {
                    device.exposureMode = .continuousAutoExposure
                }

                if !lock {
                    device.setExposureTargetBias(0, completionHandler: nil)
                }
                device.isSubjectAreaChangeMonitoringEnabled = !lock
                device.unlockForConfiguration()

                if lock {
                    self.scheduleFocusExposureLockSettlement(
                        for: device,
                        generation: opGeneration,
                        lockFocus: true,
                        remainingAttempts: 6
                    )
                }
            } catch {
                // Ignore transient hardware lock failure.
            }
        }
    }

    func toggleFocusExposureLock() {
        guard isCameraAvailable, !isSwitchingCamera, !isConfiguringFormat else { return }
        if focusExposureState.isLocked {
            unlockFocusAndExposure()
        } else {
            let point = focusExposureState.normalizedDevicePoint ?? CGPoint(x: 0.5, y: 0.5)
            focusAndExpose(atDevicePoint: point, lock: true)
        }
    }

    func unlockFocusAndExposure() {
        guard isCameraAvailable else { return }
        focusExposureState = FocusExposureStateMachine.unlock(state: focusExposureState)
        focusSettlementBox.cancel()
        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            self.focusOperationGenerationOnSessionQueue &+= 1
            self.isFocusExposureLockedOnSessionQueue = false
            self.restoreContinuousAutoFocusAndExposure(on: device)
        }
    }

    func setExposureBias(_ ev: Float) {
        guard isCameraAvailable, !isSwitchingCamera, !isConfiguringFormat else { return }
        let clamped = FocusExposureStateMachine.clampedExposureBias(ev, in: exposureBiasRange)
        focusExposureState = FocusExposureStateMachine.setExposureBias(
            state: focusExposureState,
            ev: clamped,
            range: exposureBiasRange
        )

        sessionQueue.async { [weak self] in
            guard let self, let device = self.videoInput?.device else { return }
            let safeRange = FocusExposureStateMachine.safeExposureBiasRange(
                deviceMin: device.minExposureTargetBias,
                deviceMax: device.maxExposureTargetBias
            )
            let hardwareEV = FocusExposureStateMachine.clampedExposureBias(clamped, in: safeRange)
            do {
                try device.lockForConfiguration()
                device.setExposureTargetBias(hardwareEV, completionHandler: nil)
                let wasLocked = self.isFocusExposureLockedOnSessionQueue
                let needsExposurePulse = (wasLocked || device.exposureMode == .locked)
                    && device.isExposureModeSupported(.autoExpose)
                if needsExposurePulse {
                    // Pulse exposure once so hardware re-meters to the new EV bias
                    // both during explicit AE/AF lock AND after one-shot tap-to-focus
                    // (where `.autoExpose` auto-transitions hardware to `.locked`).
                    device.exposureMode = .autoExpose
                    device.isSubjectAreaChangeMonitoringEnabled = !wasLocked
                }
                let focusStillNeedsLock = wasLocked
                    && device.isFocusModeSupported(.locked)
                    && device.focusMode != .locked
                device.unlockForConfiguration()

                if wasLocked && (device.isExposureModeSupported(.locked) || focusStillNeedsLock) {
                    self.focusOperationGenerationOnSessionQueue &+= 1
                    let opGeneration = self.focusOperationGenerationOnSessionQueue
                    self.scheduleFocusExposureLockSettlement(
                        for: device,
                        generation: opGeneration,
                        lockFocus: focusStillNeedsLock,
                        remainingAttempts: 6
                    )
                }
            } catch {
                // Ignore transient hardware lock failure.
            }
        }
    }

    // MARK: - Live Audio Input Selection & Metering Controls

    @discardableResult
    func selectAudioInput(uid: String?) -> Bool {
        guard recordingState == .idle, isAudioAvailable, !isConfiguringFormat, !isSwitchingCamera, !isPausedForReview else { return false }
        let generation = configurationGeneration
        sessionQueue.async { [weak self] in
            guard let self, !self.movieOutput.isRecording else { return }
            self.preferredAudioInputUIDOnSessionQueue = uid
            let audioSession = AVAudioSession.sharedInstance()
            let availablePorts = audioSession.availableInputs ?? []
            var routeErrorMessage: String?

            do {
                if let uid {
                    if let targetPort = availablePorts.first(where: { $0.uid == uid }) {
                        try audioSession.setPreferredInput(targetPort)
                    } else {
                        routeErrorMessage = "Selected microphone is no longer connected."
                    }
                } else {
                    try audioSession.setPreferredInput(nil)
                }
            } catch {
                routeErrorMessage = "Could not switch microphone: \(error.localizedDescription)"
            }

            let snapshot = self.readCurrentAudioRouteSnapshot()
            self.lastKnownAvailableInputUIDsOnSessionQueue = Set(snapshot.availableInputs.map(\.id))
            self.lastActiveAudioInputIDOnSessionQueue = snapshot.activeInput?.id

            Task { @MainActor [weak self] in
                guard let self, self.configurationGeneration == generation else { return }
                self.applyAudioRouteSnapshot(snapshot)
                if let routeErrorMessage {
                    self.showSessionNotice(routeErrorMessage)
                } else if self.isAudioAnalysisEnabled {
                    self.speechFollower?.handleAudioRouteOrFormatChanged()
                }
            }
        }
        return true
    }

    func resetAudioMeterClipLatch() {
        audioMeterCoalescer.resetClipLatch()
        audioMeterStore.clearClipLatch()
    }

    func setCaptureRotationAngle(_ angle: CGFloat) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            self.captureRotationAngle = angle
            if Self.shouldApplyCaptureRotationImmediately(isRecording: self.movieOutput.isRecording) {
                self.applyMovieConnectionSettings(resolution: self.activeResolutionOnSessionQueue)
            }
        }
    }

    func startRecording() async -> Bool {
        guard isCameraAvailable,
              isAudioAvailable,
              isSessionRunning,
              !isSwitchingCamera,
              !isConfiguringFormat,
              !isInterrupted,
              !isPausedForReview,
              isPhotosAccessReady,
              recordingState == .idle,
              failedRecordingURL == nil else {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            return false
        }
        let url: URL
        do {
            url = try Self.makePendingRecordingURL()
        } catch {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription + " \(error.localizedDescription)"
            return false
        }
        return await beginMovieRecording(to: url, destination: .photoLibrary)
    }

    func startStagedTakeRecording(to destinationURL: URL) async -> Bool {
        guard isCameraAvailable,
              isAudioAvailable,
              isSessionRunning,
              !isSwitchingCamera,
              !isConfiguringFormat,
              !isInterrupted,
              !isPausedForReview,
              recordingState == .idle else {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            return false
        }
        do {
            var parentDir = destinationURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(
                at: parentDir,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? parentDir.setResourceValues(values)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try? FileManager.default.removeItem(at: destinationURL)
            }
        } catch {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription + " \(error.localizedDescription)"
            return false
        }
        return await beginMovieRecording(to: destinationURL, destination: .stagedFile)
    }

    private func beginMovieRecording(to url: URL, destination: CaptureOutputDestination) async -> Bool {
        errorMessage = nil
        lastSavedMessage = nil
        stopRequested = false
        activeRecordingAttempt = ActiveRecordingAttempt(url: url, destination: destination)
        recordingState = .starting

        sessionQueue.async { [weak self, url] in
            guard let self,
                  self.session.isRunning,
                  self.movieOutput.connection(with: .video) != nil else {
                Task { @MainActor [weak self, url] in
                    self?.failRecordingStart(
                        for: url,
                        message: CaptureIssue.recordingUnavailable.localizedDescription
                    )
                }
                return
            }
            self.applyMovieConnectionSettings(resolution: self.activeResolutionOnSessionQueue)
            self.movieOutput.startRecording(to: url, recordingDelegate: self)
        }

        let deadline = Date().addingTimeInterval(5)
        while recordingState == .starting, Date() < deadline, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(40))
        }
        if Task.isCancelled {
            stopRecording()
            return false
        }
        if recordingState == .starting {
            errorMessage = CaptureIssue.recordingUnavailable.localizedDescription
            stopRecording()
            return false
        }
        return recordingState == .recording
    }

    func stopRecording() {
        guard recordingState == .starting || recordingState == .recording else { return }
        let wasStarting = recordingState == .starting
        let attemptURL = activeRecordingAttempt?.url
        stopRequested = true
        beginBackgroundTaskIfNeeded()
        recordingState = .stopping
        sessionQueue.async { [weak self] in
            guard let self, self.movieOutput.isRecording else { return }
            self.movieOutput.stopRecording()
        }
        if wasStarting, let attemptURL {
            scheduleStartingStopFailsafe(for: attemptURL)
        }
    }

    func retrySaving() async {
        guard recordingState == .idle, let failedRecordingURL else { return }
        recordingState = .saving
        errorMessage = nil
        beginBackgroundTaskIfNeeded()
        await persistRecording(at: failedRecordingURL)
    }

    func discardPendingRecording() {
        guard recordingState == .idle, let failedRecordingURL else { return }
        do {
            try FileManager.default.removeItem(at: failedRecordingURL)
            self.failedRecordingURL = nil
            errorMessage = nil
        } catch {
            errorMessage = "The pending recording could not be deleted: \(error.localizedDescription)"
        }
    }

    // MARK: - Sample Buffer & Recording Delegates

    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard output === audioDataOutput else { return }
        let gateSnapshot = AudioInputGate.shared.snapshot()
        guard gateSnapshot.isOpen else {
            audioLevelCoalescer.reset()
            return
        }
        let flags = sampleQueueFlags.withLock { $0 }
        guard flags.analysisEnabled || flags.meteringEnabled else { return }

        if flags.analysisEnabled {
            speechFollower?.consumeAudioSampleBuffer(sampleBuffer)
        }

        let sample: AudioMeterSample = AudioSampleLevelMeter.measure(from: sampleBuffer) ?? {
            let rawAvg = connection.audioChannels.map { Double($0.averagePowerLevel) }.filter(\.isFinite).max()
                ?? AudioMeterSample.floorDecibels
            let rawPeak = connection.audioChannels.map { Double($0.peakHoldLevel) }.filter(\.isFinite).max()
                ?? rawAvg
            let clampedAvg = max(AudioMeterSample.floorDecibels, min(0, rawAvg))
            let clampedPeak = max(AudioMeterSample.floorDecibels, min(0, rawPeak))
            let rmsLinear = CGFloat(pow(10, clampedAvg / 20))
            let peakLinear = CGFloat(pow(10, clampedPeak / 20))
            return AudioMeterSample(
                rmsLinear: rmsLinear,
                peakLinear: peakLinear,
                rmsDecibels: clampedAvg,
                peakDecibels: clampedPeak,
                isClipping: clampedPeak >= -0.1
            )
        }()

        let now = ProcessInfo.processInfo.systemUptime
        let expectedGeneration = gateSnapshot.generation

        if flags.analysisEnabled,
           let publishedLevel = audioLevelCoalescer.levelToPublish(sample.rmsLinear, at: now) {
            Task { @MainActor [weak self] in
                guard let self, self.isAudioAnalysisEnabled else { return }
                let currentGate = AudioInputGate.shared.snapshot()
                guard currentGate.isOpen, currentGate.generation == expectedGeneration else { return }
                self.speechFollower?.processAudioLevel(publishedLevel, at: now)
            }
        }

        if flags.meteringEnabled || flags.analysisEnabled,
           let meterSnapshot = audioMeterCoalescer.snapshotToPublish(for: sample, at: now) {
            Task { @MainActor [weak self] in
                guard let self, self.isAudioMeteringEnabled || self.isAudioAnalysisEnabled else { return }
                self.audioMeterStore.update(meterSnapshot)
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        Task { @MainActor [weak self] in
            guard let self else { return }
            guard self.activeRecordingAttempt?.url.standardizedFileURL == fileURL.standardizedFileURL else {
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
                return
            }
            self.recordingStartedAt = Date()
            self.startElapsedTimer()
            if self.stopRequested || self.recordingState != .starting {
                self.beginBackgroundTaskIfNeeded()
                self.recordingState = .stopping
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
            } else {
                self.recordingState = .recording
            }
        }
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        // Capture value-type metadata synchronously on the delegate queue before crossing actors.
        let nsError = error as NSError?
        let recordingSucceeded = error == nil
            || nsError?.userInfo[AVErrorRecordingSuccessfullyFinishedKey] as? Bool == true
        let errorDescription = error?.localizedDescription
        let avErrorCode = (error as? AVError)?.code
        let fallbackSeconds: TimeInterval = {
            let d = output.recordedDuration
            guard d.isNumeric, d.seconds.isFinite else { return 0 }
            return max(0, d.seconds)
        }()

        Task { @MainActor [weak self] in
            guard let self else { return }
            guard let attempt = self.activeRecordingAttempt,
                  attempt.url.standardizedFileURL == outputFileURL.standardizedFileURL else {
                try? FileManager.default.removeItem(at: outputFileURL)
                return
            }
            self.activeRecordingAttempt = nil
            self.stopElapsedTimer()
            self.stopRequested = false

            if attempt.destination == .stagedFile {
                if !recordingSucceeded {
                    self.recordingState = .idle
                    self.elapsedRecordingTime = 0
                    let message = errorDescription ?? CaptureIssue.recordingUnavailable.localizedDescription
                    self.errorMessage = CaptureIssue.saveFailed(message).localizedDescription
                    try? FileManager.default.removeItem(at: outputFileURL)
                    self.stagedTakeFailureHandler?(outputFileURL, message)
                    self.endBackgroundTask()
                    return
                }

                // Hold stopping + background task BEFORE any await so iOS cannot suspend mid-validation.
                self.recordingState = .stopping
                self.beginBackgroundTaskIfNeeded()

                let fileExists = FileManager.default.fileExists(atPath: outputFileURL.path)
                let fileSize = (try? FileManager.default.attributesOfItem(atPath: outputFileURL.path)[.size] as? NSNumber)?.int64Value ?? 0
                let asset = AVURLAsset(url: outputFileURL)
                let loadedDuration = try? await asset.load(.duration)
                let measuredSeconds: TimeInterval = {
                    guard let loadedDuration, loadedDuration.isNumeric, loadedDuration.seconds.isFinite else { return 0 }
                    return max(0, loadedDuration.seconds)
                }()
                let resolvedDuration = measuredSeconds > 0 ? measuredSeconds : fallbackSeconds

                guard fileExists, fileSize > 0, resolvedDuration > 0 else {
                    try? FileManager.default.removeItem(at: outputFileURL)
                    let message = "Recorded take was empty."
                    self.errorMessage = message
                    self.recordingState = .idle
                    self.elapsedRecordingTime = 0
                    self.stagedTakeFailureHandler?(outputFileURL, message)
                    self.endBackgroundTask()
                    return
                }

                if let avErrorCode {
                    switch avErrorCode {
                    case .diskFull:
                        self.showSessionNotice("Storage full — partial take saved.")
                    case .sessionWasInterrupted:
                        self.showSessionNotice("Recording interrupted — partial take saved.")
                    default:
                        if let errorDescription {
                            self.showSessionNotice("Recording stopped early: \(errorDescription)")
                        }
                    }
                }

                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
                    ofItemAtPath: outputFileURL.path
                )

                self.recordingState = .idle
                self.elapsedRecordingTime = 0
                self.stagedTakeHandler?(outputFileURL, resolvedDuration)
                self.endBackgroundTask()
                return
            }

            if !recordingSucceeded, let errorDescription {
                self.recordingState = .idle
                self.errorMessage = CaptureIssue.saveFailed(errorDescription).localizedDescription
                try? FileManager.default.removeItem(at: outputFileURL)
                self.endBackgroundTask()
                return
            }
            if let avErrorCode {
                switch avErrorCode {
                case .diskFull:
                    self.showSessionNotice("Storage almost full — saving partial take to Photos.")
                case .sessionWasInterrupted:
                    self.showSessionNotice("Recording interrupted — saving partial take to Photos.")
                default:
                    if let errorDescription {
                        self.showSessionNotice("Recording stopped early: \(errorDescription)")
                    }
                }
            }
            self.recordingState = .saving
            self.beginBackgroundTaskIfNeeded()
            await self.persistRecording(at: outputFileURL)
        }
    }

    // MARK: - Session Configuration

    private func failRecordingStart(for url: URL, message: String) {
        guard let attempt = activeRecordingAttempt,
              attempt.url.standardizedFileURL == url.standardizedFileURL else { return }
        activeRecordingAttempt = nil
        stopRequested = false
        recordingState = .idle
        elapsedRecordingTime = 0
        errorMessage = message
        try? FileManager.default.removeItem(at: url)
        if attempt.destination == .stagedFile {
            stagedTakeFailureHandler?(url, message)
        }
        endBackgroundTask()
    }

    private func scheduleStartingStopFailsafe(for url: URL) {
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self,
                  self.activeRecordingAttempt?.url.standardizedFileURL == url.standardizedFileURL,
                  self.recordingState == .stopping else { return }
            let outputIsRecording: Bool = await withCheckedContinuation { continuation in
                self.sessionQueue.async { [weak self] in
                    continuation.resume(returning: self?.movieOutput.isRecording == true)
                }
            }
            guard self.activeRecordingAttempt?.url.standardizedFileURL == url.standardizedFileURL,
                  self.recordingState == .stopping else { return }
            if outputIsRecording {
                self.sessionQueue.async { [weak self] in
                    guard let self, self.movieOutput.isRecording else { return }
                    self.movieOutput.stopRecording()
                }
            } else {
                self.failRecordingStart(
                    for: url,
                    message: self.errorMessage ?? CaptureIssue.recordingUnavailable.localizedDescription
                )
            }
        }
    }

    private func configureAndStart(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        audioMeteringEnabled: Bool,
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate,
        preferredAudioInputUID: String?,
        generation: UInt64
    ) async -> Bool {
        if !cameraEnabled, !audioEnabled {
            return await disableCaptureSession(generation: generation)
        }

        let requestedPosition = cameraPosition
        let result: Result<SessionSetupSnapshot, Error> = await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                guard let self else {
                    continuation.resume(returning: .failure(CaptureIssue.configurationFailed("Session ended.")))
                    return
                }
                do {
                    self.preferredResolutionOnSessionQueue = preferredResolution
                    self.preferredFrameRateOnSessionQueue = preferredFrameRate
                    self.preferredAudioInputUIDOnSessionQueue = preferredAudioInputUID
                    self.focusOperationGenerationOnSessionQueue &+= 1
                    self.isFocusExposureLockedOnSessionQueue = false

                    let (device, cameraSnapshot) = try self.configureSession(
                        cameraEnabled: cameraEnabled,
                        audioEnabled: audioEnabled,
                        audioAnalysisEnabled: audioAnalysisEnabled,
                        audioMeteringEnabled: audioMeteringEnabled,
                        cameraPosition: requestedPosition,
                        preferredResolution: preferredResolution,
                        preferredFrameRate: preferredFrameRate
                    )
                    if !self.session.isRunning, cameraEnabled || audioEnabled {
                        self.session.startRunning()
                    }
                    let hasMovieAudio = !cameraEnabled || self.movieOutput.connection(with: .audio) != nil
                    let audioConfigured = audioEnabled && self.audioInput != nil && hasMovieAudio
                    self.isAudioSessionManagedOnSessionQueue = audioConfigured
                    self.sampleQueueFlags.withLock {
                        $0.analysisEnabled = audioConfigured && audioAnalysisEnabled
                        $0.meteringEnabled = audioConfigured && (audioMeteringEnabled || audioAnalysisEnabled)
                    }

                    // Populate and apply audio input route synchronously right after
                    // session.startRunning() and BEFORE resuming prepare() so the HUD
                    // renders the active mic name immediately.
                    let audioRouteSnapshot: AudioRouteSnapshot? = audioConfigured
                        ? self.refreshAndApplyAudioInputRouteOnSessionQueue(
                            preferredUID: preferredAudioInputUID,
                            isSessionSetup: true,
                            isNewDeviceAvailable: false,
                            emitToastIfChanged: false
                        )
                        : nil

                    continuation.resume(
                        returning: .success(
                            SessionSetupSnapshot(
                                device: device,
                                audioConfigured: audioConfigured,
                                cameraSnapshot: cameraSnapshot,
                                audioRouteSnapshot: audioRouteSnapshot
                            )
                        )
                    )
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        guard generation == configurationGeneration, !Task.isCancelled else {
            return false
        }

        switch result {
        case .success(let snapshot):
            activeVideoDevice = snapshot.device
            isCameraAvailable = snapshot.device != nil
            isAudioAvailable = snapshot.audioConfigured
            isAudioAnalysisEnabled = snapshot.audioConfigured && audioAnalysisEnabled
            isAudioMeteringEnabled = snapshot.audioConfigured && (audioMeteringEnabled || audioAnalysisEnabled)
            isSessionRunning = session.isRunning
            if let device = snapshot.device { cameraPosition = device.position }
            focusExposureState = FocusExposureStateMachine.resetForCameraSwitch(state: focusExposureState)
            if let cameraSnapshot = snapshot.cameraSnapshot {
                applyCameraHardwareSnapshot(cameraSnapshot)
            }
            if let audioRouteSnapshot = snapshot.audioRouteSnapshot {
                applyAudioRouteSnapshot(audioRouteSnapshot)
            } else {
                availableAudioInputs = []
                activeAudioInput = nil
                audioMeterCoalescer.reset()
                audioMeterStore.reset()
            }
            evaluateThermalAdvisory()
            return (cameraEnabled ? snapshot.device != nil : true) && (audioEnabled ? snapshot.audioConfigured : true)
        case .failure(let error):
            errorMessage = error.localizedDescription
            isSessionRunning = false
            isCameraAvailable = false
            isAudioAvailable = false
            isAudioAnalysisEnabled = false
            isAudioMeteringEnabled = false
            audioMeterCoalescer.reset()
            audioMeterStore.reset()
            return false
        }
    }

    private func disableCaptureSession(generation: UInt64) async -> Bool {
        focusSettlementBox.cancel()
        audioMeterCoalescer.reset()
        audioMeterStore.reset()
        sampleQueueFlags.withLock {
            $0.analysisEnabled = false
            $0.meteringEnabled = false
        }
        await withCheckedContinuation { continuation in
            sessionQueue.async { [weak self] in
                if let self {
                    self.isAudioSessionManagedOnSessionQueue = false
                    self.lastKnownAvailableInputUIDsOnSessionQueue = []
                    self.lastActiveAudioInputIDOnSessionQueue = nil
                    self.focusOperationGenerationOnSessionQueue &+= 1
                    self.isFocusExposureLockedOnSessionQueue = false
                    if self.session.isRunning { self.session.stopRunning() }
                }
                continuation.resume()
            }
        }
        guard generation == configurationGeneration, !Task.isCancelled else { return false }
        activeVideoDevice = nil
        isCameraAvailable = false
        isAudioAvailable = false
        isAudioAnalysisEnabled = false
        isAudioMeteringEnabled = false
        isSessionRunning = false
        availableAudioInputs = []
        activeAudioInput = nil
        focusExposureState = FocusExposureStateMachine.resetForCameraSwitch(state: focusExposureState)
        return true
    }

    nonisolated private func configureSession(
        cameraEnabled: Bool,
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        audioMeteringEnabled: Bool,
        cameraPosition: AVCaptureDevice.Position,
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate
    ) throws -> (AVCaptureDevice?, CameraHardwareSnapshot?) {
        if session.isRunning { session.stopRunning() }
        lastKnownAvailableInputUIDsOnSessionQueue = []
        lastActiveAudioInputIDOnSessionQueue = nil
        session.beginConfiguration()
        defer { session.commitConfiguration() }

        if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
        audioDataOutput.setSampleBufferDelegate(nil, queue: nil)
        for input in session.inputs { session.removeInput(input) }
        for output in session.outputs { session.removeOutput(output) }
        videoInput = nil
        audioInput = nil

        var configuredVideoDevice: AVCaptureDevice?
        if cameraEnabled {
            let preferred = Self.cameraDevice(position: cameraPosition)
                ?? Self.cameraDevice(position: cameraPosition == .front ? .back : .front)
            guard let preferred else { throw CaptureIssue.cameraUnavailable }
            let input = try AVCaptureDeviceInput(device: preferred)
            guard session.canAddInput(input) else {
                throw CaptureIssue.configurationFailed("Video input could not be added.")
            }
            session.addInput(input)
            videoInput = input
            configuredVideoDevice = preferred
        }

        if audioEnabled {
            guard let device = AVCaptureDevice.default(for: .audio) else {
                throw CaptureIssue.microphoneUnavailable
            }
            let input = try AVCaptureDeviceInput(device: device)
            guard session.canAddInput(input) else {
                throw CaptureIssue.configurationFailed("Audio input could not be added.")
            }
            session.addInput(input)
            audioInput = input
        }

        if configuredVideoDevice != nil {
            guard session.canAddOutput(movieOutput) else {
                throw CaptureIssue.configurationFailed("Movie output could not be added.")
            }
            session.addOutput(movieOutput)
            // Native 512 MB free-space floor for 4K/60fps safety without using
            // Required-Reason DiskSpace APIs.
            movieOutput.minFreeDiskSpaceLimit = 512 * 1024 * 1024
        }

        if Self.shouldInstallAudioDataOutput(
            audioEnabled: audioEnabled,
            audioAnalysisEnabled: audioAnalysisEnabled,
            audioMeteringEnabled: audioMeteringEnabled
        ) {
            guard session.canAddOutput(audioDataOutput) else {
                throw CaptureIssue.configurationFailed("Audio monitoring output could not be added.")
            }
            session.addOutput(audioDataOutput)
            audioDataOutput.setSampleBufferDelegate(self, queue: sampleQueue)
        }

        if audioEnabled {
            session.usesApplicationAudioSession = true
            session.automaticallyConfiguresApplicationAudioSession = true
            session.configuresApplicationAudioSessionForBluetoothHighQualityRecording = true
        }

        var cameraSnapshot: CameraHardwareSnapshot?
        if let device = configuredVideoDevice {
            cameraSnapshot = applyVideoFormatOnSessionQueue(
                device: device,
                preferredResolution: preferredResolution,
                preferredFrameRate: preferredFrameRate,
                preserveZoomPreset: false
            )
        }
        applyMovieConnectionSettings(resolution: activeResolutionOnSessionQueue)
        return (configuredVideoDevice, cameraSnapshot)
    }

    nonisolated private func applyVideoFormatOnSessionQueue(
        device: AVCaptureDevice,
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate,
        preserveZoomPreset: Bool
    ) -> CameraHardwareSnapshot {
        let descriptors = Self.buildFormatDescriptors(for: device)
        let supportedResolutions = CaptureFormatSelector.supportedResolutions(in: descriptors)
        let resolved = CaptureFormatSelector.resolveTarget(
            preferredResolution: preferredResolution,
            preferredFrameRate: preferredFrameRate,
            in: descriptors
        )

        let preservedPreset: CameraZoomPreset = preserveZoomPreset ? activeZoomPresetOnSessionQueue : .wide
        var activeResolution: CaptureResolution = resolved?.resolution ?? .hd1080
        var activeFrameRate: CaptureFrameRate = resolved?.frameRate ?? .fps30

        if let resolved, resolved.formatIndex < device.formats.count {
            let matchedFormat = device.formats[resolved.formatIndex]
            // Must set .inputPriority inside beginConfiguration()...commitConfiguration()
            // BEFORE locking the device to assign activeFormat and frame durations.
            if session.canSetSessionPreset(.inputPriority) {
                session.sessionPreset = .inputPriority
            }

            do {
                try device.lockForConfiguration()
                if device.isRampingVideoZoom {
                    device.cancelVideoZoomRamp()
                }
                device.activeFormat = matchedFormat
                device.automaticallyAdjustsVideoHDREnabled = false
                if matchedFormat.isVideoHDRSupported && device.isVideoHDREnabled {
                    device.isVideoHDREnabled = false
                }
                if device.activeColorSpace != .P3_D65 && device.activeColorSpace != .sRGB {
                    if matchedFormat.supportedColorSpaces.contains(.P3_D65) {
                        device.activeColorSpace = .P3_D65
                    } else if matchedFormat.supportedColorSpaces.contains(.sRGB) {
                        device.activeColorSpace = .sRGB
                    }
                }

                if let matchedRange = matchedFormat.videoSupportedFrameRateRanges.first(where: {
                    CaptureFrameRateRangeDescriptor(
                        minFrameRate: $0.minFrameRate,
                        maxFrameRate: $0.maxFrameRate
                    ).supports(fps: resolved.frameRate)
                }) {
                    let duration = CaptureFormatSelector.clampedFrameDuration(
                        for: resolved.frameRate,
                        minFrameDuration: matchedRange.minFrameDuration,
                        maxFrameDuration: matchedRange.maxFrameDuration
                    )
                    device.activeVideoMinFrameDuration = duration
                    device.activeVideoMaxFrameDuration = duration
                }

                let mapper = Self.buildZoomMapper(for: device, format: matchedFormat)
                currentZoomMapperOnSessionQueue = mapper
                if !device.isCenterStageActive {
                    let targetZoom = mapper.hardwareZoomFactor(for: preservedPreset) ?? mapper.defaultZoomFactor
                    let minZoom = max(1.0, device.minAvailableVideoZoomFactor)
                    let maxZoom = max(
                        minZoom,
                        min(device.maxAvailableVideoZoomFactor, matchedFormat.videoMaxZoomFactor)
                    )
                    let clampedZoom = min(maxZoom, max(minZoom, targetZoom))
                    device.videoZoomFactor = clampedZoom
                    activeZoomPresetOnSessionQueue = mapper.nearestPreset(forHardwareZoomFactor: clampedZoom)
                } else {
                    activeZoomPresetOnSessionQueue = .wide
                }

                device.isSubjectAreaChangeMonitoringEnabled = !isFocusExposureLockedOnSessionQueue
                device.unlockForConfiguration()
            } catch {
                // Keep session running with existing active format if lock failed.
                let fallbackMapper = Self.buildZoomMapper(for: device, format: device.activeFormat)
                currentZoomMapperOnSessionQueue = fallbackMapper
                activeResolution = activeResolutionOnSessionQueue
                activeFrameRate = activeFrameRateOnSessionQueue
            }
        } else {
            if session.canSetSessionPreset(.high) {
                session.sessionPreset = .high
            }
            let mapper = Self.buildZoomMapper(for: device, format: device.activeFormat)
            currentZoomMapperOnSessionQueue = mapper
            if !device.isCenterStageActive {
                do {
                    try device.lockForConfiguration()
                    if device.isRampingVideoZoom { device.cancelVideoZoomRamp() }
                    let minZoom = max(1.0, device.minAvailableVideoZoomFactor)
                    let maxZoom = max(
                        minZoom,
                        min(device.maxAvailableVideoZoomFactor, device.activeFormat.videoMaxZoomFactor)
                    )
                    let clampedZoom = min(maxZoom, max(minZoom, mapper.defaultZoomFactor))
                    device.videoZoomFactor = clampedZoom
                    activeZoomPresetOnSessionQueue = mapper.nearestPreset(forHardwareZoomFactor: clampedZoom)
                    device.isSubjectAreaChangeMonitoringEnabled = !isFocusExposureLockedOnSessionQueue
                    device.unlockForConfiguration()
                } catch {
                    activeZoomPresetOnSessionQueue = .wide
                }
            } else {
                activeZoomPresetOnSessionQueue = .wide
            }
        }

        activeResolutionOnSessionQueue = activeResolution
        activeFrameRateOnSessionQueue = activeFrameRate
        let supportedRates = CaptureFormatSelector.supportedFrameRates(for: activeResolution, in: descriptors)
        let mapper = currentZoomMapperOnSessionQueue
        let exposureRange = FocusExposureStateMachine.safeExposureBiasRange(
            deviceMin: device.minExposureTargetBias,
            deviceMax: device.maxExposureTargetBias
        )

        return CameraHardwareSnapshot(
            supportedResolutions: supportedResolutions.isEmpty ? [.hd1080] : supportedResolutions,
            supportedFrameRates: supportedRates.isEmpty ? [.fps30] : supportedRates,
            activeResolution: activeResolution,
            activeFrameRate: activeFrameRate,
            availableZoomPresets: mapper.availablePresets,
            activeZoomPreset: activeZoomPresetOnSessionQueue,
            exposureBiasRange: exposureRange
        )
    }

    nonisolated private static func buildFormatDescriptors(for device: AVCaptureDevice) -> [CaptureFormatDescriptor] {
        var descriptors: [CaptureFormatDescriptor] = []
        descriptors.reserveCapacity(device.formats.count)

        for (index, format) in device.formats.enumerated() {
            let desc = format.formatDescription
            guard CMFormatDescriptionGetMediaType(desc) == kCMMediaType_Video else { continue }
            let dimensions = CMVideoFormatDescriptionGetDimensions(desc)
            let subType = CMFormatDescriptionGetMediaSubType(desc)
            let isTenBit = subType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                || subType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                || subType == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange
                || subType == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
            let isFullRange = subType == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            let colorSpaces = format.supportedColorSpaces
            let supportsSDR = colorSpaces.contains(.sRGB) || colorSpaces.contains(.P3_D65)
            let ranges = format.videoSupportedFrameRateRanges.map {
                CaptureFrameRateRangeDescriptor(
                    minFrameRate: $0.minFrameRate,
                    maxFrameRate: $0.maxFrameRate
                )
            }
            descriptors.append(
                CaptureFormatDescriptor(
                    index: index,
                    width: dimensions.width,
                    height: dimensions.height,
                    frameRateRanges: ranges,
                    isVideoBinned: format.isVideoBinned,
                    isTenBit: isTenBit,
                    isFullRangeYCbCr: isFullRange,
                    supportsSDRColorSpace: supportsSDR,
                    fieldOfView: format.videoFieldOfView,
                    maxZoomFactor: format.videoMaxZoomFactor,
                    supportsStandardStabilization: format.isVideoStabilizationModeSupported(.standard),
                    supportsAutoStabilization: format.isVideoStabilizationModeSupported(.auto)
                )
            )
        }
        return descriptors
    }

    nonisolated private static func buildZoomMapper(
        for device: AVCaptureDevice,
        format: AVCaptureDevice.Format
    ) -> CameraZoomMapper {
        let constituents = device.constituentDevices
        let hasUltraWide = constituents.contains { $0.deviceType == .builtInUltraWideCamera }
        let wideSwitchOver: CGFloat = if hasUltraWide,
            let firstSwitch = device.virtualDeviceSwitchOverVideoZoomFactors.first {
            CGFloat(truncating: firstSwitch)
        } else {
            1.0
        }
        let maxZoom = min(device.maxAvailableVideoZoomFactor, format.videoMaxZoomFactor)
        return CameraZoomMapper(
            hasUltraWideConstituent: hasUltraWide,
            wideSwitchOverFactor: wideSwitchOver,
            minZoomFactor: device.minAvailableVideoZoomFactor,
            maxZoomFactor: maxZoom,
            isCenterStageActive: device.isCenterStageActive
        )
    }

    // MARK: - Focus/Exposure Settlement Polling (Zero-KVO Swift 6 Safe)

    nonisolated private func scheduleFocusExposureLockSettlement(
        for device: AVCaptureDevice,
        generation: UInt64,
        lockFocus: Bool,
        remainingAttempts: Int
    ) {
        let workItem = DispatchWorkItem { [weak self, weak device] in
            guard let self,
                  let device,
                  self.focusOperationGenerationOnSessionQueue == generation,
                  self.isFocusExposureLockedOnSessionQueue,
                  self.videoInput?.device === device else { return }

            let stillAdjusting = (lockFocus && device.isAdjustingFocus) || device.isAdjustingExposure
            if stillAdjusting && remainingAttempts > 1 {
                self.scheduleFocusExposureLockSettlement(
                    for: device,
                    generation: generation,
                    lockFocus: lockFocus,
                    remainingAttempts: remainingAttempts - 1
                )
                return
            }

            do {
                try device.lockForConfiguration()
                if lockFocus && device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }
                if device.isExposureModeSupported(.locked) {
                    device.exposureMode = .locked
                }
                device.isSubjectAreaChangeMonitoringEnabled = false
                device.unlockForConfiguration()
            } catch {
                // Keep best-effort hardware state if lock fails.
            }
            self.focusSettlementBox.cancel()
        }
        focusSettlementBox.replace(with: workItem)
        sessionQueue.asyncAfter(deadline: .now() + .milliseconds(200), execute: workItem)
    }

    nonisolated private func restoreContinuousAutoFocusAndExposure(on device: AVCaptureDevice) {
        do {
            try device.lockForConfiguration()
            let center = CGPoint(x: 0.5, y: 0.5)
            if device.isFocusPointOfInterestSupported {
                device.focusPointOfInterest = center
            }
            if device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            }
            if device.isExposurePointOfInterestSupported {
                device.exposurePointOfInterest = center
            }
            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.setExposureTargetBias(0, completionHandler: nil)
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
        } catch {
            // Ignore transient lock errors.
        }
    }

    // MARK: - Audio Route Helpers (Session Queue)

    nonisolated private func refreshAndApplyAudioInputRouteOnSessionQueue(
        preferredUID: String?,
        isSessionSetup: Bool,
        isNewDeviceAvailable: Bool,
        emitToastIfChanged: Bool
    ) -> AudioRouteSnapshot {
        let audioSession = AVAudioSession.sharedInstance()
        let availablePorts = audioSession.availableInputs ?? []
        let mappedAvailable = availablePorts.map(Self.mapAudioInputPort)
        let action = AudioInputRouteSelector.routeAction(
            savedUID: preferredUID,
            currentPreferredUID: audioSession.preferredInput?.uid,
            available: mappedAvailable,
            previousAvailableUIDs: lastKnownAvailableInputUIDsOnSessionQueue,
            isSessionSetup: isSessionSetup,
            isNewDeviceAvailable: isNewDeviceAvailable,
            isRecordingOrTransitioning: recordingActiveLock.withLock({ $0 }) || movieOutput.isRecording
        )

        switch action {
        case .keepCurrent:
            break
        case .setPreferred(let target):
            if let targetPort = availablePorts.first(where: { $0.uid == target.id }) {
                try? audioSession.setPreferredInput(targetPort)
            }
        case .clearPreferred:
            try? audioSession.setPreferredInput(nil)
        }

        let snapshot = readCurrentAudioRouteSnapshot()
        let previousActiveID = lastActiveAudioInputIDOnSessionQueue
        lastKnownAvailableInputUIDsOnSessionQueue = Set(snapshot.availableInputs.map(\.id))
        lastActiveAudioInputIDOnSessionQueue = snapshot.activeInput?.id

        if emitToastIfChanged,
           let previousActiveID,
           let active = snapshot.activeInput,
           active.id != previousActiveID {
            let toastText = active.isExternal
                ? "Mic: \(active.name)"
                : "Switched to \(active.name)"
            Task { @MainActor [weak self] in
                self?.showAudioRouteToast(toastText)
            }
        }

        return snapshot
    }

    nonisolated private func readCurrentAudioRouteSnapshot() -> AudioRouteSnapshot {
        let audioSession = AVAudioSession.sharedInstance()
        let available = (audioSession.availableInputs ?? []).map(Self.mapAudioInputPort)
        let active = audioSession.currentRoute.inputs.first.map(Self.mapAudioInputPort)
        return AudioRouteSnapshot(availableInputs: available, activeInput: active)
    }

    nonisolated private static func mapAudioInputPort(
        _ port: AVAudioSessionPortDescription
    ) -> AudioInputDevice {
        let kind: AudioInputPortKind = switch port.portType {
        case .builtInMic: .builtInMic
        case .usbAudio: .usbAudio
        case .bluetoothHFP, .bluetoothLE: .bluetooth
        case .headsetMic: .wiredHeadset
        case .lineIn: .lineIn
        default: .other
        }
        return AudioInputDevice(id: port.uid, name: port.portName, kind: kind)
    }

    private func applyCameraHardwareSnapshot(_ snapshot: CameraHardwareSnapshot) {
        supportedResolutions = snapshot.supportedResolutions
        supportedFrameRates = snapshot.supportedFrameRates
        activeResolution = snapshot.activeResolution
        activeFrameRate = snapshot.activeFrameRate
        availableZoomPresets = snapshot.availableZoomPresets
        activeZoomPreset = snapshot.activeZoomPreset
        exposureBiasRange = snapshot.exposureBiasRange
    }

    private func applyAudioRouteSnapshot(_ snapshot: AudioRouteSnapshot) {
        availableAudioInputs = snapshot.availableInputs
        activeAudioInput = snapshot.activeInput
    }

    private func showAudioRouteToast(_ message: String) {
        audioRouteToastMessage = message
        audioToastDismissTask?.cancel()
        audioToastDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(2400))
            guard !Task.isCancelled, let self else { return }
            if self.audioRouteToastMessage == message {
                self.audioRouteToastMessage = nil
            }
        }
    }

    private func showSessionNotice(_ message: String) {
        sessionNoticeMessage = message
        sessionNoticeDismissTask?.cancel()
        sessionNoticeDismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            if self.sessionNoticeMessage == message {
                self.sessionNoticeMessage = nil
            }
        }
    }

    private func evaluateThermalAdvisory() {
        let thermal = ProcessInfo.processInfo.thermalState
        guard (thermal == .serious || thermal == .critical),
              isCameraAvailable,
              activeResolution == .uhd4K,
              activeFrameRate == .fps60 else { return }
        showSessionNotice("Device is warm — consider 1080p or 30 fps for long takes.")
    }

    // MARK: - Static Policy Helpers

    nonisolated static func shouldInstallAudioAnalysisOutput(
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool
    ) -> Bool {
        audioEnabled && audioAnalysisEnabled
    }

    nonisolated static func shouldInstallAudioDataOutput(
        audioEnabled: Bool,
        audioAnalysisEnabled: Bool,
        audioMeteringEnabled: Bool
    ) -> Bool {
        audioEnabled && (audioAnalysisEnabled || audioMeteringEnabled)
    }

    nonisolated static func shouldApplyCaptureRotationImmediately(isRecording: Bool) -> Bool {
        !isRecording
    }

    nonisolated private func applyMovieConnectionSettings(resolution: CaptureResolution) {
        guard let connection = movieOutput.connection(with: .video) else { return }
        if connection.isVideoRotationAngleSupported(captureRotationAngle) {
            connection.videoRotationAngle = captureRotationAngle
        }
        if connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = false
        }
        if connection.isVideoStabilizationSupported {
            let activeFormat = videoInput?.device.activeFormat
            // Prefer .standard stabilization over .cinematic so preview framing
            // stays aligned with 9:16 social safe-zone guides (avoiding cinematic's
            // unpreviewed 10-15% stabilization crop).
            if activeFormat?.isVideoStabilizationModeSupported(.standard) == true {
                connection.preferredVideoStabilizationMode = .standard
            } else if activeFormat?.isVideoStabilizationModeSupported(.auto) == true {
                connection.preferredVideoStabilizationMode = .auto
            } else {
                connection.preferredVideoStabilizationMode = .off
            }
        }
        guard !movieOutput.isRecording else { return }
        if resolution == .uhd4K, movieOutput.availableVideoCodecTypes.contains(.hevc) {
            movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
        } else if resolution == .hd1080 {
            movieOutput.setOutputSettings(nil, for: connection)
        }
    }

    // MARK: - Photos & Persistence

    // Photos invokes both handlers on an arbitrary serial queue. Keep this bridge
    // nonisolated so Swift doesn't attach the app's default MainActor executor.
    nonisolated private static func saveVideoToPhotos(_ url: URL) async throws -> String {
        let status = await photosAddAuthorizationStatus()
        guard status == .authorized || status == .limited else {
            throw CaptureIssue.photosPermissionDenied
        }

        return try await withCheckedThrowingContinuation { continuation in
            let identifier = SavedAssetIdentifier()
            PHPhotoLibrary.shared().performChanges({
                let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
                identifier.value = request?.placeholderForCreatedAsset?.localIdentifier
            }, completionHandler: { success, error in
                if success, let assetIdentifier = identifier.value {
                    continuation.resume(returning: assetIdentifier)
                } else {
                    continuation.resume(
                        throwing: CaptureIssue.saveFailed(
                            error?.localizedDescription ?? "Photos did not save the recording."
                        )
                    )
                }
            })
        }
    }

    nonisolated private static func photosAddAuthorizationStatus() async -> PHAuthorizationStatus {
        let existing = PHPhotoLibrary.authorizationStatus(for: .addOnly)
        guard existing == .notDetermined else { return existing }

        return await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func requestPhotosAddPermission() async -> Bool {
        let status = await Self.photosAddAuthorizationStatus()
        return status == .authorized || status == .limited
    }

    private func persistRecording(at url: URL) async {
        do {
            let thumbnail = await Self.makeVideoThumbnail(at: url)
            let duration = await Self.videoDuration(at: url)
            let assetIdentifier = try await Self.saveVideoToPhotos(url)
            failedRecordingURL = nil
            lastSavedMessage = "Saved to Photos"
            savedRecordingsStore.remember(assetIdentifier: assetIdentifier)
            lastSavedRecording = SavedRecording(
                assetIdentifier: assetIdentifier,
                thumbnail: thumbnail ?? UIImage(systemName: "video.fill") ?? UIImage(),
                createdAt: Date(),
                duration: duration
            )
            try? FileManager.default.removeItem(at: url)
        } catch {
            failedRecordingURL = url
            errorMessage = "\(error.localizedDescription) The recording is kept so you can retry."
        }
        recordingState = .idle
        endBackgroundTask()
    }

    nonisolated private static func makeVideoThumbnail(at url: URL) async -> UIImage? {
        let asset = AVURLAsset(url: url)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 720, height: 720)
        do {
            let (image, _) = try await generator.image(at: CMTime(seconds: 0.1, preferredTimescale: 600))
            return UIImage(cgImage: image)
        } catch {
            return nil
        }
    }

    nonisolated private static func videoDuration(at url: URL) async -> TimeInterval {
        let asset = AVURLAsset(url: url)
        guard let duration = try? await asset.load(.duration), duration.isNumeric else { return 0 }
        return max(0, duration.seconds)
    }

    private func beginBackgroundTaskIfNeeded() {
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "Finish Dante Recording") {
            Task { @MainActor [weak self] in self?.endBackgroundTask() }
        }
    }

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else { return }
        let identifier = backgroundTaskID
        backgroundTaskID = .invalid
        UIApplication.shared.endBackgroundTask(identifier)
    }

    // AVFoundation also completes permission requests on an arbitrary queue.
    // This bridge must not inherit CaptureController's MainActor isolation.
    nonisolated private static func requestCaptureAccess(for mediaType: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: mediaType) {
        case .authorized:
            return true
        case .notDetermined:
            return await withCheckedContinuation { continuation in
                AVCaptureDevice.requestAccess(for: mediaType) { granted in
                    continuation.resume(returning: granted)
                }
            }
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }

    /// Camera types in order of preference. A discovery session returns its
    /// devices in this order, so a wide angle camera wins wherever one exists.
    nonisolated static let preferredCameraDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInWideAngleCamera,
        .builtInUltraWideCamera
    ]

    /// Rear multi-lens discovery preference so pro iPhones/iPads expose seamless
    /// `0.5x / 1x / 2x` optical switching via a virtual multi-camera device.
    nonisolated static let preferredRearCameraDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera,
        .builtInDualWideCamera,
        .builtInDualCamera,
        .builtInWideAngleCamera,
        .builtInUltraWideCamera
    ]

    /// Superset used by `AVCaptureDeviceDirectionCoordinator` on iPhone Duo so
    /// rear multi-lens virtual devices resolve viewer-facing mirroring accurately.
    nonisolated static let directionCoordinatorDeviceTypes: [AVCaptureDevice.DeviceType] = [
        .builtInTripleCamera,
        .builtInDualWideCamera,
        .builtInDualCamera,
        .builtInWideAngleCamera,
        .builtInUltraWideCamera
    ]

    nonisolated private static func cameraDevice(position: AVCaptureDevice.Position) -> AVCaptureDevice? {
        // iPhone Duo's front camera is a virtual device that follows whichever
        // of the inner and outer cameras faces the person. Only a discovery
        // session finds it, because `AVCaptureDevice.default(_:for:position:)`
        // never returns an ultra wide camera.
        let deviceTypes = position == .back ? preferredRearCameraDeviceTypes : preferredCameraDeviceTypes
        return AVCaptureDevice.DiscoverySession(
            deviceTypes: deviceTypes,
            mediaType: .video,
            position: position
        ).devices.first
    }

    nonisolated private static func makePendingRecordingURL() throws -> URL {
        let baseURL = try pendingRecordingsDirectory(createIfNeeded: true)
        return baseURL
            .appendingPathComponent("Dante-\(UUID().uuidString)")
            .appendingPathExtension("mov")
    }

    nonisolated private static func recoverablePendingRecordingURL() -> URL? {
        guard let directory = try? pendingRecordingsDirectory(createIfNeeded: false),
              let candidates = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
                  options: [.skipsHiddenFiles]
              ) else { return nil }

        return candidates
            .filter { url in
                guard url.pathExtension.lowercased() == "mov",
                      let values = try? url.resourceValues(forKeys: [.fileSizeKey]) else { return false }
                return (values.fileSize ?? 0) > 0
            }
            .max { first, second in
                let firstDate = (try? first.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                let secondDate = (try? second.resourceValues(forKeys: [.contentModificationDateKey]))?.contentModificationDate
                    ?? .distantPast
                return firstDate < secondDate
            }
    }

    nonisolated private static func pendingRecordingsDirectory(createIfNeeded: Bool) throws -> URL {
        var directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Pending Recordings", isDirectory: true)
        if createIfNeeded {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            try? directory.setResourceValues(values)
        }
        return directory
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedRecordingTime = 0
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let recordingStartedAt = self.recordingStartedAt else { return }
                self.elapsedRecordingTime = Date().timeIntervalSince(recordingStartedAt)
            }
        }
    }

    private func stopElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = nil
        recordingStartedAt = nil
    }

    // MARK: - Notification Observers

    private func installSessionObservers() {
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.wasInterruptedNotification,
                object: session,
                queue: nil
            ) { [weak self] notification in
                let reasonRaw = notification.userInfo?[AVCaptureSessionInterruptionReasonKey] as? Int
                self?.audioMeterCoalescer.reset()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.isInterrupted = true
                    self.audioMeterStore.reset()
                    self.onInterrupted?()
                    if let reasonRaw, let reason = AVCaptureSession.InterruptionReason(rawValue: reasonRaw) {
                        switch reason {
                        case .videoDeviceNotAvailableDueToSystemPressure:
                            self.showSessionNotice("Camera paused due to system temperature — switch to 1080p/30fps when cool.")
                        case .audioDeviceInUseByAnotherClient:
                            self.showSessionNotice("Microphone is currently in use by another app.")
                        default:
                            break
                        }
                    }
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.interruptionEndedNotification,
                object: session,
                queue: nil
            ) { [weak self] _ in
                guard let self else { return }
                self.sessionQueue.async { [weak self] in
                    guard let self else { return }
                    let audioSnapshot = self.isAudioSessionManagedOnSessionQueue
                        ? self.refreshAndApplyAudioInputRouteOnSessionQueue(
                            preferredUID: self.preferredAudioInputUIDOnSessionQueue,
                            isSessionSetup: false,
                            isNewDeviceAvailable: false,
                            emitToastIfChanged: false
                        )
                        : nil
                    let hardwareStillLocked: Bool = {
                        guard let device = self.videoInput?.device else { return false }
                        let canLockFocus = device.isFocusModeSupported(.continuousAutoFocus)
                            && device.isFocusModeSupported(.locked)
                        let canLockExposure = device.isExposureModeSupported(.continuousAutoExposure)
                            && device.isExposureModeSupported(.locked)
                        guard canLockFocus || canLockExposure else { return false }
                        let focusLocked = !canLockFocus || device.focusMode == .locked
                        let exposureLocked = !canLockExposure || device.exposureMode == .locked
                        return focusLocked && exposureLocked
                    }()
                    if !hardwareStillLocked {
                        self.isFocusExposureLockedOnSessionQueue = false
                    }
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.isInterrupted = false
                        if let audioSnapshot {
                            self.applyAudioRouteSnapshot(audioSnapshot)
                        }
                        if !hardwareStillLocked && self.focusExposureState.isLocked {
                            self.focusExposureState = FocusExposureStateMachine.unlock(
                                state: self.focusExposureState
                            )
                        }
                    }
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureSession.runtimeErrorNotification,
                object: session,
                queue: nil
            ) { [weak self] notification in
                let message = (notification.userInfo?[AVCaptureSessionErrorKey] as? Error)?.localizedDescription
                    ?? "The capture session stopped unexpectedly."
                self?.audioMeterCoalescer.reset()
                Task { @MainActor [weak self] in
                    guard let self else { return }
                    self.audioMeterStore.reset()
                    self.errorMessage = message
                    self.isSessionRunning = self.session.isRunning
                    self.onInterrupted?()
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVCaptureDevice.subjectAreaDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let deviceID = (notification.object as? AVCaptureDevice)?.uniqueID
                guard let self, let deviceID else { return }
                self.sessionQueue.async { [weak self] in
                    guard let self,
                          let device = self.videoInput?.device,
                          device.uniqueID == deviceID,
                          !self.isFocusExposureLockedOnSessionQueue else { return }
                    self.restoreContinuousAutoFocusAndExposure(on: device)
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.focusExposureState = FocusExposureStateMachine.handleSubjectAreaChanged(
                            state: self.focusExposureState
                        )
                    }
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] notification in
                let reasonRaw = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                guard let self else { return }
                self.sessionQueue.async { [weak self] in
                    guard let self, self.isAudioSessionManagedOnSessionQueue else { return }
                    let reason = reasonRaw.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:))
                    let isExternalPlugEvent = reason == .newDeviceAvailable || reason == .oldDeviceUnavailable
                    // Never call setPreferredInput on .override or .categoryChange to avoid route-change loops.
                    let snapshot = self.refreshAndApplyAudioInputRouteOnSessionQueue(
                        preferredUID: self.preferredAudioInputUIDOnSessionQueue,
                        isSessionSetup: false,
                        isNewDeviceAvailable: reason == .newDeviceAvailable,
                        emitToastIfChanged: isExternalPlugEvent
                    )
                    Task { @MainActor [weak self] in
                        guard let self else { return }
                        self.applyAudioRouteSnapshot(snapshot)
                        if isExternalPlugEvent && self.isAudioAnalysisEnabled {
                            self.speechFollower?.handleAudioRouteOrFormatChanged()
                        }
                    }
                }
            }
        )
        notificationTokens.append(
            NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.evaluateThermalAdvisory()
                }
            }
        )
    }

    #if DEBUG
    func applyPreviewFixture(
        resolution: CaptureResolution = .uhd4K,
        frameRate: CaptureFrameRate = .fps60,
        supportedResolutions: [CaptureResolution] = [.hd1080, .uhd4K],
        supportedFrameRates: [CaptureFrameRate] = [.fps24, .fps30, .fps60],
        zoomPresets: [CameraZoomPreset] = [.ultraWide, .wide, .telephoto2x],
        activeZoom: CameraZoomPreset = .wide,
        focusState: FocusExposureState = FocusExposureState(
            normalizedDevicePoint: CGPoint(x: 0.5, y: 0.42),
            previewNormalizedPoint: CGPoint(x: 0.5, y: 0.42),
            isLocked: true,
            exposureBiasEV: 0.3,
            reticleRevision: 1
        ),
        audioInputs: [AudioInputDevice] = [
            AudioInputDevice(id: "preview-usb-dji", name: "DJI Mic 2", kind: .usbAudio),
            AudioInputDevice(id: "preview-builtin", name: "iPhone Microphone", kind: .builtInMic)
        ],
        activeAudio: AudioInputDevice? = AudioInputDevice(id: "preview-usb-dji", name: "DJI Mic 2", kind: .usbAudio),
        meterSnapshot: AudioMeterSnapshot = AudioMeterSnapshot(
            rmsNormalized: 0.68,
            peakHoldNormalized: 0.84,
            peakDecibels: -9.6,
            isClippingLatched: false
        )
    ) {
        self.isCameraAvailable = true
        self.isAudioAvailable = true
        self.isAudioMeteringEnabled = true
        self.isSessionRunning = true
        self.isPhotosAccessReady = true
        self.supportedResolutions = supportedResolutions
        self.supportedFrameRates = supportedFrameRates
        self.activeResolution = resolution
        self.activeFrameRate = frameRate
        self.availableZoomPresets = zoomPresets
        self.activeZoomPreset = activeZoom
        self.focusExposureState = focusState
        self.availableAudioInputs = audioInputs
        self.activeAudioInput = activeAudio
        self.audioMeterStore.update(meterSnapshot)
    }
    #endif
}

extension CaptureController: PromptCaptureControlling {}

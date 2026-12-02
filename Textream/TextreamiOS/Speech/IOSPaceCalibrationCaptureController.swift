//
//  IOSPaceCalibrationCaptureController.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Swift 6 actor-safe voice capture controller for the 30-second personal WPM
//  calibration test (`#38`). Composes the nonisolated CoreAudio/Mutex primitives
//  from `IOSRambleCaptureController`, enforces `#101a` AudioRoutingCoordinator /
//  AudioInputGate / SpeechResourceArbiter isolation, prefers on-device speech
//  recognition when supported, transparently rolls over SFSpeechRecognitionTask
//  across natural pauses > 2s, drains 20 Hz metering from `@MainActor` with zero
//  realtime-thread Task allocations, and guarantees AVAudioSession teardown.
//

@preconcurrency import AVFoundation
import CoreGraphics
import DanteSynthesisKit
import Foundation
import Observation
import os
import Speech
import Synchronization
import UIKit

enum IOSPaceCalibrationCaptureState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case paused
    case finalizing
    case error(String)

    var isRecording: Bool { self == .recording }
    var isStarting: Bool { self == .starting }
    var isPaused: Bool { self == .paused }
    var isFinalizing: Bool { self == .finalizing }

    var isActiveSession: Bool {
        switch self {
        case .starting, .recording, .finalizing:
            return true
        case .idle, .paused, .error:
            return false
        }
    }

    var errorMessage: String? {
        if case .error(let msg) = self { return msg }
        return nil
    }
}

@Observable
@MainActor
final class IOSPaceCalibrationCaptureController {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.playbookmedia.dante",
        category: "IOSPaceCalibrationCapture"
    )
    private static let maxRapidRolloversPerWindow = 4
    private static let rapidRolloverWindowSeconds: TimeInterval = 3.0

    let audioLevels = RambleAudioLevelStore()

    private(set) var state: IOSPaceCalibrationCaptureState = .idle
    private(set) var usesOnDeviceRecognition: Bool = true
    private(set) var permissionSettingsURL: URL?
    private(set) var heardAnyAudio: Bool = false

    var onTranscriptUpdate: ((String, TimeInterval) -> Void)?
    /// Invoked on genuine audio-graph interruptions/route rebuilds to re-anchor both matcher and pacing engine.
    var onPauseInterval: (() -> Void)?
    /// Invoked on silent SFSpeechRecognitionTask rollovers so PromptMatcher re-syncs without clearing PacingCoachEngine's pause timer.
    var onSpeechTaskRollover: (() -> Void)?

    @ObservationIgnored private let audioQueue = DispatchQueue(
        label: "com.dante.calibration.ios.audio",
        qos: .userInitiated
    )
    @ObservationIgnored private let tapBridge = RambleAudioTapBridge()
    @ObservationIgnored private let observerRegistry = RambleObserverRegistry()
    @ObservationIgnored private let engineBox = RambleAudioEngineBox()
    @ObservationIgnored private let audioRoutingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored nonisolated private let inputGate: AudioInputGate
    @ObservationIgnored nonisolated private let resourceArbiter: SpeechResourceArbiter
    @ObservationIgnored nonisolated private let liveASRLeaseBox = Mutex<SpeechResourceLease?>(nil)
    @ObservationIgnored private let idleTimerOwnerID = UUID()

    @ObservationIgnored private var levelDrainTimer: Timer?
    @ObservationIgnored private var finalizeContinuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var finalizeTimeoutTask: Task<Void, Never>?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var currentLocaleIdentifier: String = "en-US"
    @ObservationIgnored private var currentPreferredAudioInputUID: String?
    @ObservationIgnored private var isReconfiguringRoute: Bool = false
    @ObservationIgnored private var rapidRolloverCount: Int = 0
    @ObservationIgnored private var rapidRolloverWindowStart: TimeInterval = 0

    /// Intentionally performs zero AVAudioSession, NotificationCenter, or SFSpeechRecognizer
    /// work in `init()` so Simulator unit tests remain completely isolated.
    init(audioRoutingCoordinator: AudioRoutingCoordinator = .shared) {
        self.audioRoutingCoordinator = audioRoutingCoordinator
        self.inputGate = audioRoutingCoordinator.inputGate
        self.resourceArbiter = audioRoutingCoordinator.resourceArbiter
    }

    static func makeIsolatedForTesting() -> (controller: IOSPaceCalibrationCaptureController, coordinator: AudioRoutingCoordinator) {
        let coordinator = AudioRoutingCoordinator(
            inputGate: AudioInputGate(),
            resourceArbiter: SpeechResourceArbiter()
        )
        return (IOSPaceCalibrationCaptureController(audioRoutingCoordinator: coordinator), coordinator)
    }

    var hasActiveLiveASRLease: Bool {
        liveASRLeaseBox.withLock { $0 != nil }
    }

    nonisolated deinit {
        observerRegistry.removeAll()
        tapBridge.cancelRecognitionTask()
        let leaseToRelease = liveASRLeaseBox.withLock { lease -> SpeechResourceLease? in
            let current = lease
            lease = nil
            return current
        }
        if let leaseToRelease {
            resourceArbiter.releaseLease(leaseToRelease)
        }
        let box = engineBox
        let queue = audioQueue
        queue.async {
            // Stop and clear strictly inside FIFO audioQueue before deactivating AVAudioSession
            // so any previously queued configureAndStart cannot outlive teardown.
            box.stopAndClear()
            if box.takeAudioSessionOwnership() {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
        let ownerID = idleTimerOwnerID
        Task { @MainActor in
            PromptSessionIdleTimerCoordinator.shared.release(owner: ownerID)
        }
    }

    /// Pre-checks whether on-device Apple Speech recognition is available for `localeIdentifier`.
    static func supportsOnDeviceRecognition(localeIdentifier: String) -> Bool {
        SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier))?.supportsOnDeviceRecognition ?? false
    }

    func start(localeIdentifier: String, preferredAudioInputUID: String?) async {
        guard !state.isStarting, !state.isFinalizing else { return }

        // Enforce #101a audio routing & capture isolation fail-closed.
        guard audioRoutingCoordinator.isMicCaptureAllowed,
              !audioRoutingCoordinator.isCaptureRecordingActive else {
            state = .error("Microphone capture is unavailable while another audio or recording session is active.")
            return
        }

        state = .starting
        permissionSettingsURL = nil
        heardAnyAudio = false
        rapidRolloverCount = 0
        rapidRolloverWindowStart = 0
        generation &+= 1
        let startGeneration = generation

        await teardownAudioGraph(notifyOthers: false, deactivateSession: false)
        guard generation == startGeneration else { return }

        audioLevels.reset()
        tapBridge.resetCoalescer()
        currentLocaleIdentifier = localeIdentifier
        currentPreferredAudioInputUID = preferredAudioInputUID

        // 1. Microphone permission
        let micGranted = await Self.requestMicrophonePermission()
        guard generation == startGeneration else { return }
        guard micGranted else {
            permissionSettingsURL = URL(string: UIApplication.openSettingsURLString)
            state = .error("Microphone access is off. Enable Microphone for Dante in iOS Settings to calibrate your pace.")
            return
        }

        // 2. Speech recognition permission
        let speechStatus = await Self.requestSpeechAuthorization()
        guard generation == startGeneration else { return }
        guard speechStatus == .authorized else {
            permissionSettingsURL = URL(string: UIApplication.openSettingsURLString)
            state = .error("Speech Recognition access is off. Enable Speech Recognition for Dante in iOS Settings to calibrate your pace.")
            return
        }

        // 3. Re-verify #101a isolation after permission awaits
        guard audioRoutingCoordinator.isMicCaptureAllowed,
              !audioRoutingCoordinator.isCaptureRecordingActive else {
            state = .error("Microphone capture is paused while another audio or recording session is active.")
            return
        }

        // 4. Recognizer availability (prefer on-device without hard-failing when offline packs are absent)
        guard let activeRecognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) else {
            state = .error("Speech recognition is not supported for \(localeIdentifier).")
            return
        }
        guard activeRecognizer.isAvailable else {
            state = .error("Speech recognition is temporarily unavailable. Check your connection or try again in a moment.")
            return
        }

        let preferOnDevice = activeRecognizer.supportsOnDeviceRecognition
        usesOnDeviceRecognition = preferOnDevice

        acquireLiveASRLeaseIfNeeded()

        // 5. Configure AVAudioSession & start AVAudioEngine on serial audio queue
        let bridge = tapBridge
        let engineStorage = engineBox
        let gate = inputGate
        let preferredUID = preferredAudioInputUID

        let startResult: Result<Void, Error> = await withCheckedContinuation { continuation in
            audioQueue.async {
                do {
                    _ = try engineStorage.configureAndStart(
                        preferredAudioInputUID: preferredUID,
                        bridge: bridge,
                        inputGate: gate,
                        onLevel: nil,
                        onFormatChange: { [weak self] in
                            Task { @MainActor [weak self] in
                                await self?.handleHardwareRouteOrFormatChange()
                            }
                        }
                    )
                    continuation.resume(returning: .success(()))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        guard generation == startGeneration else {
            await teardownAudioGraph(notifyOthers: false, deactivateSession: true)
            releaseLiveASRLease()
            return
        }

        switch startResult {
        case .failure(let error):
            Self.logger.error("Calibration audio engine start failed: code=\((error as NSError).code)")
            await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
            releaseLiveASRLease()
            state = .error("Couldn't start the microphone. Check your audio input and try again.")
            return
        case .success:
            break
        }

        installSystemObservers()
        let taskStarted = startRecognitionTask(
            localeIdentifier: localeIdentifier,
            requiresOnDevice: preferOnDevice,
            for: startGeneration
        )
        guard taskStarted else {
            observerRegistry.removeAll()
            await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
            releaseLiveASRLease()
            state = .error("Couldn't start speech recognition for \(localeIdentifier).")
            return
        }

        PromptSessionIdleTimerCoordinator.shared.acquire(owner: idleTimerOwnerID)
        startLevelDrainTimer()
        state = .recording
    }

    /// Stops capture cleanly with a bounded (<= 700 ms) ASR flush and deactivates AVAudioSession.
    func stopAndFinalize() async {
        if state.isFinalizing { return }
        let wasRecording = state.isRecording
        state = .finalizing
        stopLevelDrainTimer()
        PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwnerID)

        if wasRecording {
            tapBridge.endAudioAndClear()
            await waitForFinalRecognitionResult(timeoutMilliseconds: 700)
        }

        generation &+= 1
        tapBridge.cancelRecognitionTask()
        observerRegistry.removeAll()
        await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
        releaseLiveASRLease()
        audioLevels.reset()
        state = .idle
    }

    /// Immediately cancels capture, tears down AVAudioEngine/AVAudioSession, and releases leases.
    func cancel() async {
        generation &+= 1
        resumeFinalizeWaiterIfNeeded()
        stopLevelDrainTimer()
        PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwnerID)
        tapBridge.cancelRecognitionTask()
        observerRegistry.removeAll()
        await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
        releaseLiveASRLease()
        audioLevels.reset()
        state = .idle
    }

    /// Pauses capture on backgrounding or audio interruption without auto-resuming.
    func pauseForInterruption() async {
        guard state.isRecording || state.isStarting else { return }
        generation &+= 1
        resumeFinalizeWaiterIfNeeded()
        stopLevelDrainTimer()
        PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwnerID)
        onPauseInterval?()
        tapBridge.cancelRecognitionTask()
        observerRegistry.removeAll()
        await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
        releaseLiveASRLease()
        audioLevels.reset()
        state = .paused
    }

    // MARK: - Recognition & Observers

    private func startRecognitionTask(
        localeIdentifier: String,
        requiresOnDevice: Bool,
        for expectedGeneration: UInt64
    ) -> Bool {
        tapBridge.startRecognitionTask(
            localeIdentifier: localeIdentifier,
            requiresOnDeviceRecognition: requiresOnDevice,
            addsPunctuation: false,
            taskHint: .dictation
        ) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal ?? false
            let now = ProcessInfo.processInfo.systemUptime
            let errorCode = (error as NSError?)?.code
            Task { @MainActor [weak self] in
                self?.handleRecognitionCallback(
                    transcript: transcript,
                    isFinal: isFinal,
                    timestamp: now,
                    errorCode: errorCode,
                    generation: expectedGeneration
                )
            }
        }
    }

    private func handleRecognitionCallback(
        transcript: String?,
        isFinal: Bool,
        timestamp: TimeInterval,
        errorCode: Int?,
        generation expectedGeneration: UInt64
    ) {
        guard generation == expectedGeneration else { return }

        if let transcript, !transcript.isEmpty, inputGate.isOpen {
            rapidRolloverCount = 0
            onTranscriptUpdate?(transcript, timestamp)
        }

        if isFinal {
            if state.isFinalizing {
                resumeFinalizeWaiterIfNeeded()
                return
            }
            if state.isRecording {
                performSeamlessSpeechRollover(at: timestamp)
            }
            return
        }

        if let errorCode {
            if state.isFinalizing {
                resumeFinalizeWaiterIfNeeded()
                return
            }
            // Recoverable silence/end-of-utterance/cancellation errors (203/216/301/1110):
            // SFSpeechRecognitionTask is terminal once any error fires, so roll over seamlessly
            // while recording so pauses > 2s never deafen the remaining calibration window.
            let recoverableCodes: Set<Int> = [203, 216, 301, 1110]
            if recoverableCodes.contains(errorCode) {
                if state.isRecording {
                    performSeamlessSpeechRollover(at: timestamp)
                }
                return
            }
            Self.logger.error("Calibration recognition failed: code=\(errorCode)")
            Task { @MainActor [weak self] in
                guard let self, self.generation == expectedGeneration else { return }
                await self.cancel()
                // Only set error if no newer session started while `cancel()` was awaiting audioQueue.
                guard self.generation == expectedGeneration &+ 1 else { return }
                self.state = .error("Speech recognition stopped unexpectedly. Try again in a moment.")
            }
        }
    }

    /// Replaces a terminated `SFSpeechRecognitionTask` while keeping `AVAudioEngine` running
    /// and preserving `PacingCoachEngine`'s pause anchor so pauses > 2s remain excluded accurately.
    private func performSeamlessSpeechRollover(at timestamp: TimeInterval) {
        guard state.isRecording else { return }
        if timestamp - rapidRolloverWindowStart > Self.rapidRolloverWindowSeconds {
            rapidRolloverWindowStart = timestamp
            rapidRolloverCount = 1
        } else {
            rapidRolloverCount += 1
        }
        guard rapidRolloverCount <= Self.maxRapidRolloversPerWindow else {
            Self.logger.error("Calibration recognition exceeded rapid rollover limit.")
            let currentGen = generation
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGen else { return }
                await self.cancel()
                guard self.generation == currentGen &+ 1 else { return }
                self.state = .error("Speech recognition restarted too many times. Try again in a moment.")
            }
            return
        }

        generation &+= 1
        let nextGeneration = generation
        onSpeechTaskRollover?()
        let restarted = startRecognitionTask(
            localeIdentifier: currentLocaleIdentifier,
            requiresOnDevice: usesOnDeviceRecognition,
            for: nextGeneration
        )
        if !restarted {
            Task { @MainActor [weak self] in
                guard let self, self.generation == nextGeneration else { return }
                await self.cancel()
                guard self.generation == nextGeneration &+ 1 else { return }
                self.state = .error("Speech recognition stopped unexpectedly. Try again in a moment.")
            }
        }
    }

    private func installSystemObservers() {
        observerRegistry.install(
            onRouteChange: { [weak self] reason in
                guard IOSRambleCaptureController.shouldRestartEngine(for: reason) else { return }
                Task { @MainActor [weak self] in
                    await self?.handleHardwareRouteOrFormatChange()
                }
            },
            onInterruptionBegan: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.pauseForInterruption()
                }
            },
            onConfigChange: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleHardwareRouteOrFormatChange()
                }
            },
            onMediaReset: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.pauseForInterruption()
                }
            }
        )
    }

    private func handleHardwareRouteOrFormatChange() async {
        guard state.isRecording, !isReconfiguringRoute else { return }

        // Re-verify #101a audio routing isolation fail-closed before touching AVAudioSession/AVAudioEngine.
        guard audioRoutingCoordinator.isMicCaptureAllowed,
              !audioRoutingCoordinator.isCaptureRecordingActive else {
            await pauseForInterruption()
            return
        }

        isReconfiguringRoute = true
        defer { isReconfiguringRoute = false }

        onPauseInterval?()
        // Increment generation BEFORE cancelling the old task so cancellation callbacks
        // from the pre-route-change task are ignored as stale.
        generation &+= 1
        let rebuildGeneration = generation
        let bridge = tapBridge
        let engineStorage = engineBox
        let gate = inputGate
        let preferredUID = currentPreferredAudioInputUID

        bridge.cancelRecognitionTask()

        let restarted: Bool = await withCheckedContinuation { continuation in
            audioQueue.async {
                do {
                    _ = try engineStorage.configureAndStart(
                        preferredAudioInputUID: preferredUID,
                        bridge: bridge,
                        inputGate: gate,
                        onLevel: nil,
                        onFormatChange: { [weak self] in
                            Task { @MainActor [weak self] in
                                await self?.handleHardwareRouteOrFormatChange()
                            }
                        }
                    )
                    continuation.resume(returning: true)
                } catch {
                    continuation.resume(returning: false)
                }
            }
        }

        guard generation == rebuildGeneration, state.isRecording else { return }
        guard audioRoutingCoordinator.isMicCaptureAllowed,
              !audioRoutingCoordinator.isCaptureRecordingActive else {
            await pauseForInterruption()
            return
        }

        if !restarted || !startRecognitionTask(
            localeIdentifier: currentLocaleIdentifier,
            requiresOnDevice: usesOnDeviceRecognition,
            for: rebuildGeneration
        ) {
            await pauseForInterruption()
        }
    }

    // MARK: - 20 Hz MainActor Metering Drain (Zero Realtime Allocations)

    private func startLevelDrainTimer() {
        stopLevelDrainTimer()
        let timer = Timer(timeInterval: 1.0 / 20.0, repeats: true) { [weak self] activeTimer in
            guard let controller = self else {
                activeTimer.invalidate()
                return
            }
            Task { @MainActor in
                guard controller.state.isRecording else { return }
                if let sample = controller.tapBridge.drainPendingLevel() {
                    if !controller.heardAnyAudio, sample.rms > 0.015 {
                        controller.heardAnyAudio = true
                    }
                    controller.audioLevels.push(rms: sample.rms, peak: sample.peak, isClipping: sample.isClipping)
                }
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        levelDrainTimer = timer
    }

    private func stopLevelDrainTimer() {
        levelDrainTimer?.invalidate()
        levelDrainTimer = nil
    }

    // MARK: - Finalization, Leases & Audio Teardown

    private func waitForFinalRecognitionResult(timeoutMilliseconds: Int) async {
        await withCheckedContinuation { continuation in
            finalizeContinuation = continuation
            finalizeTimeoutTask?.cancel()
            finalizeTimeoutTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(timeoutMilliseconds))
                self?.resumeFinalizeWaiterIfNeeded()
            }
        }
    }

    private func resumeFinalizeWaiterIfNeeded() {
        finalizeTimeoutTask?.cancel()
        finalizeTimeoutTask = nil
        if let continuation = finalizeContinuation {
            finalizeContinuation = nil
            continuation.resume()
        }
    }

    private func acquireLiveASRLeaseIfNeeded() {
        let needsLease = liveASRLeaseBox.withLock { $0 == nil }
        guard needsLease else { return }
        guard let acquired = resourceArbiter.acquireLease(
            priority: .liveASR,
            label: "ios-pace-calibration"
        ) else { return }
        let duplicate: SpeechResourceLease? = liveASRLeaseBox.withLock { current in
            if current == nil {
                current = acquired
                return nil
            }
            return acquired
        }
        if let duplicate {
            resourceArbiter.releaseLease(duplicate)
        }
    }

    private func releaseLiveASRLease() {
        let leaseToRelease = liveASRLeaseBox.withLock { current -> SpeechResourceLease? in
            let existing = current
            current = nil
            return existing
        }
        if let leaseToRelease {
            resourceArbiter.releaseLease(leaseToRelease)
        }
    }

    private func teardownAudioGraph(notifyOthers: Bool, deactivateSession: Bool) async {
        let engineStorage = engineBox
        await withCheckedContinuation { continuation in
            audioQueue.async {
                engineStorage.stopAndClear()
                if deactivateSession && engineStorage.takeAudioSessionOwnership() {
                    let options: AVAudioSession.SetActiveOptions = notifyOthers ? .notifyOthersOnDeactivation : []
                    try? AVAudioSession.sharedInstance().setActive(false, options: options)
                }
                continuation.resume()
            }
        }
    }

    private static func requestMicrophonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await withCheckedContinuation { continuation in
                AVAudioApplication.requestRecordPermission { granted in
                    continuation.resume(returning: granted)
                }
            }
        @unknown default:
            return false
        }
    }

    private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        if current != .notDetermined {
            return current
        }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}

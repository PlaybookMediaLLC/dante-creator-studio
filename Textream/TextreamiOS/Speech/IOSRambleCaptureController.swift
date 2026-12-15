//
//  IOSRambleCaptureController.swift
//  Dante for Creators (iOS / iPadOS)
//
//  100% offline on-device voice capture for the Ramble -> Teleprompter Script engine.
//  Uses an isolated AVAudioEngine tap bridge (nonisolated for Swift 6 realtime thread
//  safety), SFSpeechRecognizer with requiresOnDeviceRecognition = true, seamless
//  pause-aware 60s rollovers via RambleTranscriptAccumulator, and guaranteed audio
//  session teardown before PromptSessionView / CaptureController launches.
//

@preconcurrency import AVFoundation
import CoreGraphics
import DanteSynthesisKit
import Foundation
import Observation
import os
import Speech
import Synchronization

// MARK: - Isolated 20 Hz Audio Level Store (Leaf View Subscription)

@Observable
@MainActor
final class RambleAudioLevelStore {
    static let barCount = 32

    private(set) var levels: [CGFloat] = Array(repeating: 0, count: RambleAudioLevelStore.barCount)
    private(set) var peakLevel: CGFloat = 0
    private(set) var isClipping = false

    func push(rms: CGFloat, peak: CGFloat, isClipping: Bool) {
        let scaled = min(1, max(0, rms * 5.0))
        var next = levels
        next.append(scaled)
        if next.count > Self.barCount {
            next.removeFirst(next.count - Self.barCount)
        }
        // Single snapshot publication to avoid double SwiftUI invalidations per tick.
        levels = next
        peakLevel = min(1, max(0, peak))
        self.isClipping = isClipping
    }

    func reset() {
        levels = Array(repeating: 0, count: Self.barCount)
        peakLevel = 0
        isClipping = false
    }
}

// MARK: - Swift 6 Realtime Audio Tap Bridge (Non-MainActor)

/// Holds the active `SFSpeechAudioBufferRecognitionRequest`, recognition task, and
/// hardware format fingerprint behind an `OSAllocatedUnfairLock` (and audio levels
/// behind `Synchronization.Mutex`) so the CoreAudio realtime tap callback never crosses
/// onto `@MainActor` (preventing `_dispatch_assert_queue_fail` under
/// `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`).
nonisolated final class RambleAudioTapBridge: Sendable {
    nonisolated private struct SpeechState {
        var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
        var recognitionTask: SFSpeechRecognitionTask?
        var activeFormatFingerprint: AudioFormatFingerprint?
    }

    nonisolated private struct LevelState: Sendable {
        var maxRMS: CGFloat = 0
        var maxPeak: CGFloat = 0
        var anyClipping = false
        var hasPendingSample = false
        var lastLevelPublishTime: TimeInterval = -TimeInterval.infinity
    }

    private let speechState = OSAllocatedUnfairLock<SpeechState>(uncheckedState: SpeechState())
    private let levelState = Mutex<LevelState>(LevelState())

    private static let levelPublishInterval: TimeInterval = 1.0 / 20.0

    /// Creates, configures, and starts a speech recognition task while storing both
    /// request and task inside the unfair lock so non-Sendable Speech objects never cross domains.
    @discardableResult
    func startRecognitionTask(
        localeIdentifier: String,
        requiresOnDeviceRecognition: Bool = true,
        addsPunctuation: Bool = true,
        taskHint: SFSpeechRecognitionTaskHint = .dictation,
        resultHandler: @escaping @Sendable (SFSpeechRecognitionResult?, Error?) -> Void
    ) -> Bool {
        speechState.withLockUnchecked { s in
            s.recognitionRequest?.endAudio()
            s.recognitionRequest = nil
            s.recognitionTask?.cancel()
            s.recognitionTask = nil
            s.activeFormatFingerprint = nil

            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) else {
                return false
            }
            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            request.requiresOnDeviceRecognition = requiresOnDeviceRecognition
            request.addsPunctuation = addsPunctuation
            request.taskHint = taskHint
            let task = recognizer.recognitionTask(with: request, resultHandler: resultHandler)
            s.recognitionRequest = request
            s.recognitionTask = task
            return true
        }
    }

    /// Signals end-of-audio on the active request while leaving the recognition task
    /// alive so Apple Speech can flush its final punctuation/word revision.
    func endAudioAndClear() {
        speechState.withLockUnchecked { s in
            s.recognitionRequest?.endAudio()
            s.recognitionRequest = nil
            s.activeFormatFingerprint = nil
        }
    }

    /// Immediately ends audio and cancels any active recognition task.
    func cancelRecognitionTask() {
        speechState.withLockUnchecked { s in
            s.recognitionRequest?.endAudio()
            s.recognitionRequest = nil
            s.recognitionTask?.cancel()
            s.recognitionTask = nil
            s.activeFormatFingerprint = nil
        }
    }

    func resetCoalescer() {
        levelState.withLock { s in
            s.maxRMS = 0
            s.maxPeak = 0
            s.anyClipping = false
            s.hasPendingSample = false
            s.lastLevelPublishTime = -TimeInterval.infinity
        }
    }

    /// Appends the audio buffer to the active recognition request and detects
    /// mid-stream sample-rate or channel-count changes (e.g. 48 kHz -> 16 kHz HFP).
    /// Returns `true` if the recognition request must be restarted for a format change.
    func consume(buffer: AVAudioPCMBuffer, incomingFingerprint: AudioFormatFingerprint) -> Bool {
        speechState.withLockUnchecked { s in
            guard let request = s.recognitionRequest else { return false }
            if AudioFormatFingerprint.requiresRestart(
                current: s.activeFormatFingerprint,
                incoming: incomingFingerprint
            ) {
                request.endAudio()
                s.recognitionRequest = nil
                s.activeFormatFingerprint = nil
                return true
            }
            if s.activeFormatFingerprint == nil {
                s.activeFormatFingerprint = incomingFingerprint
            }
            request.append(buffer)
            return false
        }
    }

    func coalescedLevel(
        rms: CGFloat,
        peak: CGFloat,
        isClipping: Bool,
        at timestamp: TimeInterval
    ) -> (rms: CGFloat, peak: CGFloat, isClipping: Bool)? {
        levelState.withLock { s in
            s.maxRMS = max(s.maxRMS, rms)
            s.maxPeak = max(s.maxPeak, peak)
            s.anyClipping = s.anyClipping || isClipping
            guard timestamp - s.lastLevelPublishTime >= Self.levelPublishInterval else { return nil }
            s.lastLevelPublishTime = timestamp
            let result = (rms: s.maxRMS, peak: s.maxPeak, isClipping: s.anyClipping)
            s.maxRMS = 0
            s.maxPeak = 0
            s.anyClipping = false
            return result
        }
    }

    /// Realtime-safe level accumulator drained from `@MainActor` at 20 Hz without spawning
    /// per-tick `Task` allocations on the CoreAudio tap thread.
    func recordLevel(rms: CGFloat, peak: CGFloat, isClipping: Bool) {
        levelState.withLock { s in
            s.maxRMS = max(s.maxRMS, rms)
            s.maxPeak = max(s.maxPeak, peak)
            s.anyClipping = s.anyClipping || isClipping
            s.hasPendingSample = true
        }
    }

    func drainPendingLevel() -> (rms: CGFloat, peak: CGFloat, isClipping: Bool)? {
        levelState.withLock { s in
            guard s.hasPendingSample else { return nil }
            let result = (rms: s.maxRMS, peak: s.maxPeak, isClipping: s.anyClipping)
            s.maxRMS = 0
            s.maxPeak = 0
            s.anyClipping = false
            s.hasPendingSample = false
            return result
        }
    }

    /// Installs the `AVAudioInputNode` tap from a guaranteed `nonisolated` context so
    /// Swift 6 never attaches a `@MainActor` runtime assertion to the CoreAudio callback.
    @discardableResult
    static func installTap(
        on inputNode: AVAudioInputNode,
        bridge: RambleAudioTapBridge,
        inputGate: AudioInputGate? = nil,
        onLevel: (@Sendable (CGFloat, CGFloat, Bool) -> Void)? = nil,
        onFormatChange: @escaping @Sendable () -> Void
    ) -> Bool {
        guard AudioInputFormatValidation.validateCaptureSource(node: inputNode, bus: 0) != nil else {
            return false
        }

        inputNode.removeTap(onBus: 0)
        // Pass format: nil so CoreAudio delivers the hardware's native format
        // without crashing on Bluetooth HFP (16 kHz) or USB-C (48 kHz) routes,
        // invoking installTap directly inside Objective-C @try/@catch (zero Swift
        // frames unwound on NSException).
        do {
            try DanteObjCExceptionCatcher.installTap(
                on: inputNode,
                bus: 0,
                bufferSize: 1024,
                format: nil
            ) { buffer, _ in
                guard buffer.frameLength > 0 else { return }
                if let inputGate, !inputGate.isOpen {
                    bridge.recordLevel(rms: 0, peak: 0, isClipping: false)
                    return
                }
                let fingerprint = AudioFormatFingerprint.from(audioFormat: buffer.format)
                if bridge.consume(buffer: buffer, incomingFingerprint: fingerprint) {
                    onFormatChange()
                    return
                }

                if let meter = AudioSampleLevelMeter.measure(from: buffer) {
                    if let onLevel {
                        let now = ProcessInfo.processInfo.systemUptime
                        if let sample = bridge.coalescedLevel(
                            rms: meter.rmsLinear,
                            peak: meter.peakLinear,
                            isClipping: meter.isClipping,
                            at: now
                        ) {
                            onLevel(sample.rms, sample.peak, sample.isClipping)
                        }
                    } else {
                        bridge.recordLevel(
                            rms: meter.rmsLinear,
                            peak: meter.peakLinear,
                            isClipping: meter.isClipping
                        )
                    }
                }
            }
        } catch {
            inputNode.removeTap(onBus: 0)
            return false
        }
        return true
    }
}

// MARK: - Thread-Safe Observer & Engine Cleanup Boxes

nonisolated final class RambleObserverRegistry: Sendable {
    private let tokens = Mutex<[NSObjectProtocol]>([])

    func install(
        onRouteChange: @escaping @Sendable (AVAudioSession.RouteChangeReason) -> Void,
        onInterruptionBegan: @escaping @Sendable () -> Void,
        onConfigChange: @escaping @Sendable () -> Void,
        onMediaReset: @escaping @Sendable () -> Void
    ) {
        tokens.withLock { current in
            let center = NotificationCenter.default
            for token in current {
                center.removeObserver(token)
            }
            let session = AVAudioSession.sharedInstance()

            let routeToken = center.addObserver(
                forName: AVAudioSession.routeChangeNotification,
                object: session,
                queue: nil
            ) { notification in
                let rawReason = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt
                let reason = rawReason.flatMap(AVAudioSession.RouteChangeReason.init(rawValue:)) ?? .unknown
                onRouteChange(reason)
            }

            let interruptionToken = center.addObserver(
                forName: AVAudioSession.interruptionNotification,
                object: session,
                queue: nil
            ) { notification in
                let rawType = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
                let type = rawType.flatMap(AVAudioSession.InterruptionType.init(rawValue:))
                // Pause on interruption began (phone call / Siri / alarm); never auto-resume on ended.
                guard type == .began else { return }
                onInterruptionBegan()
            }

            let configChangeToken = center.addObserver(
                forName: .AVAudioEngineConfigurationChange,
                object: nil,
                queue: nil
            ) { _ in
                onConfigChange()
            }

            let mediaResetToken = center.addObserver(
                forName: AVAudioSession.mediaServicesWereResetNotification,
                object: session,
                queue: nil
            ) { _ in
                onMediaReset()
            }

            current = [routeToken, interruptionToken, configChangeToken, mediaResetToken]
        }
    }

    func removeAll() {
        tokens.withLock { current in
            let center = NotificationCenter.default
            for token in current {
                center.removeObserver(token)
            }
            current.removeAll()
        }
    }
}

nonisolated final class RambleAudioEngineBox: Sendable {
    nonisolated private struct State {
        var engine: AVAudioEngine?
        var ownsActiveAudioSession = false
    }

    private let state = Mutex<State>(State())

    func configureAndStart(
        preferredAudioInputUID: String?,
        bridge: RambleAudioTapBridge,
        inputGate: AudioInputGate? = nil,
        onLevel: (@Sendable (CGFloat, CGFloat, Bool) -> Void)? = nil,
        onFormatChange: @escaping @Sendable () -> Void
    ) throws -> String? {
        let session = AVAudioSession.sharedInstance()

        do {
            try session.setCategory(.record, mode: .measurement, options: [.allowBluetoothHFP])
        } catch {
            try session.setCategory(.record, mode: .measurement, options: [])
        }

        if let preferredUID = preferredAudioInputUID,
           !preferredUID.isEmpty,
           let matchedPort = session.availableInputs?.first(where: { $0.uid == preferredUID }) {
            try? session.setPreferredInput(matchedPort)
        }

        try session.setActive(true)
        state.withLock { $0.ownsActiveAudioSession = true }

        // Bounded settle retries (up to 3 attempts, 200 ms apart) absorb transient
        // Bluetooth HFP / CoreAudio HAL transitions immediately after setActive(true).
        let maxAttempts = 3
        var lastStartError: Error?
        for attempt in 1...maxAttempts {
            do {
                try state.withLock { s in
                    if let previous = s.engine {
                        previous.inputNode.removeTap(onBus: 0)
                        previous.stop()
                        previous.reset()
                        s.engine = nil
                    }

                    let engine = AVAudioEngine()
                    let inputNode = engine.inputNode
                    guard RambleAudioTapBridge.installTap(
                        on: inputNode,
                        bridge: bridge,
                        inputGate: inputGate,
                        onLevel: onLevel,
                        onFormatChange: onFormatChange
                    ) else {
                        throw NSError(
                            domain: "com.dante.ramble.audio",
                            code: 1,
                            userInfo: [NSLocalizedDescriptionKey: "Microphone input is switching or returned an invalid audio format."]
                        )
                    }

                    engine.prepare()
                    try engine.start()
                    s.engine = engine
                }
                lastStartError = nil
                break
            } catch {
                lastStartError = error
                if attempt < maxAttempts {
                    Thread.sleep(forTimeInterval: 0.2)
                }
            }
        }
        if let lastStartError {
            throw lastStartError
        }
        return session.currentRoute.inputs.first?.portName
    }

    func stopAndClear() {
        state.withLock { s in
            if let current = s.engine {
                current.inputNode.removeTap(onBus: 0)
                current.stop()
                current.reset()
                s.engine = nil
            }
        }
    }

    func takeAudioSessionOwnership() -> Bool {
        state.withLock { s in
            let owned = s.ownsActiveAudioSession
            s.ownsActiveAudioSession = false
            return owned
        }
    }
}

// MARK: - Capture State & Controller

enum IOSRambleCaptureState: Equatable, Sendable {
    case idle
    case starting
    case recording
    case paused
    case finalizing
    case error(String)

    var isRecording: Bool { self == .recording }
    var isPaused: Bool { self == .paused }
    var isFinalizing: Bool { self == .finalizing }
    var isStarting: Bool { self == .starting }
    var isActiveSession: Bool {
        switch self {
        case .starting, .recording, .paused, .finalizing:
            return true
        case .idle, .error:
            return false
        }
    }

    var errorMessage: String? {
        if case .error(let message) = self { return message }
        return nil
    }
}

@Observable
@MainActor
final class IOSRambleCaptureController {
    private static let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? "com.playbookmedia.dante",
        category: "IOSRambleCapture"
    )

    let audioLevels = RambleAudioLevelStore()

    private(set) var state: IOSRambleCaptureState = .idle
    private(set) var liveTranscript: String = ""
    private(set) var displayedElapsedSeconds: Int = 0
    private(set) var activeInputName: String?

    var isRecording: Bool { state.isRecording }
    var isPaused: Bool { state.isPaused }
    var isFinalizing: Bool { state.isFinalizing }
    var isStarting: Bool { state.isStarting }
    var errorMessage: String? { state.errorMessage }

    @ObservationIgnored private let audioQueue = DispatchQueue(
        label: "com.dante.ramble.ios.audio",
        qos: .userInitiated
    )
    @ObservationIgnored private let tapBridge = RambleAudioTapBridge()
    @ObservationIgnored private let observerRegistry = RambleObserverRegistry()
    @ObservationIgnored private let engineBox = RambleAudioEngineBox()
    @ObservationIgnored private let idleTimerOwnerID = UUID()

    @ObservationIgnored private var accumulator = RambleTranscriptAccumulator()
    @ObservationIgnored private var restartPolicy = RecognitionRestartPolicy()
    @ObservationIgnored private var rolloverTimer: Timer?
    @ObservationIgnored private var elapsedTimer: Timer?
    @ObservationIgnored private var segmentStartedAt: TimeInterval?
    @ObservationIgnored private var accumulatedElapsedBeforeSegment: TimeInterval = 0
    @ObservationIgnored private var lastRolloverAt: TimeInterval = -TimeInterval.infinity
    @ObservationIgnored private var currentLocaleIdentifier: String = "en-US"
    @ObservationIgnored private var currentPreferredAudioInputUID: String?
    @ObservationIgnored private var generation: UInt64 = 0
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var finalizeContinuation: CheckedContinuation<Void, Never>?
    @ObservationIgnored private var finalizeTimeoutTask: Task<Void, Never>?

    /// Intentionally performs zero `AVAudioSession`, `NotificationCenter`, or
    /// `SFSpeechRecognizer` work in `init()` so Simulator unit tests remain isolated.
    init() {}

    nonisolated deinit {
        observerRegistry.removeAll()
        tapBridge.cancelRecognitionTask()
        engineBox.stopAndClear()
        let ownerID = idleTimerOwnerID
        Task { @MainActor in
            PromptSessionIdleTimerCoordinator.shared.release(owner: ownerID)
        }
    }

    // MARK: - Testable Route-Change Filter

    /// Only hardware route/topology changes warrant an `AVAudioEngine` restart.
    /// Category changes and overrides are triggered by our own session configuration.
    nonisolated static func shouldRestartEngine(for reason: AVAudioSession.RouteChangeReason) -> Bool {
        switch reason {
        case .newDeviceAvailable,
             .oldDeviceUnavailable,
             .routeConfigurationChange,
             .wakeFromSleep:
            return true
        case .unknown,
             .categoryChange,
             .override,
             .noSuitableRouteForCategory:
            return false
        @unknown default:
            return false
        }
    }

    /// Checks whether on-device speech recognition is available for `localeIdentifier`.
    static func supportsOnDeviceRecognition(localeIdentifier: String) -> Bool {
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: localeIdentifier)) else {
            return false
        }
        return recognizer.supportsOnDeviceRecognition
    }

    // MARK: - Recording Lifecycle

    /// Begins a fresh offline voice ramble session.
    func start(localeIdentifier: String, preferredAudioInputUID: String?) async {
        guard !state.isStarting, !state.isFinalizing else { return }

        // Transition state & generation synchronously BEFORE any await to block re-entrancy.
        state = .starting
        generation &+= 1
        let startGeneration = generation

        await teardownAudioGraph(notifyOthers: false, deactivateSession: false)
        guard generation == startGeneration else { return }

        accumulator.reset()
        liveTranscript = ""
        displayedElapsedSeconds = 0
        accumulatedElapsedBeforeSegment = 0
        segmentStartedAt = nil
        lastRolloverAt = -TimeInterval.infinity
        audioLevels.reset()
        retryCount = 0
        currentLocaleIdentifier = localeIdentifier
        currentPreferredAudioInputUID = preferredAudioInputUID

        await startOrResumeInternal(isResume: false)
    }

    /// Resumes a paused ramble without losing prior transcript segments or elapsed time.
    func resume() async {
        guard state.isPaused else { return }
        retryCount = 0
        await startOrResumeInternal(isResume: true)
    }

    /// Pauses recording cleanly: commits the active transcript, stops the engine, and
    /// releases the audio session & idle timer without discarding accumulated speech.
    func pause() async {
        guard state.isRecording || state.isStarting else { return }
        generation &+= 1
        commitElapsedSegment()
        stopTimers()
        releaseIdleTimer()

        accumulator.beginSegment(overlapping: false)
        liveTranscript = accumulator.text

        cancelRecognitionTaskOnly()
        await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
        audioLevels.reset()
        state = .paused
    }

    /// Stops recording, gives the on-device recognizer up to 600ms to deliver its final
    /// punctuation/word revision, tears down `AVAudioEngine` and `AVAudioSession` on the
    /// serial audio queue, and returns the finalized raw transcript.
    func stopAndFinalize(notifyOthers: Bool = true) async -> String {
        if state.isFinalizing {
            return accumulator.text
        }

        let wasRecording = state.isRecording
        state = .finalizing
        commitElapsedSegment()
        stopTimers()
        releaseIdleTimer()

        if wasRecording {
            // Stop feeding new mic frames immediately so the recognizer can flush
            // trailing words and deliver its `isFinal == true` result.
            tapBridge.endAudioAndClear()
            await waitForFinalRecognitionResult(timeoutMilliseconds: 600)
        }

        generation &+= 1
        accumulator.beginSegment(overlapping: false)
        liveTranscript = accumulator.text

        cancelRecognitionTaskOnly()
        observerRegistry.removeAll()
        await teardownAudioGraph(notifyOthers: notifyOthers, deactivateSession: true)
        audioLevels.reset()
        state = .idle
        return accumulator.text
    }

    /// Immediately cancels capture without waiting for finalization.
    func cancel() async {
        generation &+= 1
        resumeFinalizeWaiterIfNeeded()
        stopTimers()
        releaseIdleTimer()
        cancelRecognitionTaskOnly()
        observerRegistry.removeAll()
        await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
        audioLevels.reset()
        state = .idle
    }

    /// Resets both active capture and any accumulated transcript for a fresh take.
    func reset() async {
        await cancel()
        accumulator.reset()
        liveTranscript = ""
        displayedElapsedSeconds = 0
        accumulatedElapsedBeforeSegment = 0
        segmentStartedAt = nil
        lastRolloverAt = -TimeInterval.infinity
        activeInputName = nil
    }

    // MARK: - Internal Engine & Recognition Orchestration

    private func startOrResumeInternal(isResume: Bool) async {
        state = .starting
        generation &+= 1
        let startGeneration = generation

        // 1. Microphone permission
        let micGranted = await Self.requestMicrophonePermission()
        guard generation == startGeneration else { return }
        guard micGranted else {
            state = .error("Microphone access is off. Enable Microphone for Dante in iOS Settings to record a ramble.")
            return
        }

        // 2. Speech recognition permission
        let speechStatus = await Self.requestSpeechAuthorization()
        guard generation == startGeneration else { return }
        guard speechStatus == .authorized else {
            state = .error("Speech Recognition access is required for offline ramble transcription. Enable it in iOS Settings.")
            return
        }

        // 3. Offline on-device recognizer check (AC-4 fail-fast)
        let locale = Locale(identifier: currentLocaleIdentifier)
        guard let activeRecognizer = SFSpeechRecognizer(locale: locale) else {
            state = .error("Speech recognition is not supported for \(currentLocaleIdentifier).")
            return
        }
        guard activeRecognizer.supportsOnDeviceRecognition else {
            state = .error(
                "Offline on-device speech recognition isn't downloaded for \(currentLocaleIdentifier) yet. Download the language in iOS Settings › General › Keyboard › Dictation Languages, or switch to an offline-ready language."
            )
            return
        }
        guard activeRecognizer.isAvailable else {
            state = .error("On-device speech recognizer is temporarily unavailable. Try again in a moment.")
            return
        }

        // 4. Configure AVAudioSession & start AVAudioEngine on the serial audio queue
        let preferredUID = currentPreferredAudioInputUID
        let bridge = tapBridge
        let engineStorage = engineBox
        let startResult: Result<String?, Error> = await withCheckedContinuation { continuation in
            audioQueue.async {
                do {
                    let inputName = try engineStorage.configureAndStart(
                        preferredAudioInputUID: preferredUID,
                        bridge: bridge,
                        onLevel: { [weak self] rms, peak, isClipping in
                            Task { @MainActor [weak self] in
                                self?.handleAudioLevel(rms: rms, peak: peak, isClipping: isClipping)
                            }
                        },
                        onFormatChange: { [weak self] in
                            Task { @MainActor [weak self] in
                                await self?.handleHardwareRouteOrFormatChange()
                            }
                        }
                    )
                    continuation.resume(returning: .success(inputName))
                } catch {
                    continuation.resume(returning: .failure(error))
                }
            }
        }

        guard generation == startGeneration else {
            await teardownAudioGraph(notifyOthers: false, deactivateSession: true)
            return
        }

        switch startResult {
        case .failure(let error):
            Self.logger.error("Failed to start iOS ramble audio engine: \(error.localizedDescription, privacy: .public)")
            await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
            state = .error("Could not start microphone capture: \(error.localizedDescription)")
            return
        case .success(let inputName):
            activeInputName = inputName
        }

        // 5. Register interruption / route / engine observers
        installAudioSessionObservers()

        // 6. Start recognition task & timers
        if !isResume {
            accumulator.reset()
        }
        beginRecognitionTask()
        segmentStartedAt = ProcessInfo.processInfo.systemUptime
        startElapsedTimer()
        acquireIdleTimer()
        state = .recording
    }

    private func beginRecognitionTask() {
        cancelRecognitionTaskOnly()

        generation &+= 1
        let taskGeneration = generation

        restartPolicy.sessionStarted(at: ProcessInfo.processInfo.systemUptime)
        scheduleRolloverBackstopTimer(expectedGeneration: taskGeneration)

        let started = tapBridge.startRecognitionTask(localeIdentifier: currentLocaleIdentifier) { [weak self] result, error in
            // Extract only Sendable value types before hopping onto @MainActor.
            let formattedText = result?.bestTranscription.formattedString
            let audioRange: ClosedRange<TimeInterval>? = {
                guard let segments = result?.bestTranscription.segments,
                      let first = segments.first,
                      let last = segments.last else {
                    return nil
                }
                let start = first.timestamp
                let end = max(start, last.timestamp + last.duration)
                return start...end
            }()
            let isFinal = result?.isFinal == true
            let nsError = error as NSError?
            let errorCode = nsError?.code
            let errorDescription = nsError?.localizedDescription

            Task { @MainActor [weak self] in
                guard let self else { return }
                self.handleRecognitionCallback(
                    generation: taskGeneration,
                    transcript: formattedText,
                    audioRange: audioRange,
                    isFinal: isFinal,
                    errorCode: errorCode,
                    errorDescription: errorDescription
                )
            }
        }
        if !started {
            Self.logger.error("Failed to initialize on-device SFSpeechRecognizer for locale \(self.currentLocaleIdentifier, privacy: .public)")
            let localeID = currentLocaleIdentifier
            Task { @MainActor [weak self] in
                await self?.failSession(message: "Speech recognition is not supported for \(localeID).")
            }
        }
    }

    private func handleRecognitionCallback(
        generation callbackGeneration: UInt64,
        transcript: String?,
        audioRange: ClosedRange<TimeInterval>?,
        isFinal: Bool,
        errorCode: Int?,
        errorDescription: String?
    ) {
        guard callbackGeneration == generation else { return }

        if let transcript {
            retryCount = 0
            accumulator.updateApple(transcript, audioRange: audioRange)
            liveTranscript = accumulator.text
        }

        if state.isFinalizing {
            if isFinal || errorCode != nil {
                resumeFinalizeWaiterIfNeeded()
            }
            return
        }

        guard state.isRecording else { return }

        if let errorCode {
            // Expected Apple Speech end-of-utterance / timeout / cancelled codes during rollover.
            let isExpectedRolloverCode = errorCode == 1110 || errorCode == 216 || errorCode == 203 || errorCode == 301
            let now = ProcessInfo.processInfo.systemUptime
            let isRapidRepeat = (now - lastRolloverAt) < 1.0
            if isExpectedRolloverCode && !isRapidRepeat {
                retryCount = 0
                lastRolloverAt = now
                performSeamlessRollover()
            } else if retryCount < 4 {
                retryCount += 1
                lastRolloverAt = now
                Self.logger.warning("On-device speech task error code \(errorCode, privacy: .public); retrying (\(self.retryCount, privacy: .public))")
                performSeamlessRollover()
            } else {
                let message = errorDescription ?? "On-device speech recognition stopped unexpectedly."
                Task { @MainActor [weak self] in
                    await self?.failSession(message: message)
                }
            }
        } else if isFinal {
            retryCount = 0
            lastRolloverAt = ProcessInfo.processInfo.systemUptime
            performSeamlessRollover()
        }
    }

    private func performSeamlessRollover() {
        guard state.isRecording else { return }
        accumulator.beginSegment(overlapping: true)
        liveTranscript = accumulator.text
        beginRecognitionTask()
    }

    private func handleAudioLevel(rms: CGFloat, peak: CGFloat, isClipping: Bool) {
        guard state.isRecording else { return }
        audioLevels.push(rms: rms, peak: peak, isClipping: isClipping)

        // Scale RMS by 5x to match RecognitionRestartPolicy calibration (quietLevel = 0.012).
        let scaledLevel = min(1, max(0, rms * 5.0))
        let now = ProcessInfo.processInfo.systemUptime
        if restartPolicy.shouldRestart(level: scaledLevel, at: now) {
            performSeamlessRollover()
        }
    }

    private func handleHardwareRouteOrFormatChange() async {
        guard state.isRecording else { return }
        Self.logger.info("Audio route or hardware format changed during ramble; rebuilding capture graph")
        // Transition state, bump generation, and commit elapsed time BEFORE any await
        // so back-to-back routeChange + configurationChange events cannot re-enter.
        state = .starting
        generation &+= 1
        let routeGeneration = generation
        commitElapsedSegment()
        stopTimers()

        accumulator.beginSegment(overlapping: true)
        liveTranscript = accumulator.text
        cancelRecognitionTaskOnly()
        await teardownAudioGraph(notifyOthers: false, deactivateSession: false)
        guard generation == routeGeneration else { return }
        await startOrResumeInternal(isResume: true)
    }

    private func failSession(message: String) async {
        generation &+= 1
        commitElapsedSegment()
        stopTimers()
        releaseIdleTimer()
        accumulator.beginSegment(overlapping: false)
        liveTranscript = accumulator.text
        cancelRecognitionTaskOnly()
        observerRegistry.removeAll()
        await teardownAudioGraph(notifyOthers: true, deactivateSession: true)
        audioLevels.reset()
        state = .error(message)
    }

    // MARK: - Finalization Waiter

    private func waitForFinalRecognitionResult(timeoutMilliseconds: Int) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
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

    // MARK: - Timers & Idle Sleep Coordinator

    private func scheduleRolloverBackstopTimer(expectedGeneration: UInt64) {
        rolloverTimer?.invalidate()
        rolloverTimer = Timer.scheduledTimer(withTimeInterval: 58.0, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.isRecording, self.generation == expectedGeneration else { return }
                self.performSeamlessRollover()
            }
        }
    }

    private func startElapsedTimer() {
        elapsedTimer?.invalidate()
        elapsedTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.state.isRecording, let startedAt = self.segmentStartedAt else { return }
                let total = self.accumulatedElapsedBeforeSegment + max(0, ProcessInfo.processInfo.systemUptime - startedAt)
                let wholeSeconds = max(0, Int(total.rounded(.down)))
                if self.displayedElapsedSeconds != wholeSeconds {
                    self.displayedElapsedSeconds = wholeSeconds
                }
            }
        }
    }

    private func commitElapsedSegment() {
        if let startedAt = segmentStartedAt {
            accumulatedElapsedBeforeSegment += max(0, ProcessInfo.processInfo.systemUptime - startedAt)
            displayedElapsedSeconds = max(0, Int(accumulatedElapsedBeforeSegment.rounded(.down)))
            segmentStartedAt = nil
        }
    }

    private func stopTimers() {
        rolloverTimer?.invalidate()
        rolloverTimer = nil
        elapsedTimer?.invalidate()
        elapsedTimer = nil
    }

    private func acquireIdleTimer() {
        PromptSessionIdleTimerCoordinator.shared.acquire(owner: idleTimerOwnerID)
    }

    private func releaseIdleTimer() {
        PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwnerID)
    }

    // MARK: - Observers

    private func installAudioSessionObservers() {
        observerRegistry.install(
            onRouteChange: { [weak self] reason in
                guard Self.shouldRestartEngine(for: reason) else { return }
                Task { @MainActor [weak self] in
                    await self?.handleHardwareRouteOrFormatChange()
                }
            },
            onInterruptionBegan: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.pause()
                }
            },
            onConfigChange: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.handleHardwareRouteOrFormatChange()
                }
            },
            onMediaReset: { [weak self] in
                Task { @MainActor [weak self] in
                    await self?.failSession(message: "Audio services reset by iOS. Tap Resume to continue your ramble.")
                }
            }
        )
    }

    // MARK: - Audio Graph Lifecycle (Serial audioQueue)

    private func cancelRecognitionTaskOnly() {
        rolloverTimer?.invalidate()
        rolloverTimer = nil
        tapBridge.cancelRecognitionTask()
    }

    private func teardownAudioGraph(notifyOthers: Bool, deactivateSession: Bool) async {
        let engineStorage = engineBox
        let bridge = tapBridge
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            audioQueue.async {
                bridge.cancelRecognitionTask()
                bridge.resetCoalescer()
                engineStorage.stopAndClear()
                if deactivateSession && engineStorage.takeAudioSessionOwnership() {
                    let options: AVAudioSession.SetActiveOptions = notifyOthers ? .notifyOthersOnDeactivation : []
                    try? AVAudioSession.sharedInstance().setActive(false, options: options)
                }
                continuation.resume()
            }
        }
    }

    // MARK: - Nonisolated Authorization Bridges

    nonisolated private static func requestMicrophonePermission() async -> Bool {
        let current = AVAudioApplication.shared.recordPermission
        switch current {
        case .granted:
            return true
        case .denied:
            return false
        case .undetermined:
            return await AVAudioApplication.requestRecordPermission()
        @unknown default:
            return false
        }
    }

    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}

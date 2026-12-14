//
//  RecordingCueScheduler.swift
//  Dante for Creators
//
//  Fixed-format (48 kHz mono Float32) private recording cue scheduler (`#101a`).
//  - Connects `AVAudioPlayerNode -> mainMixerNode` once at fixed 48 kHz mono Float32.
//  - On macOS, binds `audioEngine.outputNode.audioUnit` explicitly via
//    `kAudioOutputUnitProperty_CurrentDevice` to the verified secondary headphone `AudioDeviceID`
//    (failing closed to visual banner if binding fails or the device is default/disconnected).
//  - Re-verifies route eligibility immediately before playback (eliminating async TOCTOU).
//  - Pre-renders static cues before recording starts; never runs Kokoro Core ML during capture.
//  - Dynamic producer cues (`<= 120` chars) route strictly to lightweight `AppleSpeechEngine`
//    on a `.utility` queue with `<= 1.5 s` timeout, thermal guard, coalescing, quiet period,
//    instant mute, and visual banner fallback.
//

@preconcurrency import AVFoundation
import DanteSynthesisKit
import Foundation
import Observation
import os

#if os(macOS)
import AudioToolbox
import CoreAudio
#endif

nonisolated enum RecordingCuePriority: Int, Comparable, Codable, Hashable, Sendable {
    case pacingReminder = 10
    case earpieceLine = 20
    case retakeReplay = 40
    case directorCue = 60
    case countdown = 80
    case emergencyStop = 100

    static func < (lhs: RecordingCuePriority, rhs: RecordingCuePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }
}

nonisolated struct RecordingCueItem: Identifiable, Equatable, Sendable {
    let id: UUID
    let priority: RecordingCuePriority
    let spokenText: String
    let isPreRenderedStaticKey: String?
    let enqueuedAt: Date

    init(
        id: UUID = UUID(),
        priority: RecordingCuePriority,
        spokenText: String,
        isPreRenderedStaticKey: String? = nil,
        enqueuedAt: Date = Date()
    ) {
        self.id = id
        self.priority = priority
        self.spokenText = spokenText
        self.isPreRenderedStaticKey = isPreRenderedStaticKey
        self.enqueuedAt = enqueuedAt
    }
}

@Observable
@MainActor
final class RecordingCueScheduler {
    static let shared = RecordingCueScheduler()

    static let canonicalSampleRateHz: Double = 48_000
    static let dynamicCueTimeoutSeconds: TimeInterval = 1.5
    static let defaultQuietPeriodSeconds: TimeInterval = 2.0

    private(set) var isMuted: Bool = false
    private(set) var isPlayingCue: Bool = false
    private(set) var activeCuePriority: RecordingCuePriority?
    private(set) var lastVisualFallbackBanner: String?

    var quietPeriodSeconds: TimeInterval = RecordingCueScheduler.defaultQuietPeriodSeconds
    var enabledPriorities: Set<RecordingCuePriority> = [
        .emergencyStop, .countdown, .directorCue, .retakeReplay, .earpieceLine, .pacingReminder,
    ]

    /// Invoked whenever a cue cannot be spoken (muted, route blocked, thermal high, timeout)
    /// so the UI displays a crisp visual cue banner without touching recording capture.
    @ObservationIgnored var onVisualCueFallback: (@MainActor (String) -> Void)?

    /// Swift 6 Sendable teardown state so `deinit` never reads `@MainActor`-isolated stored properties directly.
    private nonisolated struct TeardownHandles: Sendable {
        let routingCoordinator: AudioRoutingCoordinator
        var emergencyHaltToken: UUID?
        var activeDynamicTask: Task<Void, Never>?
    }

    @ObservationIgnored private let teardownLock: OSAllocatedUnfairLock<TeardownHandles>
    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let appleSpeechEngine: AppleSpeechEngine
    @ObservationIgnored private var audioEngine: AVAudioEngine?
    @ObservationIgnored private let playerNode = AVAudioPlayerNode()
    @ObservationIgnored private let canonicalFormat: AVAudioFormat
    @ObservationIgnored private var isGraphPrepared = false
    @ObservationIgnored private var boundMacOSDeviceID: UInt32 = 0
    @ObservationIgnored private var preRenderedBuffers: [String: AVAudioPCMBuffer] = [:]
    @ObservationIgnored private var pendingQueue: [RecordingCueItem] = []
    @ObservationIgnored private var lastCueFinishedAt: Date = .distantPast
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var activeDynamicTask: Task<Void, Never>?
    @ObservationIgnored private var activeDynamicRequestID: UUID?
    @ObservationIgnored private var emergencyHaltToken: UUID?

    init(
        routingCoordinator: AudioRoutingCoordinator? = nil,
        appleSpeechEngine: AppleSpeechEngine = AppleSpeechEngine(renderTimeoutSeconds: 1.5)
    ) {
        let resolvedCoordinator = routingCoordinator ?? .shared
        self.routingCoordinator = resolvedCoordinator
        self.appleSpeechEngine = appleSpeechEngine
        self.teardownLock = OSAllocatedUnfairLock(
            initialState: TeardownHandles(
                routingCoordinator: resolvedCoordinator,
                emergencyHaltToken: nil,
                activeDynamicTask: nil
            )
        )
        self.canonicalFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.canonicalSampleRateHz,
            channels: 1,
            interleaved: false
        )!
        let token = resolvedCoordinator.registerEmergencyHaltHandler { [weak self] reason in
            self?.haltImmediately(reason: reason)
        }
        self.emergencyHaltToken = token
        self.teardownLock.withLock { $0.emergencyHaltToken = token }
    }

    deinit {
        let (coord, token, task) = teardownLock.withLock { handles -> (AudioRoutingCoordinator, UUID?, Task<Void, Never>?) in
            let t = handles.emergencyHaltToken
            let activeTask = handles.activeDynamicTask
            handles.emergencyHaltToken = nil
            handles.activeDynamicTask = nil
            return (handles.routingCoordinator, t, activeTask)
        }
        task?.cancel()
        if let token {
            Task { @MainActor in
                coord.unregisterEmergencyHaltHandler(token)
            }
        }
    }

    /// Halts any active cues and unregisters this scheduler's emergency-halt handler from `AudioRoutingCoordinator`.
    func teardown() {
        haltImmediately()
        let token = teardownLock.withLock { handles -> UUID? in
            let t = handles.emergencyHaltToken
            handles.emergencyHaltToken = nil
            return t
        }
        emergencyHaltToken = nil
        if let token {
            routingCoordinator.unregisterEmergencyHaltHandler(token)
        }
    }

    /// Connects `playerNode -> mainMixerNode` once at fixed 48 kHz mono Float32 before capture starts.
    func prepareFixedFormatGraphIfNeeded() {
        guard !isGraphPrepared else { return }
        let engine = audioEngine ?? AVAudioEngine()
        audioEngine = engine
        engine.attach(playerNode)
        engine.connect(playerNode, to: engine.mainMixerNode, format: canonicalFormat)
        engine.prepare()
        isGraphPrepared = true
    }

    /// Pre-renders static cues before recording starts so live capture never allocates Core ML graphs.
    func preRenderStaticCue(key: String, samples: [Float], sourceSampleRateHz: Double) {
        guard let buffer = convertToCanonicalBuffer(samples: samples, sourceSampleRateHz: sourceSampleRateHz) else {
            return
        }
        preRenderedBuffers[key] = buffer
    }

    /// Instant mute & immediate stop of any active cue.
    func setMuted(_ muted: Bool) {
        isMuted = muted
        if muted {
            haltImmediately(reason: "Private cues muted")
        }
    }

    func haltImmediately(reason: String? = nil) {
        playbackGeneration &+= 1
        if let reqID = activeDynamicRequestID {
            activeDynamicRequestID = nil
            appleSpeechEngine.cancel(requestID: reqID)
        }
        activeDynamicTask?.cancel()
        activeDynamicTask = nil
        teardownLock.withLock { $0.activeDynamicTask = nil }
        pendingQueue.removeAll()
        if isGraphPrepared, playerNode.isPlaying {
            playerNode.stop()
        }
        if let audioEngine, audioEngine.isRunning {
            audioEngine.pause()
        }
        isPlayingCue = false
        activeCuePriority = nil
        if let reason, !reason.isEmpty {
            lastVisualFallbackBanner = reason
        }
    }

    /// Enqueues a cue subject to strict `#101a` route verification, priority preemption,
    /// coalescing (max queue depth 1 per priority), and quiet period enforcement.
    func enqueue(_ item: RecordingCueItem) {
        guard enabledPriorities.contains(item.priority) else { return }

        if isMuted {
            emitVisualFallback(item.spokenText)
            return
        }

        let routeDecision = routingCoordinator.evaluatePrivateCueEligibility()
        guard routeDecision.isAllowed else {
            emitVisualFallback(item.spokenText)
            return
        }

        // Preempt lower-priority active playback immediately
        if isPlayingCue, let activePrio = activeCuePriority, item.priority > activePrio {
            playbackGeneration &+= 1
            if let reqID = activeDynamicRequestID {
                activeDynamicRequestID = nil
                appleSpeechEngine.cancel(requestID: reqID)
            }
            activeDynamicTask?.cancel()
            activeDynamicTask = nil
            teardownLock.withLock { $0.activeDynamicTask = nil }
            playerNode.stop()
            isPlayingCue = false
            activeCuePriority = nil
        }

        // Enforce quiet period for low-priority pacing reminders
        if item.priority == .pacingReminder {
            let elapsed = Date().timeIntervalSince(lastCueFinishedAt)
            if elapsed < quietPeriodSeconds {
                return
            }
        }

        // Coalesce pending items of same priority (keep newest)
        pendingQueue.removeAll { $0.priority == item.priority }
        pendingQueue.append(item)
        pendingQueue.sort { $0.priority > $1.priority }

        if !isPlayingCue {
            drainNextCue()
        }
    }

    /// Convenience entrypoint for PIN-authenticated LAN `.speakProducerCue` frames (`#101a`).
    func enqueueProducerCue(_ sanitizedText: String) {
        guard let clean = StudioProducerCueSanitizer.sanitize(sanitizedText) else { return }
        enqueue(RecordingCueItem(priority: .directorCue, spokenText: clean))
    }

    private func drainNextCue() {
        guard !isMuted, !pendingQueue.isEmpty else { return }
        let next = pendingQueue.removeFirst()

        // Re-check quiet period at dequeue time so queued pacing reminders don't play back-to-back
        if next.priority == .pacingReminder, Date().timeIntervalSince(lastCueFinishedAt) < quietPeriodSeconds {
            drainNextCue()
            return
        }

        // Re-verify isolation policy right before dispatch
        guard routingCoordinator.evaluatePrivateCueEligibility().isAllowed else {
            emitVisualFallback(next.spokenText)
            drainNextCue()
            return
        }

        // 1. Pre-rendered static buffer path (zero inference during capture)
        if let key = next.isPreRenderedStaticKey, let buffer = preRenderedBuffers[key] {
            playBuffer(buffer, text: next.spokenText, priority: next.priority)
            return
        }

        // 2. Dynamic cue path: strictly lightweight AppleSpeechEngine on `.utility` queue
        //    (NEVER Kokoro Core ML during active recording!), capped at 120 chars & thermal guard.
        let thermal = ProcessInfo.processInfo.thermalState
        guard thermal != .serious && thermal != .critical,
              next.spokenText.count <= StudioProducerCueSanitizer.maxSpokenCharacters
        else {
            emitVisualFallback(next.spokenText)
            drainNextCue()
            return
        }

        isPlayingCue = true
        activeCuePriority = next.priority
        playbackGeneration &+= 1
        let gen = playbackGeneration
        let engine = appleSpeechEngine
        let text = next.spokenText
        let priority = next.priority
        let req = SpeechSynthesisRequest(
            input: .plainText(text),
            localeIdentifier: "en-US",
            voiceID: "",
            speakingRate: 1.05
        )
        activeDynamicRequestID = req.id

        activeDynamicTask?.cancel()
        let task = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            let synthesisTask = Task.detached(priority: .utility) {
                try await engine.synthesize(req)
            }
            do {
                let result = try await withTaskCancellationHandler {
                    try await synthesisTask.value
                } onCancel: {
                    synthesisTask.cancel()
                }
                guard let self, self.playbackGeneration == gen, !self.isMuted else { return }
                self.activeDynamicRequestID = nil
                self.activeDynamicTask = nil
                self.teardownLock.withLock { $0.activeDynamicTask = nil }
                // Re-verify route eligibility synchronously after async synthesis (eliminates TOCTOU)
                guard self.routingCoordinator.evaluatePrivateCueEligibility().isAllowed else {
                    self.emitVisualFallback(text)
                    self.finishActiveCue(generation: gen)
                    return
                }
                guard let buffer = self.convertToCanonicalBuffer(
                    samples: result.pcmSamples,
                    sourceSampleRateHz: Double(result.sampleRateHz)
                ) else {
                    self.emitVisualFallback(text)
                    self.finishActiveCue(generation: gen)
                    return
                }
                self.playBuffer(buffer, text: text, priority: priority, existingGeneration: gen)
            } catch {
                guard let self, self.playbackGeneration == gen else { return }
                self.activeDynamicRequestID = nil
                self.activeDynamicTask = nil
                self.teardownLock.withLock { $0.activeDynamicTask = nil }
                self.emitVisualFallback(text)
                self.finishActiveCue(generation: gen)
            }
        }
        activeDynamicTask = task
        teardownLock.withLock { $0.activeDynamicTask = task }
    }

    /// On macOS, explicitly binds `audioEngine.outputNode.audioUnit` to the verified secondary
    /// physical headphone device via `kAudioOutputUnitProperty_CurrentDevice`. Fails closed if
    /// unavailable or if the device became the macOS default output.
    private func bindIsolatedOutputDeviceIfRequired() -> Bool {
        #if os(macOS)
        guard let uid = routingCoordinator.selectedSecondaryCueDeviceUID,
              !uid.isEmpty,
              let deviceID = AudioRoutePolicy.macOSAudioDeviceID(forUID: uid),
              deviceID != AudioRoutePolicy.macOSDefaultOutputDeviceID(),
              let outputUnit = audioEngine?.outputNode.audioUnit
        else {
            return false
        }
        if boundMacOSDeviceID != deviceID {
            var mutableDeviceID = deviceID
            let status = AudioUnitSetProperty(
                outputUnit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &mutableDeviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            guard status == noErr else { return false }
            boundMacOSDeviceID = deviceID
        }
        return true
        #else
        return true
        #endif
    }

    private func playBuffer(
        _ buffer: AVAudioPCMBuffer,
        text: String,
        priority: RecordingCuePriority,
        existingGeneration: UInt64? = nil
    ) {
        let gen: UInt64
        if let existingGeneration {
            gen = existingGeneration
        } else {
            playbackGeneration &+= 1
            gen = playbackGeneration
        }

        guard routingCoordinator.evaluatePrivateCueEligibility().isAllowed else {
            emitVisualFallback(text)
            finishActiveCue(generation: gen)
            return
        }

        prepareFixedFormatGraphIfNeeded()
        guard bindIsolatedOutputDeviceIfRequired() else {
            emitVisualFallback(text)
            finishActiveCue(generation: gen)
            return
        }

        do {
            if let audioEngine, !audioEngine.isRunning {
                try audioEngine.start()
            }
        } catch {
            emitVisualFallback(text)
            finishActiveCue(generation: gen)
            return
        }

        isPlayingCue = true
        activeCuePriority = priority
        playerNode.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.finishActiveCue(generation: gen)
            }
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func finishActiveCue(generation: UInt64) {
        guard generation == playbackGeneration else { return }
        isPlayingCue = false
        activeCuePriority = nil
        lastCueFinishedAt = Date()
        drainNextCue()
    }

    private func emitVisualFallback(_ text: String) {
        lastVisualFallbackBanner = text
        onVisualCueFallback?(text)
    }

    /// Converts mono Float32 samples from any source sample rate into the fixed 48 kHz mono Float32
    /// buffer format with a 5 ms fade-out tail to eliminate clicks on preemption.
    func convertToCanonicalBuffer(samples: [Float], sourceSampleRateHz: Double) -> AVAudioPCMBuffer? {
        guard !samples.isEmpty, sourceSampleRateHz > 0 else { return nil }
        guard let srcFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRateHz,
            channels: 1,
            interleaved: false
        ),
              let srcBuffer = AVAudioPCMBuffer(
                pcmFormat: srcFormat,
                frameCapacity: AVAudioFrameCount(samples.count)
              ),
              let srcChannel = srcBuffer.floatChannelData?[0]
        else { return nil }

        srcBuffer.frameLength = AVAudioFrameCount(samples.count)
        samples.withUnsafeBufferPointer { ptr in
            if let base = ptr.baseAddress {
                srcChannel.update(from: base, count: samples.count)
            }
        }

        let outputBuffer: AVAudioPCMBuffer
        if abs(sourceSampleRateHz - Self.canonicalSampleRateHz) < 1.0 {
            outputBuffer = srcBuffer
        } else {
            guard let converter = AVAudioConverter(from: srcFormat, to: canonicalFormat) else { return nil }
            let ratio = Self.canonicalSampleRateHz / sourceSampleRateHz
            let capacity = AVAudioFrameCount(ceil(Double(samples.count) * ratio)) + 64
            guard let dst = AVAudioPCMBuffer(pcmFormat: canonicalFormat, frameCapacity: capacity) else { return nil }

            let consumedLock = OSAllocatedUnfairLock<Bool>(initialState: false)
            var convError: NSError?
            let status = converter.convert(to: dst, error: &convError) { _, outStatus in
                let already = consumedLock.withLock { flag -> Bool in
                    if flag { return true }
                    flag = true
                    return false
                }
                if already {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return srcBuffer
            }
            guard status != .error, convError == nil, dst.frameLength > 0 else { return nil }
            outputBuffer = dst
        }

        // Apply 5 ms linear fade-out tail (240 samples at 48 kHz)
        if let ch = outputBuffer.floatChannelData?[0] {
            let count = Int(outputBuffer.frameLength)
            let fadeSamples = min(count, Int(Self.canonicalSampleRateHz * 0.005))
            if fadeSamples > 1 {
                let start = count - fadeSamples
                for i in 0..<fadeSamples {
                    let gain = Float(fadeSamples - 1 - i) / Float(fadeSamples - 1)
                    ch[start + i] *= gain
                }
            }
        }
        return outputBuffer
    }
}

//
//  RecordingCueScheduler.swift
//  Dante for Creators
//
//  Fixed-format (48 kHz mono Float32) private recording cue scheduler (`#101a`).
//  - Never mutates `AVAudioEngine` graph connections mid-recording.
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

    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let appleSpeechEngine: AppleSpeechEngine
    @ObservationIgnored private let audioEngine = AVAudioEngine()
    @ObservationIgnored private let playerNode = AVAudioPlayerNode()
    @ObservationIgnored private let canonicalFormat: AVAudioFormat
    @ObservationIgnored private var isGraphPrepared = false
    @ObservationIgnored private var preRenderedBuffers: [String: AVAudioPCMBuffer] = [:]
    @ObservationIgnored private var pendingQueue: [RecordingCueItem] = []
    @ObservationIgnored private var lastCueFinishedAt: Date = .distantPast
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var activeDynamicTask: Task<Void, Never>?

    init(
        routingCoordinator: AudioRoutingCoordinator = .shared,
        appleSpeechEngine: AppleSpeechEngine = AppleSpeechEngine(renderTimeoutSeconds: 1.5)
    ) {
        self.routingCoordinator = routingCoordinator
        self.appleSpeechEngine = appleSpeechEngine
        self.canonicalFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.canonicalSampleRateHz,
            channels: 1,
            interleaved: false
        )!
    }

    /// Connects `playerNode -> mainMixerNode` once at fixed 48 kHz mono Float32 before capture starts.
    func prepareFixedFormatGraphIfNeeded() {
        guard !isGraphPrepared else { return }
        audioEngine.attach(playerNode)
        audioEngine.connect(playerNode, to: audioEngine.mainMixerNode, format: canonicalFormat)
        audioEngine.prepare()
        isGraphPrepared = true
    }

    /// Pre-renders static cues before recording starts so live capture never allocates Core ML graphs.
    func preRenderStaticCue(key: String, samples: [Float], sourceSampleRateHz: Double) {
        guard let buffer = convertToCanonicalBuffer(samples: samples, sourceSampleRateHz: sourceSampleRateHz) else {
            return
        }
        preRenderedBuffers[key] = buffer
    }

    /// Instant mute & immediate fade-out stop of any active cue.
    func setMuted(_ muted: Bool) {
        isMuted = muted
        if muted {
            haltImmediately(reason: "Private cues muted")
        }
    }

    func haltImmediately(reason: String? = nil) {
        playbackGeneration &+= 1
        activeDynamicTask?.cancel()
        activeDynamicTask = nil
        pendingQueue.removeAll()
        if playerNode.isPlaying {
            playerNode.stop()
        }
        if audioEngine.isRunning {
            audioEngine.pause()
        }
        isPlayingCue = false
        activeCuePriority = nil
        if let reason, !reason.isEmpty {
            lastVisualFallbackBanner = reason
        }
    }

    /// Enqueues a cue subject to strict `#101a` route verification, priority preemption,
    /// coalescing (max queue depth 1 per non-emergency priority), and quiet period enforcement.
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
            activeDynamicTask?.cancel()
            activeDynamicTask = nil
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

        // 1. Pre-rendered static buffer path (zero inference during capture)
        if let key = next.isPreRenderedStaticKey, let buffer = preRenderedBuffers[key] {
            playBuffer(buffer, priority: next.priority)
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

        activeDynamicTask?.cancel()
        activeDynamicTask = Task.detached(priority: .utility) { [weak self] in
            do {
                let req = SpeechSynthesisRequest(
                    input: .plainText(text),
                    localeIdentifier: "en-US",
                    voiceID: "",
                    speakingRate: 1.05
                )
                let result = try await engine.synthesize(req)
                await MainActor.run {
                    guard let self, self.playbackGeneration == gen, !self.isMuted else { return }
                    guard let buffer = self.convertToCanonicalBuffer(
                        samples: result.pcmSamples,
                        sourceSampleRateHz: Double(result.sampleRateHz)
                    ) else {
                        self.emitVisualFallback(text)
                        self.finishActiveCue(generation: gen)
                        return
                    }
                    self.playBuffer(buffer, priority: priority, existingGeneration: gen)
                }
            } catch {
                await MainActor.run {
                    guard let self, self.playbackGeneration == gen else { return }
                    self.emitVisualFallback(text)
                    self.finishActiveCue(generation: gen)
                }
            }
        }
    }

    private func playBuffer(
        _ buffer: AVAudioPCMBuffer,
        priority: RecordingCuePriority,
        existingGeneration: UInt64? = nil
    ) {
        prepareFixedFormatGraphIfNeeded()
        do {
            if !audioEngine.isRunning {
                try audioEngine.start()
            }
        } catch {
            isPlayingCue = false
            activeCuePriority = nil
            return
        }

        let gen: UInt64
        if let existingGeneration {
            gen = existingGeneration
        } else {
            playbackGeneration &+= 1
            gen = playbackGeneration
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

            final class SourceBox: @unchecked Sendable {
                var consumed = false
                let buffer: AVAudioPCMBuffer
                init(_ buffer: AVAudioPCMBuffer) { self.buffer = buffer }
            }
            let box = SourceBox(srcBuffer)
            var convError: NSError?
            let status = converter.convert(to: dst, error: &convError) { _, outStatus in
                if box.consumed {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                box.consumed = true
                outStatus.pointee = .haveData
                return box.buffer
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

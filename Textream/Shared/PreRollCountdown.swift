//
//  PreRollCountdown.swift
//  Dante for Creators
//
//  Cross-platform (macOS + iOS/iPadOS) pre-roll countdown configuration,
//  deterministic state coordinator, and studio audio-cue WAV synthesizer.
//  Strictly Foundation-only so it compiles across macOS 14+, iOS 26+, and
//  the SwiftPM speech-tracking benchmark package.
//

import Foundation

// MARK: - Pre-Roll Countdown Duration

enum PreRollCountdownDuration: Int, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case off = 0
    case threeSeconds = 3
    case fiveSeconds = 5

    var id: Int { rawValue }
    var seconds: Int { rawValue }
    var isEnabled: Bool { rawValue > 0 }

    var label: String {
        switch self {
        case .off:          return "Off"
        case .threeSeconds: return "3s"
        case .fiveSeconds:  return "5s"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .off:          return "Off"
        case .threeSeconds: return "3 seconds"
        case .fiveSeconds:  return "5 seconds"
        }
    }

    nonisolated init(seconds: Int) {
        switch seconds {
        case 3:
            self = .threeSeconds
        case 5:
            self = .fiveSeconds
        default:
            self = .off
        }
    }
}

// MARK: - Pre-Roll State

enum PreRollState: Equatable, Sendable {
    case idle
    case counting(remaining: Int, total: Int)

    var isActive: Bool {
        if case .counting = self { return true }
        return false
    }

    var remainingSeconds: Int {
        if case .counting(let remaining, _) = self { return remaining }
        return 0
    }

    var totalSeconds: Int {
        if case .counting(_, let total) = self { return total }
        return 0
    }

    var progress: Double {
        guard case .counting(let remaining, let total) = self, total > 0 else { return 0 }
        return min(1.0, max(0.0, Double(remaining) / Double(total)))
    }
}

// MARK: - Pre-Roll Countdown Coordinator

/// Deterministic, generation-guarded `3 · 2 · 1` (or `5 · 4 · 3 · 2 · 1`) pre-roll
/// countdown driver shared by macOS (`NotchOverlayController`) and iOS
/// (`PromptSessionController`). Supports injectable async sleep for fast unit tests.
@MainActor
final class PreRollCountdownCoordinator {
    typealias SleepClosure = @MainActor (Duration) async throws -> Void

    private let sleep: SleepClosure
    private var generation: UInt64 = 0
    nonisolated(unsafe) private var countdownTask: Task<Void, Never>?
    private var pendingCompletion: (@MainActor (_ didCountDown: Bool) -> Void)?
    private var onStateChangeHandler: (@MainActor (PreRollState) -> Void)?

    private(set) var state: PreRollState = .idle

    init(
        sleep: @escaping SleepClosure = { duration in
            try await Task.sleep(for: duration)
        }
    ) {
        self.sleep = sleep
    }

    deinit {
        countdownTask?.cancel()
    }

    /// Starts a pre-roll countdown for `duration`.
    /// - When `duration == .off`, publishes `.idle` and invokes `onComplete(false)` synchronously.
    /// - When `duration` is enabled, publishes `.counting(remaining: N, total: N)` synchronously
    ///   so the first rendered frame shows `N`, optionally waits `initialRevealDelay` before
    ///   emitting the first beat tick, then counts down 1s per beat and calls `onComplete(true)`
    ///   at `0` (strictly after the last beat's full 1s silence window).
    func start(
        duration: PreRollCountdownDuration,
        initialRevealDelay: Duration = .zero,
        onStateChange: @escaping @MainActor (PreRollState) -> Void,
        onTick: @escaping @MainActor (Int) -> Void,
        onComplete: @escaping @MainActor (_ didCountDown: Bool) -> Void
    ) {
        start(
            seconds: duration.seconds,
            initialRevealDelay: initialRevealDelay,
            onStateChange: onStateChange,
            onTick: onTick,
            onComplete: onComplete
        )
    }

    /// Starts a countdown for an explicit integer number of seconds (used by both
    /// pre-roll countdowns and the 2-second inter-hook reset cue).
    func start(
        seconds total: Int,
        initialRevealDelay: Duration = .zero,
        onStateChange: @escaping @MainActor (PreRollState) -> Void,
        onTick: @escaping @MainActor (Int) -> Void,
        onComplete: @escaping @MainActor (_ didCountDown: Bool) -> Void
    ) {
        generation &+= 1
        let expectedGeneration = generation
        countdownTask?.cancel()
        countdownTask = nil
        pendingCompletion = nil
        onStateChangeHandler = onStateChange

        guard total > 0 else {
            state = .idle
            onStateChange(.idle)
            onStateChangeHandler = nil
            guard generation == expectedGeneration else { return }
            onComplete(false)
            return
        }

        pendingCompletion = onComplete
        state = .counting(remaining: total, total: total)
        onStateChange(state)

        // Guard against re-entrant cancel/skip/start inside `onStateChange`.
        guard generation == expectedGeneration else { return }

        let sleeper = self.sleep
        countdownTask = Task { @MainActor [weak self] in
            guard let self else { return }

            if initialRevealDelay > .zero {
                do {
                    try await sleeper(initialRevealDelay)
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == expectedGeneration else { return }
            }

            var remaining = total
            onTick(remaining)
            guard !Task.isCancelled, self.generation == expectedGeneration else { return }

            while remaining > 1 {
                do {
                    try await sleeper(.seconds(1))
                } catch {
                    return
                }
                guard !Task.isCancelled, self.generation == expectedGeneration else { return }
                remaining -= 1
                self.state = .counting(remaining: remaining, total: total)
                onStateChange(self.state)
                guard !Task.isCancelled, self.generation == expectedGeneration else { return }
                onTick(remaining)
                guard !Task.isCancelled, self.generation == expectedGeneration else { return }
            }

            // Final 1-second beat window (beat `1` -> `0`) guarantees ~950ms of
            // clean silence after the final audio pip before recording/tracking begins.
            do {
                try await sleeper(.seconds(1))
            } catch {
                return
            }
            guard !Task.isCancelled, self.generation == expectedGeneration else { return }

            self.countdownTask = nil
            let completion = self.pendingCompletion
            self.pendingCompletion = nil
            self.onStateChangeHandler = nil
            self.state = .idle
            onStateChange(.idle)
            guard self.generation == expectedGeneration else { return }
            completion?(true)
        }
    }

    /// Skips the remainder of an active countdown and invokes completion immediately
    /// with `didCountDown == false` (reserved `true` for natural countdown completion).
    /// No-op when idle; safe against double-skip.
    func skip() {
        guard state.isActive else { return }
        generation &+= 1
        let expectedGeneration = generation
        countdownTask?.cancel()
        countdownTask = nil
        let completion = pendingCompletion
        let stateHandler = onStateChangeHandler
        pendingCompletion = nil
        onStateChangeHandler = nil
        state = .idle
        stateHandler?(.idle)
        guard generation == expectedGeneration else { return }
        completion?(false)
    }

    /// Cancels any active countdown without invoking completion.
    func cancel() {
        let wasActive = state.isActive
        generation &+= 1
        countdownTask?.cancel()
        countdownTask = nil
        let stateHandler = onStateChangeHandler
        pendingCompletion = nil
        onStateChangeHandler = nil
        state = .idle
        if wasActive {
            stateHandler?(.idle)
        }
    }
}

// MARK: - Studio Audio Cue Synthesizer

/// Pure-Swift PCM16 mono RIFF/WAVE synthesizer for subtle studio pre-roll pips.
/// Generates short Hann-windowed sine pips with zero DC click and zero bundled media assets.
enum PreRollAudioCueSynthesizer {
    /// Standard beat (`5`, `4`, `3`, `2`) — gentle A5 studio pip.
    nonisolated static let standardBeatFrequencyHz: Double = 880.0
    /// Final beat (`1`) — slightly brighter C6 pip signaling the next beat is GO.
    nonisolated static let finalBeatFrequencyHz: Double = 1_046.5
    nonisolated static let defaultDurationSeconds: Double = 0.045
    nonisolated static let defaultSampleRate: Int = 44_100

    nonisolated static func frequencyHz(forRemainingBeat remaining: Int) -> Double {
        remaining <= 1 ? finalBeatFrequencyHz : standardBeatFrequencyHz
    }

    /// Synthesizes a valid 16-bit mono PCM RIFF/WAVE payload.
    nonisolated static func makeCueWAV(
        frequencyHz: Double,
        durationSeconds: Double = defaultDurationSeconds,
        amplitude: Double = 0.35,
        sampleRate: Int = defaultSampleRate
    ) -> Data {
        let safeRate = max(8_000, sampleRate)
        let safeDuration = max(0.01, min(0.25, durationSeconds))
        let safeAmplitude = max(0.0, min(0.95, amplitude))
        let safeFrequency = max(100.0, min(Double(safeRate) / 2.5, frequencyHz))

        let frameCount = max(1, Int((Double(safeRate) * safeDuration).rounded()))
        let dataByteCount = frameCount * 2 // 16-bit mono
        let riffChunkSize = 36 + dataByteCount

        var wav = Data(capacity: 44 + dataByteCount)

        // RIFF header
        wav.append(contentsOf: [0x52, 0x49, 0x46, 0x46]) // "RIFF"
        appendUInt32LE(&wav, UInt32(riffChunkSize))
        wav.append(contentsOf: [0x57, 0x41, 0x56, 0x45]) // "WAVE"

        // fmt subchunk (PCM = 1, mono = 1, 16-bit)
        wav.append(contentsOf: [0x66, 0x6D, 0x74, 0x20]) // "fmt "
        appendUInt32LE(&wav, 16)
        appendUInt16LE(&wav, 1) // PCM
        appendUInt16LE(&wav, 1) // Channels
        appendUInt32LE(&wav, UInt32(safeRate))
        appendUInt32LE(&wav, UInt32(safeRate * 2)) // ByteRate
        appendUInt16LE(&wav, 2) // BlockAlign
        appendUInt16LE(&wav, 16) // BitsPerSample

        // data subchunk
        wav.append(contentsOf: [0x64, 0x61, 0x74, 0x61]) // "data"
        appendUInt32LE(&wav, UInt32(dataByteCount))

        let twoPi = 2.0 * Double.pi
        let denom = Double(max(1, frameCount - 1))
        for i in 0..<frameCount {
            let t = Double(i) / Double(safeRate)
            // Hann window gives smooth attack/decay with exact zero endpoints.
            let window = 0.5 * (1.0 - cos(twoPi * Double(i) / denom))
            let sample = sin(twoPi * safeFrequency * t) * window * safeAmplitude
            let scaled = max(-1.0, min(1.0, sample)) * Double(Int16.max)
            let pcm = Int16(scaled.rounded())
            appendInt16LE(&wav, pcm)
        }

        return wav
    }

    nonisolated private static func appendUInt16LE(_ data: inout Data, _ value: UInt16) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
    }

    nonisolated private static func appendUInt32LE(_ data: inout Data, _ value: UInt32) {
        data.append(UInt8(value & 0xFF))
        data.append(UInt8((value >> 8) & 0xFF))
        data.append(UInt8((value >> 16) & 0xFF))
        data.append(UInt8((value >> 24) & 0xFF))
    }

    nonisolated private static func appendInt16LE(_ data: inout Data, _ value: Int16) {
        let bits = UInt16(bitPattern: value)
        appendUInt16LE(&data, bits)
    }
}

import Foundation
import os

// MARK: - Provider & Provenance Identifiers

public enum SpeechSynthesisProviderID: String, Codable, Hashable, CaseIterable, Sendable {
    case fluidAudioKokoroV3 = "fluidaudio.kokoro.v3"
    case fluidAudioKokoroLegacy = "fluidaudio.kokoro.legacy"
    case appleSystemSpeech = "apple.avspeech"

    public var displayName: String {
        switch self {
        case .fluidAudioKokoroV3:
            return "FluidAudio Kokoro v3 (On-Device)"
        case .fluidAudioKokoroLegacy:
            return "FluidAudio Kokoro Legacy (On-Device)"
        case .appleSystemSpeech:
            return "Apple System Speech (Fallback)"
        }
    }

    public var isSyntheticOnDevice: Bool { true }
}

public enum TimingProvenance: String, Codable, Hashable, Sendable {
    /// Derived directly from Kokoro PostAlbert `predictedDurations` token frames.
    case providerTokenDurations
    /// Derived from offline forced alignment against rendered PCM.
    case forcedAlignment
    /// Estimated proportionally from total segment PCM duration (e.g. Apple Speech fallback).
    case segmentEstimated
}

public enum AudioOriginKind: String, Codable, Hashable, Sendable {
    case humanRecording
    case syntheticReference
    case syntheticVoiceover
    case syntheticAudioDescription
}

public struct SynthesisAudioProvenance: Codable, Equatable, Hashable, Sendable {
    public let origin: AudioOriginKind
    public let providerID: SpeechSynthesisProviderID?
    public let modelRevision: String?
    public let voiceID: String?
    public let localeIdentifier: String?
    public let timingProvenance: TimingProvenance?
    public let createdAt: Date

    public init(
        origin: AudioOriginKind,
        providerID: SpeechSynthesisProviderID? = nil,
        modelRevision: String? = nil,
        voiceID: String? = nil,
        localeIdentifier: String? = nil,
        timingProvenance: TimingProvenance? = nil,
        createdAt: Date = Date()
    ) {
        self.origin = origin
        self.providerID = providerID
        self.modelRevision = modelRevision
        self.voiceID = voiceID
        self.localeIdentifier = localeIdentifier
        self.timingProvenance = timingProvenance
        self.createdAt = createdAt
    }

    public var isSynthetic: Bool {
        origin != .humanRecording
    }
}

// MARK: - Request / Chunk / Result Contracts

public enum SynthesisChunkPolicy: String, Codable, Hashable, Sendable {
    case sentencePerChunk
    case firstSentenceThenPacked
    case packed
}

public enum SpeechSynthesisInput: Equatable, Hashable, Sendable {
    case plainText(String)
    case sanitizedSSML(String)
    case phonemes(String)

    public var rawText: String {
        switch self {
        case .plainText(let s), .sanitizedSSML(let s), .phonemes(let s):
            return s
        }
    }
}

public struct SpeechSynthesisCapabilities: Equatable, Sendable {
    public let providerID: SpeechSynthesisProviderID
    public let supportedLocales: [String]
    public let supportsCustomLexicon: Bool
    public let supportsPhonemeInput: Bool
    public let supportsSSML: Bool
    public let supportsPunctuationPauses: Bool
    public let supportsWordDurationTimings: Bool
    public let supportsIncrementalChunking: Bool
    public let nativeSampleRateHz: Int
    public let isOfflineReady: Bool
    public let fallbackReason: String?

    public init(
        providerID: SpeechSynthesisProviderID,
        supportedLocales: [String],
        supportsCustomLexicon: Bool,
        supportsPhonemeInput: Bool,
        supportsSSML: Bool,
        supportsPunctuationPauses: Bool,
        supportsWordDurationTimings: Bool,
        supportsIncrementalChunking: Bool,
        nativeSampleRateHz: Int,
        isOfflineReady: Bool,
        fallbackReason: String? = nil
    ) {
        self.providerID = providerID
        self.supportedLocales = supportedLocales
        self.supportsCustomLexicon = supportsCustomLexicon
        self.supportsPhonemeInput = supportsPhonemeInput
        self.supportsSSML = supportsSSML
        self.supportsPunctuationPauses = supportsPunctuationPauses
        self.supportsWordDurationTimings = supportsWordDurationTimings
        self.supportsIncrementalChunking = supportsIncrementalChunking
        self.nativeSampleRateHz = nativeSampleRateHz
        self.isOfflineReady = isOfflineReady
        self.fallbackReason = fallbackReason
    }
}

public struct SpeechSynthesisRequest: Equatable, Sendable {
    public static let minSpeakingRate: Double = 0.5
    public static let maxSpeakingRate: Double = 2.0
    public static let maxPlainTextCharacters: Int = 50_000

    public let id: UUID
    public let input: SpeechSynthesisInput
    public let localeIdentifier: String
    public let voiceID: String
    public let speakingRate: Double
    public let punctuationPauses: [Character: TimeInterval]
    public let lexiconOverrides: [String: String]
    public let chunkPolicy: SynthesisChunkPolicy

    public init(
        id: UUID = UUID(),
        input: SpeechSynthesisInput,
        localeIdentifier: String = "en-US",
        voiceID: String = "af_heart",
        speakingRate: Double = 1.0,
        punctuationPauses: [Character: TimeInterval] = [:],
        lexiconOverrides: [String: String] = [:],
        chunkPolicy: SynthesisChunkPolicy = .sentencePerChunk
    ) {
        self.id = id
        self.input = input
        self.localeIdentifier = localeIdentifier
        self.voiceID = voiceID
        self.speakingRate = min(Self.maxSpeakingRate, max(Self.minSpeakingRate, speakingRate))
        self.punctuationPauses = punctuationPauses
        self.lexiconOverrides = lexiconOverrides
        self.chunkPolicy = chunkPolicy
    }
}

public struct SpeechSynthesisChunk: Sendable, Equatable {
    public let requestID: UUID
    public let chunkIndex: Int
    public let pcmSamples: [Float]
    public let sampleRateHz: Int
    public let tokenIDs: [Int32]
    public let predictedDurations: [Int32]
    public let normalizedText: String?
    public let phonemes: String?
    public let droppedLeadingSilenceFrames: Int
    public let timingProvenance: TimingProvenance
    public let isFinal: Bool

    public var durationSeconds: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(pcmSamples.count) / Double(sampleRateHz)
    }

    public init(
        requestID: UUID,
        chunkIndex: Int,
        pcmSamples: [Float],
        sampleRateHz: Int,
        tokenIDs: [Int32] = [],
        predictedDurations: [Int32] = [],
        normalizedText: String? = nil,
        phonemes: String? = nil,
        droppedLeadingSilenceFrames: Int = 0,
        timingProvenance: TimingProvenance,
        isFinal: Bool
    ) {
        self.requestID = requestID
        self.chunkIndex = chunkIndex
        self.pcmSamples = pcmSamples
        self.sampleRateHz = sampleRateHz
        self.tokenIDs = tokenIDs
        self.predictedDurations = predictedDurations
        self.normalizedText = normalizedText
        self.phonemes = phonemes
        self.droppedLeadingSilenceFrames = droppedLeadingSilenceFrames
        self.timingProvenance = timingProvenance
        self.isFinal = isFinal
    }
}

public struct SpeechSynthesisResult: Sendable, Equatable {
    public let pcmSamples: [Float]
    public let sampleRateHz: Int
    public let channelCount: Int
    public let provider: SpeechSynthesisProviderID
    public let modelRevision: String
    public let voiceID: String
    public let chunks: [SpeechSynthesisChunk]
    public let timingProvenance: TimingProvenance
    public let stageTimingsMs: [String: Double]?

    public var durationSeconds: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(pcmSamples.count) / Double(sampleRateHz)
    }

    public init(
        pcmSamples: [Float],
        sampleRateHz: Int,
        channelCount: Int = 1,
        provider: SpeechSynthesisProviderID,
        modelRevision: String,
        voiceID: String,
        chunks: [SpeechSynthesisChunk],
        timingProvenance: TimingProvenance,
        stageTimingsMs: [String: Double]? = nil
    ) {
        self.pcmSamples = pcmSamples
        self.sampleRateHz = sampleRateHz
        self.channelCount = channelCount
        self.provider = provider
        self.modelRevision = modelRevision
        self.voiceID = voiceID
        self.chunks = chunks
        self.timingProvenance = timingProvenance
        self.stageTimingsMs = stageTimingsMs
    }
}

public enum PreemptionReason: String, Codable, Hashable, Sendable {
    case recordingStarted
    case liveASRStarted
    case memoryPressure
    case thermalThrottling
    case appBackgrounded
    case userStopped
    case modelUnload
}

public enum SpeechSynthesisError: Error, LocalizedError, Equatable, Sendable {
    case providerUnavailable(String)
    case modelNotInstalled(String)
    case unsupportedLocale(String)
    case unsupportedVoice(String)
    case emptyInput
    case inputTooLong(count: Int, limit: Int)
    case cancelled
    case audioConversionFailed(String)
    case inferenceFailed(String)
    case resourcePreempted(PreemptionReason)
    case storageQuotaExceeded(requiredBytes: Int64, availableBytes: Int64)

    public var errorDescription: String? {
        switch self {
        case .providerUnavailable(let detail):
            return "Speech synthesis provider unavailable: \(detail)"
        case .modelNotInstalled(let detail):
            return "Required speech synthesis pack is not installed: \(detail)"
        case .unsupportedLocale(let locale):
            return "Locale '\(locale)' is not supported by this synthesis engine."
        case .unsupportedVoice(let voice):
            return "Voice '\(voice)' is not available on this synthesis engine."
        case .emptyInput:
            return "Cannot synthesize empty script text."
        case .inputTooLong(let count, let limit):
            return "Synthesis input length (\(count)) exceeds safe limit (\(limit))."
        case .cancelled:
            return "Speech synthesis was cancelled."
        case .audioConversionFailed(let detail):
            return "Audio format conversion failed: \(detail)"
        case .inferenceFailed(let detail):
            return "On-device speech synthesis failed: \(detail)"
        case .resourcePreempted(let reason):
            return "Speech synthesis paused to prioritize \(reason.rawValue)."
        case .storageQuotaExceeded(let required, let available):
            return "Insufficient disk space for synthesis assets (need \(required) bytes, available \(available) bytes)."
        }
    }
}

// MARK: - Bounded Synthesis Stream (Backpressure + Synchronous Cancellation)

/// Bounded asynchronous chunk stream (`maxBufferedChunks = 2` default) that invokes `onCancel`
/// synchronously upon consumer termination so Core ML / audio workers stop immediately.
public struct BoundedSynthesisStream: AsyncSequence, Sendable {
    public typealias Element = SpeechSynthesisChunk

    private let stream: AsyncThrowingStream<SpeechSynthesisChunk, Error>

    public init(
        bufferingPolicy: AsyncThrowingStream<SpeechSynthesisChunk, Error>.Continuation.BufferingPolicy = .bufferingOldest(2),
        onCancel: @escaping @Sendable () -> Void,
        producer: @escaping @Sendable (AsyncThrowingStream<SpeechSynthesisChunk, Error>.Continuation) -> Void
    ) {
        self.stream = AsyncThrowingStream(bufferingPolicy: bufferingPolicy) { continuation in
            let cancelled = OSAllocatedUnfairLock<Bool>(initialState: false)
            continuation.onTermination = { _ in
                let shouldInvoke = cancelled.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldInvoke {
                    onCancel()
                }
            }
            producer(continuation)
        }
    }

    public func makeAsyncIterator() -> AsyncThrowingStream<SpeechSynthesisChunk, Error>.AsyncIterator {
        stream.makeAsyncIterator()
    }
}

// MARK: - Engine Protocols

public protocol SpeechSynthesisEngine: Sendable {
    nonisolated var providerID: SpeechSynthesisProviderID { get }
    func initialize() async throws
    func capabilities() async -> SpeechSynthesisCapabilities
    func synthesize(_ request: SpeechSynthesisRequest) async throws -> SpeechSynthesisResult
    nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream
    nonisolated func cancel(requestID: UUID)
    nonisolated func preempt(reason: PreemptionReason)
    func unload() async
}

/// Companion capability for engines that can preview phonemes and expose valid vocabulary scalars
/// without requiring concrete downcasts.
public protocol PhonemeInspectableEngine: SpeechSynthesisEngine {
    func previewPhonemes(for text: String, localeIdentifier: String, lexiconOverrides: [String: String]) async throws -> String
    func validVocabularyScalars(for localeIdentifier: String) async throws -> Set<Character>
}

/// Companion capability for direct live playback (strictly for `.playbackOnly` outside capture/ASR).
public protocol LiveUtterancePlaybackEngine: SpeechSynthesisEngine {
    func speakLive(
        _ request: SpeechSynthesisRequest,
        onWordRange: (@Sendable (NSRange) -> Void)?
    ) async throws
    nonisolated func stopLivePlayback()
}

@preconcurrency import AVFoundation
import Foundation
import os

/// Explicit, dual-path Apple `AVSpeechSynthesizer` engine used as the verified fallback on Intel Macs,
/// OS/RAM-gated devices, and low-latency dynamic cues during active capture.
///
/// - Never calls `AVSpeechUtterance(ssmlRepresentation:)` (uses `NSAttributedString` +
///   `AVSpeechSynthesisIPANotationAttribute` programmatically).
/// - Normalizes arbitrary Int16/Float32 `AVAudioPCMBuffer` outputs to canonical mono 24 kHz Float32 PCM
///   via `AVAudioConverter`, with timeout/recreate guards for stalled enhanced/Siri voices.
/// - Reports honest `.segmentEstimated` timing provenance.
public final class AppleSpeechEngine: NSObject, LiveUtterancePlaybackEngine, @unchecked Sendable {
    public nonisolated let providerID: SpeechSynthesisProviderID = .appleSystemSpeech

    public static let canonicalSampleRateHz: Int = 24_000
    public static let defaultRenderTimeoutSeconds: TimeInterval = 12.0

    private struct LockState {
        var synthesizer: AVSpeechSynthesizer = AVSpeechSynthesizer()
        var activeRequestID: UUID?
        var cancelledRequestIDs: Set<UUID> = []
        var activeLiveToken: UUID?
        var liveContinuation: CheckedContinuation<Void, Error>?
        var liveWordCallback: (@Sendable (NSRange) -> Void)?
        var generation: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock<LockState>(initialState: LockState())
    private let renderQueue = DispatchQueue(label: "com.playbookinteractivemediallc.app.apple-speech.render", qos: .userInitiated)
    private let renderTimeoutSeconds: TimeInterval

    public init(renderTimeoutSeconds: TimeInterval = AppleSpeechEngine.defaultRenderTimeoutSeconds) {
        self.renderTimeoutSeconds = renderTimeoutSeconds
        super.init()
        lock.withLock { st in
            st.synthesizer.delegate = self
        }
    }

    public func initialize() async throws {
        // AVSpeechSynthesizer is built into the OS; no downloads required.
    }

    public func capabilities() async -> SpeechSynthesisCapabilities {
        let locales = Array(Set(AVSpeechSynthesisVoice.speechVoices().map(\.language))).sorted()
        return SpeechSynthesisCapabilities(
            providerID: .appleSystemSpeech,
            supportedLocales: locales.isEmpty ? ["en-US"] : locales,
            supportsCustomLexicon: true,
            supportsPhonemeInput: true,
            supportsSSML: false,
            supportsPunctuationPauses: false,
            supportsWordDurationTimings: false,
            supportsIncrementalChunking: false,
            nativeSampleRateHz: Self.canonicalSampleRateHz,
            isOfflineReady: true,
            fallbackReason: nil
        )
    }

    public func synthesize(_ request: SpeechSynthesisRequest) async throws -> SpeechSynthesisResult {
        let trimmed = request.input.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechSynthesisError.emptyInput }
        guard trimmed.count <= SpeechSynthesisRequest.maxPlainTextCharacters else {
            throw SpeechSynthesisError.inputTooLong(
                count: trimmed.count,
                limit: SpeechSynthesisRequest.maxPlainTextCharacters
            )
        }

        let utterance = Self.buildUtterance(for: request)
        let startGeneration = lock.withLock { st -> UInt64 in
            st.activeRequestID = request.id
            return st.generation
        }
        defer {
            lock.withLock { st in
                if st.activeRequestID == request.id {
                    st.activeRequestID = nil
                }
                st.cancelledRequestIDs.remove(request.id)
            }
        }

        let samples = try await renderPCM(utterance: utterance, requestID: request.id, generation: startGeneration)
        let chunk = SpeechSynthesisChunk(
            requestID: request.id,
            chunkIndex: 0,
            pcmSamples: samples,
            sampleRateHz: Self.canonicalSampleRateHz,
            normalizedText: trimmed,
            phonemes: nil,
            droppedLeadingSilenceFrames: 0,
            timingProvenance: .segmentEstimated,
            isFinal: true
        )
        return SpeechSynthesisResult(
            pcmSamples: samples,
            sampleRateHz: Self.canonicalSampleRateHz,
            channelCount: 1,
            provider: .appleSystemSpeech,
            modelRevision: "apple-avspeech-system",
            voiceID: request.voiceID,
            chunks: [chunk],
            timingProvenance: .segmentEstimated
        )
    }

    public nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        BoundedSynthesisStream(
            onCancel: { [weak self] in
                self?.cancel(requestID: request.id)
            },
            producer: { [weak self] continuation in
                Task {
                    guard let self else {
                        continuation.finish(throwing: SpeechSynthesisError.cancelled)
                        return
                    }
                    do {
                        let result = try await self.synthesize(request)
                        for chunk in result.chunks {
                            continuation.yield(chunk)
                        }
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
        )
    }

    public nonisolated func cancel(requestID: UUID) {
        let shouldStop = lock.withLock { st -> Bool in
            st.cancelledRequestIDs.insert(requestID)
            if st.activeRequestID == requestID {
                st.generation &+= 1
                return true
            }
            return false
        }
        if shouldStop {
            stopAndRecreateSynthesizer()
        }
    }

    public nonisolated func preempt(reason: PreemptionReason) {
        let liveCont = lock.withLock { st -> CheckedContinuation<Void, Error>? in
            st.generation &+= 1
            st.activeLiveToken = nil
            st.liveWordCallback = nil
            let cont = st.liveContinuation
            st.liveContinuation = nil
            return cont
        }
        stopAndRecreateSynthesizer()
        liveCont?.resume(throwing: SpeechSynthesisError.resourcePreempted(reason))
    }

    public func unload() async {
        preempt(reason: .modelUnload)
    }

    // MARK: - Live Playback Path (.playbackOnly outside capture/ASR)

    public func speakLive(
        _ request: SpeechSynthesisRequest,
        onWordRange: (@Sendable (NSRange) -> Void)?
    ) async throws {
        let trimmed = request.input.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechSynthesisError.emptyInput }

        let utterance = Self.buildUtterance(for: request)
        let token = UUID()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let synth = lock.withLock { st -> AVSpeechSynthesizer in
                    if let prev = st.liveContinuation {
                        st.liveContinuation = nil
                        prev.resume(throwing: SpeechSynthesisError.cancelled)
                    }
                    st.activeLiveToken = token
                    st.liveWordCallback = onWordRange
                    st.liveContinuation = continuation
                    st.synthesizer.stopSpeaking(at: .immediate)
                    return st.synthesizer
                }
                synth.speak(utterance)
            }
        } onCancel: { [weak self] in
            self?.stopLivePlayback()
        }
    }

    public nonisolated func stopLivePlayback() {
        let cont = lock.withLock { st -> CheckedContinuation<Void, Error>? in
            st.activeLiveToken = nil
            st.liveWordCallback = nil
            st.synthesizer.stopSpeaking(at: .immediate)
            let existing = st.liveContinuation
            st.liveContinuation = nil
            return existing
        }
        cont?.resume(throwing: SpeechSynthesisError.cancelled)
    }

    // MARK: - Utterance Construction & Format Normalization

    /// Builds an `AVSpeechUtterance` programmatically using `AVSpeechSynthesisIPANotationAttribute`
    /// when IPA overrides are present — never calling `AVSpeechUtterance(ssmlRepresentation:)`.
    public static func buildUtterance(for request: SpeechSynthesisRequest) -> AVSpeechUtterance {
        let utterance: AVSpeechUtterance
        switch request.input {
        case .phonemes(let ipa):
            let attr = NSAttributedString(
                string: ipa,
                attributes: [.init(AVSpeechSynthesisIPANotationAttribute): ipa]
            )
            utterance = AVSpeechUtterance(attributedString: attr)
        case .plainText(let text), .sanitizedSSML(let text):
            if request.lexiconOverrides.isEmpty {
                utterance = AVSpeechUtterance(string: text)
            } else {
                let mutable = NSMutableAttributedString(string: text)
                let nsText = text as NSString
                for (term, ipa) in request.lexiconOverrides where !term.isEmpty && !ipa.isEmpty {
                    var searchRange = NSRange(location: 0, length: nsText.length)
                    while searchRange.location < nsText.length {
                        let found = nsText.range(of: term, options: [.caseInsensitive], range: searchRange)
                        if found.location == NSNotFound { break }
                        mutable.addAttribute(
                            .init(AVSpeechSynthesisIPANotationAttribute),
                            value: ipa,
                            range: found
                        )
                        let nextLoc = found.location + found.length
                        searchRange = NSRange(location: nextLoc, length: nsText.length - nextLoc)
                    }
                }
                utterance = AVSpeechUtterance(attributedString: mutable)
            }
        }

        if let exactVoice = AVSpeechSynthesisVoice(identifier: request.voiceID) {
            utterance.voice = exactVoice
        } else if let localeVoice = AVSpeechSynthesisVoice(language: request.localeIdentifier) {
            utterance.voice = localeVoice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }

        // Map Dante speakingRate (0.5...2.0, default 1.0) onto AVSpeechUtterance rate smoothly.
        let scaledRate = Float(Double(AVSpeechUtteranceDefaultSpeechRate) * request.speakingRate)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, scaledRate))
        return utterance
    }

    /// Converts an arbitrary `AVAudioPCMBuffer` (Int16, Int32, Float32, mono or stereo) into
    /// canonical mono Float32 samples at `targetSampleRateHz`.
    public static func normalizeToCanonicalMonoFloat32(
        _ buffer: AVAudioPCMBuffer,
        targetSampleRateHz: Int = AppleSpeechEngine.canonicalSampleRateHz
    ) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetSampleRateHz),
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechSynthesisError.audioConversionFailed("Could not create canonical 24 kHz mono Float32 format")
        }

        if buffer.format.sampleRate == targetFormat.sampleRate,
           buffer.format.channelCount == 1,
           buffer.format.commonFormat == .pcmFormatFloat32,
           let channel = buffer.floatChannelData?[0]
        {
            return Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
        }

        guard let converter = AVAudioConverter(from: buffer.format, to: targetFormat) else {
            throw SpeechSynthesisError.audioConversionFailed(
                "Could not create AVAudioConverter from \(buffer.format.sampleRate) Hz / \(buffer.format.channelCount) ch"
            )
        }

        let ratio = targetFormat.sampleRate / max(1.0, buffer.format.sampleRate)
        let capacity = max(1, AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 32)
        guard let converted = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else {
            throw SpeechSynthesisError.audioConversionFailed("Failed to allocate conversion PCM buffer")
        }

        let consumed = OSAllocatedUnfairLock<Bool>(initialState: false)
        var conversionError: NSError?
        let status = converter.convert(to: converted, error: &conversionError) { _, outStatus in
            let shouldProvide = consumed.withLock { done -> Bool in
                if done { return false }
                done = true
                return true
            }
            if shouldProvide {
                outStatus.pointee = .haveData
                return buffer
            }
            outStatus.pointee = .endOfStream
            return nil
        }

        if let conversionError {
            throw SpeechSynthesisError.audioConversionFailed(conversionError.localizedDescription)
        }
        guard status == .haveData || status == .endOfStream || status == .inputRanDry,
              let channel = converted.floatChannelData?[0]
        else {
            throw SpeechSynthesisError.audioConversionFailed("AVAudioConverter returned status \(status.rawValue)")
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(converted.frameLength)))
    }

    // MARK: - Offline PCM Write Implementation

    private func renderPCM(
        utterance: AVSpeechUtterance,
        requestID: UUID,
        generation: UInt64
    ) async throws -> [Float] {
        try await withCheckedThrowingContinuation { continuation in
            let finished = OSAllocatedUnfairLock<Bool>(initialState: false)
            let accumulated = OSAllocatedUnfairLock<[Float]>(initialState: [])

            let finishOnce: @Sendable (Result<[Float], Error>) -> Void = { result in
                let shouldResume = finished.withLock { done -> Bool in
                    if done { return false }
                    done = true
                    return true
                }
                guard shouldResume else { return }
                switch result {
                case .success(let samples):
                    continuation.resume(returning: samples)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }

            let timeoutWork = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let didTimeout = finished.withLock { !$0 }
                if didTimeout {
                    self.stopAndRecreateSynthesizer()
                    finishOnce(.failure(SpeechSynthesisError.inferenceFailed("Apple Speech render timed out")))
                }
            }
            renderQueue.asyncAfter(deadline: .now() + renderTimeoutSeconds, execute: timeoutWork)

            let synth = lock.withLock { $0.synthesizer }
            synth.write(utterance) { [weak self] audioBuffer in
                guard let self else {
                    timeoutWork.cancel()
                    finishOnce(.failure(SpeechSynthesisError.cancelled))
                    return
                }
                let isStale = self.lock.withLock { st in
                    st.generation != generation || st.cancelledRequestIDs.contains(requestID)
                }
                if isStale {
                    timeoutWork.cancel()
                    finishOnce(.failure(SpeechSynthesisError.cancelled))
                    return
                }
                guard let pcmBuffer = audioBuffer as? AVAudioPCMBuffer else {
                    timeoutWork.cancel()
                    finishOnce(.failure(SpeechSynthesisError.audioConversionFailed("Non-PCM buffer returned by AVSpeechSynthesizer")))
                    return
                }
                if pcmBuffer.frameLength == 0 {
                    timeoutWork.cancel()
                    let allSamples = accumulated.withLock { $0 }
                    if allSamples.isEmpty {
                        finishOnce(.failure(SpeechSynthesisError.audioConversionFailed("AVSpeechSynthesizer produced 0 audio frames")))
                    } else {
                        finishOnce(.success(allSamples))
                    }
                    return
                }
                do {
                    let converted = try Self.normalizeToCanonicalMonoFloat32(pcmBuffer)
                    accumulated.withLock { $0.append(contentsOf: converted) }
                } catch {
                    timeoutWork.cancel()
                    finishOnce(.failure(error))
                }
            }
        }
    }

    private func stopAndRecreateSynthesizer() {
        lock.withLock { st in
            st.synthesizer.stopSpeaking(at: .immediate)
            st.synthesizer.delegate = nil
            let fresh = AVSpeechSynthesizer()
            fresh.delegate = self
            st.synthesizer = fresh
        }
    }
}

extension AppleSpeechEngine: AVSpeechSynthesizerDelegate {
    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let callback = lock.withLock { st -> (@Sendable (NSRange) -> Void)? in
            guard st.synthesizer === synthesizer, st.activeLiveToken != nil else { return nil }
            return st.liveWordCallback
        }
        callback?(characterRange)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let cont = lock.withLock { st -> CheckedContinuation<Void, Error>? in
            guard st.synthesizer === synthesizer else { return nil }
            st.activeLiveToken = nil
            st.liveWordCallback = nil
            let existing = st.liveContinuation
            st.liveContinuation = nil
            return existing
        }
        cont?.resume(returning: ())
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let cont = lock.withLock { st -> CheckedContinuation<Void, Error>? in
            guard st.synthesizer === synthesizer else { return nil }
            st.activeLiveToken = nil
            st.liveWordCallback = nil
            let existing = st.liveContinuation
            st.liveContinuation = nil
            return existing
        }
        cont?.resume(throwing: SpeechSynthesisError.cancelled)
    }
}

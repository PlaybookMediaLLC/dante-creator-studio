@preconcurrency import AVFoundation
import Foundation
import os

/// Explicit, dual-path Apple `AVSpeechSynthesizer` engine used as the verified fallback on Intel Macs,
/// OS/RAM-gated devices, and low-latency dynamic cues during active capture.
///
/// Concurrency & safety invariants (`#94`, `#101a`):
/// - Never invokes `stopSpeaking(at:)` or resumes continuations while holding `OSAllocatedUnfairLock`
///   (eliminating re-entrant delegate deadlock).
/// - Serializes offline `synthesize(_:)` renders via `SerialAsyncTurnGate` so concurrent calls never
///   clobber `AVSpeechSynthesizer` state.
/// - Supports immediate `Task` cancellation, `cancel(requestID:)`, and `preempt(reason:)` without
///   waiting for `renderTimeoutSeconds`.
/// - Never calls `AVSpeechUtterance(ssmlRepresentation:)` (uses `NSAttributedString` +
///   `AVSpeechSynthesisIPANotationAttribute` programmatically).
/// - Reuses a single `AVAudioConverter` per render for matching input formats to avoid FIR seam clicks.
public final class AppleSpeechEngine: NSObject, AVSpeechSynthesizerDelegate, LiveUtterancePlaybackEngine, @unchecked Sendable {
    public nonisolated let providerID: SpeechSynthesisProviderID = .appleSystemSpeech

    public static let canonicalSampleRateHz: Int = 24_000
    public static let defaultRenderTimeoutSeconds: TimeInterval = 12.0

    private final class ActiveRenderHandle: @unchecked Sendable {
        private let stateLock = OSAllocatedUnfairLock<(finished: Bool, continuation: CheckedContinuation<[Float], Error>?, timeoutTask: Task<Void, Never>?)>(
            initialState: (false, nil, nil)
        )

        func attach(continuation: CheckedContinuation<[Float], Error>, timeoutTask: Task<Void, Never>) {
            let earlyCancel = stateLock.withLock { st -> Bool in
                if st.finished { return true }
                st.continuation = continuation
                st.timeoutTask = timeoutTask
                return false
            }
            if earlyCancel {
                timeoutTask.cancel()
                continuation.resume(throwing: SpeechSynthesisError.cancelled)
            }
        }

        func finish(_ result: Result<[Float], Error>) {
            let extracted = stateLock.withLock { st -> (CheckedContinuation<[Float], Error>?, Task<Void, Never>?) in
                guard !st.finished else { return (nil, nil) }
                st.finished = true
                let cont = st.continuation
                let task = st.timeoutTask
                st.continuation = nil
                st.timeoutTask = nil
                return (cont, task)
            }
            extracted.1?.cancel()
            if let cont = extracted.0 {
                switch result {
                case .success(let samples): cont.resume(returning: samples)
                case .failure(let error): cont.resume(throwing: error)
                }
            }
        }
    }

    private struct LockState: @unchecked Sendable {
        var synthesizer: AVSpeechSynthesizer?
        var activeRequestID: UUID?
        var activeRenderHandle: ActiveRenderHandle?
        var cancelledRequestIDs: Set<UUID> = []
        var activeLiveUtteranceID: ObjectIdentifier?
        var liveContinuation: CheckedContinuation<Void, Error>?
        var liveWordCallback: (@Sendable (NSRange) -> Void)?
        var generation: UInt64 = 0
    }

    private let lock = OSAllocatedUnfairLock<LockState>(initialState: LockState())
    private let renderGate = SerialAsyncTurnGate()
    private let renderTimeoutSeconds: TimeInterval

    public init(renderTimeoutSeconds: TimeInterval = AppleSpeechEngine.defaultRenderTimeoutSeconds) {
        self.renderTimeoutSeconds = renderTimeoutSeconds
        super.init()
    }

    deinit {
        let cleanup = lock.withLockUnchecked { st -> (AVSpeechSynthesizer?, ActiveRenderHandle?, CheckedContinuation<Void, Error>?) in
            let synth = st.synthesizer
            synth?.delegate = nil
            st.synthesizer = nil
            let render = st.activeRenderHandle
            let live = st.liveContinuation
            st.activeRenderHandle = nil
            st.liveContinuation = nil
            st.liveWordCallback = nil
            st.activeLiveUtteranceID = nil
            return (synth, render, live)
        }
        cleanup.0?.stopSpeaking(at: .immediate)
        cleanup.1?.finish(.failure(SpeechSynthesisError.cancelled))
        cleanup.2?.resume(throwing: SpeechSynthesisError.cancelled)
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

        let wasPreCancelled = lock.withLock { $0.cancelledRequestIDs.remove(request.id) != nil }
        if wasPreCancelled || Task.isCancelled {
            throw SpeechSynthesisError.cancelled
        }

        return try await renderGate.runTurn {
            if Task.isCancelled {
                throw SpeechSynthesisError.cancelled
            }
            let utterance = Self.buildUtterance(for: request)
            let samples = try await self.renderPCM(utterance: utterance, requestID: request.id)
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
    }

    public nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        let taskHolder = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
        return BoundedSynthesisStream(
            onCancel: { [weak self] in
                taskHolder.withLock { $0?.cancel(); $0 = nil }
                self?.cancel(requestID: request.id)
            },
            producer: { [weak self] continuation in
                let task = Task {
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
                taskHolder.withLock { $0 = task }
            }
        )
    }

    public nonisolated func cancel(requestID: UUID) {
        let extracted = lock.withLockUnchecked { st -> (AVSpeechSynthesizer?, ActiveRenderHandle?) in
            st.cancelledRequestIDs.insert(requestID)
            guard st.activeRequestID == requestID else { return (nil, nil) }
            st.generation &+= 1
            st.activeRequestID = nil
            let render = st.activeRenderHandle
            st.activeRenderHandle = nil
            let oldSynth = st.synthesizer
            oldSynth?.delegate = nil
            st.synthesizer = nil
            return (oldSynth, render)
        }
        extracted.0?.stopSpeaking(at: .immediate)
        extracted.1?.finish(.failure(SpeechSynthesisError.cancelled))
    }

    public nonisolated func preempt(reason: PreemptionReason) {
        let extracted = lock.withLockUnchecked { st -> (AVSpeechSynthesizer?, ActiveRenderHandle?, CheckedContinuation<Void, Error>?) in
            st.generation &+= 1
            st.activeRequestID = nil
            let render = st.activeRenderHandle
            st.activeRenderHandle = nil
            let live = st.liveContinuation
            st.liveContinuation = nil
            st.liveWordCallback = nil
            st.activeLiveUtteranceID = nil
            let oldSynth = st.synthesizer
            oldSynth?.delegate = nil
            st.synthesizer = nil
            return (oldSynth, render, live)
        }
        extracted.0?.stopSpeaking(at: .immediate)
        extracted.1?.finish(.failure(SpeechSynthesisError.resourcePreempted(reason)))
        extracted.2?.resume(throwing: SpeechSynthesisError.resourcePreempted(reason))
    }

    public func unload() async {
        preempt(reason: .modelUnload)
    }

    // MARK: - LiveUtterancePlaybackEngine (.playbackOnly direct playback)

    public func speakLive(
        _ request: SpeechSynthesisRequest,
        onWordRange: (@Sendable (NSRange) -> Void)?
    ) async throws {
        let trimmed = request.input.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechSynthesisError.emptyInput }
        let utterance = Self.buildUtterance(for: request)
        let utteranceID = ObjectIdentifier(utterance)

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let (oldSynth, freshSynth, prevCont) = lock.withLockUnchecked { st -> (AVSpeechSynthesizer?, AVSpeechSynthesizer, CheckedContinuation<Void, Error>?) in
                    let prev = st.liveContinuation
                    let prevSynth = st.synthesizer
                    prevSynth?.delegate = nil

                    let fresh = AVSpeechSynthesizer()
                    fresh.delegate = self
                    st.synthesizer = fresh
                    st.liveContinuation = continuation
                    st.liveWordCallback = onWordRange
                    st.activeLiveUtteranceID = utteranceID
                    return (prevSynth, fresh, prev)
                }
                // Strictly outside OSAllocatedUnfairLock to avoid re-entrant delegate deadlock
                oldSynth?.stopSpeaking(at: .immediate)
                prevCont?.resume(throwing: SpeechSynthesisError.cancelled)
                freshSynth.speak(utterance)
            }
        } onCancel: { [weak self] in
            self?.stopLivePlayback()
        }
    }

    public nonisolated func stopLivePlayback() {
        let (oldSynth, cont) = lock.withLockUnchecked { st -> (AVSpeechSynthesizer?, CheckedContinuation<Void, Error>?) in
            let prev = st.liveContinuation
            st.liveContinuation = nil
            st.liveWordCallback = nil
            st.activeLiveUtteranceID = nil
            let old = st.synthesizer
            old?.delegate = nil
            st.synthesizer = nil
            return (old, prev)
        }
        oldSynth?.stopSpeaking(at: .immediate)
        cont?.resume(throwing: SpeechSynthesisError.cancelled)
    }

    // MARK: - Programmatic Utterance Builder (Zero SSML Parser Surface)

    public static func buildUtterance(for request: SpeechSynthesisRequest) -> AVSpeechUtterance {
        let utterance: AVSpeechUtterance
        switch request.input {
        case .phonemes(let ipa):
            let attributed = NSMutableAttributedString(string: " ")
            attributed.addAttribute(
                NSAttributedString.Key(rawValue: AVSpeechSynthesisIPANotationAttribute),
                value: ipa,
                range: NSRange(location: 0, length: attributed.length)
            )
            utterance = AVSpeechUtterance(attributedString: attributed)

        case .plainText(let text), .sanitizedSSML(let text):
            let attributed = Self.buildAttributedStringWithLexicon(
                text: text,
                overrides: request.lexiconOverrides
            )
            utterance = AVSpeechUtterance(attributedString: attributed)
        }

        if !request.voiceID.isEmpty, let voice = AVSpeechSynthesisVoice(identifier: request.voiceID) {
            utterance.voice = voice
        } else if let localeVoice = AVSpeechSynthesisVoice(language: request.localeIdentifier) {
            utterance.voice = localeVoice
        } else {
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
        }

        let mappedRate = Float(AVSpeechUtteranceDefaultSpeechRate) * Float(request.speakingRate)
        utterance.rate = min(AVSpeechUtteranceMaximumSpeechRate, max(AVSpeechUtteranceMinimumSpeechRate, mappedRate))
        return utterance
    }

    private static let ipaIndicatorScalars: Set<Unicode.Scalar> = Set(
        "ˈˌəɪʃʧʤŋθðɡɹɑɔʊæɛɜʌʒːɾʔɲʎʝɣβɸχʁħʕ".unicodeScalars
    )

    private static func looksLikeIPANotation(_ value: String) -> Bool {
        if value.hasPrefix("/") && value.hasSuffix("/") && value.count > 2 {
            return true
        }
        return value.unicodeScalars.contains { ipaIndicatorScalars.contains($0) }
    }

    /// Applies plain-text spoken aliases via whole-word replacement and attaches
    /// `AVSpeechSynthesisIPANotationAttribute` on matched whole-word ranges for IPA overrides.
    static func buildAttributedStringWithLexicon(
        text: String,
        overrides: [String: String]
    ) -> NSAttributedString {
        guard !overrides.isEmpty else {
            return NSAttributedString(string: text)
        }
        let sortedEntries = overrides
            .filter { !$0.key.isEmpty && !$0.value.isEmpty }
            .sorted { lhs, rhs in
                if lhs.key.count != rhs.key.count { return lhs.key.count > rhs.key.count }
                return lhs.key < rhs.key
            }

        var plainTextOverrides: [(String, String)] = []
        var ipaOverrides: [(String, String)] = []
        for (term, replacement) in sortedEntries {
            if looksLikeIPANotation(replacement) {
                let stripped = replacement.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                if !stripped.isEmpty {
                    ipaOverrides.append((term, stripped))
                }
            } else {
                plainTextOverrides.append((term, replacement))
            }
        }

        let rewritten = applyWholeWordLexiconOverrides(
            text: text,
            overrides: Dictionary(uniqueKeysWithValues: plainTextOverrides)
        )
        let attributed = NSMutableAttributedString(string: rewritten)
        guard !ipaOverrides.isEmpty else { return attributed }

        let ipaKey = NSAttributedString.Key(rawValue: AVSpeechSynthesisIPANotationAttribute)
        let fullNSRange = NSRange(rewritten.startIndex..<rewritten.endIndex, in: rewritten)
        for (term, ipa) in ipaOverrides {
            let escaped = NSRegularExpression.escapedPattern(for: term)
            let pattern = "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                for match in regex.matches(in: rewritten, options: [], range: fullNSRange) {
                    attributed.addAttribute(ipaKey, value: ipa, range: match.range)
                }
            }
        }
        return attributed
    }

    /// Applies lexicon overrides on whole-word boundaries sorted longest-key-first so short keys
    /// never corrupt substrings inside longer words.
    static func applyWholeWordLexiconOverrides(text: String, overrides: [String: String]) -> String {
        guard !overrides.isEmpty else { return text }
        let sortedEntries = overrides
            .filter { !$0.key.isEmpty && !$0.value.isEmpty }
            .sorted { lhs, rhs in
                if lhs.key.count != rhs.key.count { return lhs.key.count > rhs.key.count }
                return lhs.key < rhs.key
            }

        var result = text
        for (term, replacement) in sortedEntries {
            let escaped = NSRegularExpression.escapedPattern(for: term)
            let pattern = "(?<![\\p{L}\\p{N}_])\(escaped)(?![\\p{L}\\p{N}_])"
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(result.startIndex..<result.endIndex, in: result)
                let escapedReplacement = NSRegularExpression.escapedTemplate(for: replacement)
                result = regex.stringByReplacingMatches(in: result, options: [], range: range, withTemplate: escapedReplacement)
            }
        }
        return result
    }

    // MARK: - Canonical PCM Format Normalization

    public static func normalizeToCanonicalMonoFloat32(
        _ buffer: AVAudioPCMBuffer,
        targetSampleRateHz: Int = AppleSpeechEngine.canonicalSampleRateHz,
        cachedConverter: inout AVAudioConverter?,
        cachedSourceFormat: inout AVAudioFormat?
    ) throws -> [Float] {
        guard buffer.frameLength > 0 else { return [] }
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetSampleRateHz),
            channels: 1,
            interleaved: false
        ) else {
            throw SpeechSynthesisError.audioConversionFailed("Could not construct canonical 24 kHz mono Float32 format.")
        }

        let sourceFormat = buffer.format
        if sourceFormat.commonFormat == .pcmFormatFloat32,
           sourceFormat.channelCount == 1,
           !sourceFormat.isInterleaved,
           abs(sourceFormat.sampleRate - Double(targetSampleRateHz)) < 1.0,
           let channelData = buffer.floatChannelData?[0]
        {
            return Array(UnsafeBufferPointer(start: channelData, count: Int(buffer.frameLength)))
        }

        let converter: AVAudioConverter
        if let existing = cachedConverter,
           let prevFmt = cachedSourceFormat,
           prevFmt.sampleRate == sourceFormat.sampleRate,
           prevFmt.channelCount == sourceFormat.channelCount,
           prevFmt.commonFormat == sourceFormat.commonFormat,
           prevFmt.isInterleaved == sourceFormat.isInterleaved
        {
            converter = existing
        } else {
            guard let created = AVAudioConverter(from: sourceFormat, to: targetFormat) else {
                throw SpeechSynthesisError.audioConversionFailed(
                    "Unable to build AVAudioConverter from \(sourceFormat.sampleRate) Hz to \(targetSampleRateHz) Hz."
                )
            }
            cachedConverter = created
            cachedSourceFormat = sourceFormat
            converter = created
        }

        let ratio = Double(targetSampleRateHz) / max(1.0, sourceFormat.sampleRate)
        let outCapacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * ratio)) + 64
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            throw SpeechSynthesisError.audioConversionFailed("Failed to allocate output PCM buffer.")
        }

        let supplied = OSAllocatedUnfairLock<Bool>(initialState: false)
        var conversionError: NSError?
        let status = converter.convert(to: outBuffer, error: &conversionError) { _, outStatus in
            let already = supplied.withLock { flag -> Bool in
                if flag { return true }
                flag = true
                return false
            }
            if already {
                outStatus.pointee = .noDataNow
                return nil
            }
            outStatus.pointee = .haveData
            return buffer
        }

        if let conversionError {
            throw SpeechSynthesisError.audioConversionFailed(conversionError.localizedDescription)
        }
        guard status != .error, outBuffer.frameLength > 0, let channel = outBuffer.floatChannelData?[0] else {
            return []
        }
        return Array(UnsafeBufferPointer(start: channel, count: Int(outBuffer.frameLength)))
    }

    public static func normalizeToCanonicalMonoFloat32(
        _ buffer: AVAudioPCMBuffer,
        targetSampleRateHz: Int = AppleSpeechEngine.canonicalSampleRateHz
    ) throws -> [Float] {
        var converter: AVAudioConverter?
        var format: AVAudioFormat?
        return try normalizeToCanonicalMonoFloat32(
            buffer,
            targetSampleRateHz: targetSampleRateHz,
            cachedConverter: &converter,
            cachedSourceFormat: &format
        )
    }

    // MARK: - Offline PCM Rendering via AVSpeechSynthesizer.write(_:toBufferCallback:)

    private func renderPCM(utterance: AVSpeechUtterance, requestID: UUID) async throws -> [Float] {
        let handle = ActiveRenderHandle()
        let timeoutSec = renderTimeoutSeconds

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[Float], Error>) in
                final class RenderAccumulator: @unchecked Sendable {
                    var samples: [Float] = []
                    var converter: AVAudioConverter?
                    var sourceFormat: AVAudioFormat?
                }
                let accumulator = OSAllocatedUnfairLock<RenderAccumulator>(initialState: RenderAccumulator())

                let timeoutTask = Task.detached(priority: .utility) { [weak self] in
                    let ns = UInt64(max(0.1, timeoutSec) * 1_000_000_000)
                    try? await Task.sleep(nanoseconds: ns)
                    guard !Task.isCancelled else { return }
                    handle.finish(.failure(SpeechSynthesisError.inferenceFailed("Apple Speech render timed out (stalled system voice).")))
                    self?.cancel(requestID: requestID)
                }
                handle.attach(continuation: continuation, timeoutTask: timeoutTask)

                let (synth, generation, alreadyCancelled) = lock.withLockUnchecked { st -> (AVSpeechSynthesizer?, UInt64, Bool) in
                    if st.cancelledRequestIDs.remove(requestID) != nil || Task.isCancelled {
                        return (nil, st.generation, true)
                    }
                    let activeSynth: AVSpeechSynthesizer
                    if let existing = st.synthesizer {
                        activeSynth = existing
                    } else {
                        let created = AVSpeechSynthesizer()
                        created.delegate = self
                        st.synthesizer = created
                        activeSynth = created
                    }
                    st.activeRequestID = requestID
                    st.activeRenderHandle = handle
                    return (activeSynth, st.generation, false)
                }

                guard !alreadyCancelled, let synth else {
                    handle.finish(.failure(SpeechSynthesisError.cancelled))
                    return
                }

                synth.write(utterance) { [weak self] buffer in
                    guard let self else {
                        handle.finish(.failure(SpeechSynthesisError.cancelled))
                        return
                    }
                    let stillValid = self.lock.withLock { st in
                        st.generation == generation && st.activeRequestID == requestID
                    }
                    guard stillValid else {
                        handle.finish(.failure(SpeechSynthesisError.cancelled))
                        return
                    }

                    guard let pcm = buffer as? AVAudioPCMBuffer else {
                        handle.finish(.failure(SpeechSynthesisError.audioConversionFailed("Non-PCM buffer returned by AVSpeechSynthesizer.")))
                        return
                    }

                    if pcm.frameLength == 0 {
                        let collected = accumulator.withLockUnchecked { $0.samples }
                        self.clearRenderHandleIfCurrent(requestID: requestID, generation: generation)
                        if collected.isEmpty {
                            handle.finish(.failure(SpeechSynthesisError.audioConversionFailed("AVSpeechSynthesizer produced 0 audio frames.")))
                        } else {
                            handle.finish(.success(collected))
                        }
                        return
                    }

                    do {
                        try accumulator.withLockUnchecked { acc in
                            let normalized = try Self.normalizeToCanonicalMonoFloat32(
                                pcm,
                                cachedConverter: &acc.converter,
                                cachedSourceFormat: &acc.sourceFormat
                            )
                            acc.samples.append(contentsOf: normalized)
                        }
                    } catch {
                        self.clearRenderHandleIfCurrent(requestID: requestID, generation: generation)
                        handle.finish(.failure(error))
                    }
                }
            }
        } onCancel: { [weak self] in
            self?.cancel(requestID: requestID)
        }
    }

    private func clearRenderHandleIfCurrent(requestID: UUID, generation: UInt64) {
        lock.withLock { st in
            if st.generation == generation && st.activeRequestID == requestID {
                st.activeRequestID = nil
                st.activeRenderHandle = nil
            }
        }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    public func speechSynthesizer(
        _ synthesizer: AVSpeechSynthesizer,
        willSpeakRangeOfSpeechString characterRange: NSRange,
        utterance: AVSpeechUtterance
    ) {
        let synthID = ObjectIdentifier(synthesizer)
        let utteranceID = ObjectIdentifier(utterance)
        let callback = lock.withLockUnchecked { st -> (@Sendable (NSRange) -> Void)? in
            guard let activeSynth = st.synthesizer,
                  ObjectIdentifier(activeSynth) == synthID,
                  st.activeLiveUtteranceID == utteranceID else { return nil }
            return st.liveWordCallback
        }
        callback?(characterRange)
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        let synthID = ObjectIdentifier(synthesizer)
        let utteranceID = ObjectIdentifier(utterance)
        let cont = lock.withLockUnchecked { st -> CheckedContinuation<Void, Error>? in
            guard let activeSynth = st.synthesizer,
                  ObjectIdentifier(activeSynth) == synthID,
                  st.activeLiveUtteranceID == utteranceID else { return nil }
            let c = st.liveContinuation
            st.liveContinuation = nil
            st.liveWordCallback = nil
            st.activeLiveUtteranceID = nil
            return c
        }
        cont?.resume(returning: ())
    }

    public func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        let synthID = ObjectIdentifier(synthesizer)
        let utteranceID = ObjectIdentifier(utterance)
        let cont = lock.withLockUnchecked { st -> CheckedContinuation<Void, Error>? in
            guard let activeSynth = st.synthesizer,
                  ObjectIdentifier(activeSynth) == synthID,
                  st.activeLiveUtteranceID == utteranceID else { return nil }
            let c = st.liveContinuation
            st.liveContinuation = nil
            st.liveWordCallback = nil
            st.activeLiveUtteranceID = nil
            return c
        }
        cont?.resume(throwing: SpeechSynthesisError.cancelled)
    }
}

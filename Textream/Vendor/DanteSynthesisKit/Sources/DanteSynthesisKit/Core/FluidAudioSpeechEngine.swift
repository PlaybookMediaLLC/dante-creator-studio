import Foundation
import os

#if arch(arm64) && canImport(FluidAudio)
import FluidAudio
#endif

/// On-device FluidAudio Kokoro v3 speech synthesis engine.
///
/// Architecture & concurrency guarantees (`#94` / Council 9):
/// - Runs Core ML inference exclusively off `@MainActor` via a dedicated serial turn lock / worker gate.
/// - `cancel(requestID:)` and `preempt(reason:)` are synchronous & non-blocking via `OSAllocatedUnfairLock`
///   and a monotonic `generation: UInt64`.
/// - Always passes explicit `directory: storage.modelsRoot` (never `nil`), explicit `computeUnits`
///   derived from `routeProfile` (never `.default`), `version: .v3`, `foldedGenerator: false`,
///   `vocoderPrecision`, and `offlineOnly: true` (zero hidden Hugging Face fetches).
/// - Reconciles `(lexiconOverrides, punctuationPauses, chunkPolicy)` on **every** call (passing `[:]`
///   when empty so Project A's custom pronunciations never leak into Project B).
/// - On Intel (`x86_64`), cleanly compiles as unavailable so `SpeechSynthesisCapabilityRegistry`
///   routes explicitly to `AppleSpeechEngine`.
public final class FluidAudioSpeechEngine: PhonemeInspectableEngine, @unchecked Sendable {
    public nonisolated let providerID: SpeechSynthesisProviderID = .fluidAudioKokoroV3

    public static let nativeSampleRateHz: Int = 24_000

    private struct ControlState {
        var generation: UInt64 = 0
        var activeRequestID: UUID?
        var cancelledRequestIDs: Set<UUID> = []
        var activePreemption: PreemptionReason?
        var isLoaded: Bool = false
        var lastAppliedLexicon: [String: String] = [:]
        var lastAppliedPauses: [Character: TimeInterval] = [:]
        var lastAppliedChunkPolicy: SynthesisChunkPolicy = .firstSentenceThenPacked
    }

    private let control = OSAllocatedUnfairLock<ControlState>(initialState: ControlState())
    private let workerGate = SerialAsyncTurnGate()

    public let storage: SynthesisStorageController
    public let routeProfile: KokoroRouteProfile
    public let catalog: SynthesisModelCatalog
    public let offlineOnly: Bool

    #if arch(arm64) && canImport(FluidAudio)
    private let managerLock = OSAllocatedUnfairLock<KokoroAneManager?>(initialState: nil)
    #endif

    public init(
        storage: SynthesisStorageController = .shared,
        routeProfile: KokoroRouteProfile = .enV3GPU,
        catalog: SynthesisModelCatalog = .bundled,
        offlineOnly: Bool = true
    ) {
        self.storage = storage
        self.routeProfile = routeProfile
        self.catalog = catalog
        self.offlineOnly = offlineOnly
    }

    public func initialize() async throws {
        #if arch(arm64) && canImport(FluidAudio)
        try await workerGate.runTurn {
            if self.offlineOnly {
                guard self.storage.isOfflineClosureComplete(routeProfile: self.routeProfile, catalog: self.catalog) else {
                    throw SpeechSynthesisError.modelNotInstalled(
                        "Kokoro \(self.routeProfile.rawValue) offline pack is incomplete under \(self.storage.modelsRoot.lastPathComponent)."
                    )
                }
            }
            try self.storage.ensureDirectoriesExist()
            let manager = self.getOrCreateManager()
            do {
                try await manager.initialize(preloadVoices: nil, prewarm: [])
            } catch {
                throw SpeechSynthesisError.inferenceFailed(error.localizedDescription)
            }
            self.control.withLock { st in
                st.isLoaded = true
                st.activePreemption = nil
            }
        }
        #else
        throw SpeechSynthesisError.providerUnavailable(
            "FluidAudio Kokoro ANE requires Apple Silicon (arm64); use AppleSpeechEngine on Intel Macs."
        )
        #endif
    }

    public func capabilities() async -> SpeechSynthesisCapabilities {
        #if arch(arm64) && canImport(FluidAudio)
        let offlineReady = storage.isOfflineClosureComplete(routeProfile: routeProfile, catalog: catalog)
        return SpeechSynthesisCapabilities(
            providerID: .fluidAudioKokoroV3,
            supportedLocales: ["en-US"],
            supportsCustomLexicon: true,
            supportsPhonemeInput: true,
            supportsSSML: false,
            supportsPunctuationPauses: true,
            supportsWordDurationTimings: true,
            supportsIncrementalChunking: true,
            nativeSampleRateHz: Self.nativeSampleRateHz,
            isOfflineReady: offlineReady,
            fallbackReason: offlineReady ? nil : "Kokoro English pack not installed yet."
        )
        #else
        return SpeechSynthesisCapabilities(
            providerID: .fluidAudioKokoroV3,
            supportedLocales: [],
            supportsCustomLexicon: false,
            supportsPhonemeInput: false,
            supportsSSML: false,
            supportsPunctuationPauses: false,
            supportsWordDurationTimings: false,
            supportsIncrementalChunking: false,
            nativeSampleRateHz: Self.nativeSampleRateHz,
            isOfflineReady: false,
            fallbackReason: "Core ML Kokoro ANE is available on Apple Silicon only."
        )
        #endif
    }

    public func synthesize(_ request: SpeechSynthesisRequest) async throws -> SpeechSynthesisResult {
        var chunks: [SpeechSynthesisChunk] = []
        var allSamples: [Float] = []
        for try await chunk in synthesizeChunks(request) {
            chunks.append(chunk)
            allSamples.append(contentsOf: chunk.pcmSamples)
        }
        guard !chunks.isEmpty else {
            throw SpeechSynthesisError.emptyInput
        }
        return SpeechSynthesisResult(
            pcmSamples: allSamples,
            sampleRateHz: Self.nativeSampleRateHz,
            channelCount: 1,
            provider: .fluidAudioKokoroV3,
            modelRevision: catalog.kokoroAneV3Pins.revision,
            voiceID: request.voiceID,
            chunks: chunks,
            timingProvenance: chunks.allSatisfy { $0.timingProvenance == .providerTokenDurations }
                ? .providerTokenDurations
                : .segmentEstimated
        )
    }

    public nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        BoundedSynthesisStream(
            bufferingPolicy: .bufferingOldest(2),
            onCancel: { [weak self] in
                self?.cancel(requestID: request.id)
            },
            producer: { [weak self] continuation in
                Task.detached(priority: .userInitiated) {
                    guard let self else {
                        continuation.finish(throwing: SpeechSynthesisError.cancelled)
                        return
                    }
                    do {
                        try await self.runStreamingSynthesis(request, continuation: continuation)
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
            }
        )
    }

    public nonisolated func cancel(requestID: UUID) {
        control.withLock { st in
            st.cancelledRequestIDs.insert(requestID)
            if st.activeRequestID == requestID {
                st.generation &+= 1
            }
        }
    }

    public nonisolated func preempt(reason: PreemptionReason) {
        control.withLock { st in
            st.generation &+= 1
            st.activePreemption = reason
        }
    }

    /// Bumps generation, preempts active work, awaits any in-flight worker turn drain,
    /// and cleans up Core ML + G2P models only if no newer turn superseded this unload.
    public func unload() async {
        let unloadGeneration = control.withLock { st -> UInt64 in
            st.generation &+= 1
            st.activePreemption = .modelUnload
            st.isLoaded = false
            return st.generation
        }

        #if arch(arm64) && canImport(FluidAudio)
        try? await workerGate.runTurn {
            let stillCurrent = self.control.withLock { $0.generation == unloadGeneration }
            guard stillCurrent else { return }
            if let manager = self.managerLock.withLock({ $0 }) {
                await manager.cleanup()
            }
            self.managerLock.withLock { $0 = nil }
            self.control.withLock { st in
                st.lastAppliedLexicon = [:]
                st.lastAppliedPauses = [:]
                st.lastAppliedChunkPolicy = .firstSentenceThenPacked
            }
        }
        #else
        _ = unloadGeneration
        #endif
    }

    // MARK: - PhonemeInspectableEngine

    public func previewPhonemes(
        for text: String,
        localeIdentifier: String,
        lexiconOverrides: [String: String]
    ) async throws -> String {
        #if arch(arm64) && canImport(FluidAudio)
        try validateLocale(localeIdentifier)
        return try await workerGate.runTurn {
            if self.offlineOnly {
                guard self.storage.isOfflineClosureComplete(routeProfile: self.routeProfile, catalog: self.catalog) else {
                    throw SpeechSynthesisError.modelNotInstalled("Kokoro offline pack not installed.")
                }
            }
            let manager = self.getOrCreateManager()
            await self.reconcileMutableState(
                on: manager,
                lexiconOverrides: lexiconOverrides,
                punctuationPauses: [:],
                chunkPolicy: .sentencePerChunk
            )
            return try await manager.phonemes(for: text)
        }
        #else
        throw SpeechSynthesisError.providerUnavailable("Phoneme preview requires Apple Silicon (arm64).")
        #endif
    }

    public func validVocabularyScalars(for localeIdentifier: String) async throws -> Set<Character> {
        #if arch(arm64) && canImport(FluidAudio)
        try validateLocale(localeIdentifier)
        return try await workerGate.runTurn {
            if self.offlineOnly {
                guard self.storage.isOfflineClosureComplete(routeProfile: self.routeProfile, catalog: self.catalog) else {
                    throw SpeechSynthesisError.modelNotInstalled("Kokoro offline pack not installed.")
                }
            }
            let manager = self.getOrCreateManager()
            let vocabMap = try await manager.vocabularyMap()
            return Set(vocabMap.keys)
        }
        #else
        throw SpeechSynthesisError.providerUnavailable("Vocabulary inspection requires Apple Silicon (arm64).")
        #endif
    }

    // MARK: - Private Worker Execution

    private func validateLocale(_ localeIdentifier: String) throws {
        let normalized = localeIdentifier.lowercased()
        guard normalized.hasPrefix("en") else {
            throw SpeechSynthesisError.unsupportedLocale(localeIdentifier)
        }
    }

    private func validateRequest(_ request: SpeechSynthesisRequest) throws -> String {
        let trimmed = request.input.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechSynthesisError.emptyInput }
        guard trimmed.count <= SpeechSynthesisRequest.maxPlainTextCharacters else {
            throw SpeechSynthesisError.inputTooLong(
                count: trimmed.count,
                limit: SpeechSynthesisRequest.maxPlainTextCharacters
            )
        }
        try validateLocale(request.localeIdentifier)
        guard SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(request.voiceID) else {
            throw SpeechSynthesisError.unsupportedVoice(request.voiceID)
        }
        return trimmed
    }

    private func runStreamingSynthesis(
        _ request: SpeechSynthesisRequest,
        continuation: AsyncThrowingStream<SpeechSynthesisChunk, Error>.Continuation
    ) async throws {
        let trimmed = try validateRequest(request)

        #if arch(arm64) && canImport(FluidAudio)
        try await workerGate.runTurn {
            let turnGeneration = self.control.withLock { st -> UInt64 in
                st.activeRequestID = request.id
                st.activePreemption = nil
                return st.generation
            }
            defer {
                self.control.withLock { st in
                    if st.activeRequestID == request.id {
                        st.activeRequestID = nil
                    }
                    st.cancelledRequestIDs.remove(request.id)
                }
            }

            try self.checkCancellationOrPreemption(requestID: request.id, generation: turnGeneration)

            if self.offlineOnly {
                guard self.storage.isOfflineClosureComplete(
                    routeProfile: self.routeProfile,
                    voiceID: request.voiceID,
                    catalog: self.catalog
                ) else {
                    throw SpeechSynthesisError.modelNotInstalled(
                        "Kokoro \(self.routeProfile.rawValue) pack or voice '\(request.voiceID)' is not installed locally."
                    )
                }
            }

            let manager = self.getOrCreateManager()
            try await manager.initialize(preloadVoices: [request.voiceID], prewarm: [])
            await self.reconcileMutableState(
                on: manager,
                lexiconOverrides: request.lexiconOverrides,
                punctuationPauses: request.punctuationPauses,
                chunkPolicy: request.chunkPolicy
            )

            try self.checkCancellationOrPreemption(requestID: request.id, generation: turnGeneration)

            let speed = Float(request.speakingRate)
            switch request.input {
            case .phonemes:
                let detailed = try await manager.synthesizeFromPhonemesDetailed(
                    trimmed,
                    voice: request.voiceID,
                    speed: speed
                )
                try self.checkCancellationOrPreemption(requestID: request.id, generation: turnGeneration)
                let chunk = SpeechSynthesisChunk(
                    requestID: request.id,
                    chunkIndex: 0,
                    pcmSamples: detailed.samples,
                    sampleRateHz: detailed.sampleRate,
                    tokenIDs: detailed.inputIds,
                    predictedDurations: detailed.predictedDurations,
                    normalizedText: detailed.normalizedText,
                    phonemes: detailed.phonemes,
                    droppedLeadingSilenceFrames: 0,
                    timingProvenance: detailed.predictedDurations.isEmpty ? .segmentEstimated : .providerTokenDurations,
                    isFinal: true
                )
                continuation.yield(chunk)

            case .plainText, .sanitizedSSML:
                var chunkIndex = 0
                let upstreamStream = manager.synthesizeStreaming(
                    text: trimmed,
                    voice: request.voiceID,
                    speed: speed
                )
                var buffered: [KokoroAneSynthesisResult] = []
                for try await part in upstreamStream {
                    try self.checkCancellationOrPreemption(requestID: request.id, generation: turnGeneration)
                    if let prev = buffered.popLast() {
                        continuation.yield(
                            Self.makeChunk(
                                from: prev,
                                requestID: request.id,
                                chunkIndex: chunkIndex,
                                isFinal: false
                            )
                        )
                        chunkIndex += 1
                    }
                    buffered.append(part)
                }
                if let last = buffered.popLast() {
                    try self.checkCancellationOrPreemption(requestID: request.id, generation: turnGeneration)
                    continuation.yield(
                        Self.makeChunk(
                            from: last,
                            requestID: request.id,
                            chunkIndex: chunkIndex,
                            isFinal: true
                        )
                    )
                }
            }
        }
        #else
        _ = trimmed
        throw SpeechSynthesisError.providerUnavailable(
            "FluidAudio Kokoro ANE requires Apple Silicon (arm64)."
        )
        #endif
    }

    private func checkCancellationOrPreemption(requestID: UUID, generation: UInt64) throws {
        try Task.checkCancellation()
        let errorToThrow = control.withLock { st -> SpeechSynthesisError? in
            if st.cancelledRequestIDs.contains(requestID) {
                return .cancelled
            }
            if st.generation != generation {
                if let reason = st.activePreemption {
                    return .resourcePreempted(reason)
                }
                return .cancelled
            }
            return nil
        }
        if let errorToThrow {
            throw errorToThrow
        }
    }

    #if arch(arm64) && canImport(FluidAudio)
    private func getOrCreateManager() -> KokoroAneManager {
        managerLock.withLock { existing in
            if let existing { return existing }
            let computeUnits: KokoroAneComputeUnits = routeProfile.usesGPUForTail ? .aneTailGpu : .aneTailCpu
            let manager = KokoroAneManager(
                variant: .english,
                defaultVoice: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
                directory: storage.modelsRoot,
                computeUnits: computeUnits,
                version: .v3,
                vocoderPrecision: .automatic,
                foldedGenerator: false,
                offlineOnly: offlineOnly
            )
            existing = manager
            return manager
        }
    }

    private func reconcileMutableState(
        on manager: KokoroAneManager,
        lexiconOverrides: [String: String],
        punctuationPauses: [Character: TimeInterval],
        chunkPolicy: SynthesisChunkPolicy
    ) async {
        let diff = control.withLock { st -> (lexiconChanged: Bool, pausesChanged: Bool, policyChanged: Bool) in
            let lex = st.lastAppliedLexicon != lexiconOverrides
            let pauses = st.lastAppliedPauses != punctuationPauses
            let policy = st.lastAppliedChunkPolicy != chunkPolicy
            st.lastAppliedLexicon = lexiconOverrides
            st.lastAppliedPauses = punctuationPauses
            st.lastAppliedChunkPolicy = chunkPolicy
            return (lex, pauses, policy)
        }

        if diff.lexiconChanged {
            await manager.setEnglishCustomLexicon(lexiconOverrides)
        }
        if diff.pausesChanged {
            let durations = punctuationPauses.mapValues { Duration.seconds($0) }
            await manager.setPunctuationPauses(durations)
        }
        if diff.policyChanged {
            let upstreamPolicy: KokoroAneChunkPolicy
            switch chunkPolicy {
            case .sentencePerChunk: upstreamPolicy = .sentencePerChunk
            case .firstSentenceThenPacked: upstreamPolicy = .firstSentenceThenPacked
            case .packed: upstreamPolicy = .packed
            }
            await manager.setChunkPolicy(upstreamPolicy)
        }
    }

    private static func makeChunk(
        from part: KokoroAneSynthesisResult,
        requestID: UUID,
        chunkIndex: Int,
        isFinal: Bool
    ) -> SpeechSynthesisChunk {
        SpeechSynthesisChunk(
            requestID: requestID,
            chunkIndex: chunkIndex,
            pcmSamples: part.samples,
            sampleRateHz: part.sampleRate,
            tokenIDs: part.inputIds,
            predictedDurations: part.predictedDurations,
            normalizedText: part.normalizedText,
            phonemes: part.phonemes,
            droppedLeadingSilenceFrames: 0,
            timingProvenance: part.predictedDurations.isEmpty ? .segmentEstimated : .providerTokenDurations,
            isFinal: isFinal
        )
    }
    #endif
}

// MARK: - FIFO Cancellation-Safe Serial Turn Gate

/// Serializes Core ML inference and `unload()` turns in strict FIFO order while ensuring
/// cancelled waiters resume immediately without hanging or double-resuming.
final class SerialAsyncTurnGate: Sendable {
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct GateState {
        var isBusy: Bool = false
        var waiters: [Waiter] = []
    }

    private let lock = OSAllocatedUnfairLock<GateState>(initialState: GateState())

    func runTurn<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        let acquiredImmediately = lock.withLock { st -> Bool in
            if !st.isBusy {
                st.isBusy = true
                return true
            }
            return false
        }
        if acquiredImmediately { return }

        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let resumeNow = lock.withLock { st -> Bool in
                    if !st.isBusy {
                        st.isBusy = true
                        return true
                    }
                    st.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return false
                }
                if resumeNow {
                    continuation.resume()
                }
            }
        } onCancel: {
            let cancelledWaiter = lock.withLock { st -> CheckedContinuation<Void, Error>? in
                guard let idx = st.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                return st.waiters.remove(at: idx).continuation
            }
            cancelledWaiter?.resume(throwing: SpeechSynthesisError.cancelled)
        }
    }

    private func release() {
        let next = lock.withLock { st -> CheckedContinuation<Void, Error>? in
            if st.waiters.isEmpty {
                st.isBusy = false
                return nil
            }
            return st.waiters.removeFirst().continuation
        }
        next?.resume()
    }
}

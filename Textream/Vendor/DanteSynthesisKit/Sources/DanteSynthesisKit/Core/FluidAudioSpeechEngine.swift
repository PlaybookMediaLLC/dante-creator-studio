import Foundation
import os

#if arch(arm64) && canImport(FluidAudio)
import FluidAudio
#endif

/// On-device FluidAudio Kokoro v3 speech synthesis engine.
///
/// Architecture & concurrency guarantees (`#94` / Council 9):
/// - Runs Core ML inference exclusively off `@MainActor` via a dedicated serial turn gate.
/// - `cancel(requestID:)` and `preempt(reason:)` are synchronous & non-blocking via `OSAllocatedUnfairLock`
///   and cancel active producer `Task` handles immediately.
/// - `unload()` uses a dedicated `unloadEpoch` independent of request cancellations so preemption +
///   cancellation never causes `manager.cleanup()` to be skipped.
/// - Always passes explicit `directory: storage.modelsRoot` (never `nil`), explicit `computeUnits`
///   derived from `routeProfile` (never `.default`), `version: .v3`, `foldedGenerator: false`,
///   `vocoderPrecision`, and `offlineOnly: true`.
/// - Reconciles `(lexiconOverrides, punctuationPauses, chunkPolicy)` on **every** call.
/// - Streams chunks immediately without 1-chunk lookahead delay for optimal TTFA.
public final class FluidAudioSpeechEngine: PhonemeInspectableEngine, @unchecked Sendable {
    public nonisolated let providerID: SpeechSynthesisProviderID = .fluidAudioKokoroV3

    public static let nativeSampleRateHz: Int = 24_000

    private struct ControlState: Sendable {
        var preemptionEpoch: UInt64 = 0
        var unloadEpoch: UInt64 = 0
        var activeRequestID: UUID?
        var activeTasks: [UUID: Task<Void, Never>] = [:]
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
                throw Self.mapUpstreamError(error)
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
        try Self.validate(request: request)
        var chunks: [SpeechSynthesisChunk] = []
        var allSamples: [Float] = []

        for try await chunk in synthesizeChunks(request) {
            chunks.append(chunk)
            allSamples.append(contentsOf: chunk.pcmSamples)
        }
        guard !allSamples.isEmpty else {
            throw SpeechSynthesisError.audioConversionFailed("Synthesis completed with zero PCM samples.")
        }

        return SpeechSynthesisResult(
            pcmSamples: allSamples,
            sampleRateHz: Self.nativeSampleRateHz,
            channelCount: 1,
            provider: .fluidAudioKokoroV3,
            modelRevision: catalog.kokoroAneV3Pins.revision,
            voiceID: request.voiceID,
            chunks: chunks,
            timingProvenance: .providerTokenDurations
        )
    }

    public nonisolated func synthesizeChunks(_ request: SpeechSynthesisRequest) -> BoundedSynthesisStream {
        let enqueueEpoch = control.withLock { $0.preemptionEpoch }
        return BoundedSynthesisStream(
            bufferingPolicy: .bufferingOldest(2),
            onCancel: { [weak self] in
                self?.cancel(requestID: request.id)
            },
            producer: { [weak self] continuation in
                guard let self else {
                    continuation.finish(throwing: SpeechSynthesisError.cancelled)
                    return
                }
                let task = Task.detached(priority: .userInitiated) { [weak self] in
                    guard let self else {
                        continuation.finish(throwing: SpeechSynthesisError.cancelled)
                        return
                    }
                    defer {
                        self.control.withLock { st in
                            st.activeTasks.removeValue(forKey: request.id)
                        }
                    }
                    do {
                        try await self.runStreamingSynthesis(
                            request,
                            enqueueEpoch: enqueueEpoch,
                            continuation: continuation
                        )
                        continuation.finish()
                    } catch {
                        continuation.finish(throwing: error)
                    }
                }
                let shouldCancelImmediately = self.control.withLock { st -> Bool in
                    if st.cancelledRequestIDs.contains(request.id) || st.preemptionEpoch != enqueueEpoch {
                        return true
                    }
                    st.activeTasks[request.id] = task
                    return false
                }
                if shouldCancelImmediately {
                    task.cancel()
                }
            }
        )
    }

    public nonisolated func cancel(requestID: UUID) {
        let taskToCancel = control.withLock { st -> Task<Void, Never>? in
            st.cancelledRequestIDs.insert(requestID)
            return st.activeTasks.removeValue(forKey: requestID)
        }
        taskToCancel?.cancel()
    }

    public nonisolated func preempt(reason: PreemptionReason) {
        let tasksToCancel = control.withLock { st -> [Task<Void, Never>] in
            st.preemptionEpoch &+= 1
            st.activePreemption = reason
            let tasks = Array(st.activeTasks.values)
            st.activeTasks.removeAll()
            return tasks
        }
        for task in tasksToCancel {
            task.cancel()
        }
    }

    public func unload() async {
        // Bump dedicated unloadEpoch (independent of per-request cancel) so preemption +
        // cancellation never skips manager.cleanup().
        let targetUnloadEpoch = control.withLock { st -> UInt64 in
            st.unloadEpoch &+= 1
            return st.unloadEpoch
        }
        preempt(reason: .modelUnload)

        try? await workerGate.runTurn {
            let shouldCleanup = self.control.withLock { $0.unloadEpoch == targetUnloadEpoch }
            guard shouldCleanup else { return }

            #if arch(arm64) && canImport(FluidAudio)
            let existing = self.managerLock.withLockUnchecked { manager -> KokoroAneManager? in
                let old = manager
                manager = nil
                return old
            }
            if let existing {
                await existing.cleanup()
            }
            #endif

            self.control.withLock { st in
                if st.unloadEpoch == targetUnloadEpoch {
                    st.isLoaded = false
                    st.lastAppliedLexicon = [:]
                    st.lastAppliedPauses = [:]
                    st.lastAppliedChunkPolicy = .firstSentenceThenPacked
                }
            }
        }
    }

    // MARK: - PhonemeInspectableEngine

    public func previewPhonemes(
        for text: String,
        localeIdentifier: String,
        lexiconOverrides: [String: String]
    ) async throws -> String {
        guard localeIdentifier.lowercased().hasPrefix("en") else {
            throw SpeechSynthesisError.unsupportedLocale(localeIdentifier)
        }
        #if arch(arm64) && canImport(FluidAudio)
        return try await workerGate.runTurn {
            try await self.ensureLoadedOnWorker(voiceID: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID)
            let manager = self.getOrCreateManager()
            await self.reconcileMutableState(
                manager: manager,
                lexiconOverrides: lexiconOverrides,
                punctuationPauses: [:],
                chunkPolicy: .sentencePerChunk
            )
            do {
                return try await manager.phonemes(for: text)
            } catch {
                throw Self.mapUpstreamError(error)
            }
        }
        #else
        throw SpeechSynthesisError.providerUnavailable("Phoneme preview requires Apple Silicon FluidAudio runtime.")
        #endif
    }

    public func validVocabularyScalars(for localeIdentifier: String) async throws -> Set<Character> {
        guard localeIdentifier.lowercased().hasPrefix("en") else {
            throw SpeechSynthesisError.unsupportedLocale(localeIdentifier)
        }
        #if arch(arm64) && canImport(FluidAudio)
        return try await workerGate.runTurn {
            try await self.ensureLoadedOnWorker(voiceID: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID)
            let manager = self.getOrCreateManager()
            do {
                let vocab = try await manager.vocabularyMap()
                return Set(vocab.keys)
            } catch {
                throw Self.mapUpstreamError(error)
            }
        }
        #else
        throw SpeechSynthesisError.providerUnavailable("Vocabulary inspection requires Apple Silicon FluidAudio runtime.")
        #endif
    }

    // MARK: - Private Worker Execution

    private static func validate(request: SpeechSynthesisRequest) throws {
        let trimmed = request.input.rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SpeechSynthesisError.emptyInput }
        guard trimmed.count <= SpeechSynthesisRequest.maxPlainTextCharacters else {
            throw SpeechSynthesisError.inputTooLong(
                count: trimmed.count,
                limit: SpeechSynthesisRequest.maxPlainTextCharacters
            )
        }
        guard request.localeIdentifier.lowercased().hasPrefix("en") else {
            throw SpeechSynthesisError.unsupportedLocale(request.localeIdentifier)
        }
        guard SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(request.voiceID) else {
            throw SpeechSynthesisError.unsupportedVoice(request.voiceID)
        }
    }

    private func checkInterruption(requestID: UUID, enqueueEpoch: UInt64) throws {
        let interruptError: SpeechSynthesisError? = control.withLock { st in
            if st.cancelledRequestIDs.contains(requestID) {
                return .cancelled
            }
            if st.preemptionEpoch != enqueueEpoch {
                return .resourcePreempted(st.activePreemption ?? .userStopped)
            }
            return nil
        }
        if let interruptError {
            throw interruptError
        }
        if Task.isCancelled {
            throw SpeechSynthesisError.cancelled
        }
    }

    private func runStreamingSynthesis(
        _ request: SpeechSynthesisRequest,
        enqueueEpoch: UInt64,
        continuation: AsyncThrowingStream<SpeechSynthesisChunk, Error>.Continuation
    ) async throws {
        try Self.validate(request: request)
        try checkInterruption(requestID: request.id, enqueueEpoch: enqueueEpoch)

        #if arch(arm64) && canImport(FluidAudio)
        try await workerGate.runTurn {
            try self.checkInterruption(requestID: request.id, enqueueEpoch: enqueueEpoch)
            self.control.withLock { st in
                st.activeRequestID = request.id
            }
            defer {
                self.control.withLock { st in
                    if st.activeRequestID == request.id {
                        st.activeRequestID = nil
                    }
                    st.cancelledRequestIDs.remove(request.id)
                }
            }

            try await self.ensureLoadedOnWorker(voiceID: request.voiceID)
            let manager = self.getOrCreateManager()
            await self.reconcileMutableState(
                manager: manager,
                lexiconOverrides: request.lexiconOverrides,
                punctuationPauses: request.punctuationPauses,
                chunkPolicy: request.chunkPolicy
            )

            switch request.input {
            case .phonemes(let ipa):
                try self.checkInterruption(requestID: request.id, enqueueEpoch: enqueueEpoch)
                let detailed: KokoroAneSynthesisResult
                do {
                    detailed = try await manager.synthesizeFromPhonemesDetailed(
                        ipa,
                        voice: request.voiceID,
                        speed: Float(request.speakingRate)
                    )
                } catch {
                    throw Self.mapUpstreamError(error)
                }
                let trimmed = detailed.droppingLeadingSilence()
                let chunk = SpeechSynthesisChunk(
                    requestID: request.id,
                    chunkIndex: 0,
                    pcmSamples: trimmed.samples,
                    sampleRateHz: Self.nativeSampleRateHz,
                    tokenIDs: trimmed.inputIds,
                    predictedDurations: trimmed.predictedDurations,
                    normalizedText: trimmed.normalizedText,
                    phonemes: ipa,
                    droppedLeadingSilenceFrames: max(0, detailed.samples.count - trimmed.samples.count),
                    timingProvenance: .providerTokenDurations,
                    isFinal: true
                )
                continuation.yield(chunk)

            case .plainText(let text), .sanitizedSSML(let text):
                let upstreamStream = manager.synthesizeStreaming(
                    text: text,
                    voice: request.voiceID,
                    speed: Float(request.speakingRate)
                )

                var chunkIndex = 0
                do {
                    for try await rawResult in upstreamStream {
                        try self.checkInterruption(requestID: request.id, enqueueEpoch: enqueueEpoch)
                        // FluidAudio's synthesizeV3Chunks already trims utterance-initial silence on chunkIndex > 0.
                        let chunk = SpeechSynthesisChunk(
                            requestID: request.id,
                            chunkIndex: chunkIndex,
                            pcmSamples: rawResult.samples,
                            sampleRateHz: Self.nativeSampleRateHz,
                            tokenIDs: rawResult.inputIds,
                            predictedDurations: rawResult.predictedDurations,
                            normalizedText: rawResult.normalizedText,
                            phonemes: rawResult.phonemes,
                            droppedLeadingSilenceFrames: 0,
                            timingProvenance: .providerTokenDurations,
                            isFinal: false
                        )
                        continuation.yield(chunk)
                        chunkIndex += 1
                    }
                } catch {
                    throw Self.mapUpstreamError(error)
                }
            }
        }
        #else
        throw SpeechSynthesisError.providerUnavailable(
            "FluidAudio Kokoro ANE is unavailable on this architecture; route through AppleSpeechEngine."
        )
        #endif
    }

    private static func mapUpstreamError(_ error: Error) -> Error {
        if error is SpeechSynthesisError || error is CancellationError {
            return error
        }
        let msg = error.localizedDescription
        if msg.localizedCaseInsensitiveContains("offline") || msg.localizedCaseInsensitiveContains("missing") {
            return SpeechSynthesisError.modelNotInstalled(msg)
        }
        return SpeechSynthesisError.inferenceFailed(msg)
    }

    #if arch(arm64) && canImport(FluidAudio)
    private func ensureLoadedOnWorker(voiceID: String) async throws {
        if offlineOnly {
            guard storage.isOfflineClosureComplete(routeProfile: routeProfile, voiceID: voiceID, catalog: catalog) else {
                throw SpeechSynthesisError.modelNotInstalled(
                    "Kokoro \(routeProfile.rawValue) offline closure missing for voice '\(voiceID)'."
                )
            }
        }
        let alreadyLoaded = control.withLock { $0.isLoaded }
        if !alreadyLoaded {
            let manager = getOrCreateManager()
            do {
                try await manager.initialize(preloadVoices: [voiceID], prewarm: [])
            } catch {
                throw Self.mapUpstreamError(error)
            }
            control.withLock { $0.isLoaded = true }
        }
    }

    private func getOrCreateManager() -> KokoroAneManager {
        managerLock.withLockUnchecked { existing in
            if let existing { return existing }
            let computeUnits: KokoroAneComputeUnits = routeProfile.usesGPUForTail ? .aneTailGpu : .aneTailCpu
            let created = KokoroAneManager(
                variant: .english,
                defaultVoice: SpeechVoiceCatalog.defaultKokoroEnglishVoiceID,
                directory: storage.modelsRoot,
                computeUnits: computeUnits,
                version: .v3,
                vocoderPrecision: .automatic,
                foldedGenerator: false,
                offlineOnly: offlineOnly
            )
            existing = created
            return created
        }
    }

    private func reconcileMutableState(
        manager: KokoroAneManager,
        lexiconOverrides: [String: String],
        punctuationPauses: [Character: TimeInterval],
        chunkPolicy: SynthesisChunkPolicy
    ) async {
        let diff = control.withLock { st -> (lexiconChanged: Bool, pausesChanged: Bool, policyChanged: Bool) in
            let l = st.lastAppliedLexicon != lexiconOverrides
            let p = st.lastAppliedPauses != punctuationPauses
            let c = st.lastAppliedChunkPolicy != chunkPolicy
            st.lastAppliedLexicon = lexiconOverrides
            st.lastAppliedPauses = punctuationPauses
            st.lastAppliedChunkPolicy = chunkPolicy
            return (l, p, c)
        }

        if diff.lexiconChanged {
            await manager.setEnglishCustomLexicon(lexiconOverrides)
        }
        if diff.pausesChanged {
            let durationPauses = punctuationPauses.mapValues { Duration.seconds($0) }
            await manager.setPunctuationPauses(durationPauses)
        }
        if diff.policyChanged {
            let upstreamPolicy: KokoroAneChunkPolicy
            switch chunkPolicy {
            case .sentencePerChunk:
                upstreamPolicy = .sentencePerChunk
            case .firstSentenceThenPacked:
                upstreamPolicy = .firstSentenceThenPacked
            case .packed:
                upstreamPolicy = .packed
            }
            await manager.setChunkPolicy(upstreamPolicy)
        }
    }
    #endif
}

// MARK: - FIFO Serial Async Turn Gate (Cancellation-Safe, Single-Resume Lock)

/// Serializes async Core ML / speech turns with FIFO waiters, cancellation-safe wakeups
/// (even when cancellation fires before registration), and single-resume protection.
public final class SerialAsyncTurnGate: Sendable {
    private struct Waiter: Sendable {
        let id: UUID
        let continuation: CheckedContinuation<Void, Error>
    }

    private struct GateState: Sendable {
        var isBusy: Bool = false
        var waiters: [Waiter] = []
        var preCancelledIDs: Set<UUID> = []
    }

    private let lock = OSAllocatedUnfairLock<GateState>(initialState: GateState())

    public init() {}

    public func runTurn<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        return try await operation()
    }

    private func acquire() async throws {
        try Task.checkCancellation()
        let waiterID = UUID()

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                enum Action { case resumeNow, resumeCancelled, parked }
                let action: Action = lock.withLockUnchecked { st in
                    if st.preCancelledIDs.remove(waiterID) != nil || Task.isCancelled {
                        return .resumeCancelled
                    }
                    if !st.isBusy {
                        st.isBusy = true
                        return .resumeNow
                    }
                    st.waiters.append(Waiter(id: waiterID, continuation: continuation))
                    return .parked
                }
                switch action {
                case .resumeNow:
                    continuation.resume(returning: ())
                case .resumeCancelled:
                    continuation.resume(throwing: SpeechSynthesisError.cancelled)
                case .parked:
                    break
                }
            }
        } onCancel: {
            let cancelledCont: CheckedContinuation<Void, Error>? = lock.withLockUnchecked { st in
                if let idx = st.waiters.firstIndex(where: { $0.id == waiterID }) {
                    return st.waiters.remove(at: idx).continuation
                }
                st.preCancelledIDs.insert(waiterID)
                return nil
            }
            cancelledCont?.resume(throwing: SpeechSynthesisError.cancelled)
        }
    }

    private func release() {
        let nextCont: CheckedContinuation<Void, Error>? = lock.withLockUnchecked { st in
            if st.waiters.isEmpty {
                st.isBusy = false
                return nil
            }
            return st.waiters.removeFirst().continuation
        }
        nextCont?.resume(returning: ())
    }
}

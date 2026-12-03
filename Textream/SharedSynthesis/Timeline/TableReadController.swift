//
//  TableReadController.swift
//  Dante for Creators
//
//  Synchronized Table-Read & Audition controller (`#96`):
//  - Uses exact Phase A `DanteSynthesisKit` APIs (`SpeechResourcePriority.interactiveAudition`,
//    `SpeechSynthesisCapabilityRegistry.evaluate(hardware: .current(), ...)`, exact
//    `SpeechSynthesisRequest` argument order, `TimingProvenance -> DanteTimingProvenance` mapping).
//  - Calls `engine.initialize()`, resamples non-24 kHz audio cleanly, preserves `.selection`
//    `(pageIndex, rawUTF16Location)`, cancels in-flight `activeRequestID` on stop/handoff,
//    holds `activeLease` through playback, and keeps `AudioInputGate` closed through acoustic
//    drain during `handoffToTeleprompter`.
//  - Exposes `onPlaybackStarted` and `onPlaybackFinishedAndDrained` hooks for `RehearsalCoordinator`.
//

import CryptoKit
import DanteSynthesisKit
import Foundation
import Observation

nonisolated enum TableReadSelectionMode: Equatable, Sendable {
    case wholeScript
    case selection(pageIndex: Int, rawUTF16Range: NSRange)
    case abLoop(startSample: Int64, endSample: Int64)
}

@Observable
@MainActor
final class TableReadController {
    private(set) var isSynthesizing: Bool = false
    private(set) var isPlaying: Bool = false
    private(set) var isPaused: Bool = false
    private(set) var synthesisProgress: Double = 0
    private(set) var statusMessage: String?
    private(set) var errorMessage: String?
    private(set) var timeline: NarrationTimeline?
    private(set) var activePageIndex: Int = 0
    private(set) var activeHighlightRange: NSRange?
    private(set) var currentSampleOffset: Int64 = 0
    private(set) var cacheHitsLastRun: Int = 0
    private(set) var cacheMissesLastRun: Int = 0

    var abLoopRange: ClosedRange<Int64>?
    var selectedVoiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID
    var speakingRate: Double = 1.0
    var localeIdentifier: String = "en-US"

    /// Lifecycle hooks consumed by `RehearsalCoordinator` (`#98`).
    @ObservationIgnored var onPlaybackStarted: (@MainActor () -> Void)?
    @ObservationIgnored var onPlaybackFinishedAndDrained: (@MainActor () -> Void)?
    @ObservationIgnored var onSynthesisFailed: (@MainActor (String) -> Void)?

    @ObservationIgnored private let player: NarrationAudioPlayer
    @ObservationIgnored private let cache: NarrationSegmentCache
    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let arbiter: SpeechResourceArbiter
    @ObservationIgnored private let injectedEngine: (any SpeechSynthesisEngine)?
    @ObservationIgnored private var activeEngine: (any SpeechSynthesisEngine)?
    @ObservationIgnored private var activeRequestID: UUID?
    @ObservationIgnored private var activeLease: SpeechResourceLease?
    @ObservationIgnored private var synthesisTask: Task<Void, Never>?
    @ObservationIgnored private var assembledPCM: [Float] = []

    init(
        engine: (any SpeechSynthesisEngine)? = nil,
        cache: NarrationSegmentCache = NarrationSegmentCache(),
        routingCoordinator: AudioRoutingCoordinator = .shared,
        arbiter: SpeechResourceArbiter = .shared
    ) {
        self.injectedEngine = engine
        self.activeEngine = engine
        self.cache = cache
        self.routingCoordinator = routingCoordinator
        self.arbiter = arbiter
        self.player = NarrationAudioPlayer(routingCoordinator: routingCoordinator)

        self.player.onSampleProgress = { [weak self] sample in
            self?.handleSampleProgress(sample)
        }
        self.player.onPlaybackFinished = { [weak self] in
            self?.handlePlaybackFinished()
        }
        self.player.onPlaybackHalted = { [weak self] reason in
            self?.handlePlaybackHalted(reason)
        }
    }

    var currentSeconds: Double {
        guard let timeline, timeline.sampleRateHz > 0 else { return 0 }
        return Double(currentSampleOffset) / Double(timeline.sampleRateHz)
    }

    var totalSeconds: Double {
        timeline?.durationSeconds ?? 0
    }

    /// Synthesizes (reusing cached untouched segments) and begins synchronized Table-Read playback.
    func startTableRead(
        scriptID: UUID,
        pages: [String],
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        selection: TableReadSelectionMode = .wholeScript,
        autoPlay: Bool = true
    ) {
        stop()
        errorMessage = nil
        statusMessage = "Preparing narration…"

        // Clear any stale A/B loop when starting a non-loop read
        if case .abLoop(let s0, let s1) = selection, s1 > s0 {
            abLoopRange = s0...s1
        } else {
            abLoopRange = nil
        }

        synthesisTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.buildTimelineAndOptionallyPlay(
                scriptID: scriptID,
                pages: pages,
                dictionary: dictionary,
                selection: selection,
                autoPlay: autoPlay
            )
        }
    }

    func togglePlayPause() {
        if isPlaying {
            player.pause()
            isPlaying = false
            isPaused = true
        } else if isPaused || !assembledPCM.isEmpty {
            do {
                let startSample = abLoopRange?.lowerBound ?? currentSampleOffset
                try player.play(fromCanonicalSample: startSample)
                isPlaying = true
                isPaused = false
                onPlaybackStarted?()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    func seek(toSeconds seconds: Double) {
        guard let timeline else { return }
        let sample = Int64((max(0, seconds) * Double(timeline.sampleRateHz)).rounded())
        currentSampleOffset = max(0, min(timeline.totalSamples, sample))
        updateHighlight(forSample: currentSampleOffset)
        try? player.seek(toCanonicalSample: currentSampleOffset)
    }

    func markTimelineStaleIfSourceChanged(pages: [String]) {
        guard var current = timeline else { return }
        let newHash = Self.sourceRevisionHash(pages: pages)
        if current.sourceRevisionHash != newHash {
            current.isStale = true
            timeline = current
            activeHighlightRange = nil
        }
    }

    func stop() {
        cancelInFlightSynthesis()
        player.stopImmediately(notifyReason: nil)
        isSynthesizing = false
        isPlaying = false
        isPaused = false
        isHandoffPending = false
        pendingHandoffCallbacks.removeAll()
        activeHighlightRange = nil
        statusMessage = nil
        releaseLeaseIfHeld()
    }

    private(set) var isHandoffPending: Bool = false
    @ObservationIgnored private var pendingHandoffCallbacks: [@MainActor () -> Void] = []

    /// Deterministic Table-Read -> Teleprompter human-read handshake (`#96`, `#101a`):
    /// stops playback while keeping `AudioInputGate` CLOSED, drains the hardware acoustic tail,
    /// clears editor highlight, releases the lease, and invokes `onReadyForTeleprompter` ONLY
    /// after isolation drain completes (zero Smart Follow creep).
    /// Coalesces double-triggered calls during an active drain window (`PERF-P1-3`).
    func handoffToTeleprompter(onReadyForTeleprompter: @escaping @MainActor () -> Void) {
        if isHandoffPending {
            pendingHandoffCallbacks.append(onReadyForTeleprompter)
            return
        }
        cancelInFlightSynthesis()
        isSynthesizing = false
        let needsDrain = isPlaying || routingCoordinator.isAcousticDrainPending
        if isPlaying {
            player.stopForDrain()
        } else {
            player.stopImmediately(notifyReason: nil)
        }
        isPlaying = false
        isPaused = false
        activeHighlightRange = nil
        currentSampleOffset = 0
        releaseLeaseIfHeld()

        if needsDrain {
            isHandoffPending = true
            pendingHandoffCallbacks = [onReadyForTeleprompter]
            routingCoordinator.finishSynthesisPlaybackAndDrain { [weak self] in
                guard let self else { return }
                let callbacks = self.pendingHandoffCallbacks
                self.pendingHandoffCallbacks.removeAll()
                self.isHandoffPending = false
                callbacks.last?()
            }
        } else {
            onReadyForTeleprompter()
        }
    }

    // MARK: - Synthesis Pipeline

    private func buildTimelineAndOptionallyPlay(
        scriptID: UUID,
        pages: [String],
        dictionary: PronunciationDictionary,
        selection: TableReadSelectionMode,
        autoPlay: Bool
    ) async {
        isSynthesizing = true
        synthesisProgress = 0
        cacheHitsLastRun = 0
        cacheMissesLastRun = 0

        // Acquire `.interactiveAudition` lease (returns nil if recording or live ASR holds priority)
        releaseLeaseIfHeld()
        guard let lease = arbiter.acquireLease(priority: .interactiveAudition, label: "table-read") else {
            isSynthesizing = false
            let msg = "Table Read is paused while recording or live speech tracking is active."
            errorMessage = msg
            onSynthesisFailed?(msg)
            return
        }
        activeLease = lease

        let (engine, routeProfileTag) = resolveEngine()
        do {
            try await engine.initialize()
        } catch {
            isSynthesizing = false
            releaseLeaseIfHeld()
            if !Task.isCancelled {
                errorMessage = error.localizedDescription
                onSynthesisFailed?(error.localizedDescription)
            }
            return
        }

        // Load vocabulary scalars from Kokoro when available (for IPA validation & Mandarin delimiters)
        var allowedVocab: Set<Character>? = nil
        var vocabMap: [Character: Int32] = [:]
        if let inspectable = engine as? any PhonemeInspectableEngine,
           let scalars = try? await inspectable.validVocabularyScalars(for: localeIdentifier) {
            allowedVocab = scalars
            if scalars.contains(" ") { vocabMap[" "] = 16 }
            if scalars.contains("/") { vocabMap["/"] = 17 }
        }

        // Plan units preserving exact `(pageIndex, rawUTF16Location)` even in `.selection` mode!
        let plannedUnits: [PlannedSynthesisUnit]
        do {
            switch selection {
            case .wholeScript, .abLoop:
                plannedUnits = try SpeechSynthesisPlanner.plan(
                    pages: pages,
                    scriptID: scriptID,
                    localeIdentifier: localeIdentifier,
                    speakingRate: speakingRate,
                    dictionary: dictionary,
                    allowedVocabulary: allowedVocab
                )
            case .selection(let pageIdx, let requestedRange):
                if pageIdx >= 0 && pageIdx < pages.count {
                    let pageStr = pages[pageIdx]
                    let ns = pageStr as NSString
                    let safeLoc = max(0, min(requestedRange.location, ns.length))
                    let safeEnd = max(safeLoc, min(requestedRange.location + requestedRange.length, ns.length))
                    let composedRange = safeEnd > safeLoc
                        ? ns.rangeOfComposedCharacterSequences(for: NSRange(location: safeLoc, length: safeEnd - safeLoc))
                        : NSRange(location: 0, length: ns.length)
                    let snippet = ns.substring(with: composedRange)
                    plannedUnits = try SpeechSynthesisPlanner.planPage(
                        rawText: snippet,
                        pageIndex: pageIdx,
                        scriptID: scriptID,
                        localeIdentifier: localeIdentifier,
                        speakingRate: speakingRate,
                        dictionary: dictionary,
                        allowedVocabulary: allowedVocab,
                        baseUTF16Offset: composedRange.location
                    )
                } else {
                    plannedUnits = try SpeechSynthesisPlanner.plan(
                        pages: pages,
                        scriptID: scriptID,
                        localeIdentifier: localeIdentifier,
                        speakingRate: speakingRate,
                        dictionary: dictionary,
                        allowedVocabulary: allowedVocab
                    )
                }
            }
        } catch {
            isSynthesizing = false
            releaseLeaseIfHeld()
            errorMessage = error.localizedDescription
            onSynthesisFailed?(error.localizedDescription)
            return
        }

        guard !plannedUnits.isEmpty else {
            isSynthesizing = false
            releaseLeaseIfHeld()
            let msg = "Add spoken text before starting Table Read."
            errorMessage = msg
            onSynthesisFailed?(msg)
            return
        }

        let canonicalSampleRateHz = 24_000
        var pcmOut: [Float] = []
        var builtSegments: [NarrationSegment] = []
        var overallProvenance: DanteTimingProvenance = .providerTokenDurations
        let rateMilli = Int((speakingRate * 1000.0).rounded())

        for (idx, unit) in plannedUnits.enumerated() {
            if Task.isCancelled {
                isSynthesizing = false
                releaseLeaseIfHeld()
                return
            }

            let leadingSilenceSamples = Int64((unit.explicitLeadingSilenceSeconds * Double(canonicalSampleRateHz)).rounded())
            let trailingSilenceSamples = Int64((unit.explicitTrailingSilenceSeconds * Double(canonicalSampleRateHz)).rounded())

            // Silence-only unit (e.g. `[demo 15s]` slide)
            if unit.synthesisText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let totalSil = max(0, leadingSilenceSamples + trailingSilenceSamples)
                let startSample = Int64(pcmOut.count)
                if totalSil > 0 {
                    pcmOut.append(contentsOf: repeatElement(Float(0), count: Int(totalSil)))
                }
                builtSegments.append(NarrationSegment(
                    id: unit.id,
                    pageIndex: unit.pageIndex,
                    rawUTF16Location: unit.rawUTF16Location,
                    rawUTF16Length: unit.rawUTF16Length,
                    spokenText: "",
                    explicitLeadingSilenceSamples: leadingSilenceSamples,
                    explicitTrailingSilenceSamples: trailingSilenceSamples,
                    leadingSilenceTrimSamples: 0,
                    audioStartSample: startSample + leadingSilenceSamples,
                    audioSampleCount: 0,
                    contentKey: "silence-\(totalSil)",
                    wordAlignments: nil,
                    speakerRole: unit.speakerRole,
                    timingProvenance: .segmentEstimated
                ))
                synthesisProgress = Double(idx + 1) / Double(plannedUnits.count)
                continue
            }

            let keyInput = SegmentCacheKeyInput(
                providerID: engine.providerID.rawValue,
                modelRevision: engine.providerID == .fluidAudioKokoroV3 ? "kokoro-v3-pinned" : "apple-system",
                routeProfile: routeProfileTag,
                vocoderPrecision: "automatic",
                foldedGenerator: false,
                localeVariant: localeIdentifier,
                voiceID: selectedVoiceID,
                speakingRateMilli: rateMilli,
                chunkPolicy: SynthesisChunkPolicy.sentencePerChunk.rawValue,
                punctuationPausesMilli: [:],
                normalizedSpokenText: unit.synthesisText,
                phonemeOverride: "",
                boundaryContextHint: idx == 0 ? "start" : "cont",
                matchedSegmentLexiconHash: unit.matchedLexiconHash
            )
            let contentKey = keyInput.canonicalSHA256Key()

            let segPCM: [Float]
            let tokenIDs: [Int32]?
            let predDurations: [Int32]?
            let normText: String?
            let segProvenance: DanteTimingProvenance
            let droppedLeadingSamples: Int

            if let cached = await cache.load(contentKey: contentKey) {
                cacheHitsLastRun += 1
                segPCM = cached.metadata.sampleRateHz == canonicalSampleRateHz
                    ? cached.pcmSamples
                    : NarrationAudioPlayer.resampleSamples(cached.pcmSamples, fromSampleRateHz: cached.metadata.sampleRateHz, toSampleRateHz: canonicalSampleRateHz)
                tokenIDs = cached.metadata.tokenIDs
                predDurations = cached.metadata.predictedDurations
                normText = cached.metadata.normalizedText
                segProvenance = cached.metadata.timingProvenance
                droppedLeadingSamples = cached.metadata.droppedLeadingSilenceSamples
            } else {
                cacheMissesLastRun += 1
                let lexicon = engine.providerID == .fluidAudioKokoroV3
                    ? unit.englishLexiconOverrides
                    : unit.appleLexiconOverrides
                let requestID = UUID()
                activeRequestID = requestID
                let request = SpeechSynthesisRequest(
                    id: requestID,
                    input: .plainText(unit.synthesisText),
                    localeIdentifier: localeIdentifier,
                    voiceID: selectedVoiceID,
                    speakingRate: speakingRate,
                    punctuationPauses: [:],
                    lexiconOverrides: lexicon,
                    chunkPolicy: .sentencePerChunk
                )
                do {
                    let result = try await engine.synthesize(request)
                    activeRequestID = nil
                    let normalizedSamples = result.sampleRateHz == canonicalSampleRateHz
                        ? result.pcmSamples
                        : NarrationAudioPlayer.resampleSamples(result.pcmSamples, fromSampleRateHz: result.sampleRateHz, toSampleRateHz: canonicalSampleRateHz)
                    segPCM = normalizedSamples

                    // Only apply single-chunk token durations directly; multi-chunk results fall back cleanly to `.segmentEstimated`
                    if result.chunks.count == 1, let onlyChunk = result.chunks.first {
                        tokenIDs = onlyChunk.tokenIDs.isEmpty ? nil : onlyChunk.tokenIDs
                        predDurations = onlyChunk.predictedDurations.isEmpty ? nil : onlyChunk.predictedDurations
                        normText = onlyChunk.normalizedText ?? unit.synthesisText
                        droppedLeadingSamples = onlyChunk.droppedLeadingSilenceFrames
                        segProvenance = Self.mapTimingProvenance(result.timingProvenance)
                    } else {
                        tokenIDs = nil
                        predDurations = nil
                        normText = unit.synthesisText
                        droppedLeadingSamples = 0
                        segProvenance = .segmentEstimated
                    }

                    let meta = CachedSegmentAudio(
                        contentKey: contentKey,
                        sampleRateHz: canonicalSampleRateHz,
                        pcmSampleCount: segPCM.count,
                        tokenIDs: tokenIDs,
                        predictedDurations: predDurations,
                        normalizedText: normText,
                        timingProvenance: segProvenance,
                        droppedLeadingSilenceSamples: droppedLeadingSamples
                    )
                    await cache.store(metadata: meta, pcmSamples: segPCM)
                } catch {
                    activeRequestID = nil
                    isSynthesizing = false
                    releaseLeaseIfHeld()
                    if !Task.isCancelled {
                        errorMessage = error.localizedDescription
                        onSynthesisFailed?(error.localizedDescription)
                    }
                    return
                }
            }

            if segProvenance != .providerTokenDurations {
                overallProvenance = .segmentEstimated
            }

            if leadingSilenceSamples > 0 {
                pcmOut.append(contentsOf: repeatElement(Float(0), count: Int(leadingSilenceSamples)))
            }
            let audioStartSample = Int64(pcmOut.count)
            pcmOut.append(contentsOf: segPCM)
            if trailingSilenceSamples > 0 {
                pcmOut.append(contentsOf: repeatElement(Float(0), count: Int(trailingSilenceSamples)))
            }

            let alignments = KokoroAlignmentBuilder.alignChunk(
                tokenIDs: tokenIDs,
                predictedDurations: predDurations,
                normalizedText: normText,
                pcmSampleCount: segPCM.count,
                chunkStartSample: audioStartSample,
                wordMappings: unit.wordMappings,
                vocabularyMap: vocabMap,
                isMandarin: localeIdentifier.lowercased().hasPrefix("zh"),
                droppedLeadingSilenceSamples: droppedLeadingSamples
            )

            builtSegments.append(NarrationSegment(
                id: unit.id,
                pageIndex: unit.pageIndex,
                rawUTF16Location: unit.rawUTF16Location,
                rawUTF16Length: unit.rawUTF16Length,
                spokenText: unit.originalSpokenText,
                explicitLeadingSilenceSamples: leadingSilenceSamples,
                explicitTrailingSilenceSamples: trailingSilenceSamples,
                leadingSilenceTrimSamples: Int64(droppedLeadingSamples),
                audioStartSample: audioStartSample,
                audioSampleCount: Int64(segPCM.count),
                contentKey: contentKey,
                wordAlignments: alignments,
                speakerRole: unit.speakerRole,
                timingProvenance: alignments != nil ? segProvenance : .segmentEstimated
            ))

            synthesisProgress = Double(idx + 1) / Double(plannedUnits.count)
        }

        let builtTimeline = NarrationTimeline(
            scriptID: scriptID,
            sourceRevisionHash: Self.sourceRevisionHash(pages: pages),
            sampleRateHz: canonicalSampleRateHz,
            segments: builtSegments,
            totalSamples: Int64(pcmOut.count),
            timingProvenance: overallProvenance,
            isStale: false
        )

        self.assembledPCM = pcmOut
        self.timeline = builtTimeline
        self.isSynthesizing = false
        self.statusMessage = nil
        player.load(canonicalPCM: pcmOut, sampleRateHz: canonicalSampleRateHz)

        if autoPlay && !pcmOut.isEmpty {
            do {
                let startSample = abLoopRange?.lowerBound ?? 0
                try player.play(fromCanonicalSample: startSample)
                isPlaying = true
                isPaused = false
                onPlaybackStarted?()
            } catch {
                releaseLeaseIfHeld()
                errorMessage = error.localizedDescription
                onSynthesisFailed?(error.localizedDescription)
            }
        } else {
            releaseLeaseIfHeld()
            if autoPlay {
                onPlaybackFinishedAndDrained?()
            }
        }
    }

    private func resolveEngine() -> (any SpeechSynthesisEngine, String) {
        if let injectedEngine {
            return (injectedEngine, injectedEngine.providerID.rawValue)
        }
        let capability = SpeechSynthesisCapabilityRegistry.evaluate(
            hardware: .current(),
            isKokoroPackInstalled: true
        )
        if capability.kokoroEligible,
           let routeProfile = capability.routeProfile,
           SynthesisStorageController.shared.isOfflineClosureComplete(
               routeProfile: routeProfile,
               voiceID: selectedVoiceID,
               catalog: .bundled
           ) {
            if let existingKokoro = activeEngine as? FluidAudioSpeechEngine,
               existingKokoro.routeProfile == routeProfile {
                return (existingKokoro, routeProfile.rawValue)
            }
            let kokoro = FluidAudioSpeechEngine(
                storage: .shared,
                routeProfile: routeProfile,
                catalog: .bundled,
                offlineOnly: true
            )
            activeEngine = kokoro
            return (kokoro, routeProfile.rawValue)
        }
        if let existingApple = activeEngine as? AppleSpeechEngine {
            return (existingApple, "apple-system")
        }
        let apple = AppleSpeechEngine()
        activeEngine = apple
        return (apple, "apple-system")
    }

    private func cancelInFlightSynthesis() {
        if let reqID = activeRequestID {
            activeRequestID = nil
            activeEngine?.cancel(requestID: reqID)
        }
        synthesisTask?.cancel()
        synthesisTask = nil
    }

    private func handleSampleProgress(_ sample: Int64) {
        if currentSampleOffset != sample {
            currentSampleOffset = sample
        }
        updateHighlight(forSample: sample)

        if let loop = abLoopRange, sample >= loop.upperBound, isPlaying {
            try? player.seek(toCanonicalSample: loop.lowerBound)
        }
    }

    private func updateHighlight(forSample sample: Int64) {
        if let hit = timeline?.activeHighlightRange(atSample: sample) {
            if activePageIndex != hit.pageIndex {
                activePageIndex = hit.pageIndex
            }
            if activeHighlightRange != hit.rawUTF16Range {
                activeHighlightRange = hit.rawUTF16Range
            }
        } else if activeHighlightRange != nil {
            activeHighlightRange = nil
        }
    }

    private func handlePlaybackFinished() {
        if let loop = abLoopRange, !assembledPCM.isEmpty {
            try? player.play(fromCanonicalSample: loop.lowerBound)
            return
        }
        isPlaying = false
        isPaused = false
        activeHighlightRange = nil
        releaseLeaseIfHeld()
        onPlaybackFinishedAndDrained?()
    }

    private func handlePlaybackHalted(_ reason: String) {
        isPlaying = false
        isPaused = false
        activeHighlightRange = nil
        statusMessage = reason
        releaseLeaseIfHeld()
    }

    private func releaseLeaseIfHeld() {
        if let lease = activeLease {
            activeLease = nil
            arbiter.releaseLease(lease)
        }
    }

    static func mapTimingProvenance(_ kitProvenance: TimingProvenance) -> DanteTimingProvenance {
        switch kitProvenance {
        case .providerTokenDurations:
            return .providerTokenDurations
        case .forcedAlignment:
            return .forcedAlignment
        case .segmentEstimated:
            return .segmentEstimated
        }
    }

    static func sourceRevisionHash(pages: [String]) -> String {
        let joined = pages.joined(separator: "\u{001E}")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

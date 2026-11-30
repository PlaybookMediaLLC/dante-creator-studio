//
//  TableReadController.swift
//  Dante for Creators
//
//  Synchronized Table-Read & Audition controller (`#96`):
//  - Synthesizes whole script, editor selection, A/B loop, hook A/B/C variants, or speaker notes
//    using Kokoro ANE v3 (or verified Apple Speech fallback).
//  - Uses content-addressed `NarrationSegmentCache` so partial edits reuse unchanged segments (`0`
//    re-synthesis of untouched sentences).
//  - Publishes non-mutating `activeHighlightRange: NSRange?` & `activePageIndex: Int`.
//  - Implements deterministic Table-Read -> Teleprompter human-read handshake: stops playback,
//    drains via `#101a` `AudioRoutingCoordinator`, and resets cursor cleanly without advancing Smart Follow.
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

    @ObservationIgnored private let player: NarrationAudioPlayer
    @ObservationIgnored private let cache: NarrationSegmentCache
    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let arbiter: SpeechResourceArbiter
    @ObservationIgnored private var activeEngine: (any SpeechSynthesisEngine)?
    @ObservationIgnored private var activeLease: SpeechResourceLease?
    @ObservationIgnored private var synthesisTask: Task<Void, Never>?
    @ObservationIgnored private var assembledPCM: [Float] = []

    init(
        engine: (any SpeechSynthesisEngine)? = nil,
        cache: NarrationSegmentCache = NarrationSegmentCache(),
        routingCoordinator: AudioRoutingCoordinator = .shared,
        arbiter: SpeechResourceArbiter = .shared
    ) {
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

        let effectivePages: [String]
        switch selection {
        case .wholeScript, .abLoop:
            effectivePages = pages
        case .selection(let pageIdx, let range):
            if pageIdx >= 0 && pageIdx < pages.count {
                let ns = pages[pageIdx] as NSString
                let clampedLoc = max(0, min(range.location, ns.length))
                let clampedLen = max(0, min(range.length, ns.length - clampedLoc))
                let snippet = clampedLen > 0 ? ns.substring(with: NSRange(location: clampedLoc, length: clampedLen)) : pages[pageIdx]
                effectivePages = [snippet]
            } else {
                effectivePages = pages
            }
        }

        if case .abLoop(let s0, let s1) = selection, s1 > s0 {
            abLoopRange = s0...s1
        }

        synthesisTask = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.buildTimelineAndOptionallyPlay(
                scriptID: scriptID,
                pages: effectivePages,
                dictionary: dictionary,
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

    /// Marks the active timeline stale when the user edits the script text without destroying
    /// cached untouched segments.
    func markTimelineStaleIfSourceChanged(pages: [String]) {
        guard var current = timeline else { return }
        let newHash = Self.sourceRevisionHash(pages: pages)
        if current.sourceRevisionHash != newHash {
            current.isStale = true
            timeline = current
        }
    }

    func stop() {
        synthesisTask?.cancel()
        synthesisTask = nil
        player.stopImmediately(notifyReason: nil)
        isSynthesizing = false
        isPlaying = false
        isPaused = false
        activeHighlightRange = nil
        statusMessage = nil
        releaseLeaseIfHeld()
    }

    /// Deterministic Table-Read -> Teleprompter human-read handshake (`#96`, `#101a`):
    /// stops playback immediately, drains the audio gate cleanly, clears editor playback highlight,
    /// and invokes `onReadyForTeleprompter` only after isolation is guaranteed (zero Smart Follow creep).
    func handoffToTeleprompter(onReadyForTeleprompter: @escaping @MainActor () -> Void) {
        synthesisTask?.cancel()
        synthesisTask = nil
        isSynthesizing = false
        let wasPlaying = isPlaying
        player.stopImmediately(notifyReason: nil)
        isPlaying = false
        isPaused = false
        activeHighlightRange = nil
        currentSampleOffset = 0
        releaseLeaseIfHeld()

        if wasPlaying {
            routingCoordinator.finishSynthesisPlaybackAndDrain {
                onReadyForTeleprompter()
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
        autoPlay: Bool
    ) async {
        isSynthesizing = true
        synthesisProgress = 0
        cacheHitsLastRun = 0
        cacheMissesLastRun = 0
        defer {
            isSynthesizing = false
            releaseLeaseIfHeld()
        }

        // Acquire `.tableReadAudition` lease (yields cleanly if recording is active)
        guard arbiter.canStartSynthesis(priority: .tableReadAudition) else {
            errorMessage = "Table Read is paused while recording or live speech tracking is active."
            return
        }
        activeLease = arbiter.acquireLease(priority: .tableReadAudition, label: "table-read")

        let engine = resolveEngine()
        let vocabMap: [Character: Int32] = [:]
        let plannedUnits: [PlannedSynthesisUnit]
        do {
            plannedUnits = try SpeechSynthesisPlanner.plan(
                pages: pages,
                scriptID: scriptID,
                localeIdentifier: localeIdentifier,
                speakingRate: speakingRate,
                dictionary: dictionary,
                allowedVocabulary: nil
            )
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        guard !plannedUnits.isEmpty else {
            errorMessage = "Add spoken text before starting Table Read."
            return
        }

        let sampleRateHz = 24_000
        var pcmOut: [Float] = []
        var builtSegments: [NarrationSegment] = []
        var overallProvenance: DanteTimingProvenance = .providerTokenDurations
        let rateMilli = Int((speakingRate * 1000.0).rounded())

        for (idx, unit) in plannedUnits.enumerated() {
            if Task.isCancelled { return }

            let keyInput = SegmentCacheKeyInput(
                providerID: engine.providerID.rawValue,
                modelRevision: engine.providerID == .fluidAudioKokoroV3 ? "kokoro-v3-pinned" : "apple-system",
                routeProfile: SpeechSynthesisCapabilityRegistry.evaluateCurrentDevice().routeProfile.rawValue,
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

            if let cached = await cache.load(contentKey: contentKey) {
                cacheHitsLastRun += 1
                segPCM = cached.pcmSamples
                tokenIDs = cached.metadata.tokenIDs
                predDurations = cached.metadata.predictedDurations
                normText = cached.metadata.normalizedText
                segProvenance = cached.metadata.timingProvenance
            } else {
                cacheMissesLastRun += 1
                let lexicon = engine.providerID == .fluidAudioKokoroV3
                    ? unit.englishLexiconOverrides
                    : unit.appleLexiconOverrides
                let request = SpeechSynthesisRequest(
                    input: .plainText(unit.synthesisText),
                    voiceID: selectedVoiceID,
                    localeIdentifier: localeIdentifier,
                    speakingRate: speakingRate,
                    chunkPolicy: .sentencePerChunk,
                    lexiconOverrides: lexicon
                )
                do {
                    let result = try await engine.synthesize(request)
                    segPCM = result.pcmSamples
                    let firstChunk = result.chunks.first
                    tokenIDs = firstChunk?.tokenIDs
                    predDurations = firstChunk?.predictedDurations
                    normText = firstChunk?.normalizedText ?? unit.synthesisText
                    segProvenance = result.timingProvenance

                    let meta = CachedSegmentAudio(
                        contentKey: contentKey,
                        sampleRateHz: result.sampleRateHz,
                        pcmSampleCount: segPCM.count,
                        tokenIDs: tokenIDs,
                        predictedDurations: predDurations,
                        normalizedText: normText,
                        timingProvenance: segProvenance
                    )
                    await cache.store(metadata: meta, pcmSamples: segPCM)
                } catch {
                    if !Task.isCancelled {
                        errorMessage = error.localizedDescription
                    }
                    return
                }
            }

            if segProvenance != .providerTokenDurations {
                overallProvenance = .segmentEstimated
            }

            let leadingSilenceSamples = Int64((unit.explicitLeadingSilenceSeconds * Double(sampleRateHz)).rounded())
            let trailingSilenceSamples = Int64((unit.explicitTrailingSilenceSeconds * Double(sampleRateHz)).rounded())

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
                isMandarin: localeIdentifier.lowercased().hasPrefix("zh")
            )

            builtSegments.append(NarrationSegment(
                id: unit.id,
                pageIndex: unit.pageIndex,
                rawUTF16Location: unit.rawUTF16Location,
                rawUTF16Length: unit.rawUTF16Length,
                spokenText: unit.originalSpokenText,
                explicitLeadingSilenceSamples: leadingSilenceSamples,
                explicitTrailingSilenceSamples: trailingSilenceSamples,
                leadingSilenceTrimSamples: 0,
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
            sampleRateHz: sampleRateHz,
            segments: builtSegments,
            totalSamples: Int64(pcmOut.count),
            timingProvenance: overallProvenance,
            isStale: false
        )

        self.assembledPCM = pcmOut
        self.timeline = builtTimeline
        self.statusMessage = nil
        player.load(canonicalPCM: pcmOut, sampleRateHz: sampleRateHz)

        if autoPlay && !pcmOut.isEmpty {
            do {
                let startSample = abLoopRange?.lowerBound ?? 0
                try player.play(fromCanonicalSample: startSample)
                isPlaying = true
                isPaused = false
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }

    private func resolveEngine() -> any SpeechSynthesisEngine {
        if let activeEngine { return activeEngine }
        let capability = SpeechSynthesisCapabilityRegistry.evaluateCurrentDevice()
        if capability.isFluidAudioEligible,
           SynthesisStorageController.shared.isOfflineClosureComplete(
               routeProfile: capability.routeProfile,
               voiceID: selectedVoiceID,
               catalog: .bundled
           ) {
            let kokoro = FluidAudioSpeechEngine(
                storage: .shared,
                routeProfile: capability.routeProfile,
                catalog: .bundled,
                offlineOnly: true
            )
            activeEngine = kokoro
            return kokoro
        }
        let apple = AppleSpeechEngine()
        activeEngine = apple
        return apple
    }

    private func handleSampleProgress(_ sample: Int64) {
        currentSampleOffset = sample
        updateHighlight(forSample: sample)

        // Enforce A/B loop boundary cleanly
        if let loop = abLoopRange, sample >= loop.upperBound, isPlaying {
            try? player.seek(toCanonicalSample: loop.lowerBound)
        }
    }

    private func updateHighlight(forSample sample: Int64) {
        if let hit = timeline?.activeHighlightRange(atSample: sample) {
            activePageIndex = hit.pageIndex
            activeHighlightRange = hit.rawUTF16Range
        } else {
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
    }

    private func handlePlaybackHalted(_ reason: String) {
        isPlaying = false
        isPaused = false
        activeHighlightRange = nil
        statusMessage = reason
    }

    private func releaseLeaseIfHeld() {
        if let lease = activeLease {
            activeLease = nil
            arbiter.releaseLease(lease)
        }
    }

    static func sourceRevisionHash(pages: [String]) -> String {
        let joined = pages.joined(separator: "\u{001E}")
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

//
//  TableReadController.swift
//  Dante for Creators
//
//  Synchronized Table-Read & Audition controller (`#96`, `#45`):
//  - 3-box `@Observable` state split (`lifecycle`, `clock` 30 Hz, `highlight` 2-4 Hz) so root
//    studio views never redraw at 30 Hz (`PERF-2`, `MNT-4`).
//  - Incremental streaming playback (`< 300 ms` TTFA) over bounded `<= 24 MB` 48 kHz segment
//    buffers (`NarrationAudioPlayer`), backed by hardened `NarrationSegmentCache` v2 (`PERF-1`).
//  - 3-tier word alignment cascade (`TableReadAlignmentBuilder`) preserving `.segmentEstimated`
//    provenance on Apple voices (`SEC-7`, `API-3`).
//  - `SpeechResourceArbiter` registration via Swift 6-safe `OSAllocatedUnfairLock` teardown box
//    (`SEC-3`, `FAIL-4`), serialized iOS `AVAudioSession` setup (`FAIL-3`), and fail-closed
//    `#101a` acoustic drain on `handoffToTeleprompter` (`SEC-2`).
//

import CryptoKit
import DanteSynthesisKit
import Foundation
import Observation
import os

@Observable
@MainActor
final class TableReadController {
    static let maxPlannedUnitsPerRun: Int = 2_000

    let lifecycle = TableReadLifecycleState()
    let clock = TableReadPlaybackClock()
    let highlight = TableReadHighlightState()

    private(set) var timeline: NarrationTimeline?
    private(set) var cacheHitsLastRun: Int = 0
    private(set) var cacheMissesLastRun: Int = 0

    var abLoopRange: ClosedRange<Int64>?
    var selectedVoiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID
    var selectedAppleVoiceID: String = ""
    var preferredProvider: String = "automatic"
    var localeIdentifier: String = "en-US"

    @ObservationIgnored private var isSyncingRateFields: Bool = false

    var targetWPM: Int = ScriptMetrics.defaultWPM {
        didSet {
            let clamped = SpeechRateCalibration.clampedTargetWPM(targetWPM)
            if targetWPM != clamped {
                targetWPM = clamped
                return
            }
            lifecycle.targetWPM = clamped
            guard !isSyncingRateFields else { return }
            isSyncingRateFields = true
            speakingRate = SpeechRateCalibration.speakingRate(forTargetWPM: clamped)
            isSyncingRateFields = false
        }
    }

    var speakingRate: Double = 1.0 {
        didSet {
            let clamped = min(SpeechSynthesisRequest.maxSpeakingRate, max(SpeechSynthesisRequest.minSpeakingRate, speakingRate))
            if speakingRate != clamped {
                speakingRate = clamped
                return
            }
            guard !isSyncingRateFields else { return }
            isSyncingRateFields = true
            let mappedWPM = SpeechRateCalibration.targetWPM(forSpeakingRate: clamped)
            targetWPM = mappedWPM
            lifecycle.targetWPM = mappedWPM
            isSyncingRateFields = false
        }
    }

    // Backward-compatible forwarding views into the 3 isolated boxes
    var isSynthesizing: Bool { lifecycle.isSynthesizing }
    var isPlaying: Bool { lifecycle.isPlaying }
    var isPaused: Bool { lifecycle.isPaused }
    var isEditPaused: Bool { lifecycle.isEditPaused }
    var isExternalReloadStale: Bool { lifecycle.isExternalReloadStale }
    var isSessionVisible: Bool { lifecycle.isSessionVisible }
    var isHandoffPending: Bool { lifecycle.isHandoffPending }
    var synthesisProgress: Double { lifecycle.synthesisProgress }
    var statusMessage: String? { lifecycle.statusMessage }
    var errorMessage: String? { lifecycle.errorMessage }
    var bufferedSeconds: Double { lifecycle.bufferedSeconds }
    var totalSeconds: Double { lifecycle.totalSeconds }
    var currentSampleOffset: Int64 { clock.currentSampleOffset }
    var currentSeconds: Double { clock.currentSeconds }
    var activePageIndex: Int { highlight.activePageIndex }
    var activeHighlightRange: NSRange? { highlight.activeHighlightRange }
    var activeSegmentID: String? { highlight.activeSegmentID }

    /// Lifecycle hooks consumed by `RehearsalCoordinator` (`#98`).
    @ObservationIgnored var onPlaybackStarted: (@MainActor () -> Void)?
    @ObservationIgnored var onPlaybackFinishedAndDrained: (@MainActor () -> Void)?
    @ObservationIgnored var onSynthesisFailed: (@MainActor (String) -> Void)?

    /// Optional callback invoked when the creator adjusts WPM from the transport bar so the host
    /// can persist to the active script (or external `.dante` target WPM).
    @ObservationIgnored var onTargetWPMChanged: (@MainActor (Int) -> Void)?

    private nonisolated struct ArbiterTeardownState: Sendable {
        let arbiter: SpeechResourceArbiter
        var registrationToken: UUID?
        var activeEngine: (any SpeechSynthesisEngine)?
        var isSynthesizing: Bool = false
        var activeLease: SpeechResourceLease?
        var activeRequestID: UUID?
        var synthesisTask: Task<Void, Never>?
        var wpmDebounceTask: Task<Void, Never>?
    }

    private struct SessionSourceSnapshot {
        let scriptID: UUID
        let pages: [String]
        let activeHook: String?
        let dictionary: PronunciationDictionary
        let selection: TableReadSelectionMode
        let sourceRevisionHash: String
    }

    @ObservationIgnored internal let player: NarrationAudioPlayer
    @ObservationIgnored private let cache: NarrationSegmentCache
    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let arbiter: SpeechResourceArbiter
    @ObservationIgnored private let arbiterLock: OSAllocatedUnfairLock<ArbiterTeardownState>
    @ObservationIgnored private let injectedEngine: (any SpeechSynthesisEngine)?
    @ObservationIgnored private var activeEngine: (any SpeechSynthesisEngine)?
    @ObservationIgnored private var activeRequestID: UUID?
    @ObservationIgnored private var activeLease: SpeechResourceLease?
    @ObservationIgnored private var synthesisTask: Task<Void, Never>?
    @ObservationIgnored private var wpmDebounceTask: Task<Void, Never>?
    @ObservationIgnored private var pendingHandoffCallbacks: [@MainActor () -> Void] = []
    @ObservationIgnored private var lastSourceSnapshot: SessionSourceSnapshot?
    @ObservationIgnored private var synthesizingSourceRevisionHash: String?
    @ObservationIgnored private var editResumeAnchor: TableReadStartAnchor?
    @ObservationIgnored private var didNotifyPlaybackStartedForRun: Bool = false
    @ObservationIgnored private var isScrubbing: Bool = false
    @ObservationIgnored private var wasPlayingBeforeScrub: Bool = false
    @ObservationIgnored private var sessionGeneration: UInt64 = 0
    @ObservationIgnored private var ownsIOSPlaybackAudioSession: Bool = false
    @ObservationIgnored private var lastAutoPlayRequested: Bool = true

    var isPlayerEngineRunning: Bool { player.isEngineRunning }
    var playerCachedBufferBytes: Int { player.cachedBufferBytes }
    var hasCapturedEditResumeAnchor: Bool { editResumeAnchor != nil }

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
        self.arbiterLock = OSAllocatedUnfairLock(
            initialState: ArbiterTeardownState(
                arbiter: arbiter,
                registrationToken: nil,
                activeEngine: engine,
                isSynthesizing: false,
                activeLease: nil,
                activeRequestID: nil,
                synthesisTask: nil,
                wpmDebounceTask: nil
            )
        )
        self.player = NarrationAudioPlayer(routingCoordinator: routingCoordinator)

        self.player.segmentLoader = { [weak self] contentKey in
            guard let self else { return nil }
            guard let loaded = await self.cache.load(contentKey: contentKey) else { return nil }
            return loaded.metadata.sampleRateHz == 24_000
                ? loaded.pcmSamples
                : NarrationAudioPlayer.resampleSamples(
                    loaded.pcmSamples,
                    fromSampleRateHz: loaded.metadata.sampleRateHz,
                    toSampleRateHz: 24_000
                )
        }
        self.player.onSampleProgress = { [weak self] sample in
            self?.handleSampleProgress(sample)
        }
        self.player.onPlaybackStarted = { [weak self] in
            self?.handlePlayerPlaybackStarted()
        }
        self.player.onPlaybackFinished = { [weak self] in
            self?.handlePlaybackFinished()
        }
        self.player.onPlaybackHalted = { [weak self] reason in
            self?.handlePlaybackHalted(reason)
        }

        let lockRef = arbiterLock
        let hasInjected = engine != nil
        let token = arbiter.registerSynthesisHandlers(
            onPreempt: { [weak self] reason in
                let (eng, wasSynth) = lockRef.withLock { st -> ((any SpeechSynthesisEngine)?, Bool) in
                    (st.activeEngine, st.isSynthesizing)
                }
                eng?.preempt(reason: reason)
                Task { @MainActor [weak self] in
                    self?.handleArbiterPreemption(reason: reason, wasSynthesizing: wasSynth)
                }
            },
            onProactiveUnload: { [weak self] in
                let eng = lockRef.withLock { $0.activeEngine }
                if !hasInjected, let eng {
                    await eng.unload()
                }
                await MainActor.run { [weak self] in
                    self?.player.releaseCachedBuffers()
                }
            }
        )
        arbiterLock.withLock { $0.registrationToken = token }
    }

    deinit {
        let extracted = arbiterLock.withLock { st -> (SpeechResourceArbiter, UUID?, SpeechResourceLease?, (any SpeechSynthesisEngine)?, UUID?, Task<Void, Never>?, Task<Void, Never>?) in
            let t = st.registrationToken
            let lease = st.activeLease
            let eng = st.activeEngine
            let reqID = st.activeRequestID
            let sTask = st.synthesisTask
            let wTask = st.wpmDebounceTask
            st.registrationToken = nil
            st.activeLease = nil
            st.activeEngine = nil
            st.activeRequestID = nil
            st.synthesisTask = nil
            st.wpmDebounceTask = nil
            return (st.arbiter, t, lease, eng, reqID, sTask, wTask)
        }
        extracted.5?.cancel()
        extracted.6?.cancel()
        if let reqID = extracted.4 {
            extracted.3?.cancel(requestID: reqID)
        }
        if let lease = extracted.2 {
            extracted.0.releaseLease(lease)
        }
        if let token = extracted.1 {
            extracted.0.unregisterSynthesisHandlers(token)
        }
    }

    // MARK: - Public Transport & Lifecycle API

    /// Synthesizes (reusing cached untouched segments) and streams synchronized Table-Read playback.
    func startTableRead(
        scriptID: UUID,
        pages: [String],
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        selection: TableReadSelectionMode = .wholeScript,
        autoPlay: Bool = true,
        targetWPM requestedWPM: Int? = nil,
        activeHook: String? = nil,
        startAnchor: TableReadStartAnchor? = nil,
        preservePausedState: Bool = false
    ) {
        stop(deactivateIOSAudioSession: false)
        lastAutoPlayRequested = autoPlay
        if let requestedWPM {
            targetWPM = SpeechRateCalibration.clampedTargetWPM(requestedWPM)
        }
        lifecycle.errorMessage = nil
        lifecycle.statusMessage = "Preparing narration…"
        setSynthesizing(true)
        lifecycle.isEditPaused = false
        lifecycle.isExternalReloadStale = false
        editResumeAnchor = nil
        didNotifyPlaybackStartedForRun = false

        if case .abLoop(let s0, let s1) = selection, s1 > s0 {
            abLoopRange = s0...s1
        } else {
            abLoopRange = nil
        }

        let revHash = Self.sourceRevisionHash(pages: pages, activeHook: activeHook)
        synthesizingSourceRevisionHash = revHash
        lastSourceSnapshot = SessionSourceSnapshot(
            scriptID: scriptID,
            pages: pages,
            activeHook: activeHook,
            dictionary: dictionary,
            selection: selection,
            sourceRevisionHash: revHash
        )

        sessionGeneration &+= 1
        let gen = sessionGeneration
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.buildTimelineAndOptionallyPlay(
                generation: gen,
                scriptID: scriptID,
                pages: pages,
                activeHook: activeHook,
                dictionary: dictionary,
                selection: selection,
                autoPlay: autoPlay,
                startAnchor: startAnchor,
                preservePausedState: preservePausedState
            )
        }
        setSynthesisTask(task)
    }

    func togglePlayPause() {
        if lifecycle.isPlaying {
            sessionGeneration &+= 1
            player.pause()
            lifecycle.isPlaying = false
            lifecycle.isPaused = true
            releaseLeaseIfHeld()
            deactivateIOSPlaybackSessionIfOwned()
            return
        }

        if lifecycle.isEditPaused || lifecycle.isExternalReloadStale {
            if let snap = lastSourceSnapshot {
                rereadFromHere(
                    scriptID: snap.scriptID,
                    pages: snap.pages,
                    activeHook: snap.activeHook,
                    dictionary: snap.dictionary,
                    anchor: editResumeAnchor ?? currentPlaybackAnchor()
                )
            }
            return
        }

        guard lifecycle.isPaused || player.hasLoadedAudio else { return }
        guard !routingCoordinator.isCaptureRecordingActive else {
            lifecycle.errorMessage = "Table Read is paused while recording is active."
            return
        }

        if activeLease == nil {
            guard let lease = arbiter.acquireLease(priority: .interactiveAudition, label: "table-read") else {
                lifecycle.errorMessage = "Table Read is paused while recording or live speech tracking is active."
                return
            }
            setActiveLease(lease)
        }

        // Bump sessionGeneration before async iOS session activation so double-taps or edits cancel stale tasks (`M-5`)
        sessionGeneration &+= 1
        let gen = sessionGeneration
        let resumeSample: Int64
        if let loop = abLoopRange {
            // Preserve paused offset when already inside A/B loop (`FAIL-4`)
            if loop.contains(clock.currentSampleOffset) {
                resumeSample = clock.currentSampleOffset
            } else {
                resumeSample = loop.lowerBound
            }
        } else {
            resumeSample = clock.currentSampleOffset
        }

        Task { @MainActor [weak self] in
            guard let self, self.sessionGeneration == gen else { return }
            let sessionReady = await self.routingCoordinator.configureIOSPlaybackAudioSession(
                active: true,
                arbiter: self.arbiter
            )
            if sessionReady {
                self.ownsIOSPlaybackAudioSession = true
            }
            guard self.sessionGeneration == gen else {
                if !self.lifecycle.isPlaying && !self.lifecycle.isSynthesizing {
                    self.deactivateIOSPlaybackSessionIfOwned()
                }
                return
            }
            guard !self.routingCoordinator.isCaptureRecordingActive,
                  !self.lifecycle.isEditPaused,
                  !self.lifecycle.isExternalReloadStale,
                  sessionReady else {
                self.releaseLeaseIfHeld()
                self.deactivateIOSPlaybackSessionIfOwned()
                return
            }
            do {
                try self.player.play(fromCanonicalSample: resumeSample)
                self.lifecycle.isPlaying = true
                self.lifecycle.isPaused = false
                self.lifecycle.errorMessage = nil
            } catch {
                self.releaseLeaseIfHeld()
                self.deactivateIOSPlaybackSessionIfOwned()
                self.lifecycle.errorMessage = error.localizedDescription
            }
        }
    }

    func seek(toSeconds seconds: Double) {
        guard let timeline, timeline.sampleRateHz > 0 else { return }
        let maxSeekSeconds = lifecycle.isStreaming ? lifecycle.bufferedSeconds : timeline.durationSeconds
        let clampedSec = max(0, min(maxSeekSeconds, seconds))
        let sample = Int64((clampedSec * Double(timeline.sampleRateHz)).rounded())
        let maxSample = lifecycle.isStreaming ? player.bufferedCanonicalSamples : timeline.totalSamples
        let clampedSample = max(0, min(maxSample, sample))
        updateClock(sample: clampedSample, sampleRateHz: timeline.sampleRateHz)
        updateHighlight(forSample: clampedSample)
        try? player.seek(toCanonicalSample: clampedSample)
    }

    func seekToSegment(at index: Int) {
        guard let timeline, index >= 0 && index < timeline.segments.count else { return }
        let seg = timeline.segments[index]
        guard timeline.sampleRateHz > 0 else { return }
        let seconds = Double(seg.audioStartSample) / Double(timeline.sampleRateHz)
        seek(toSeconds: seconds)
    }

    func beginScrub() {
        guard !isScrubbing else { return }
        isScrubbing = true
        wasPlayingBeforeScrub = lifecycle.isPlaying
        if lifecycle.isPlaying {
            player.pause()
            lifecycle.isPlaying = false
            lifecycle.isPaused = true
        }
    }

    func updateScrub(toSeconds seconds: Double) {
        guard let timeline, timeline.sampleRateHz > 0 else { return }
        let maxSeek = lifecycle.isStreaming ? lifecycle.bufferedSeconds : timeline.durationSeconds
        let clamped = max(0, min(maxSeek, seconds))
        let sample = Int64((clamped * Double(timeline.sampleRateHz)).rounded())
        updateClock(sample: sample, sampleRateHz: timeline.sampleRateHz)
        updateHighlight(forSample: sample)
    }

    func commitScrub(toSeconds seconds: Double) {
        guard isScrubbing else {
            seek(toSeconds: seconds)
            return
        }
        let shouldResume = wasPlayingBeforeScrub
        isScrubbing = false
        wasPlayingBeforeScrub = false
        seek(toSeconds: seconds)
        if shouldResume && !routingCoordinator.isCaptureRecordingActive {
            togglePlayPause()
        }
    }

    /// Adjusts `targetWPM` live with a ~250 ms debounce, persisting back to the active script and
    /// re-synthesizing from the current spoken word anchor using `NarrationSegmentCache` (`D1`).
    func adjustLiveTargetWPM(_ newWPM: Int, debounceNanoseconds: UInt64 = 250_000_000) {
        let clamped = SpeechRateCalibration.clampedTargetWPM(newWPM)
        guard clamped != targetWPM else { return }
        targetWPM = clamped
        onTargetWPMChanged?(clamped)

        setWPMDebounceTask(nil)
        guard lifecycle.isPlaying || lifecycle.isPaused || lifecycle.isSynthesizing,
              let snapshot = lastSourceSnapshot else {
            return
        }
        let shouldAutoPlay = lifecycle.isPlaying || (lifecycle.isSynthesizing && lastAutoPlayRequested)
        let shouldPreservePaused = !shouldAutoPlay && lifecycle.isPaused
        let fallbackAnchor = currentPlaybackAnchor()
        let gen = sessionGeneration
        let debounceTask = Task { @MainActor [weak self] in
            if debounceNanoseconds > 0 {
                try? await Task.sleep(nanoseconds: debounceNanoseconds)
            }
            guard !Task.isCancelled, let self, self.sessionGeneration == gen else { return }
            let freshAnchor = self.currentPlaybackAnchor() ?? fallbackAnchor
            self.startTableRead(
                scriptID: snapshot.scriptID,
                pages: snapshot.pages,
                dictionary: snapshot.dictionary,
                selection: snapshot.selection,
                autoPlay: shouldAutoPlay,
                targetWPM: clamped,
                activeHook: snapshot.activeHook,
                startAnchor: freshAnchor,
                preservePausedState: shouldPreservePaused
            )
        }
        setWPMDebounceTask(debounceTask)
    }

    /// Re-plans the full script (hitting cached segments) and starts playing from `anchor`
    /// so earlier and later pages remain intact for scrubbing (`API-4`).
    func rereadFromHere(
        scriptID: UUID,
        pages: [String],
        activeHook: String? = nil,
        dictionary: PronunciationDictionary = PronunciationDictionary(),
        anchor: TableReadStartAnchor? = nil,
        autoPlay: Bool = true
    ) {
        let resolvedAnchor = anchor ?? editResumeAnchor ?? currentPlaybackAnchor()
        startTableRead(
            scriptID: scriptID,
            pages: pages,
            dictionary: dictionary,
            selection: .wholeScript,
            autoPlay: autoPlay,
            targetWPM: targetWPM,
            activeHook: activeHook,
            startAnchor: resolvedAnchor
        )
    }

    /// Auto-pauses cleanly on genuine active-script edits (ignoring no-op updates or already-stale timelines).
    func pauseForUserEdit(
        pages: [String],
        activeHook: String? = nil,
        caretAnchor: TableReadStartAnchor? = nil
    ) {
        guard !lifecycle.isExternalReloadStale else { return }
        guard lifecycle.isPlaying || lifecycle.isSynthesizing || lifecycle.isPaused else { return }
        let newHash = Self.sourceRevisionHash(pages: pages, activeHook: activeHook)
        let activeHash = timeline?.sourceRevisionHash ?? synthesizingSourceRevisionHash
        guard activeHash != newHash else { return }

        sessionGeneration &+= 1
        setWPMDebounceTask(nil)
        let savedAnchor = caretAnchor ?? currentPlaybackAnchor()
        if let prev = lastSourceSnapshot {
            lastSourceSnapshot = SessionSourceSnapshot(
                scriptID: prev.scriptID,
                pages: pages,
                activeHook: activeHook,
                dictionary: prev.dictionary,
                selection: prev.selection,
                sourceRevisionHash: newHash
            )
        }
        if lifecycle.isSynthesizing {
            cancelInFlightSynthesis()
            setSynthesizing(false)
        }
        if lifecycle.isPlaying {
            player.pause()
            lifecycle.isPlaying = false
            lifecycle.isPaused = true
            releaseLeaseIfHeld()
            deactivateIOSPlaybackSessionIfOwned()
        }
        if var current = timeline, !current.isStale {
            current.isStale = true
            timeline = current
        }
        highlight.activeHighlightRange = nil
        editResumeAnchor = savedAnchor
        lifecycle.isEditPaused = true
        lifecycle.isStreaming = false
        lifecycle.statusMessage = "Paused after edit"
    }

    /// Marks a paused session cleanly stale if an external file reload arrives while paused (`SEC-6`, `FAIL-6`).
    func handleExternalReloadWhilePaused(pages: [String], activeHook: String? = nil) {
        guard lifecycle.isPaused, !lifecycle.isPlaying, !lifecycle.isSynthesizing else { return }
        let newHash = Self.sourceRevisionHash(pages: pages, activeHook: activeHook)
        guard timeline?.sourceRevisionHash != newHash else { return }
        sessionGeneration &+= 1
        setWPMDebounceTask(nil)
        if let prev = lastSourceSnapshot {
            lastSourceSnapshot = SessionSourceSnapshot(
                scriptID: prev.scriptID,
                pages: pages,
                activeHook: activeHook,
                dictionary: prev.dictionary,
                selection: prev.selection,
                sourceRevisionHash: newHash
            )
        }
        if var current = timeline {
            current.isStale = true
            timeline = current
        }
        highlight.activeHighlightRange = nil
        lifecycle.isEditPaused = false
        lifecycle.isExternalReloadStale = true
        lifecycle.statusMessage = "Script updated"
    }

    func markTimelineStaleIfSourceChanged(pages: [String], activeHook: String? = nil) {
        guard var current = timeline, !current.isStale else { return }
        let newHash = Self.sourceRevisionHash(pages: pages, activeHook: activeHook)
        if current.sourceRevisionHash != newHash {
            current.isStale = true
            timeline = current
            highlight.activeHighlightRange = nil
        }
    }

    func currentPlaybackAnchor() -> TableReadStartAnchor? {
        if let range = highlight.activeHighlightRange {
            return TableReadStartAnchor(pageIndex: highlight.activePageIndex, rawUTF16Location: range.location)
        }
        if let timeline, let segIdx = timeline.segmentIndex(atSample: clock.currentSampleOffset) {
            let seg = timeline.segments[segIdx]
            return TableReadStartAnchor(pageIndex: seg.pageIndex, rawUTF16Location: seg.rawUTF16Location)
        }
        return nil
    }

    func stop(deactivateIOSAudioSession: Bool = true) {
        sessionGeneration &+= 1
        setWPMDebounceTask(nil)
        clearScrubState()
        cancelInFlightSynthesis()
        player.stopImmediately(notifyReason: nil)
        setSynthesizing(false)
        lifecycle.isPlaying = false
        lifecycle.isPaused = false
        lifecycle.isEditPaused = false
        lifecycle.isExternalReloadStale = false
        lifecycle.isHandoffPending = false
        lifecycle.isStreaming = false
        lifecycle.synthesisProgress = 0
        lifecycle.statusMessage = nil
        lifecycle.errorMessage = nil
        pendingHandoffCallbacks.removeAll()
        highlight.activeHighlightRange = nil
        highlight.activeSegmentID = nil
        updateClock(sample: 0, sampleRateHz: timeline?.sampleRateHz ?? 24_000)
        synthesizingSourceRevisionHash = nil
        editResumeAnchor = nil
        releaseLeaseIfHeld()
        if deactivateIOSAudioSession {
            deactivateIOSPlaybackSessionIfOwned()
        }
    }

    /// Deterministic Table-Read -> Teleprompter human-read handshake (`#96`, `#101a`, `SEC-2`):
    /// stops playback while keeping `AudioInputGate` CLOSED whenever playing OR already draining
    /// (fixing the paused-while-draining gate leak), clears editor highlight, releases the lease,
    /// and invokes `onReadyForTeleprompter` strictly after acoustic drain completes.
    func handoffToTeleprompter(onReadyForTeleprompter: @escaping @MainActor () -> Void) {
        if lifecycle.isHandoffPending {
            pendingHandoffCallbacks.append(onReadyForTeleprompter)
            return
        }
        sessionGeneration &+= 1
        let handoffGen = sessionGeneration
        setWPMDebounceTask(nil)
        clearScrubState()
        cancelInFlightSynthesis()
        setSynthesizing(false)

        let needsDrain = lifecycle.isPlaying || routingCoordinator.isAcousticDrainPending
        if needsDrain {
            player.stopForDrain()
        } else {
            player.stopImmediately(notifyReason: nil)
        }
        lifecycle.isPlaying = false
        lifecycle.isPaused = false
        lifecycle.isEditPaused = false
        lifecycle.isExternalReloadStale = false
        lifecycle.isStreaming = false
        lifecycle.statusMessage = nil
        highlight.activeHighlightRange = nil
        highlight.activeSegmentID = nil
        updateClock(sample: 0, sampleRateHz: timeline?.sampleRateHz ?? 24_000)
        ownsIOSPlaybackAudioSession = false
        releaseLeaseIfHeld()

        if needsDrain {
            lifecycle.isHandoffPending = true
            pendingHandoffCallbacks = [onReadyForTeleprompter]
            routingCoordinator.finishSynthesisPlaybackAndDrain { [weak self] in
                guard let self, self.sessionGeneration == handoffGen else { return }
                self.player.markDrainCompleted()
                let callbacks = self.pendingHandoffCallbacks
                self.pendingHandoffCallbacks.removeAll()
                self.lifecycle.isHandoffPending = false
                callbacks.last?()
            }
        } else {
            onReadyForTeleprompter()
        }
    }

    // MARK: - Streaming Synthesis Pipeline

    private func buildTimelineAndOptionallyPlay(
        generation: UInt64,
        scriptID: UUID,
        pages: [String],
        activeHook: String?,
        dictionary: PronunciationDictionary,
        selection: TableReadSelectionMode,
        autoPlay: Bool,
        startAnchor: TableReadStartAnchor?,
        preservePausedState: Bool
    ) async {
        setSynthesizing(true)
        lifecycle.synthesisProgress = 0
        lifecycle.bufferedSeconds = 0
        lifecycle.totalSeconds = 0
        lifecycle.isStreaming = autoPlay
        cacheHitsLastRun = 0
        cacheMissesLastRun = 0

        // Acquire `.interactiveAudition` lease (returns nil if recording or live ASR holds priority)
        releaseLeaseIfHeld()
        guard let lease = arbiter.acquireLease(priority: .interactiveAudition, label: "table-read") else {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            let msg = "Table Read is paused while recording or live speech tracking is active."
            lifecycle.errorMessage = msg
            onSynthesisFailed?(msg)
            return
        }
        setActiveLease(lease)

        let resolved = await resolveEngine(for: localeIdentifier)
        guard !Task.isCancelled && sessionGeneration == generation else {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            releaseLeaseIfHeld()
            return
        }
        activeEngine = resolved.engine
        arbiterLock.withLock { $0.activeEngine = resolved.engine }
        lifecycle.activeProviderID = resolved.engine.providerID
        lifecycle.activeVoiceLabel = resolved.voiceDisplayLabel

        do {
            try await resolved.engine.initialize()
        } catch {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            releaseLeaseIfHeld()
            if !Task.isCancelled && sessionGeneration == generation {
                lifecycle.errorMessage = error.localizedDescription
                onSynthesisFailed?(error.localizedDescription)
            }
            return
        }

        guard !Task.isCancelled && sessionGeneration == generation else {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            releaseLeaseIfHeld()
            return
        }

        // Load vocabulary scalars from Kokoro when available (for IPA validation & Mandarin delimiters)
        var allowedVocab: Set<Character>? = nil
        var vocabMap: [Character: Int32] = [:]
        if let inspectable = resolved.engine as? any PhonemeInspectableEngine,
           let scalars = try? await inspectable.validVocabularyScalars(for: localeIdentifier)
        {
            allowedVocab = scalars
            if scalars.contains(" ") { vocabMap[" "] = 16 }
            if scalars.contains("/") { vocabMap["/"] = 17 }
        }

        // Plan units off `@MainActor` so 10k-word scripts never hitch UI (`PERF-5`)
        let plannedUnits: [PlannedSynthesisUnit]
        let planLocale = localeIdentifier
        let planRate = speakingRate
        let planVocab = allowedVocab
        do {
            plannedUnits = try await Task.detached(priority: .userInitiated) {
                switch selection {
                case .wholeScript, .abLoop:
                    return try SpeechSynthesisPlanner.plan(
                        pages: pages,
                        scriptID: scriptID,
                        localeIdentifier: planLocale,
                        speakingRate: planRate,
                        dictionary: dictionary,
                        allowedVocabulary: planVocab,
                        activeHook: activeHook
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
                        return try SpeechSynthesisPlanner.planPage(
                            rawText: snippet,
                            pageIndex: pageIdx,
                            scriptID: scriptID,
                            localeIdentifier: planLocale,
                            speakingRate: planRate,
                            dictionary: dictionary,
                            allowedVocabulary: planVocab,
                            baseUTF16Offset: composedRange.location
                        )
                    } else {
                        return try SpeechSynthesisPlanner.plan(
                            pages: pages,
                            scriptID: scriptID,
                            localeIdentifier: planLocale,
                            speakingRate: planRate,
                            dictionary: dictionary,
                            allowedVocabulary: planVocab,
                            activeHook: activeHook
                        )
                    }
                }
            }.value
        } catch {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            releaseLeaseIfHeld()
            if !Task.isCancelled && sessionGeneration == generation {
                lifecycle.errorMessage = error.localizedDescription
                onSynthesisFailed?(error.localizedDescription)
            }
            return
        }

        guard !Task.isCancelled && sessionGeneration == generation else {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            releaseLeaseIfHeld()
            return
        }

        guard !plannedUnits.isEmpty else {
            setSynthesizing(false)
            lifecycle.isStreaming = false
            releaseLeaseIfHeld()
            let msg = "Add spoken text before starting Table Read."
            lifecycle.errorMessage = msg
            onSynthesisFailed?(msg)
            return
        }

        let boundedUnits = plannedUnits.count > Self.maxPlannedUnitsPerRun
            ? Array(plannedUnits.prefix(Self.maxPlannedUnitsPerRun))
            : plannedUnits

        // Configure iOS `.playback` audio session serialized via `AudioRoutingCoordinator` BEFORE playing (`SEC-3`, `FAIL-3`)
        if autoPlay {
            let sessionOK = await routingCoordinator.configureIOSPlaybackAudioSession(
                active: true,
                arbiter: arbiter
            )
            if sessionOK {
                ownsIOSPlaybackAudioSession = true
            }
            guard !Task.isCancelled && sessionGeneration == generation else {
                if sessionGeneration == generation {
                    setSynthesizing(false)
                    lifecycle.isStreaming = false
                    releaseLeaseIfHeld()
                }
                if !lifecycle.isPlaying && !lifecycle.isSynthesizing {
                    deactivateIOSPlaybackSessionIfOwned()
                }
                return
            }
            if !sessionOK || routingCoordinator.isCaptureRecordingActive {
                setSynthesizing(false)
                lifecycle.isStreaming = false
                releaseLeaseIfHeld()
                deactivateIOSPlaybackSessionIfOwned()
                let msg = "Table Read cannot play while camera recording is active."
                lifecycle.errorMessage = msg
                onSynthesisFailed?(msg)
                return
            }
        }

        let canonicalSampleRateHz = 24_000
        let revHash = Self.sourceRevisionHash(pages: pages, activeHook: activeHook)
        let rateMilli = Int((speakingRate * 1000.0).rounded())
        let targetAnchorUnitIdx = startAnchor.flatMap { Self.unitIndex(matching: $0, in: boundedUnits) }

        let initialPlayImmediately = autoPlay && abLoopRange == nil && targetAnchorUnitIdx == nil
        player.beginStreamingSession(
            sampleRateHz: canonicalSampleRateHz,
            autoPlay: initialPlayImmediately,
            initialStartSample: 0
        )

        var builtSegments: [NarrationSegment] = []
        builtSegments.reserveCapacity(boundedUnits.count)
        var runningSamples: Int64 = 0
        var overallProvenance: DanteTimingProvenance = .providerTokenDurations
        var startedPlayback = false

        for (idx, unit) in boundedUnits.enumerated() {
            if Task.isCancelled || sessionGeneration != generation {
                setSynthesizing(false)
                lifecycle.isStreaming = false
                releaseLeaseIfHeld()
                deactivateIOSPlaybackSessionIfOwned()
                return
            }

            let leadingSilenceSamples = Int64((unit.explicitLeadingSilenceSeconds * Double(canonicalSampleRateHz)).rounded())
            let trailingSilenceSamples = Int64((unit.explicitTrailingSilenceSeconds * Double(canonicalSampleRateHz)).rounded())

            // Silence-only unit (e.g. `[demo 15s]` slide)
            if unit.synthesisText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let totalSil = max(0, leadingSilenceSamples + trailingSilenceSamples)
                let segStart = runningSamples
                let seg = NarrationSegment(
                    id: unit.id,
                    pageIndex: unit.pageIndex,
                    rawUTF16Location: unit.rawUTF16Location,
                    rawUTF16Length: unit.rawUTF16Length,
                    spokenText: "",
                    explicitLeadingSilenceSamples: leadingSilenceSamples,
                    explicitTrailingSilenceSamples: trailingSilenceSamples,
                    leadingSilenceTrimSamples: 0,
                    audioStartSample: segStart + leadingSilenceSamples,
                    audioSampleCount: 0,
                    contentKey: "silence-\(totalSil)",
                    wordAlignments: nil,
                    speakerRole: unit.speakerRole,
                    timingProvenance: .segmentEstimated
                )
                builtSegments.append(seg)
                runningSamples += totalSil
                overallProvenance = .segmentEstimated
                publishProgressiveTimeline(
                    scriptID: scriptID,
                    revHash: revHash,
                    sampleRateHz: canonicalSampleRateHz,
                    segments: builtSegments,
                    totalSamples: runningSamples,
                    provenance: overallProvenance,
                    progress: Double(idx + 1) / Double(boundedUnits.count)
                )
                do {
                    try player.appendStreamedSegment(
                        canonicalPCM: [],
                        leadingSilenceSamples: leadingSilenceSamples,
                        trailingSilenceSamples: trailingSilenceSamples,
                        contentKey: seg.contentKey
                    )
                    if initialPlayImmediately && player.isPlaying && !startedPlayback {
                        startedPlayback = true
                        lifecycle.isPlaying = true
                        lifecycle.isPaused = false
                        lifecycle.statusMessage = nil
                    } else if autoPlay && !startedPlayback, let anchorIdx = targetAnchorUnitIdx, idx == anchorIdx {
                        let anchorSample = Self.sampleOffset(for: startAnchor, in: seg)
                        try player.play(fromCanonicalSample: anchorSample)
                        startedPlayback = true
                        lifecycle.isPlaying = true
                        lifecycle.isPaused = false
                        lifecycle.statusMessage = nil
                        updateClock(sample: anchorSample, sampleRateHz: canonicalSampleRateHz)
                        updateHighlight(forSample: anchorSample)
                    }
                } catch {
                    setSynthesizing(false)
                    lifecycle.isStreaming = false
                    player.stopImmediately(notifyReason: nil)
                    releaseLeaseIfHeld()
                    deactivateIOSPlaybackSessionIfOwned()
                    lifecycle.errorMessage = error.localizedDescription
                    onSynthesisFailed?(error.localizedDescription)
                    return
                }
                continue
            }

            let keyInput = SegmentCacheKeyInput(
                providerID: resolved.engine.providerID.rawValue,
                modelRevision: resolved.modelRevision,
                routeProfile: resolved.routeProfileTag,
                vocoderPrecision: "automatic",
                foldedGenerator: false,
                localeVariant: localeIdentifier,
                voiceID: resolved.cacheVoiceKey,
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
            let wordMarkers: [SpeechWordMarker]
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
                wordMarkers = cached.metadata.wordMarkers
                normText = cached.metadata.normalizedText
                segProvenance = cached.metadata.timingProvenance
                droppedLeadingSamples = cached.metadata.droppedLeadingSilenceSamples
            } else {
                cacheMissesLastRun += 1
                if !startedPlayback && boundedUnits.count > 1 {
                    lifecycle.statusMessage = "Preparing narration… \(idx + 1)/\(boundedUnits.count)"
                }
                let lexicon = resolved.engine.providerID == .fluidAudioKokoroV3
                    ? unit.englishLexiconOverrides
                    : unit.appleLexiconOverrides
                let requestID = UUID()
                setActiveRequestID(requestID)
                let request = SpeechSynthesisRequest(
                    id: requestID,
                    input: .plainText(unit.synthesisText),
                    localeIdentifier: localeIdentifier,
                    voiceID: resolved.requestVoiceID,
                    speakingRate: speakingRate,
                    punctuationPauses: [:],
                    lexiconOverrides: lexicon,
                    chunkPolicy: .sentencePerChunk
                )
                do {
                    let result = try await resolved.engine.synthesize(request)
                    setActiveRequestID(nil)
                    let normalizedSamples = result.sampleRateHz == canonicalSampleRateHz
                        ? result.pcmSamples
                        : NarrationAudioPlayer.resampleSamples(result.pcmSamples, fromSampleRateHz: result.sampleRateHz, toSampleRateHz: canonicalSampleRateHz)
                    segPCM = normalizedSamples

                    if result.chunks.count == 1, let onlyChunk = result.chunks.first {
                        tokenIDs = onlyChunk.tokenIDs.isEmpty ? nil : onlyChunk.tokenIDs
                        predDurations = onlyChunk.predictedDurations.isEmpty ? nil : onlyChunk.predictedDurations
                        wordMarkers = onlyChunk.wordMarkers
                        normText = onlyChunk.normalizedText ?? unit.synthesisText
                        droppedLeadingSamples = onlyChunk.droppedLeadingSilenceFrames
                        segProvenance = Self.mapTimingProvenance(result.timingProvenance)
                    } else {
                        tokenIDs = nil
                        predDurations = nil
                        wordMarkers = []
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
                        droppedLeadingSilenceSamples: droppedLeadingSamples,
                        wordMarkers: wordMarkers
                    )
                    await cache.store(metadata: meta, pcmSamples: segPCM)
                } catch {
                    setActiveRequestID(nil)
                    setSynthesizing(false)
                    lifecycle.isStreaming = false
                    player.stopImmediately(notifyReason: nil)
                    releaseLeaseIfHeld()
                    deactivateIOSPlaybackSessionIfOwned()
                    if !Task.isCancelled && sessionGeneration == generation {
                        lifecycle.errorMessage = error.localizedDescription
                        onSynthesisFailed?(error.localizedDescription)
                    }
                    return
                }
            }

            if Task.isCancelled || sessionGeneration != generation {
                setSynthesizing(false)
                lifecycle.isStreaming = false
                releaseLeaseIfHeld()
                deactivateIOSPlaybackSessionIfOwned()
                return
            }

            let audioStartSample = runningSamples + leadingSilenceSamples
            let alignOutcome = TableReadAlignmentBuilder.alignSegment(
                tokenIDs: tokenIDs,
                predictedDurations: predDurations,
                wordMarkers: wordMarkers,
                normalizedText: normText,
                pcmSamples: segPCM,
                chunkStartSample: audioStartSample,
                wordMappings: unit.wordMappings,
                vocabularyMap: vocabMap,
                isMandarin: localeIdentifier.lowercased().hasPrefix("zh"),
                droppedLeadingSilenceSamples: droppedLeadingSamples
            )
            let effectiveSegProvenance: DanteTimingProvenance = alignOutcome.isExactProviderAlignment
                ? segProvenance
                : .segmentEstimated
            if effectiveSegProvenance != .providerTokenDurations {
                overallProvenance = .segmentEstimated
            }

            let segment = NarrationSegment(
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
                wordAlignments: alignOutcome.wordAlignments,
                speakerRole: unit.speakerRole,
                timingProvenance: effectiveSegProvenance
            )
            builtSegments.append(segment)
            runningSamples += leadingSilenceSamples + Int64(segPCM.count) + trailingSilenceSamples

            publishProgressiveTimeline(
                scriptID: scriptID,
                revHash: revHash,
                sampleRateHz: canonicalSampleRateHz,
                segments: builtSegments,
                totalSamples: runningSamples,
                provenance: overallProvenance,
                progress: Double(idx + 1) / Double(boundedUnits.count)
            )

            do {
                try player.appendStreamedSegment(
                    canonicalPCM: segPCM,
                    leadingSilenceSamples: leadingSilenceSamples,
                    trailingSilenceSamples: trailingSilenceSamples,
                    contentKey: contentKey
                )
                if initialPlayImmediately && player.isPlaying && !startedPlayback {
                    startedPlayback = true
                    lifecycle.isPlaying = true
                    lifecycle.isPaused = false
                    lifecycle.statusMessage = nil
                } else if autoPlay && !startedPlayback, let anchorIdx = targetAnchorUnitIdx, idx == anchorIdx {
                    let anchorSample = Self.sampleOffset(for: startAnchor, in: segment)
                    try player.play(fromCanonicalSample: anchorSample)
                    startedPlayback = true
                    lifecycle.isPlaying = true
                    lifecycle.isPaused = false
                    lifecycle.statusMessage = nil
                    updateClock(sample: anchorSample, sampleRateHz: canonicalSampleRateHz)
                    updateHighlight(forSample: anchorSample)
                }
            } catch {
                setSynthesizing(false)
                lifecycle.isStreaming = false
                player.stopImmediately(notifyReason: nil)
                releaseLeaseIfHeld()
                deactivateIOSPlaybackSessionIfOwned()
                lifecycle.errorMessage = error.localizedDescription
                onSynthesisFailed?(error.localizedDescription)
                return
            }
        }

        // Finalize stream and timeline
        let finalTimeline = NarrationTimeline(
            scriptID: scriptID,
            sourceRevisionHash: revHash,
            sampleRateHz: canonicalSampleRateHz,
            segments: builtSegments,
            totalSamples: runningSamples,
            timingProvenance: overallProvenance,
            isStale: false
        )
        timeline = finalTimeline
        setSynthesizing(false)
        lifecycle.isStreaming = false
        lifecycle.bufferedSeconds = finalTimeline.durationSeconds
        lifecycle.totalSeconds = finalTimeline.durationSeconds
        lifecycle.statusMessage = nil
        synthesizingSourceRevisionHash = nil
        player.finalizeStreamingSession()

        if autoPlay && !startedPlayback && runningSamples > 0 {
            do {
                let startSample = abLoopRange?.lowerBound ?? 0
                try player.play(fromCanonicalSample: startSample)
                lifecycle.isPlaying = true
                lifecycle.isPaused = false
            } catch {
                releaseLeaseIfHeld()
                deactivateIOSPlaybackSessionIfOwned()
                lifecycle.errorMessage = error.localizedDescription
                onSynthesisFailed?(error.localizedDescription)
            }
        } else if !autoPlay {
            releaseLeaseIfHeld()
            if preservePausedState && runningSamples > 0 {
                let pausedSample: Int64
                if let anchorIdx = targetAnchorUnitIdx, builtSegments.indices.contains(anchorIdx) {
                    pausedSample = Self.sampleOffset(for: startAnchor, in: builtSegments[anchorIdx])
                } else {
                    pausedSample = 0
                }
                try? player.seek(toCanonicalSample: pausedSample)
                updateClock(sample: pausedSample, sampleRateHz: canonicalSampleRateHz)
                updateHighlight(forSample: pausedSample)
                lifecycle.isPaused = true
            }
        } else if runningSamples == 0 {
            releaseLeaseIfHeld()
            deactivateIOSPlaybackSessionIfOwned()
            onPlaybackFinishedAndDrained?()
        }
    }

    private func publishProgressiveTimeline(
        scriptID: UUID,
        revHash: String,
        sampleRateHz: Int,
        segments: [NarrationSegment],
        totalSamples: Int64,
        provenance: DanteTimingProvenance,
        progress: Double
    ) {
        let updated = NarrationTimeline(
            scriptID: scriptID,
            sourceRevisionHash: revHash,
            sampleRateHz: sampleRateHz,
            segments: segments,
            totalSamples: totalSamples,
            timingProvenance: provenance,
            isStale: false
        )
        timeline = updated
        lifecycle.synthesisProgress = progress
        lifecycle.bufferedSeconds = updated.durationSeconds
        lifecycle.totalSeconds = max(lifecycle.totalSeconds, updated.durationSeconds)
    }

    private func resolveEngine(for locale: String) async -> TableReadEngineResolver.ResolvedSelection {
        let resolved = await TableReadEngineResolver.resolve(
            localeIdentifier: locale,
            preferredProvider: preferredProvider,
            selectedKokoroVoiceID: selectedVoiceID,
            selectedAppleVoiceID: selectedAppleVoiceID,
            injectedEngine: injectedEngine,
            existingActiveEngine: activeEngine
        )
        activeEngine = resolved.engine
        return resolved
    }

    // MARK: - Internal Event Handlers & Helpers

    private func setSynthesizing(_ active: Bool) {
        lifecycle.isSynthesizing = active
        arbiterLock.withLock { $0.isSynthesizing = active }
    }

    private func setActiveLease(_ lease: SpeechResourceLease?) {
        activeLease = lease
        arbiterLock.withLock { $0.activeLease = lease }
    }

    private func setActiveRequestID(_ requestID: UUID?) {
        activeRequestID = requestID
        arbiterLock.withLock { $0.activeRequestID = requestID }
    }

    private func setSynthesisTask(_ task: Task<Void, Never>?) {
        synthesisTask?.cancel()
        synthesisTask = task
        arbiterLock.withLock { $0.synthesisTask = task }
    }

    private func setWPMDebounceTask(_ task: Task<Void, Never>?) {
        wpmDebounceTask?.cancel()
        wpmDebounceTask = task
        arbiterLock.withLock { $0.wpmDebounceTask = task }
    }

    private func deactivateIOSPlaybackSessionIfOwned() {
        guard ownsIOSPlaybackAudioSession else { return }
        ownsIOSPlaybackAudioSession = false
        guard routingCoordinator.mode == .playbackOnly else { return }
        let coord = routingCoordinator
        let arb = arbiter
        Task { @MainActor in
            await coord.configureIOSPlaybackAudioSession(active: false, arbiter: arb)
        }
    }

    private func clearScrubState() {
        isScrubbing = false
        wasPlayingBeforeScrub = false
    }

    private func cancelInFlightSynthesis() {
        if let reqID = activeRequestID {
            setActiveRequestID(nil)
            activeEngine?.cancel(requestID: reqID)
        }
        setSynthesisTask(nil)
    }

    private func handlePlayerPlaybackStarted() {
        lifecycle.isPlaying = true
        lifecycle.isPaused = false
        lifecycle.statusMessage = nil
        if !didNotifyPlaybackStartedForRun {
            didNotifyPlaybackStartedForRun = true
            onPlaybackStarted?()
        }
    }

    private func handleSampleProgress(_ sample: Int64) {
        guard !isScrubbing else { return }
        let sr = timeline?.sampleRateHz ?? 24_000
        updateClock(sample: sample, sampleRateHz: sr)
        updateHighlight(forSample: sample)

        if let loop = abLoopRange, sample >= loop.upperBound, lifecycle.isPlaying {
            try? player.seek(toCanonicalSample: loop.lowerBound)
        }
    }

    private func updateClock(sample: Int64, sampleRateHz: Int) {
        if clock.currentSampleOffset != sample {
            clock.currentSampleOffset = sample
        }
        let sec = sampleRateHz > 0 ? Double(sample) / Double(sampleRateHz) : 0
        if abs(clock.currentSeconds - sec) >= 0.001 || sec == 0 {
            clock.currentSeconds = sec
        }
    }

    private func updateHighlight(forSample sample: Int64) {
        guard let timeline else {
            if highlight.activeHighlightRange != nil { highlight.activeHighlightRange = nil }
            if highlight.activeSegmentID != nil { highlight.activeSegmentID = nil }
            return
        }
        if let segIdx = timeline.segmentIndex(atSample: sample) {
            let segID = timeline.segments[segIdx].id
            if highlight.activeSegmentID != segID {
                highlight.activeSegmentID = segID
            }
        }
        if let hit = timeline.activeHighlightRange(atSample: sample) {
            if highlight.activePageIndex != hit.pageIndex {
                highlight.activePageIndex = hit.pageIndex
            }
            if highlight.activeHighlightRange != hit.rawUTF16Range {
                highlight.activeHighlightRange = hit.rawUTF16Range
            }
        } else if highlight.activeHighlightRange != nil {
            highlight.activeHighlightRange = nil
        }
    }

    private func handlePlaybackFinished() {
        if let loop = abLoopRange, player.hasLoadedAudio {
            try? player.play(fromCanonicalSample: loop.lowerBound)
            return
        }
        lifecycle.isPlaying = false
        lifecycle.isPaused = false
        lifecycle.isStreaming = false
        highlight.activeHighlightRange = nil
        releaseLeaseIfHeld()
        deactivateIOSPlaybackSessionIfOwned()
        onPlaybackFinishedAndDrained?()
    }

    private func handlePlaybackHalted(_ reason: String) {
        // Always cancel in-flight streaming synthesis so late chunks cannot resurrect audio (`SEC-2`),
        // and clear any pending handoff so audio interruption never deadlocks `isHandoffPending` (`M-4`).
        sessionGeneration &+= 1
        setWPMDebounceTask(nil)
        clearScrubState()
        cancelInFlightSynthesis()
        setSynthesizing(false)
        lifecycle.isPlaying = false
        lifecycle.isPaused = false
        lifecycle.isStreaming = false
        lifecycle.isHandoffPending = false
        pendingHandoffCallbacks.removeAll()
        highlight.activeHighlightRange = nil
        lifecycle.statusMessage = reason
        releaseLeaseIfHeld()
        deactivateIOSPlaybackSessionIfOwned()
    }

    private func handleArbiterPreemption(reason: PreemptionReason, wasSynthesizing: Bool) {
        let wasActive = lifecycle.isPlaying || lifecycle.isSynthesizing || player.isPlaying
        guard wasActive else { return }
        let message = SpeechSynthesisError.resourcePreempted(reason).localizedDescription
        // Strictly stop AVAudioPlayerNode & AVAudioEngine and release AudioInputGate on arbiter preemption (`B-2`, `#101a`)
        player.stopImmediately(notifyReason: nil)
        handlePlaybackHalted(message)
        // Fire `onSynthesisFailed` strictly when actively synthesizing so `.liveASR` never aborts a Rehearsal human turn (`FAIL-4`)
        if wasSynthesizing {
            lifecycle.errorMessage = message
            onSynthesisFailed?(message)
        }
    }

    private func releaseLeaseIfHeld() {
        if let lease = activeLease {
            setActiveLease(nil)
            arbiter.releaseLease(lease)
        }
    }

    private static func unitIndex(
        matching anchor: TableReadStartAnchor,
        in units: [PlannedSynthesisUnit]
    ) -> Int? {
        for (idx, unit) in units.enumerated() {
            if unit.pageIndex > anchor.pageIndex {
                return idx
            }
            if unit.pageIndex == anchor.pageIndex {
                let unitEnd = unit.rawUTF16Location + unit.rawUTF16Length
                if anchor.rawUTF16Location <= unitEnd {
                    return idx
                }
            }
        }
        return nil
    }

    private static func sampleOffset(
        for anchor: TableReadStartAnchor?,
        in segment: NarrationSegment
    ) -> Int64 {
        guard let anchor, anchor.pageIndex == segment.pageIndex,
              let words = segment.wordAlignments, !words.isEmpty else {
            return segment.audioStartSample
        }
        if let match = words.first(where: { $0.rawUTF16Location + $0.rawUTF16Length >= anchor.rawUTF16Location }) {
            return match.startSample
        }
        return segment.audioStartSample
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

    static func sourceRevisionHash(pages: [String], activeHook: String? = nil) -> String {
        let joined: String
        if let activeHook, !activeHook.isEmpty {
            joined = activeHook + "\u{001D}" + pages.joined(separator: "\u{001E}")
        } else {
            joined = pages.joined(separator: "\u{001E}")
        }
        let digest = SHA256.hash(data: Data(joined.utf8))
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

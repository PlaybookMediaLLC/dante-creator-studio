//
//  NarrationAudioPlayer.swift
//  Dante for Creators
//
//  Fixed-format 48 kHz output-only `AVAudioEngine` + `AVAudioPlayerNode` narration player (`#96`, `#45`):
//  - Bounded sliding-window LRU (`<= 24 MB` of owned 48 kHz `AVAudioPCMBuffer` segments) backed by
//    `NarrationSegmentCache` re-hydration on seek, eliminating dual contiguous 24k/48k PCM OOM (`PERF-1`, `FAIL-1`).
//  - Incremental streaming playback (`< 300 ms` TTFA) with `isStreamFinalized` + `pendingScheduledBufferCount`
//    gating so streaming underruns pause/re-anchor cleanly while keeping `AudioInputGate` CLOSED (`SEC-2`, `FAIL-1`).
//  - Stops `AVAudioEngine` on `pause()` and playback completion so idle/paused CoreAudio CPU stays `< 0.5%`
//    with `< 5 wakeups/s` (`PERF-3`).
//  - Swift 6 strict-concurrency-safe teardown box (`OSAllocatedUnfairLock`) for `deinit`.
//

@preconcurrency import AVFoundation
import DanteSynthesisKit
import Foundation
import os

@MainActor
final class NarrationAudioPlayer {
    static let outputSampleRateHz: Double = 48_000
    /// Hard memory ceiling for resident 48 kHz output segment buffers (`PERF-1`).
    static let maxCachedOutputBufferBytes: Int = 24 * 1024 * 1024
    private static let lookaheadSegmentCount: Int = 3
    private static let legacyChunkCanonicalSamples: Int = 240_000 // 10s @ 24 kHz

    private nonisolated struct TeardownState {
        var configChangeObserver: NSObjectProtocol?
        var emergencyHaltToken: UUID?
        var playbackTickTask: Task<Void, Never>?
        var rehydrationTask: Task<Void, Never>?
        var engine: AVAudioEngine?
        let playerNode: AVAudioPlayerNode
    }

    private struct StreamedSegment {
        let index: Int
        let canonicalStartSample: Int64
        let leadingSilenceSamples: Int64
        let audioSampleCount: Int64
        let trailingSilenceSamples: Int64
        let contentKey: String
        var cached48kBuffer: AVAudioPCMBuffer?
        var bufferByteSize: Int
        var lastAccessTick: UInt64
        /// Direct fallback PCM ONLY for legacy non-cached `load(canonicalPCM:)` chunks (<= 10s each).
        var inlineFallbackPCM: [Float]?

        var canonicalSampleCount: Int64 {
            leadingSilenceSamples + audioSampleCount + trailingSilenceSamples
        }

        var canonicalEndSample: Int64 {
            canonicalStartSample + canonicalSampleCount
        }
    }

    private var engine: AVAudioEngine?
    private var isGraphConnected: Bool = false
    private let playerNode = AVAudioPlayerNode()
    private let outputFormat: AVAudioFormat
    private let routingCoordinator: AudioRoutingCoordinator
    private let teardownLock: OSAllocatedUnfairLock<TeardownState>

    internal private(set) var playbackGeneration: UInt64 = 0
    internal var useOfflineManualRendering: Bool = false
    private var isDraining: Bool = false

    // Bounded sliding-window segment store
    private var segments: [StreamedSegment] = []
    private var cachedBufferBytesTotal: Int = 0
    private var accessClock: UInt64 = 0

    // Streaming & lookahead scheduling state
    private(set) var isStreamFinalized: Bool = true
    private(set) var bufferedCanonicalSamples: Int64 = 0
    private var pendingScheduledBufferCount: Int = 0
    private var nextSegmentToSchedule: Int = 0
    private var activePlaybackSegmentIndex: Int = 0
    private(set) var isWaitingForStreamData: Bool = false
    private var underrunResumeSample: Int64 = 0
    private var pendingAutoPlayOnFirstSegment: Bool = false
    private var pendingAutoPlayStartSample: Int64 = 0

    /// Canonical sample offset corresponding to `playerNode` sample time 0 after last schedule/seek/re-anchor.
    private(set) var anchorSampleOffset: Int64 = 0
    private var lastKnownCanonicalSampleOffset: Int64 = 0
    private(set) var totalCanonicalSamples: Int64 = 0
    private(set) var canonicalSampleRateHz: Int = 24_000
    private(set) var isPlaying: Bool = false
    private(set) var isPaused: Bool = false

    /// Disk cache loader injected by `TableReadController` to re-hydrate evicted segments on seek.
    var segmentLoader: (@MainActor (_ contentKey: String) async -> [Float]?)?

    var onSampleProgress: ((Int64) -> Void)?
    var onPlaybackStarted: (() -> Void)?
    var onPlaybackFinished: (() -> Void)?
    var onPlaybackHalted: ((String) -> Void)?

    var hasLoadedAudio: Bool {
        bufferedCanonicalSamples > 0
    }

    var isEngineRunning: Bool {
        engine?.isRunning ?? false
    }

    var cachedBufferBytes: Int {
        cachedBufferBytesTotal
    }

    init(routingCoordinator: AudioRoutingCoordinator = .shared) {
        self.routingCoordinator = routingCoordinator
        self.outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Self.outputSampleRateHz,
            channels: 1,
            interleaved: false
        )!
        self.teardownLock = OSAllocatedUnfairLock(uncheckedState: TeardownState(
            configChangeObserver: nil,
            emergencyHaltToken: nil,
            playbackTickTask: nil,
            rehydrationTask: nil,
            engine: nil,
            playerNode: playerNode
        ))

        let haltToken = routingCoordinator.registerEmergencyHaltHandler { [weak self] reason in
            self?.stopImmediately(notifyReason: reason)
        }

        teardownLock.withLockUnchecked { st in
            st.emergencyHaltToken = haltToken
        }
    }

    /// Lazily instantiates `AVAudioEngine` and wires `playerNode -> mainMixerNode` on first playback
    /// so constructing `NarrationAudioPlayer` never opens CoreAudio AUHAL IPC prematurely (`PERF-3`).
    private func ensureEnginePrepared() -> AVAudioEngine {
        if let existing = engine, isGraphConnected {
            return existing
        }
        let activeEngine = engine ?? AVAudioEngine()
        engine = activeEngine
        activeEngine.attach(playerNode)
        activeEngine.connect(playerNode, to: activeEngine.mainMixerNode, format: outputFormat)
        if useOfflineManualRendering {
            try? activeEngine.enableManualRenderingMode(.offline, format: outputFormat, maximumFrameCount: 4_096)
        }
        isGraphConnected = true

        let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: activeEngine,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleAudioConfigurationChange()
            }
        }

        let oldObserver = teardownLock.withLockUnchecked { st -> NSObjectProtocol? in
            let prev = st.configChangeObserver
            st.configChangeObserver = observer
            st.engine = activeEngine
            return prev
        }
        if let oldObserver {
            NotificationCenter.default.removeObserver(oldObserver)
        }
        return activeEngine
    }

    deinit {
        let extracted = teardownLock.withLockUnchecked { st -> (NSObjectProtocol?, UUID?, Task<Void, Never>?, Task<Void, Never>?, AVAudioPlayerNode, AVAudioEngine?) in
            let o = st.configChangeObserver
            let t = st.emergencyHaltToken
            let k = st.playbackTickTask
            let r = st.rehydrationTask
            let e = st.engine
            st.configChangeObserver = nil
            st.emergencyHaltToken = nil
            st.playbackTickTask = nil
            st.rehydrationTask = nil
            st.engine = nil
            return (o, t, k, r, st.playerNode, e)
        }
        if let observer = extracted.0 {
            NotificationCenter.default.removeObserver(observer)
        }
        if let token = extracted.1 {
            let coord = routingCoordinator
            Task { @MainActor in
                coord.unregisterEmergencyHaltHandler(token)
            }
        }
        extracted.2?.cancel()
        extracted.3?.cancel()
        if let activeEngine = extracted.5 {
            let wasRunning = activeEngine.isRunning
            extracted.4.stop()
            activeEngine.stop()
            if wasRunning {
                let coord = routingCoordinator
                Task { @MainActor in
                    coord.abortSynthesisPlaybackImmediately()
                }
            }
        }
    }

    // MARK: - Streaming & Legacy Loading

    /// Begins a new incremental streaming playback session backed by bounded 48 kHz segment buffers.
    func beginStreamingSession(
        sampleRateHz: Int = 24_000,
        autoPlay: Bool,
        initialStartSample: Int64 = 0
    ) {
        stopImmediately(notifyReason: nil)
        clearSegmentBuffers()
        canonicalSampleRateHz = max(8_000, sampleRateHz)
        isStreamFinalized = false
        bufferedCanonicalSamples = 0
        totalCanonicalSamples = 0
        pendingScheduledBufferCount = 0
        nextSegmentToSchedule = 0
        activePlaybackSegmentIndex = 0
        isWaitingForStreamData = false
        underrunResumeSample = 0
        pendingAutoPlayOnFirstSegment = autoPlay
        pendingAutoPlayStartSample = max(0, initialStartSample)
        anchorSampleOffset = 0
        lastKnownCanonicalSampleOffset = 0
    }

    /// Appends one synthesized segment into the bounded 48 kHz sliding window and starts/continues playback.
    func appendStreamedSegment(
        canonicalPCM: [Float],
        leadingSilenceSamples: Int64,
        trailingSilenceSamples: Int64,
        contentKey: String,
        expectedTotalSamples: Int64? = nil
    ) throws {
        let lead = max(0, leadingSilenceSamples)
        let trail = max(0, trailingSilenceSamples)
        let audioCount = Int64(canonicalPCM.count)
        let totalSegSamples = lead + audioCount + trail
        guard totalSegSamples > 0 else { return }

        let startSample = bufferedCanonicalSamples
        let buffer = buildSegment48kBuffer(
            canonicalPCM: canonicalPCM,
            leadingSilenceSamples: lead,
            trailingSilenceSamples: trail
        )
        let byteSize = buffer.map(Self.bufferByteLength) ?? 0
        accessClock &+= 1
        let segIdx = segments.count
        segments.append(
            StreamedSegment(
                index: segIdx,
                canonicalStartSample: startSample,
                leadingSilenceSamples: lead,
                audioSampleCount: audioCount,
                trailingSilenceSamples: trail,
                contentKey: contentKey,
                cached48kBuffer: buffer,
                bufferByteSize: byteSize,
                lastAccessTick: accessClock,
                inlineFallbackPCM: nil
            )
        )
        cachedBufferBytesTotal += byteSize
        bufferedCanonicalSamples = startSample + totalSegSamples
        totalCanonicalSamples = max(bufferedCanonicalSamples, expectedTotalSamples ?? bufferedCanonicalSamples)
        evictBuffersOverBudget(protectingFrom: activePlaybackSegmentIndex)

        if pendingAutoPlayOnFirstSegment && bufferedCanonicalSamples > pendingAutoPlayStartSample {
            pendingAutoPlayOnFirstSegment = false
            let startOffset = min(bufferedCanonicalSamples - 1, pendingAutoPlayStartSample)
            try play(fromCanonicalSample: startOffset)
            return
        }

        if isPlaying {
            let expectedGen = playbackGeneration
            if isWaitingForStreamData {
                // Recover from streaming underrun: re-anchor playerTime cleanly at exact underrun sample (`FAIL-1`)
                isWaitingForStreamData = false
                anchorSampleOffset = underrunResumeSample
                lastKnownCanonicalSampleOffset = underrunResumeSample
                nextSegmentToSchedule = segIdx
                activePlaybackSegmentIndex = segIdx
                scheduleNextBufferedSegments(generation: expectedGen, startIntraSegmentCanonicalOffset: 0)
                if pendingScheduledBufferCount > 0 {
                    playerNode.play()
                    startProgressTicker(generation: expectedGen)
                }
            } else {
                scheduleNextBufferedSegments(generation: expectedGen, startIntraSegmentCanonicalOffset: 0)
            }
        }
    }

    /// Marks the streaming session complete so `.dataPlayedBack` may drain and finish cleanly.
    func finalizeStreamingSession() {
        isStreamFinalized = true
        totalCanonicalSamples = bufferedCanonicalSamples

        if pendingAutoPlayOnFirstSegment && bufferedCanonicalSamples > 0 {
            pendingAutoPlayOnFirstSegment = false
            let clamped = min(bufferedCanonicalSamples - 1, pendingAutoPlayStartSample)
            try? play(fromCanonicalSample: clamped)
            return
        }
        pendingAutoPlayOnFirstSegment = false

        if isPlaying && (isWaitingForStreamData || pendingScheduledBufferCount == 0) {
            isWaitingForStreamData = false
            completePlaybackAndDrain(generation: playbackGeneration)
        }
    }

    /// Legacy compatibility loader: splits canonical PCM into bounded <= 10s segments and finalizes immediately.
    func load(canonicalPCM: [Float], sampleRateHz: Int = 24_000) {
        stopImmediately(notifyReason: nil)
        clearSegmentBuffers()
        canonicalSampleRateHz = max(8_000, sampleRateHz)
        isStreamFinalized = true
        bufferedCanonicalSamples = 0
        totalCanonicalSamples = Int64(canonicalPCM.count)
        anchorSampleOffset = 0
        lastKnownCanonicalSampleOffset = 0
        guard !canonicalPCM.isEmpty else { return }

        var offset = 0
        while offset < canonicalPCM.count {
            let end = min(canonicalPCM.count, offset + Self.legacyChunkCanonicalSamples)
            let slice = Array(canonicalPCM[offset..<end])
            let buf = buildSegment48kBuffer(canonicalPCM: slice, leadingSilenceSamples: 0, trailingSilenceSamples: 0)
            let bytes = buf.map(Self.bufferByteLength) ?? 0
            accessClock &+= 1
            let idx = segments.count
            segments.append(
                StreamedSegment(
                    index: idx,
                    canonicalStartSample: Int64(offset),
                    leadingSilenceSamples: 0,
                    audioSampleCount: Int64(slice.count),
                    trailingSilenceSamples: 0,
                    contentKey: "",
                    cached48kBuffer: buf,
                    bufferByteSize: bytes,
                    lastAccessTick: accessClock,
                    inlineFallbackPCM: slice
                )
            )
            cachedBufferBytesTotal += bytes
            offset = end
        }
        bufferedCanonicalSamples = Int64(canonicalPCM.count)
        totalCanonicalSamples = bufferedCanonicalSamples
        evictBuffersOverBudget(protectingFrom: 0)
    }

    // MARK: - Playback Transport

    /// Starts or resumes playback from `sampleOffset` (in canonical `canonicalSampleRateHz` samples).
    func play(fromCanonicalSample sampleOffset: Int64? = nil) throws {
        guard bufferedCanonicalSamples > 0, !segments.isEmpty else { return }
        guard !routingCoordinator.isCaptureRecordingActive else {
            throw SpeechSynthesisError.resourcePreempted(.recordingStarted)
        }

        let upperBound = isStreamFinalized ? totalCanonicalSamples : bufferedCanonicalSamples
        let requested = max(0, min(upperBound, sampleOffset ?? anchorSampleOffset))
        let effectiveOffset = (isStreamFinalized && requested >= totalCanonicalSamples) ? 0 : min(max(0, bufferedCanonicalSamples - 1), requested)

        anchorSampleOffset = effectiveOffset
        lastKnownCanonicalSampleOffset = effectiveOffset

        playbackGeneration &+= 1
        let expectedGeneration = playbackGeneration
        cancelRehydrationTask()
        isDraining = false
        isWaitingForStreamData = false
        pendingScheduledBufferCount = 0

        // Atomically close AudioInputGate before opening output playback (#101a)
        _ = routingCoordinator.beginSynthesisPlayback()

        let activeEngine = ensureEnginePrepared()
        playerNode.stop()
        do {
            if !activeEngine.isRunning {
                activeEngine.prepare()
                try activeEngine.start()
            }
        } catch {
            // Never leave AudioInputGate locked closed if engine.start() throws!
            routingCoordinator.abortSynthesisPlaybackImmediately()
            isPlaying = false
            isPaused = false
            throw error
        }

        guard let startSegIdx = segmentIndex(forCanonicalSample: effectiveOffset) else {
            routingCoordinator.abortSynthesisPlaybackImmediately()
            isPlaying = false
            isPaused = false
            return
        }

        activePlaybackSegmentIndex = startSegIdx
        nextSegmentToSchedule = startSegIdx
        let intraOffset = max(0, effectiveOffset - segments[startSegIdx].canonicalStartSample)

        let wasAlreadyPlaying = isPlaying
        isPlaying = true
        isPaused = false

        if segments[startSegIdx].cached48kBuffer != nil || segments[startSegIdx].audioSampleCount == 0 || segments[startSegIdx].inlineFallbackPCM != nil {
            scheduleNextBufferedSegments(
                generation: expectedGeneration,
                startIntraSegmentCanonicalOffset: intraOffset
            )
            if pendingScheduledBufferCount > 0 {
                playerNode.play()
                startProgressTicker(generation: expectedGeneration)
                if !wasAlreadyPlaying {
                    onPlaybackStarted?()
                }
            } else {
                routingCoordinator.abortSynthesisPlaybackImmediately()
                isPlaying = false
                isPaused = false
            }
        } else {
            // Evicted segment: re-hydrate from NarrationSegmentCache off the hot path while keeping gate closed
            rehydrateAndSchedule(
                segmentIndex: startSegIdx,
                intraSegmentCanonicalOffset: intraOffset,
                generation: expectedGeneration,
                startPlayerAfterSchedule: true,
                notifyStarted: !wasAlreadyPlaying
            )
        }
    }

    func pause() {
        guard isPlaying else { return }
        let current = currentCanonicalSampleOffset()
        anchorSampleOffset = current
        lastKnownCanonicalSampleOffset = current
        playbackGeneration &+= 1
        cancelTickTask()
        cancelRehydrationTask()
        pendingScheduledBufferCount = 0
        isWaitingForStreamData = false
        if isGraphConnected {
            playerNode.stop()
        }
        // Stop AVAudioEngine on pause so idle CoreAudio wakeups drop to 0 (`PERF-3`)
        if let engine, engine.isRunning {
            engine.stop()
        }
        isPlaying = false
        isPaused = true
        isDraining = true
        let gen = playbackGeneration
        routingCoordinator.finishSynthesisPlaybackAndDrain { [weak self] in
            guard let self, self.playbackGeneration == gen else { return }
            self.isDraining = false
        }
    }

    func seek(toCanonicalSample targetSample: Int64) throws {
        let maxSeekable = isStreamFinalized ? totalCanonicalSamples : bufferedCanonicalSamples
        let clamped = max(0, min(maxSeekable, targetSample))
        let wasPlaying = isPlaying
        anchorSampleOffset = clamped
        lastKnownCanonicalSampleOffset = clamped
        onSampleProgress?(clamped)
        if wasPlaying {
            try play(fromCanonicalSample: clamped)
        }
    }

    /// Stops audio output while keeping `AudioInputGate` CLOSED so the caller can run
    /// `routingCoordinator.finishSynthesisPlaybackAndDrain` as the sole gate opener (`#101a`).
    func stopForDrain() {
        playbackGeneration &+= 1
        cancelTickTask()
        cancelRehydrationTask()
        pendingAutoPlayOnFirstSegment = false
        pendingScheduledBufferCount = 0
        isWaitingForStreamData = false
        if isGraphConnected {
            playerNode.stop()
        }
        if let engine, engine.isRunning {
            engine.stop()
        }
        isPlaying = false
        isPaused = false
        isDraining = true
        anchorSampleOffset = 0
        lastKnownCanonicalSampleOffset = 0
    }

    /// Clears `isDraining` once an external `finishSynthesisPlaybackAndDrain` completes (`M-3`).
    func markDrainCompleted() {
        isDraining = false
    }

    func stopImmediately(notifyReason: String?) {
        playbackGeneration &+= 1
        cancelTickTask()
        cancelRehydrationTask()
        pendingAutoPlayOnFirstSegment = false
        pendingScheduledBufferCount = 0
        isWaitingForStreamData = false
        // Only abort coordinator gate if this player actively owns playback or an active drain (`M-3`)
        let wasActiveOrDraining = isPlaying || isDraining
        if isGraphConnected {
            playerNode.stop()
        }
        if let engine, engine.isRunning {
            engine.stop()
        }
        isPlaying = false
        isPaused = false
        isDraining = false
        anchorSampleOffset = 0
        lastKnownCanonicalSampleOffset = 0
        if wasActiveOrDraining {
            routingCoordinator.abortSynthesisPlaybackImmediately()
        }
        if let notifyReason {
            onPlaybackHalted?(notifyReason)
        }
    }

    /// Releases cached 48 kHz segment buffers on proactive memory/recording unload (`SEC-3`).
    func releaseCachedBuffers() {
        for idx in segments.indices {
            segments[idx].cached48kBuffer = nil
            segments[idx].bufferByteSize = 0
            segments[idx].inlineFallbackPCM = nil
        }
        cachedBufferBytesTotal = 0
    }

    /// Computes exact current canonical sample offset using `nodeTime.isSampleTimeValid`
    /// and `Double(sampleTime) / playerTime.sampleRate` (`#96`).
    func currentCanonicalSampleOffset() -> Int64 {
        guard isPlaying, !isWaitingForStreamData else {
            return lastKnownCanonicalSampleOffset
        }
        guard let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else {
            return lastKnownCanonicalSampleOffset
        }
        let elapsedSeconds = max(0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        let deltaCanonical = Int64((elapsedSeconds * Double(canonicalSampleRateHz)).rounded())
        let upper = isStreamFinalized ? totalCanonicalSamples : bufferedCanonicalSamples
        let computed = max(0, min(upper, anchorSampleOffset + deltaCanonical))
        lastKnownCanonicalSampleOffset = computed
        return computed
    }

    // MARK: - Sliding-Window Scheduling & Re-hydration

    private func scheduleNextBufferedSegments(
        generation: UInt64,
        startIntraSegmentCanonicalOffset: Int64
    ) {
        var intraOffset = startIntraSegmentCanonicalOffset
        while nextSegmentToSchedule < segments.count && pendingScheduledBufferCount < Self.lookaheadSegmentCount {
            let idx = nextSegmentToSchedule
            guard let fullBuf = ensureResidentBufferSynchronously(forSegmentAt: idx) else {
                // Evicted segment needs async disk re-hydration when it reaches the scheduling head:
                // stop playerNode & re-anchor clock cleanly so disk I/O latency never drifts highlights (`M-2`)
                if pendingScheduledBufferCount == 0 {
                    let reanchorSample = segments[idx].canonicalStartSample + intraOffset
                    isWaitingForStreamData = true
                    underrunResumeSample = reanchorSample
                    anchorSampleOffset = reanchorSample
                    lastKnownCanonicalSampleOffset = reanchorSample
                    cancelTickTask()
                    if isGraphConnected {
                        playerNode.stop()
                    }
                    rehydrateAndSchedule(
                        segmentIndex: idx,
                        intraSegmentCanonicalOffset: intraOffset,
                        generation: generation,
                        startPlayerAfterSchedule: true,
                        notifyStarted: false
                    )
                }
                break
            }
            let bufToSchedule: AVAudioPCMBuffer
            if intraOffset > 0 {
                let ratio = Self.outputSampleRateHz / Double(max(1, canonicalSampleRateHz))
                let frameOffset = AVAudioFrameCount((Double(intraOffset) * ratio).rounded())
                bufToSchedule = Self.sliceBuffer(fullBuf, fromFrame: frameOffset, format: outputFormat) ?? fullBuf
                intraOffset = 0
            } else {
                bufToSchedule = fullBuf
            }

            nextSegmentToSchedule += 1
            pendingScheduledBufferCount += 1
            let scheduledSegIdx = idx

            playerNode.scheduleBuffer(bufToSchedule, completionCallbackType: .dataPlayedBack) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.handleSegmentBufferPlayedBack(segmentIndex: scheduledSegIdx, generation: generation)
                }
            }
        }
    }

    internal func handleSegmentBufferPlayedBack(segmentIndex: Int, generation: UInt64) {
        guard playbackGeneration == generation, isPlaying else { return }
        pendingScheduledBufferCount = max(0, pendingScheduledBufferCount - 1)
        activePlaybackSegmentIndex = max(activePlaybackSegmentIndex, segmentIndex + 1)
        evictBuffersOverBudget(protectingFrom: activePlaybackSegmentIndex)

        if nextSegmentToSchedule < segments.count {
            scheduleNextBufferedSegments(generation: generation, startIntraSegmentCanonicalOffset: 0)
            return
        }

        if pendingScheduledBufferCount == 0 {
            if !isStreamFinalized {
                // Streaming underrun: pause playerNode cleanly and hold AudioInputGate CLOSED (`FAIL-1`, `SEC-2`)
                isWaitingForStreamData = true
                underrunResumeSample = bufferedCanonicalSamples
                anchorSampleOffset = bufferedCanonicalSamples
                lastKnownCanonicalSampleOffset = bufferedCanonicalSamples
                cancelTickTask()
                if isGraphConnected {
                    playerNode.stop()
                }
                onSampleProgress?(bufferedCanonicalSamples)
            } else {
                completePlaybackAndDrain(generation: generation)
            }
        }
    }

    private func completePlaybackAndDrain(generation: UInt64) {
        guard playbackGeneration == generation else { return }
        isPlaying = false
        isPaused = false
        isDraining = true
        isWaitingForStreamData = false
        pendingScheduledBufferCount = 0
        cancelTickTask()
        cancelRehydrationTask()
        // Stop AVAudioEngine on natural completion so idle CPU/wakeups drop to 0 (`PERF-3`)
        if isGraphConnected {
            playerNode.stop()
        }
        if let engine, engine.isRunning {
            engine.stop()
        }
        anchorSampleOffset = totalCanonicalSamples
        lastKnownCanonicalSampleOffset = totalCanonicalSamples
        onSampleProgress?(totalCanonicalSamples)

        // Reopen AudioInputGate ONLY after `.dataPlayedBack` + hardware acoustic drain
        routingCoordinator.finishSynthesisPlaybackAndDrain { [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            self.isDraining = false
            self.onPlaybackFinished?()
        }
    }

    private func ensureResidentBufferSynchronously(forSegmentAt index: Int) -> AVAudioPCMBuffer? {
        guard index >= 0 && index < segments.count else { return nil }
        accessClock &+= 1
        segments[index].lastAccessTick = accessClock
        if let existing = segments[index].cached48kBuffer {
            return existing
        }
        let seg = segments[index]
        if seg.audioSampleCount == 0 {
            let buf = buildSegment48kBuffer(
                canonicalPCM: [],
                leadingSilenceSamples: seg.leadingSilenceSamples,
                trailingSilenceSamples: seg.trailingSilenceSamples
            )
            if let buf {
                let bytes = Self.bufferByteLength(buf)
                segments[index].cached48kBuffer = buf
                segments[index].bufferByteSize = bytes
                cachedBufferBytesTotal += bytes
                evictBuffersOverBudget(protectingFrom: activePlaybackSegmentIndex)
            }
            return buf
        }
        if let inline = seg.inlineFallbackPCM {
            let buf = buildSegment48kBuffer(
                canonicalPCM: inline,
                leadingSilenceSamples: seg.leadingSilenceSamples,
                trailingSilenceSamples: seg.trailingSilenceSamples
            )
            if let buf {
                let bytes = Self.bufferByteLength(buf)
                segments[index].cached48kBuffer = buf
                segments[index].bufferByteSize = bytes
                cachedBufferBytesTotal += bytes
                evictBuffersOverBudget(protectingFrom: activePlaybackSegmentIndex)
            }
            return buf
        }
        return nil
    }

    private func rehydrateAndSchedule(
        segmentIndex: Int,
        intraSegmentCanonicalOffset: Int64,
        generation: UInt64,
        startPlayerAfterSchedule: Bool,
        notifyStarted: Bool
    ) {
        guard segmentIndex >= 0 && segmentIndex < segments.count else { return }
        let contentKey = segments[segmentIndex].contentKey
        let lead = segments[segmentIndex].leadingSilenceSamples
        let trail = segments[segmentIndex].trailingSilenceSamples
        let loader = segmentLoader

        cancelRehydrationTask()
        let task = Task { @MainActor [weak self] in
            guard let self, self.playbackGeneration == generation else { return }
            guard let loader, !contentKey.isEmpty else {
                self.stopImmediately(notifyReason: "Unable to reload narration segment from cache.")
                return
            }
            let loadedPCM = await loader(contentKey)
            // Always verify task & generation BEFORE acting on nil so a stale task never aborts a newer session (`M-1`)
            guard !Task.isCancelled, self.playbackGeneration == generation,
                  segmentIndex < self.segments.count else {
                return
            }
            guard let pcm = loadedPCM else {
                self.stopImmediately(notifyReason: "Unable to reload narration segment from cache.")
                return
            }

            let buf = self.buildSegment48kBuffer(
                canonicalPCM: pcm,
                leadingSilenceSamples: lead,
                trailingSilenceSamples: trail
            )
            guard let buf else {
                self.stopImmediately(notifyReason: "Failed to resample narration segment.")
                return
            }
            let bytes = Self.bufferByteLength(buf)
            self.accessClock &+= 1
            self.segments[segmentIndex].cached48kBuffer = buf
            self.segments[segmentIndex].bufferByteSize = bytes
            self.segments[segmentIndex].lastAccessTick = self.accessClock
            self.cachedBufferBytesTotal += bytes
            self.evictBuffersOverBudget(protectingFrom: self.activePlaybackSegmentIndex)

            self.isWaitingForStreamData = false
            self.scheduleNextBufferedSegments(
                generation: generation,
                startIntraSegmentCanonicalOffset: intraSegmentCanonicalOffset
            )
            if startPlayerAfterSchedule && self.pendingScheduledBufferCount > 0 {
                self.playerNode.play()
                self.startProgressTicker(generation: generation)
                if notifyStarted {
                    self.onPlaybackStarted?()
                }
            }
        }
        teardownLock.withLockUnchecked { $0.rehydrationTask = task }
    }

    private func evictBuffersOverBudget(protectingFrom protectedStartIndex: Int) {
        guard cachedBufferBytesTotal > Self.maxCachedOutputBufferBytes else { return }
        let protectedRange = protectedStartIndex..<(protectedStartIndex + Self.lookaheadSegmentCount + 1)
        let evictableIndices = segments.indices
            .filter { idx in
                segments[idx].cached48kBuffer != nil
                    && !protectedRange.contains(idx)
                    && (!segments[idx].contentKey.isEmpty || segments[idx].audioSampleCount == 0 || segments[idx].inlineFallbackPCM != nil)
            }
            .sorted { segments[$0].lastAccessTick < segments[$1].lastAccessTick }

        for idx in evictableIndices {
            guard cachedBufferBytesTotal > Self.maxCachedOutputBufferBytes else { break }
            cachedBufferBytesTotal = max(0, cachedBufferBytesTotal - segments[idx].bufferByteSize)
            segments[idx].cached48kBuffer = nil
            segments[idx].bufferByteSize = 0
        }
    }

    private func clearSegmentBuffers() {
        segments.removeAll(keepingCapacity: false)
        cachedBufferBytesTotal = 0
    }

    /// O(log S) binary search over streamed segments for `sampleOffset`.
    private func segmentIndex(forCanonicalSample sampleOffset: Int64) -> Int? {
        guard !segments.isEmpty else { return nil }
        var lo = 0
        var hi = segments.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let seg = segments[mid]
            if sampleOffset < seg.canonicalStartSample {
                hi = mid - 1
            } else if sampleOffset >= seg.canonicalEndSample {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return min(segments.count - 1, max(0, lo))
    }

    private func buildSegment48kBuffer(
        canonicalPCM: [Float],
        leadingSilenceSamples: Int64,
        trailingSilenceSamples: Int64
    ) -> AVAudioPCMBuffer? {
        let leadCount = Int(max(0, leadingSilenceSamples))
        let trailCount = Int(max(0, trailingSilenceSamples))
        let totalCount = leadCount + canonicalPCM.count + trailCount
        guard totalCount > 0 else { return nil }

        // Fast zero-allocation silence buffer for silence-only cues (e.g. `[demo 15s]`)
        if canonicalPCM.isEmpty {
            let ratio = Self.outputSampleRateHz / Double(max(1, canonicalSampleRateHz))
            let frames = AVAudioFrameCount(max(1, Int((Double(totalCount) * ratio).rounded())))
            guard let buf = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: frames) else { return nil }
            buf.frameLength = frames
            if let ch = buf.floatChannelData?[0] {
                ch.initialize(repeating: 0, count: Int(frames))
            }
            return buf
        }

        if leadCount == 0 && trailCount == 0 {
            return Self.resampleTo48kHzMonoBuffer(
                canonicalSamples: canonicalPCM,
                sourceSampleRateHz: Double(canonicalSampleRateHz),
                targetFormat: outputFormat
            )
        }

        var combined = [Float]()
        combined.reserveCapacity(totalCount)
        if leadCount > 0 { combined.append(contentsOf: repeatElement(Float(0), count: leadCount)) }
        combined.append(contentsOf: canonicalPCM)
        if trailCount > 0 { combined.append(contentsOf: repeatElement(Float(0), count: trailCount)) }
        return Self.resampleTo48kHzMonoBuffer(
            canonicalSamples: combined,
            sourceSampleRateHz: Double(canonicalSampleRateHz),
            targetFormat: outputFormat
        )
    }

    private static func bufferByteLength(_ buffer: AVAudioPCMBuffer) -> Int {
        Int(buffer.frameLength) * MemoryLayout<Float>.size
    }

    private static func sliceBuffer(
        _ buffer: AVAudioPCMBuffer,
        fromFrame offset: AVAudioFrameCount,
        format: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard offset < buffer.frameLength, let src = buffer.floatChannelData?[0] else {
            return nil
        }
        let remaining = buffer.frameLength - offset
        guard remaining > 0,
              let out = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: remaining),
              let dst = out.floatChannelData?[0] else {
            return nil
        }
        out.frameLength = remaining
        dst.update(from: src.advanced(by: Int(offset)), count: Int(remaining))
        return out
    }

    // MARK: - Ticker & Configuration Change

    private func startProgressTicker(generation: UInt64) {
        cancelTickTask()
        let task = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard !Task.isCancelled,
                      let self,
                      self.playbackGeneration == generation,
                      self.isPlaying else { break }
                let sample = self.currentCanonicalSampleOffset()
                self.onSampleProgress?(sample)
            }
        }
        teardownLock.withLockUnchecked { $0.playbackTickTask = task }
    }

    private func cancelTickTask() {
        let task = teardownLock.withLockUnchecked { st -> Task<Void, Never>? in
            let t = st.playbackTickTask
            st.playbackTickTask = nil
            return t
        }
        task?.cancel()
    }

    private func cancelRehydrationTask() {
        let task = teardownLock.withLockUnchecked { st -> Task<Void, Never>? in
            let t = st.rehydrationTask
            st.rehydrationTask = nil
            return t
        }
        task?.cancel()
    }

    private func handleAudioConfigurationChange() {
        guard isPlaying else { return }
        // Never resume playback into an active recording or after an emergency halt
        guard !routingCoordinator.isCaptureRecordingActive else {
            stopImmediately(notifyReason: "Playback halted because recording is active.")
            return
        }
        let savedOffset = lastKnownCanonicalSampleOffset
        anchorSampleOffset = savedOffset
        do {
            try play(fromCanonicalSample: savedOffset)
        } catch {
            stopImmediately(notifyReason: "Audio output route changed during playback.")
        }
    }

    // MARK: - Canonical PCM Resampling Helpers (Preserved Public Contracts)

    static func resampleTo48kHzMonoBuffer(
        canonicalSamples: [Float],
        sourceSampleRateHz: Double,
        targetFormat: AVAudioFormat
    ) -> AVAudioPCMBuffer? {
        guard !canonicalSamples.isEmpty else { return nil }
        guard let srcFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceSampleRateHz,
            channels: 1,
            interleaved: false
        ),
        let srcBuf = AVAudioPCMBuffer(pcmFormat: srcFormat, frameCapacity: AVAudioFrameCount(canonicalSamples.count)) else {
            return nil
        }
        srcBuf.frameLength = AVAudioFrameCount(canonicalSamples.count)
        if let dst = srcBuf.floatChannelData?[0] {
            canonicalSamples.withUnsafeBufferPointer { ptr in
                if let base = ptr.baseAddress {
                    dst.update(from: base, count: canonicalSamples.count)
                }
            }
        }
        if abs(sourceSampleRateHz - targetFormat.sampleRate) < 1.0 {
            return srcBuf
        }
        guard let converter = AVAudioConverter(from: srcFormat, to: targetFormat) else { return nil }
        converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue

        let ratio = targetFormat.sampleRate / max(1.0, sourceSampleRateHz)
        let outCapacity = AVAudioFrameCount((Double(canonicalSamples.count) * ratio).rounded(.up)) + 128
        guard let outBuf = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: outCapacity) else {
            return nil
        }
        let supplied = OSAllocatedUnfairLock<Bool>(initialState: false)
        var convErr: NSError?
        converter.convert(to: outBuf, error: &convErr) { _, outStatus in
            let already = supplied.withLock { flag -> Bool in
                if flag { return true }
                flag = true
                return false
            }
            if already {
                outStatus.pointee = .endOfStream
                return nil
            }
            outStatus.pointee = .haveData
            return srcBuf
        }
        guard convErr == nil, outBuf.frameLength > 0 else { return nil }
        return outBuf
    }

    /// Resamples arbitrary mono Float32 PCM to `targetSampleRateHz` for canonical timeline assembly.
    static func resampleSamples(
        _ samples: [Float],
        fromSampleRateHz: Int,
        toSampleRateHz: Int
    ) -> [Float] {
        guard !samples.isEmpty, fromSampleRateHz > 0, toSampleRateHz > 0 else { return samples }
        guard fromSampleRateHz != toSampleRateHz else { return samples }
        guard let targetFmt = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(toSampleRateHz),
            channels: 1,
            interleaved: false
        ),
        let buf = resampleTo48kHzMonoBuffer(
            canonicalSamples: samples,
            sourceSampleRateHz: Double(fromSampleRateHz),
            targetFormat: targetFmt
        ),
        let ptr = buf.floatChannelData?[0],
        buf.frameLength > 0 else {
            return samples
        }
        return Array(UnsafeBufferPointer(start: ptr, count: Int(buf.frameLength)))
    }
}

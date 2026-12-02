//
//  NarrationAudioPlayer.swift
//  Dante for Creators
//
//  Fixed-format 48 kHz output-only `AVAudioEngine` + `AVAudioPlayerNode` narration player (`#96`):
//  - Swift 6 strict-concurrency-safe teardown box (`OSAllocatedUnfairLock`) for `deinit`.
//  - Releases `AudioInputGate` immediately on `engine.start()` failure (zero permanent mic lockout).
//  - Exposes `stopForDrain()` so `TableReadController.handoffToTeleprompter` and Rehearsal turn
//    transitions keep `AudioInputGate` CLOSED until `finishSynthesisPlaybackAndDrain` finishes!
//  - Guards `.dataPlayedBack` and drain completion callbacks by `playbackGeneration` (preventing
//    post-Stop A/B-loop restart races).
//  - Tracks `lastKnownCanonicalSampleOffset` and checks `!routingCoordinator.isCaptureRecordingActive`
//    before handling `.AVAudioEngineConfigurationChange`.
//

@preconcurrency import AVFoundation
import DanteSynthesisKit
import Foundation
import os

@MainActor
final class NarrationAudioPlayer {
    static let outputSampleRateHz: Double = 48_000

    private nonisolated struct TeardownState {
        var configChangeObserver: NSObjectProtocol?
        var emergencyHaltToken: UUID?
        var playbackTickTask: Task<Void, Never>?
        var engine: AVAudioEngine?
        let playerNode: AVAudioPlayerNode
    }

    private var engine: AVAudioEngine?
    private var isGraphConnected: Bool = false
    private let playerNode = AVAudioPlayerNode()
    private let outputFormat: AVAudioFormat
    private let routingCoordinator: AudioRoutingCoordinator
    private let teardownLock: OSAllocatedUnfairLock<TeardownState>

    private var playbackGeneration: UInt64 = 0
    private var isDraining: Bool = false

    /// Canonical 24 kHz sample offset corresponding to `playerNode` sample time 0 after last schedule/seek.
    private(set) var anchorSampleOffset: Int64 = 0
    private var lastKnownCanonicalSampleOffset: Int64 = 0
    private(set) var totalCanonicalSamples: Int64 = 0
    private(set) var canonicalSampleRateHz: Int = 24_000
    private(set) var isPlaying: Bool = false
    private(set) var isPaused: Bool = false

    private var fullCanonicalPCM: [Float] = []

    var onSampleProgress: ((Int64) -> Void)?
    var onPlaybackFinished: (() -> Void)?
    var onPlaybackHalted: ((String) -> Void)?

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
    /// so constructing `NarrationAudioPlayer` never opens CoreAudio AUHAL IPC prematurely.
    private func ensureEnginePrepared() -> AVAudioEngine {
        if let existing = engine, isGraphConnected {
            return existing
        }
        let activeEngine = engine ?? AVAudioEngine()
        engine = activeEngine
        activeEngine.attach(playerNode)
        activeEngine.connect(playerNode, to: activeEngine.mainMixerNode, format: outputFormat)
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
        let extracted = teardownLock.withLockUnchecked { st -> (NSObjectProtocol?, UUID?, Task<Void, Never>?, AVAudioPlayerNode, AVAudioEngine?) in
            let o = st.configChangeObserver
            let t = st.emergencyHaltToken
            let k = st.playbackTickTask
            let e = st.engine
            st.configChangeObserver = nil
            st.emergencyHaltToken = nil
            st.playbackTickTask = nil
            st.engine = nil
            return (o, t, k, st.playerNode, e)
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
        if let activeEngine = extracted.4 {
            extracted.3.stop()
            activeEngine.stop()
        }
    }

    /// Loads assembled canonical PCM (24 kHz mono Float32) ready for playback or seeking.
    func load(canonicalPCM: [Float], sampleRateHz: Int = 24_000) {
        stopImmediately(notifyReason: nil)
        fullCanonicalPCM = canonicalPCM
        canonicalSampleRateHz = max(8_000, sampleRateHz)
        totalCanonicalSamples = Int64(canonicalPCM.count)
        anchorSampleOffset = 0
        lastKnownCanonicalSampleOffset = 0
    }

    /// Starts or resumes playback from `sampleOffset` (in canonical `canonicalSampleRateHz` samples).
    func play(fromCanonicalSample sampleOffset: Int64? = nil) throws {
        guard !fullCanonicalPCM.isEmpty else { return }

        let targetOffset = max(0, min(totalCanonicalSamples, sampleOffset ?? anchorSampleOffset))
        anchorSampleOffset = targetOffset >= totalCanonicalSamples ? 0 : targetOffset
        lastKnownCanonicalSampleOffset = anchorSampleOffset

        playbackGeneration &+= 1
        let expectedGeneration = playbackGeneration
        isDraining = false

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

        let startIndex = Int(anchorSampleOffset)
        let slice = Array(fullCanonicalPCM[startIndex..<fullCanonicalPCM.count])
        guard let outputBuffer = Self.resampleTo48kHzMonoBuffer(
            canonicalSamples: slice,
            sourceSampleRateHz: Double(canonicalSampleRateHz),
            targetFormat: outputFormat
        ) else {
            routingCoordinator.abortSynthesisPlaybackImmediately()
            return
        }

        isPlaying = true
        isPaused = false

        playerNode.scheduleBuffer(outputBuffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.playbackGeneration == expectedGeneration else { return }
                self.isPlaying = false
                self.isPaused = false
                self.isDraining = true
                self.cancelTickTask()
                self.anchorSampleOffset = self.totalCanonicalSamples
                self.lastKnownCanonicalSampleOffset = self.totalCanonicalSamples
                self.onSampleProgress?(self.totalCanonicalSamples)
                // Reopen AudioInputGate ONLY after `.dataPlayedBack` + hardware acoustic drain
                self.routingCoordinator.finishSynthesisPlaybackAndDrain { [weak self] in
                    guard let self, self.playbackGeneration == expectedGeneration else { return }
                    self.isDraining = false
                    self.onPlaybackFinished?()
                }
            }
        }
        playerNode.play()
        startProgressTicker(generation: expectedGeneration)
    }

    func pause() {
        guard isPlaying else { return }
        let current = currentCanonicalSampleOffset()
        anchorSampleOffset = current
        lastKnownCanonicalSampleOffset = current
        playbackGeneration &+= 1
        cancelTickTask()
        if isGraphConnected {
            playerNode.stop()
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
        let clamped = max(0, min(totalCanonicalSamples, targetSample))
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

    func stopImmediately(notifyReason: String?) {
        playbackGeneration &+= 1
        cancelTickTask()
        let wasActiveOrDraining = isPlaying || isPaused || isDraining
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

    /// Computes exact current canonical sample offset using `nodeTime.isSampleTimeValid`
    /// and `Double(sampleTime) / playerTime.sampleRate` (`#96`).
    func currentCanonicalSampleOffset() -> Int64 {
        guard isPlaying,
              let nodeTime = playerNode.lastRenderTime,
              nodeTime.isSampleTimeValid,
              let playerTime = playerNode.playerTime(forNodeTime: nodeTime),
              playerTime.sampleRate > 0 else {
            return lastKnownCanonicalSampleOffset
        }
        let elapsedSeconds = max(0, Double(playerTime.sampleTime) / playerTime.sampleRate)
        let deltaCanonical = Int64((elapsedSeconds * Double(canonicalSampleRateHz)).rounded())
        let computed = max(0, min(totalCanonicalSamples, anchorSampleOffset + deltaCanonical))
        lastKnownCanonicalSampleOffset = computed
        return computed
    }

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

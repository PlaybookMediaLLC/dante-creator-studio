//
//  MacCleanFeedRecorder.swift
//  Dante for Creators (macOS)
//
//  Hardware-accelerated Constant Frame Rate (CFR) clean-feed local `.mov` recorder
//  using AVFoundation + VideoToolbox (`AVAssetWriter`) anchored monotonically to
//  `TakeTimelineRecorder` and `RoughCutBuilder`.
//
//  Guarantees:
//  - Clean feed: captures directly from the camera's `AVCaptureSession` — teleprompter
//    overlays are NEVER burned into the recording.
//  - Strict CFR: every frame timestamp is quantized onto exact rational `VideoTimebase`
//    boundaries via `CFRFramePacer`, preventing VFR A/V drift in Resolve/FCP/Premiere.
//  - Offline-first: writes directly to local disk with zero forced cloud uploads.
//

@preconcurrency import AVFoundation
import CoreMedia
import CoreVideo
import Foundation
import os

enum MacCleanFeedCodec: String, CaseIterable, Identifiable, Codable, Sendable {
    case hevc
    case h264

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hevc: return "HEVC (H.265 · Smaller Files)"
        case .h264: return "H.264 (Universal NLE)"
        }
    }

    var avCodecType: AVVideoCodecType {
        switch self {
        case .hevc: return .hevc
        case .h264: return .h264
        }
    }
}

struct MacCleanFeedRecordingResult: Equatable, Sendable {
    let fileURL: URL
    let filename: String
    let timebase: VideoTimebase
    let codec: MacCleanFeedCodec
    let durationSeconds: Double
    let writtenFrames: Int64
    let droppedEarlyFrames: Int64
    let repeatedFillFrames: Int64
    let firstFrameSystemUptime: TimeInterval
}

enum MacCleanFeedRecorderError: LocalizedError, Equatable, Sendable {
    case alreadyRecording
    case cameraSessionUnavailable
    case writerInitializationFailed(String)
    case outputAttachmentFailed
    case headlessTestEnvironment

    var errorDescription: String? {
        switch self {
        case .alreadyRecording:
            return "A local clean-feed recording is already in progress."
        case .cameraSessionUnavailable:
            return "No active camera session is available for clean-feed recording."
        case .writerInitializationFailed(let detail):
            return "Could not initialize local video writer: \(detail)"
        case .outputAttachmentFailed:
            return "Could not attach clean-feed video output to the active camera session."
        case .headlessTestEnvironment:
            return "Hardware camera recording is disabled in headless test runs."
        }
    }
}

/// Hardware-accelerated CFR video writer bound to an active `MacCameraCaptureBackend`.
final class MacCleanFeedRecorder: NSObject {
    private nonisolated enum StopWaiter: Sendable {
        case continuation(CheckedContinuation<MacCleanFeedRecordingResult?, Never>)
        case semaphore(DispatchSemaphore)
    }

    private nonisolated enum RecorderState: Sendable {
        case idle
        case recording(sessionID: UUID)
        case stopping(sessionID: UUID, waiters: [StopWaiter])
    }

    private nonisolated enum StopTransition: Sendable {
        case alreadyIdle
        case joinedStopping
        case beginTeardown(sessionID: UUID)
    }

    private let logger = Logger(
        subsystem: Bundle.main.bundleIdentifier ?? DanteAppLinks.bundleIdentifier,
        category: "MacCleanFeedRecorder"
    )
    private let writerQueue = DispatchQueue(
        label: "com.dante.macos.cleanfeed.writer",
        qos: .userInitiated
    )
    private let stateLock = OSAllocatedUnfairLock<RecorderState>(initialState: .idle)
    private let hardwareCaptureEnabled: Bool

    // Mutated exclusively on `writerQueue`
    private var assetWriter: AVAssetWriter?
    private var videoInput: AVAssetWriterInput?
    private var pixelBufferAdaptor: AVAssetWriterInputPixelBufferAdaptor?
    private weak var attachedBackend: (any MacCameraCaptureBackend)?
    private var videoDataOutput: AVCaptureVideoDataOutput?
    private var pacer: CFRFramePacer?
    private var activeOutputURL: URL?
    private var activeCodec: MacCleanFeedCodec = .h264
    private var hasCalledStartSession: Bool = false
    private var hasStartedWriterSession: Bool = false
    private var firstFrameSystemUptime: TimeInterval = 0
    private var lastPixelBuffer: CVPixelBuffer?
    private var onFirstFrameAnchor: (@MainActor @Sendable (TimeInterval, String) -> Void)?

    init(hardwareCaptureEnabled: Bool = true) {
        #if BENCHMARK
        self.hardwareCaptureEnabled = false
        #else
        self.hardwareCaptureEnabled = hardwareCaptureEnabled
        #endif
        super.init()
    }

    nonisolated var isRecording: Bool {
        stateLock.withLock { state in
            if case .recording = state { return true }
            return false
        }
    }

    nonisolated var isActiveOrStopping: Bool {
        stateLock.withLock { state in
            switch state {
            case .idle: return false
            case .recording, .stopping: return true
            }
        }
    }

    /// Generates a safe, unique `.mov` URL inside the user's chosen directory (defaults to Movies/Dante Takes).
    static func defaultOutputURL(
        scriptTitle: String,
        directory: URL? = nil,
        date: Date = Date()
    ) throws -> URL {
        let baseDir: URL
        if let directory {
            baseDir = directory
        } else {
            let movies = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            baseDir = movies.appendingPathComponent("Dante Takes", isDirectory: true)
        }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let stem = TakeExportFormat.sanitizedFilenameStem(from: scriptTitle)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let stamp = formatter.string(from: date)
        let uniqueSuffix = UUID().uuidString.prefix(8).lowercased()
        let filename = "\(stem)-\(stamp)-\(uniqueSuffix)-CFR.mov"
        return baseDir.appendingPathComponent(filename, isDirectory: false)
    }

    /// Starts hardware-accelerated CFR `.mov` capture through the backend's serialized `captureQueue`.
    @MainActor
    func startRecording(
        backend: any MacCameraCaptureBackend,
        outputURL: URL,
        timebase: VideoTimebase = .fps30,
        videoWidth: Int = 1920,
        videoHeight: Int = 1080,
        codec: MacCleanFeedCodec = .h264,
        averageBitRate: Int = 12_000_000,
        onFirstFrameAnchor: (@MainActor @Sendable (TimeInterval, String) -> Void)? = nil
    ) throws {
        guard hardwareCaptureEnabled else {
            throw MacCleanFeedRecorderError.headlessTestEnvironment
        }
        let sessionID = UUID()
        let acquired = stateLock.withLock { state -> Bool in
            guard case .idle = state else { return false }
            state = .recording(sessionID: sessionID)
            return true
        }
        guard acquired else {
            throw MacCleanFeedRecorderError.alreadyRecording
        }

        var attachedOutput: AVCaptureVideoDataOutput? = nil
        do {
            if FileManager.default.fileExists(atPath: outputURL.path) {
                try FileManager.default.removeItem(at: outputURL)
            }

            let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
            let clampedWidth = max(320, (videoWidth / 2) * 2)
            let clampedHeight = max(180, (videoHeight / 2) * 2)
            let videoSettings: [String: Any] = [
                AVVideoCodecKey: codec.avCodecType,
                AVVideoWidthKey: clampedWidth,
                AVVideoHeightKey: clampedHeight,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: max(2_000_000, averageBitRate),
                    AVVideoExpectedSourceFrameRateKey: timebase.nominalIntegerFPS,
                    AVVideoMaxKeyFrameIntervalKey: timebase.nominalIntegerFPS * 2
                ]
            ]

            let input = AVAssetWriterInput(mediaType: .video, outputSettings: videoSettings)
            input.expectsMediaDataInRealTime = true

            guard writer.canAdd(input) else {
                throw MacCleanFeedRecorderError.writerInitializationFailed("Writer rejected video input settings.")
            }
            writer.add(input)

            let adaptorAttributes: [String: Any] = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: clampedWidth,
                kCVPixelBufferHeightKey as String: clampedHeight
            ]
            let adaptor = AVAssetWriterInputPixelBufferAdaptor(
                assetWriterInput: input,
                sourcePixelBufferAttributes: adaptorAttributes
            )

            let output = AVCaptureVideoDataOutput()
            output.alwaysDiscardsLateVideoFrames = true
            output.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
            output.setSampleBufferDelegate(self, queue: writerQueue)

            guard backend.attachVideoDataOutput(output) else {
                output.setSampleBufferDelegate(nil, queue: nil)
                throw MacCleanFeedRecorderError.outputAttachmentFailed
            }
            attachedOutput = output

            guard writer.startWriting() else {
                throw MacCleanFeedRecorderError.writerInitializationFailed(
                    writer.error?.localizedDescription ?? "Unknown AVAssetWriter startWriting failure."
                )
            }

            writerQueue.sync {
                self.assetWriter = writer
                self.videoInput = input
                self.pixelBufferAdaptor = adaptor
                self.attachedBackend = backend
                self.videoDataOutput = output
                self.pacer = CFRFramePacer(timebase: timebase)
                self.activeOutputURL = outputURL
                self.activeCodec = codec
                self.hasCalledStartSession = false
                self.hasStartedWriterSession = false
                self.firstFrameSystemUptime = 0
                self.lastPixelBuffer = nil
                self.onFirstFrameAnchor = onFirstFrameAnchor
            }
            logger.info("Started macOS CFR clean-feed recording at \(timebase.displayLabel, privacy: .public)")
        } catch {
            if let output = attachedOutput {
                output.setSampleBufferDelegate(nil, queue: nil)
                backend.detachVideoDataOutput(output)
            }
            try? FileManager.default.removeItem(at: outputURL)
            stateLock.withLock { state in
                if case .recording(let currentID) = state, currentID == sessionID {
                    state = .idle
                }
            }
            throw error
        }
    }

    /// Stops clean-feed recording, flushes `AVAssetWriter`, detaches the video output cleanly on
    /// `captureQueue`, and returns exact CFR statistics for `TakeTimelineRecorder` + `RoughCutBuilder`.
    /// Concurrent `stopRecording()` calls await the same in-flight `finishWriting` completion.
    func stopRecording() async -> MacCleanFeedRecordingResult? {
        await withCheckedContinuation { continuation in
            let transition = stateLock.withLock { state -> StopTransition in
                switch state {
                case .idle:
                    return .alreadyIdle
                case .recording(let sessionID):
                    state = .stopping(sessionID: sessionID, waiters: [.continuation(continuation)])
                    return .beginTeardown(sessionID: sessionID)
                case .stopping(let sessionID, var waiters):
                    waiters.append(.continuation(continuation))
                    state = .stopping(sessionID: sessionID, waiters: waiters)
                    return .joinedStopping
                }
            }

            switch transition {
            case .alreadyIdle:
                continuation.resume(returning: nil)
            case .joinedStopping:
                break
            case .beginTeardown(let sessionID):
                dispatchTeardownOnWriterQueue(sessionID: sessionID)
            }
        }
    }

    /// Synchronously drains an active or stopping clean-feed recording up to `timeout` seconds
    /// during app termination so QuickTime `moov` atoms flush before `AVCaptureSession` stops.
    func stopRecordingBoundedForTermination(timeout: TimeInterval) {
        let semaphore = DispatchSemaphore(value: 0)
        let transition = stateLock.withLock { state -> StopTransition in
            switch state {
            case .idle:
                return .alreadyIdle
            case .recording(let sessionID):
                state = .stopping(sessionID: sessionID, waiters: [.semaphore(semaphore)])
                return .beginTeardown(sessionID: sessionID)
            case .stopping(let sessionID, var waiters):
                waiters.append(.semaphore(semaphore))
                state = .stopping(sessionID: sessionID, waiters: waiters)
                return .joinedStopping
            }
        }

        switch transition {
        case .alreadyIdle:
            return
        case .joinedStopping:
            break
        case .beginTeardown(let sessionID):
            dispatchTeardownOnWriterQueue(sessionID: sessionID)
        }

        let clampedTimeout = max(0.05, min(3.0, timeout))
        _ = semaphore.wait(timeout: .now() + clampedTimeout)
    }

    private nonisolated func dispatchTeardownOnWriterQueue(sessionID: UUID) {
        writerQueue.async { [weak self] in
            guard let self else { return }

            if let output = self.videoDataOutput {
                output.setSampleBufferDelegate(nil, queue: nil)
                self.attachedBackend?.detachVideoDataOutput(output)
            }

            let writer = self.assetWriter
            let input = self.videoInput
            let stats = self.pacer?.stats
            let outputURL = self.activeOutputURL
            let codec = self.activeCodec
            let firstUptime = self.firstFrameSystemUptime
            let didStartSession = self.hasStartedWriterSession

            self.assetWriter = nil
            self.videoInput = nil
            self.pixelBufferAdaptor = nil
            self.attachedBackend = nil
            self.videoDataOutput = nil
            self.pacer = nil
            self.activeOutputURL = nil
            self.hasCalledStartSession = false
            self.hasStartedWriterSession = false
            self.lastPixelBuffer = nil
            self.onFirstFrameAnchor = nil

            guard let writer, let outputURL, let stats, didStartSession, stats.writtenFrames > 0 else {
                writer?.cancelWriting()
                if let outputURL {
                    try? FileManager.default.removeItem(at: outputURL)
                }
                self.finishStoppingState(sessionID: sessionID, result: nil)
                return
            }

            input?.markAsFinished()
            writer.finishWriting {
                if writer.status == .completed {
                    let result = MacCleanFeedRecordingResult(
                        fileURL: outputURL,
                        filename: outputURL.lastPathComponent,
                        timebase: stats.timebase,
                        codec: codec,
                        durationSeconds: stats.durationSeconds,
                        writtenFrames: stats.writtenFrames,
                        droppedEarlyFrames: stats.droppedEarlyFrames,
                        repeatedFillFrames: stats.repeatedFillFrames,
                        firstFrameSystemUptime: firstUptime
                    )
                    self.finishStoppingState(sessionID: sessionID, result: result)
                } else {
                    try? FileManager.default.removeItem(at: outputURL)
                    self.finishStoppingState(sessionID: sessionID, result: nil)
                }
            }
        }
    }

    private nonisolated func finishStoppingState(
        sessionID: UUID,
        result: MacCleanFeedRecordingResult?
    ) {
        let waiters = stateLock.withLock { state -> [StopWaiter] in
            guard case .stopping(let activeID, let pendingWaiters) = state, activeID == sessionID else {
                return []
            }
            state = .idle
            return pendingWaiters
        }
        for waiter in waiters {
            switch waiter {
            case .continuation(let continuation):
                continuation.resume(returning: result)
            case .semaphore(let semaphore):
                semaphore.signal()
            }
        }
    }

    /// Deep-copies an incoming CMIO camera `CVPixelBuffer` into an adaptor-pool or standalone private
    /// buffer so the camera's finite buffer pool is released immediately upon delegate return.
    private nonisolated static func copyPixelBuffer(
        _ source: CVPixelBuffer,
        using pool: CVPixelBufferPool?
    ) -> CVPixelBuffer? {
        let width = CVPixelBufferGetWidth(source)
        let height = CVPixelBufferGetHeight(source)
        let pixelFormat = CVPixelBufferGetPixelFormatType(source)
        guard width > 0, height > 0 else { return nil }

        var destination: CVPixelBuffer?
        if let pool {
            var pooled: CVPixelBuffer?
            if CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &pooled) == kCVReturnSuccess,
               let candidate = pooled,
               CVPixelBufferGetWidth(candidate) == width,
               CVPixelBufferGetHeight(candidate) == height,
               CVPixelBufferGetPixelFormatType(candidate) == pixelFormat {
                destination = candidate
            }
        }
        if destination == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferIOSurfacePropertiesKey as String: [:]
            ]
            var standalone: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault,
                width,
                height,
                pixelFormat,
                attrs as CFDictionary,
                &standalone
            )
            guard status == kCVReturnSuccess else { return nil }
            destination = standalone
        }
        guard let dest = destination else { return nil }

        guard CVPixelBufferLockBaseAddress(source, .readOnly) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(source, .readOnly) }

        guard CVPixelBufferLockBaseAddress(dest, []) == kCVReturnSuccess else {
            return nil
        }
        defer { CVPixelBufferUnlockBaseAddress(dest, []) }

        let planeCount = CVPixelBufferGetPlaneCount(source)
        if planeCount > 0 {
            guard CVPixelBufferGetPlaneCount(dest) == planeCount else { return nil }
            for plane in 0..<planeCount {
                guard let srcBase = CVPixelBufferGetBaseAddressOfPlane(source, plane),
                      let dstBase = CVPixelBufferGetBaseAddressOfPlane(dest, plane) else {
                    return nil
                }
                let srcBPR = CVPixelBufferGetBytesPerRowOfPlane(source, plane)
                let dstBPR = CVPixelBufferGetBytesPerRowOfPlane(dest, plane)
                let planeHeight = min(
                    CVPixelBufferGetHeightOfPlane(source, plane),
                    CVPixelBufferGetHeightOfPlane(dest, plane)
                )
                let copyBytes = min(srcBPR, dstBPR)
                for row in 0..<planeHeight {
                    memcpy(
                        dstBase.advanced(by: row * dstBPR),
                        srcBase.advanced(by: row * srcBPR),
                        copyBytes
                    )
                }
            }
        } else {
            guard let srcBase = CVPixelBufferGetBaseAddress(source),
                  let dstBase = CVPixelBufferGetBaseAddress(dest) else {
                return nil
            }
            let srcBPR = CVPixelBufferGetBytesPerRow(source)
            let dstBPR = CVPixelBufferGetBytesPerRow(dest)
            let copyBytes = min(srcBPR, dstBPR)
            for row in 0..<height {
                memcpy(
                    dstBase.advanced(by: row * dstBPR),
                    srcBase.advanced(by: row * srcBPR),
                    copyBytes
                )
            }
        }
        return dest
    }
}

extension MacCleanFeedRecorder: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(
        _ output: AVCaptureOutput,
        didOutput sampleBuffer: CMSampleBuffer,
        from connection: AVCaptureConnection
    ) {
        guard isRecording,
              let writer = assetWriter,
              writer.status == .writing,
              let input = videoInput,
              input.isReadyForMoreMediaData,
              let adaptor = pixelBufferAdaptor,
              let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer),
              var currentPacer = pacer else {
            return
        }

        let rawPTS = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        let ptsSeconds = CMTimeGetSeconds(rawPTS)
        let decision = currentPacer.planSample(presentationSeconds: ptsSeconds)

        guard !decision.emitFrameIndices.isEmpty else {
            currentPacer.commitSample(presentationSeconds: ptsSeconds, emittedCount: 0)
            self.pacer = currentPacer
            return
        }

        guard let copiedBuffer = Self.copyPixelBuffer(pixelBuffer, using: adaptor.pixelBufferPool) else {
            return
        }

        if !hasCalledStartSession {
            let zeroTime = CMTime(value: 0, timescale: Int32(currentPacer.timebase.frameDurationDenominator))
            writer.startSession(atSourceTime: zeroTime)
            hasCalledStartSession = true
        }

        let bufferToRepeat = lastPixelBuffer ?? copiedBuffer
        let totalEmit = decision.emitFrameIndices.count
        var appendedCount = 0

        for (idx, frameIndex) in decision.emitFrameIndices.enumerated() {
            guard input.isReadyForMoreMediaData else { break }
            let rational = currentPacer.rationalTimestamp(forFrameIndex: frameIndex)
            let cfrPTS = CMTime(value: rational.value, timescale: rational.timescale)
            let isNewestFrame = (idx == totalEmit - 1)
            let frameBuffer = isNewestFrame ? copiedBuffer : bufferToRepeat
            guard adaptor.append(frameBuffer, withPresentationTime: cfrPTS) else {
                break
            }
            appendedCount += 1

            if !hasStartedWriterSession {
                hasStartedWriterSession = true
                let uptime = ProcessInfo.processInfo.systemUptime
                firstFrameSystemUptime = uptime
                if let anchorCallback = onFirstFrameAnchor, let filename = activeOutputURL?.lastPathComponent {
                    Task { @MainActor in
                        anchorCallback(uptime, filename)
                    }
                }
            }
        }

        if appendedCount > 0 {
            currentPacer.commitSample(presentationSeconds: ptsSeconds, emittedCount: appendedCount)
            self.pacer = currentPacer
            if appendedCount == totalEmit || lastPixelBuffer == nil {
                lastPixelBuffer = copiedBuffer
            }
        }
    }
}

//
//  MultiTakeVideoComposer.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Stitches ordered multi-take scene clips via AVMutableComposition with exact
//  aspect-fit dihedral/mirrored transform normalization, SDR Rec.709 color
//  management, ripple-safe lazy audio alignment, and optional pure CoreText +
//  CoreImage AVVideoCompositing burned-in kinetic captions.
//

@preconcurrency import AVFoundation
import CoreGraphics
import CoreImage
import CoreMedia
import CoreText
import Foundation
import os
import UIKit

nonisolated struct MultiTakeComposeSegment: Equatable, Sendable {
    let url: URL
    let sceneTitle: String
    let spokenText: String
    let transcriptRecord: TakeTranscriptRecord?
}

nonisolated struct MultiTakeComposeOptions: Equatable, Sendable {
    var captionsEnabled: Bool = true
    var captionStyle: KineticCaptionStyle = .boldPop
    var captionPosition: KineticCaptionPosition = .lowerThird
    var accentRed: Double = 0.08
    var accentGreen: Double = 0.50
    var accentBlue: Double = 0.98
    var scriptTitle: String = "Untitled Take"
    var targetWPM: Int = ScriptMetrics.defaultWPM
    var scriptID: UUID? = nil
}

nonisolated struct MultiTakeComposeResult: Equatable, Sendable {
    let outputURL: URL
    let durationSeconds: Double
    let renderSize: CGSize
    let captionPlan: KineticCaptionPlan
}

nonisolated enum MultiTakeComposeError: LocalizedError, Sendable {
    case noSegments
    case missingVideoTrack(URL)
    case invalidVideoDimensions(URL)
    case emptyComposition
    case exportSessionUnavailable
    case exportCancelled
    case exportFailed(String)

    var errorDescription: String? {
        switch self {
        case .noSegments:
            return "Select at least one recorded scene take to export."
        case .missingVideoTrack(let url):
            return "Clip \(url.lastPathComponent) has no readable video track."
        case .invalidVideoDimensions(let url):
            return "Clip \(url.lastPathComponent) has invalid video dimensions."
        case .emptyComposition:
            return "No playable video duration was assembled from the selected takes."
        case .exportSessionUnavailable:
            return "Unable to configure an MP4 export session on this device."
        case .exportCancelled:
            return "Video export was cancelled."
        case .exportFailed(let detail):
            return "Video export failed: \(detail)"
        }
    }
}

@MainActor
final class MultiTakeVideoComposer {
    private nonisolated static let maxRenderDimension: CGFloat = 1920
    private nonisolated static let minimumEvenDimension: Int = 320
    private nonisolated static let audioEndpointIntersectionToleranceSeconds: Double = 0.25

    private var activeExportTask: Task<MultiTakeComposeResult, Error>?
    private var backgroundTaskIDs: [UUID: UIBackgroundTaskIdentifier] = [:]

    func cancelActiveExport() {
        activeExportTask?.cancel()
        activeExportTask = nil
    }

    private func endBackgroundTask(for token: UUID) {
        guard let taskID = backgroundTaskIDs.removeValue(forKey: token),
              taskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(taskID)
    }

    func compose(
        segments: [MultiTakeComposeSegment],
        outputURL: URL,
        options: MultiTakeComposeOptions = MultiTakeComposeOptions(),
        onProgress: (@MainActor (Double) -> Void)? = nil
    ) async throws -> MultiTakeComposeResult {
        guard !segments.isEmpty else {
            throw MultiTakeComposeError.noSegments
        }

        // Cancel any lingering in-flight export before starting a new one.
        activeExportTask?.cancel()

        let task = Task<MultiTakeComposeResult, Error> { @MainActor in
            try await Self.performCompose(
                segments: segments,
                outputURL: outputURL,
                options: options,
                onProgress: onProgress
            )
        }
        activeExportTask = task

        let exportToken = UUID()
        let taskID = UIApplication.shared.beginBackgroundTask(withName: "Export Dante Stitched Video") { [weak self] in
            Task { @MainActor [weak self] in
                task.cancel()
                self?.endBackgroundTask(for: exportToken)
            }
        }
        if taskID != .invalid {
            backgroundTaskIDs[exportToken] = taskID
        }
        defer {
            if activeExportTask == task {
                activeExportTask = nil
            }
            endBackgroundTask(for: exportToken)
        }

        do {
            return try await withTaskCancellationHandler {
                try await task.value
            } onCancel: {
                task.cancel()
            }
        } catch is CancellationError {
            try? FileManager.default.removeItem(at: outputURL)
            throw MultiTakeComposeError.exportCancelled
        } catch {
            try? FileManager.default.removeItem(at: outputURL)
            throw error
        }
    }

    // MARK: - Canonical Geometry & Frame Rate Helpers (Unit-Testable)

    nonisolated static func canonicalRenderSize(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform
    ) -> CGSize? {
        let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let rawWidth = abs(orientedRect.width)
        let rawHeight = abs(orientedRect.height)
        guard rawWidth.isFinite, rawHeight.isFinite, rawWidth > 0, rawHeight > 0 else {
            return nil
        }

        let maxSide = max(rawWidth, rawHeight)
        let scale = maxSide > maxRenderDimension ? (maxRenderDimension / maxSide) : 1.0
        let scaledWidth = rawWidth * scale
        let scaledHeight = rawHeight * scale

        let evenWidth = max(minimumEvenDimension, (Int(scaledWidth.rounded()) / 2) * 2)
        let evenHeight = max(minimumEvenDimension, (Int(scaledHeight.rounded()) / 2) * 2)
        return CGSize(width: CGFloat(evenWidth), height: CGFloat(evenHeight))
    }

    nonisolated static func aspectFitTransform(
        naturalSize: CGSize,
        preferredTransform: CGAffineTransform,
        renderSize: CGSize
    ) -> CGAffineTransform? {
        let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        guard orientedRect.width.isFinite, orientedRect.height.isFinite,
              orientedRect.width > 0, orientedRect.height > 0,
              renderSize.width > 0, renderSize.height > 0 else {
            return nil
        }
        let normalizeOrigin = CGAffineTransform(
            translationX: -orientedRect.origin.x,
            y: -orientedRect.origin.y
        )
        let scale = min(renderSize.width / orientedRect.width, renderSize.height / orientedRect.height)
        let scaleTransform = CGAffineTransform(scaleX: scale, y: scale)
        let centerTransform = CGAffineTransform(
            translationX: (renderSize.width - orientedRect.width * scale) * 0.5,
            y: (renderSize.height - orientedRect.height * scale) * 0.5
        )
        return preferredTransform
            .concatenating(normalizeOrigin)
            .concatenating(scaleTransform)
            .concatenating(centerTransform)
    }

    nonisolated static func snappedFrameRate(from nominalRates: [Float]) -> Int32 {
        let validRates = nominalRates.filter { $0.isFinite && $0 > 0 }
        guard let highest = validRates.max() else { return 30 }
        let clamped = max(24.0, min(60.0, Double(highest)))
        let standards: [Int32] = [24, 25, 30, 50, 60]
        return standards.min { abs(Double($0) - clamped) < abs(Double($1) - clamped) } ?? 30
    }

    // MARK: - Core Composition Pipeline

    private struct LoadedSegment {
        let segment: MultiTakeComposeSegment
        let asset: AVURLAsset
        let videoTrack: AVAssetTrack
        let audioTrack: AVAssetTrack?
        let assetDuration: CMTime
        let videoTimeRange: CMTimeRange
        let audioTimeRange: CMTimeRange?
        let naturalSize: CGSize
        let preferredTransform: CGAffineTransform
        let nominalFrameRate: Float
    }

    private static func performCompose(
        segments: [MultiTakeComposeSegment],
        outputURL: URL,
        options: MultiTakeComposeOptions,
        onProgress: (@MainActor (Double) -> Void)?
    ) async throws -> MultiTakeComposeResult {
        try Task.checkCancellation()
        onProgress?(0.02)

        // 1. Load metadata asynchronously for every segment.
        var loadedSegments: [LoadedSegment] = []
        loadedSegments.reserveCapacity(segments.count)

        for segment in segments {
            try Task.checkCancellation()
            let asset = AVURLAsset(url: segment.url)
            let assetDuration = try await asset.load(.duration)
            let videoTracks = try await asset.loadTracks(withMediaType: .video)
            guard let videoTrack = videoTracks.first else {
                throw MultiTakeComposeError.missingVideoTrack(segment.url)
            }
            let naturalSize = try await videoTrack.load(.naturalSize)
            let preferredTransform = try await videoTrack.load(.preferredTransform)
            let videoTimeRange = try await videoTrack.load(.timeRange)
            let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)

            let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
            let audioTimeRange: CMTimeRange?
            if let audioTrack {
                audioTimeRange = try await audioTrack.load(.timeRange)
            } else {
                audioTimeRange = nil
            }

            loadedSegments.append(
                LoadedSegment(
                    segment: segment,
                    asset: asset,
                    videoTrack: videoTrack,
                    audioTrack: audioTrack,
                    assetDuration: assetDuration,
                    videoTimeRange: videoTimeRange,
                    audioTimeRange: audioTimeRange,
                    naturalSize: naturalSize,
                    preferredTransform: preferredTransform,
                    nominalFrameRate: nominalFrameRate
                )
            )
        }

        // 2. Determine canonical renderSize from first segment and target FPS from max nominal rate.
        guard let first = loadedSegments.first,
              let renderSize = canonicalRenderSize(
                  naturalSize: first.naturalSize,
                  preferredTransform: first.preferredTransform
              ) else {
            throw MultiTakeComposeError.invalidVideoDimensions(segments[0].url)
        }
        let targetFPS = snappedFrameRate(from: loadedSegments.map(\.nominalFrameRate))
        let frameDuration = CMTime(value: 1, timescale: targetFPS)

        // 3. Assemble single video track + lazy ripple-safe audio track.
        let composition = AVMutableComposition()
        guard let compositionVideoTrack = composition.addMutableTrack(
            withMediaType: .video,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw MultiTakeComposeError.exportSessionUnavailable
        }

        struct SegmentRenderSpec {
            let timeRange: CMTimeRange
            let naturalSize: CGSize
            let topLeftTransform: CGAffineTransform
        }

        var compositionAudioTrack: AVMutableCompositionTrack?
        var passthroughInstructions: [AVMutableVideoCompositionInstruction] = []
        var segmentSpecs: [SegmentRenderSpec] = []
        var captionSegmentInputs: [KineticCaptionSegmentInput] = []
        var cursor: CMTime = .zero

        let blackCGColor = CGColor(srgbRed: 0, green: 0, blue: 0, alpha: 1)

        for loaded in loadedSegments {
            try Task.checkCancellation()

            // Authoritative video range clamped to assetDuration.
            let rawVideoStart = CMTimeMaximum(.zero, loaded.videoTimeRange.start)
            let rawVideoEnd = CMTimeMinimum(loaded.assetDuration, loaded.videoTimeRange.end)
            guard CMTimeCompare(rawVideoEnd, rawVideoStart) > 0 else { continue }
            var videoInsertRange = CMTimeRange(start: rawVideoStart, end: rawVideoEnd)

            // Only intersect audio endpoints when delta <= 0.25s (never amputate a 10s video if audio drops out early!).
            if let audioRange = loaded.audioTimeRange {
                let audioStart = CMTimeMaximum(.zero, audioRange.start)
                let audioEnd = CMTimeMinimum(loaded.assetDuration, audioRange.end)
                if CMTimeCompare(audioEnd, audioStart) > 0 {
                    let startDelta = abs(CMTimeGetSeconds(CMTimeSubtract(audioStart, videoInsertRange.start)))
                    let endDelta = abs(CMTimeGetSeconds(CMTimeSubtract(audioEnd, videoInsertRange.end)))
                    let adjustedStart = startDelta <= audioEndpointIntersectionToleranceSeconds
                        ? CMTimeMaximum(videoInsertRange.start, audioStart)
                        : videoInsertRange.start
                    let adjustedEnd = endDelta <= audioEndpointIntersectionToleranceSeconds
                        ? CMTimeMinimum(videoInsertRange.end, audioEnd)
                        : videoInsertRange.end
                    if CMTimeCompare(adjustedEnd, adjustedStart) > 0 {
                        videoInsertRange = CMTimeRange(start: adjustedStart, end: adjustedEnd)
                    }
                }
            }

            try compositionVideoTrack.insertTimeRange(
                videoInsertRange,
                of: loaded.videoTrack,
                at: cursor
            )

            // Measure exact inserted end using non-deprecated async track timeRange load.
            let trackRange = try await compositionVideoTrack.load(.timeRange)
            let insertedEnd = trackRange.end
            let segmentDuration = CMTimeSubtract(insertedEnd, cursor)
            guard CMTimeCompare(segmentDuration, .zero) > 0 else { continue }

            // Ripple-safe lazy audio insertion: compute overlap BEFORE creating the audio track so
            // zero-duration or non-overlapping audio tracks never trigger AVFoundation -11820.
            let overlappingAudio: (track: AVAssetTrack, start: CMTime, end: CMTime)? = {
                guard let audioTrack = loaded.audioTrack, let rawAudioRange = loaded.audioTimeRange else {
                    return nil
                }
                let clampedStart = CMTimeMaximum(videoInsertRange.start, rawAudioRange.start)
                let clampedEnd = CMTimeMinimum(
                    CMTimeAdd(videoInsertRange.start, segmentDuration),
                    CMTimeMinimum(loaded.assetDuration, rawAudioRange.end)
                )
                guard CMTimeCompare(clampedEnd, clampedStart) > 0 else { return nil }
                return (audioTrack, clampedStart, clampedEnd)
            }()

            if let overlappingAudio {
                if compositionAudioTrack == nil {
                    compositionAudioTrack = composition.addMutableTrack(
                        withMediaType: .audio,
                        preferredTrackID: kCMPersistentTrackID_Invalid
                    )
                    if let compositionAudioTrack, CMTimeCompare(cursor, .zero) > 0 {
                        compositionAudioTrack.insertEmptyTimeRange(CMTimeRange(start: .zero, duration: cursor))
                    }
                }
                if let compositionAudioTrack {
                    // Trim any prior audio tail past `cursor` to eliminate ripple overrun.
                    let existingAudioEnd = try await compositionAudioTrack.load(.timeRange).end
                    if CMTimeCompare(existingAudioEnd, cursor) > 0 {
                        compositionAudioTrack.removeTimeRange(
                            CMTimeRange(start: cursor, end: existingAudioEnd)
                        )
                    } else if CMTimeCompare(existingAudioEnd, cursor) < 0 {
                        compositionAudioTrack.insertEmptyTimeRange(
                            CMTimeRange(start: existingAudioEnd, end: cursor)
                        )
                    }

                    let leadingGap = CMTimeSubtract(overlappingAudio.start, videoInsertRange.start)
                    if CMTimeCompare(leadingGap, .zero) > 0 {
                        compositionAudioTrack.insertEmptyTimeRange(
                            CMTimeRange(start: cursor, duration: leadingGap)
                        )
                    }
                    let audioInsertCursor = CMTimeAdd(cursor, CMTimeMaximum(.zero, leadingGap))
                    let audioRangeToInsert = CMTimeRange(start: overlappingAudio.start, end: overlappingAudio.end)
                    try compositionAudioTrack.insertTimeRange(
                        audioRangeToInsert,
                        of: overlappingAudio.track,
                        at: audioInsertCursor
                    )
                    let afterAudioEnd = try await compositionAudioTrack.load(.timeRange).end
                    if CMTimeCompare(afterAudioEnd, insertedEnd) > 0 {
                        compositionAudioTrack.removeTimeRange(
                            CMTimeRange(start: insertedEnd, end: afterAudioEnd)
                        )
                    } else if CMTimeCompare(afterAudioEnd, insertedEnd) < 0 {
                        compositionAudioTrack.insertEmptyTimeRange(
                            CMTimeRange(start: afterAudioEnd, end: insertedEnd)
                        )
                    }
                }
            } else if let compositionAudioTrack {
                let existingAudioEnd = try await compositionAudioTrack.load(.timeRange).end
                if CMTimeCompare(existingAudioEnd, insertedEnd) < 0 {
                    compositionAudioTrack.insertEmptyTimeRange(
                        CMTimeRange(start: maxTime(existingAudioEnd, cursor), end: insertedEnd)
                    )
                }
            }

            guard let transform = aspectFitTransform(
                naturalSize: loaded.naturalSize,
                preferredTransform: loaded.preferredTransform,
                renderSize: renderSize
            ) else {
                throw MultiTakeComposeError.invalidVideoDimensions(loaded.segment.url)
            }

            let segmentTimeRange = CMTimeRange(start: cursor, duration: segmentDuration)
            segmentSpecs.append(
                SegmentRenderSpec(
                    timeRange: segmentTimeRange,
                    naturalSize: loaded.naturalSize,
                    topLeftTransform: transform
                )
            )

            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionVideoTrack)
            layerInstruction.setTransform(transform, at: cursor)

            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = segmentTimeRange
            instruction.layerInstructions = [layerInstruction]
            instruction.backgroundColor = blackCGColor
            passthroughInstructions.append(instruction)

            let startSeconds = CMTimeGetSeconds(cursor)
            let durationSeconds = CMTimeGetSeconds(segmentDuration)
            captionSegmentInputs.append(
                KineticCaptionSegmentInput(
                    sceneTitle: loaded.segment.sceneTitle,
                    spokenText: loaded.segment.spokenText,
                    timelineStartSeconds: startSeconds.isFinite ? max(0, startSeconds) : 0,
                    durationSeconds: durationSeconds.isFinite ? max(0, durationSeconds) : 0,
                    transcriptRecord: loaded.segment.transcriptRecord
                )
            )

            cursor = insertedEnd
        }

        let totalDurationSeconds = CMTimeGetSeconds(cursor)
        guard !segmentSpecs.isEmpty, totalDurationSeconds.isFinite, totalDurationSeconds > 0 else {
            throw MultiTakeComposeError.emptyComposition
        }

        // 4. Build KineticCaptionPlan AFTER track insertion using exact CMTime boundaries.
        let isPortrait = renderSize.height >= renderSize.width
        let captionPlan = KineticCaptionPlanner.buildPlan(
            segments: captionSegmentInputs,
            scriptTitle: options.scriptTitle,
            targetWPM: options.targetWPM,
            isPortrait: isPortrait,
            scriptID: options.scriptID
        )

        // 5. Configure AVMutableVideoComposition with mandatory SDR Rec.709 color properties.
        let videoComposition = AVMutableVideoComposition()
        videoComposition.renderSize = renderSize
        videoComposition.frameDuration = frameDuration
        videoComposition.colorPrimaries = AVVideoColorPrimaries_ITU_R_709_2
        videoComposition.colorTransferFunction = AVVideoTransferFunction_ITU_R_709_2
        videoComposition.colorYCbCrMatrix = AVVideoYCbCrMatrix_ITU_R_709_2

        if options.captionsEnabled && !captionPlan.phrases.isEmpty {
            let trackID = compositionVideoTrack.trackID
            videoComposition.customVideoCompositorClass = KineticCaptionVideoCompositor.self
            videoComposition.instructions = segmentSpecs.map { spec in
                KineticCaptionCompositionInstruction(
                    timeRange: spec.timeRange,
                    videoTrackID: trackID,
                    sourceNaturalSize: spec.naturalSize,
                    topLeftTransform: spec.topLeftTransform,
                    renderSize: renderSize,
                    captionPlan: captionPlan,
                    options: options
                )
            }
        } else {
            videoComposition.instructions = passthroughInstructions
        }

        // 6. Prepare output directory and pick compatible MP4 export preset.
        let parentDir = outputURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(
            at: parentDir,
            withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
        )
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try? FileManager.default.removeItem(at: outputURL)
        }

        let exportSession = try await makeCompatibleExportSession(
            composition: composition,
            videoComposition: videoComposition
        )
        exportSession.shouldOptimizeForNetworkUse = true

        onProgress?(0.08)

        // 7. Execute export with structured progress observation (Apple-documented states + export pair).
        try await executeExport(session: exportSession, outputURL: outputURL) { fraction in
            let scaled = 0.08 + min(1.0, max(0.0, fraction)) * 0.92
            onProgress?(scaled)
        }

        try? FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication],
            ofItemAtPath: outputURL.path
        )

        onProgress?(1.0)
        return MultiTakeComposeResult(
            outputURL: outputURL,
            durationSeconds: totalDurationSeconds,
            renderSize: renderSize,
            captionPlan: captionPlan
        )
    }

    private static func maxTime(_ a: CMTime, _ b: CMTime) -> CMTime {
        CMTimeCompare(a, b) >= 0 ? a : b
    }

    private static func makeCompatibleExportSession(
        composition: AVMutableComposition,
        videoComposition: AVMutableVideoComposition
    ) async throws -> AVAssetExportSession {
        let preferredPresets = [
            AVAssetExportPresetHighestQuality,
            AVAssetExportPreset1280x720,
            AVAssetExportPresetMediumQuality
        ]
        for preset in preferredPresets {
            let compatible = await AVAssetExportSession.compatibility(
                ofExportPreset: preset,
                with: composition,
                outputFileType: .mp4
            )
            guard compatible,
                  let session = AVAssetExportSession(asset: composition, presetName: preset) else {
                continue
            }
            let supportedTypes = await session.compatibleFileTypes
            guard supportedTypes.contains(.mp4) else { continue }
            session.videoComposition = videoComposition
            return session
        }
        throw MultiTakeComposeError.exportSessionUnavailable
    }

    private static func executeExport(
        session: AVAssetExportSession,
        outputURL: URL,
        onProgress: @escaping @MainActor (Double) -> Void
    ) async throws {
        nonisolated(unsafe) let exportSession = session
        let progressTask = Task { @MainActor in
            for await state in exportSession.states(updateInterval: 0.1) {
                switch state {
                case .pending, .waiting:
                    onProgress(0.02)
                case .exporting(let progress):
                    onProgress(progress.fractionCompleted)
                @unknown default:
                    break
                }
            }
        }
        defer { progressTask.cancel() }

        do {
            try await exportSession.export(to: outputURL, as: .mp4)
        } catch is CancellationError {
            throw MultiTakeComposeError.exportCancelled
        } catch {
            throw MultiTakeComposeError.exportFailed(error.localizedDescription)
        }
    }
}

// MARK: - Custom CoreImage + CoreText Video Compositor (Device & Simulator Safe)

nonisolated final class KineticCaptionCompositionInstruction: NSObject, AVVideoCompositionInstructionProtocol {
    let timeRange: CMTimeRange
    let enablePostProcessing: Bool = false
    let containsTweening: Bool = true
    var requiredSourceTrackIDs: [NSValue]? {
        [NSNumber(value: videoTrackID)]
    }
    let passthroughTrackID: CMPersistentTrackID = kCMPersistentTrackID_Invalid

    let videoTrackID: CMPersistentTrackID
    let sourceNaturalSize: CGSize
    let topLeftTransform: CGAffineTransform
    let renderSize: CGSize
    let captionPlan: KineticCaptionPlan
    let options: MultiTakeComposeOptions

    init(
        timeRange: CMTimeRange,
        videoTrackID: CMPersistentTrackID,
        sourceNaturalSize: CGSize,
        topLeftTransform: CGAffineTransform,
        renderSize: CGSize,
        captionPlan: KineticCaptionPlan,
        options: MultiTakeComposeOptions
    ) {
        self.timeRange = timeRange
        self.videoTrackID = videoTrackID
        self.sourceNaturalSize = sourceNaturalSize
        self.topLeftTransform = topLeftTransform
        self.renderSize = renderSize
        self.captionPlan = captionPlan
        self.options = options
        super.init()
    }
}

nonisolated final class KineticCaptionVideoCompositor: NSObject, AVVideoCompositing {
    private nonisolated struct CaptionCacheKey: Equatable, Sendable {
        let phraseIndex: Int
        let activeWordIndex: Int
        let width: Int
        let height: Int
    }

    private nonisolated struct CaptionCacheEntry: Sendable {
        let key: CaptionCacheKey
        let cgImage: CGImage?
    }

    private nonisolated struct MeasuredToken {
        let globalIndex: Int
        let word: KineticCaptionWord
        let baseAttributed: NSAttributedString
        let activeAttributed: NSAttributedString
        let width: CGFloat
        let ascent: CGFloat
        let descent: CGFloat
        let leading: CGFloat
        let spaceAfter: CGFloat
    }

    var sourcePixelBufferAttributes: [String: any Sendable]? {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    var requiredPixelBufferAttributesForRenderContext: [String: any Sendable] {
        [kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_32BGRA)]
    }

    private let renderQueue = DispatchQueue(
        label: "com.dante.MultiTakeVideoComposer.render",
        qos: .userInitiated,
        autoreleaseFrequency: .workItem
    )
    private let cancellationLock = OSAllocatedUnfairLock<UInt64>(initialState: 0)
    private let cacheLock = OSAllocatedUnfairLock<CaptionCacheEntry?>(initialState: nil)
    private let srgbColorSpace: CGColorSpace
    private let rec709ColorSpace: CGColorSpace
    private nonisolated(unsafe) let ciContext: CIContext

    override init() {
        let srgb = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        self.srgbColorSpace = srgb
        self.rec709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709) ?? srgb
        self.ciContext = CIContext(options: [
            .workingColorSpace: srgb,
            .cacheIntermediates: false
        ])
        super.init()
    }

    func renderContextChanged(_ newRenderContext: AVVideoCompositionRenderContext) {
        // Output pixel buffer dimensions are validated per-request from renderContext.
    }

    func startRequest(_ asyncVideoCompositionRequest: AVAsynchronousVideoCompositionRequest) {
        let generation = cancellationLock.withLock { $0 }
        nonisolated(unsafe) let request = asyncVideoCompositionRequest
        renderQueue.async { [self] in
            autoreleasepool {
                self.render(request: request, expectedGeneration: generation)
            }
        }
    }

    func cancelAllPendingVideoCompositionRequests() {
        cancellationLock.withLock { $0 &+= 1 }
        cacheLock.withLock { $0 = nil }
    }

    private func render(
        request: AVAsynchronousVideoCompositionRequest,
        expectedGeneration: UInt64
    ) {
        guard cancellationLock.withLock({ $0 }) == expectedGeneration else {
            request.finishCancelledRequest()
            return
        }
        guard let instruction = request.videoCompositionInstruction as? KineticCaptionCompositionInstruction else {
            request.finish(with: MultiTakeComposeError.exportFailed("Missing kinetic caption instruction."))
            return
        }
        guard let sourceBuffer = request.sourceFrame(byTrackID: instruction.videoTrackID) else {
            request.finish(with: MultiTakeComposeError.exportFailed("Missing source video frame."))
            return
        }
        guard let outputBuffer = request.renderContext.newPixelBuffer() else {
            request.finish(with: MultiTakeComposeError.exportFailed("Unable to allocate output pixel buffer."))
            return
        }

        let renderSize = instruction.renderSize
        let renderBounds = CGRect(origin: .zero, size: renderSize)

        // Normalize source pixel buffer origin and align decoded dimensions to instruction.sourceNaturalSize if needed.
        let sourceImage = CIImage(cvPixelBuffer: sourceBuffer)
        let srcOrigin = sourceImage.extent.origin
        var normalizedSource = (srcOrigin == .zero)
            ? sourceImage
            : sourceImage.transformed(by: CGAffineTransform(translationX: -srcOrigin.x, y: -srcOrigin.y))
        let decodedSize = normalizedSource.extent.size
        let naturalSize = instruction.sourceNaturalSize
        if decodedSize.width > 0, decodedSize.height > 0,
           naturalSize.width > 0, naturalSize.height > 0,
           (abs(decodedSize.width - naturalSize.width) > 0.5 || abs(decodedSize.height - naturalSize.height) > 0.5) {
            normalizedSource = normalizedSource.transformed(
                by: CGAffineTransform(
                    scaleX: naturalSize.width / decodedSize.width,
                    y: naturalSize.height / decodedSize.height
                )
            )
        }

        // Conjugate top-left AVFoundation aspectFitTransform into bottom-left CoreImage space.
        let srcHeight = normalizedSource.extent.height
        let srcFlip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: srcHeight)
        let dstFlip = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: 0, ty: renderSize.height)
        let ciTransform = srcFlip
            .concatenating(instruction.topLeftTransform)
            .concatenating(dstFlip)

        let transformedVideo = normalizedSource.transformed(by: ciTransform)
        let background = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 1)).cropped(to: renderBounds)
        var composited = transformedVideo.composited(over: background).cropped(to: renderBounds)

        let compositionSeconds = CMTimeGetSeconds(request.compositionTime)
        if compositionSeconds.isFinite,
           let (phraseIndex, phrase, activeWordIndex) = Self.activeCaptionState(
               at: compositionSeconds,
               in: instruction.captionPlan,
               style: instruction.options.captionStyle
           ) {
            let key = CaptionCacheKey(
                phraseIndex: phraseIndex,
                activeWordIndex: activeWordIndex,
                width: Int(renderSize.width.rounded()),
                height: Int(renderSize.height.rounded())
            )
            let overlayCGImage: CGImage?
            if let cached = cacheLock.withLock({ $0 }), cached.key == key {
                overlayCGImage = cached.cgImage
            } else {
                let rendered = Self.renderCaptionOverlay(
                    phrase: phrase,
                    activeWordIndex: activeWordIndex,
                    renderSize: renderSize,
                    options: instruction.options,
                    colorSpace: srgbColorSpace
                )
                cacheLock.withLock { $0 = CaptionCacheEntry(key: key, cgImage: rendered) }
                overlayCGImage = rendered
            }
            if let overlayCGImage {
                let overlay = CIImage(cgImage: overlayCGImage)
                composited = overlay.composited(over: composited).cropped(to: renderBounds)
            }
        }

        let outWidth = CGFloat(CVPixelBufferGetWidth(outputBuffer))
        let outHeight = CGFloat(CVPixelBufferGetHeight(outputBuffer))
        let outputBounds: CGRect
        if outWidth > 0, outHeight > 0,
           (abs(outWidth - renderSize.width) > 0.5 || abs(outHeight - renderSize.height) > 0.5) {
            outputBounds = CGRect(x: 0, y: 0, width: outWidth, height: outHeight)
            composited = composited
                .transformed(by: CGAffineTransform(scaleX: outWidth / renderSize.width, y: outHeight / renderSize.height))
                .cropped(to: outputBounds)
        } else {
            outputBounds = renderBounds
        }

        guard cancellationLock.withLock({ $0 }) == expectedGeneration else {
            request.finishCancelledRequest()
            return
        }

        ciContext.render(composited, to: outputBuffer, bounds: outputBounds, colorSpace: rec709ColorSpace)
        request.finish(withComposedVideoFrame: outputBuffer)
    }

    private static func activeCaptionState(
        at timeSeconds: Double,
        in plan: KineticCaptionPlan,
        style: KineticCaptionStyle
    ) -> (phraseIndex: Int, phrase: KineticCaptionPhrase, activeWordIndex: Int)? {
        guard !plan.phrases.isEmpty else { return nil }
        for (idx, phrase) in plan.phrases.enumerated() {
            if timeSeconds < phrase.startSeconds {
                break
            }
            let isLast = idx + 1 == plan.phrases.count
            let inRange = isLast ? timeSeconds <= phrase.endSeconds : timeSeconds < phrase.endSeconds
            if inRange {
                guard style != .minimalClassic else {
                    return (idx, phrase, -1)
                }
                var activeIndex = -1
                for (wordIdx, word) in phrase.words.enumerated() {
                    if timeSeconds >= word.startSeconds && timeSeconds < word.endSeconds {
                        activeIndex = wordIdx
                        break
                    }
                    if word.startSeconds <= timeSeconds {
                        activeIndex = wordIdx
                    }
                }
                return (idx, phrase, activeIndex)
            }
        }
        return nil
    }

    // MARK: - Pure CoreText + CoreGraphics Caption Overlay Rasterizer

    private static func makeCoreTextFont(size: CGFloat, bold: Bool) -> CTFont {
        if bold, let emphasized = CTFontCreateUIFontForLanguage(.emphasizedSystem, size, nil) {
            return emphasized
        }
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("HelveticaNeue" as CFString, size, nil)
        if bold, let boldFont = CTFontCreateCopyWithSymbolicTraits(base, size, nil, .traitBold, .traitBold) {
            return boldFont
        }
        return base
    }

    private static func makeCoreTextAttributedString(
        _ string: String,
        font: CTFont,
        foregroundColor: CGColor,
        strokeColor: CGColor? = nil,
        strokeWidthPercent: Double? = nil,
        direction: PromptTextDirection? = nil
    ) -> NSAttributedString {
        var attrs: [NSAttributedString.Key: Any] = [
            NSAttributedString.Key(kCTFontAttributeName as String): font,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): foregroundColor
        ]
        if let strokeColor, let strokeWidthPercent {
            attrs[NSAttributedString.Key(kCTStrokeColorAttributeName as String)] = strokeColor
            attrs[NSAttributedString.Key(kCTStrokeWidthAttributeName as String)] = NSNumber(value: strokeWidthPercent)
        }
        if direction == .rightToLeft {
            var writingDirection = CTWritingDirection.rightToLeft
            let paragraphStyle: CTParagraphStyle = withUnsafePointer(to: &writingDirection) { ptr in
                var setting = CTParagraphStyleSetting(
                    spec: .baseWritingDirection,
                    valueSize: MemoryLayout<CTWritingDirection>.size,
                    value: ptr
                )
                return CTParagraphStyleCreate(&setting, 1)
            }
            attrs[NSAttributedString.Key(kCTParagraphStyleAttributeName as String)] = paragraphStyle
        }
        return NSAttributedString(string: string, attributes: attrs)
    }

    private static func measureAttributed(_ attributed: NSAttributedString) -> (width: CGFloat, ascent: CGFloat, descent: CGFloat, leading: CGFloat) {
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        var leading: CGFloat = 0
        let width = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
        return (max(1, width), max(1, ascent), max(0, descent), max(0, leading))
    }

    private static func needsSpaceBetween(_ left: String, _ right: String) -> Bool {
        guard let lastScalar = left.unicodeScalars.last,
              let firstScalar = right.unicodeScalars.first else {
            return true
        }
        return !(lastScalar.isPromptCJK && firstScalar.isPromptCJK)
    }

    private static func joinedDisplayLine(_ words: [KineticCaptionWord]) -> String {
        var result = ""
        for (idx, word) in words.enumerated() {
            if idx > 0, needsSpaceBetween(words[idx - 1].text, word.text) {
                result.append(" ")
            }
            result.append(word.text)
        }
        return result
    }

    private static func renderCaptionOverlay(
        phrase: KineticCaptionPhrase,
        activeWordIndex: Int,
        renderSize: CGSize,
        options: MultiTakeComposeOptions,
        colorSpace: CGColorSpace
    ) -> CGImage? {
        let width = Int(renderSize.width.rounded())
        let height = Int(renderSize.height.rounded())
        guard width > 0, height > 0 else { return nil }

        let bitmapInfo = CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: bitmapInfo
        ) else {
            return nil
        }

        ctx.setAllowsAntialiasing(true)
        ctx.setShouldAntialias(true)
        ctx.setAllowsFontSmoothing(true)
        ctx.setShouldSmoothFonts(true)
        ctx.textMatrix = .identity

        let whiteColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 1.0)
        let dimWhiteColor = CGColor(srgbRed: 1.0, green: 1.0, blue: 1.0, alpha: 0.86)
        let blackColor = CGColor(srgbRed: 0.0, green: 0.0, blue: 0.0, alpha: 1.0)
        let backdropColor = CGColor(srgbRed: 0.05, green: 0.06, blue: 0.08, alpha: 0.78)
        let highlightYellowColor = CGColor(srgbRed: 1.0, green: 0.84, blue: 0.04, alpha: 1.0)
        let accentPillColor = CGColor(
            srgbRed: CGFloat(max(0, min(1, options.accentRed))),
            green: CGFloat(max(0, min(1, options.accentGreen))),
            blue: CGFloat(max(0, min(1, options.accentBlue))),
            alpha: 0.96
        )

        let minSide = min(renderSize.width, renderSize.height)
        let baseFontSize: CGFloat = {
            switch options.captionStyle {
            case .boldPop:        return max(26, min(72, (minSide * 0.058).rounded()))
            case .studioPill:     return max(24, min(64, (minSide * 0.052).rounded()))
            case .minimalClassic: return max(22, min(56, (minSide * 0.044).rounded()))
            }
        }()

        let maxLineWidth = renderSize.width * 0.88
        let anchorY = renderSize.height * CGFloat(options.captionPosition.normalizedBottomY)

        switch options.captionStyle {
        case .minimalClassic:
            drawMinimalClassicPhrase(
                phrase: phrase,
                in: ctx,
                renderSize: renderSize,
                maxLineWidth: maxLineWidth,
                anchorY: anchorY,
                baseFontSize: baseFontSize,
                textColor: whiteColor,
                backdropColor: backdropColor,
                blackColor: blackColor
            )
        case .boldPop:
            drawWordKineticPhrase(
                phrase: phrase,
                activeWordIndex: activeWordIndex,
                style: .boldPop,
                in: ctx,
                renderSize: renderSize,
                maxLineWidth: maxLineWidth,
                anchorY: anchorY,
                baseFontSize: baseFontSize,
                baseTextColor: whiteColor,
                activeTextColor: highlightYellowColor,
                pillColor: accentPillColor,
                backdropColor: backdropColor,
                blackColor: blackColor
            )
        case .studioPill:
            drawWordKineticPhrase(
                phrase: phrase,
                activeWordIndex: activeWordIndex,
                style: .studioPill,
                in: ctx,
                renderSize: renderSize,
                maxLineWidth: maxLineWidth,
                anchorY: anchorY,
                baseFontSize: baseFontSize,
                baseTextColor: dimWhiteColor,
                activeTextColor: whiteColor,
                pillColor: accentPillColor,
                backdropColor: backdropColor,
                blackColor: blackColor
            )
        }

        return ctx.makeImage()
    }

    private static func wrapPlainPhrase(
        _ words: [KineticCaptionWord],
        font: CTFont,
        textColor: CGColor,
        maxLineWidth: CGFloat
    ) -> [String] {
        guard !words.isEmpty else { return [] }
        var lines: [[KineticCaptionWord]] = [[]]
        for word in words {
            var candidate = lines[lines.count - 1]
            candidate.append(word)
            let text = joinedDisplayLine(candidate)
            let w = measureAttributed(makeCoreTextAttributedString(text, font: font, foregroundColor: textColor)).width
            if w <= maxLineWidth || lines[lines.count - 1].isEmpty || lines.count >= 2 {
                lines[lines.count - 1].append(word)
            } else {
                lines.append([word])
            }
        }
        return lines.map { joinedDisplayLine($0) }
    }

    private static func drawMinimalClassicPhrase(
        phrase: KineticCaptionPhrase,
        in ctx: CGContext,
        renderSize: CGSize,
        maxLineWidth: CGFloat,
        anchorY: CGFloat,
        baseFontSize: CGFloat,
        textColor: CGColor,
        backdropColor: CGColor,
        blackColor: CGColor
    ) {
        let fullText = joinedDisplayLine(phrase.words)
        guard !fullText.isEmpty else { return }

        var fontSize = baseFontSize
        var font = makeCoreTextFont(size: fontSize, bold: false)
        var linesText = wrapPlainPhrase(phrase.words, font: font, textColor: textColor, maxLineWidth: maxLineWidth)

        let widestLine = linesText.map {
            measureAttributed(makeCoreTextAttributedString($0, font: font, foregroundColor: textColor)).width
        }.max() ?? 1
        if widestLine > maxLineWidth {
            fontSize = max(16, fontSize * (maxLineWidth / widestLine))
            font = makeCoreTextFont(size: fontSize, bold: false)
            linesText = wrapPlainPhrase(phrase.words, font: font, textColor: textColor, maxLineWidth: maxLineWidth)
        }

        let lineAttrs = linesText.map {
            makeCoreTextAttributedString($0, font: font, foregroundColor: textColor, direction: phrase.direction)
        }
        let lineMeasurements = lineAttrs.map { measureAttributed($0) }
        let maxW = min(maxLineWidth, lineMeasurements.map(\.width).max() ?? 1)
        let singleLineHeight = (lineMeasurements.map { $0.ascent + $0.descent + $0.leading }.max() ?? (fontSize * 1.25)) + 8
        let totalTextHeight = singleLineHeight * CGFloat(max(1, linesText.count))

        let padH: CGFloat = 18
        let padV: CGFloat = 10
        let boxWidth = min(renderSize.width * 0.92, maxW + padH * 2 + 10)
        let boxHeight = totalTextHeight + padV * 2
        let clampedBottomY = max(24, min(renderSize.height - boxHeight - 24, anchorY - boxHeight * 0.5))
        let boxFrame = CGRect(
            x: (renderSize.width - boxWidth) * 0.5,
            y: clampedBottomY,
            width: boxWidth,
            height: boxHeight
        )
        let boxRadius = min(12, min(boxFrame.width, boxFrame.height) * 0.5)

        ctx.saveGState()
        ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 6, color: blackColor.copy(alpha: 0.38))
        ctx.setFillColor(backdropColor)
        let backdropPath = CGPath(roundedRect: boxFrame, cornerWidth: boxRadius, cornerHeight: boxRadius, transform: nil)
        ctx.addPath(backdropPath)
        ctx.fillPath()
        ctx.restoreGState()

        // Under bottom-left CoreGraphics coordinates, line 0 sits on top.
        for (lineIndex, attr) in lineAttrs.enumerated() {
            let m = lineMeasurements[lineIndex]
            let linesBelow = lineAttrs.count - 1 - lineIndex
            let lineBottomY = clampedBottomY + padV + CGFloat(linesBelow) * singleLineHeight
            let baselineY = lineBottomY + m.descent + 4
            let x = (renderSize.width - m.width) * 0.5
            let ctLine = CTLineCreateWithAttributedString(attr)
            ctx.textMatrix = .identity
            ctx.textPosition = CGPoint(x: x, y: baselineY)
            CTLineDraw(ctLine, ctx)
        }
    }

    private static func drawWordKineticPhrase(
        phrase: KineticCaptionPhrase,
        activeWordIndex: Int,
        style: KineticCaptionStyle,
        in ctx: CGContext,
        renderSize: CGSize,
        maxLineWidth: CGFloat,
        anchorY: CGFloat,
        baseFontSize: CGFloat,
        baseTextColor: CGColor,
        activeTextColor: CGColor,
        pillColor: CGColor,
        backdropColor: CGColor,
        blackColor: CGColor
    ) {
        guard !phrase.words.isEmpty else { return }

        let isBoldPop = style == .boldPop
        let strokeColor: CGColor? = isBoldPop ? blackColor : nil
        let strokeWidth: Double? = isBoldPop ? -5.0 : nil

        func measuredLineWidth(_ line: [MeasuredToken]) -> CGFloat {
            line.enumerated().reduce(CGFloat(0)) { acc, item in
                acc + item.element.width + (item.offset + 1 < line.count ? item.element.spaceAfter : 0)
            }
        }

        func buildMeasuredTokens(fontSize: CGFloat) -> [MeasuredToken] {
            let ctFont = makeCoreTextFont(size: fontSize, bold: true)
            let spaceWidth = measureAttributed(
                makeCoreTextAttributedString(" ", font: ctFont, foregroundColor: baseTextColor)
            ).width
            return phrase.words.enumerated().map { idx, word in
                let displayWord = isBoldPop ? word.text.uppercased() : word.text
                let baseAttr = makeCoreTextAttributedString(
                    displayWord,
                    font: ctFont,
                    foregroundColor: baseTextColor,
                    strokeColor: strokeColor,
                    strokeWidthPercent: strokeWidth
                )
                let activeAttr = makeCoreTextAttributedString(
                    displayWord,
                    font: ctFont,
                    foregroundColor: activeTextColor,
                    strokeColor: strokeColor,
                    strokeWidthPercent: strokeWidth
                )
                let m = measureAttributed(baseAttr)
                let hasSpaceAfter: Bool = {
                    guard idx + 1 < phrase.words.count else { return false }
                    return needsSpaceBetween(word.text, phrase.words[idx + 1].text)
                }()
                return MeasuredToken(
                    globalIndex: idx,
                    word: word,
                    baseAttributed: baseAttr,
                    activeAttributed: activeAttr,
                    width: m.width,
                    ascent: m.ascent,
                    descent: m.descent,
                    leading: m.leading,
                    spaceAfter: hasSpaceAfter ? max(spaceWidth, fontSize * 0.26) : 2
                )
            }
        }

        func wrapTokens(_ tokens: [MeasuredToken]) -> [[MeasuredToken]] {
            var lines: [[MeasuredToken]] = [[]]
            var currentLineWidth: CGFloat = 0
            for token in tokens {
                let added: CGFloat
                if let prev = lines[lines.count - 1].last {
                    added = prev.spaceAfter + token.width
                } else {
                    added = token.width
                }
                if currentLineWidth + added <= maxLineWidth || lines[lines.count - 1].isEmpty || lines.count >= 2 {
                    lines[lines.count - 1].append(token)
                    currentLineWidth += added
                } else {
                    lines.append([token])
                    currentLineWidth = token.width
                }
            }
            return lines
        }

        var fontSize = baseFontSize
        var tokens = buildMeasuredTokens(fontSize: fontSize)

        if let maxSingleWidth = tokens.map(\.width).max(), maxSingleWidth + 24 > maxLineWidth {
            fontSize = max(16, fontSize * ((maxLineWidth - 24) / maxSingleWidth))
            tokens = buildMeasuredTokens(fontSize: fontSize)
        }

        var wrappedLines = wrapTokens(tokens)
        let widestWrappedLine = wrappedLines.map(measuredLineWidth).max() ?? 1
        if widestWrappedLine > maxLineWidth && fontSize > 16 {
            fontSize = max(16, fontSize * (maxLineWidth / widestWrappedLine))
            tokens = buildMeasuredTokens(fontSize: fontSize)
            wrappedLines = wrapTokens(tokens)
        }

        let lineHeights: [CGFloat] = wrappedLines.map { line in
            let maxAsc = line.map(\.ascent).max() ?? fontSize * 0.85
            let maxDesc = line.map(\.descent).max() ?? fontSize * 0.22
            return maxAsc + maxDesc + 14
        }
        let lineSpacing: CGFloat = 6
        let totalHeight = lineHeights.reduce(0, +) + lineSpacing * CGFloat(max(0, wrappedLines.count - 1))
        let maxActualLineWidth = wrappedLines.map(measuredLineWidth).max() ?? 1

        let bottomY = max(28, min(renderSize.height - totalHeight - 28, anchorY - totalHeight * 0.5))

        if style == .studioPill {
            let padH: CGFloat = 20
            let padV: CGFloat = 12
            let bgWidth = min(renderSize.width * 0.92, maxActualLineWidth + padH * 2)
            let bgHeight = totalHeight + padV * 2
            let bgFrame = CGRect(
                x: (renderSize.width - bgWidth) * 0.5,
                y: bottomY - padV,
                width: bgWidth,
                height: bgHeight
            )
            let bgRadius = min(16, min(bgFrame.width, bgFrame.height) * 0.5)
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -3), blur: 8, color: blackColor.copy(alpha: 0.38))
            ctx.setFillColor(backdropColor)
            ctx.addPath(CGPath(roundedRect: bgFrame, cornerWidth: bgRadius, cornerHeight: bgRadius, transform: nil))
            ctx.fillPath()
            ctx.restoreGState()
        }

        let isRTL = phrase.direction == .rightToLeft

        for (lineIndex, line) in wrappedLines.enumerated() {
            let lineWidth = measuredLineWidth(line)
            let lineHeight = lineHeights[lineIndex]
            let maxDescent = line.map(\.descent).max() ?? fontSize * 0.22
            let linesBelow = wrappedLines.count - 1 - lineIndex
            let yOffsetBelow = (0..<linesBelow).reduce(CGFloat(0)) { acc, idx in
                let belowLineIdx = wrappedLines.count - 1 - idx
                return acc + lineHeights[belowLineIdx] + lineSpacing
            }
            let lineY = bottomY + yOffsetBelow
            let baselineY = lineY + maxDescent + 6

            let orderedLine = isRTL ? Array(line.reversed()) : line
            var xCursor = (renderSize.width - lineWidth) * 0.5

            for (posInLine, token) in orderedLine.enumerated() {
                let isActive = token.globalIndex == activeWordIndex

                if style == .studioPill && isActive {
                    let pillPadX: CGFloat = 8
                    let pillPadY: CGFloat = 2
                    let pillFrame = CGRect(
                        x: xCursor - pillPadX,
                        y: lineY + pillPadY,
                        width: token.width + pillPadX * 2,
                        height: max(12, lineHeight - pillPadY * 2)
                    )
                    let radius = min(10, min(pillFrame.width * 0.5, pillFrame.height * 0.35))
                    ctx.saveGState()
                    ctx.setShadow(offset: CGSize(width: 0, height: -2), blur: 4, color: blackColor.copy(alpha: 0.25))
                    ctx.setFillColor(pillColor)
                    ctx.addPath(CGPath(roundedRect: pillFrame, cornerWidth: radius, cornerHeight: radius, transform: nil))
                    ctx.fillPath()
                    ctx.restoreGState()
                }

                let attr = isActive ? token.activeAttributed : token.baseAttributed
                let ctLine = CTLineCreateWithAttributedString(attr)

                if isBoldPop && isActive {
                    let centerX = xCursor + token.width * 0.5
                    let centerY = baselineY + token.ascent * 0.35
                    ctx.saveGState()
                    ctx.translateBy(x: centerX, y: centerY)
                    ctx.scaleBy(x: 1.06, y: 1.06)
                    ctx.translateBy(x: -centerX, y: -centerY)
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x: xCursor, y: baselineY)
                    CTLineDraw(ctLine, ctx)
                    ctx.restoreGState()
                } else {
                    ctx.textMatrix = .identity
                    ctx.textPosition = CGPoint(x: xCursor, y: baselineY)
                    CTLineDraw(ctLine, ctx)
                }

                let advanceSpace: CGFloat = (posInLine + 1 < orderedLine.count)
                    ? (isRTL ? orderedLine[posInLine + 1].spaceAfter : token.spaceAfter)
                    : 0
                xCursor += token.width + advanceSpace
            }
        }
    }
}

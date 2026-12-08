//
//  StudioMediaConverter.swift
//  Dante for Creators
//
//  On-device hardware-accelerated format converter using AVFoundation + Apple Vision
//  subject/face auto-reframe (macOS + iOS/iPadOS parity). Zero cloud uploads required.
//  Zero AppKit/UIKit/SwiftUI imports; Swift 5.9 / Swift 5 / Swift 6 `Sendable` clean.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CoreMedia)
import CoreMedia
#endif
#if canImport(AVFoundation)
@preconcurrency import AVFoundation
#endif
#if canImport(Vision)
import Vision
#endif

nonisolated enum StudioMediaConversionError: LocalizedError, Equatable, Sendable {
    case symlinkRejected
    case sameInputAndOutputURL
    case unreadableSourceMedia
    case unsupportedPreset
    case exportSessionCreationFailed
    case exportFailed(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .symlinkRejected:
            return "Symbolic links are rejected for media conversion safety."
        case .sameInputAndOutputURL:
            return "Choose a different export destination so the original source recording is not overwritten."
        case .unreadableSourceMedia:
            return "The selected media file has no readable audio or video tracks."
        case .unsupportedPreset:
            return "This media preset is not supported on the current device."
        case .exportSessionCreationFailed:
            return "Unable to initialize Apple AVFoundation export session for this format."
        case .exportFailed(let reason):
            return "Format conversion failed: \(reason)"
        }
    }
}

nonisolated struct NormalizedFocusPoint: Equatable, Hashable, Sendable {
    let x: Double
    let y: Double

    static let center = NormalizedFocusPoint(x: 0.5, y: 0.5)

    nonisolated init(x: Double, y: Double) {
        self.x = x.isFinite ? min(1.0, max(0.0, x)) : 0.5
        self.y = y.isFinite ? min(1.0, max(0.0, y)) : 0.5
    }
}

nonisolated enum StudioMediaConverter {

    /// Pure deterministic aspect-fill + clamped focal crop transform math (unit-testable on any host).
    #if canImport(CoreGraphics)
    nonisolated static func computeAspectFillTransform(
        sourceSize: CGSize,
        targetSize: CGSize,
        focus: NormalizedFocusPoint = .center
    ) -> CGAffineTransform {
        guard sourceSize.width > 0, sourceSize.height > 0,
              targetSize.width > 0, targetSize.height > 0 else {
            return .identity
        }
        let scale = max(targetSize.width / sourceSize.width, targetSize.height / sourceSize.height)
        let scaledW = sourceSize.width * scale
        let scaledH = sourceSize.height * scale

        let excessW = max(0, scaledW - targetSize.width)
        let excessH = max(0, scaledH - targetSize.height)

        let desiredOffsetX = (CGFloat(focus.x) * scaledW) - (targetSize.width * 0.5)
        let desiredOffsetY = (CGFloat(focus.y) * scaledH) - (targetSize.height * 0.5)

        let clampedOffsetX = min(excessW, max(0, desiredOffsetX))
        let clampedOffsetY = min(excessH, max(0, desiredOffsetY))

        return CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: -clampedOffsetX, y: -clampedOffsetY))
    }
    #endif

    /// Rejects symbolic link paths cleanly via POSIX `lstat` before media read/write.
    nonisolated static func assertNotSymlink(_ url: URL) throws {
        #if canImport(Darwin)
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw StudioMediaConversionError.symlinkRejected
        }
        #endif
    }

    /// Refuses identical source and destination paths (including hardlinks/aliases via `(st_dev, st_ino)`).
    nonisolated static func assertDistinctInputAndOutput(inputURL: URL, outputURL: URL) throws {
        if inputURL.standardizedFileURL.path == outputURL.standardizedFileURL.path {
            throw StudioMediaConversionError.sameInputAndOutputURL
        }
        #if canImport(Darwin)
        var inStat = stat()
        var outStat = stat()
        if lstat(inputURL.path, &inStat) == 0,
           lstat(outputURL.path, &outStat) == 0,
           inStat.st_dev == outStat.st_dev,
           inStat.st_ino == outStat.st_ino {
            throw StudioMediaConversionError.sameInputAndOutputURL
        }
        #endif
    }

    #if canImport(AVFoundation) && canImport(CoreMedia) && canImport(CoreGraphics)
    /// Samples keyframe(s) with Apple Vision face detection (falling back to attention saliency)
    /// to keep the speaker centered during aspect-ratio conversion (e.g., 16:9 -> 9:16).
    nonisolated static func detectPrimaryFocusPoint(in asset: AVAsset) async -> NormalizedFocusPoint {
        #if canImport(Vision)
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 640, height: 640)

        guard let duration = try? await asset.load(.duration),
              duration.isNumeric, duration.seconds > 0 else {
            return .center
        }
        let sampleTime = CMTime(seconds: min(2.0, duration.seconds * 0.25), preferredTimescale: 600)
        guard let cgImage = try? await generator.image(at: sampleTime).image else {
            return .center
        }

        // Run synchronous Vision inference off the caller's executor so the UI / cooperative pool stays responsive.
        return await Task.detached(priority: .userInitiated) {
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            let faceRequest = VNDetectFaceRectanglesRequest()
            if (try? handler.perform([faceRequest])) != nil,
               let primaryFace = faceRequest.results?.max(by: { ($0.boundingBox.width * $0.boundingBox.height) < ($1.boundingBox.width * $1.boundingBox.height) }) {
                let box = primaryFace.boundingBox
                return NormalizedFocusPoint(x: Double(box.midX), y: 1.0 - Double(box.midY))
            }

            let saliencyRequest = VNGenerateAttentionBasedSaliencyImageRequest()
            if (try? handler.perform([saliencyRequest])) != nil,
               let topRegion = saliencyRequest.results?.first?.salientObjects?.first {
                let box = topRegion.boundingBox
                return NormalizedFocusPoint(x: Double(box.midX), y: 1.0 - Double(box.midY))
            }
            return NormalizedFocusPoint.center
        }.value
        #else
        return .center
        #endif
    }

    /// Converts a local recorded `.mov`/`.mp4` into the requested `PlatformMediaPreset` on-device.
    /// Exports to an isolated temporary file first and only writes to `outputURL` after completion so
    /// source recordings and prior exports are never deleted on error or cancellation.
    nonisolated static func convert(
        inputURL: URL,
        preset: PlatformMediaPreset,
        outputURL: URL,
        enableAutoReframe: Bool = true,
        enforceMaxDurationTrim: Bool = true
    ) async throws -> FormatConversionOutput {
        let didAccessInput = inputURL.startAccessingSecurityScopedResource()
        let didAccessOutput = outputURL.startAccessingSecurityScopedResource()
        defer {
            if didAccessInput { inputURL.stopAccessingSecurityScopedResource() }
            if didAccessOutput { outputURL.stopAccessingSecurityScopedResource() }
        }
        try assertNotSymlink(inputURL)
        try assertNotSymlink(outputURL)
        try assertDistinctInputAndOutput(inputURL: inputURL, outputURL: outputURL)
        try Task.checkCancellation()

        let asset = AVURLAsset(url: inputURL)
        let duration = try await asset.load(.duration)
        guard duration.isNumeric, duration.seconds > 0.05 else {
            throw StudioMediaConversionError.unreadableSourceMedia
        }

        let effectiveDurationSeconds: Double = {
            if enforceMaxDurationTrim, let limit = preset.maxDurationSeconds {
                return min(duration.seconds, limit)
            }
            return duration.seconds
        }()
        let timeRange = CMTimeRange(
            start: .zero,
            duration: CMTime(seconds: effectiveDurationSeconds, preferredTimescale: 600)
        )

        let stagedTempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-convert-\(UUID().uuidString).\(preset.fileExtension)")
        defer {
            try? FileManager.default.removeItem(at: stagedTempURL)
        }

        if preset.isAudioOnly {
            let audioTracks = try await asset.loadTracks(withMediaType: .audio)
            guard !audioTracks.isEmpty else {
                throw StudioMediaConversionError.unreadableSourceMedia
            }
            let composition = AVMutableComposition()
            if let sourceAudio = audioTracks.first,
               let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compAudio.insertTimeRange(timeRange, of: sourceAudio, at: .zero)
            }
            try Task.checkCancellation()
            let session = try await makeCompatibleExportSession(
                composition: composition,
                preferredPresets: [AVAssetExportPresetAppleM4A],
                fileType: .m4a
            )
            try await executeExport(session: session, outputURL: stagedTempURL, fileType: .m4a)
            try commitStagedExport(from: stagedTempURL, to: outputURL, inputURL: inputURL)
            let attrs = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)) ?? [:]
            let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
            return FormatConversionOutput(
                presetID: preset.id,
                platformName: preset.displayName,
                outputFilename: outputURL.lastPathComponent,
                width: 0,
                height: 0,
                durationSeconds: effectiveDurationSeconds,
                fileSizeBytes: size,
                autoReframed: false
            )
        }

        let videoTracks = try await asset.loadTracks(withMediaType: .video)
        guard let sourceVideo = videoTracks.first else {
            throw StudioMediaConversionError.unreadableSourceMedia
        }
        let naturalSize = try await sourceVideo.load(.naturalSize)
        let preferredTransform = try await sourceVideo.load(.preferredTransform)
        let orientedRect = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        let orientedSize = CGSize(width: abs(orientedRect.width), height: abs(orientedRect.height))
        let targetSize = CGSize(width: preset.width, height: preset.height)

        let focus: NormalizedFocusPoint = enableAutoReframe
            ? await detectPrimaryFocusPoint(in: asset)
            : .center
        try Task.checkCancellation()

        let composition = AVMutableComposition()
        guard let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw StudioMediaConversionError.exportSessionCreationFailed
        }
        try compVideo.insertTimeRange(timeRange, of: sourceVideo, at: .zero)

        let audioTracks = try await asset.loadTracks(withMediaType: .audio)
        if let sourceAudio = audioTracks.first,
           let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compAudio.insertTimeRange(timeRange, of: sourceAudio, at: .zero)
        }

        // Normalize source orientation into positive coordinates, then apply aspect-fill focal crop.
        let normalizeOrigin = CGAffineTransform(translationX: -orientedRect.origin.x, y: -orientedRect.origin.y)
        let cropTransform = computeAspectFillTransform(sourceSize: orientedSize, targetSize: targetSize, focus: focus)
        let finalTransform = preferredTransform.concatenating(normalizeOrigin).concatenating(cropTransform)

        let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compVideo)
        layerInstruction.setTransform(finalTransform, at: .zero)

        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: timeRange.duration)
        instruction.layerInstructions = [layerInstruction]

        let videoComposition = AVMutableVideoComposition()
        videoComposition.instructions = [instruction]
        videoComposition.renderSize = targetSize
        videoComposition.frameDuration = CMTime(value: 1, timescale: 30)

        let session = try await makeCompatibleExportSession(
            composition: composition,
            preferredPresets: [
                AVAssetExportPresetHighestQuality,
                AVAssetExportPreset1920x1080,
                AVAssetExportPreset1280x720,
                AVAssetExportPresetMediumQuality
            ],
            fileType: .mp4
        )
        session.videoComposition = videoComposition
        session.shouldOptimizeForNetworkUse = true

        try await executeExport(session: session, outputURL: stagedTempURL, fileType: .mp4)
        try commitStagedExport(from: stagedTempURL, to: outputURL, inputURL: inputURL)

        let attrs = (try? FileManager.default.attributesOfItem(atPath: outputURL.path)) ?? [:]
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        return FormatConversionOutput(
            presetID: preset.id,
            platformName: preset.displayName,
            outputFilename: outputURL.lastPathComponent,
            width: preset.width,
            height: preset.height,
            durationSeconds: effectiveDurationSeconds,
            fileSizeBytes: size,
            autoReframed: enableAutoReframe
        )
    }

    private nonisolated static func makeCompatibleExportSession(
        composition: AVMutableComposition,
        preferredPresets: [String],
        fileType: AVFileType
    ) async throws -> AVAssetExportSession {
        for preset in preferredPresets {
            let compatible = await AVAssetExportSession.compatibility(
                ofExportPreset: preset,
                with: composition,
                outputFileType: fileType
            )
            if compatible,
               let session = AVAssetExportSession(asset: composition, presetName: preset) {
                return session
            }
        }
        throw StudioMediaConversionError.exportSessionCreationFailed
    }

    private nonisolated static func commitStagedExport(
        from stagedURL: URL,
        to destinationURL: URL,
        inputURL: URL
    ) throws {
        try assertNotSymlink(destinationURL)
        try assertDistinctInputAndOutput(inputURL: inputURL, outputURL: destinationURL)
        let fm = FileManager.default
        if fm.fileExists(atPath: destinationURL.path) {
            // Write directly into an existing sandbox-authorized file via Data or replaceItemAt when permitted.
            if (try? fm.replaceItemAt(destinationURL, withItemAt: stagedURL)) == nil {
                try assertNotSymlink(destinationURL)
                try fm.removeItem(at: destinationURL)
                try fm.copyItem(at: stagedURL, to: destinationURL)
            }
        } else {
            try fm.copyItem(at: stagedURL, to: destinationURL)
        }
    }

    private nonisolated static func executeExport(
        session: AVAssetExportSession,
        outputURL: URL,
        fileType: AVFileType
    ) async throws {
        if #available(macOS 15.0, iOS 18.0, *) {
            do {
                try await session.export(to: outputURL, as: fileType)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw StudioMediaConversionError.exportFailed(error.localizedDescription)
            }
        } else {
            nonisolated(unsafe) let exportSession = session
            exportSession.outputURL = outputURL
            exportSession.outputFileType = fileType
            await withTaskCancellationHandler {
                await exportSession.export()
            } onCancel: {
                exportSession.cancelExport()
            }
            if Task.isCancelled || exportSession.status == .cancelled {
                throw CancellationError()
            }
            guard exportSession.status == .completed else {
                throw StudioMediaConversionError.exportFailed(exportSession.error?.localizedDescription ?? "Media export failed")
            }
        }
    }
    #endif
}

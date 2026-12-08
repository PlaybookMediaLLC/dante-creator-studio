//
//  PlatformMediaPreset.swift
//  Dante for Creators
//
//  Phase 5 canonical multi-platform media format specifications and duration/aspect compliance
//  helpers for on-device AVFoundation / VideoToolbox / Apple Vision format conversion.
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI imports).
//

import Foundation

nonisolated struct DurationComplianceResult: Equatable, Hashable, Sendable {
    let withinLimit: Bool
    let maxAllowedSeconds: Double?
    let warningMessage: String?
    let recommendedTrimSeconds: Double?
}

nonisolated struct PlatformMediaPreset: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let displayName: String
    let platform: PublishPlatform
    let width: Int
    let height: Int
    let targetVideoBitrateMbps: Double
    let audioBitrateKbps: Int
    let maxDurationSeconds: Double?
    let fileExtension: String
    let isAudioOnly: Bool
    let safeTopRatio: Double
    let safeBottomRatio: Double

    nonisolated var aspectRatio: Double {
        guard height > 0 else { return 16.0 / 9.0 }
        return Double(width) / Double(height)
    }

    nonisolated var resolutionLabel: String {
        isAudioOnly ? "AAC \(audioBitrateKbps) kbps" : "\(width)×\(height)"
    }

    nonisolated func validateDuration(_ durationSeconds: Double) -> DurationComplianceResult {
        let safeDuration = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        guard let limit = maxDurationSeconds else {
            return DurationComplianceResult(withinLimit: true, maxAllowedSeconds: nil, warningMessage: nil, recommendedTrimSeconds: nil)
        }
        if safeDuration <= limit {
            return DurationComplianceResult(withinLimit: true, maxAllowedSeconds: limit, warningMessage: nil, recommendedTrimSeconds: nil)
        }
        let excess = Int((safeDuration - limit).rounded(.up))
        return DurationComplianceResult(
            withinLimit: false,
            maxAllowedSeconds: limit,
            warningMessage: "Exceeds \(displayName) \(Int(limit))s limit by \(excess)s — will trim to \(Int(limit))s if enabled.",
            recommendedTrimSeconds: limit
        )
    }

    static let youtube16x9_1080p = PlatformMediaPreset(
        id: "youtube-16x9-1080p",
        displayName: "YouTube 16:9 (1080p)",
        platform: .youtubeLongForm,
        width: 1920,
        height: 1080,
        targetVideoBitrateMbps: 12.0,
        audioBitrateKbps: 256,
        maxDurationSeconds: nil,
        fileExtension: "mp4",
        isAudioOnly: false,
        safeTopRatio: 0.05,
        safeBottomRatio: 0.12
    )

    static let youtubeShorts9x16 = PlatformMediaPreset(
        id: "youtube-shorts-9x16",
        displayName: "YouTube Shorts (9:16)",
        platform: .youtubeShorts,
        width: 1080,
        height: 1920,
        targetVideoBitrateMbps: 10.0,
        audioBitrateKbps: 192,
        maxDurationSeconds: 180,
        fileExtension: "mp4",
        isAudioOnly: false,
        safeTopRatio: 0.14,
        safeBottomRatio: 0.22
    )

    static let instagramReels9x16 = PlatformMediaPreset(
        id: "instagram-reels-9x16",
        displayName: "Instagram Reels (9:16)",
        platform: .instagramReels,
        width: 1080,
        height: 1920,
        targetVideoBitrateMbps: 9.0,
        audioBitrateKbps: 192,
        maxDurationSeconds: 90,
        fileExtension: "mp4",
        isAudioOnly: false,
        safeTopRatio: 0.14,
        safeBottomRatio: 0.25
    )

    static let tiktok9x16 = PlatformMediaPreset(
        id: "tiktok-9x16",
        displayName: "TikTok (9:16)",
        platform: .tiktok,
        width: 1080,
        height: 1920,
        targetVideoBitrateMbps: 9.0,
        audioBitrateKbps: 192,
        maxDurationSeconds: 180,
        fileExtension: "mp4",
        isAudioOnly: false,
        safeTopRatio: 0.12,
        safeBottomRatio: 0.24
    )

    static let linkedIn4x5 = PlatformMediaPreset(
        id: "linkedin-4x5",
        displayName: "LinkedIn Feed (4:5)",
        platform: .linkedIn,
        width: 1080,
        height: 1350,
        targetVideoBitrateMbps: 8.0,
        audioBitrateKbps: 192,
        maxDurationSeconds: 600,
        fileExtension: "mp4",
        isAudioOnly: false,
        safeTopRatio: 0.06,
        safeBottomRatio: 0.10
    )

    static let podcastAudioM4A = PlatformMediaPreset(
        id: "podcast-audio-m4a",
        displayName: "Podcast Audio (.m4a)",
        platform: .podcast,
        width: 0,
        height: 0,
        targetVideoBitrateMbps: 0,
        audioBitrateKbps: 192,
        maxDurationSeconds: nil,
        fileExtension: "m4a",
        isAudioOnly: true,
        safeTopRatio: 0,
        safeBottomRatio: 0
    )

    static let allPresets: [PlatformMediaPreset] = [
        .youtube16x9_1080p,
        .youtubeShorts9x16,
        .instagramReels9x16,
        .tiktok9x16,
        .linkedIn4x5,
        .podcastAudioM4A
    ]

    nonisolated static func preset(withID id: String) -> PlatformMediaPreset? {
        allPresets.first(where: { $0.id == id })
    }
}

nonisolated struct FormatConversionOutput: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var presetID: String
    var platformName: String
    var outputFilename: String
    var width: Int
    var height: Int
    var durationSeconds: Double
    var fileSizeBytes: Int64
    var autoReframed: Bool
    var createdAt: Date

    nonisolated init(
        id: UUID = UUID(),
        presetID: String,
        platformName: String,
        outputFilename: String,
        width: Int,
        height: Int,
        durationSeconds: Double,
        fileSizeBytes: Int64,
        autoReframed: Bool,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.presetID = ScriptPackaging.sanitizeSingleLine(presetID, maxCharacters: 48, maxUTF8Bytes: 96)
        self.platformName = ScriptPackaging.sanitizeSingleLine(platformName, maxCharacters: 64, maxUTF8Bytes: 160)
        self.outputFilename = ScriptPackaging.sanitizeSingleLine(outputFilename, maxCharacters: 160, maxUTF8Bytes: 320)
        self.width = max(0, width)
        self.height = max(0, height)
        self.durationSeconds = durationSeconds.isFinite ? max(0, durationSeconds) : 0
        self.fileSizeBytes = max(0, fileSizeBytes)
        self.autoReframed = autoReframed
        self.createdAt = createdAt
    }
}

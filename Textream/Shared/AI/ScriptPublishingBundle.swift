//
//  ScriptPublishingBundle.swift
//  Dante for Creators
//
//  Canonical per-script AI Publishing & Approval sidecar model (`Library/Publishing/<scriptID>.json`).
//  Shared across Phases 3–6 (Thumbnails, Titles, Chapters, Descriptions, Captions, Format Outputs,
//  Copyright/Brand Audits, and Unified Approval Dashboard).
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI imports),
//  Swift 5.9 / Swift 5 / Swift 6 compatible.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - Publishing Platforms

nonisolated enum PublishPlatform: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case youtubeLongForm
    case youtubeShorts
    case instagramReels
    case tiktok
    case linkedIn
    case podcast

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .youtubeLongForm: return "YouTube"
        case .youtubeShorts:   return "YouTube Shorts"
        case .instagramReels:  return "Instagram Reels"
        case .tiktok:          return "TikTok"
        case .linkedIn:        return "LinkedIn"
        case .podcast:         return "Podcast"
        }
    }

    nonisolated var recommendedTitleMaxChars: Int {
        switch self {
        case .youtubeLongForm: return 70
        case .youtubeShorts:   return 60
        case .instagramReels:  return 80
        case .tiktok:          return 80
        case .linkedIn:        return 110
        case .podcast:         return 90
        }
    }

    nonisolated var hardTitleMaxChars: Int {
        switch self {
        case .youtubeLongForm: return 100
        case .youtubeShorts:   return 100
        case .instagramReels:  return 125
        case .tiktok:          return 150
        case .linkedIn:        return 150
        case .podcast:         return 150
        }
    }
}

// MARK: - Anti-Clickbait Platform Title Variants

nonisolated enum ClickbaitRiskLevel: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case low
    case medium
    case high

    nonisolated var displayLabel: String {
        switch self {
        case .low:    return "Grounded"
        case .medium: return "Borderline"
        case .high:   return "Clickbait Risk"
        }
    }
}

nonisolated struct PlatformTitleVariant: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var platform: PublishPlatform
    var title: String
    var supportingClaimExcerpt: String
    var clickbaitRisk: ClickbaitRiskLevel
    var promiseAlignmentNote: String
    var claimVerifiedInScript: Bool

    nonisolated init(
        id: UUID = UUID(),
        platform: PublishPlatform,
        title: String,
        supportingClaimExcerpt: String,
        clickbaitRisk: ClickbaitRiskLevel,
        promiseAlignmentNote: String,
        claimVerifiedInScript: Bool = false
    ) {
        self.id = id
        self.platform = platform
        self.title = ScriptPackaging.sanitizeWorkingTitle(title)
        self.supportingClaimExcerpt = ScriptPackaging.sanitizeSingleLine(
            supportingClaimExcerpt,
            maxCharacters: 260,
            maxUTF8Bytes: 768
        )
        self.clickbaitRisk = clickbaitRisk
        self.promiseAlignmentNote = ScriptPackaging.sanitizeSingleLine(
            promiseAlignmentNote,
            maxCharacters: 220,
            maxUTF8Bytes: 640
        )
        self.claimVerifiedInScript = claimVerifiedInScript
    }

    nonisolated var characterCount: Int { title.count }

    nonisolated var exceedsRecommendedLength: Bool {
        characterCount > platform.recommendedTitleMaxChars
    }
}

// MARK: - Thumbnail Candidates & 5-Pillar Evaluation

nonisolated enum ThumbnailCreationWorkflow: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case fromScriptThreePack
    case spatialBlocking
    case recreateLayout
    case faceSwapSweep
    case multiAspectOutpaint

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .fromScriptThreePack: return "From Script (3-Pack)"
        case .spatialBlocking:     return "Spatial Blocking"
        case .recreateLayout:      return "Recreate Layout"
        case .faceSwapSweep:       return "FaceSwap & Sweep"
        case .multiAspectOutpaint: return "Magic Outpaint"
        }
    }

    nonisolated var systemImage: String {
        switch self {
        case .fromScriptThreePack: return "sparkles.rectangle.stack"
        case .spatialBlocking:     return "square.on.square.dashed"
        case .recreateLayout:      return "arrow.triangle.2.circlepath.camera"
        case .faceSwapSweep:       return "person.crop.rectangle.stack"
        case .multiAspectOutpaint: return "aspectratio"
        }
    }
}

nonisolated struct ThumbnailFixSuggestion: Identifiable, Codable, Equatable, Hashable, Sendable {
    nonisolated enum ActionType: String, Codable, Equatable, Hashable, Sendable {
        case boostTextContrast
        case addTextStrokeAndShadow
        case nudgeClearOfDurationBadge
        case boostRimLightAndClarity
        case softenBackgroundBokeh
        case refineWithGeminiPrompt
    }

    let id: String
    let title: String
    let rationale: String
    let actionType: ActionType
    let suggestedEditPrompt: String?

    nonisolated init(
        id: String = UUID().uuidString,
        title: String,
        rationale: String,
        actionType: ActionType,
        suggestedEditPrompt: String? = nil
    ) {
        self.id = id
        self.title = ScriptPackaging.sanitizeSingleLine(title, maxCharacters: 90, maxUTF8Bytes: 256)
        self.rationale = ScriptPackaging.sanitizeSingleLine(rationale, maxCharacters: 220, maxUTF8Bytes: 640)
        self.actionType = actionType
        self.suggestedEditPrompt = suggestedEditPrompt.map {
            ScriptPackaging.sanitizeSingleLine($0, maxCharacters: 280, maxUTF8Bytes: 768)
        }
    }
}

nonisolated struct ThumbnailGazeHotspot: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: String
    let order: Int
    let label: String
    /// Normalized canvas coordinates in `0.0...1.0`.
    let normalizedX: Double
    let normalizedY: Double
    let weight: Double

    nonisolated init(
        id: String = UUID().uuidString,
        order: Int,
        label: String,
        normalizedX: Double,
        normalizedY: Double,
        weight: Double = 0.8
    ) {
        self.id = id
        self.order = max(1, min(6, order))
        self.label = ScriptPackaging.sanitizeSingleLine(label, maxCharacters: 48, maxUTF8Bytes: 128)
        self.normalizedX = max(0.0, min(1.0, normalizedX))
        self.normalizedY = max(0.0, min(1.0, normalizedY))
        self.weight = max(0.1, min(1.0, weight))
    }
}

nonisolated struct ThumbnailEvaluationReport: Codable, Equatable, Hashable, Sendable {
    var evaluatedAt: Date
    var legibilityScore: Int
    var visualHierarchyScore: Int
    var scrollStopEnergyScore: Int
    var brandConsistencyScore: Int
    var argumentAlignmentScore: Int
    var overallVerdict: String
    var mobile168pxNotes: String
    var safeZoneCollisionDetected: Bool
    var gazeHotspots: [ThumbnailGazeHotspot]
    var fixSuggestions: [ThumbnailFixSuggestion]

    nonisolated init(
        evaluatedAt: Date = Date(),
        legibilityScore: Int,
        visualHierarchyScore: Int,
        scrollStopEnergyScore: Int,
        brandConsistencyScore: Int,
        argumentAlignmentScore: Int,
        overallVerdict: String,
        mobile168pxNotes: String,
        safeZoneCollisionDetected: Bool = false,
        gazeHotspots: [ThumbnailGazeHotspot] = [],
        fixSuggestions: [ThumbnailFixSuggestion] = []
    ) {
        self.evaluatedAt = evaluatedAt
        self.legibilityScore = max(0, min(100, legibilityScore))
        self.visualHierarchyScore = max(0, min(100, visualHierarchyScore))
        self.scrollStopEnergyScore = max(0, min(100, scrollStopEnergyScore))
        self.brandConsistencyScore = max(0, min(100, brandConsistencyScore))
        self.argumentAlignmentScore = max(0, min(100, argumentAlignmentScore))
        self.overallVerdict = ScriptPackaging.sanitizeSingleLine(overallVerdict, maxCharacters: 260, maxUTF8Bytes: 768)
        self.mobile168pxNotes = ScriptPackaging.sanitizeSingleLine(mobile168pxNotes, maxCharacters: 220, maxUTF8Bytes: 640)
        self.safeZoneCollisionDetected = safeZoneCollisionDetected
        self.gazeHotspots = Array(gazeHotspots.prefix(6))
        self.fixSuggestions = Array(fixSuggestions.prefix(6))
    }

    nonisolated var compositeScore: Int {
        let weighted = Double(legibilityScore) * 0.25
            + Double(visualHierarchyScore) * 0.22
            + Double(scrollStopEnergyScore) * 0.18
            + Double(brandConsistencyScore) * 0.13
            + Double(argumentAlignmentScore) * 0.22
        return max(0, min(100, Int(weighted.rounded())))
    }

    nonisolated var gradeLabel: String {
        switch compositeScore {
        case 85...100: return "Strong"
        case 70..<85:  return "Good"
        case 55..<70:  return "Needs Polish"
        default:       return "Weak"
        }
    }
}

nonisolated struct ThumbnailCandidate: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var label: String
    var conceptAngle: String
    var promptUsed: String
    var modelID: String
    var aspectRatio: String
    /// Content-addressed SHA-256 asset ID stored in `ScriptThumbnailStore`.
    var assetID: String
    var createdAt: Date
    var evaluation: ThumbnailEvaluationReport?
    var parentCandidateID: UUID?

    nonisolated init(
        id: UUID = UUID(),
        label: String,
        conceptAngle: String,
        promptUsed: String,
        modelID: String,
        aspectRatio: String = "16:9",
        assetID: String,
        createdAt: Date = Date(),
        evaluation: ThumbnailEvaluationReport? = nil,
        parentCandidateID: UUID? = nil
    ) {
        self.id = id
        self.label = ScriptPackaging.sanitizeSingleLine(label, maxCharacters: 64, maxUTF8Bytes: 192)
        self.conceptAngle = ScriptPackaging.sanitizeSingleLine(conceptAngle, maxCharacters: 96, maxUTF8Bytes: 256)
        self.promptUsed = ScriptPackaging.sanitizeSingleLine(promptUsed, maxCharacters: 1_200, maxUTF8Bytes: 3_072)
        self.modelID = ScriptPackaging.sanitizeSingleLine(modelID, maxCharacters: 64, maxUTF8Bytes: 128)
        self.aspectRatio = ScriptPackaging.sanitizeSingleLine(aspectRatio, maxCharacters: 16, maxUTF8Bytes: 32)
        self.assetID = assetID
        self.createdAt = createdAt
        self.evaluation = evaluation
        self.parentCandidateID = parentCandidateID
    }
}

// MARK: - Phase 4: Post-Shoot Publish Pack Models (Chapters, Descriptions, Captions & Social)

nonisolated struct YouTubeChapter: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var startSeconds: Double
    var title: String
    var summary: String
    var sourceWordIndex: Int?
    var groundedInWordTimings: Bool

    nonisolated init(
        id: UUID = UUID(),
        startSeconds: Double,
        title: String,
        summary: String = "",
        sourceWordIndex: Int? = nil,
        groundedInWordTimings: Bool = false
    ) {
        self.id = id
        self.startSeconds = startSeconds.isFinite ? max(0, startSeconds) : 0
        self.title = ScriptPackaging.sanitizeSingleLine(title, maxCharacters: 100, maxUTF8Bytes: 256)
        self.summary = ScriptPackaging.sanitizeSingleLine(summary, maxCharacters: 220, maxUTF8Bytes: 640)
        self.sourceWordIndex = sourceWordIndex.map { max(0, $0) }
        self.groundedInWordTimings = groundedInWordTimings
    }

    nonisolated func formattedTimestamp(forceHours: Bool = false) -> String {
        let total = max(0, Int(startSeconds.rounded(.down)))
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if forceHours || hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%02d:%02d", minutes, seconds)
    }
}

nonisolated struct YouTubeChapterPack: Codable, Equatable, Hashable, Sendable {
    var chapters: [YouTubeChapter]
    var groundedInWordTimings: Bool
    var meetsYouTubeRules: Bool
    var validationNotes: [String]
    var formattedCopyBlock: String
    var generatedAt: Date

    nonisolated init(
        chapters: [YouTubeChapter],
        groundedInWordTimings: Bool,
        meetsYouTubeRules: Bool,
        validationNotes: [String] = [],
        formattedCopyBlock: String,
        generatedAt: Date = Date()
    ) {
        self.chapters = Array(chapters.prefix(40))
        self.groundedInWordTimings = groundedInWordTimings
        self.meetsYouTubeRules = meetsYouTubeRules
        self.validationNotes = Array(validationNotes.prefix(12))
        self.formattedCopyBlock = formattedCopyBlock
        self.generatedAt = generatedAt
    }
}

nonisolated struct SourceReferenceLink: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var label: String
    var urlString: String
    /// `true` ONLY when deterministically matched against creator-supplied URLs or script text.
    var verifiedLocal: Bool
    var rationale: String

    nonisolated init(
        id: UUID = UUID(),
        label: String,
        urlString: String,
        verifiedLocal: Bool,
        rationale: String = ""
    ) {
        self.id = id
        self.label = ScriptPackaging.sanitizeSingleLine(label, maxCharacters: 120, maxUTF8Bytes: 256)
        self.urlString = ScriptPackaging.sanitizeSingleLine(urlString, maxCharacters: 512, maxUTF8Bytes: 1_024)
        self.verifiedLocal = verifiedLocal
        self.rationale = ScriptPackaging.sanitizeSingleLine(rationale, maxCharacters: 220, maxUTF8Bytes: 640)
    }
}

nonisolated struct ScriptDescriptionPack: Codable, Equatable, Hashable, Sendable {
    var shortSummary: String
    var fullDescription: String
    var keyTakeaways: [String]
    var hashtags: [String]
    var pinnedComment: String
    var sourceReferences: [SourceReferenceLink]
    var generatedAt: Date

    nonisolated init(
        shortSummary: String,
        fullDescription: String,
        keyTakeaways: [String] = [],
        hashtags: [String] = [],
        pinnedComment: String = "",
        sourceReferences: [SourceReferenceLink] = [],
        generatedAt: Date = Date()
    ) {
        self.shortSummary = ScriptPackaging.sanitizeSingleLine(shortSummary, maxCharacters: 320, maxUTF8Bytes: 1_024)
        self.fullDescription = String(fullDescription.trimmingCharacters(in: .whitespacesAndNewlines).prefix(5_000))
        self.keyTakeaways = keyTakeaways.prefix(8).map {
            ScriptPackaging.sanitizeSingleLine($0, maxCharacters: 180, maxUTF8Bytes: 512)
        }.filter { !$0.isEmpty }
        self.hashtags = hashtags.prefix(15).map {
            ScriptPackaging.sanitizeSingleLine($0, maxCharacters: 48, maxUTF8Bytes: 128)
        }.filter { !$0.isEmpty }
        self.pinnedComment = ScriptPackaging.sanitizeSingleLine(pinnedComment, maxCharacters: 400, maxUTF8Bytes: 1_024)
        self.sourceReferences = Array(sourceReferences.prefix(16))
        self.generatedAt = generatedAt
    }
}

nonisolated struct LocalizedCaptionPack: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var localeIdentifier: String
    var displayLanguage: String
    var cueCount: Int
    var srtContent: String
    var vttContent: String
    /// `true` when every cue preserved exact deterministic `CaptionExporter` start/end timecodes.
    var timecodeLocked: Bool
    var generatedAt: Date

    nonisolated init(
        id: UUID = UUID(),
        localeIdentifier: String,
        displayLanguage: String,
        cueCount: Int,
        srtContent: String,
        vttContent: String,
        timecodeLocked: Bool = true,
        generatedAt: Date = Date()
    ) {
        self.id = id
        self.localeIdentifier = PronunciationEntryLimits.sanitizeLocale(localeIdentifier)
        self.displayLanguage = ScriptPackaging.sanitizeSingleLine(displayLanguage, maxCharacters: 64, maxUTF8Bytes: 160)
        self.cueCount = max(0, cueCount)
        self.srtContent = srtContent
        self.vttContent = vttContent
        self.timecodeLocked = timecodeLocked
        self.generatedAt = generatedAt
    }
}

nonisolated struct SocialPostCaption: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var platform: PublishPlatform
    var caption: String
    var hashtags: [String]
    var callToAction: String

    nonisolated init(
        id: UUID = UUID(),
        platform: PublishPlatform,
        caption: String,
        hashtags: [String] = [],
        callToAction: String = ""
    ) {
        self.id = id
        self.platform = platform
        self.caption = String(caption.trimmingCharacters(in: .whitespacesAndNewlines).prefix(2_200))
        self.hashtags = hashtags.prefix(12).map {
            ScriptPackaging.sanitizeSingleLine($0, maxCharacters: 48, maxUTF8Bytes: 128)
        }.filter { !$0.isEmpty }
        self.callToAction = ScriptPackaging.sanitizeSingleLine(callToAction, maxCharacters: 180, maxUTF8Bytes: 512)
    }
}

// MARK: - Approval & Sidecar Root Model (Forward-Compatible Through Phase 6)

nonisolated enum PublishingAssetApprovalStatus: String, CaseIterable, Codable, Equatable, Hashable, Sendable {
    case draft
    case needsReview
    case approved

    nonisolated var displayLabel: String {
        switch self {
        case .draft:       return "Draft"
        case .needsReview: return "Needs Review"
        case .approved:    return "Approved"
        }
    }
}

nonisolated struct PublishingApprovalState: Codable, Equatable, Hashable, Sendable {
    var thumbnailStatus: PublishingAssetApprovalStatus = .draft
    var titleStatus: PublishingAssetApprovalStatus = .draft
    var chaptersStatus: PublishingAssetApprovalStatus = .draft
    var descriptionStatus: PublishingAssetApprovalStatus = .draft
    var captionsStatus: PublishingAssetApprovalStatus = .draft
    var formatsStatus: PublishingAssetApprovalStatus = .draft
    var copyrightStatus: PublishingAssetApprovalStatus = .draft
    var brandStatus: PublishingAssetApprovalStatus = .draft
    var reviewerNotes: String = ""
    var lockedSnapshotHash: String? = nil
    var lockedAt: Date? = nil

    nonisolated var approvedCount: Int {
        [
            thumbnailStatus, titleStatus, chaptersStatus, descriptionStatus,
            captionsStatus, formatsStatus, copyrightStatus, brandStatus
        ].filter { $0 == .approved }.count
    }

    nonisolated var totalGates: Int { 8 }
}

nonisolated struct ScriptPublishingBundle: Identifiable, Codable, Equatable, Sendable {
    static let currentSchemaVersion = 3
    static let maxThumbnailCandidates = 24
    static let maxPlatformTitles = 24
    static let maxCaptionPacks = 12
    static let maxSocialCaptions = 12
    static let maxFormatOutputs = 24
    static let maxAssetLicenseEntries = 64

    var schemaVersion: Int = ScriptPublishingBundle.currentSchemaVersion
    var scriptID: UUID
    var sourceTakeID: UUID? = nil
    var brandKitID: UUID? = nil
    var updatedAt: Date = Date()

    var referenceAssetIDs: [String] = []
    var thumbnailCandidates: [ThumbnailCandidate] = []
    var selectedThumbnailCandidateID: UUID? = nil
    var platformTitles: [PlatformTitleVariant] = []
    var chapterPack: YouTubeChapterPack? = nil
    var descriptionPack: ScriptDescriptionPack? = nil
    var captionPacks: [LocalizedCaptionPack] = []
    var socialCaptions: [SocialPostCaption] = []
    var formatOutputs: [FormatConversionOutput] = []
    var assetLicenseLedger: [MediaAssetLicenseEntry] = []
    var copyrightAudit: CopyrightAuditReport? = nil
    var brandAudit: BrandConsistencyReport? = nil
    var approvalState: PublishingApprovalState = PublishingApprovalState()

    nonisolated var id: UUID { scriptID }

    private nonisolated enum CodingKeys: String, CodingKey {
        case schemaVersion, scriptID, sourceTakeID, brandKitID, updatedAt
        case referenceAssetIDs, thumbnailCandidates, selectedThumbnailCandidateID, platformTitles
        case chapterPack, descriptionPack, captionPacks, socialCaptions
        case formatOutputs, assetLicenseLedger, copyrightAudit, brandAudit, approvalState
    }

    nonisolated init(
        scriptID: UUID,
        sourceTakeID: UUID? = nil,
        brandKitID: UUID? = nil,
        updatedAt: Date = Date(),
        referenceAssetIDs: [String] = [],
        thumbnailCandidates: [ThumbnailCandidate] = [],
        selectedThumbnailCandidateID: UUID? = nil,
        platformTitles: [PlatformTitleVariant] = [],
        chapterPack: YouTubeChapterPack? = nil,
        descriptionPack: ScriptDescriptionPack? = nil,
        captionPacks: [LocalizedCaptionPack] = [],
        socialCaptions: [SocialPostCaption] = [],
        formatOutputs: [FormatConversionOutput] = [],
        assetLicenseLedger: [MediaAssetLicenseEntry] = [],
        copyrightAudit: CopyrightAuditReport? = nil,
        brandAudit: BrandConsistencyReport? = nil,
        approvalState: PublishingApprovalState = PublishingApprovalState()
    ) {
        self.scriptID = scriptID
        self.sourceTakeID = sourceTakeID
        self.brandKitID = brandKitID
        self.updatedAt = updatedAt
        self.referenceAssetIDs = Array(referenceAssetIDs.prefix(GeminiModelCatalog.maxReferenceImages))
        self.thumbnailCandidates = Array(thumbnailCandidates.prefix(Self.maxThumbnailCandidates))
        self.selectedThumbnailCandidateID = selectedThumbnailCandidateID
        self.platformTitles = Array(platformTitles.prefix(Self.maxPlatformTitles))
        self.chapterPack = chapterPack
        self.descriptionPack = descriptionPack
        self.captionPacks = Array(captionPacks.prefix(Self.maxCaptionPacks))
        self.socialCaptions = Array(socialCaptions.prefix(Self.maxSocialCaptions))
        self.formatOutputs = Array(formatOutputs.prefix(Self.maxFormatOutputs))
        self.assetLicenseLedger = Array(assetLicenseLedger.prefix(Self.maxAssetLicenseEntries))
        self.copyrightAudit = copyrightAudit
        self.brandAudit = brandAudit
        self.approvalState = approvalState
    }

    nonisolated init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.schemaVersion = try c.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        self.scriptID = try c.decode(UUID.self, forKey: .scriptID)
        self.sourceTakeID = try c.decodeIfPresent(UUID.self, forKey: .sourceTakeID)
        self.brandKitID = try c.decodeIfPresent(UUID.self, forKey: .brandKitID)
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.referenceAssetIDs = Array((try c.decodeIfPresent([String].self, forKey: .referenceAssetIDs) ?? []).prefix(GeminiModelCatalog.maxReferenceImages))
        self.thumbnailCandidates = Array((try c.decodeIfPresent([ThumbnailCandidate].self, forKey: .thumbnailCandidates) ?? []).prefix(Self.maxThumbnailCandidates))
        self.selectedThumbnailCandidateID = try c.decodeIfPresent(UUID.self, forKey: .selectedThumbnailCandidateID)
        self.platformTitles = Array((try c.decodeIfPresent([PlatformTitleVariant].self, forKey: .platformTitles) ?? []).prefix(Self.maxPlatformTitles))
        self.chapterPack = try c.decodeIfPresent(YouTubeChapterPack.self, forKey: .chapterPack)
        self.descriptionPack = try c.decodeIfPresent(ScriptDescriptionPack.self, forKey: .descriptionPack)
        self.captionPacks = Array((try c.decodeIfPresent([LocalizedCaptionPack].self, forKey: .captionPacks) ?? []).prefix(Self.maxCaptionPacks))
        self.socialCaptions = Array((try c.decodeIfPresent([SocialPostCaption].self, forKey: .socialCaptions) ?? []).prefix(Self.maxSocialCaptions))
        self.formatOutputs = Array((try c.decodeIfPresent([FormatConversionOutput].self, forKey: .formatOutputs) ?? []).prefix(Self.maxFormatOutputs))
        self.assetLicenseLedger = Array((try c.decodeIfPresent([MediaAssetLicenseEntry].self, forKey: .assetLicenseLedger) ?? []).prefix(Self.maxAssetLicenseEntries))
        self.copyrightAudit = try c.decodeIfPresent(CopyrightAuditReport.self, forKey: .copyrightAudit)
        self.brandAudit = try c.decodeIfPresent(BrandConsistencyReport.self, forKey: .brandAudit)
        self.approvalState = try c.decodeIfPresent(PublishingApprovalState.self, forKey: .approvalState) ?? PublishingApprovalState()
    }

    nonisolated var selectedCandidate: ThumbnailCandidate? {
        if let id = selectedThumbnailCandidateID,
           let match = thumbnailCandidates.first(where: { $0.id == id }) {
            return match
        }
        return thumbnailCandidates.first
    }

    /// Computes a deterministic SHA-256 fingerprint of the current publishing selections for Revision Lock.
    nonisolated func computeRevisionHash(scriptText: String, winningTitle: String) -> String {
        let titlesPart = platformTitles.map { "\($0.platform.rawValue):\($0.title)" }.joined(separator: "|")
        let descriptionPart: String = descriptionPack.map { pack in
            let takeaways = pack.keyTakeaways.joined(separator: ",")
            let hashtags = pack.hashtags.joined(separator: ",")
            let refs = pack.sourceReferences.map {
                "\($0.label)|\($0.urlString)|\($0.verifiedLocal)|\($0.rationale)"
            }.joined(separator: ";")
            return [
                pack.shortSummary,
                pack.fullDescription,
                takeaways,
                hashtags,
                pack.pinnedComment,
                refs
            ].joined(separator: "\u{1E}")
        } ?? ""
        let captionsPart = captionPacks.map {
            "\($0.localeIdentifier):\($0.cueCount):\($0.timecodeLocked):\($0.srtContent):\($0.vttContent)"
        }.joined(separator: "|")
        let socialPart = socialCaptions.map {
            "\($0.platform.rawValue):\($0.caption):\($0.hashtags.joined(separator: ",")):\($0.callToAction)"
        }.joined(separator: "|")
        let formatsPart = formatOutputs.map { "\($0.presetID):\($0.outputFilename):\($0.fileSizeBytes)" }.joined(separator: "|")
        let licenseLedgerPart = assetLicenseLedger.map {
            "\($0.assetName):\($0.kind.rawValue):\($0.licenseStatus.rawValue):\($0.sourceProvider):\($0.licenseReference):\($0.attributionText)"
        }.joined(separator: "|")
        let brandPart = brandAudit.map { "\($0.brandKitName):\($0.scores.overallScore):\($0.deterministicChecksPassed)" } ?? ""
        let parts: [String] = [
            scriptID.uuidString,
            scriptText,
            winningTitle,
            selectedCandidate?.assetID ?? "",
            titlesPart,
            chapterPack?.formattedCopyBlock ?? "",
            descriptionPart,
            captionsPart,
            socialPart,
            formatsPart,
            licenseLedgerPart,
            copyrightAudit?.overallSeverity.rawValue ?? "",
            brandPart
        ]
        let joined = parts.joined(separator: "\u{1F}")
        let data = Data(joined.utf8)
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
        #else
        var hash: UInt64 = 14695981039346656037
        for byte in data {
            hash ^= UInt64(byte)
            hash &*= 1099511628211
        }
        return String(format: "%016llx", hash)
        #endif
    }
}

// MARK: - Hardened Sidecar Persistence Actor (`Library/Publishing/<scriptID>.json`)

actor PublishingBundleStore {
    static let maxBundleReadBytes = 8 * 1024 * 1024 // 8 MiB

    nonisolated let directoryURL: URL
    private var cache: [UUID: ScriptPublishingBundle] = [:]

    nonisolated static func defaultDirectoryURL(alongsideLibraryFileURL libraryFileURL: URL? = nil) -> URL {
        if let libraryFileURL {
            return libraryFileURL
                .deletingLastPathComponent()
                .appendingPathComponent("Publishing", isDirectory: true)
        }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        return base
            .appendingPathComponent("Dante for Creators", isDirectory: true)
            .appendingPathComponent("Library", isDirectory: true)
            .appendingPathComponent("Publishing", isDirectory: true)
    }

    nonisolated static func directoryURL(alongsideThumbnailStore packagingThumbnailStore: ScriptThumbnailStore) -> URL {
        packagingThumbnailStore.directoryURL
            .deletingLastPathComponent()
            .appendingPathComponent("Publishing", isDirectory: true)
    }

    init(directoryURL: URL? = nil) {
        self.directoryURL = directoryURL ?? Self.defaultDirectoryURL()
    }

    nonisolated func fileURL(for scriptID: UUID) -> URL {
        directoryURL.appendingPathComponent("\(scriptID.uuidString.lowercased()).json", isDirectory: false)
    }

    func load(scriptID: UUID, forceDiskRead: Bool = false) -> ScriptPublishingBundle {
        if !forceDiskRead, let cached = cache[scriptID] {
            return cached
        }
        let url = fileURL(for: scriptID)
        guard let data = try? HardenedAIPersistenceIO.readRegularFileNoFollow(at: url, maxBytes: Self.maxBundleReadBytes) else {
            let empty = ScriptPublishingBundle(scriptID: scriptID)
            cache[scriptID] = empty
            return empty
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode(ScriptPublishingBundle.self, from: data),
              decoded.scriptID == scriptID else {
            backUpCorruptBundleFileIfPresent(at: url, scriptID: scriptID)
            return ScriptPublishingBundle(scriptID: scriptID)
        }
        cache[scriptID] = decoded
        return decoded
    }

    /// Moves an unreadable/mismatched regular JSON bundle aside into a timestamped `.corrupt-`
    /// backup file so subsequent saves never silently destroy recoverable user data.
    private func backUpCorruptBundleFileIfPresent(at url: URL, scriptID: UUID) {
        let stamp = Int(Date().timeIntervalSince1970)
        let suffix = UUID().uuidString.prefix(8).lowercased()
        let backupURL = directoryURL.appendingPathComponent(
            "\(scriptID.uuidString.lowercased()).corrupt-\(stamp)-\(suffix).json",
            isDirectory: false
        )
        #if canImport(Darwin)
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return
        }
        _ = rename(url.path, backupURL.path)
        #else
        try? FileManager.default.moveItem(at: url, to: backupURL)
        #endif
    }

    func save(_ bundle: ScriptPublishingBundle) throws {
        var updated = bundle
        updated.schemaVersion = ScriptPublishingBundle.currentSchemaVersion
        updated.updatedAt = Date()
        updated.referenceAssetIDs = Array(updated.referenceAssetIDs.prefix(GeminiModelCatalog.maxReferenceImages))
        updated.thumbnailCandidates = Array(updated.thumbnailCandidates.prefix(ScriptPublishingBundle.maxThumbnailCandidates))
        updated.platformTitles = Array(updated.platformTitles.prefix(ScriptPublishingBundle.maxPlatformTitles))
        updated.captionPacks = Array(updated.captionPacks.prefix(ScriptPublishingBundle.maxCaptionPacks))
        updated.socialCaptions = Array(updated.socialCaptions.prefix(ScriptPublishingBundle.maxSocialCaptions))
        updated.formatOutputs = Array(updated.formatOutputs.prefix(ScriptPublishingBundle.maxFormatOutputs))
        updated.assetLicenseLedger = Array(updated.assetLicenseLedger.prefix(ScriptPublishingBundle.maxAssetLicenseEntries))

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        let data = try encoder.encode(updated)
        guard data.count <= Self.maxBundleReadBytes else {
            throw GeminiAPIError.invalidConfiguration("Publishing bundle exceeded 8 MB storage limit.")
        }

        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        try HardenedAIPersistenceIO.writeAtomicOwnerOnly(data: data, to: fileURL(for: updated.scriptID))
        cache[updated.scriptID] = updated
    }

    /// Atomically reloads the latest on-disk bundle, mutates it, and persists inside actor isolation
    /// with zero suspension points, preventing stale per-view caches from clobbering sibling sheet writes.
    @discardableResult
    func update(
        scriptID: UUID,
        _ mutate: @Sendable (inout ScriptPublishingBundle) -> Void
    ) throws -> ScriptPublishingBundle {
        var bundle = load(scriptID: scriptID, forceDiskRead: true)
        mutate(&bundle)
        try save(bundle)
        return cache[scriptID] ?? bundle
    }

    func delete(scriptID: UUID) {
        cache.removeValue(forKey: scriptID)
        try? FileManager.default.removeItem(at: fileURL(for: scriptID))
    }
}

// MARK: - Shared Hardened POSIX File I/O (`O_NOFOLLOW` + `fstat(S_IFREG)` + `0o600` atomic rename)

nonisolated enum HardenedAIPersistenceIO {
    nonisolated static func readRegularFileNoFollow(at url: URL, maxBytes: Int) throws -> Data {
        #if canImport(Darwin)
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw POSIXError(.ENOENT) }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw POSIXError(.EINVAL)
        }
        guard st.st_size >= 0, st.st_size <= Int64(maxBytes) else {
            throw POSIXError(.EFBIG)
        }
        let expected = Int(st.st_size)
        if expected == 0 { return Data() }
        var data = Data()
        data.reserveCapacity(expected)
        var buffer = [UInt8](repeating: 0, count: 65_536)
        while true {
            let n = read(fd, &buffer, buffer.count)
            if n > 0 {
                guard data.count + n <= maxBytes else { throw POSIXError(.EFBIG) }
                data.append(buffer, count: n)
            } else if n == 0 {
                break
            } else if errno == EINTR {
                continue
            } else {
                throw POSIXError(.EIO)
            }
        }
        return data
        #else
        let data = try Data(contentsOf: url)
        guard data.count <= maxBytes else { throw CocoaError(.fileReadTooLarge) }
        return data
        #endif
    }

    nonisolated static func writeAtomicOwnerOnly(data: Data, to destinationURL: URL) throws {
        let dir = destinationURL.deletingLastPathComponent()
        let tempURL = dir.appendingPathComponent(".tmp-\(UUID().uuidString).json")
        #if canImport(Darwin)
        var dstStat = stat()
        if lstat(destinationURL.path, &dstStat) == 0, (dstStat.st_mode & S_IFMT) == S_IFLNK {
            throw POSIXError(.ELOOP)
        }
        let fd = open(tempURL.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var closed = false
        defer {
            if !closed { close(fd) }
        }
        let writeOK = data.withUnsafeBytes { rawBuf -> Bool in
            guard let base = rawBuf.baseAddress else { return true }
            var remaining = rawBuf.count
            var offset = 0
            while remaining > 0 {
                let written = write(fd, base.advanced(by: offset), remaining)
                if written > 0 {
                    offset += written
                    remaining -= written
                } else if errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
        guard writeOK, fchmod(fd, S_IRUSR | S_IWUSR) == 0 else {
            close(fd)
            closed = true
            try? FileManager.default.removeItem(at: tempURL)
            throw POSIXError(.EIO)
        }
        close(fd)
        closed = true
        guard rename(tempURL.path, destinationURL.path) == 0 else {
            try? FileManager.default.removeItem(at: tempURL)
            throw POSIXError(.EIO)
        }
        #else
        try data.write(to: tempURL, options: .atomic)
        try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        #endif
    }
}

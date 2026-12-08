//
//  PublishPackAIServiceTests.swift
//  TextreamTests (macOS)
//
//  Unit tests for Phase 4 Post-Shoot Publish Pack:
//  - Word-timing grounded YouTube chapters + deterministic 00:00 / >=10s / >=3 validator
//  - Description & Source Reference Generator with deterministic URL safety & verifiedLocal provenance
//  - Deterministic Timecode-Locked Caption Polish & Multi-Language Pack (.srt / .vtt)
//  - Platform-Specific Social Captions & backward-compatible ScriptPublishingBundle v1 -> v2 decoding
//

import Foundation
import XCTest
@testable import Textream

final class PublishPackAIServiceTests: XCTestCase {
    private nonisolated struct StubTransport: GeminiTransport {
        let handler: @Sendable (GeminiGenerateRequest) async throws -> GeminiGenerateResponse

        nonisolated func generateContent(_ request: GeminiGenerateRequest, snapshot: GeminiSettingsSnapshot) async throws -> GeminiGenerateResponse {
            try await handler(request)
        }

        nonisolated func generateImages(_ request: GeminiImageGenerateRequest, snapshot: GeminiSettingsSnapshot) async throws -> GeminiImageGenerateResponse {
            throw GeminiAPIError.invalidResponse("Unexpected image call in PublishPackAIServiceTests")
        }

        nonisolated func uploadFile(data: Data, mimeType: String, displayName: String, snapshot: GeminiSettingsSnapshot) async throws -> GeminiUploadedFile {
            throw GeminiAPIError.invalidResponse("Unexpected upload call")
        }

        nonisolated func deleteFile(name: String, snapshot: GeminiSettingsSnapshot) async throws {}
    }

    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(
            isEnabled: true,
            connectionMode: .byok,
            modelTier: .balanced,
            allowVisualAudits: true,
            hostedBaseURLString: GeminiConfiguration.defaultHostedBaseURLString,
            hostedAuthTokenPresent: false,
            byokKeyPresent: true
        )
    }

    private nonisolated static func geminiTextResponse(_ jsonText: String) -> GeminiGenerateResponse {
        GeminiGenerateResponse(
            text: jsonText,
            finishReason: "STOP",
            modelID: GeminiModelCatalog.balancedTextModel,
            usage: nil
        )
    }

    private func makeService(
        handler: @escaping @Sendable (GeminiGenerateRequest) async throws -> GeminiGenerateResponse
    ) -> PublishPackAIService {
        let client = GeminiAPIClient(
            byokTransport: StubTransport(handler: handler),
            hostedTransport: StubTransport(handler: handler)
        )
        return PublishPackAIService(client: client)
    }

    private func makeSampleTakeRecord() -> TakeTranscriptRecord {
        let words: [WordTimingSample] = [
            WordTimingSample(wordIndex: 0, text: "Welcome", startSeconds: 0.2, endSeconds: 0.6, passIndex: 0),
            WordTimingSample(wordIndex: 1, text: "to", startSeconds: 0.6, endSeconds: 0.8, passIndex: 0),
            WordTimingSample(wordIndex: 2, text: "Dante", startSeconds: 0.8, endSeconds: 1.2, passIndex: 0),
            WordTimingSample(wordIndex: 3, text: "studio.", startSeconds: 1.2, endSeconds: 1.7, passIndex: 0),
            WordTimingSample(wordIndex: 4, text: "First", startSeconds: 14.0, endSeconds: 14.5, passIndex: 0),
            WordTimingSample(wordIndex: 5, text: "set", startSeconds: 14.5, endSeconds: 14.8, passIndex: 0),
            WordTimingSample(wordIndex: 6, text: "key", startSeconds: 14.8, endSeconds: 15.2, passIndex: 0),
            WordTimingSample(wordIndex: 7, text: "lighting.", startSeconds: 15.2, endSeconds: 16.0, passIndex: 0),
            WordTimingSample(wordIndex: 8, text: "Next", startSeconds: 20.0, endSeconds: 20.4, passIndex: 0),
            WordTimingSample(wordIndex: 9, text: "check", startSeconds: 20.4, endSeconds: 20.8, passIndex: 0),
            WordTimingSample(wordIndex: 10, text: "audio.", startSeconds: 20.8, endSeconds: 21.4, passIndex: 0),
            WordTimingSample(wordIndex: 11, text: "Finally", startSeconds: 42.0, endSeconds: 42.6, passIndex: 0),
            WordTimingSample(wordIndex: 12, text: "export", startSeconds: 42.6, endSeconds: 43.2, passIndex: 0),
            WordTimingSample(wordIndex: 13, text: "captions.", startSeconds: 43.2, endSeconds: 44.0, passIndex: 0)
        ]
        return TakeTranscriptRecord(
            id: UUID(),
            scriptID: UUID(),
            scriptTitle: "Studio Lighting Guide",
            createdAt: Date(),
            durationSeconds: 45.0,
            targetWPM: 145,
            wordTimings: words,
            markers: [TakeMarker(kind: .chapter, timestampSeconds: 14.0, label: "Lighting", wordIndex: 4)],
            obsAnchored: false,
            obsOutputFilename: nil,
            localeIdentifier: "en-US"
        )
    }

    // MARK: - 1. Word-Timing Grounded Chapters

    func testChaptersDisabledThrowsWithoutNetworkCall() async throws {
        let service = makeService { _ in
            XCTFail("Network must not be called when AI is disabled")
            return Self.geminiTextResponse("{}")
        }
        do {
            _ = try await service.generateYouTubeChapters(scriptText: "Hello world", snapshot: .disabledDefault)
            XCTFail("Expected GeminiAPIError.disabled")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .disabled)
        }
    }

    func testWordTimedChaptersGroundToWordSecondsAnchorZeroAndCollapseShortSpacing() async throws {
        let json = """
        {
          "chapters": [
            {"startWordIndex": 0, "title": "00:00 - Opening Hook", "summary": "Intro"},
            {"startWordIndex": 4, "title": "Key Lighting Setup", "summary": "45 degree softbox"},
            {"startWordIndex": 8, "title": "Too Close Audio Note", "summary": "Only 6s after previous"},
            {"startWordIndex": 11, "title": "Exporting Broadcast Captions", "summary": "SRT and VTT"}
          ]
        }
        """
        let service = makeService { _ in Self.geminiTextResponse(json) }
        let take = makeSampleTakeRecord()

        let pack = try await service.generateYouTubeChapters(
            scriptText: "Welcome to Dante studio.",
            takeRecord: take,
            snapshot: enabledSnapshot
        )

        XCTAssertTrue(pack.groundedInWordTimings)
        XCTAssertTrue(pack.meetsYouTubeRules)
        // Word 8 (20.0s) is only 6s after word 4 (14.0s), so deterministic validator collapses it!
        XCTAssertEqual(pack.chapters.count, 3)
        XCTAssertEqual(pack.chapters[0].startSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(pack.chapters[0].title, "Opening Hook") // stripped leading "00:00 - "
        XCTAssertEqual(pack.chapters[1].startSeconds, 14.0, accuracy: 0.001)
        XCTAssertEqual(pack.chapters[2].startSeconds, 42.0, accuracy: 0.001)
        XCTAssertTrue(pack.formattedCopyBlock.contains("00:00 Opening Hook"))
        XCTAssertTrue(pack.formattedCopyBlock.contains("00:14 Key Lighting Setup"))
        XCTAssertTrue(pack.formattedCopyBlock.contains("00:42 Exporting Broadcast Captions"))
    }

    func testChaptersBelowMinimumCountFlagsMeetsYouTubeRulesFalse() {
        let raw = [
            YouTubeChapter(startSeconds: 5.0, title: "Intro"),
            YouTubeChapter(startSeconds: 30.0, title: "Main")
        ]
        let pack = PublishPackAIService.validateAndNormalizeChapters(raw, groundedInWordTimings: false)
        XCTAssertFalse(pack.meetsYouTubeRules)
        XCTAssertEqual(pack.chapters.first?.startSeconds, 0.0)
        XCTAssertTrue(pack.validationNotes.contains(where: { $0.contains("at least 3 chapters") }))
    }

    // MARK: - 2. Description & Deterministic URL Provenance Verification

    func testDescriptionVerifiesLocalURLsRejectsDangerousSchemesAndFlagsUnverifiedAIURLs() async throws {
        let json = """
        {
          "shortSummary": "Learn how to position one softbox for crisp studio video.",
          "fullDescription": "In this guide we dial in one softbox at 45 degrees and clean broadcast audio.",
          "keyTakeaways": ["45 degree key light", "Clean room tone"],
          "hashtags": ["DanteStudio", "#VideoLighting", "bad tag!@#"],
          "pinnedComment": "What key light do you use in your studio?",
          "sourceReferences": [
            {"label": "Creator Gear List", "url": "https://creators.usedante.app/gear/", "rationale": "Provided by creator"},
            {"label": "External Docs", "url": "https://developer.apple.com/avfoundation", "rationale": "Suggested by AI"},
            {"label": "XSS Attempt", "url": "javascript:alert(1)", "rationale": "Malicious"},
            {"label": "Local File Attempt", "url": "file:///etc/passwd", "rationale": "Unsafe scheme"}
          ]
        }
        """
        let service = makeService { _ in Self.geminiTextResponse(json) }

        let pack = try await service.generateDescriptionPack(
            scriptText: "Today we set up studio lighting. See https://creators.usedante.app/gear for the checklist.",
            workingTitle: "One Light Studio Setup",
            viewerPromise: "Soft studio lighting with one lamp",
            creatorProvidedURLs: [],
            snapshot: enabledSnapshot
        )

        XCTAssertEqual(pack.sourceReferences.count, 2)
        // Creator/script URL matches deterministically -> verifiedLocal == true
        XCTAssertTrue(pack.sourceReferences[0].verifiedLocal)
        XCTAssertEqual(pack.sourceReferences[0].urlString, "https://creators.usedante.app/gear/")
        // AI-suggested external URL not in local list/script -> verifiedLocal == false
        XCTAssertFalse(pack.sourceReferences[1].verifiedLocal)
        XCTAssertEqual(pack.sourceReferences[1].urlString, "https://developer.apple.com/avfoundation")
        // Dangerous javascript: and file: schemes completely stripped
        XCTAssertFalse(pack.sourceReferences.contains(where: { $0.urlString.contains("javascript") || $0.urlString.contains("file:") }))
        XCTAssertTrue(pack.hashtags.contains("#DanteStudio"))
        XCTAssertTrue(pack.hashtags.contains("#VideoLighting"))
    }

    // MARK: - 3. Deterministic Timecode-Locked Caption Polish & Localization

    func testCaptionLocalizationLocksExactStartEndTimecodesAndRendersSRTandVTT() async throws {
        let take = makeSampleTakeRecord()
        let baseCues = CaptionExporter.buildCues(from: take, cleanPassOnly: true, localeIdentifier: "en-US")
        XCTAssertGreaterThanOrEqual(baseCues.count, 3)

        let cueJSONItems = baseCues.map { cue in
            "{\"index\": \(cue.index), \"text\": \"Subtitulo traducido numero \(cue.index).\"}"
        }.joined(separator: ",")
        let json = "{\"cues\": [\(cueJSONItems)]}"

        let service = makeService { _ in Self.geminiTextResponse(json) }
        let pack = try await service.generatePolishedOrLocalizedCaptions(
            from: take,
            targetLocale: "es-ES",
            sourceLocale: "en-US",
            pronunciationTerms: ["Dante"],
            snapshot: enabledSnapshot
        )

        XCTAssertTrue(pack.timecodeLocked)
        XCTAssertEqual(pack.localeIdentifier, "es-ES")
        XCTAssertEqual(pack.cueCount, baseCues.count)
        XCTAssertTrue(pack.vttContent.hasPrefix("WEBVTT\nLanguage: es-ES"))
        XCTAssertTrue(pack.srtContent.contains("Subtitulo traducido numero 1."))
        // Exact timestamp from baseCue[0] (0.2s -> 1.7s => 00:00:00,200 --> 00:00:01,700) must be preserved verbatim
        XCTAssertTrue(pack.srtContent.contains("00:00:00,200 --> 00:00:01,700"))
    }

    // MARK: - 4. Social Captions & Backward-Compatible Bundle v1 Decoding

    func testGenerateSocialCaptionsAndBackwardCompatibleBundleDecoding() async throws {
        let json = """
        {
          "posts": [
            {"platform": "youtubeShorts", "caption": "One light at 45 degrees changes everything.", "hashtags": ["#Lighting", "CreatorTips"], "callToAction": "Watch the full guide"},
            {"platform": "linkedIn", "caption": "Clean lighting builds instant trust on camera.", "hashtags": ["#VideoProduction"], "callToAction": "What is your go-to desk lamp?"}
          ]
        }
        """
        let service = makeService { _ in Self.geminiTextResponse(json) }
        let posts = try await service.generateSocialCaptions(
            scriptText: "Position one softbox at 45 degrees for clean studio lighting.",
            workingTitle: "One Light Setup",
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts[0].platform, .youtubeShorts)
        XCTAssertEqual(posts[0].hashtags, ["#Lighting", "#CreatorTips"])

        // Phase 3 v1 bundle JSON (missing Phase 4 fields) must decode cleanly without error.
        let scriptID = UUID()
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "scriptID": "\(scriptID.uuidString)",
          "updatedAt": 0,
          "referenceAssetIDs": [],
          "thumbnailCandidates": [],
          "platformTitles": [],
          "approvalState": {
            "thumbnailStatus": "draft",
            "titleStatus": "draft",
            "chaptersStatus": "draft",
            "descriptionStatus": "draft",
            "captionsStatus": "draft",
            "formatsStatus": "draft",
            "copyrightStatus": "draft",
            "brandStatus": "draft",
            "reviewerNotes": ""
          }
        }
        """
        let decoded = try JSONDecoder().decode(ScriptPublishingBundle.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.scriptID, scriptID)
        XCTAssertNil(decoded.chapterPack)
        XCTAssertNil(decoded.descriptionPack)
        XCTAssertTrue(decoded.captionPacks.isEmpty)
        XCTAssertTrue(decoded.socialCaptions.isEmpty)
    }
}

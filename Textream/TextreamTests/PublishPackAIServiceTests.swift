//
//  PublishPackAIServiceTests.swift
//  TextreamTests (macOS)
//
//  Unit tests for Phase 4 Post-Shoot Publish Pack:
//  - Word-timing grounded YouTube chapters + deterministic 00:00 / >=10s / >=3 validator
//  - Description & Source Reference Generator with deterministic URL safety & verifiedLocal provenance
//  - Deterministic Timecode-Locked Caption Polish & Multi-Language Pack (.srt / .vtt)
//  - Platform-Specific Social Captions, negative/boundary checks, and PublishingBundleStore v1->v2 persistence
//

import Foundation
import os
import XCTest
@testable import Textream

private nonisolated final class PublishPackSpyTransport: GeminiTransport, Sendable {
    private nonisolated struct State: Sendable {
        var requests: [GeminiTransportRequest] = []
        var handler: @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse
    }

    let providerMode: GeminiProviderMode = .byok
    private let state: OSAllocatedUnfairLock<State>

    nonisolated init(handler: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) {
        self.state = OSAllocatedUnfairLock(initialState: State(handler: handler))
    }

    nonisolated var requestCount: Int { state.withLock { $0.requests.count } }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let handler = state.withLock { s -> (@Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) in
            s.requests.append(request)
            return s.handler
        }
        return try handler(request)
    }
}

final class PublishPackAIServiceTests: XCTestCase {
    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(isEnabled: true, providerMode: .byok, modelTier: .balanced)
    }

    private nonisolated static func geminiTextResponse(_ text: String) throws -> GeminiTransportResponse {
        let payload: [String: Any] = [
            "candidates": [[
                "content": ["role": "model", "parts": [["text": text]]]
            ]]
        ]
        return GeminiTransportResponse(
            statusCode: 200,
            headers: [:],
            body: try JSONSerialization.data(withJSONObject: payload),
            latencyMilliseconds: 15
        )
    }

    private func makeService(
        handler: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse
    ) -> (PublishPackAIService, PublishPackSpyTransport) {
        let transport = PublishPackSpyTransport(handler: handler)
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: transport,
            usageTracker: GeminiSessionUsageTracker()
        )
        return (PublishPackAIService(client: client), transport)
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
            scriptTitle: "Studio Lighting Guide",
            createdAt: Date(),
            durationSeconds: 45.0,
            targetWPM: 145,
            wordTimings: words,
            markers: [TakeMarker(kind: .chapter, timestampSeconds: 14.0, label: "Lighting", wordIndex: 4)],
            scriptID: UUID(),
            obsAnchored: false,
            obsOutputFilename: nil,
            localeIdentifier: "en-US"
        )
    }

    // MARK: - 1. Word-Timing Grounded Chapters

    func testChaptersDisabledThrowsWithoutNetworkCall() async throws {
        let (service, transport) = makeService { _ in try Self.geminiTextResponse("{}") }
        do {
            _ = try await service.generateYouTubeChapters(scriptText: "Hello world", snapshot: .disabledDefault)
            XCTFail("Expected GeminiAPIError.disabled")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .disabled)
        }
        XCTAssertEqual(transport.requestCount, 0)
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
        let (service, _) = makeService { _ in try Self.geminiTextResponse(json) }
        let take = makeSampleTakeRecord()

        let pack = try await service.generateYouTubeChapters(
            scriptText: "Welcome to Dante studio.",
            takeRecord: take,
            snapshot: enabledSnapshot
        )

        XCTAssertTrue(pack.groundedInWordTimings)
        XCTAssertTrue(pack.meetsYouTubeRules)
        // Word 8 (20.0s) is only 6s after word 4 (14.0s), so deterministic validator collapses it.
        XCTAssertEqual(pack.chapters.count, 3)
        XCTAssertEqual(pack.chapters[0].startSeconds, 0.0, accuracy: 0.001)
        XCTAssertEqual(pack.chapters[0].title, "Opening Hook")
        XCTAssertEqual(pack.chapters[1].startSeconds, 14.0, accuracy: 0.001)
        XCTAssertEqual(pack.chapters[2].startSeconds, 42.0, accuracy: 0.001)
        XCTAssertTrue(pack.formattedCopyBlock.contains("00:00 Opening Hook"))
        XCTAssertTrue(pack.formattedCopyBlock.contains("00:14 Key Lighting Setup"))
        XCTAssertTrue(pack.formattedCopyBlock.contains("00:42 Exporting Broadcast Captions"))
    }

    func testChaptersOpeningSubMillisecondAnchorAndMinimumCountValidation() {
        let subMsStart = [
            YouTubeChapter(startSeconds: 0.0005, title: "Intro"),
            YouTubeChapter(startSeconds: 15.0, title: "Body"),
            YouTubeChapter(startSeconds: 40.0, title: "Outro")
        ]
        let validPack = PublishPackAIService.validateAndNormalizeChapters(subMsStart, groundedInWordTimings: true)
        XCTAssertEqual(validPack.chapters.first?.startSeconds, 0.0)
        XCTAssertTrue(validPack.meetsYouTubeRules)

        let tooFew = [
            YouTubeChapter(startSeconds: 5.0, title: "Intro"),
            YouTubeChapter(startSeconds: 30.0, title: "Main")
        ]
        let invalidPack = PublishPackAIService.validateAndNormalizeChapters(tooFew, groundedInWordTimings: false)
        XCTAssertFalse(invalidPack.meetsYouTubeRules)
        XCTAssertEqual(invalidPack.chapters.first?.startSeconds, 0.0)
        XCTAssertTrue(invalidPack.validationNotes.contains(where: { $0.contains("at least 3 chapters") }))
    }

    // MARK: - 2. Description & Deterministic URL Provenance + SSRF Hardening

    func testDescriptionVerifiesLocalURLsRejectsSpoofingAndUnsafeUnverifiedHosts() async throws {
        let json = """
        {
          "shortSummary": "Learn how to position one softbox for crisp studio video.",
          "fullDescription": "In this guide we dial in one softbox at 45 degrees and clean broadcast audio.",
          "keyTakeaways": ["45 degree key light", "Clean room tone"],
          "hashtags": ["DanteStudio", "#VideoLighting", "bad tag!@#"],
          "pinnedComment": "What key light do you use in your studio?",
          "sourceReferences": [
            {"label": "Creator Gear List", "url": "https://creators.usedante.app/GearGuide/", "rationale": "Provided by creator"},
            {"label": "Case Spoof", "url": "https://creators.usedante.app/gearguide", "rationale": "Different path case"},
            {"label": "Fragment Spoof", "url": "https://creators.usedante.app/GearGuide#injected", "rationale": "Arbitrary fragment"},
            {"label": "External Docs", "url": "https://developer.apple.com/avfoundation", "rationale": "Suggested by AI"},
            {"label": "Insecure HTTP AI", "url": "http://example.com/docs", "rationale": "Plain HTTP unverified"},
            {"label": "Localhost SSRF", "url": "https://127.0.0.1/admin", "rationale": "Loopback host"},
            {"label": "XSS Attempt", "url": "javascript:alert(1)", "rationale": "Malicious"},
            {"label": "Local File Attempt", "url": "file:///etc/passwd", "rationale": "Unsafe scheme"}
          ]
        }
        """
        let (service, _) = makeService { _ in try Self.geminiTextResponse(json) }

        let pack = try await service.generateDescriptionPack(
            scriptText: "Today we set up studio lighting. See https://creators.usedante.app/GearGuide for the checklist.",
            workingTitle: "One Light Studio Setup",
            viewerPromise: "Soft studio lighting with one lamp",
            creatorProvidedURLs: [],
            snapshot: enabledSnapshot
        )

        // Exact local match is verifiedLocal == true
        let localMatch = pack.sourceReferences.first(where: { $0.label == "Creator Gear List" })
        XCTAssertEqual(localMatch?.verifiedLocal, true)

        // Case-spoofed path & fragment-spoofed URL MUST NOT inherit verifiedLocal == true
        let caseSpoof = pack.sourceReferences.first(where: { $0.label == "Case Spoof" })
        XCTAssertEqual(caseSpoof?.verifiedLocal, false)
        let fragSpoof = pack.sourceReferences.first(where: { $0.label == "Fragment Spoof" })
        XCTAssertEqual(fragSpoof?.verifiedLocal, false)

        // Public HTTPS external suggestion is kept with verifiedLocal == false
        let extDocs = pack.sourceReferences.first(where: { $0.label == "External Docs" })
        XCTAssertEqual(extDocs?.verifiedLocal, false)

        // Unverified http://, loopback 127.0.0.1, javascript:, and file: are completely stripped
        XCTAssertNil(pack.sourceReferences.first(where: { $0.label == "Insecure HTTP AI" }))
        XCTAssertNil(pack.sourceReferences.first(where: { $0.label == "Localhost SSRF" }))
        XCTAssertNil(pack.sourceReferences.first(where: { $0.label == "XSS Attempt" }))
        XCTAssertNil(pack.sourceReferences.first(where: { $0.label == "Local File Attempt" }))
        XCTAssertTrue(pack.hashtags.contains("#DanteStudio"))
        XCTAssertTrue(pack.hashtags.contains("#VideoLighting"))
    }

    // MARK: - 3. Deterministic Timecode-Locked Caption Polish & Integrity Guards

    func testCaptionLocalizationLocksExactStartEndTimecodesAndRendersSRTandVTT() async throws {
        let take = makeSampleTakeRecord()
        let baseCues = CaptionExporter.buildCues(from: take, cleanPassOnly: true, localeIdentifier: "en-US")
        XCTAssertGreaterThanOrEqual(baseCues.count, 3)

        let cueJSONItems = baseCues.map { cue in
            "{\"index\": \(cue.index), \"text\": \"Subtitulo traducido numero \(cue.index).\"}"
        }.joined(separator: ",")
        let json = "{\"cues\": [\(cueJSONItems)]}"

        let (service, _) = makeService { _ in try Self.geminiTextResponse(json) }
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
        XCTAssertTrue(pack.srtContent.contains("00:00:00,200 --> 00:00:01,700"))
    }

    func testCaptionLocalizationRejectsBogusCueIndicesAndOversizedTakes() async throws {
        let take = makeSampleTakeRecord()
        let bogusJSON = "{\"cues\": [{\"index\": 999, \"text\": \"Hallucinated cue\"}]}"
        let (service, _) = makeService { _ in try Self.geminiTextResponse(bogusJSON) }

        do {
            _ = try await service.generatePolishedOrLocalizedCaptions(from: take, targetLocale: "es-ES", snapshot: enabledSnapshot)
            XCTFail("Expected invalidResponse when model returns only out-of-batch cue indices")
        } catch is GeminiAPIError {
            // Expected
        }

        // > 300 cues must throw invalidConfiguration instead of silently truncating half the video.
        var manyWords: [WordTimingSample] = []
        for i in 0..<320 {
            let start = Double(i) * 3.0
            manyWords.append(WordTimingSample(wordIndex: i, text: "Sentence\(i).", startSeconds: start, endSeconds: start + 0.5, passIndex: 0))
        }
        let hugeTake = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Long Video",
            createdAt: Date(),
            durationSeconds: 960.0,
            targetWPM: 145,
            wordTimings: manyWords,
            markers: [],
            scriptID: UUID(),
            obsAnchored: false,
            obsOutputFilename: nil,
            localeIdentifier: "en-US"
        )
        do {
            _ = try await service.generatePolishedOrLocalizedCaptions(from: hugeTake, targetLocale: "es-ES", snapshot: enabledSnapshot)
            XCTFail("Expected explicit limit rejection when cues exceed 300")
        } catch is GeminiAPIError {
            // Expected
        }
    }

    func testOversizedScriptRejectedAcrossPublishPackEntrypoints() async throws {
        let (service, transport) = makeService { _ in try Self.geminiTextResponse("{}") }
        let huge = String(repeating: "a", count: 140_000)
        do {
            _ = try await service.generateYouTubeChapters(scriptText: huge, snapshot: enabledSnapshot)
            XCTFail("Expected 128 KB rejection")
        } catch is GeminiAPIError {}
        do {
            _ = try await service.generateDescriptionPack(scriptText: huge, workingTitle: "T", snapshot: enabledSnapshot)
            XCTFail("Expected 128 KB rejection")
        } catch is GeminiAPIError {}
        XCTAssertEqual(transport.requestCount, 0)
    }

    // MARK: - 4. Social Captions, v1->v2 Bundle Decoding & PublishingBundleStore Round-Trip

    func testGenerateSocialCaptionsBundleStoreRoundTripAndLegacyV1Decoding() async throws {
        let json = """
        {
          "posts": [
            {"platform": "youtubeShorts", "caption": "One light at 45 degrees changes everything.", "hashtags": ["#Lighting", "CreatorTips"], "callToAction": "Watch the full guide"},
            {"platform": "linkedIn", "caption": "Clean lighting builds instant trust on camera.", "hashtags": ["#VideoProduction"], "callToAction": "What is your go-to desk lamp?"}
          ]
        }
        """
        let (service, _) = makeService { _ in try Self.geminiTextResponse(json) }
        let posts = try await service.generateSocialCaptions(
            scriptText: "Position one softbox at 45 degrees for clean studio lighting.",
            workingTitle: "One Light Setup",
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(posts.count, 2)
        XCTAssertEqual(posts[0].platform, .youtubeShorts)
        XCTAssertEqual(posts[0].hashtags, ["#Lighting", "#CreatorTips"])

        // ISO-8601 PublishingBundleStore save/reload round-trip for Phase 4 fields
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-p4-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let bundleStore = PublishingBundleStore(directoryURL: tempDir)
        let scriptID = UUID()
        var bundle = ScriptPublishingBundle(scriptID: scriptID)
        bundle.chapterPack = PublishPackAIService.validateAndNormalizeChapters(
            [
                YouTubeChapter(startSeconds: 0, title: "Intro"),
                YouTubeChapter(startSeconds: 20, title: "Setup"),
                YouTubeChapter(startSeconds: 50, title: "Wrap")
            ],
            groundedInWordTimings: true
        )
        bundle.socialCaptions = posts
        try await bundleStore.save(bundle)

        let freshStore = PublishingBundleStore(directoryURL: tempDir)
        let reloaded = await freshStore.load(scriptID: scriptID)
        XCTAssertEqual(reloaded.chapterPack?.chapters.count, 3)
        XCTAssertEqual(reloaded.socialCaptions.count, 2)

        // Phase 3 v1 bundle JSON (missing Phase 4 fields) must decode cleanly without error.
        let legacyJSON = """
        {
          "schemaVersion": 1,
          "scriptID": "\(scriptID.uuidString)",
          "updatedAt": "2026-01-01T00:00:00Z",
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
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = try decoder.decode(ScriptPublishingBundle.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.scriptID, scriptID)
        XCTAssertNil(decoded.chapterPack)
        XCTAssertNil(decoded.descriptionPack)
        XCTAssertTrue(decoded.captionPacks.isEmpty)
        XCTAssertTrue(decoded.socialCaptions.isEmpty)
    }
}

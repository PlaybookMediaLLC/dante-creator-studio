//
//  PublishPackAIServiceIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing parity suite for Phase 4 Post-Shoot Publish Pack on iOS / iPadOS.
//

import Foundation
import Testing
@testable import TextreamiOS

private nonisolated struct PublishPackIOSStubTransport: GeminiTransport, Sendable {
    let providerMode: GeminiProviderMode = .byok
    let responseJSON: String

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let payload: [String: Any] = [
            "candidates": [[
                "content": ["role": "model", "parts": [["text": responseJSON]]]
            ]]
        ]
        return GeminiTransportResponse(
            statusCode: 200,
            headers: [:],
            body: try JSONSerialization.data(withJSONObject: payload),
            latencyMilliseconds: 10
        )
    }
}

@Suite("PublishPackAIService iOS Parity")
struct PublishPackAIServiceIOSTests {
    @Test("Chapter validator anchors 00:00, collapses <10s gaps, and validates >= 3 chapters")
    func chapterValidatorRules() {
        let chapters = [
            YouTubeChapter(startSeconds: 3.0, title: "Intro"),
            YouTubeChapter(startSeconds: 15.0, title: "Setup"),
            YouTubeChapter(startSeconds: 20.0, title: "Too Close"),
            YouTubeChapter(startSeconds: 45.0, title: "Export")
        ]
        let pack = PublishPackAIService.validateAndNormalizeChapters(chapters, groundedInWordTimings: true)
        #expect(pack.meetsYouTubeRules)
        #expect(pack.chapters.count == 3)
        #expect(pack.chapters[0].startSeconds == 0.0)
        #expect(pack.formattedCopyBlock.contains("00:00 Intro"))
        #expect(pack.formattedCopyBlock.contains("00:45 Export"))
    }

    @Test("URL sanitizer & public HTTPS guard reject unsafe schemes and loopback/private hosts")
    func urlSanitizerSecurity() {
        #expect(PublishPackAIService.sanitizeHTTPURL("javascript:alert(1)") == nil)
        #expect(PublishPackAIService.sanitizeHTTPURL("file:///etc/passwd") == nil)
        #expect(PublishPackAIService.sanitizeHTTPURL("https://user:pass@example.com") == nil)
        #expect(PublishPackAIService.sanitizeHTTPURL("https://creators.usedante.app/docs") == "https://creators.usedante.app/docs")
        #expect(PublishPackAIService.isSafePublicHTTPSURL("https://creators.usedante.app/docs") == true)
        #expect(PublishPackAIService.isSafePublicHTTPSURL("http://creators.usedante.app/docs") == false)
        #expect(PublishPackAIService.isSafePublicHTTPSURL("https://127.0.0.1/secret") == false)
        #expect(PublishPackAIService.isSafePublicHTTPSURL("https://localhost/secret") == false)

        let extracted = PublishPackAIService.extractHTTPURLs(from: "Check https://creators.usedante.app/guide and http://example.org/ref.")
        #expect(extracted.count == 2)
    }

    @Test("Disabled AI blocks chapter generation immediately on iOS")
    func disabledAIBlocksChapters() async {
        let service = PublishPackAIService()
        do {
            _ = try await service.generateYouTubeChapters(scriptText: "Sample script", snapshot: .disabledDefault)
            Issue.record("Expected GeminiAPIError.disabled")
        } catch let error as GeminiAPIError {
            #expect(error == .disabled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test("Mock transport end-to-end social captions and v1 bundle decoding on Swift 6 iOS")
    func endToEndSocialCaptionsAndV1Decoding() async throws {
        let stubJSON = """
        {
          "posts": [
            {"platform": "youtubeShorts", "caption": "Studio lighting made easy.", "hashtags": ["#Dante", "Audio"], "callToAction": "Try this setup"}
          ]
        }
        """
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: PublishPackIOSStubTransport(responseJSON: stubJSON),
            usageTracker: GeminiSessionUsageTracker()
        )
        let service = PublishPackAIService(client: client)
        let snap = GeminiSettingsSnapshot(isEnabled: true, providerMode: .byok, modelTier: .balanced)
        let posts = try await service.generateSocialCaptions(
            scriptText: "Set one softbox at 45 degrees for crisp creator lighting.",
            workingTitle: "One Light Setup",
            snapshot: snap
        )
        #expect(posts.count == 1)
        #expect(posts[0].platform == .youtubeShorts)
        #expect(posts[0].hashtags == ["#Dante", "#Audio"])

        let id = UUID()
        let v1JSON = "{\"schemaVersion\":1,\"scriptID\":\"\(id.uuidString)\",\"updatedAt\":\"2026-01-01T00:00:00Z\"}"
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = try dec.decode(ScriptPublishingBundle.self, from: Data(v1JSON.utf8))
        #expect(decoded.scriptID == id)
        #expect(decoded.chapterPack == nil)
        #expect(decoded.socialCaptions.isEmpty)
    }
}

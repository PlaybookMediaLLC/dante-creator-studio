//
//  PublishPackAIServiceIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing parity suite for Phase 4 Post-Shoot Publish Pack on iOS / iPadOS.
//

import Foundation
import Testing
@testable import TextreamiOS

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

    @Test("URL sanitizer rejects non-HTTP schemes and extracts valid script URLs")
    func urlSanitizerSecurity() {
        #expect(PublishPackAIService.sanitizeHTTPURL("javascript:alert(1)") == nil)
        #expect(PublishPackAIService.sanitizeHTTPURL("file:///etc/passwd") == nil)
        #expect(PublishPackAIService.sanitizeHTTPURL("https://user:pass@example.com") == nil)
        #expect(PublishPackAIService.sanitizeHTTPURL("https://creators.usedante.app/docs") == "https://creators.usedante.app/docs")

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
}

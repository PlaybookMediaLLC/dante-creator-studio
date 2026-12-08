//
//  PackagingAIServiceIOSTests.swift
//  TextreamiOSTests
//
//  Swift 6 strict-concurrency Swift Testing suite for Phase 3 Thumbnail Studio Pro,
//  5-Pillar Evaluator, and Anti-Clickbait Title Generator on iOS/iPadOS.
//

import CoreGraphics
import Foundation
import ImageIO
import Testing
@testable import TextreamiOS

private nonisolated final class IOSPackagingMockTransport: GeminiTransport, Sendable {
    let providerMode: GeminiProviderMode = .byok
    private let responder: @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse

    nonisolated init(responder: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) {
        self.responder = responder
    }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        try responder(request)
    }
}

private nonisolated func makeIOSValidJPEG(width: Int = 64, height: Int = 36) throws -> Data {
    let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: 0,
        space: colorSpace,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw ScriptThumbnailError.decodeFailed
    }
    ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.15, 0.35, 0.75, 1.0]) ?? CGColor(gray: 0.4, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cg = ctx.makeImage() else { throw ScriptThumbnailError.decodeFailed }
    let mutable = NSMutableData()
    guard let dest = CGImageDestinationCreateWithData(mutable, "public.jpeg" as CFString, 1, nil) else {
        throw ScriptThumbnailError.writeFailed
    }
    CGImageDestinationAddImage(dest, cg, nil)
    guard CGImageDestinationFinalize(dest) else { throw ScriptThumbnailError.writeFailed }
    return mutable as Data
}

private nonisolated func makeIOSTextPayload(_ text: String) throws -> GeminiTransportResponse {
    let payload: [String: Any] = [
        "candidates": [[
            "content": ["role": "model", "parts": [["text": text]]]
        ]]
    ]
    return GeminiTransportResponse(
        statusCode: 200,
        headers: [:],
        body: try JSONSerialization.data(withJSONObject: payload),
        latencyMilliseconds: 20
    )
}

@Suite("Gemini Thumbnail Studio & Titles (iOS)")
struct PackagingAIServiceIOSTests {

    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(isEnabled: true, providerMode: .byok, modelTier: .balanced)
    }

    @Test
    func disabledSnapshotRefusesPackagingOnIOS() async {
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSPackagingMockTransport { _ in
                Issue.record("Transport must not run when disabled")
                return GeminiTransportResponse(statusCode: 500, headers: [:], body: Data(), latencyMilliseconds: 0)
            },
            usageTracker: GeminiSessionUsageTracker()
        )
        let service = PackagingAIService(client: client)
        do {
            _ = try await service.generatePlatformTitles(scriptText: "Sample script.", snapshot: .disabledDefault)
            Issue.record("Expected disabled error")
        } catch let err as GeminiAPIError {
            #expect(err == .disabled)
        } catch {
            Issue.record("Unexpected error: \(error)")
        }
    }

    @Test
    func antiClickbaitTitlesCanvasRenderAndBundleStoreUnderSwift6() async throws {
        let titlesJSON = """
        {"titles":[{"platform":"youtubeLongForm","title":"Clean Mobile Audio in Three Steps","supportingClaimExcerpt":"clean mobile audio in three steps","clickbaitRisk":"low","promiseAlignmentNote":"Matches script."}]}
        """
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: IOSPackagingMockTransport { _ in try makeIOSTextPayload(titlesJSON) },
            usageTracker: GeminiSessionUsageTracker()
        )
        let service = PackagingAIService(client: client)
        let titles = try await service.generatePlatformTitles(
            scriptText: "Today we record clean mobile audio in three steps on iPhone.",
            platforms: [.youtubeLongForm],
            snapshot: enabledSnapshot
        )
        #expect(titles.count == 1)
        #expect(titles[0].claimVerifiedInScript)
        #expect(titles[0].clickbaitRisk == .low)

        // Render composite + 168px mobile JPEG on iOS under Swift 6
        let baseJPEG = try makeIOSValidJPEG(width: 240, height: 135)
        var doc = ThumbnailCanvasDocument(aspectPreset: .youtube16x9, layers: [.defaultHeadlineLayer(text: "MOBILE AUDIO")])
        doc.applyOneClickFix(ThumbnailFixSuggestion(title: "Rim light", rationale: "Boost pop", actionType: .boostRimLightAndClarity))
        let rendered = try ThumbnailCanvasRenderer.renderCompositeJPEG(document: doc, baseImageData: baseJPEG, maxDimension: 480)
        #expect(!rendered.isEmpty)
        #expect(rendered.count <= ThumbnailCanvasRenderer.maxYouTubeExportBytes)

        // Bundle persistence round-trip
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-ios-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = PublishingBundleStore(directoryURL: dir)
        let sid = UUID()
        var bundle = ScriptPublishingBundle(scriptID: sid)
        bundle.platformTitles = titles
        try await store.save(bundle)
        let reloaded = await store.load(scriptID: sid)
        #expect(reloaded.platformTitles.count == 1)
    }
}

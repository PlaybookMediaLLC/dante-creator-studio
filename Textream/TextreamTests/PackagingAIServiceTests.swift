//
//  PackagingAIServiceTests.swift
//  TextreamTests
//
//  Unit tests for Phase 3 Pro Customizable Thumbnail Studio, 5-Pillar Evaluator,
//  Anti-Clickbait Title Generator, Personas/Reference Asset Store, and PublishingBundleStore:
//  - Zero-cloud-by-default refusal across all PackagingAIService entrypoints
//  - 3-concept generation + 3-candidate image fusion (up to 14 refs, >14 rejected)
//  - Conversational remix / outpaint / FaceSwap request routing & ScriptThumbnailStore ingest
//  - 5-Pillar Evaluator (composite weighted score, clamping, safe-zone collision, local hotspot fallback)
//  - Anti-Clickbait Title Generator (verbatim script claim verification & low->medium risk escalation)
//  - Multi-language thumbnail headline localization (RTL inference & scale clamping)
//  - ThumbnailCanvasDocument one-click fixes, WCAG contrast math, and CoreGraphics < 2 MB JPEG render
//  - PublishingBundleStore & CreatorReferenceAssetStore persistence round-trip
//

import CoreGraphics
import Foundation
import ImageIO
import os
import XCTest
@testable import Textream

private nonisolated final class PackagingSpyTransport: GeminiTransport, Sendable {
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
    nonisolated var recordedRequests: [GeminiTransportRequest] { state.withLock { $0.requests } }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let handler = state.withLock { s -> (@Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) in
            s.requests.append(request)
            return s.handler
        }
        return try handler(request)
    }
}

final class PackagingAIServiceTests: XCTestCase {

    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(isEnabled: true, providerMode: .byok, modelTier: .balanced)
    }

    private func makeService(
        handler: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse
    ) -> (PackagingAIService, PackagingSpyTransport) {
        let transport = PackagingSpyTransport(handler: handler)
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: transport,
            usageTracker: GeminiSessionUsageTracker()
        )
        return (PackagingAIService(client: client), transport)
    }

    private nonisolated static func makeValidJPEGBytes(width: Int = 64, height: Int = 36) throws -> Data {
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
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.1, 0.4, 0.8, 1.0]) ?? CGColor(gray: 0.5, alpha: 1.0))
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
            latencyMilliseconds: 20
        )
    }

    private nonisolated static func geminiImageResponse(_ jpegData: Data) throws -> GeminiTransportResponse {
        let payload: [String: Any] = [
            "candidates": [[
                "content": [
                    "role": "model",
                    "parts": [[
                        "inlineData": [
                            "mimeType": "image/jpeg",
                            "data": jpegData.base64EncodedString()
                        ]
                    ]]
                ]
            ]]
        ]
        return GeminiTransportResponse(
            statusCode: 200,
            headers: [:],
            body: try JSONSerialization.data(withJSONObject: payload),
            latencyMilliseconds: 45
        )
    }

    // MARK: - Zero-Cloud-By-Default Enforcement

    func testDisabledSnapshotRefusesAllPackagingEndpoints() async throws {
        let (service, transport) = makeService { _ in
            XCTFail("Transport must never be called when Gemini is disabled")
            return GeminiTransportResponse(statusCode: 500, headers: [:], body: Data(), latencyMilliseconds: 0)
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-pkg-disabled-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = ScriptThumbnailStore(directoryURL: tempDir)
        let disabled = GeminiSettingsSnapshot.disabledDefault

        do {
            _ = try await service.generateThumbnailConcepts(scriptText: "Hello", workingTitle: "Title", viewerPromise: "Promise", snapshot: disabled)
            XCTFail("Expected disabled")
        } catch let err as GeminiAPIError { XCTAssertEqual(err, .disabled) }

        do {
            _ = try await service.generateThumbnailCandidates(
                concepts: [ThumbnailConceptBrief(label: "A", angle: "Hero", visualPrompt: "Studio", suggestedOverlayText: "FAST")],
                referenceImages: [],
                thumbnailStore: store,
                snapshot: disabled
            )
            XCTFail("Expected disabled")
        } catch let err as GeminiAPIError { XCTAssertEqual(err, .disabled) }

        do {
            _ = try await service.evaluateThumbnail(
                fullImageJPEG: Data([0xFF, 0xD8]),
                mobile168pxJPEG: nil,
                workingTitle: "Title",
                viewerPromise: "Promise",
                scriptExcerpt: "Body",
                snapshot: disabled
            )
            XCTFail("Expected disabled")
        } catch let err as GeminiAPIError { XCTAssertEqual(err, .disabled) }

        do {
            _ = try await service.generatePlatformTitles(scriptText: "Body text.", snapshot: disabled)
            XCTFail("Expected disabled")
        } catch let err as GeminiAPIError { XCTAssertEqual(err, .disabled) }

        do {
            _ = try await service.localizeThumbnailHeadlines(sourceHeadline: "STOP WAITING", targetLocales: ["es-ES"], snapshot: disabled)
            XCTFail("Expected disabled")
        } catch let err as GeminiAPIError { XCTAssertEqual(err, .disabled) }

        XCTAssertEqual(transport.requestCount, 0)
    }

    // MARK: - 3-Candidate Generation, 14-Ref Cap & Remix

    func testGenerateThumbnailCandidatesIngestsThroughStoreAndEnforces14RefCap() async throws {
        let validJPEG = try Self.makeValidJPEGBytes()
        let (service, transport) = makeService { _ in
            try Self.geminiImageResponse(validJPEG)
        }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-pkg-gen-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = ScriptThumbnailStore(directoryURL: tempDir)

        let concepts = [
            ThumbnailConceptBrief(label: "Concept A", angle: "Personal Subject", visualPrompt: "Creator at desk", suggestedOverlayText: "FIX AUDIO"),
            ThumbnailConceptBrief(label: "Concept B", angle: "Before / After", visualPrompt: "Split lighting", suggestedOverlayText: "2X BETTER"),
            ThumbnailConceptBrief(label: "Concept C", angle: "Editorial Minimal", visualPrompt: "Hero mic closeup", suggestedOverlayText: "ONE TWEAK")
        ]

        // 15 reference images rejected before any network request
        let fifteenRefs = (0..<15).map { _ in GeminiReferenceImage(mimeType: "image/jpeg", data: validJPEG) }
        do {
            _ = try await service.generateThumbnailCandidates(
                concepts: concepts,
                referenceImages: fifteenRefs,
                thumbnailStore: store,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected invalidConfiguration for > 14 reference images")
        } catch let err as GeminiAPIError {
            if case .invalidConfiguration = err { /* expected */ } else { XCTFail("Unexpected: \(err)") }
        }
        XCTAssertEqual(transport.requestCount, 0)

        // 2 personal refs + 3 concepts -> 3 stored SHA-256 candidates
        let candidates = try await service.generateThumbnailCandidates(
            concepts: concepts,
            referenceImages: [GeminiReferenceImage(data: validJPEG)],
            aspectPreset: .youtube16x9,
            spatialBlockingGuide: "Subject on right, text on left",
            thumbnailStore: store,
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(transport.requestCount, 3)
        XCTAssertEqual(candidates.count, 3)
        for c in candidates {
            XCTAssertEqual(c.assetID.count, ScriptPackaging.thumbnailAssetIDLength)
            let exists = await store.hasAsset(c.assetID)
            XCTAssertTrue(exists)
        }

        // Remix / Magic Outpaint
        let remixed = try await service.editOrRemixThumbnail(
            workflow: .multiAspectOutpaint,
            instruction: "Expand cleanly for 9:16 vertical Shorts",
            baseImage: GeminiReferenceImage(data: validJPEG),
            targetAspect: .shorts9x16,
            thumbnailStore: store,
            parentCandidateID: candidates.first?.id,
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(remixed.aspectRatio, "9:16")
        XCTAssertEqual(remixed.parentCandidateID, candidates.first?.id)
    }

    // MARK: - 5-Pillar Evaluator & Anti-Clickbait Title Grounding

    func testEvaluateThumbnailComputesWeightedScoreAndFallsBackToLocalHotspots() async throws {
        let evalJSON = """
        {
          "legibilityScore": 88,
          "visualHierarchyScore": 82,
          "scrollStopEnergyScore": 76,
          "brandConsistencyScore": 90,
          "argumentAlignmentScore": 94,
          "overallVerdict": "Crisp subject separation and strong mobile readability.",
          "mobile168pxNotes": "Headline stays clear at 168px width.",
          "safeZoneCollisionDetected": true,
          "gazeHotspots": [],
          "fixSuggestions": [
            {"title": "Clear bottom-right badge", "rationale": "Badge overlaps duration pill.", "actionType": "nudgeClearOfDurationBadge"}
          ]
        }
        """
        let (service, _) = makeService { _ in try Self.geminiTextResponse(evalJSON) }
        let jpeg = try Self.makeValidJPEGBytes()
        let fallbackSpot = ThumbnailGazeHotspot(order: 1, label: "Focus #1", normalizedX: 0.4, normalizedY: 0.5)

        let report = try await service.evaluateThumbnail(
            fullImageJPEG: jpeg,
            mobile168pxJPEG: jpeg,
            workingTitle: "Studio Lighting in 3 Minutes",
            viewerPromise: "Get soft studio key lighting with one lamp",
            scriptExcerpt: "Today we position one softbox at 45 degrees.",
            localAttentionHotspots: [fallbackSpot],
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(report.compositeScore, 86)
        XCTAssertEqual(report.gradeLabel, "Strong")
        XCTAssertTrue(report.safeZoneCollisionDetected)
        XCTAssertEqual(report.gazeHotspots.count, 1)
        XCTAssertEqual(report.fixSuggestions.first?.actionType, .nudgeClearOfDurationBadge)
    }

    func testAntiClickbaitTitleGeneratorVerifiesClaimsAndEscalatesUnverifiedLowRisk() async throws {
        let titleJSON = """
        {
          "titles": [
            {
              "platform": "youtubeLongForm",
              "title": "Position One Key Light at 45 Degrees for Studio Video",
              "supportingClaimExcerpt": "position one softbox at 45 degrees",
              "clickbaitRisk": "low",
              "promiseAlignmentNote": "Directly matches the lighting demonstration."
            },
            {
              "platform": "youtubeShorts",
              "title": "This Secret Camera Hack Made Me Ten Million Dollars Overnight",
              "supportingClaimExcerpt": "ten million dollars overnight secret hack",
              "clickbaitRisk": "low",
              "promiseAlignmentNote": "Ungrounded sensational claim."
            }
          ]
        }
        """
        let (service, _) = makeService { _ in try Self.geminiTextResponse(titleJSON) }

        let variants = try await service.generatePlatformTitles(
            scriptText: "Today we position one softbox at 45 degrees to shape natural studio lighting on camera.",
            viewerPromise: "Better studio key light fast",
            platforms: [.youtubeLongForm, .youtubeShorts],
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(variants.count, 2)
        XCTAssertTrue(variants[0].claimVerifiedInScript)
        XCTAssertEqual(variants[0].clickbaitRisk, .low)

        // Second title's excerpt is NOT in the script -> claimVerifiedInScript == false and escalated to .medium!
        XCTAssertFalse(variants[1].claimVerifiedInScript)
        XCTAssertEqual(variants[1].clickbaitRisk, .medium)
    }

    func testLocalizeThumbnailHeadlinesInfersRTLAndClampsScale() async throws {
        let locJSON = """
        {
          "localizations": [
            {"localeIdentifier": "ar-SA", "localizedHeadline": "إضاءة احترافية", "recommendedScaleFactor": 0.9},
            {"localeIdentifier": "es-ES", "localizedHeadline": "MEJORA TU AUDIO", "isRightToLeft": false, "recommendedScaleFactor": 2.5}
          ]
        }
        """
        let (service, _) = makeService { _ in try Self.geminiTextResponse(locJSON) }
        let items = try await service.localizeThumbnailHeadlines(
            sourceHeadline: "PRO LIGHTING",
            targetLocales: ["ar-SA", "es-ES"],
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items[0].isRightToLeft)
        XCTAssertEqual(items[1].recommendedScaleFactor, 1.15, accuracy: 0.001)
    }

    // MARK: - Canvas Document, One-Click Fixes, WCAG & Persistence

    func testCanvasOneClickFixRendererAndStoresRoundTrip() async throws {
        var doc = ThumbnailCanvasDocument(
            aspectPreset: .youtube16x9,
            layers: [
                ThumbnailLayer(
                    id: UUID(),
                    name: "Corner Badge",
                    kind: .callout,
                    normalizedX: 0.85,
                    normalizedY: 0.85,
                    normalizedWidth: 0.18,
                    normalizedHeight: 0.12,
                    calloutKind: .badgePill
                ),
                .defaultHeadlineLayer(text: "FAST SETUP")
            ]
        )

        doc.applyOneClickFix(
            ThumbnailFixSuggestion(
                title: "Clear duration badge",
                rationale: "Avoid bottom-right corner",
                actionType: .nudgeClearOfDurationBadge
            )
        )
        XCTAssertLessThan(doc.layers[0].normalizedY, 0.70)

        let baseJPEG = try Self.makeValidJPEGBytes(width: 320, height: 180)
        let rendered = try ThumbnailCanvasRenderer.renderCompositeJPEG(document: doc, baseImageData: baseJPEG, maxDimension: 640)
        XCTAssertGreaterThan(rendered.count, 500)
        XCTAssertLessThanOrEqual(rendered.count, ThumbnailCanvasRenderer.maxYouTubeExportBytes)

        let mobile168 = try ThumbnailCanvasRenderer.renderMobile168pxJPEG(document: doc, baseImageData: baseJPEG)
        XCTAssertGreaterThan(mobile168.count, 200)

        XCTAssertGreaterThan(ThumbnailColorMath.wcagContrastRatio(foregroundHex: "#FFFFFF", backgroundHex: "#000000"), 20.0)

        // PublishingBundleStore + CreatorReferenceAssetStore persistence round-trip
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("dante-stores-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let bundleStore = PublishingBundleStore(directoryURL: tempRoot.appendingPathComponent("Publishing"))
        let scriptID = UUID()
        var bundle = ScriptPublishingBundle(scriptID: scriptID)
        bundle.referenceAssetIDs = [String(repeating: "a", count: 64)]
        try await bundleStore.save(bundle)
        let reloaded = await bundleStore.load(scriptID: scriptID)
        XCTAssertEqual(reloaded.referenceAssetIDs, bundle.referenceAssetIDs)

        let thumbStore = ScriptThumbnailStore(directoryURL: tempRoot.appendingPathComponent("Thumbnails"))
        let refStore = CreatorReferenceAssetStore(
            catalogFileURL: tempRoot.appendingPathComponent("ReferenceAssets.json"),
            thumbnailStore: thumbStore
        )
        let persona = try await refStore.upsertPersona(CreatorPersona(name: "Alex Studio", handle: "Alex_01"))
        let refAsset = try await refStore.ingestReferenceImage(
            data: baseJPEG,
            label: "Alex Confident",
            role: .faceHeadshot,
            expressionTag: .confident,
            personaID: persona.id
        )
        let loadedRefs = await refStore.loadReferenceImages(forAssetIDs: [refAsset.thumbnailAssetID])
        XCTAssertEqual(loadedRefs.count, 1)
    }

    func testIsolatedStudioAssetsSurviveScriptThumbnailOrphanGC() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("dante-gc-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }

        let scriptThumbStore = ScriptThumbnailStore(directoryURL: tempRoot.appendingPathComponent("Thumbnails"))
        let isolatedStudioStore = CreatorReferenceAssetStore.makeIsolatedStudioAssetStore(alongsideThumbnailStore: scriptThumbStore)
        let refStore = CreatorReferenceAssetStore(
            catalogFileURL: CreatorReferenceAssetStore.catalogURL(alongsideThumbnailStore: scriptThumbStore),
            thumbnailStore: isolatedStudioStore
        )

        let baseJPEG = try Self.makeValidJPEGBytes(width: 240, height: 135)
        let refAsset = try await refStore.ingestReferenceImage(data: baseJPEG, label: "Host Portrait", role: .faceHeadshot)

        // Running orphan GC with an empty keep set on scriptThumbStore must NOT touch isolatedStudioStore.
        _ = await scriptThumbStore.pruneUnreferencedAssets(keeping: [], gracePeriodSeconds: 0)

        let survivingData = await isolatedStudioStore.storedData(forAssetID: refAsset.thumbnailAssetID)
        XCTAssertNotNil(survivingData)
    }

    func testIngestReferenceFromFileURLRejectsSymlinkAndAcceptsRegularImage() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("dante-url-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

        let jpegURL = tempRoot.appendingPathComponent("portrait.jpg")
        try Self.makeValidJPEGBytes(width: 240, height: 135).write(to: jpegURL)
        let symlinkURL = tempRoot.appendingPathComponent("symlink.jpg")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: jpegURL)

        let studioStore = ScriptThumbnailStore(directoryURL: tempRoot.appendingPathComponent("StudioAssets"))
        let refStore = CreatorReferenceAssetStore(
            catalogFileURL: tempRoot.appendingPathComponent("ReferenceAssets.json"),
            thumbnailStore: studioStore
        )

        let ingested = try await refStore.ingestReferenceImage(fromFileURL: jpegURL, label: "Portrait", role: .faceHeadshot)
        XCTAssertFalse(ingested.thumbnailAssetID.isEmpty)

        do {
            _ = try await refStore.ingestReferenceImage(fromFileURL: symlinkURL, label: "Symlink", role: .faceHeadshot)
            XCTFail("Expected symlink ingest to be rejected")
        } catch {
            // Expected ScriptThumbnailError.symlinkRejected
        }
    }

    func testPublishingBundleStoreRejectsSymlinkOnLoadAndSave() async throws {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("dante-bundle-sym-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let pubDir = tempRoot.appendingPathComponent("Publishing")
        try FileManager.default.createDirectory(at: pubDir, withIntermediateDirectories: true)

        let decoy = tempRoot.appendingPathComponent("decoy.json")
        try Data("{}".utf8).write(to: decoy)
        let scriptID = UUID()
        let bundleStore = PublishingBundleStore(directoryURL: pubDir)
        let symlinkFile = bundleStore.fileURL(for: scriptID)
        try FileManager.default.createSymbolicLink(at: symlinkFile, withDestinationURL: decoy)

        let loaded = await bundleStore.load(scriptID: scriptID)
        XCTAssertTrue(loaded.thumbnailCandidates.isEmpty)

        do {
            var updated = ScriptPublishingBundle(scriptID: scriptID)
            updated.referenceAssetIDs = [String(repeating: "b", count: 64)]
            try await bundleStore.save(updated)
            XCTFail("Expected save through symlink to fail")
        } catch {
            // Expected O_NOFOLLOW rejection
        }
        let decoyAfter = try Data(contentsOf: decoy)
        XCTAssertEqual(decoyAfter, Data("{}".utf8))
    }

    func testCanvasRendererRendersBadgeTextClarityAndDiagnostics() throws {
        let baseJPEG = try Self.makeValidJPEGBytes(width: 320, height: 180)
        var doc = ThumbnailCanvasDocument(
            aspectPreset: .youtube16x9,
            layers: [.defaultBadgeLayer(text: "2026"), .defaultHeadlineLayer(text: "PRO AUDIO")],
            colorGrade: ThumbnailColorGrade(clarity: 0.65, leftRimIntensity: 0.5, rightRimIntensity: 0.4, lutPreset: .cinemaTealOrange)
        )
        for mode in [ThumbnailDiagnosticMode.none, .squintBlur, .protanopia, .monochrome] {
            doc.diagnosticMode = mode
            let jpeg = try ThumbnailCanvasRenderer.renderCompositeJPEG(document: doc, baseImageData: baseJPEG, maxDimension: 320)
            XCTAssertGreaterThan(jpeg.count, 300)
        }
    }

    func testPackagingNegativePathsAndClaimGroundingBoundaries() async throws {
        let (service, _) = makeService { _ in try Self.geminiTextResponse("{}") }
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-neg-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir)

        // Disabled AI blocks editOrRemixThumbnail
        do {
            _ = try await service.editOrRemixThumbnail(
                workflow: .faceSwapSweep,
                instruction: "Swap expression to excited",
                baseImage: nil,
                thumbnailStore: thumbStore,
                snapshot: .disabledDefault
            )
            XCTFail("Expected disabled error")
        } catch let error as GeminiAPIError {
            XCTAssertEqual(error, .disabled)
        }

        // Empty remix instruction rejected
        do {
            _ = try await service.editOrRemixThumbnail(
                workflow: .faceSwapSweep,
                instruction: "   \n  ",
                baseImage: nil,
                thumbnailStore: thumbStore,
                snapshot: enabledSnapshot
            )
            XCTFail("Expected empty instruction rejection")
        } catch is GeminiAPIError {
            // Expected
        }

        // Oversized (> 128 KB) script rejected in generateThumbnailConcepts
        do {
            let huge = String(repeating: "a", count: 140_000)
            _ = try await service.generateThumbnailConcepts(
                scriptText: huge,
                workingTitle: "Title",
                viewerPromise: "Promise",
                snapshot: enabledSnapshot
            )
            XCTFail("Expected oversized script rejection")
        } catch is GeminiAPIError {
            // Expected
        }

        // Grounding boundary checks (< 3 tokens fails; >= 75% significant token overlap passes)
        let normScript = PackagingAIService.normalizeForClaimCheck("Position one studio softbox at forty five degrees for clean facial lighting")
        XCTAssertFalse(PackagingAIService.isExcerptGrounded("two words", inNormalizedScript: normScript))
        XCTAssertTrue(PackagingAIService.isExcerptGrounded("studio softbox forty five", inNormalizedScript: normScript))
        XCTAssertFalse(PackagingAIService.isExcerptGrounded("quantum teleportation rocket engine", inNormalizedScript: normScript))
    }
}

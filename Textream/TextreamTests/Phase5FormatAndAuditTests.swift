//
//  Phase5FormatAndAuditTests.swift
//  TextreamTests (macOS)
//
//  Unit tests for Phase 5:
//  - PlatformMediaPreset specs & duration compliance validation
//  - StudioMediaConverter deterministic aspect-fill + focal crop transform math & symlink rejection
//  - BrandKitStore hardened persistence round-trip & hex sanitization
//  - AuditAIService deterministic + multimodal Copyright Preflight (non-legal disclaimer, unverified blockers)
//  - AuditAIService deterministic + multimodal Brand Consistency Audit (forbidden terms, disclaimers, WCAG contrast, blocker score cap)
//  - ScriptPublishingBundle v1/v2 -> v3 backward-compatible decoding
//

import CoreGraphics
import Foundation
import os
import XCTest
@testable import Textream

private nonisolated final class AuditSpyTransport: GeminiTransport, Sendable {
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
    nonisolated var capturedRequests: [GeminiTransportRequest] { state.withLock { $0.requests } }

    nonisolated func send(_ request: GeminiTransportRequest) async throws -> GeminiTransportResponse {
        let handler = state.withLock { s -> (@Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse) in
            s.requests.append(request)
            return s.handler
        }
        return try handler(request)
    }
}

final class Phase5FormatAndAuditTests: XCTestCase {
    private var enabledSnapshot: GeminiSettingsSnapshot {
        GeminiSettingsSnapshot(isEnabled: true, providerMode: .byok, modelTier: .balanced, allowMediaUpload: true)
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
            latencyMilliseconds: 12
        )
    }

    private func makeService(
        handler: @escaping @Sendable (GeminiTransportRequest) throws -> GeminiTransportResponse
    ) -> (AuditAIService, AuditSpyTransport) {
        let transport = AuditSpyTransport(handler: handler)
        let client = GeminiAPIClient(
            credentialStore: InMemoryGeminiCredentialStore(),
            transport: transport,
            usageTracker: GeminiSessionUsageTracker()
        )
        return (AuditAIService(client: client), transport)
    }

    // MARK: - 1. Format Presets & Deterministic Auto-Reframe Crop Math

    func testPlatformMediaPresetDurationComplianceAndLookup() {
        let ok = PlatformMediaPreset.instagramReels9x16.validateDuration(60)
        XCTAssertTrue(ok.withinLimit)
        XCTAssertNil(ok.warningMessage)

        let over = PlatformMediaPreset.instagramReels9x16.validateDuration(125)
        XCTAssertFalse(over.withinLimit)
        XCTAssertEqual(over.recommendedTrimSeconds, 90)
        XCTAssertNotNil(over.warningMessage)

        let longForm = PlatformMediaPreset.youtube16x9_1080p.validateDuration(3600)
        XCTAssertTrue(longForm.withinLimit)
        XCTAssertEqual(PlatformMediaPreset.preset(withID: "tiktok-9x16"), .tiktok9x16)
    }

    func testStudioMediaConverterAspectFillTransformAndSymlinkRejection() throws {
        // 1920x1080 (16:9) -> 1080x1920 (9:16): scale = 1920/1080 = 1.7778, scaledW = 3413.33, excessW = 2333.33
        let src = CGSize(width: 1920, height: 1080)
        let dst = CGSize(width: 1080, height: 1920)
        let centerTransform = StudioMediaConverter.computeAspectFillTransform(sourceSize: src, targetSize: dst, focus: .center)
        XCTAssertEqual(centerTransform.a, 1920.0 / 1080.0, accuracy: 0.001)
        XCTAssertEqual(centerTransform.tx, -((1920.0 * (1920.0 / 1080.0) - 1080.0) * 0.5), accuracy: 1.0)

        // Focus near left edge (0.0) must clamp tx to 0 (no black bar on left)
        let leftTransform = StudioMediaConverter.computeAspectFillTransform(sourceSize: src, targetSize: dst, focus: NormalizedFocusPoint(x: 0.0, y: 0.5))
        XCTAssertEqual(leftTransform.tx, 0.0, accuracy: 0.001)

        // Focus near right edge (1.0) must clamp tx to -excessW (no black bar on right)
        let rightTransform = StudioMediaConverter.computeAspectFillTransform(sourceSize: src, targetSize: dst, focus: NormalizedFocusPoint(x: 1.0, y: 0.5))
        let expectedExcess = (1920.0 * (1920.0 / 1080.0)) - 1080.0
        XCTAssertEqual(rightTransform.tx, -expectedExcess, accuracy: 1.0)

        // Symlink rejection via lstat
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-conv-sym-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let target = tempDir.appendingPathComponent("real.mp4")
        try Data("stub".utf8).write(to: target)
        let link = tempDir.appendingPathComponent("link.mp4")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        XCTAssertThrowsError(try StudioMediaConverter.assertNotSymlink(link)) { err in
            XCTAssertEqual(err as? StudioMediaConversionError, .symlinkRejected)
        }
    }

    // MARK: - 2. BrandKitStore Hardened Persistence

    func testBrandKitStoreRoundTripAndHexSanitization() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-brand-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = BrandKitStore(catalogFileURL: tempDir.appendingPathComponent("BrandKits.json"))

        let custom = BrandKitProfile(
            name: "Creator Lab",
            primaryHex: "f8fafc",
            accentHex: "invalid-hex",
            backgroundHex: "#0f172a",
            forbiddenTerms: ["clickbait", "guaranteed viral"],
            requiredDisclaimers: ["Sponsored by Acme"]
        )
        XCTAssertEqual(custom.primaryHex, "#F8FAFC")
        XCTAssertEqual(custom.accentHex, "#38BDF8") // invalid hex falls back cleanly

        _ = try await store.upsertKit(custom, setActive: true)
        let fresh = BrandKitStore(catalogFileURL: tempDir.appendingPathComponent("BrandKits.json"))
        let snap = await fresh.loadSnapshot()
        XCTAssertEqual(snap.activeKit.name, "Creator Lab")
        XCTAssertEqual(snap.activeKit.forbiddenTerms, ["clickbait", "guaranteed viral"])
    }

    // MARK: - 3. Copyright Verification Preflight

    func testCopyrightPreflightPreservesLocalBlockersDisclaimerAndOfflineMode() async throws {
        let ledger = [
            MediaAssetLicenseEntry(assetName: "Unknown Pop Track", kind: .music, licenseStatus: .unknownUnverified),
            MediaAssetLicenseEntry(assetName: "CC Drone Shot", kind: .stockVideo, licenseStatus: .creativeCommons, attributionText: "")
        ]

        // Offline mode (AI disabled) MUST still run deterministic ledger checks with zero network calls!
        let (offlineService, offlineTransport) = makeService { _ in try Self.geminiTextResponse("{\"findings\":[]}") }
        let offlineReport = try await offlineService.runCopyrightPreflight(
            scriptText: "Welcome to the show.",
            assetLedger: ledger,
            snapshot: .disabledDefault
        )
        XCTAssertEqual(offlineTransport.requestCount, 0)
        XCTAssertEqual(offlineReport.overallSeverity, .blocker)
        XCTAssertEqual(offlineReport.unverifiedAssetCount, 1)
        XCTAssertEqual(offlineReport.disclaimer, CopyrightAuditReport.mandatoryNonLegalDisclaimer)
        XCTAssertEqual(offlineReport.findings.count, 2)

        // Online mode: even if AI returns zero findings, deterministic local blocker MUST remain!
        let aiJSON = """
        {
          "findings": [
            {"severity": "warning", "category": "Brand Trademark", "summary": "Script mentions a trademarked logo.", "recommendedAction": "Clarify editorial commentary."}
          ]
        }
        """
        let (onlineService, onlineTransport) = makeService { _ in try Self.geminiTextResponse(aiJSON) }
        let onlineReport = try await onlineService.runCopyrightPreflight(
            scriptText: "Today we review camera gear.",
            assetLedger: ledger,
            snapshot: enabledSnapshot
        )
        XCTAssertEqual(onlineTransport.requestCount, 1)
        XCTAssertEqual(onlineReport.overallSeverity, .blocker)
        XCTAssertEqual(onlineReport.findings.count, 3)
        XCTAssertEqual(onlineReport.disclaimer, CopyrightAuditReport.mandatoryNonLegalDisclaimer)
    }

    // MARK: - 4. Brand Consistency Audit & Legacy Bundle Decoding

    func testBrandConsistencyAuditFlagsForbiddenTermsMissingDisclaimersAndCapsScore() async throws {
        let kit = BrandKitProfile(
            name: "Pro Studio",
            primaryHex: "#FFFFFF",
            accentHex: "#38BDF8",
            backgroundHex: "#0B1120",
            headlineFontName: "HelveticaNeue-CondensedBlack",
            forbiddenTerms: ["secret hack"],
            requiredDisclaimers: ["Affiliate links below"]
        )

        let aiJSON = """
        {
          "typographyScore": 96,
          "colorHarmonyScore": 94,
          "layoutHierarchyScore": 92,
          "visualIdentityScore": 95,
          "findings": [
            {"severity": "pass", "pillar": "Visual Identity", "summary": "Strong visual alignment.", "remediation": "Keep consistent framing."}
          ]
        }
        """
        let (service, _) = makeService { _ in try Self.geminiTextResponse(aiJSON) }
        let report = try await service.runBrandConsistencyAudit(
            brandKit: kit,
            scriptText: "Try this secret hack for better audio.",
            workingTitle: "My Audio Setup",
            snapshot: enabledSnapshot
        )

        XCTAssertFalse(report.deterministicChecksPassed)
        // Deterministic forbidden-term blocker caps inflated AI score at <= 65!
        XCTAssertLessThanOrEqual(report.scores.overallScore, 65)
        XCTAssertTrue(report.findings.contains(where: { $0.isDeterministicLocal && $0.severity == .blocker && $0.summary.contains("secret hack") }))
        XCTAssertTrue(report.findings.contains(where: { $0.isDeterministicLocal && $0.severity == .warning && $0.summary.contains("Affiliate links below") }))

        // Backward-compatible v1 -> v3 ScriptPublishingBundle decoding
        let id = UUID()
        let v1JSON = "{\"schemaVersion\":1,\"scriptID\":\"\(id.uuidString)\",\"updatedAt\":\"2026-01-01T00:00:00Z\"}"
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        let decoded = try dec.decode(ScriptPublishingBundle.self, from: Data(v1JSON.utf8))
        XCTAssertTrue(decoded.formatOutputs.isEmpty)
        XCTAssertTrue(decoded.assetLicenseLedger.isEmpty)
        XCTAssertNil(decoded.copyrightAudit)
        XCTAssertNil(decoded.brandAudit)
    }

    // MARK: - 5. Privacy Gates, Security Boundaries & Hardened Persistence

    func testAllowMediaUploadFalseOmitsInlineImagePayloadWhileTrueIncludesIt() async throws {
        let jpegStub = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10, 0x4A, 0x46, 0x49, 0x46, 0x00, 0x01])
        let copyrightJSON = "{\"findings\":[]}"
        let brandJSON = """
        {"typographyScore":90,"colorHarmonyScore":88,"layoutHierarchyScore":91,"visualIdentityScore":89,"findings":[]}
        """

        // allowMediaUpload == false -> zero inlineData sent to Gemini!
        let disabledMediaSnapshot = GeminiSettingsSnapshot(
            isEnabled: true,
            providerMode: .byok,
            modelTier: .balanced,
            allowMediaUpload: false
        )
        let (noUploadCopyrightService, noUploadCopyrightTransport) = makeService { _ in try Self.geminiTextResponse(copyrightJSON) }
        let noUploadCopyright = try await noUploadCopyrightService.runCopyrightPreflight(
            scriptText: "Testing privacy boundary.",
            assetLedger: [],
            thumbnailOrFrameJPEG: jpegStub,
            snapshot: disabledMediaSnapshot
        )
        XCTAssertFalse(noUploadCopyright.usedMultimodalReview)
        XCTAssertEqual(noUploadCopyrightTransport.requestCount, 1)
        let noUploadCopyrightBody = String(data: noUploadCopyrightTransport.capturedRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(noUploadCopyrightBody.contains("inlineData"))

        let (noUploadBrandService, noUploadBrandTransport) = makeService { _ in try Self.geminiTextResponse(brandJSON) }
        let noUploadBrand = try await noUploadBrandService.runBrandConsistencyAudit(
            brandKit: .danteDefault,
            scriptText: "Testing privacy boundary.",
            workingTitle: "Privacy Test",
            thumbnailJPEG: jpegStub,
            snapshot: disabledMediaSnapshot
        )
        XCTAssertFalse(noUploadBrand.usedVisualMultimodalAudit)
        XCTAssertEqual(noUploadBrandTransport.requestCount, 1)
        let noUploadBrandBody = String(data: noUploadBrandTransport.capturedRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertFalse(noUploadBrandBody.contains("inlineData"))

        // allowMediaUpload == true -> inlineData IS attached
        let (uploadBrandService, uploadBrandTransport) = makeService { _ in try Self.geminiTextResponse(brandJSON) }
        let uploadBrand = try await uploadBrandService.runBrandConsistencyAudit(
            brandKit: .danteDefault,
            scriptText: "Testing opt-in visual upload.",
            workingTitle: "Visual Audit",
            thumbnailJPEG: jpegStub,
            snapshot: enabledSnapshot
        )
        XCTAssertTrue(uploadBrand.usedVisualMultimodalAudit)
        let uploadBrandBody = String(data: uploadBrandTransport.capturedRequests[0].body ?? Data(), encoding: .utf8) ?? ""
        XCTAssertTrue(uploadBrandBody.contains("inlineData"))
    }

    func testOversizedScriptRejectedWithZeroNetworkCalls() async {
        let oversized = String(repeating: "a", count: AuditAIService.maxScriptInputBytes + 512)
        let (service, transport) = makeService { _ in try Self.geminiTextResponse("{\"findings\":[]}") }

        do {
            _ = try await service.runCopyrightPreflight(scriptText: oversized, assetLedger: [], snapshot: enabledSnapshot)
            XCTFail("Expected invalidConfiguration error for > 128 KB script")
        } catch let error as GeminiAPIError {
            if case .invalidConfiguration = error {
                // Expected
            } else {
                XCTFail("Unexpected GeminiAPIError: \(error)")
            }
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
        XCTAssertEqual(transport.requestCount, 0)
    }

    func testSymbolBoundedForbiddenTermsOfflineCapTamperedDisclaimerAndSymlinkGuards() async throws {
        // 1. Symbol-bounded forbidden terms ("100%", "$1000") + logoAssetID sanitization
        let kit = BrandKitProfile(
            name: "Symbol Guard Kit",
            forbiddenTerms: ["100%", "$1000", "C++"],
            logoAssetID: "../../etc/passwd"
        )
        XCTAssertNil(kit.logoAssetID)

        let service = AuditAIService()
        let offline = try await service.runBrandConsistencyAudit(
            brandKit: kit,
            scriptText: "Make $1000 fast with 100% guaranteed results in C++.",
            workingTitle: "Quick Claim",
            snapshot: .disabledDefault
        )
        XCTAssertFalse(offline.deterministicChecksPassed)
        XCTAssertLessThanOrEqual(offline.scores.overallScore, 65)
        XCTAssertTrue(offline.findings.contains(where: { $0.summary.contains("100%") }))
        XCTAssertTrue(offline.findings.contains(where: { $0.summary.contains("$1000") }))

        // 2. Tampered CopyrightAuditReport JSON on disk MUST NOT blank out mandatory disclaimer
        let tamperedJSON = """
        {"checkedAt":"2026-01-01T00:00:00Z","overallSeverity":"pass","disclaimer":"","findings":[],"unverifiedAssetCount":0,"usedMultimodalReview":false}
        """
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decodedReport = try decoder.decode(CopyrightAuditReport.self, from: Data(tamperedJSON.utf8))
        XCTAssertEqual(decodedReport.disclaimer, CopyrightAuditReport.mandatoryNonLegalDisclaimer)

        // 3. Same input/output URL rejected by StudioMediaConverter
        let sameURL = URL(fileURLWithPath: "/tmp/dante-same-\(UUID().uuidString).mp4")
        XCTAssertThrowsError(try StudioMediaConverter.assertDistinctInputAndOutput(inputURL: sameURL, outputURL: sameURL)) { err in
            XCTAssertEqual(err as? StudioMediaConversionError, .sameInputAndOutputURL)
        }

        // 4. BrandKitStore refuses symlink catalog target on save & load
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-brand-sym-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        let secretTarget = tempDir.appendingPathComponent("secret.json")
        try Data("{\"kits\":[]}".utf8).write(to: secretTarget)
        let symlinkCatalog = tempDir.appendingPathComponent("BrandKits.json")
        try FileManager.default.createSymbolicLink(at: symlinkCatalog, withDestinationURL: secretTarget)

        let symStore = BrandKitStore(catalogFileURL: symlinkCatalog)
        let loaded = await symStore.loadSnapshot()
        XCTAssertEqual(loaded.activeKit.name, BrandKitProfile.danteDefault.name)

        do {
            _ = try await symStore.upsertKit(BrandKitProfile(name: "Injected"), setActive: true)
            XCTFail("Expected BrandKitStore symlink save refusal")
        } catch {
            // Expected POSIX ELOOP refusal
        }
    }
}

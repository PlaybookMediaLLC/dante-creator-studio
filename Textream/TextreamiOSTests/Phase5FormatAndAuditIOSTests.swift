//
//  Phase5FormatAndAuditIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing parity suite for Phase 5 Format Conversion, Brand Kit & Audits on iOS / iPadOS.
//

import CoreGraphics
import Foundation
import Testing
@testable import TextreamiOS

@Suite("Phase 5 Format & Audits iOS Parity")
struct Phase5FormatAndAuditIOSTests {
    @Test("Platform presets enforce duration limits and aspect-fill clamping math")
    func presetsAndCropMath() {
        let overReels = PlatformMediaPreset.instagramReels9x16.validateDuration(120)
        #expect(!overReels.withinLimit)
        #expect(overReels.recommendedTrimSeconds == 90)

        let transform = StudioMediaConverter.computeAspectFillTransform(
            sourceSize: CGSize(width: 1920, height: 1080),
            targetSize: CGSize(width: 1080, height: 1920),
            focus: NormalizedFocusPoint(x: 0.0, y: 0.5)
        )
        #expect(transform.tx == 0.0)
        #expect(transform.a > 1.7)
    }

    @Test("Offline copyright preflight flags unverified assets and enforces mandatory disclaimer")
    func offlineCopyrightPreflight() async throws {
        let service = AuditAIService()
        let ledger = [
            MediaAssetLicenseEntry(assetName: "Unverified Beat", kind: .music, licenseStatus: .unknownUnverified)
        ]
        let report = try await service.runCopyrightPreflight(
            scriptText: "Quick creator tutorial.",
            assetLedger: ledger,
            snapshot: .disabledDefault
        )
        #expect(report.overallSeverity == .blocker)
        #expect(report.unverifiedAssetCount == 1)
        #expect(report.disclaimer == CopyrightAuditReport.mandatoryNonLegalDisclaimer)
    }

    @Test("Deterministic brand compliance flags forbidden terms and low WCAG contrast")
    func deterministicBrandCompliance() {
        let kit = BrandKitProfile(
            name: "Low Contrast Test",
            primaryHex: "#333333",
            backgroundHex: "#222222",
            forbiddenTerms: ["get rich quick"],
            requiredDisclaimers: ["Not financial advice"]
        )
        let findings = AuditAIService.evaluateLocalBrandCompliance(
            brandKit: kit,
            scriptText: "Avoid any get rich quick scheme.",
            workingTitle: "Creator Business"
        )
        #expect(findings.contains(where: { $0.severity == .blocker && $0.summary.contains("get rich quick") }))
        #expect(findings.contains(where: { $0.severity == .warning && $0.summary.contains("Not financial advice") }))
        #expect(findings.contains(where: { $0.pillar == "Color & Legibility" }))
    }
}

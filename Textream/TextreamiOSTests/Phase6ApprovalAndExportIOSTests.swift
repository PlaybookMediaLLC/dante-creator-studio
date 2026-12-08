//
//  Phase6ApprovalAndExportIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing parity suite for Phase 6 Approval Dashboard, SHA-256 Revision Lock,
//  XSS-safe standalone HTML dossier, and CloudKit BrandKit/Approval sync records on iOS/iPadOS.
//

import Foundation
import Testing
@testable import TextreamiOS

@Suite("Phase 6 Approval Dashboard & Sync iOS Parity")
struct Phase6ApprovalAndExportIOSTests {
    @Test("SHA-256 Revision Lock detects post-approval modifications accurately")
    func revisionLockValidAndStale() {
        var bundle = ScriptPublishingBundle(scriptID: UUID())
        let hash = bundle.lockRevision(scriptText: "Script v1", winningTitle: "Title v1")
        #expect(bundle.verifyRevisionLock(scriptText: "Script v1", winningTitle: "Title v1").isLockedValid)
        #expect(bundle.verifyRevisionLock(scriptText: "Script v2", winningTitle: "Title v1").isStale)
        #expect(!hash.isEmpty)
    }

    @Test("Standalone approval-summary.html strictly escapes HTML injection and enforces CSP")
    func xssSafeApprovalHTML() {
        var bundle = ScriptPublishingBundle(scriptID: UUID())
        bundle.approvalState.reviewerNotes = "<script>alert(1)</script>"
        bundle.copyrightAudit = CopyrightAuditReport(
            overallSeverity: .pass,
            findings: [],
            unverifiedAssetCount: 0,
            usedMultimodalReview: false
        )
        let html = PublishBundleExporter.renderApprovalSummaryHTML(
            bundle: bundle,
            scriptTitle: "My <script> Show",
            scriptText: "Hello",
            winningTitle: "Clean Title"
        )
        #expect(html.contains("Content-Security-Policy"))
        #expect(!html.contains("<script>alert(1)</script>"))
        #expect(html.contains("&lt;script&gt;alert(1)&lt;/script&gt;"))
        #expect(html.contains(CopyrightAuditReport.mandatoryNonLegalDisclaimer))
    }

    @Test("Deterministic LWW merge resolves BrandKit and Approval conflicts safely")
    func deterministicSyncMerge() {
        let id = UUID()
        let t1 = Date(timeIntervalSince1970: 1_760_000_000)
        let t2 = Date(timeIntervalSince1970: 1_760_000_200)
        let merged = BrandKitProfile.merge(
            local: [BrandKitProfile(id: id, name: "Local", updatedAt: t1)],
            remote: [BrandKitProfile(id: id, name: "Remote", updatedAt: t2)]
        )
        #expect(merged.count == 1)
        #expect(merged[0].name == "Remote")
    }
}

//
//  Phase6ApprovalAndExportTests.swift
//  TextreamTests (macOS)
//
//  Unit tests for Phase 6 Unified Approval Dashboard, SHA-256 Revision Lock,
//  XSS-safe standalone `approval-summary.html` & Publish Bundle export,
//  and CloudKit BrandKit / PublishingApproval sync records (`INV-17` zero secrets).
//

import Foundation
import XCTest
#if canImport(CloudKit)
@preconcurrency import CloudKit
#endif
@testable import Textream

final class Phase6ApprovalAndExportTests: XCTestCase {

    // MARK: - 1. SHA-256 Revision Lock Valid & Stale Detection

    func testRevisionLockTransitionsFromUnlockedToLockedValidToStaleModified() {
        let scriptID = UUID()
        var bundle = ScriptPublishingBundle(scriptID: scriptID)
        let originalScript = "Welcome back creators. Today we test studio audio."
        let originalTitle = "Studio Audio Guide"

        XCTAssertEqual(bundle.verifyRevisionLock(scriptText: originalScript, winningTitle: originalTitle), .unlocked)

        let lockedAt = Date(timeIntervalSince1970: 1_760_000_000)
        let lockHash = bundle.lockRevision(scriptText: originalScript, winningTitle: originalTitle, at: lockedAt)
        XCTAssertFalse(lockHash.isEmpty)

        let validStatus = bundle.verifyRevisionLock(scriptText: originalScript, winningTitle: originalTitle)
        XCTAssertEqual(validStatus, .lockedValid(hash: lockHash, lockedAt: lockedAt))
        XCTAssertTrue(validStatus.isLockedValid)

        // Mutating script text or winning title MUST invalidate the lock as `.staleModified`!
        let staleByScript = bundle.verifyRevisionLock(scriptText: originalScript + " Extra line.", winningTitle: originalTitle)
        XCTAssertTrue(staleByScript.isStale)
        if case .staleModified(let expected, let current, _) = staleByScript {
            XCTAssertEqual(expected, lockHash)
            XCTAssertNotEqual(expected, current)
        } else {
            XCTFail("Expected staleModified status after script mutation")
        }

        let staleByTitle = bundle.verifyRevisionLock(scriptText: originalScript, winningTitle: "Changed Title")
        XCTAssertTrue(staleByTitle.isStale)

        bundle.unlockRevision()
        XCTAssertEqual(bundle.verifyRevisionLock(scriptText: originalScript, winningTitle: originalTitle), .unlocked)
    }

    // MARK: - 2. XSS-Safe Standalone HTML Dossier & Hardened Publish Bundle Folder Export

    func testApprovalSummaryHTMLEscapesXSSAndIncludesCSPAndDisclaimer() throws {
        let scriptID = UUID()
        var bundle = ScriptPublishingBundle(scriptID: scriptID)
        bundle.approvalState.thumbnailStatus = .approved
        bundle.approvalState.titleStatus = .approved
        bundle.approvalState.reviewerNotes = "<script>alert('xss')</script> & \"quotes\""
        bundle.platformTitles = [
            PlatformTitleVariant(
                platform: .youtubeLongForm,
                title: "Safe <img src=x onerror=alert(1)> Title",
                supportingClaimExcerpt: "Grounded excerpt",
                clickbaitRisk: .low,
                promiseAlignmentNote: "Aligned",
                claimVerifiedInScript: true
            )
        ]
        bundle.chapterPack = YouTubeChapterPack(
            chapters: [YouTubeChapter(startSeconds: 0, title: "Intro <script>")],
            groundedInWordTimings: true,
            meetsYouTubeRules: true,
            formattedCopyBlock: "00:00 Intro <script>"
        )
        bundle.descriptionPack = ScriptDescriptionPack(
            shortSummary: "Summary & <svg/onload=alert(1)>",
            fullDescription: "Full description with <b>tags</b>.",
            sourceReferences: [
                SourceReferenceLink(label: "Docs", urlString: "https://example.com/?a=1&b=2", verifiedLocal: true)
            ]
        )
        bundle.captionPacks = [
            LocalizedCaptionPack(
                localeIdentifier: "en-US",
                displayLanguage: "English (US)",
                cueCount: 1,
                srtContent: "1\n00:00:00,000 --> 00:00:02,000\nHello.\n",
                vttContent: "WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello.\n",
                timecodeLocked: true
            )
        ]
        bundle.socialCaptions = [
            SocialPostCaption(platform: .linkedIn, caption: "Check out our new workflow!", hashtags: ["#creators"])
        ]
        bundle.copyrightAudit = CopyrightAuditReport(
            overallSeverity: .pass,
            findings: [],
            unverifiedAssetCount: 0,
            usedMultimodalReview: false
        )
        bundle.brandAudit = BrandConsistencyReport(
            brandKitName: "Creator Brand",
            scores: BrandConsistencyPillarScore(typographyScore: 92, colorHarmonyScore: 90, layoutHierarchyScore: 88, visualIdentityScore: 91),
            deterministicChecksPassed: true,
            findings: [],
            usedVisualMultimodalAudit: false
        )
        _ = bundle.lockRevision(scriptText: "Hello creators.", winningTitle: "Safe <img src=x onerror=alert(1)> Title")

        let html = PublishBundleExporter.renderApprovalSummaryHTML(
            bundle: bundle,
            scriptTitle: "Episode <script>bad()</script>",
            scriptText: "Hello creators.",
            winningTitle: "Safe <img src=x onerror=alert(1)> Title"
        )

        // Must enforce strict CSP and zero unescaped script/event-handler injections!
        XCTAssertTrue(html.contains("Content-Security-Policy"))
        XCTAssertTrue(html.contains("default-src 'none'"))
        XCTAssertFalse(html.contains("<script>"))
        XCTAssertFalse(html.contains("<img src=x"))
        XCTAssertFalse(html.contains("<svg/onload"))
        XCTAssertTrue(html.contains("&lt;script&gt;alert(&#39;xss&#39;)&lt;/script&gt;"))
        XCTAssertTrue(html.contains(CopyrightAuditReport.mandatoryNonLegalDisclaimer))

        // Full folder export + manifest verification
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-bundle-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let jpegStub = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])

        let manifest = try PublishBundleExporter.exportBundleFolder(
            bundle: bundle,
            scriptTitle: "Episode 1",
            scriptText: "Hello creators.",
            winningTitle: "Studio Title",
            thumbnailJPEGData: jpegStub,
            destinationFolderURL: tempDir
        )

        XCTAssertTrue(manifest.filesWritten.contains("approval-summary.html"))
        XCTAssertTrue(manifest.filesWritten.contains("approval-manifest.json"))
        XCTAssertTrue(manifest.filesWritten.contains("winning-thumbnail.jpg"))
        XCTAssertTrue(manifest.filesWritten.contains("titles.txt"))
        XCTAssertTrue(manifest.filesWritten.contains("chapters.txt"))
        XCTAssertTrue(manifest.filesWritten.contains("description.txt"))
        XCTAssertTrue(manifest.filesWritten.contains("captions-en-US.srt"))
        XCTAssertTrue(manifest.filesWritten.contains("captions-en-US.vtt"))
        XCTAssertTrue(manifest.filesWritten.contains("social-captions.txt"))
        XCTAssertTrue(manifest.filesWritten.contains("copyright-preflight.json"))
        XCTAssertTrue(manifest.filesWritten.contains("brand-audit.json"))

        for filename in manifest.filesWritten {
            XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.appendingPathComponent(filename).path), "Missing \(filename)")
        }
    }

    func testPublishBundleExporterRejectsSymlinkDestinationAndSymlinkChildFile() throws {
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-bundle-sym-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)

        let realDir = baseDir.appendingPathComponent("real-dir")
        try FileManager.default.createDirectory(at: realDir, withIntermediateDirectories: true)
        let symDir = baseDir.appendingPathComponent("sym-dir")
        try FileManager.default.createSymbolicLink(at: symDir, withDestinationURL: realDir)

        let bundle = ScriptPublishingBundle(scriptID: UUID())
        XCTAssertThrowsError(
            try PublishBundleExporter.exportBundleFolder(
                bundle: bundle,
                scriptTitle: "Test",
                scriptText: "Body",
                winningTitle: "Title",
                destinationFolderURL: symDir
            )
        ) { err in
            XCTAssertEqual(err as? PublishBundleExportError, .symlinkRejected)
        }

        // Pre-existing symlink child inside a valid destination directory MUST also be refused!
        let victim = baseDir.appendingPathComponent("victim.html")
        try Data("original".utf8).write(to: victim)
        let childLink = realDir.appendingPathComponent("approval-summary.html")
        try FileManager.default.createSymbolicLink(at: childLink, withDestinationURL: victim)

        XCTAssertThrowsError(
            try PublishBundleExporter.exportBundleFolder(
                bundle: bundle,
                scriptTitle: "Test",
                scriptText: "Body",
                winningTitle: "Title",
                destinationFolderURL: realDir
            )
        ) { err in
            XCTAssertEqual(err as? PublishBundleExportError, .symlinkRejected)
        }
        XCTAssertEqual(try String(contentsOf: victim, encoding: .utf8), "original")
    }

    // MARK: - 3. CloudKit BrandKit & Publishing Approval Merge & Codec (`INV-17` Zero Secrets)

    func testBrandKitAndApprovalDeterministicLastWriteWinsMergeAndCloudKitRoundTrip() throws {
        let kitID = UUID()
        let older = Date(timeIntervalSince1970: 1_760_000_000)
        let newer = Date(timeIntervalSince1970: 1_760_000_500)

        let localKit = BrandKitProfile(id: kitID, name: "Old Name", primaryHex: "#FFFFFF", updatedAt: older)
        let remoteKit = BrandKitProfile(id: kitID, name: "New Synced Name", primaryHex: "#38BDF8", updatedAt: newer)
        let mergedKits = BrandKitProfile.merge(local: [localKit], remote: [remoteKit])
        XCTAssertEqual(mergedKits.count, 1)
        XCTAssertEqual(mergedKits[0].name, "New Synced Name")

        let scriptID = UUID()
        var localState = PublishingApprovalState()
        localState.titleStatus = .draft
        var remoteState = PublishingApprovalState()
        remoteState.titleStatus = .approved
        remoteState.thumbnailStatus = .approved

        let localPayload = PublishingApprovalSyncPayload(scriptID: scriptID, approvalState: localState, updatedAt: older)
        let remotePayload = PublishingApprovalSyncPayload(scriptID: scriptID, approvalState: remoteState, updatedAt: newer)
        let mergedApprovals = PublishingApprovalSyncPayload.merge(local: [localPayload], remote: [remotePayload])
        XCTAssertEqual(mergedApprovals.count, 1)
        XCTAssertEqual(mergedApprovals[0].approvalState.approvedCount, 2)

        #if canImport(CloudKit)
        let zoneID = CKRecordZone.ID(zoneName: AISyncSchema.scriptsZoneName, ownerName: CKCurrentUserDefaultName)
        let kitRecord = try AISyncCloudKitCodec.ckRecord(for: remoteKit, in: zoneID)
        XCTAssertEqual(kitRecord.recordType, AISyncSchema.brandKitRecordType)
        let decodedKit = AISyncCloudKitCodec.brandKit(from: kitRecord)
        XCTAssertEqual(decodedKit?.id, kitID)
        XCTAssertEqual(decodedKit?.name, "New Synced Name")

        let approvalRecord = try AISyncCloudKitCodec.ckRecord(for: remotePayload, in: zoneID)
        XCTAssertEqual(approvalRecord.recordType, AISyncSchema.approvalRecordType)
        let jsonString = approvalRecord[AISyncSchema.payloadFieldKey] as? String ?? ""
        XCTAssertFalse(jsonString.lowercased().contains("apikey"))
        XCTAssertFalse(jsonString.lowercased().contains("bearer"))
        let decodedApproval = AISyncCloudKitCodec.approvalPayload(from: approvalRecord)
        XCTAssertEqual(decodedApproval?.scriptID, scriptID)
        XCTAssertEqual(decodedApproval?.approvalState.approvedCount, 2)

        // Malformed lockedSnapshotHash & oversized reviewerNotes from remote CloudKit MUST be sanitized
        var untrustedState = PublishingApprovalState()
        untrustedState.reviewerNotes = String(repeating: "x", count: 5_000)
        untrustedState.lockedSnapshotHash = "not-valid-hex!!!"
        untrustedState.lockedAt = newer
        let untrustedPayload = PublishingApprovalSyncPayload(scriptID: scriptID, approvalState: untrustedState, updatedAt: newer)
        let untrustedRecord = try AISyncCloudKitCodec.ckRecord(for: untrustedPayload, in: zoneID)
        let sanitized = AISyncCloudKitCodec.approvalPayload(from: untrustedRecord)
        XCTAssertEqual(sanitized?.approvalState.reviewerNotes.count, 4_000)
        XCTAssertNil(sanitized?.approvalState.lockedSnapshotHash)
        XCTAssertNil(sanitized?.approvalState.lockedAt)
        #endif
    }

    func testSymlinkedParentDirectoryInvalidJPEGCrossStoreFreshnessAndMergeTieBreakers() async throws {
        // 1. Symlinked parent directory refusal even when leaf folder does not exist yet
        let baseDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-p6-parent-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        try FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        let realParent = baseDir.appendingPathComponent("real-parent")
        try FileManager.default.createDirectory(at: realParent, withIntermediateDirectories: true)
        let symParent = baseDir.appendingPathComponent("sym-parent")
        try FileManager.default.createSymbolicLink(at: symParent, withDestinationURL: realParent)
        let leafUnderSymParent = symParent.appendingPathComponent("Dante-Publish-Leaf")

        let bundle = ScriptPublishingBundle(scriptID: UUID())
        XCTAssertThrowsError(
            try PublishBundleExporter.exportBundleFolder(
                bundle: bundle,
                scriptTitle: "Test",
                scriptText: "Body",
                winningTitle: "Title",
                destinationFolderURL: leafUnderSymParent
            )
        ) { err in
            XCTAssertEqual(err as? PublishBundleExportError, .symlinkRejected)
        }

        // 2. Invalid non-JPEG bytes MUST NOT be written to winning-thumbnail.jpg
        let validOutDir = baseDir.appendingPathComponent("valid-out")
        let manifest = try PublishBundleExporter.exportBundleFolder(
            bundle: bundle,
            scriptTitle: "Test",
            scriptText: "Body",
            winningTitle: "Title",
            thumbnailJPEGData: Data("NOT_A_JPEG_HEADER".utf8),
            destinationFolderURL: validOutDir
        )
        XCTAssertFalse(manifest.filesWritten.contains("winning-thumbnail.jpg"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: validOutDir.appendingPathComponent("winning-thumbnail.jpg").path))

        // 3. Cross-instance PublishingBundleStore.update MUST read fresh from disk and preserve sibling sheet writes
        let storeDir = baseDir.appendingPathComponent("Publishing")
        let scriptID = UUID()
        let dashboardStore = PublishingBundleStore(directoryURL: storeDir)
        let sheetStore = PublishingBundleStore(directoryURL: storeDir)

        _ = await dashboardStore.load(scriptID: scriptID) // prime cache in dashboardStore
        _ = try await sheetStore.update(scriptID: scriptID) { b in
            b.chapterPack = YouTubeChapterPack(
                chapters: [YouTubeChapter(startSeconds: 0, title: "Intro")],
                groundedInWordTimings: true,
                meetsYouTubeRules: true,
                formattedCopyBlock: "00:00 Intro"
            )
        }
        let afterDashboardToggle = try await dashboardStore.update(scriptID: scriptID) { b in
            b.approvalState.chaptersStatus = .approved
        }
        XCTAssertEqual(afterDashboardToggle.approvalState.chaptersStatus, .approved)
        XCTAssertEqual(afterDashboardToggle.chapterPack?.chapters.count, 1)

        // 4. Equal-timestamp LWW merge tie-breaker prefers locked/higher approvedCount & apply(to:) rejects stale remote
        let sameTime = Date(timeIntervalSince1970: 1_760_001_000)
        let olderTime = Date(timeIntervalSince1970: 1_760_000_000)
        var unlockedState = PublishingApprovalState()
        unlockedState.titleStatus = .approved
        var lockedState = PublishingApprovalState()
        lockedState.titleStatus = .approved
        lockedState.lockedSnapshotHash = String(repeating: "a", count: 64)
        lockedState.lockedAt = sameTime

        let a = PublishingApprovalSyncPayload(scriptID: scriptID, approvalState: unlockedState, updatedAt: sameTime)
        let b = PublishingApprovalSyncPayload(scriptID: scriptID, approvalState: lockedState, updatedAt: sameTime)
        let tied = PublishingApprovalSyncPayload.merge(local: [a], remote: [b])
        XCTAssertNotNil(tied.first?.approvalState.lockedSnapshotHash)

        var localBundle = ScriptPublishingBundle(scriptID: scriptID, updatedAt: sameTime)
        localBundle.approvalState.titleStatus = .approved
        let staleRemote = PublishingApprovalSyncPayload(
            scriptID: scriptID,
            approvalState: PublishingApprovalState(),
            selectedThumbnailCandidateID: UUID(),
            updatedAt: olderTime
        )
        staleRemote.apply(to: &localBundle)
        XCTAssertEqual(localBundle.approvalState.titleStatus, .approved)
        XCTAssertNil(localBundle.selectedThumbnailCandidateID)
    }
}

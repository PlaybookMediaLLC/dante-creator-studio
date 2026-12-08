//
//  PublishBundleExporter.swift
//  Dante for Creators
//
//  Phase 6 SHA-256 Revision Lock verification, XSS-safe standalone `approval-summary.html`
//  & Markdown dossier generator, and hardened owner-only Publish Bundle folder exporter.
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI imports),
//  Swift 5.9 / Swift 5 / Swift 6 compatible.
//

import Foundation
#if canImport(Darwin)
import Darwin
#endif

// MARK: - Revision Lock Verification

nonisolated enum RevisionLockStatus: Equatable, Hashable, Sendable {
    case unlocked
    case lockedValid(hash: String, lockedAt: Date)
    case staleModified(expectedHash: String, currentHash: String, lockedAt: Date)

    nonisolated var displayLabel: String {
        switch self {
        case .unlocked:
            return "Unlocked"
        case .lockedValid:
            return "Revision Locked"
        case .staleModified:
            return "Modified After Lock"
        }
    }

    nonisolated var isLockedValid: Bool {
        if case .lockedValid = self { return true }
        return false
    }

    nonisolated var isStale: Bool {
        if case .staleModified = self { return true }
        return false
    }
}

extension ScriptPublishingBundle {
    /// Verifies whether the persisted SHA-256 Revision Lock still matches the current script & publishing selections.
    nonisolated func verifyRevisionLock(scriptText: String, winningTitle: String) -> RevisionLockStatus {
        guard let lockedHash = approvalState.lockedSnapshotHash,
              !lockedHash.isEmpty,
              let lockedAt = approvalState.lockedAt else {
            return .unlocked
        }
        let currentHash = computeRevisionHash(scriptText: scriptText, winningTitle: winningTitle)
        if currentHash == lockedHash {
            return .lockedValid(hash: lockedHash, lockedAt: lockedAt)
        }
        return .staleModified(expectedHash: lockedHash, currentHash: currentHash, lockedAt: lockedAt)
    }

    /// Computes and stores the SHA-256 Revision Lock fingerprint for the current script & publishing bundle.
    @discardableResult
    nonisolated mutating func lockRevision(
        scriptText: String,
        winningTitle: String,
        at date: Date = Date()
    ) -> String {
        let hash = computeRevisionHash(scriptText: scriptText, winningTitle: winningTitle)
        approvalState.lockedSnapshotHash = hash
        approvalState.lockedAt = date
        return hash
    }

    /// Clears the SHA-256 Revision Lock so the creator can continue editing freely.
    nonisolated mutating func unlockRevision() {
        approvalState.lockedSnapshotHash = nil
        approvalState.lockedAt = nil
    }
}

// MARK: - Publish Bundle Export Manifest & Errors

nonisolated enum PublishBundleExportError: LocalizedError, Equatable, Sendable {
    case symlinkRejected
    case invalidDestinationDirectory
    case writeFailed(String)

    nonisolated var errorDescription: String? {
        switch self {
        case .symlinkRejected:
            return "Symbolic links are rejected for Publish Bundle export safety."
        case .invalidDestinationDirectory:
            return "Choose a valid local folder for exporting the Publish Bundle."
        case .writeFailed(let detail):
            return "Unable to write Publish Bundle: \(detail)"
        }
    }
}

nonisolated struct PublishBundleExportManifest: Codable, Equatable, Sendable {
    var schemaVersion: Int = 1
    var scriptID: UUID
    var scriptTitle: String
    var winningTitle: String
    var exportedAt: Date
    var approvedCount: Int
    var totalGates: Int
    var revisionLockStatus: String
    var currentRevisionHash: String
    var filesWritten: [String]
}

// MARK: - Exporter & Standalone Approval Summary Dossier

nonisolated enum PublishBundleExporter {
    static let maxEmbeddedThumbnailBytes = 2 * 1024 * 1024 // 2 MiB

    /// Strict HTML entity escaping for every creator, script, and AI-generated string.
    nonisolated static func escapeHTML(_ raw: String) -> String {
        var out = ""
        out.reserveCapacity(raw.count + 16)
        for scalar in raw.unicodeScalars {
            switch scalar {
            case "&": out.append("&amp;")
            case "<": out.append("&lt;")
            case ">": out.append("&gt;")
            case "\"": out.append("&quot;")
            case "'": out.append("&#39;")
            default: out.unicodeScalars.append(scalar)
            }
        }
        return out
    }

    nonisolated static func isValidJPEG(_ data: Data) -> Bool {
        guard data.count >= 3, data.count <= maxEmbeddedThumbnailBytes else { return false }
        return data[data.startIndex] == 0xFF
            && data[data.index(after: data.startIndex)] == 0xD8
            && data[data.index(data.startIndex, offsetBy: 2)] == 0xFF
    }

    nonisolated static func sanitizedFilenameComponent(_ raw: String, fallback: String = "asset") -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let mapped = raw.unicodeScalars.map { scalar -> Character in
            allowed.contains(scalar) ? Character(scalar) : "-"
        }
        let collapsed = String(mapped)
            .trimmingCharacters(in: CharacterSet(charactersIn: "-"))
        return collapsed.isEmpty ? fallback : String(collapsed.prefix(64))
    }

    /// Generates a self-contained, zero-script, CSP-locked standalone `approval-summary.html` dossier.
    nonisolated static func renderApprovalSummaryHTML(
        bundle: ScriptPublishingBundle,
        scriptTitle: String,
        scriptText: String,
        winningTitle: String,
        thumbnailJPEGData: Data? = nil,
        exportedAt: Date = Date()
    ) -> String {
        let lockStatus = bundle.verifyRevisionLock(scriptText: scriptText, winningTitle: winningTitle)
        let currentHash = bundle.computeRevisionHash(scriptText: scriptText, winningTitle: winningTitle)
        let isoFormatter = ISO8601DateFormatter()
        let exportedISO = isoFormatter.string(from: exportedAt)

        let lockBadgeClass: String
        let lockHeadline: String
        switch lockStatus {
        case .unlocked:
            lockBadgeClass = "badge-neutral"
            lockHeadline = "Unlocked (Draft)"
        case .lockedValid(let hash, let lockedAt):
            lockBadgeClass = "badge-pass"
            lockHeadline = "Revision Locked · \(String(hash.prefix(12))) · \(isoFormatter.string(from: lockedAt))"
        case .staleModified(let expected, let current, _):
            lockBadgeClass = "badge-warn"
            lockHeadline = "STALE — Content changed after lock (locked \(String(expected.prefix(12))), current \(String(current.prefix(12))))"
        }

        let gates: [(String, PublishingAssetApprovalStatus, String)] = [
            (
                "1. Thumbnail & 5-Pillar Score",
                bundle.approvalState.thumbnailStatus,
                bundle.selectedCandidate.map { cand in
                    let score = cand.evaluation.map { "\($0.compositeScore)/100 (\($0.gradeLabel))" } ?? "Not evaluated"
                    return "\(cand.label) · \(score)"
                } ?? "No thumbnail candidate selected"
            ),
            (
                "2. Winning Title & Anti-Clickbait",
                bundle.approvalState.titleStatus,
                winningTitle.isEmpty ? "No winning title set" : "\(winningTitle) (\(bundle.platformTitles.count) platform variants)"
            ),
            (
                "3. YouTube Chapters",
                bundle.approvalState.chaptersStatus,
                bundle.chapterPack.map { "\($0.chapters.count) chapters · \($0.meetsYouTubeRules ? "Meets YouTube rules" : "Needs timing check")" } ?? "Not generated"
            ),
            (
                "4. Description & Sources",
                bundle.approvalState.descriptionStatus,
                bundle.descriptionPack.map { pack in
                    let verified = pack.sourceReferences.filter(\.verifiedLocal).count
                    return "\(pack.fullDescription.count) chars · \(verified)/\(pack.sourceReferences.count) verified sources"
                } ?? "Not generated"
            ),
            (
                "5. Captions & Social Copy",
                bundle.approvalState.captionsStatus,
                "\(bundle.captionPacks.count) caption pack(s) · \(bundle.socialCaptions.count) social post(s)"
            ),
            (
                "6. Platform Format Outputs",
                bundle.approvalState.formatsStatus,
                "\(bundle.formatOutputs.count) converted output(s)"
            ),
            (
                "7. Copyright Preflight",
                bundle.approvalState.copyrightStatus,
                bundle.copyrightAudit.map { "\($0.overallSeverity.displayLabel) · \($0.unverifiedAssetCount) unverified asset(s)" } ?? "Not run"
            ),
            (
                "8. Brand Consistency Audit",
                bundle.approvalState.brandStatus,
                bundle.brandAudit.map { "\($0.brandKitName) · \($0.scores.overallScore)/100" } ?? "Not run"
            )
        ]

        var html = """
        <!DOCTYPE html>
        <html lang="en">
        <head>
        <meta charset="utf-8">
        <meta name="viewport" content="width=device-width, initial-scale=1">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; img-src data:; style-src 'unsafe-inline';">
        <title>Publish Approval Dossier — \(escapeHTML(scriptTitle))</title>
        <style>
          :root { color-scheme: dark light; }
          body { font-family: -apple-system, BlinkMacSystemFont, "SF Pro Text", system-ui, sans-serif; margin: 0; padding: 32px; background: #0b1120; color: #f8fafc; line-height: 1.5; }
          .wrap { max-width: 960px; margin: 0 auto; }
          h1 { margin: 0 0 8px; font-size: 26px; }
          h2 { margin: 28px 0 12px; font-size: 17px; color: #38bdf8; border-bottom: 1px solid #1e293b; padding-bottom: 6px; }
          .meta { color: #94a3b8; font-size: 13px; margin-bottom: 18px; }
          .badge { display: inline-block; padding: 4px 10px; border-radius: 999px; font-size: 12px; font-weight: 600; }
          .badge-pass { background: #064e3b; color: #6ee7b7; }
          .badge-warn { background: #78350f; color: #fcd34d; }
          .badge-neutral { background: #1e293b; color: #cbd5e1; }
          .grid { display: grid; grid-template-columns: repeat(auto-fit, minmax(260px, 1fr)); gap: 12px; }
          .card { background: #111827; border: 1px solid #1f2937; border-radius: 10px; padding: 14px; }
          .card-title { font-weight: 600; font-size: 14px; margin-bottom: 6px; }
          .card-sub { color: #cbd5e1; font-size: 13px; }
          pre { background: #0f172a; border: 1px solid #1e293b; border-radius: 8px; padding: 12px; overflow-x: auto; white-space: pre-wrap; font-size: 12px; color: #e2e8f0; }
          .thumb { max-width: 480px; width: 100%; border-radius: 10px; border: 1px solid #334155; display: block; margin-top: 8px; }
          .disclaimer { background: #451a03; border: 1px solid #b45309; color: #fef3c7; border-radius: 8px; padding: 12px; font-size: 13px; }
        </style>
        </head>
        <body>
        <div class="wrap">
          <h1>Publish Approval Dossier: \(escapeHTML(scriptTitle))</h1>
          <div class="meta">
            Exported: \(escapeHTML(exportedISO)) · Approved Gates: \(bundle.approvalState.approvedCount)/\(bundle.approvalState.totalGates) · SHA-256: <code>\(escapeHTML(String(currentHash.prefix(16))))</code>
          </div>
          <div><span class="badge \(lockBadgeClass)">\(escapeHTML(lockHeadline))</span></div>
        """

        if let thumbData = thumbnailJPEGData, isValidJPEG(thumbData) {
            let b64 = thumbData.base64EncodedString()
            html += """
              <h2>Winning Thumbnail</h2>
              <img class="thumb" src="data:image/jpeg;base64,\(b64)" alt="Winning Thumbnail Preview">
            """
        }

        html += "<h2>Publishing Readiness Gates (\(bundle.approvalState.approvedCount)/\(bundle.approvalState.totalGates) Approved)</h2><div class=\"grid\">"
        for (title, status, detail) in gates {
            let badgeCls: String
            switch status {
            case .approved:    badgeCls = "badge-pass"
            case .needsReview: badgeCls = "badge-warn"
            case .draft:       badgeCls = "badge-neutral"
            }
            html += """
            <div class="card">
              <div class="card-title">\(escapeHTML(title))</div>
              <div style="margin-bottom:6px;"><span class="badge \(badgeCls)">\(escapeHTML(status.displayLabel))</span></div>
              <div class="card-sub">\(escapeHTML(detail))</div>
            </div>
            """
        }
        html += "</div>"

        if !winningTitle.isEmpty || !bundle.platformTitles.isEmpty {
            html += "<h2>Titles</h2>"
            if !winningTitle.isEmpty {
                html += "<p><strong>Winning Title:</strong> \(escapeHTML(winningTitle))</p>"
            }
            if !bundle.platformTitles.isEmpty {
                html += "<ul>"
                for variant in bundle.platformTitles {
                    html += "<li><strong>\(escapeHTML(variant.platform.displayName)):</strong> \(escapeHTML(variant.title)) <em>(\(escapeHTML(variant.clickbaitRisk.displayLabel)))</em></li>"
                }
                html += "</ul>"
            }
        }

        if let chapters = bundle.chapterPack, !chapters.formattedCopyBlock.isEmpty {
            html += "<h2>YouTube Chapters</h2><pre>\(escapeHTML(chapters.formattedCopyBlock))</pre>"
        }

        if let desc = bundle.descriptionPack {
            html += "<h2>Description &amp; Sources</h2><pre>\(escapeHTML(desc.fullDescription))</pre>"
            if !desc.sourceReferences.isEmpty {
                html += "<ul>"
                for ref in desc.sourceReferences {
                    let badge = ref.verifiedLocal ? "Verified in Script" : "Unverified AI Suggestion"
                    html += "<li><strong>\(escapeHTML(ref.label)):</strong> <code>\(escapeHTML(ref.urlString))</code> [\(escapeHTML(badge))]</li>"
                }
                html += "</ul>"
            }
        }

        if let copyright = bundle.copyrightAudit {
            html += """
            <h2>Copyright Provenance Preflight (\(escapeHTML(copyright.overallSeverity.displayLabel)))</h2>
            <div class="disclaimer">\(escapeHTML(CopyrightAuditReport.mandatoryNonLegalDisclaimer))</div>
            """
            if !copyright.findings.isEmpty {
                html += "<ul>"
                for finding in copyright.findings {
                    html += "<li><strong>[\(escapeHTML(finding.severity.displayLabel.uppercased()))] \(escapeHTML(finding.category)):</strong> \(escapeHTML(finding.summary)) — <em>\(escapeHTML(finding.recommendedAction))</em></li>"
                }
                html += "</ul>"
            }
        }

        if let brand = bundle.brandAudit {
            html += """
            <h2>Brand Consistency Audit (\(escapeHTML(brand.brandKitName)) · \(brand.scores.overallScore)/100)</h2>
            <p>Typography: \(brand.scores.typographyScore) · Color Harmony: \(brand.scores.colorHarmonyScore) · Layout Hierarchy: \(brand.scores.layoutHierarchyScore) · Visual Identity: \(brand.scores.visualIdentityScore)</p>
            """
        }

        let trimmedNotes = bundle.approvalState.reviewerNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedNotes.isEmpty {
            html += "<h2>Reviewer Notes</h2><pre>\(escapeHTML(trimmedNotes))</pre>"
        }

        html += "</div></body></html>\n"
        return html
    }

    /// Generates a plain-text Markdown summary suitable for iOS `ShareLink` or clipboard handoff.
    nonisolated static func renderApprovalSummaryMarkdown(
        bundle: ScriptPublishingBundle,
        scriptTitle: String,
        scriptText: String,
        winningTitle: String
    ) -> String {
        let lockStatus = bundle.verifyRevisionLock(scriptText: scriptText, winningTitle: winningTitle)
        let hash = bundle.computeRevisionHash(scriptText: scriptText, winningTitle: winningTitle)
        var lines: [String] = [
            "# Publish Approval Summary — \(scriptTitle)",
            "",
            "- **Approved Gates:** \(bundle.approvalState.approvedCount)/\(bundle.approvalState.totalGates)",
            "- **Revision Lock:** \(lockStatus.displayLabel) (`\(String(hash.prefix(16)))`)",
            "- **Winning Title:** \(winningTitle.isEmpty ? "Unset" : winningTitle)",
            "- **Thumbnail:** \(bundle.approvalState.thumbnailStatus.displayLabel)",
            "- **Title:** \(bundle.approvalState.titleStatus.displayLabel)",
            "- **Chapters:** \(bundle.approvalState.chaptersStatus.displayLabel)",
            "- **Description:** \(bundle.approvalState.descriptionStatus.displayLabel)",
            "- **Captions & Social:** \(bundle.approvalState.captionsStatus.displayLabel)",
            "- **Formats:** \(bundle.approvalState.formatsStatus.displayLabel)",
            "- **Copyright Preflight:** \(bundle.approvalState.copyrightStatus.displayLabel)",
            "- **Brand Audit:** \(bundle.approvalState.brandStatus.displayLabel)"
        ]
        if let chapters = bundle.chapterPack, !chapters.formattedCopyBlock.isEmpty {
            lines.append(contentsOf: ["", "## YouTube Chapters", "", chapters.formattedCopyBlock])
        }
        if let desc = bundle.descriptionPack, !desc.fullDescription.isEmpty {
            lines.append(contentsOf: ["", "## Description", "", desc.fullDescription])
        }
        if bundle.copyrightAudit != nil {
            lines.append(contentsOf: ["", "> \(CopyrightAuditReport.mandatoryNonLegalDisclaimer)"])
        }
        let notes = bundle.approvalState.reviewerNotes.trimmingCharacters(in: .whitespacesAndNewlines)
        if !notes.isEmpty {
            lines.append(contentsOf: ["", "## Reviewer Notes", "", notes])
        }
        return lines.joined(separator: "\n") + "\n"
    }

    /// Exports all publishing assets + `approval-summary.html` + `approval-manifest.json`
    /// into a destination folder using hardened symlink-refusing atomic owner-only file writes.
    @discardableResult
    nonisolated static func exportBundleFolder(
        bundle: ScriptPublishingBundle,
        scriptTitle: String,
        scriptText: String,
        winningTitle: String,
        thumbnailJPEGData: Data? = nil,
        destinationFolderURL: URL,
        exportedAt: Date = Date()
    ) throws -> PublishBundleExportManifest {
        let didAccess = destinationFolderURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess { destinationFolderURL.stopAccessingSecurityScopedResource() }
        }
        guard destinationFolderURL.isFileURL else {
            throw PublishBundleExportError.invalidDestinationDirectory
        }
        try assertNotSymlink(destinationFolderURL)
        try assertNoSymlinkAncestors(for: destinationFolderURL)

        let fm = FileManager.default
        do {
            try fm.createDirectory(at: destinationFolderURL, withIntermediateDirectories: true)
        } catch {
            throw PublishBundleExportError.writeFailed(error.localizedDescription)
        }
        try assertNotSymlink(destinationFolderURL)

        var filesWritten: [String] = []

        func writeFile(named filename: String, data: Data) throws {
            let target = destinationFolderURL.appendingPathComponent(filename, isDirectory: false)
            try assertNotSymlink(target)
            do {
                try HardenedAIPersistenceIO.writeAtomicOwnerOnly(data: data, to: target)
            } catch let err as POSIXError where err.code == .ELOOP {
                throw PublishBundleExportError.symlinkRejected
            } catch {
                throw PublishBundleExportError.writeFailed("\(filename): \(error.localizedDescription)")
            }
            filesWritten.append(filename)
        }

        // 1. Standalone XSS-safe approval-summary.html
        let html = renderApprovalSummaryHTML(
            bundle: bundle,
            scriptTitle: scriptTitle,
            scriptText: scriptText,
            winningTitle: winningTitle,
            thumbnailJPEGData: thumbnailJPEGData,
            exportedAt: exportedAt
        )
        try writeFile(named: "approval-summary.html", data: Data(html.utf8))

        // 2. Winning Thumbnail (validated JPEG <= 2 MiB only)
        if let thumbData = thumbnailJPEGData, isValidJPEG(thumbData) {
            try writeFile(named: "winning-thumbnail.jpg", data: thumbData)
        }

        // 3. Titles
        if !winningTitle.isEmpty || !bundle.platformTitles.isEmpty {
            var lines: [String] = []
            if !winningTitle.isEmpty {
                lines.append("Winning Title: \(winningTitle)")
                lines.append("")
            }
            for variant in bundle.platformTitles {
                lines.append("[\(variant.platform.displayName)] \(variant.title) (\(variant.clickbaitRisk.displayLabel))")
            }
            try writeFile(named: "titles.txt", data: Data((lines.joined(separator: "\n") + "\n").utf8))
        }

        // 4. YouTube Chapters
        if let chapters = bundle.chapterPack, !chapters.formattedCopyBlock.isEmpty {
            try writeFile(named: "chapters.txt", data: Data((chapters.formattedCopyBlock + "\n").utf8))
        }

        // 5. Description & Source References
        if let desc = bundle.descriptionPack {
            var blocks = [desc.fullDescription]
            if !desc.sourceReferences.isEmpty {
                blocks.append("\nSources:")
                for ref in desc.sourceReferences {
                    blocks.append("- \(ref.label): \(ref.urlString) [\(ref.verifiedLocal ? "Verified" : "Unverified")]")
                }
            }
            try writeFile(named: "description.txt", data: Data((blocks.joined(separator: "\n") + "\n").utf8))
        }

        // 6. Localized Captions (.srt & .vtt) with deduplicated locale slugs
        var usedLocaleSlugs: [String: Int] = [:]
        for pack in bundle.captionPacks {
            let baseSlug = sanitizedFilenameComponent(pack.localeIdentifier, fallback: "en")
            let count = (usedLocaleSlugs[baseSlug] ?? 0) + 1
            usedLocaleSlugs[baseSlug] = count
            let uniqueSlug = count == 1 ? baseSlug : "\(baseSlug)-\(count)"
            if !pack.srtContent.isEmpty {
                try writeFile(named: "captions-\(uniqueSlug).srt", data: Data(pack.srtContent.utf8))
            }
            if !pack.vttContent.isEmpty {
                try writeFile(named: "captions-\(uniqueSlug).vtt", data: Data(pack.vttContent.utf8))
            }
        }

        // 7. Social Captions
        if !bundle.socialCaptions.isEmpty {
            let socialBody = bundle.socialCaptions.map { post in
                var parts = ["[\(post.platform.displayName)]", post.caption]
                if !post.hashtags.isEmpty { parts.append(post.hashtags.joined(separator: " ")) }
                if !post.callToAction.isEmpty { parts.append("CTA: \(post.callToAction)") }
                return parts.joined(separator: "\n")
            }.joined(separator: "\n\n---\n\n") + "\n"
            try writeFile(named: "social-captions.txt", data: Data(socialBody.utf8))
        }

        // 8. Copyright Preflight JSON
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        if let copyright = bundle.copyrightAudit {
            let data = try encoder.encode(copyright)
            try writeFile(named: "copyright-preflight.json", data: data)
        }

        // 9. Brand Consistency Audit JSON
        if let brand = bundle.brandAudit {
            let data = try encoder.encode(brand)
            try writeFile(named: "brand-audit.json", data: data)
        }

        // 10. Approval Manifest JSON (written last with complete filesWritten list)
        let lockStatus = bundle.verifyRevisionLock(scriptText: scriptText, winningTitle: winningTitle)
        let currentHash = bundle.computeRevisionHash(scriptText: scriptText, winningTitle: winningTitle)
        var manifestFiles = filesWritten
        manifestFiles.append("approval-manifest.json")
        let manifest = PublishBundleExportManifest(
            scriptID: bundle.scriptID,
            scriptTitle: scriptTitle,
            winningTitle: winningTitle,
            exportedAt: exportedAt,
            approvedCount: bundle.approvalState.approvedCount,
            totalGates: bundle.approvalState.totalGates,
            revisionLockStatus: lockStatus.displayLabel,
            currentRevisionHash: currentHash,
            filesWritten: manifestFiles
        )
        let manifestData = try encoder.encode(manifest)
        try writeFile(named: "approval-manifest.json", data: manifestData)

        return manifest
    }

    nonisolated static func assertNotSymlink(_ url: URL) throws {
        #if canImport(Darwin)
        var st = stat()
        if lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFLNK {
            throw PublishBundleExportError.symlinkRejected
        }
        #endif
    }

    /// Walks up to the immediate parent and existing user-path ancestors so `createDirectory`
    /// cannot traverse a symlinked destination parent directory (while respecting OS system aliases like `/var -> /private/var`).
    nonisolated static func assertNoSymlinkAncestors(for destinationFolderURL: URL) throws {
        let parent = destinationFolderURL.deletingLastPathComponent()
        try assertNotSymlink(parent)
        let grandParent = parent.deletingLastPathComponent()
        if grandParent.path != "/" && grandParent.path != "/var" && grandParent.path != "/tmp" {
            try assertNotSymlink(grandParent)
        }
    }
}

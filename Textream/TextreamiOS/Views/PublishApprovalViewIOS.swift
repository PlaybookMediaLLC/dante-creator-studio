//
//  PublishApprovalViewIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Phase 6 Unified Publish Approval Dashboard parity on iOS & iPadOS:
//  - All 8 publishing gates with atomic per-gate approval controls
//  - SHA-256 Revision Lock + stale-modification banner
//  - Reviewer Notes + native ShareLink export of Markdown / standalone approval-summary.html
//  - Entitlement-safe private CloudKit approval sync (zero API keys synced per `INV-17`)
//

import SwiftUI
import UIKit

struct PublishApprovalViewIOS: View {
    @Environment(\.colorScheme) private var colorScheme

    let scriptID: UUID
    let scriptTitle: String
    let scriptText: String
    let workingTitle: String
    let winningThumbnailAssetID: String?
    let thumbnailStore: ScriptThumbnailStore
    var refreshRevision: Int = 0
    var onOpenPublishPack: (() -> Void)? = nil
    var onOpenFormatsAndAudits: (() -> Void)? = nil

    @State private var bundle: ScriptPublishingBundle
    @State private var thumbnailImage: UIImage?
    @State private var reviewerNotesDraft = ""
    @State private var statusBanner: String?
    @State private var isSyncingCloud = false
    @State private var persistTask: Task<Void, Never>?
    @State private var syncTask: Task<Void, Never>?

    private let bundleStore: PublishingBundleStore
    private let studioAssetStore: ScriptThumbnailStore
    #if canImport(CloudKit)
    private let cloudSyncService = AISyncCloudKitService()
    #endif

    init(
        scriptID: UUID,
        scriptTitle: String,
        scriptText: String,
        workingTitle: String,
        winningThumbnailAssetID: String?,
        thumbnailStore: ScriptThumbnailStore,
        refreshRevision: Int = 0,
        onOpenPublishPack: (() -> Void)? = nil,
        onOpenFormatsAndAudits: (() -> Void)? = nil
    ) {
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.winningThumbnailAssetID = winningThumbnailAssetID
        self.thumbnailStore = thumbnailStore
        self.refreshRevision = refreshRevision
        self.onOpenPublishPack = onOpenPublishPack
        self.onOpenFormatsAndAudits = onOpenFormatsAndAudits
        self._bundle = State(initialValue: ScriptPublishingBundle(scriptID: scriptID))
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
        self.studioAssetStore = CreatorReferenceAssetStore.makeIsolatedStudioAssetStore(
            alongsideThumbnailStore: thumbnailStore
        )
    }

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    private var lockStatus: RevisionLockStatus {
        bundle.verifyRevisionLock(scriptText: scriptText, winningTitle: workingTitle)
    }

    private var markdownSummary: String {
        PublishBundleExporter.renderApprovalSummaryMarkdown(
            bundle: bundle,
            scriptTitle: scriptTitle,
            scriptText: scriptText,
            winningTitle: workingTitle
        )
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                headerCard

                if let statusBanner {
                    Text(statusBanner)
                        .font(.caption)
                        .foregroundStyle(palette.statusSuccess)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10))
                }

                gateRow(
                    title: "1. Thumbnail & 5-Pillar Score",
                    detail: bundle.selectedCandidate.map { cand in
                        let score = cand.evaluation.map { "\($0.compositeScore)/100" } ?? "Unscored"
                        return "\(cand.label) · \(score)"
                    } ?? (winningThumbnailAssetID != nil ? "Custom thumbnail attached" : "No thumbnail selected"),
                    status: binding(\.thumbnailStatus),
                    previewImage: thumbnailImage
                )

                gateRow(
                    title: "2. Winning Title & Anti-Clickbait",
                    detail: workingTitle.isEmpty
                        ? "No winning title set"
                        : "\(workingTitle) (\(bundle.platformTitles.count) variants)",
                    status: binding(\.titleStatus)
                )

                gateRow(
                    title: "3. YouTube Chapters",
                    detail: bundle.chapterPack.map { "\($0.chapters.count) chapters · \($0.meetsYouTubeRules ? "Valid" : "Needs review")" } ?? "Not generated",
                    status: binding(\.chaptersStatus)
                )

                gateRow(
                    title: "4. Description & Sources",
                    detail: bundle.descriptionPack.map { "\($0.fullDescription.count) chars · \($0.sourceReferences.filter(\.verifiedLocal).count)/\($0.sourceReferences.count) verified" } ?? "Not generated",
                    status: binding(\.descriptionStatus)
                )

                gateRow(
                    title: "5. Captions & Social Copy",
                    detail: "\(bundle.captionPacks.count) caption pack(s) · \(bundle.socialCaptions.count) social post(s)",
                    status: binding(\.captionsStatus)
                )

                gateRow(
                    title: "6. Platform Format Outputs",
                    detail: "\(bundle.formatOutputs.count) converted export(s)",
                    status: binding(\.formatsStatus)
                )

                gateRow(
                    title: "7. Copyright Preflight",
                    detail: (bundle.copyrightAudit.map { "\($0.overallSeverity.displayLabel) · \($0.unverifiedAssetCount) unverified" } ?? "Not run")
                        + "\n\(CopyrightAuditReport.mandatoryNonLegalDisclaimer)",
                    status: binding(\.copyrightStatus)
                )

                gateRow(
                    title: "8. Brand Consistency Audit",
                    detail: bundle.brandAudit.map { "\($0.brandKitName) · \($0.scores.overallScore)/100" } ?? "Not run",
                    status: binding(\.brandStatus)
                )

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Reviewer Notes")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        DanteIOSButton("Save Notes", icon: "checkmark", style: .secondary, compact: true, palette: palette) {
                            saveReviewerNotes()
                        }
                    }
                    TextEditor(text: $reviewerNotesDraft)
                        .font(.caption)
                        .scrollContentBackground(.hidden)
                        .foregroundStyle(palette.textPrimary)
                        .frame(minHeight: 72)
                        .padding(6)
                        .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
                .padding(12)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
            }
            .padding(16)
        }
        .background(palette.canvasBackground)
        .task(id: "\(scriptID.uuidString)-\(winningThumbnailAssetID ?? "none")-\(refreshRevision)") {
            await loadState()
        }
        .onDisappear {
            syncTask?.cancel()
            syncTask = nil
        }
        .accessibilityIdentifier("iosPublishApprovalView")
    }

    private var headerCard: some View {
        let allApproved = bundle.approvalState.approvedCount == bundle.approvalState.totalGates
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Publish Readiness: \(bundle.approvalState.approvedCount)/\(bundle.approvalState.totalGates)")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    DanteIOSStatusPill(
                        label: lockStatus.displayLabel,
                        color: lockStatus.isStale ? palette.statusWarningText : (lockStatus.isLockedValid ? palette.statusSuccess : palette.textSecondary)
                    )
                }
                Spacer()
                DanteIOSButton(
                    lockStatus.isLockedValid ? "Unlock" : (lockStatus.isStale ? "Re-Lock" : "Lock"),
                    icon: lockStatus.isLockedValid ? "lock.open" : "lock.fill",
                    style: .primary,
                    compact: true,
                    palette: palette
                ) {
                    toggleRevisionLock()
                }
                .accessibilityIdentifier("iosApprovalRevisionLockButton")
            }

            if lockStatus.isStale {
                Text("Script or publishing selections changed since the last lock — re-review and re-lock before upload.")
                    .font(.caption2)
                    .foregroundStyle(palette.statusWarningText)
            }

            DanteIOSThinProgressBar(
                progress: bundle.approvalState.totalGates > 0
                    ? Double(bundle.approvalState.approvedCount) / Double(bundle.approvalState.totalGates)
                    : 0,
                tint: allApproved ? palette.statusSuccess : palette.accent,
                palette: palette,
                height: 5
            )
            .accessibilityLabel("Publish readiness")

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    shareSummaryButton
                    if let onOpenPublishPack {
                        DanteIOSButton("Publish Pack", style: .secondary, compact: true, palette: palette, action: onOpenPublishPack)
                    }
                    if let onOpenFormatsAndAudits {
                        DanteIOSButton("Audits", style: .secondary, compact: true, palette: palette, action: onOpenFormatsAndAudits)
                    }
                    cloudSyncApprovalButton
                }

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 8) {
                        shareSummaryButton
                        if let onOpenPublishPack {
                            DanteIOSButton("Publish Pack", style: .secondary, compact: true, palette: palette, action: onOpenPublishPack)
                        }
                    }
                    HStack(spacing: 8) {
                        if let onOpenFormatsAndAudits {
                            DanteIOSButton("Audits", style: .secondary, compact: true, palette: palette, action: onOpenFormatsAndAudits)
                        }
                        cloudSyncApprovalButton
                    }
                }
            }
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
    }

    private var shareSummaryButton: some View {
        ShareLink(item: markdownSummary) {
            HStack(spacing: 5) {
                Image(systemName: "square.and.arrow.up")
                    .font(.footnote.weight(.semibold))
                    .accessibilityHidden(true)
                Text("Share")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(palette.textPrimary)
            .padding(.horizontal, 12)
            .frame(minHeight: 38)
            .background(palette.isDark ? palette.elevatedSurface : palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    @ViewBuilder
    private var cloudSyncApprovalButton: some View {
        #if canImport(CloudKit)
        if CloudKitScriptSyncTransport.hasCloudKitEntitlement() {
            DanteIOSButton(
                "",
                icon: isSyncingCloud ? "arrow.triangle.2.circlepath.icloud" : "icloud.and.arrow.up",
                style: .secondary,
                compact: true,
                isDisabled: isSyncingCloud,
                accessibilityLabel: "Sync approval state to iCloud",
                palette: palette
            ) {
                syncApprovalToICloud()
            }
        }
        #endif
    }

    private func gateRow(
        title: String,
        detail: String,
        status: Binding<PublishingAssetApprovalStatus>,
        previewImage: UIImage? = nil
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                if let previewImage {
                    Image(uiImage: previewImage)
                        .resizable()
                        .aspectRatio(16 / 9, contentMode: .fill)
                        .frame(width: 72, height: 40)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(detail)
                        .font(.caption2)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(3)
                }
            }
            Picker("Status", selection: status) {
                ForEach(PublishingAssetApprovalStatus.allCases, id: \.self) { option in
                    Text(option.displayLabel).tag(option)
                }
            }
            .pickerStyle(.segmented)
        }
        .padding(10)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(status.wrappedValue == .approved ? palette.statusSuccess.opacity(0.32) : palette.borderSubtle, lineWidth: 1)
        )
    }

    private func binding(_ keyPath: WritableKeyPath<PublishingApprovalState, PublishingAssetApprovalStatus>) -> Binding<PublishingAssetApprovalStatus> {
        Binding(
            get: { bundle.approvalState[keyPath: keyPath] },
            set: { newValue in
                bundle.approvalState[keyPath: keyPath] = newValue
                persistApprovalState(bundle.approvalState)
            }
        )
    }

    private func loadState() async {
        let sID = scriptID
        let loaded = await bundleStore.load(scriptID: sID, forceDiskRead: true)
        var thumbData: Data? = nil
        if let winningID = winningThumbnailAssetID {
            thumbData = await thumbnailStore.storedData(forAssetID: winningID)
        }
        if thumbData == nil, let candID = loaded.selectedCandidate?.assetID {
            thumbData = await studioAssetStore.storedData(forAssetID: candID)
            if thumbData == nil {
                thumbData = await thumbnailStore.storedData(forAssetID: candID)
            }
        }
        guard !Task.isCancelled else { return }
        await MainActor.run {
            guard scriptID == sID else { return }
            bundle = loaded
            reviewerNotesDraft = loaded.approvalState.reviewerNotes
            thumbnailImage = thumbData.flatMap { UIImage(data: $0) }
        }
    }

    private func persistApprovalState(_ newState: PublishingApprovalState) {
        let sID = scriptID
        let now = Date()
        bundle.updatedAt = now
        persistTask?.cancel()
        persistTask = Task {
            guard !Task.isCancelled else { return }
            let saved = try? await bundleStore.update(scriptID: sID) { b in
                b.approvalState = newState
            }
            if let saved {
                await MainActor.run {
                    guard scriptID == sID else { return }
                    bundle.updatedAt = saved.updatedAt
                }
            }
        }
    }

    private func saveReviewerNotes() {
        bundle.approvalState.reviewerNotes = String(reviewerNotesDraft.prefix(4_000))
        persistApprovalState(bundle.approvalState)
        statusBanner = "Reviewer notes saved."
    }

    private func toggleRevisionLock() {
        if lockStatus.isLockedValid {
            bundle.unlockRevision()
            statusBanner = "Revision unlocked."
        } else {
            let hash = bundle.lockRevision(scriptText: scriptText, winningTitle: workingTitle)
            statusBanner = "Revision locked (\(String(hash.prefix(12))))."
        }
        persistApprovalState(bundle.approvalState)
    }

    #if canImport(CloudKit)
    private func syncApprovalToICloud() {
        guard !isSyncingCloud else { return }
        let localPayload = PublishingApprovalSyncPayload(from: bundle)
        let sID = scriptID
        isSyncingCloud = true
        syncTask?.cancel()
        syncTask = Task {
            // Pull & merge FIRST so stale local drafts never overwrite newer remote approvals!
            let merged = await cloudSyncService.pullAndMergeApproval(local: localPayload)
            guard !Task.isCancelled else { return }
            if merged != localPayload {
                let updated = try? await bundleStore.update(scriptID: sID) { b in
                    merged.apply(to: &b)
                }
                await MainActor.run {
                    guard scriptID == sID else { return }
                    if let updated {
                        bundle = updated
                        reviewerNotesDraft = updated.approvalState.reviewerNotes
                    }
                    isSyncingCloud = false
                    syncTask = nil
                    statusBanner = "Merged newer iCloud approval state."
                }
            } else {
                let pushed = await cloudSyncService.pushApproval(localPayload)
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard scriptID == sID else { return }
                    isSyncingCloud = false
                    syncTask = nil
                    statusBanner = pushed ? "Approval synced to iCloud." : "Saved locally (iCloud unavailable)."
                }
            }
        }
    }
    #endif
}

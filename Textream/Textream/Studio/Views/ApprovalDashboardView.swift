//
//  ApprovalDashboardView.swift
//  Dante for Creators (macOS)
//
//  Phase 6 Unified Publish Approval Dashboard (Primary Home: Review stage `⌘4`, `AGENTS.md §6.1`):
//  - Displays all 8 publishing readiness gates in one consolidated place
//  - Atomic per-gate approval controls (`Draft | Needs Review | Approved`) via `PublishingBundleStore.update`
//  - SHA-256 Revision Lock with automatic stale-modification detection
//  - Reviewer Notes, Copy Markdown Summary, and hardened Publish Bundle folder export (`approval-summary.html` + assets)
//  - Entitlement-safe private CloudKit approval sync (zero API keys/secrets per `INV-17`)
//

import AppKit
import SwiftUI

struct ApprovalDashboardView: View {
    let scriptID: UUID
    let scriptTitle: String
    let scriptText: String
    let workingTitle: String
    let winningThumbnailAssetID: String?
    let thumbnailStore: ScriptThumbnailStore
    let palette: DantePalette
    var refreshRevision: Int = 0
    var onOpenThumbnailStudio: (() -> Void)? = nil
    var onOpenTitleGenerator: (() -> Void)? = nil
    var onOpenPublishPack: (() -> Void)? = nil
    var onOpenFormatsAndAudits: (() -> Void)? = nil

    @State private var bundle: ScriptPublishingBundle
    @State private var thumbnailPreviewImage: NSImage?
    @State private var thumbnailJPEGData: Data?
    @State private var reviewerNotesDraft = ""
    @State private var isExporting = false
    @State private var isSyncingCloud = false
    @State private var statusBanner: String?
    @State private var errorBanner: String?
    @State private var persistTask: Task<Void, Never>?
    @State private var syncTask: Task<Void, Never>?

    private let hasPreviewBundle: Bool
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
        palette: DantePalette,
        refreshRevision: Int = 0,
        initialPreviewBundle: ScriptPublishingBundle? = nil,
        initialPreviewThumbnailImage: NSImage? = nil,
        onOpenThumbnailStudio: (() -> Void)? = nil,
        onOpenTitleGenerator: (() -> Void)? = nil,
        onOpenPublishPack: (() -> Void)? = nil,
        onOpenFormatsAndAudits: (() -> Void)? = nil
    ) {
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.scriptText = scriptText
        self.workingTitle = workingTitle
        self.winningThumbnailAssetID = winningThumbnailAssetID
        self.thumbnailStore = thumbnailStore
        self.palette = palette
        self.refreshRevision = refreshRevision
        self.hasPreviewBundle = initialPreviewBundle != nil
        self.onOpenThumbnailStudio = onOpenThumbnailStudio
        self.onOpenTitleGenerator = onOpenTitleGenerator
        self.onOpenPublishPack = onOpenPublishPack
        self.onOpenFormatsAndAudits = onOpenFormatsAndAudits
        let seeded = initialPreviewBundle ?? ScriptPublishingBundle(scriptID: scriptID)
        self._bundle = State(initialValue: seeded)
        self._reviewerNotesDraft = State(initialValue: seeded.approvalState.reviewerNotes)
        self._thumbnailPreviewImage = State(initialValue: initialPreviewThumbnailImage)
        self.bundleStore = PublishingBundleStore(
            directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: thumbnailStore)
        )
        self.studioAssetStore = CreatorReferenceAssetStore.makeIsolatedStudioAssetStore(
            alongsideThumbnailStore: thumbnailStore
        )
    }

    private var lockStatus: RevisionLockStatus {
        bundle.verifyRevisionLock(scriptText: scriptText, winningTitle: workingTitle)
    }

    private var currentHashPrefix: String {
        String(bundle.computeRevisionHash(scriptText: scriptText, winningTitle: workingTitle).prefix(12))
    }

    var body: some View {
        VStack(spacing: 0) {
            readinessHeaderCard
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(palette.surface)

            Divider().overlay(palette.borderSubtle)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if let statusBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundStyle(palette.statusSuccess)
                            Text(statusBanner)
                                .font(.caption)
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Button("Dismiss") { self.statusBanner = nil }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                    }

                    if let errorBanner {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(palette.statusWarning)
                            Text(errorBanner)
                                .font(.caption)
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Button("Dismiss") { self.errorBanner = nil }
                                .buttonStyle(.plain)
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.statusWarning.opacity(0.6), lineWidth: 1))
                    }

                    VStack(spacing: 12) {
                        HStack(alignment: .top, spacing: 12) {
                            thumbnailGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                            titleGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        HStack(alignment: .top, spacing: 12) {
                            chaptersGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                            descriptionGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        HStack(alignment: .top, spacing: 12) {
                            captionsGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                            formatsGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                        HStack(alignment: .top, spacing: 12) {
                            copyrightGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                            brandGateCard.frame(maxWidth: .infinity, alignment: .topLeading)
                        }
                    }

                    reviewerNotesCard
                }
                .padding(20)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvasBackground)
        .task(id: "\(scriptID.uuidString)-\(winningThumbnailAssetID ?? "none")-\(refreshRevision)") {
            if !hasPreviewBundle { await loadBundleAndPreview() }
        }
        .onDisappear {
            syncTask?.cancel()
            syncTask = nil
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Publish Approval Dashboard")
        .accessibilityIdentifier("macApprovalDashboardView")
    }

    // MARK: - Top Readiness & Revision Lock Bar

    private var readinessHeaderCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 10) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text("Publish Readiness: \(bundle.approvalState.approvedCount)/\(bundle.approvalState.totalGates) Approved")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        lockStatusPill
                    }
                    Text("SHA-256 fingerprint: \(currentHashPrefix) · All 8 publishing assets reviewed in one place before upload.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()

                DanteStudioButton(
                    {
                        switch lockStatus {
                        case .unlocked:      return "Lock Revision"
                        case .lockedValid:   return "Unlock Revision"
                        case .staleModified: return "Re-Lock Revision"
                        }
                    }(),
                    icon: {
                        switch lockStatus {
                        case .unlocked:      return "lock.fill"
                        case .lockedValid:   return "lock.open"
                        case .staleModified: return "lock.rotation"
                        }
                    }(),
                    style: .secondary,
                    compact: true,
                    palette: palette
                ) {
                    toggleRevisionLock()
                }
                .accessibilityIdentifier("macApprovalRevisionLockButton")

                DanteStudioButton(
                    "Copy Summary",
                    icon: "doc.on.doc",
                    style: .secondary,
                    compact: true,
                    palette: palette
                ) {
                    copyMarkdownSummary()
                }

                DanteStudioButton(
                    isExporting ? "Exporting…" : "Export Publish Bundle…",
                    icon: "square.and.arrow.up",
                    style: .primary,
                    compact: true,
                    isDisabled: isExporting,
                    palette: palette
                ) {
                    exportPublishBundle()
                }
                .accessibilityIdentifier("macApprovalExportBundleButton")
            }

            if case .staleModified = lockStatus {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(palette.statusWarning)
                    Text("Script text or publishing selections changed after the last Revision Lock. Re-check affected gates and re-lock before publishing.")
                        .font(.caption)
                        .foregroundStyle(palette.textPrimary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.statusWarning.opacity(0.14), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            }

            HStack(spacing: 12) {
                DanteStudioThinProgressBar(
                    progress: Double(bundle.approvalState.approvedCount) / Double(max(1, bundle.approvalState.totalGates)),
                    tint: bundle.approvalState.approvedCount == bundle.approvalState.totalGates ? palette.statusSuccess : palette.accent,
                    palette: palette,
                    height: 5.5
                )

                #if canImport(CloudKit)
                if CloudKitScriptSyncTransport.hasCloudKitEntitlement() {
                    DanteStudioButton(
                        isSyncingCloud ? "Syncing…" : "Sync iCloud Approval",
                        icon: "icloud.and.arrow.up",
                        style: .secondary,
                        compact: true,
                        isDisabled: isSyncingCloud,
                        palette: palette
                    ) {
                        syncApprovalToICloud()
                    }
                }
                #endif
            }
        }
    }

    @ViewBuilder
    private var lockStatusPill: some View {
        let (icon, tint, label): (String, Color, String) = {
            switch lockStatus {
            case .unlocked:
                return ("lock.open", palette.textTertiary, "Unlocked")
            case .lockedValid:
                return ("checkmark.shield.fill", palette.statusSuccess, "Revision Locked")
            case .staleModified:
                return ("exclamationmark.shield.fill", palette.statusWarning, "Modified After Lock")
            }
        }()
        Label(label, systemImage: icon)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(0.15), in: Capsule())
    }

    // MARK: - 8 Publishing Gate Cards

    private var thumbnailGateCard: some View {
        gateCard(
            number: 1,
            title: "Thumbnail & 5-Pillar Score",
            systemImage: "photo.on.rectangle.angled",
            status: binding(\.thumbnailStatus),
            actionTitle: onOpenThumbnailStudio != nil ? "Open Studio" : nil,
            onAction: onOpenThumbnailStudio
        ) {
            HStack(spacing: 10) {
                if let img = thumbnailPreviewImage {
                    Image(nsImage: img)
                        .resizable()
                        .aspectRatio(16 / 9, contentMode: .fill)
                        .frame(width: 96, height: 54)
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                }
                VStack(alignment: .leading, spacing: 3) {
                    if let candidate = bundle.selectedCandidate {
                        Text(candidate.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        if let eval = candidate.evaluation {
                            Text("Score: \(eval.compositeScore)/100 (\(eval.gradeLabel))")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        } else {
                            Text("Not yet scored — run 5-pillar evaluator in Thumbnail Studio.")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                        }
                    } else if winningThumbnailAssetID != nil {
                        Text("Custom thumbnail attached to Script packaging.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    } else {
                        Text("No winning thumbnail attached yet.")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                    }
                }
            }
        }
    }

    private var titleGateCard: some View {
        gateCard(
            number: 2,
            title: "Winning Title & Anti-Clickbait",
            systemImage: "textformat",
            status: binding(\.titleStatus),
            actionTitle: onOpenTitleGenerator != nil ? "AI Titles" : nil,
            onAction: onOpenTitleGenerator
        ) {
            VStack(alignment: .leading, spacing: 4) {
                Text(workingTitle.isEmpty ? "No working title set" : workingTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(2)
                let highRiskCount = bundle.platformTitles.filter { $0.clickbaitRisk == .high }.count
                Text("\(bundle.platformTitles.count) platform title variant(s) · \(highRiskCount) high clickbait risk")
                    .font(.caption)
                    .foregroundStyle(highRiskCount > 0 ? palette.statusWarning : palette.textSecondary)
            }
        }
    }

    private var chaptersGateCard: some View {
        gateCard(
            number: 3,
            title: "YouTube Chapters",
            systemImage: "list.bullet.indent",
            status: binding(\.chaptersStatus),
            actionTitle: onOpenPublishPack != nil ? "Publish Pack" : nil,
            onAction: onOpenPublishPack
        ) {
            if let pack = bundle.chapterPack {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(pack.chapters.count) chapters · \(pack.meetsYouTubeRules ? "Meets YouTube rules (00:00 + >=10s)" : "Needs timing review")")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(pack.meetsYouTubeRules ? palette.statusSuccess : palette.statusWarning)
                    Text(pack.formattedCopyBlock)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(3)
                }
            } else {
                Text("No YouTube chapters generated yet.")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }
        }
    }

    private var descriptionGateCard: some View {
        gateCard(
            number: 4,
            title: "Description & Sources",
            systemImage: "doc.plaintext",
            status: binding(\.descriptionStatus),
            actionTitle: onOpenPublishPack != nil ? "Publish Pack" : nil,
            onAction: onOpenPublishPack
        ) {
            if let desc = bundle.descriptionPack {
                let verified = desc.sourceReferences.filter(\.verifiedLocal).count
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(desc.fullDescription.count) chars · \(verified)/\(desc.sourceReferences.count) verified script sources")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                    Text(desc.shortSummary)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                }
            } else {
                Text("No description or source references generated yet.")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }
        }
    }

    private var captionsGateCard: some View {
        gateCard(
            number: 5,
            title: "Captions & Social Copy",
            systemImage: "captions.bubble",
            status: binding(\.captionsStatus),
            actionTitle: onOpenPublishPack != nil ? "Publish Pack" : nil,
            onAction: onOpenPublishPack
        ) {
            let lockedCount = bundle.captionPacks.filter(\.timecodeLocked).count
            VStack(alignment: .leading, spacing: 4) {
                Text("\(bundle.captionPacks.count) caption pack(s) (\(lockedCount) timecode-locked) · \(bundle.socialCaptions.count) social post(s)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textPrimary)
                if !bundle.captionPacks.isEmpty {
                    Text(bundle.captionPacks.map(\.displayLanguage).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var formatsGateCard: some View {
        gateCard(
            number: 6,
            title: "Platform Format Outputs",
            systemImage: "film.stack",
            status: binding(\.formatsStatus),
            actionTitle: onOpenFormatsAndAudits != nil ? "Convert" : nil,
            onAction: onOpenFormatsAndAudits
        ) {
            if bundle.formatOutputs.isEmpty {
                Text("No converted platform exports logged yet.")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            } else {
                VStack(alignment: .leading, spacing: 3) {
                    Text("\(bundle.formatOutputs.count) converted export(s)")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                    Text(bundle.formatOutputs.prefix(3).map(\.platformName).joined(separator: ", "))
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
            }
        }
    }

    private var copyrightGateCard: some View {
        gateCard(
            number: 7,
            title: "Copyright Preflight",
            systemImage: "c.circle",
            status: binding(\.copyrightStatus),
            actionTitle: onOpenFormatsAndAudits != nil ? "Run Check" : nil,
            onAction: onOpenFormatsAndAudits
        ) {
            VStack(alignment: .leading, spacing: 4) {
                if let report = bundle.copyrightAudit {
                    Text("\(report.overallSeverity.displayLabel) · \(report.unverifiedAssetCount) unverified asset(s) · \(report.findings.count) finding(s)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(report.overallSeverity == .blocker ? palette.statusWarning : palette.textPrimary)
                } else {
                    Text("Not run yet (\(bundle.assetLicenseLedger.count) ledger asset(s)).")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }
                Text(CopyrightAuditReport.mandatoryNonLegalDisclaimer)
                    .font(.caption2)
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(2)
            }
        }
    }

    private var brandGateCard: some View {
        gateCard(
            number: 8,
            title: "Brand Consistency Audit",
            systemImage: "paintpalette",
            status: binding(\.brandStatus),
            actionTitle: onOpenFormatsAndAudits != nil ? "Run Audit" : nil,
            onAction: onOpenFormatsAndAudits
        ) {
            if let report = bundle.brandAudit {
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(report.brandKitName) · \(report.scores.overallScore)/100")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(report.deterministicChecksPassed ? palette.statusSuccess : palette.statusWarning)
                    Text("Type \(report.scores.typographyScore) · Color \(report.scores.colorHarmonyScore) · Layout \(report.scores.layoutHierarchyScore) · Identity \(report.scores.visualIdentityScore)")
                        .font(.caption2)
                        .foregroundStyle(palette.textSecondary)
                }
            } else {
                Text("No brand consistency audit run yet.")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
            }
        }
    }

    // MARK: - Reviewer Notes

    private var reviewerNotesCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Reviewer Notes", systemImage: "note.text")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                DanteStudioButton("Save Notes", icon: "checkmark", style: .secondary, compact: true, palette: palette) {
                    saveReviewerNotes()
                }
                .accessibilityIdentifier("macApprovalSaveNotesButton")
            }
            TextEditor(text: $reviewerNotesDraft)
                .font(.caption)
                .foregroundStyle(palette.textPrimary)
                .frame(minHeight: 72, maxHeight: 120)
                .scrollContentBackground(.hidden)
                .padding(8)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    // MARK: - Card Helper

    private func gateCard<Content: View>(
        number: Int,
        title: String,
        systemImage: String,
        status: Binding<PublishingAssetApprovalStatus>,
        actionTitle: String?,
        onAction: (() -> Void)?,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Label("\(number). \(title)", systemImage: systemImage)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Spacer()
                if let actionTitle, let onAction {
                    DanteStudioButton(actionTitle, style: .ghost, compact: true, palette: palette, action: onAction)
                }
            }

            content()
                .frame(maxWidth: .infinity, minHeight: 46, alignment: .topLeading)

            HStack(spacing: 2) {
                ForEach(PublishingAssetApprovalStatus.allCases, id: \.self) { option in
                    let isSelected = status.wrappedValue == option
                    let activeColor: Color = {
                        switch option {
                        case .approved:    return palette.statusSuccess
                        case .needsReview: return palette.statusWarningText
                        case .draft:       return palette.textPrimary
                        }
                    }()
                    Button {
                        status.wrappedValue = option
                    } label: {
                        Text(option.displayLabel)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? activeColor : palette.textTertiary)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .fill(isSelected ? (option == .draft ? palette.activeTabBackground : activeColor.opacity(0.14)) : Color.clear)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(isSelected ? (option == .draft ? palette.borderSubtle : activeColor.opacity(0.38)) : Color.clear, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(2)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
        }
        .padding(12)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    status.wrappedValue == .approved ? palette.statusSuccess.opacity(0.45) : palette.borderSubtle,
                    lineWidth: 1
                )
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

    // MARK: - Actions

    private func loadBundleAndPreview() async {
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
            thumbnailJPEGData = thumbData
            thumbnailPreviewImage = thumbData.flatMap { NSImage(data: $0) }
        }
    }

    private func persistApprovalState(_ newState: PublishingApprovalState) {
        let sID = scriptID
        bundle.updatedAt = Date()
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
        switch lockStatus {
        case .lockedValid:
            bundle.unlockRevision()
            statusBanner = "Revision lock cleared — you can continue editing."
        case .unlocked, .staleModified:
            let hash = bundle.lockRevision(scriptText: scriptText, winningTitle: workingTitle)
            statusBanner = "Revision locked with SHA-256 \(String(hash.prefix(12)))."
        }
        persistApprovalState(bundle.approvalState)
    }

    private func copyMarkdownSummary() {
        let md = PublishBundleExporter.renderApprovalSummaryMarkdown(
            bundle: bundle,
            scriptTitle: scriptTitle,
            scriptText: scriptText,
            winningTitle: workingTitle
        )
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(md, forType: .string)
        statusBanner = "Copied Markdown approval summary to clipboard."
    }

    private func exportPublishBundle() {
        guard !isExporting else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export Publish Bundle"
        guard panel.runModal() == .OK, let parentFolder = panel.url else { return }

        let folderName = "Dante-Publish-\(PublishBundleExporter.sanitizedFilenameComponent(scriptTitle, fallback: "Script"))"
        let destination = parentFolder.appendingPathComponent(folderName, isDirectory: true)

        let sID = scriptID
        let currentBundle = bundle
        let sTitle = scriptTitle
        let sText = scriptText
        let wTitle = workingTitle
        let thumbData = thumbnailJPEGData
        isExporting = true
        errorBanner = nil

        Task.detached(priority: .userInitiated) {
            let didAccessParent = parentFolder.startAccessingSecurityScopedResource()
            defer {
                if didAccessParent { parentFolder.stopAccessingSecurityScopedResource() }
            }
            do {
                let manifest = try PublishBundleExporter.exportBundleFolder(
                    bundle: currentBundle,
                    scriptTitle: sTitle,
                    scriptText: sText,
                    winningTitle: wTitle,
                    thumbnailJPEGData: thumbData,
                    destinationFolderURL: destination
                )
                await MainActor.run {
                    isExporting = false
                    guard scriptID == sID else { return }
                    statusBanner = "Exported \(manifest.filesWritten.count) files (including approval-summary.html) to \(destination.lastPathComponent)."
                }
            } catch {
                await MainActor.run {
                    isExporting = false
                    guard scriptID == sID else { return }
                    errorBanner = error.localizedDescription
                }
            }
        }
    }

    #if canImport(CloudKit)
    private func syncApprovalToICloud() {
        guard !isSyncingCloud else { return }
        let localPayload = PublishingApprovalSyncPayload(from: bundle)
        let sID = scriptID
        isSyncingCloud = true
        errorBanner = nil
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
                    statusBanner = pushed
                        ? "Approval state synced to private iCloud database (zero API keys synced)."
                        : "iCloud sync unavailable on this build — approval state remains saved locally."
                }
            }
        }
    }
    #endif
}

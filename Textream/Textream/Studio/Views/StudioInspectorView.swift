//
//  StudioInspectorView.swift
//  Dante for Creators
//
//  Collapsible right-hand Script Inspector (`#146` Phase 4 / D12, D13, UX-1, UX-5):
//  - Houses per-script metadata (Preset, Language, Target WPM & runtime budget, Project,
//    Tags, RTL-safe Hook variants summary, and linked local Markdown file status)
//  - Guards library-only writes cleanly when viewing an external `.dante` document (`COR-9`)
//  - Wrapped as a dedicated VoiceOver landmark (`macStudioInspectorLandmark`)
//

import SwiftUI

struct StudioInspectorView: View {
    let activeScript: DanteScript?
    let isExternalFile: Bool
    let externalFileName: String?
    let folders: [DanteFolder]
    let activePreset: CreatorPreset?
    let targetWPM: Int
    let metrics: ScriptMetrics
    let hookVariants: [String]
    let linkedFileName: String?
    let speechLocale: String
    let palette: DantePalette
    let onApplyPreset: (CreatorPreset) -> Void
    let onUpdateTargetWPM: (Int) -> Void
    let onAssignFolder: (UUID?) -> Void
    let onAddTag: (String) -> Void
    let onRemoveTag: (String) -> Void
    let onOpenLinkMarkdown: () -> Void
    let onClose: () -> Void
    var packagingSnapshot: PackagingReferenceSnapshot? = nil
    var thumbnailStore: ScriptThumbnailStore? = nil
    var thumbnailHydrationRevision: Int = 0
    var isPackagingDisabled: Bool = false
    var onEditPackaging: (@MainActor () -> Void)? = nil
    var onAttachThumbnailData: (@MainActor (Data) -> Void)? = nil
    var onRequestHydrateThumbnail: (@MainActor (String) -> Void)? = nil
    var onPackagingError: (@MainActor (String) -> Void)? = nil
    var onPreviewPackagingThumbnail: (@MainActor () -> Void)? = nil
    var onOpenApprovalDashboard: (@MainActor () -> Void)? = nil
    var refreshRevision: Int = 0

    @State private var newTagDraft = ""
    @State private var readinessApprovedCount: Int = 0
    @State private var readinessTotalGates: Int = 8
    @State private var readinessLockStatus: RevisionLockStatus = .unlocked

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Script Inspector", systemImage: "sidebar.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                Button {
                    onClose()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close Script Inspector")
                .help("Hide Inspector (⌥⌘I)")
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(palette.surface)

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    if isExternalFile {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "doc.badge.gearshape")
                                .foregroundStyle(palette.accentText)
                            Text("Editing external file\(externalFileName.map { " (\($0))" } ?? ""). Project, tags, packaging, and library-only metadata are disabled until imported into your library.")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    } else if let packagingSnapshot {
                        PackagingInspectorCard(
                            snapshot: packagingSnapshot,
                            thumbnailStore: thumbnailStore,
                            hydrationRevision: thumbnailHydrationRevision,
                            palette: palette,
                            isDisabled: isPackagingDisabled,
                            onEditPackaging: onEditPackaging,
                            onAttachThumbnailData: onAttachThumbnailData,
                            onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                            onErrorMessage: onPackagingError,
                            onPreviewThumbnail: onPreviewPackagingThumbnail
                        )
                    }

                    if !isExternalFile, activeScript != nil, thumbnailStore != nil {
                        inspectorCard(title: "Publish Readiness") {
                            VStack(alignment: .leading, spacing: 8) {
                                HStack(spacing: 6) {
                                    let icon: String = readinessLockStatus.isLockedValid
                                        ? "checkmark.shield.fill"
                                        : (readinessLockStatus.isStale ? "exclamationmark.shield.fill" : "checklist")
                                    let tint: Color = readinessLockStatus.isLockedValid
                                        ? palette.statusSuccess
                                        : (readinessLockStatus.isStale ? palette.statusWarning : palette.accentText)
                                    Image(systemName: icon)
                                        .foregroundStyle(tint)
                                    Text("\(readinessApprovedCount)/\(readinessTotalGates) Approved")
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Spacer()
                                    if let onOpenApprovalDashboard {
                                        Button("Review") {
                                            onOpenApprovalDashboard()
                                        }
                                        .buttonStyle(.bordered)
                                        .controlSize(.mini)
                                        .accessibilityIdentifier("macInspectorOpenApprovalButton")
                                    }
                                }
                                if readinessLockStatus.isLockedValid {
                                    Text("Revision locked (SHA-256 verified).")
                                        .font(.caption2)
                                        .foregroundStyle(palette.statusSuccess)
                                } else if readinessLockStatus.isStale {
                                    Text("Script or assets changed since last lock — re-review in Approval Dashboard.")
                                        .font(.caption2)
                                        .foregroundStyle(palette.statusWarning)
                                }
                            }
                        }
                    }

                    // Format Preset & Pacing
                    inspectorCard(title: "Format & Pacing") {
                        VStack(alignment: .leading, spacing: 10) {
                            HStack {
                                Text("Preset")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                Menu {
                                    ForEach(CreatorPreset.all) { preset in
                                        Button {
                                            onApplyPreset(preset)
                                        } label: {
                                            Label(preset.name, systemImage: preset.systemImage)
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: activePreset?.systemImage ?? "sparkles")
                                            .font(.system(size: 11))
                                        Text(activePreset?.shortName ?? "Custom")
                                            .font(.caption.weight(.semibold))
                                        Image(systemName: "chevron.up.chevron.down")
                                            .font(.system(size: 8, weight: .semibold))
                                            .foregroundStyle(palette.textTertiary)
                                    }
                                    .foregroundStyle(palette.accentText)
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 3.5)
                                    .contentShape(Rectangle())
                                }
                                .menuStyle(.borderlessButton)
                                .menuIndicator(.hidden)
                                .fixedSize()
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                                .disabled(isExternalFile)
                                .accessibilityLabel("Format preset: \(activePreset?.name ?? "Custom")")
                            }

                            HStack {
                                Text("Target Pace")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                HStack(spacing: 6) {
                                    Button {
                                        onUpdateTargetWPM(max(ScriptMetrics.minWPM, targetWPM - 5))
                                    } label: {
                                        Image(systemName: "minus.circle")
                                            .font(.system(size: 13))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Decrease target words per minute")
                                    .disabled(isExternalFile || targetWPM <= ScriptMetrics.minWPM)

                                    Text("\(targetWPM) WPM")
                                        .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(palette.textPrimary)
                                        .frame(minWidth: 64)

                                    Button {
                                        onUpdateTargetWPM(min(ScriptMetrics.maxWPM, targetWPM + 5))
                                    } label: {
                                        Image(systemName: "plus.circle")
                                            .font(.system(size: 13))
                                    }
                                    .buttonStyle(.plain)
                                    .accessibilityLabel("Increase target words per minute")
                                    .disabled(isExternalFile || targetWPM >= ScriptMetrics.maxWPM)
                                }
                            }

                            HStack {
                                Text("Estimated Read")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                Text(metrics.summaryLabel)
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .foregroundStyle(palette.textPrimary)
                            }

                            HStack {
                                Text("Language")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                Spacer()
                                Text(ScriptLanguageVariants.localizedDisplayName(for: activeScript?.localeIdentifier, fallbackLocale: speechLocale))
                                    .font(.caption.weight(.medium))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                            }
                        }
                    }

                    // Project & Tags
                    if let script = activeScript, !isExternalFile {
                        inspectorCard(title: "Project & Tags") {
                            VStack(alignment: .leading, spacing: 10) {
                                HStack {
                                    Text("Project")
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                    Spacer()
                                    let currentFolder = folders.first(where: { $0.id == script.folderID })
                                    Menu {
                                        Button("Unfiled") { onAssignFolder(nil) }
                                        if !folders.isEmpty {
                                            Divider()
                                            ForEach(folders) { folder in
                                                Button(folder.name) { onAssignFolder(folder.id) }
                                            }
                                        }
                                    } label: {
                                        HStack(spacing: 4) {
                                            Text(currentFolder?.name ?? "Unfiled")
                                                .font(.caption.weight(.semibold))
                                                .foregroundStyle(palette.textPrimary)
                                                .lineLimit(1)
                                            Image(systemName: "chevron.up.chevron.down")
                                                .font(.system(size: 8, weight: .semibold))
                                                .foregroundStyle(palette.textTertiary)
                                        }
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 3.5)
                                        .contentShape(Rectangle())
                                    }
                                    .menuStyle(.borderlessButton)
                                    .menuIndicator(.hidden)
                                    .fixedSize()
                                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .overlay(RoundedRectangle(cornerRadius: 6, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                                    .accessibilityLabel("Project: \(currentFolder?.name ?? "Unfiled")")
                                }

                                if !script.tags.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(script.tags, id: \.self) { tag in
                                                HStack(spacing: 4) {
                                                    Text("#\(tag)")
                                                        .font(.caption)
                                                        .foregroundStyle(palette.textPrimary)
                                                        .fixedSize()
                                                    Button {
                                                        onRemoveTag(tag)
                                                    } label: {
                                                        Image(systemName: "xmark")
                                                            .font(.system(size: 9, weight: .bold))
                                                            .foregroundStyle(palette.textTertiary)
                                                    }
                                                    .buttonStyle(.plain)
                                                    .accessibilityLabel("Remove tag \(tag)")
                                                }
                                                .padding(.horizontal, 7)
                                                .padding(.vertical, 3)
                                                .background(palette.elevatedSurface, in: Capsule())
                                            }
                                        }
                                    }
                                }

                                HStack(spacing: 6) {
                                    DanteStudioInputField(
                                        placeholder: "Add tag…",
                                        text: $newTagDraft,
                                        accessibilityLabel: "Add script tag",
                                        palette: palette
                                    )
                                    .onSubmit(submitNewTag)
                                    DanteStudioButton(
                                        "Add",
                                        style: .secondary,
                                        compact: true,
                                        isDisabled: newTagDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                                        palette: palette
                                    ) {
                                        submitNewTag()
                                    }
                                }
                            }
                        }
                    }

                    // Hooks (RTL-safe per UX-5)
                    if !hookVariants.isEmpty {
                        inspectorCard(title: "Opening Hooks (\(hookVariants.count))") {
                            VStack(alignment: .leading, spacing: 8) {
                                ForEach(Array(hookVariants.enumerated()), id: \.offset) { index, hookText in
                                    let trimmed = hookText.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let isRTL = PromptTextDirection.inferred(from: trimmed) == .rightToLeft
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Hook \(index + 1)")
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(palette.accentText)
                                        Text(trimmed.isEmpty ? "Empty hook" : trimmed)
                                            .font(.caption)
                                            .foregroundStyle(palette.textSecondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                                    }
                                }
                            }
                        }
                    }

                    // Local Markdown Link
                    if !isExternalFile {
                        inspectorCard(title: "Local File Sync") {
                            HStack(spacing: 8) {
                                Image(systemName: linkedFileName != nil ? "link.circle.fill" : "doc.text")
                                    .foregroundStyle(linkedFileName != nil ? palette.statusSuccess : palette.textTertiary)
                                Text(linkedFileName ?? "Not linked to a local .md file")
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                Spacer()
                                DanteStudioButton(
                                    linkedFileName != nil ? "Manage" : "Link…",
                                    style: .secondary,
                                    compact: true,
                                    palette: palette
                                ) {
                                    onOpenLinkMarkdown()
                                }
                            }
                        }
                    }
                }
                .padding(14)
            }
        }
        .frame(width: 268)
        .background(palette.sidebarBackground)
        .overlay(alignment: .leading) {
            Rectangle().fill(palette.borderSubtle).frame(width: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Script Inspector")
        .accessibilityIdentifier("macStudioInspectorLandmark")
        .task(id: "\(activeScript?.id.uuidString ?? "none")-\(activeScript?.updatedAt.timeIntervalSince1970 ?? 0)-\(packagingSnapshot?.chosenWorkingTitle ?? "")-\(refreshRevision)") {
            guard !isExternalFile,
                  let script = activeScript,
                  let store = thumbnailStore else {
                readinessApprovedCount = 0
                readinessTotalGates = 8
                readinessLockStatus = .unlocked
                return
            }
            let bundleStore = PublishingBundleStore(
                directoryURL: PublishingBundleStore.directoryURL(alongsideThumbnailStore: store)
            )
            let bundle = await bundleStore.load(scriptID: script.id, forceDiskRead: true)
            let scriptBody = script.pages.joined(separator: "\n\n")
            let winning = packagingSnapshot?.chosenWorkingTitle ?? script.displayTitle
            let lock = bundle.verifyRevisionLock(scriptText: scriptBody, winningTitle: winning)
            await MainActor.run {
                readinessApprovedCount = bundle.approvalState.approvedCount
                readinessTotalGates = bundle.approvalState.totalGates
                readinessLockStatus = lock
            }
        }
    }

    private func submitNewTag() {
        let trimmed = newTagDraft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        onAddTag(trimmed)
        newTagDraft = ""
    }

    private func inspectorCard<Content: View>(
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            content()
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
        }
    }
}

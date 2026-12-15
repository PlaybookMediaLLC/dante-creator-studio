//
//  StudioInspectorView.swift
//  Dante for Creators
//
//  Collapsible right-hand Script Inspector (`#146` Phase 4 / D12, D13, UX-1, UX-5):
//  - Uses shared `SettingsSection`, `SettingsCard`, `StudioInspectorRow`, `SettingsRowDivider`,
//    `StudioPopoverDropdownPill`, and `DanteStudioButton` so Inspector matches Settings 1:1
//  - Houses per-script metadata (Packaging mirror, Publish Readiness, Preset, Language,
//    Target WPM & runtime budget, Project, Tags, RTL-safe Hook variants, Linked Markdown)
//  - Zero duplicated global preferences (`AGENTS.md §3`); preserves `⌥⌘I` & `macStudioInspectorLandmark`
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

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var newTagDraft = ""
    @State private var readinessApprovedCount: Int = 0
    @State private var readinessTotalGates: Int = 8
    @State private var readinessLockStatus: RevisionLockStatus = .unlocked

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: DanteSpacing.spaceSM) {
                Text("Script Inspector")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                DanteStudioIconButton(systemImage: "xmark", size: 24, palette: palette, action: onClose)
                    .accessibilityLabel("Close Script Inspector")
                    .help("Hide Inspector (⌥⌘I)")
            }
            .padding(.horizontal, 14)
            .frame(height: 42)
            .background(palette.settingsCanvasBackground)

            SettingsRowDivider(palette: palette)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: DanteSpacing.spaceLG) {
                    if isExternalFile {
                        DanteInlineNotice(
                            icon: "doc.badge.gearshape",
                            message: "Editing external file\(externalFileName.map { " (\($0))" } ?? ""). Project, tags, packaging, and library-only metadata are disabled until imported into your library.",
                            tone: .accent,
                            palette: palette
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
                        SettingsSection(title: "Publish Readiness", palette: palette) {
                            VStack(alignment: .leading, spacing: DanteSpacing.spaceSM) {
                                HStack(spacing: 6) {
                                    let icon: String = readinessLockStatus.isLockedValid
                                        ? "checkmark.shield.fill"
                                        : (readinessLockStatus.isStale ? "exclamationmark.shield.fill" : "checklist")
                                    let tint: Color = readinessLockStatus.isLockedValid
                                        ? palette.statusSuccess
                                        : (readinessLockStatus.isStale ? palette.statusWarningText : palette.accentText)
                                    Image(systemName: icon)
                                        .font(.system(size: 12.5, weight: .semibold))
                                        .foregroundStyle(tint)
                                    Text("\(readinessApprovedCount)/\(readinessTotalGates) Approved")
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Spacer()
                                    if let onOpenApprovalDashboard {
                                        DanteStudioButton(
                                            "Review",
                                            style: .secondary,
                                            compact: true,
                                            palette: palette,
                                            action: onOpenApprovalDashboard
                                        )
                                        .accessibilityIdentifier("macInspectorOpenApprovalButton")
                                    }
                                }
                                if readinessLockStatus.isLockedValid {
                                    Text("Revision locked (SHA-256 verified).")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.statusSuccess)
                                } else if readinessLockStatus.isStale {
                                    Text("Script or assets changed since last lock — re-review in Approval Dashboard.")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.statusWarningText)
                                }
                            }
                            .padding(DanteSpacing.spaceMD)
                        }
                    }

                    // Script & Pacing section (grouped SettingsCard rows)
                    SettingsSection(title: "Script", palette: palette) {
                        StudioInspectorRow(label: "Language", palette: palette) {
                            Text(ScriptLanguageVariants.localizedDisplayName(for: activeScript?.localeIdentifier, fallbackLocale: speechLocale))
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                        }

                        SettingsRowDivider(palette: palette)

                        StudioInspectorRow(label: "Preset", palette: palette) {
                            let presetOptions = CreatorPreset.all.map { preset in
                                StudioPopoverActionOption(
                                    id: preset.id.rawValue,
                                    title: preset.name,
                                    systemImage: preset.systemImage,
                                    isSelected: activePreset?.id == preset.id
                                )
                            }
                            StudioPopoverDropdownPill(
                                title: activePreset?.shortName ?? "Custom",
                                icon: activePreset?.systemImage ?? "sparkles",
                                accentText: true,
                                isDisabled: isExternalFile,
                                maxLabelWidth: 126,
                                options: presetOptions,
                                palette: palette
                            ) { selectedID in
                                if let preset = CreatorPreset.all.first(where: { $0.id.rawValue == selectedID }) {
                                    onApplyPreset(preset)
                                }
                            }
                            .accessibilityLabel("Format preset: \(activePreset?.name ?? "Custom")")
                        }

                        SettingsRowDivider(palette: palette)

                        StudioInspectorRow(label: "Target Pace", palette: palette) {
                            HStack(spacing: 6) {
                                DanteStudioIconButton(
                                    systemImage: "minus",
                                    isDisabled: isExternalFile || targetWPM <= ScriptMetrics.minWPM,
                                    size: 24,
                                    palette: palette
                                ) {
                                    onUpdateTargetWPM(max(ScriptMetrics.minWPM, targetWPM - 5))
                                }
                                .accessibilityLabel("Decrease target words per minute")

                                Text("\(targetWPM) WPM")
                                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.textPrimary)
                                    .frame(minWidth: 58)

                                DanteStudioIconButton(
                                    systemImage: "plus",
                                    isDisabled: isExternalFile || targetWPM >= ScriptMetrics.maxWPM,
                                    size: 24,
                                    palette: palette
                                ) {
                                    onUpdateTargetWPM(min(ScriptMetrics.maxWPM, targetWPM + 5))
                                }
                                .accessibilityLabel("Increase target words per minute")
                            }
                        }

                        SettingsRowDivider(palette: palette)

                        StudioInspectorRow(label: "Length", palette: palette) {
                            Text(metrics.summaryLabel)
                                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    // Project & Tags
                    if let script = activeScript, !isExternalFile {
                        SettingsSection(title: "Project & Tags", palette: palette) {
                            let currentFolder = folders.first(where: { $0.id == script.folderID })
                            let projectOptions: [StudioPopoverActionOption] = [
                                StudioPopoverActionOption(
                                    id: "unfiled",
                                    title: "Unfiled",
                                    systemImage: "tray",
                                    isSelected: currentFolder == nil
                                )
                            ] + folders.enumerated().map { idx, folder in
                                StudioPopoverActionOption(
                                    id: folder.id.uuidString,
                                    title: folder.name,
                                    systemImage: folder.iconName,
                                    isSelected: currentFolder?.id == folder.id,
                                    isDividerAbove: idx == 0
                                )
                            }

                            StudioInspectorRow(label: "Project", palette: palette) {
                                StudioPopoverDropdownPill(
                                    title: currentFolder?.name ?? "Unfiled",
                                    maxLabelWidth: 132,
                                    options: projectOptions,
                                    palette: palette
                                ) { selectedID in
                                    if selectedID == "unfiled" {
                                        onAssignFolder(nil)
                                    } else if let uuid = UUID(uuidString: selectedID) {
                                        onAssignFolder(uuid)
                                    }
                                }
                                .accessibilityLabel("Project: \(currentFolder?.name ?? "Unfiled")")
                            }

                            SettingsRowDivider(palette: palette)

                            VStack(alignment: .leading, spacing: DanteSpacing.spaceSM) {
                                if !script.tags.isEmpty {
                                    ScrollView(.horizontal, showsIndicators: false) {
                                        HStack(spacing: 6) {
                                            ForEach(script.tags, id: \.self) { tag in
                                                HStack(spacing: 4) {
                                                    Text("#\(tag)")
                                                        .font(.system(size: 11.5))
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
                                                .padding(.horizontal, 8)
                                                .padding(.vertical, 3)
                                                .background(palette.surface, in: Capsule())
                                                .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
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
                            .padding(DanteSpacing.spaceMD)
                        }
                    }

                    // Hooks (RTL-safe per UX-5)
                    if !hookVariants.isEmpty {
                        SettingsSection(title: "Opening Hooks (\(hookVariants.count))", palette: palette) {
                            VStack(alignment: .leading, spacing: 0) {
                                ForEach(Array(hookVariants.enumerated()), id: \.offset) { index, hookText in
                                    if index > 0 {
                                        SettingsRowDivider(palette: palette)
                                    }
                                    let trimmed = hookText.trimmingCharacters(in: .whitespacesAndNewlines)
                                    let isRTL = PromptTextDirection.inferred(from: trimmed) == .rightToLeft
                                    VStack(alignment: .leading, spacing: 3) {
                                        Text("Hook \(index + 1)")
                                            .font(.system(size: 11, weight: .semibold))
                                            .foregroundStyle(palette.accentText)
                                        Text(trimmed.isEmpty ? "Empty hook" : trimmed)
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.textSecondary)
                                            .lineLimit(2)
                                            .multilineTextAlignment(.leading)
                                            .frame(maxWidth: .infinity, alignment: .leading)
                                            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                                    }
                                    .padding(DanteSpacing.spaceMD)
                                }
                            }
                        }
                    }

                    // Local Markdown Link
                    if !isExternalFile {
                        SettingsSection(title: "Local File Sync", palette: palette) {
                            HStack(spacing: 8) {
                                Image(systemName: linkedFileName != nil ? "link.circle.fill" : "doc.text")
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(linkedFileName != nil ? palette.statusSuccess : palette.textTertiary)
                                Text(linkedFileName ?? "Not linked to a local .md file")
                                    .font(.system(size: 12))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                                Spacer(minLength: 4)
                                DanteStudioButton(
                                    linkedFileName != nil ? "Manage" : "Link…",
                                    style: .secondary,
                                    compact: true,
                                    palette: palette
                                ) {
                                    onOpenLinkMarkdown()
                                }
                            }
                            .padding(DanteSpacing.spaceMD)
                        }
                    }
                }
                .padding(14)
            }
        }
        .frame(width: DanteLayout.inspectorWidth)
        .background(palette.settingsCanvasBackground)
        .clipShape(RoundedRectangle(cornerRadius: DanteRadius.documentSurface, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.documentSurface, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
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
}

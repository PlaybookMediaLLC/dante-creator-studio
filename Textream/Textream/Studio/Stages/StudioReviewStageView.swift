//
//  StudioReviewStageView.swift
//  Dante for Creators
//
//  Stage 4 ("Review") of the unified macOS Studio workflow (`#146` Phase 4 / MNT-4):
//  - Uses shared `StudioStageHeader`, `SettingsSegmentedPill`, `SettingsSection`,
//    `SettingsCard`, and `StudioActionDock` on `palette.settingsCanvasBackground`
//  - Displays the latest take summary via `StudioTakeSummaryView`
//  - Embeds `TakesHistoryView(presentationStyle: .embedded)` cleanly with zero vertical voids
//

import SwiftUI

enum StudioReviewSubmode: String, CaseIterable, Identifiable {
    case takes = "Takes & Exports"
    case approval = "Approval Dashboard"

    var id: String { rawValue }
}

struct StudioReviewStageView: View {
    let takeHistoryStore: TakeHistoryStore
    @Bindable var settings: NotchSettings
    let scriptID: UUID?
    let scriptTitle: String
    let latestTakeRecord: TakeTranscriptRecord?
    let palette: DantePalette
    let onRequestExport: (TakeTranscriptRecord, TakeExportFormat, Int, String, Int) -> Void
    let onFilmAnotherTake: () -> Void
    let onEditScript: () -> Void
    var scriptText: String = ""
    var workingTitle: String = ""
    var winningThumbnailAssetID: String? = nil
    var thumbnailStore: ScriptThumbnailStore? = nil
    var refreshRevision: Int = 0
    var onOpenThumbnailStudio: (() -> Void)? = nil
    var onOpenTitleGenerator: (() -> Void)? = nil
    var onOpenPublishPack: (() -> Void)? = nil
    var onOpenFormatsAndAudits: (() -> Void)? = nil

    @State private var reviewSubmode: StudioReviewSubmode = .takes

    private var scriptTakeCount: Int {
        guard let scriptID else { return takeHistoryStore.entries.count }
        return takeHistoryStore.takeCount(forScriptID: scriptID)
    }

    var body: some View {
        VStack(spacing: 0) {
            if reviewSubmode == .approval, let activeScriptID = scriptID, let store = thumbnailStore {
                HStack {
                    Spacer(minLength: 0)
                    reviewHeader
                        .frame(maxWidth: DanteLayout.stageContentMaxWidth, alignment: .leading)
                        .padding(.horizontal, DanteSpacing.space2XL)
                        .padding(.top, DanteSpacing.space2XL)
                        .padding(.bottom, DanteSpacing.spaceMD)
                    Spacer(minLength: 0)
                }

                SettingsRowDivider(palette: palette)

                ApprovalDashboardView(
                    scriptID: activeScriptID,
                    scriptTitle: scriptTitle,
                    scriptText: scriptText,
                    workingTitle: workingTitle,
                    winningThumbnailAssetID: winningThumbnailAssetID,
                    thumbnailStore: store,
                    palette: palette,
                    refreshRevision: refreshRevision,
                    onOpenThumbnailStudio: onOpenThumbnailStudio,
                    onOpenTitleGenerator: onOpenTitleGenerator,
                    onOpenPublishPack: onOpenPublishPack,
                    onOpenFormatsAndAudits: onOpenFormatsAndAudits
                )
            } else {
                ScrollView(.vertical, showsIndicators: true) {
                    HStack {
                        Spacer(minLength: 0)
                        VStack(alignment: .leading, spacing: DanteSpacing.spaceXL) {
                            reviewHeader

                            if let record = latestTakeRecord,
                               (scriptID == nil || record.scriptID == scriptID),
                               let entry = takeHistoryStore.entries.first(where: { $0.id == record.id }) {
                                let matchingEntries = takeHistoryStore.entries.filter { scriptID == nil || $0.scriptID == scriptID }
                                let takeNumber = max(1, matchingEntries.count)
                                SettingsSection(title: "Latest Take", palette: palette) {
                                    StudioTakeSummaryView(
                                        summary: entry.summary,
                                        takeRecord: record,
                                        palette: palette,
                                        isSavedToHistory: true,
                                        onRequestExport: { format, rec in
                                            onRequestExport(rec, format, settings.takeExportFrameRate, scriptTitle, takeNumber)
                                        },
                                        compact: false,
                                        interactive: true
                                    )
                                    .frame(maxWidth: .infinity)
                                    .padding(DanteSpacing.spaceLG)
                                }
                            }

                            TakesHistoryView(
                                store: takeHistoryStore,
                                settings: settings,
                                scriptID: scriptID,
                                scriptTitle: scriptTitle,
                                presentationStyle: .embedded,
                                onRequestExport: onRequestExport
                            )
                        }
                        .frame(maxWidth: DanteLayout.stageContentMaxWidth, alignment: .leading)
                        .padding(.horizontal, DanteSpacing.space2XL)
                        .padding(.top, DanteSpacing.space2XL)
                        .padding(.bottom, DanteSpacing.spaceXL)
                        Spacer(minLength: 0)
                    }
                }
            }

            // Aligned Bottom Action Dock
            HStack {
                Spacer(minLength: 0)
                StudioActionDock(palette: palette, maxWidth: DanteLayout.stageContentMaxWidth) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: DanteSpacing.spaceSM) {
                            Text(scriptTakeCount == 1 ? "1 Take saved" : "\(scriptTakeCount) Takes saved")
                                .font(DanteTypography.metadataMono)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            Spacer(minLength: DanteSpacing.spaceSM)

                            if let onOpenPublishPack {
                                DanteStudioButton(
                                    "AI Publish Pack",
                                    icon: "sparkles.rectangle.stack",
                                    style: .secondary,
                                    compact: true,
                                    palette: palette,
                                    action: onOpenPublishPack
                                )
                                .accessibilityIdentifier("macReviewOpenPublishPackButton")
                            }

                            if let onOpenFormatsAndAudits {
                                DanteStudioButton(
                                    "Formats & Audits",
                                    icon: "slider.horizontal.below.rectangle",
                                    style: .secondary,
                                    compact: true,
                                    palette: palette,
                                    action: onOpenFormatsAndAudits
                                )
                                .accessibilityIdentifier("macReviewOpenFormatsAndAuditsButton")
                            }

                            DanteStudioButton(
                                "Edit Script",
                                icon: "pencil.line",
                                style: .secondary,
                                compact: true,
                                palette: palette,
                                action: onEditScript
                            )

                            DanteStudioButton(
                                "Film Another Take",
                                icon: "play.fill",
                                style: .primary,
                                compact: true,
                                palette: palette,
                                action: onFilmAnotherTake
                            )
                            .accessibilityIdentifier("macReviewFilmAnotherTakeButton")
                        }

                        HStack(spacing: DanteSpacing.spaceSM) {
                            Text("\(scriptTakeCount) \(scriptTakeCount == 1 ? "Take" : "Takes")")
                                .font(DanteTypography.metadataMono)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)

                            Spacer(minLength: DanteSpacing.spaceXS)

                            let toolOptions: [StudioPopoverActionOption] = [
                                onOpenPublishPack.map { _ in
                                    StudioPopoverActionOption(
                                        id: "publishPack",
                                        title: "AI Publish Pack",
                                        systemImage: "sparkles.rectangle.stack"
                                    )
                                },
                                onOpenFormatsAndAudits.map { _ in
                                    StudioPopoverActionOption(
                                        id: "formatsAndAudits",
                                        title: "Formats & Audits",
                                        systemImage: "slider.horizontal.below.rectangle"
                                    )
                                },
                                StudioPopoverActionOption(
                                    id: "editScript",
                                    title: "Edit Script",
                                    systemImage: "pencil.line",
                                    isDividerAbove: onOpenPublishPack != nil || onOpenFormatsAndAudits != nil
                                )
                            ].compactMap { $0 }

                            StudioPopoverDropdownPill(
                                title: "Tools",
                                icon: "ellipsis.circle",
                                options: toolOptions,
                                palette: palette
                            ) { id in
                                switch id {
                                case "publishPack": onOpenPublishPack?()
                                case "formatsAndAudits": onOpenFormatsAndAudits?()
                                case "editScript": onEditScript()
                                default: break
                                }
                            }
                            .accessibilityLabel("Review tools")

                            DanteStudioButton(
                                "Film Another Take",
                                icon: "play.fill",
                                style: .primary,
                                compact: true,
                                palette: palette,
                                action: onFilmAnotherTake
                            )
                            .accessibilityIdentifier("macReviewFilmAnotherTakeButton")
                        }
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DanteSpacing.space2XL)
            .padding(.top, DanteSpacing.spaceSM)
            .padding(.bottom, DanteSpacing.spaceMD)
        }
        .background(palette.settingsCanvasBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review and export stage")
        .accessibilityIdentifier("macStudioReviewStage")
    }

    private var reviewHeader: some View {
        StudioStageHeader(
            title: "Review",
            subtitle: scriptTitle,
            palette: palette
        ) {
            HStack(spacing: DanteSpacing.spaceSM) {
                SettingsStatusPill(
                    label: scriptTakeCount == 1 ? "1 Take" : "\(scriptTakeCount) Takes",
                    color: scriptTakeCount > 0 ? palette.statusSuccess : palette.textTertiary,
                    palette: palette
                )

                if scriptID != nil && thumbnailStore != nil {
                    SettingsSegmentedPill(
                        options: StudioReviewSubmode.allCases,
                        selection: $reviewSubmode,
                        palette: palette,
                        labelForOption: \.rawValue
                    )
                    .accessibilityIdentifier("macReviewSubmodePicker")
                }
            }
        }
    }
}

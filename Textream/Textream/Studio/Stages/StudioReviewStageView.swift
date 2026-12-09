//
//  StudioReviewStageView.swift
//  Dante for Creators
//
//  Stage 4 ("Review") of the unified macOS Studio workflow (`#146` Phase 4 / MNT-4):
//  - Displays the latest take summary via the extracted `StudioTakeSummaryView`
//  - Embeds `TakesHistoryView(presentationStyle: .embedded)` full-bleed for NLE / Caption exports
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

    var body: some View {
        VStack(spacing: 0) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    reviewHeaderTitle
                    Spacer(minLength: 8)
                    reviewHeaderActions
                }

                VStack(alignment: .leading, spacing: 10) {
                    reviewHeaderTitle
                    HStack(spacing: 8) {
                        reviewHeaderActions
                        Spacer(minLength: 0)
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(palette.surface)

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            if reviewSubmode == .approval, let activeScriptID = scriptID, let store = thumbnailStore {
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
                if let record = latestTakeRecord,
                   (scriptID == nil || record.scriptID == scriptID),
                   let entry = takeHistoryStore.entries.first(where: { $0.id == record.id }) {
                    let matchingEntries = takeHistoryStore.entries.filter { scriptID == nil || $0.scriptID == scriptID }
                    let takeNumber = max(1, matchingEntries.count)
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Latest Take")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textSecondary)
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
                        .padding(12)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .padding(.horizontal, 20)
                    .padding(.top, 14)
                    .padding(.bottom, 6)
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
        }
        .background(palette.canvasBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review and export stage")
        .accessibilityIdentifier("macStudioReviewStage")
    }

    private var reviewHeaderTitle: some View {
        VStack(alignment: .leading, spacing: 3) {
            Text("Review & Export")
                .font(.title2.weight(.bold))
                .foregroundStyle(palette.textPrimary)
            Text("Inspect recent takes for \"\(scriptTitle)\", approve all 8 publishing assets, and export captions, transcripts, timelines, or a Publish Bundle.")
                .font(.callout)
                .foregroundStyle(palette.textSecondary)
                .lineLimit(2)
        }
    }

    @ViewBuilder
    private var reviewHeaderActions: some View {
        if scriptID != nil && thumbnailStore != nil {
            SettingsSegmentedPill(
                options: StudioReviewSubmode.allCases,
                selection: $reviewSubmode,
                palette: palette,
                labelForOption: \.rawValue
            )
            .accessibilityIdentifier("macReviewSubmodePicker")
        }
        if let onOpenPublishPack {
            DanteStudioButton(
                "AI Publish Pack",
                icon: "sparkles.rectangle.stack",
                style: .secondary,
                compact: true,
                palette: palette
            ) {
                onOpenPublishPack()
            }
            .accessibilityIdentifier("macReviewOpenPublishPackButton")
        }
        if let onOpenFormatsAndAudits {
            DanteStudioButton(
                "Formats & Audits",
                icon: "slider.horizontal.below.rectangle",
                style: .secondary,
                compact: true,
                palette: palette
            ) {
                onOpenFormatsAndAudits()
            }
            .accessibilityIdentifier("macReviewOpenFormatsAndAuditsButton")
        }
        DanteStudioButton(
            "Edit Script",
            style: .secondary,
            compact: true,
            palette: palette
        ) {
            onEditScript()
        }
        DanteStudioButton(
            "Film Another Take",
            icon: "play.fill",
            style: .primary,
            compact: true,
            palette: palette
        ) {
            onFilmAnotherTake()
        }
        .accessibilityIdentifier("macReviewFilmAnotherTakeButton")
    }
}

//
//  StudioReviewStageView.swift
//  Dante for Creators
//
//  Stage 4 ("Review") of the unified macOS Studio workflow (`#146` Phase 4 / MNT-4):
//  - Displays the latest take summary via the extracted `StudioTakeSummaryView`
//  - Embeds `TakesHistoryView(presentationStyle: .embedded)` full-bleed for NLE / Caption exports
//

import SwiftUI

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

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Review & Export")
                        .font(.title2.weight(.bold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Inspect recent takes for \"\(scriptTitle)\", copy pacing summaries, and export SRT/VTT captions or FCPXML/EDL/Premiere timelines.")
                        .font(.callout)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                }
                Spacer()
                Button("Edit Script") { onEditScript() }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button("Film Another Take") { onFilmAnotherTake() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .accessibilityIdentifier("macReviewFilmAnotherTakeButton")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 14)
            .background(palette.surface)

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            if let record = latestTakeRecord,
               let summary = takeHistoryStore.entries.first(where: { $0.id == record.id })?.summary {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Latest Take")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    StudioTakeSummaryView(
                        summary: summary,
                        takeRecord: record,
                        palette: palette,
                        isSavedToHistory: true,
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
        .background(palette.canvasBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Review and export stage")
        .accessibilityIdentifier("macStudioReviewStage")
    }
}

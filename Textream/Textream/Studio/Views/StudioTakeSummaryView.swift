//
//  StudioTakeSummaryView.swift
//  Dante for Creators
//
//  Extracted from `NotchOverlayController.swift` (`#146` Phase 4 / `MNT-4`) so both
//  the post-take overlay completion card and `StudioReviewStageView` reuse one view.
//

import AppKit
import Foundation
import SwiftUI

struct StudioTakeSummaryView: View {
    let summary: TakeSummary
    var takeRecord: TakeTranscriptRecord? = nil
    let palette: DantePalette
    var isSavedToHistory: Bool = false
    var onRequestExport: ((TakeExportFormat, TakeTranscriptRecord) -> Void)? = nil
    var roughCutSummary: RoughCutSummary? = nil
    var compact: Bool = false
    var interactive: Bool = true
    @State private var didCopy = false
    @State private var computedRoughCut: RoughCutSummary?
    @State private var computedRecordID: UUID?

    init(
        summary: TakeSummary,
        takeRecord: TakeTranscriptRecord? = nil,
        palette: DantePalette,
        isSavedToHistory: Bool = false,
        onRequestExport: ((TakeExportFormat, TakeTranscriptRecord) -> Void)? = nil,
        roughCutSummary: RoughCutSummary? = nil,
        compact: Bool = false,
        interactive: Bool = true
    ) {
        self.summary = summary
        self.takeRecord = takeRecord
        self.palette = palette
        self.isSavedToHistory = isSavedToHistory
        self.onRequestExport = onRequestExport
        self.roughCutSummary = roughCutSummary
        self.compact = compact
        self.interactive = interactive
        if roughCutSummary == nil, let record = takeRecord, !record.wordTimings.isEmpty {
            let built = RoughCutBuilder.build(
                from: record,
                options: NotchSettings.shared.roughCutOptions
            ).summary
            _computedRoughCut = State(initialValue: built.isAvailable ? built : nil)
            _computedRecordID = State(initialValue: record.id)
        } else {
            _computedRoughCut = State(initialValue: nil)
            _computedRecordID = State(initialValue: takeRecord?.id)
        }
    }

    private var activeRoughCutSummary: RoughCutSummary? {
        if let roughCutSummary { return roughCutSummary.isAvailable ? roughCutSummary : nil }
        if let computedRoughCut { return computedRoughCut.isAvailable ? computedRoughCut : nil }
        return nil
    }

    var body: some View {
        VStack(spacing: compact ? 4 : 6) {
            HStack(spacing: 8) {
                Text("\(summary.formattedDuration) · \(summary.averageWPM) WPM")
                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                if summary.retakeCount > 0 {
                    Text("· \(summary.retakeCount) \(summary.retakeCount == 1 ? "retake" : "retakes")")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                }
            }

            if let roughCut = activeRoughCutSummary {
                HStack(spacing: 5) {
                    Image(systemName: roughCut.hasCuts ? "scissors" : "checkmark.circle")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(roughCut.hasCuts ? palette.statusSuccess : palette.accentText)
                    Text(compact ? roughCut.compactBadgeText : roughCut.badgeText)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(compact ? 1 : 2)
                        .multilineTextAlignment(.center)
                        .truncationMode(.tail)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(palette.surface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(roughCut.accessibilityDescription)
                .help(roughCut.badgeText)
            }

            if interactive {
                HStack(spacing: compact ? 4 : 6) {
                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(summary.formattedSummaryText, forType: .string)
                        didCopy = true
                        DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                            didCopy = false
                        }
                    } label: {
                        summaryChip(didCopy ? "Copied" : "Copy", accent: didCopy)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Copy take summary")
                    .accessibilityValue(didCopy ? "Copied" : "")

                    if let record = takeRecord {
                        if !record.wordTimings.isEmpty {
                            Button {
                                triggerExport(.srt, record: record)
                            } label: {
                                summaryChip(".SRT", accent: false)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Export SubRip Captions (.srt)")
                        }

                        if !record.wordTimings.isEmpty || !record.markers.isEmpty {
                            Button {
                                triggerExport(.fcpxml, record: record)
                            } label: {
                                summaryChip("FCPXML", accent: false)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Export Final Cut Pro Markers (.fcpxml)")
                            .help("Export Markers Only (.fcpxml)")
                        }

                        if !compact, !record.wordTimings.isEmpty {
                            Menu {
                                ForEach(TakeExportFormat.transcriptFormats) { format in
                                    Button(format.label) {
                                        triggerExport(format, record: record)
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.textSecondary)
                                    Text("JSON")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.textSecondary)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                            .accessibilityLabel("Export Word-Aligned Transcript JSON")
                            .accessibilityHint("Choose Clean Pass JSON, Full Take JSON, or Premiere Pro Static Transcript JSON")
                            .help("Export exact-spelling word-aligned transcript (.json)")
                        }

                        if activeRoughCutSummary != nil {
                            Menu {
                                ForEach(TakeExportFormat.roughCutFormats) { format in
                                    Button(format.label) {
                                        triggerExport(format, record: record)
                                    }
                                }
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "scissors")
                                        .font(.system(size: 10, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                    Text("Rough Cut")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                        .lineLimit(1)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .padding(.horizontal, compact ? 5.5 : 7)
                                .padding(.vertical, 3)
                                .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .background(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .fill(palette.surface)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 4, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                            .accessibilityLabel("Export Rough Cut timeline")
                            .accessibilityHint("Choose Final Cut Pro XML, Final Cut Pro XML with disabled retakes, or CMX 3600 EDL")
                            .help("Export pre-cut Rough Cut timeline (.fcpxml or .edl)")
                        }
                    }
                }
            }

            if isSavedToHistory {
                Text("Saved to Takes History")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textTertiary)
            }
        }
        .onChange(of: takeRecord?.id) { _, _ in
            resolveRoughCutIfNeeded()
        }
    }

    private func resolveRoughCutIfNeeded() {
        guard roughCutSummary == nil else { return }
        guard computedRecordID != takeRecord?.id else { return }
        computedRecordID = takeRecord?.id
        if let record = takeRecord, !record.wordTimings.isEmpty {
            let built = RoughCutBuilder.build(
                from: record,
                options: NotchSettings.shared.roughCutOptions
            ).summary
            computedRoughCut = built.isAvailable ? built : nil
        } else {
            computedRoughCut = nil
        }
    }

    private func triggerExport(_ format: TakeExportFormat, record: TakeTranscriptRecord) {
        if let onRequestExport {
            onRequestExport(format, record)
        } else {
            TextreamService.shared.exportLastTake(format: format, record: record)
        }
    }

    private func summaryChip(_ title: String, accent: Bool) -> some View {
        HStack(spacing: 4) {
            if accent {
                Circle()
                    .fill(palette.statusSuccess)
                    .frame(width: 6, height: 6)
            }
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(accent ? palette.textPrimary : palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, compact ? 5.5 : 7)
        .padding(.vertical, 3)
        .background(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .fill(palette.surface)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .fixedSize()
    }
}

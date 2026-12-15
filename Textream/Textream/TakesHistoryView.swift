//
//  TakesHistoryView.swift
//  Dante for Creators
//
//  Per-script and studio-wide persistent takes history popover with NLE/caption export.
//

import AppKit
import Foundation
import SwiftUI

struct TakesHistoryView: View {
    private static let timestampFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .short
        return formatter
    }()

    /// Accessible destructive red (#DC2626, 4.83:1 contrast ratio against pure white text).
    private static let accessibleDangerFill = Color(red: 0.86, green: 0.15, blue: 0.15)

    enum Scope: String, CaseIterable, Identifiable {
        case thisScript
        case allTakes

        var id: String { rawValue }

        var label: String {
            switch self {
            case .thisScript: return "This Script"
            case .allTakes:   return "All Takes"
            }
        }
    }

    enum PresentationStyle: Equatable, Sendable {
        case popover
        case embedded
    }

    let store: TakeHistoryStore
    @Bindable var settings: NotchSettings
    let scriptID: UUID?
    let scriptTitle: String
    let presentationStyle: PresentationStyle
    let onRequestExport: (TakeTranscriptRecord, TakeExportFormat, Int, String, Int) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var scope: Scope
    @State private var copiedTakeID: UUID? = nil
    @State private var confirmingClear: Bool = false

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    init(
        store: TakeHistoryStore? = nil,
        settings: NotchSettings? = nil,
        scriptID: UUID?,
        scriptTitle: String,
        presentationStyle: PresentationStyle = .popover,
        onRequestExport: @escaping (TakeTranscriptRecord, TakeExportFormat, Int, String, Int) -> Void
    ) {
        self.store = store ?? .shared
        self.settings = settings ?? .shared
        self.scriptID = scriptID
        self.scriptTitle = scriptTitle
        self.presentationStyle = presentationStyle
        self.onRequestExport = onRequestExport
        _scope = State(initialValue: scriptID != nil ? .thisScript : .allTakes)
    }

    private var displayedEntries: [PersistedTakeEntry] {
        switch scope {
        case .thisScript:
            guard let scriptID else { return store.entries }
            return store.takes(forScriptID: scriptID)
        case .allTakes:
            return store.entries
        }
    }

    var body: some View {
        Group {
            if presentationStyle == .embedded {
                SettingsCard(palette: palette, cornerRadius: DanteRadius.mediaSurface, elevated: true) {
                    VStack(spacing: 0) {
                        headerBar
                        SettingsRowDivider(palette: palette)

                        if store.isReadOnlyFutureVersion {
                            futureVersionWarningView
                        } else if displayedEntries.isEmpty {
                            emptyStateView
                        } else {
                            LazyVStack(spacing: 10) {
                                ForEach(displayedEntries) { entry in
                                    takeCard(for: entry)
                                }
                            }
                            .padding(DanteSpacing.spaceLG)
                        }

                        if !store.isReadOnlyFutureVersion, scope == .thisScript, let scriptID, !displayedEntries.isEmpty {
                            SettingsRowDivider(palette: palette)
                            footerBar(scriptID: scriptID, count: displayedEntries.count)
                        }
                    }
                }
            } else {
                VStack(spacing: 0) {
                    headerBar

                    SettingsRowDivider(palette: palette)

                    if store.isReadOnlyFutureVersion {
                        futureVersionWarningView
                    } else if displayedEntries.isEmpty {
                        emptyStateView
                    } else {
                        ScrollView(.vertical, showsIndicators: true) {
                            LazyVStack(spacing: 8) {
                                ForEach(displayedEntries) { entry in
                                    takeCard(for: entry)
                                }
                            }
                            .padding(12)
                        }
                        .frame(maxHeight: 380)
                    }

                    if !store.isReadOnlyFutureVersion, scope == .thisScript, let scriptID, !displayedEntries.isEmpty {
                        SettingsRowDivider(palette: palette)
                        footerBar(scriptID: scriptID, count: displayedEntries.count)
                    }
                }
                .frame(width: 396, alignment: .top)
                .background(palette.elevatedSurface)
            }
        }
        .onAppear {
            store.refreshSidecarAvailability()
        }
        .onChange(of: scriptID) { oldID, newID in
            confirmingClear = false
            if newID == nil {
                scope = .allTakes
            } else if oldID == nil {
                scope = .thisScript
            }
        }
        .onChange(of: scope) { _, _ in
            confirmingClear = false
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "clock.arrow.circlepath")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                    Text("Takes")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                }

                Spacer(minLength: 8)

                // Export Frame Rate Selector (24 / 25 / 30 / 60 fps) — inline segmented control avoids nested popovers
                HStack(spacing: 2) {
                    ForEach(TakeExportFormat.supportedFrameRates, id: \.self) { fps in
                        let isSelected = settings.takeExportFrameRate == fps
                        Button {
                            settings.takeExportFrameRate = fps
                        } label: {
                            Text("\(fps)")
                                .font(.system(size: 11, weight: isSelected ? .semibold : .medium, design: .monospaced))
                                .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                                .padding(.horizontal, 6.5)
                                .padding(.vertical, 3.5)
                                .background(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .fill(isSelected ? palette.activeTabBackground : Color.clear)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(isSelected ? palette.borderSubtle : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(fps) frames per second")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                    Text("fps")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                        .padding(.leading, 3)
                        .padding(.trailing, 4)
                        .accessibilityHidden(true)
                }
                .padding(2)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Export frame rate")
                .accessibilityValue("\(settings.takeExportFrameRate) frames per second")
                .help("Timecode frame rate for FCPXML, DaVinci EDL, and Premiere CSV exports")
            }

            if scriptID != nil {
                HStack(spacing: 3) {
                    ForEach(Scope.allCases) { option in
                        let isSelected = scope == option
                        let count = option == .thisScript
                            ? (scriptID.map { store.takeCount(forScriptID: $0) } ?? 0)
                            : store.entries.count
                        Button {
                            scope = option
                        } label: {
                            HStack(spacing: 5) {
                                Text(option.label)
                                    .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                                Text("\(count)")
                                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textTertiary)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 5.5)
                            .background(
                                isSelected ? palette.activeTabBackground : Color.clear,
                                in: RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                                    .strokeBorder(isSelected ? palette.borderSubtle : Color.clear, lineWidth: 1)
                            )
                            .shadow(
                                color: (isSelected && !palette.isDark) ? Color.black.opacity(0.05) : .clear,
                                radius: 1.5,
                                x: 0,
                                y: 1
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(option.label), \(count) \(count == 1 ? "take" : "takes")")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }
                .padding(3)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: DanteRadius.button, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: DanteRadius.button, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
        }
        .padding(.horizontal, presentationStyle == .embedded ? DanteSpacing.spaceLG : 12)
        .padding(.vertical, presentationStyle == .embedded ? 13 : 10)
    }

    // MARK: - Empty & Read-Only States

    private var futureVersionWarningView: some View {
        DanteEmptyState(
            icon: "exclamationmark.triangle",
            title: "Takes History requires a newer version of Dante",
            message: "Your saved takes file was created by a newer release and is opened read-only to protect your data. Update Dante for Creators to browse or save new takes.",
            palette: palette
        )
    }

    private var emptyStateView: some View {
        DanteEmptyState(
            icon: "waveform.and.magnifyingglass",
            title: scope == .thisScript ? "No takes saved for this script" : "No saved takes yet",
            message: "Complete a teleprompter read or drop a marker to save timestamped captions, transcripts, and NLE markers here.",
            palette: palette
        )
    }

    // MARK: - Take Card

    private func takeCard(for entry: PersistedTakeEntry) -> some View {
        let takeNumber = store.takeNumber(for: entry.id) ?? 1
        let isMissingSidecar = store.missingSidecarIDs.contains(entry.id)
        let isCopied = copiedTakeID == entry.id
        let exportBaseTitle: String = {
            if let currentID = scriptID, entry.scriptID == currentID,
               !scriptTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return scriptTitle
            }
            return entry.scriptTitle
        }()

        return VStack(alignment: .leading, spacing: 8) {
            // Top metadata row
            HStack(spacing: 6) {
                Text("Take #\(takeNumber)")
                    .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.textPrimary)

                Text(formattedTimestamp(entry.createdAt))
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)

                if entry.obsAnchored {
                    let obsTooltip = entry.obsOutputFilename.map { "OBS Recording: \($0)" }
                        ?? "Anchored to OBS Record Start (00:00:00:00)"
                    statusPill(
                        label: "OBS 00:00",
                        dotColor: palette.statusDanger
                    )
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(obsTooltip)
                    .help(obsTooltip)
                }

                Spacer(minLength: 4)

                Button {
                    confirmingClear = false
                    store.deleteTake(id: entry.id)
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Delete Take \(takeNumber)")
                .help("Delete Take #\(takeNumber)")
            }

            if scope == .allTakes {
                Text(entry.scriptTitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            // Analytics row
            analyticsRow(for: entry)

            // Action chips row
            HStack(spacing: 5) {
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(entry.summary.formattedSummaryText, forType: .string)
                    copiedTakeID = entry.id
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.4) {
                        if copiedTakeID == entry.id {
                            copiedTakeID = nil
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isCopied {
                            Circle()
                                .fill(palette.statusSuccess)
                                .frame(width: 5, height: 5)
                        } else {
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 9, weight: .semibold))
                        }
                        Text(isCopied ? "Copied" : "Copy")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(isCopied ? palette.textPrimary : palette.textSecondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Copy Take \(takeNumber) summary")
                .accessibilityValue(isCopied ? "Copied" : "")

                Spacer(minLength: 4)

                ForEach(TakeExportFormat.markerAndCaptionFormats) { format in
                    let formatDisabled = isFormatDisabled(format, for: entry, isMissingSidecar: isMissingSidecar)
                    let hint = helpText(for: format, entry: entry, isMissingSidecar: isMissingSidecar)
                    Button {
                        if let record = store.loadRecord(for: entry.id) {
                            onRequestExport(
                                record,
                                format,
                                settings.takeExportFrameRate,
                                exportBaseTitle,
                                takeNumber
                            )
                        } else {
                            store.refreshSidecarAvailability()
                        }
                    } label: {
                        Text(format.shortLabel)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(formatDisabled ? palette.textTertiary : palette.textPrimary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 4)
                            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .disabled(formatDisabled)
                    .opacity(formatDisabled ? 0.4 : 1)
                    .accessibilityLabel("Export Take \(takeNumber) as \(format.label)")
                    .accessibilityHint(hint)
                    .help(hint)
                }
            }

            if entry.hasCaptions && !isMissingSidecar {
                roughCutRow(
                    for: entry,
                    takeNumber: takeNumber,
                    exportBaseTitle: exportBaseTitle
                )
            }

            if isMissingSidecar {
                HStack(spacing: 4) {
                    Circle()
                        .fill(palette.statusWarning)
                        .frame(width: 5, height: 5)
                    Text("Sidecar file missing — export unavailable")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                }
            }
        }
        .padding(10)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func analyticsRow(for entry: PersistedTakeEntry) -> some View {
        let summary = entry.summary
        let completionPercent = Int((summary.completionRatio * 100).rounded())
        let paceColor = paceIndicatorColor(for: summary)

        var spokenParts: [String] = [
            "Duration \(summary.formattedDuration)",
            "\(summary.averageWPM) of \(summary.targetWPM) words per minute",
            "\(completionPercent) percent complete, \(summary.spokenWordsCompleted) of \(summary.totalSpokenWords) words"
        ]
        if summary.retakeCount > 0 {
            spokenParts.append("\(summary.retakeCount) \(summary.retakeCount == 1 ? "retake" : "retakes")")
        }
        if summary.longestPauseSeconds >= 1.5 {
            spokenParts.append(String(format: "longest pause %.1f seconds", summary.longestPauseSeconds))
        }
        if entry.markerCount > 0 {
            spokenParts.append("\(entry.markerCount) \(entry.markerCount == 1 ? "marker" : "markers")")
        }

        return HStack(spacing: 6) {
            Text(summary.formattedDuration)
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textSecondary)

            Text("·")
                .foregroundStyle(palette.textTertiary)

            HStack(spacing: 4) {
                Circle()
                    .fill(paceColor)
                    .frame(width: 5, height: 5)
                Text("\(summary.averageWPM)/\(summary.targetWPM) WPM")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
            }

            Text("·")
                .foregroundStyle(palette.textTertiary)

            Text("\(completionPercent)% (\(summary.spokenWordsCompleted)/\(summary.totalSpokenWords)w)")
                .font(.system(size: 10.5, design: .monospaced))
                .foregroundStyle(palette.textTertiary)

            if summary.retakeCount > 0 {
                Text("· \(summary.retakeCount)R")
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .help("\(summary.retakeCount) \(summary.retakeCount == 1 ? "retake" : "retakes")")
            }

            if summary.longestPauseSeconds >= 1.5 {
                Text(String(format: "· %.1fs", summary.longestPauseSeconds))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
                    .help(String(format: "Longest pause: %.1fs", summary.longestPauseSeconds))
            }

            if entry.markerCount > 0 {
                Text("· \(entry.markerCount)M")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
                    .help("\(entry.markerCount) NLE \(entry.markerCount == 1 ? "marker" : "markers")")
            }
        }
        .lineLimit(1)
        .minimumScaleFactor(0.88)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(spokenParts.joined(separator: ", "))
    }

    // MARK: - Footer (Inline Two-Step Confirmation)

    private func footerBar(scriptID: UUID, count: Int) -> some View {
        HStack(spacing: 8) {
            if confirmingClear {
                Text("Clear \(count) \(count == 1 ? "take" : "takes")?")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                Button("Cancel") {
                    confirmingClear = false
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .buttonStyle(.plain)

                Button {
                    confirmingClear = false
                    store.deleteTakes(forScriptID: scriptID)
                } label: {
                    Text("Clear All")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(Self.accessibleDangerFill, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                }
                .buttonStyle(.plain)
            } else {
                Spacer()

                Button {
                    confirmingClear = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "trash")
                            .font(.system(size: 10, weight: .medium))
                        Text("Clear Script Takes")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .foregroundStyle(palette.textSecondary)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    // MARK: - Helpers

    private func statusPill(label: String, dotColor: Color) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(dotColor)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(palette.textPrimary)
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(palette.canvasBackground, in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func paceIndicatorColor(for summary: TakeSummary) -> Color {
        guard summary.averageWPM > 0, summary.targetWPM > 0 else { return palette.textTertiary }
        let ratio = Double(summary.averageWPM) / Double(summary.targetWPM)
        if ratio < 0.85 { return palette.statusWarning }
        if ratio > 1.15 { return palette.accent }
        return palette.statusSuccess
    }

    private func roughCutRow(
        for entry: PersistedTakeEntry,
        takeNumber: Int,
        exportBaseTitle: String
    ) -> some View {
        let roughCutOptions = settings.roughCutOptions
        let roughCut = store.roughCutSummary(for: entry.id, options: roughCutOptions)
        let compactLabel = roughCut?.compactBadgeText ?? "Rough Cut ready"
        let fullTooltip = roughCut?.badgeText ?? "Export auto-cut rough-cut timeline (.fcpxml or .edl)"
        let spokenSummary = roughCut?.accessibilityDescription ?? "Rough cut ready for export."
        let hydrationTaskID = "\(entry.id.uuidString)|\(roughCutOptions.minSilenceToCutSeconds)|\(roughCutOptions.prePadSeconds)|\(roughCutOptions.postPadSeconds)"

        return HStack(spacing: 6) {
            HStack(spacing: 4) {
                Image(systemName: roughCut?.hasCuts == false ? "checkmark.circle" : "scissors")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(roughCut?.hasCuts == true ? palette.statusSuccess : palette.accentText)
                Text(compactLabel)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(spokenSummary)
            .help(fullTooltip)

            Spacer(minLength: 4)

            if presentationStyle == .embedded {
                StudioPopoverDropdownPill(
                    title: "JSON",
                    icon: "doc.text",
                    options: TakeExportFormat.transcriptFormats.map { format in
                        StudioPopoverActionOption(id: format.rawValue, title: format.label)
                    },
                    palette: palette
                ) { selectedRaw in
                    if let format = TakeExportFormat.transcriptFormats.first(where: { $0.rawValue == selectedRaw }) {
                        if let record = store.loadRecord(for: entry.id) {
                            onRequestExport(record, format, settings.takeExportFrameRate, exportBaseTitle, takeNumber)
                        } else {
                            store.refreshSidecarAvailability()
                        }
                    }
                }
                .accessibilityLabel("Export Take \(takeNumber) Transcript JSON")
                .accessibilityHint("Choose Clean Pass JSON, Full Take JSON, or Premiere Pro Static Transcript JSON")
                .help("Export exact-spelling word-aligned transcript (.json)")

                StudioPopoverDropdownPill(
                    title: "Rough Cut",
                    icon: "scissors",
                    accentText: true,
                    options: TakeExportFormat.roughCutFormats.map { format in
                        StudioPopoverActionOption(id: format.rawValue, title: format.label)
                    },
                    palette: palette
                ) { selectedRaw in
                    if let format = TakeExportFormat.roughCutFormats.first(where: { $0.rawValue == selectedRaw }) {
                        if let record = store.loadRecord(for: entry.id) {
                            onRequestExport(record, format, settings.takeExportFrameRate, exportBaseTitle, takeNumber)
                        } else {
                            store.refreshSidecarAvailability()
                        }
                    }
                }
                .accessibilityLabel("Export Take \(takeNumber) Rough Cut")
                .accessibilityHint("Choose Final Cut Pro XML, Final Cut Pro XML with disabled retakes, or CMX 3600 EDL")
                .help("Export pre-cut Rough Cut timeline (.fcpxml or .edl) at \(settings.takeExportFrameRate) fps")
            } else {
                Menu("JSON") {
                    ForEach(TakeExportFormat.transcriptFormats) { format in
                        Button(format.label) {
                            if let record = store.loadRecord(for: entry.id) {
                                onRequestExport(record, format, settings.takeExportFrameRate, exportBaseTitle, takeNumber)
                            } else {
                                store.refreshSidecarAvailability()
                            }
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Export Take \(takeNumber) Transcript JSON")
                .accessibilityHint("Choose Clean Pass JSON, Full Take JSON, or Premiere Pro Static Transcript JSON")
                .help("Export exact-spelling word-aligned transcript (.json)")

                Menu("Rough Cut") {
                    ForEach(TakeExportFormat.roughCutFormats) { format in
                        Button(format.label) {
                            if let record = store.loadRecord(for: entry.id) {
                                onRequestExport(record, format, settings.takeExportFrameRate, exportBaseTitle, takeNumber)
                            } else {
                                store.refreshSidecarAvailability()
                            }
                        }
                    }
                }
                .controlSize(.small)
                .fixedSize()
                .accessibilityLabel("Export Take \(takeNumber) Rough Cut")
                .accessibilityHint("Choose Final Cut Pro XML, Final Cut Pro XML with disabled retakes, or CMX 3600 EDL")
                .help("Export pre-cut Rough Cut timeline (.fcpxml or .edl) at \(settings.takeExportFrameRate) fps")
            }
        }
        .padding(.top, 2)
        .task(id: hydrationTaskID) {
            if store.cachedRoughCutOptions != roughCutOptions {
                try? await Task.sleep(for: .milliseconds(120))
                guard !Task.isCancelled else { return }
            }
            store.hydrateRoughCutSummaryIfNeeded(for: entry, options: roughCutOptions)
        }
    }

    private func isFormatDisabled(
        _ format: TakeExportFormat,
        for entry: PersistedTakeEntry,
        isMissingSidecar: Bool
    ) -> Bool {
        if isMissingSidecar { return true }
        return !format.isEnabled(hasCaptions: entry.hasCaptions, hasMarkers: entry.hasMarkers)
    }

    private func helpText(
        for format: TakeExportFormat,
        entry: PersistedTakeEntry,
        isMissingSidecar: Bool
    ) -> String {
        if isMissingSidecar {
            return "Sidecar file missing"
        }
        return format.disabledHelpText(hasCaptions: entry.hasCaptions, hasMarkers: entry.hasMarkers)
    }

    private func formattedTimestamp(_ date: Date) -> String {
        Self.timestampFormatter.string(from: date)
    }
}

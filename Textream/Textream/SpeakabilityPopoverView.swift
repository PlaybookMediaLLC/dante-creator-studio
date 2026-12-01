//
//  SpeakabilityPopoverView.swift
//  Dante for Creators
//

import Foundation
import SwiftUI

struct SpeakabilityPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme

    let report: SpeakabilityReport
    let currentPageIndex: Int
    let pages: [String]
    let configuration: SpeakabilityConfiguration
    let hasSelection: Bool
    let isFormatDisabled: Bool
    @Binding var includePronunciationHints: Bool
    let onSelectDiagnostic: (SpeakabilityDiagnostic) -> Void
    let onSwitchPage: (Int) -> Void
    let onFormat: () -> Void
    let onOpenSettings: () -> Void

    @State private var otherPagesWithIssues: [(pageIndex: Int, issueCount: Int)] = []

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var scoreColor: Color {
        let score = report.metrics.speakabilityScore
        if report.diagnostics.isEmpty && score >= 85 {
            return palette.statusSuccess
        }
        if score >= 65 {
            return palette.statusWarningText
        }
        return palette.statusDanger
    }

    private struct OtherPagesTaskKey: Equatable {
        let pages: [String]
        let currentPageIndex: Int
        let configuration: SpeakabilityConfiguration
    }

    private var otherPagesTaskKey: OtherPagesTaskKey {
        OtherPagesTaskKey(pages: pages, currentPageIndex: currentPageIndex, configuration: configuration)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            headerSection
            metricsStrip

            if report.isTruncated {
                truncatedNotice
            }

            if !otherPagesWithIssues.isEmpty {
                otherPagesBar(otherPagesWithIssues)
            }

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            diagnosticsSection

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            footerSection
        }
        .padding(14)
        .frame(width: 360)
        .background(palette.elevatedSurface)
        .task(id: otherPagesTaskKey) {
            guard pages.count > 1 else {
                otherPagesWithIssues = []
                return
            }
            let pagesSnapshot = pages
            let activeIdx = currentPageIndex
            let activeConfig = configuration
            let computed = await Task.detached(priority: .userInitiated) {
                pagesSnapshot.enumerated().compactMap { index, text -> (pageIndex: Int, issueCount: Int)? in
                    guard index != activeIdx else { return nil }
                    let count = SpeakabilityAnalyzer.analyze(text, configuration: activeConfig).diagnostics.count
                    return count > 0 ? (index, count) : nil
                }
            }.value
            guard !Task.isCancelled else { return }
            otherPagesWithIssues = computed
        }
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("Speakability")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    if pages.count > 1 {
                        Text("Page \(currentPageIndex + 1) of \(pages.count)")
                            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                Text(summarySubtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
            }

            Spacer(minLength: 8)

            Button {
                onOpenSettings()
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 24, height: 24)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .help("Open Speakability Linter settings")
            .accessibilityLabel("Speakability Linter settings")
        }
    }

    private var summarySubtitle: String {
        if report.metrics.spokenWordCount == 0 {
            return "Add script lines to measure read-aloud flow."
        }
        if report.diagnostics.isEmpty {
            return "Clean read-aloud pacing across this page."
        }
        let count = report.diagnostics.count
        return count == 1
            ? "1 pacing issue found · threshold \(configuration.sanitized.maxWordsPerSentence)w"
            : "\(count) pacing issues found · threshold \(configuration.sanitized.maxWordsPerSentence)w"
    }

    // MARK: - Metrics Strip

    private var metricsStrip: some View {
        HStack(spacing: 8) {
            metricTile(
                title: "Score",
                value: "\(report.metrics.speakabilityScore)",
                suffix: "/100",
                valueColor: scoreColor
            )
            metricTile(
                title: "Avg Sentence",
                value: report.metrics.sentenceCount > 0
                    ? String(format: "%.1f", report.metrics.averageSentenceLength)
                    : "–",
                suffix: report.metrics.sentenceCount > 0 ? "w" : "",
                valueColor: palette.textPrimary
            )
            metricTile(
                title: "Est. Breaths",
                value: "\(report.metrics.estimatedBreaths)",
                suffix: "",
                valueColor: palette.textPrimary
            )
        }
    }

    private func metricTile(title: String, value: String, suffix: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.textSecondary)
            HStack(alignment: .firstTextBaseline, spacing: 1.5) {
                Text(value)
                    .font(.system(size: 15, weight: .semibold, design: .monospaced))
                    .foregroundStyle(valueColor)
                if !suffix.isEmpty {
                    Text(suffix)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    // MARK: - Truncated Notice & Multi-Page Bar

    private var truncatedNotice: some View {
        HStack(spacing: 6) {
            Image(systemName: "info.circle")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(palette.statusWarningText)
            Text("Large script capped at \(SpeakabilityAnalyzer.maxAnalyzedUTF16Length.formatted()) characters or \(SpeakabilityAnalyzer.maxDiagnostics) highlights.")
                .font(.system(size: 11))
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 6)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.statusWarning.opacity(0.10), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func otherPagesBar(_ otherPages: [(pageIndex: Int, issueCount: Int)]) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Other pages with issues")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(otherPages, id: \.pageIndex) { item in
                        Button {
                            onSwitchPage(item.pageIndex)
                        } label: {
                            Text("P\(item.pageIndex + 1) · \(item.issueCount)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.statusWarningText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Page \(item.pageIndex + 1), \(item.issueCount) \(item.issueCount == 1 ? "issue" : "issues")")
                        .accessibilityHint("Switch to page \(item.pageIndex + 1)")
                    }
                }
            }
        }
    }

    // MARK: - Diagnostics List

    @ViewBuilder
    private var diagnosticsSection: some View {
        if report.diagnostics.isEmpty {
            HStack(spacing: 10) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(palette.statusSuccess)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Ready to read aloud")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("No breath traps, tongue-twisters, or dense walls of text detected.")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.vertical, 6)
        } else {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 6) {
                    ForEach(report.diagnostics) { diagnostic in
                        diagnosticRow(diagnostic)
                    }
                }
            }
            .frame(maxHeight: 240)
        }
    }

    private func diagnosticRow(_ diagnostic: SpeakabilityDiagnostic) -> some View {
        Button {
            onSelectDiagnostic(diagnostic)
        } label: {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: diagnostic.kind.systemImage)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.statusWarningText)
                    .frame(width: 18, height: 18)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(diagnostic.kind.label)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.statusWarningText)
                        Text(underlinePatternHint(for: diagnostic.kind))
                            .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.forward")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                    }

                    Text(diagnostic.headline)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !diagnostic.explanation.isEmpty && diagnostic.explanation != diagnostic.headline {
                        Text(diagnostic.explanation)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                            .truncationMode(.tail)
                    }
                }
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            diagnostic.explanation.isEmpty || diagnostic.explanation == diagnostic.headline
                ? "\(diagnostic.kind.label). \(diagnostic.headline)"
                : "\(diagnostic.kind.label). \(diagnostic.headline). \(diagnostic.explanation)"
        )
        .accessibilityHint("Jump to issue in script editor")
    }

    private func underlinePatternHint(for kind: SpeakabilityDiagnosticKind) -> String {
        switch kind {
        case .breathTrap:    return "solid"
        case .tongueTwister: return "dotted"
        case .wallOfText:    return "dashed"
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            Toggle(isOn: $includePronunciationHints) {
                Text("Add spoken number hints (e.g. $1,200 → [one thousand…])")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
            }
            .toggleStyle(.checkbox)

            Button {
                onFormat()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "wand.and.stars")
                        .font(.system(size: 11, weight: .semibold))
                    Text(hasSelection ? "Format Selection" : "Format for Teleprompter")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer(minLength: 4)
                    Text("⇧⌘F")
                        .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 7)
                .frame(maxWidth: .infinity)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isFormatDisabled)
            .opacity(isFormatDisabled ? 0.45 : 1)

            Text("Preserves [stage cues] · Undo anytime with ⌘Z")
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textSecondary)
        }
    }
}

import Foundation
import SwiftUI

struct SpeakabilitySheetView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss

    let report: SpeakabilityReport
    let configuration: SpeakabilityConfiguration
    let hasSelection: Bool
    let isFormatDisabled: Bool
    @Binding var includePronunciationHints: Bool
    let onSelectDiagnostic: (SpeakabilityDiagnostic) -> Void
    let onFormat: () -> Void
    let onOpenSettings: (() -> Void)?
    var onRewriteHardLinesWithAI: (() -> Void)? = nil
    var onExtractPronunciationsWithAI: (() -> Void)? = nil
    var onCritiquePacingWithAI: (() -> Void)? = nil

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

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    metricsStrip

                    if report.isTruncated {
                        truncatedBanner
                    }

                    diagnosticsSection

                    formatCard
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle("Speakability")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onOpenSettings {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            onOpenSettings()
                            dismiss()
                        } label: {
                            Image(systemName: "slider.horizontal.3")
                        }
                        .accessibilityLabel("Speakability Settings")
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                        .buttonStyle(.glassProminent)
                }
            }
        }
    }

    @ViewBuilder
    private var metricsStrip: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                metricTiles
            }
        } else {
            HStack(spacing: 10) {
                metricTiles
            }
        }
    }

    @ViewBuilder
    private var metricTiles: some View {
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

    private func metricTile(title: String, value: String, suffix: String, valueColor: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2.weight(.medium))
                .foregroundStyle(palette.textTertiary)
            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(value)
                    .font(.title3.weight(.bold).monospacedDigit())
                    .foregroundStyle(valueColor)
                if !suffix.isEmpty {
                    Text(suffix)
                        .font(.caption2.weight(.medium).monospacedDigit())
                        .foregroundStyle(palette.textTertiary)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .combine)
    }

    private var truncatedBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "info.circle")
                .foregroundStyle(palette.statusWarningText)
            Text("Large script capped at \(SpeakabilityAnalyzer.maxAnalyzedUTF16Length.formatted()) characters or \(SpeakabilityAnalyzer.maxDiagnostics) highlights.")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.statusWarning.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    @ViewBuilder
    private var diagnosticsSection: some View {
        if report.diagnostics.isEmpty {
            HStack(spacing: 12) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.statusSuccess)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Ready to read aloud")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("No breath traps (>\(configuration.sanitized.maxWordsPerSentence) words), tongue-twisters, or dense walls of text detected.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        } else {
            VStack(alignment: .leading, spacing: 8) {
                Text("\(report.diagnostics.count) \(report.diagnostics.count == 1 ? "ISSUE" : "ISSUES") FOUND")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)

                LazyVStack(alignment: .leading, spacing: 8) {
                    ForEach(report.diagnostics) { diagnostic in
                        diagnosticRow(diagnostic)
                    }
                }
            }
        }
    }

    private func diagnosticRow(_ diagnostic: SpeakabilityDiagnostic) -> some View {
        let a11yDescription: String
        if !diagnostic.explanation.isEmpty && diagnostic.explanation != diagnostic.headline {
            a11yDescription = "\(diagnostic.kind.label). \(diagnostic.headline). \(diagnostic.explanation)"
        } else {
            a11yDescription = "\(diagnostic.kind.label). \(diagnostic.headline)"
        }
        return Button {
            dismiss()
            onSelectDiagnostic(diagnostic)
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: diagnostic.kind.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.statusWarningText)
                    .frame(width: 22, height: 22)
                    .padding(.top, 1)

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(diagnostic.kind.label)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.statusWarningText)
                        Spacer(minLength: 4)
                        Image(systemName: "arrow.up.forward")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textTertiary)
                    }

                    Text(diagnostic.headline)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)

                    if !diagnostic.explanation.isEmpty && diagnostic.explanation != diagnostic.headline {
                        Text(diagnostic.explanation)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(a11yDescription)
        .accessibilityHint("Jump to issue in script editor")
    }

    private var formatCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            Toggle(isOn: $includePronunciationHints) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Add pronunciation hints")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                    Text("Adds Smart-Follow-safe cues like $1,200 [one thousand two hundred dollars].")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .tint(palette.accent)

            Button {
                dismiss()
                onFormat()
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "wand.and.stars")
                        .font(.subheadline.weight(.semibold))
                    Text(hasSelection ? "Format Selection" : "Format for Teleprompter")
                        .font(.headline)
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity, minHeight: 48)
                .background(palette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
            .buttonStyle(.plain)
            .disabled(isFormatDisabled)
            .opacity(isFormatDisabled ? 0.45 : 1)
            .accessibilityIdentifier("speakabilitySheetFormatButton")

            if onRewriteHardLinesWithAI != nil || onExtractPronunciationsWithAI != nil || onCritiquePacingWithAI != nil {
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        if let onRewriteHardLinesWithAI {
                            Button {
                                dismiss()
                                onRewriteHardLinesWithAI()
                            } label: {
                                Label("Rewrite Hard Lines", systemImage: "sparkles")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 40)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isFormatDisabled)
                            .accessibilityIdentifier("iosSpeakabilityAIRewriteButton")
                        }
                        if let onExtractPronunciationsWithAI {
                            Button {
                                dismiss()
                                onExtractPronunciationsWithAI()
                            } label: {
                                Label("Pronunciations", systemImage: "character.phonetic")
                                    .font(.caption.weight(.semibold))
                                    .frame(maxWidth: .infinity, minHeight: 40)
                            }
                            .buttonStyle(.bordered)
                            .disabled(isFormatDisabled)
                            .accessibilityIdentifier("iosSpeakabilityAIExtractPronunciationsButton")
                        }
                    }
                    if let onCritiquePacingWithAI {
                        Button {
                            dismiss()
                            onCritiquePacingWithAI()
                        } label: {
                            Label("Pre-Shoot Pacing Critique", systemImage: "metronome")
                                .font(.caption.weight(.semibold))
                                .frame(maxWidth: .infinity, minHeight: 40)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isFormatDisabled)
                        .accessibilityIdentifier("iosSpeakabilityAIPacingCritiqueButton")
                    }
                }
            }

            Text("Preserves [stage cues] · Native Undo supported")
                .font(.caption2)
                .foregroundStyle(palette.textTertiary)
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }
}

/// Compact 2-row floating overlay anchored at the bottom of the iOS script editor
/// so inspecting an underlined span or undoing a format never resizes `UITextView`.
struct SpeakabilityEditorOverlayPill: View {
    @Environment(\.colorScheme) private var colorScheme

    enum Content {
        case diagnostic(SpeakabilityDiagnostic)
        case formatUndo(summary: String, canUndo: Bool)
    }

    let content: Content
    let onInspectAll: (() -> Void)?
    let onUndo: (() -> Void)?
    let onDismiss: () -> Void

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        HStack(spacing: 8) {
            switch content {
            case .diagnostic(let diagnostic):
                let detail = diagnostic.explanation.isEmpty ? diagnostic.headline : diagnostic.explanation
                Image(systemName: diagnostic.kind.systemImage)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.statusWarningText)

                VStack(alignment: .leading, spacing: 2) {
                    Text(diagnostic.kind.label)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(palette.statusWarningText)
                        .lineLimit(1)
                    Text(detail)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 4)

                if let onInspectAll {
                    Button {
                        onInspectAll()
                    } label: {
                        Text("Tips")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Inspect all Speakability tips")
                }

            case .formatUndo(let summary, let canUndo):
                Image(systemName: "wand.and.stars")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accent)

                Text(summary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                if canUndo, let onUndo {
                    Button {
                        onUndo()
                    } label: {
                        Text("Undo")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .background(palette.accentSubtle, in: Capsule())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("speakabilityUndoButton")
                }
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss")
        }
        .padding(.leading, 12)
        .padding(.trailing, 2)
        .padding(.vertical, 6)
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.40 : 0.14), radius: 10, y: 4)
    }
}

//
//  AIScriptCopilotSheet.swift
//  Dante for Creators (macOS)
//
//  Review-before-apply Gemini AI sheet for Write & Rehearse script transformations:
//  - Draft Script from Brief (New Script menu)
//  - Tighten to Target Runtime, Insert Breathing & Stage Cues, 60s Shorts Cutdown,
//    Translate for Teleprompter (Format menu), and Rewrite Hard Lines (Rehearse stage)
//  - Line-by-line diff preview + Clean Preview toggle, `[LOCKED: ...]` preservation badge,
//    and full Swift Task cancellation.
//

import SwiftUI

struct AIScriptCopilotSheet: View {
    @Environment(\.dismiss) private var dismiss

    let action: AIScriptActionKind
    let scriptTitle: String
    let originalText: String
    let targetWPM: Int
    let presetName: String
    let speakabilityDiagnostics: [SpeakabilityDiagnostic]
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette
    let onApply: (String) -> Void

    @State private var briefText = ""
    @State private var targetSeconds = 180
    @State private var includeStageCues = true
    @State private var targetLanguage = "Spanish"
    @State private var targetWordBudget: Int
    @State private var showCleanPreview = false

    @State private var isGenerating = false
    @State private var result: AIScriptRewriteResult?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = ScriptAIService()

    private static let supportedLanguages = [
        "Spanish", "French", "German", "Portuguese", "Italian",
        "Japanese", "Korean", "Mandarin Chinese", "Arabic", "Hindi"
    ]

    private let hasPreviewResult: Bool

    init(
        action: AIScriptActionKind,
        scriptTitle: String,
        originalText: String,
        targetWPM: Int = 150,
        presetName: String = "YouTube Video",
        speakabilityDiagnostics: [SpeakabilityDiagnostic] = [],
        snapshot: GeminiSettingsSnapshot,
        palette: DantePalette,
        initialPreviewResult: AIScriptRewriteResult? = nil,
        initialBriefText: String = "",
        onApply: @escaping (String) -> Void
    ) {
        self.action = action
        self.scriptTitle = scriptTitle
        self.originalText = originalText
        self.targetWPM = max(90, min(240, targetWPM))
        self.presetName = presetName
        self.speakabilityDiagnostics = speakabilityDiagnostics
        self.snapshot = snapshot
        self.palette = palette
        self.hasPreviewResult = initialPreviewResult != nil
        self.onApply = onApply
        let currentWords = ScriptAIService.spokenWordCount(originalText)
        let defaultBudget = action == .shortsCutdown ? 135 : max(60, Int(Double(max(80, currentWords)) * 0.78))
        _targetWordBudget = State(initialValue: defaultBudget)
        _result = State(initialValue: initialPreviewResult)
        _briefText = State(initialValue: initialBriefText)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider().overlay(palette.borderSubtle)
            controlsBar
            Divider().overlay(palette.borderSubtle)
            contentArea
            Divider().overlay(palette.borderSubtle)
            footerBar
        }
        .frame(width: 740, height: 560)
        .background(palette.canvasBackground)
        .onAppear {
            if !hasPreviewResult && action.requiresExistingScript && action != .translateSpoken {
                runGeneration()
            }
        }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    // MARK: - Header

    private enum CopilotPreviewMode: String, CaseIterable, Identifiable {
        case diff = "Diff"
        case clean = "Clean Preview"
        var id: String { rawValue }
    }

    private var previewModeBinding: Binding<CopilotPreviewMode> {
        Binding(
            get: { showCleanPreview ? .clean : .diff },
            set: { showCleanPreview = ($0 == .clean) }
        )
    }

    private var headerBar: some View {
        DanteStudioSheetHeader(
            icon: action.systemImage,
            title: action.title,
            subtitle: action.subtitle,
            modelBadge: snapshot.resolvedModelID(for: .fastStructured),
            palette: palette,
            onClose: {
                requestGeneration &+= 1
                activeTask?.cancel()
                dismiss()
            }
        )
    }

    // MARK: - Controls

    @ViewBuilder
    private var controlsBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            if action == .draftFromBrief {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Topic brief or bullet points")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                    TextEditor(text: $briefText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textPrimary)
                        .scrollContentBackground(.hidden)
                        .frame(height: 82)
                        .padding(8)
                        .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .accessibilityLabel("Script topic brief")

                    HStack(spacing: 12) {
                        HStack(spacing: 3) {
                            ForEach([60, 180, 300, 480], id: \.self) { secs in
                                let label = secs == 60 ? "60s" : "\(secs / 60)m"
                                let selected = targetSeconds == secs
                                Button {
                                    targetSeconds = secs
                                } label: {
                                    Text(label)
                                        .font(.system(size: 11.5, weight: selected ? .semibold : .medium))
                                        .foregroundStyle(selected ? palette.textPrimary : palette.textSecondary)
                                        .padding(.horizontal, 10)
                                        .padding(.vertical, 4.5)
                                        .background(
                                            selected ? palette.activeTabBackground : Color.clear,
                                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        )
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                            }
                        }
                        .padding(3)
                        .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

                        Toggle("Include [stage cues]", isOn: $includeStageCues)
                            .toggleStyle(.checkbox)
                            .font(.caption)

                        Spacer()

                        DanteStudioButton(
                            isGenerating ? "Drafting…" : "Generate Draft",
                            icon: "sparkles",
                            style: .primary,
                            compact: true,
                            isDisabled: isGenerating || briefText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                            palette: palette
                        ) {
                            runGeneration()
                        }
                    }
                }
            } else {
                HStack(spacing: 12) {
                    if action == .tightenToBudget || action == .shortsCutdown {
                        let range = action == .shortsCutdown ? 80...180 : 50...2500
                        let step = action == .shortsCutdown ? 10 : 25
                        HStack(spacing: 0) {
                            Text("Target")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textTertiary)
                                .padding(.leading, 9)
                                .padding(.trailing, 6)

                            Button {
                                targetWordBudget = max(range.lowerBound, targetWordBudget - step)
                            } label: {
                                Image(systemName: "minus")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .frame(width: 24, height: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(targetWordBudget <= range.lowerBound)
                            .opacity(targetWordBudget <= range.lowerBound ? 0.35 : 1)
                            .accessibilityLabel("Decrease target word budget")

                            Text("\(targetWordBudget) words")
                                .font(.system(size: 11.5, weight: .semibold).monospacedDigit())
                                .foregroundStyle(palette.textPrimary)
                                .padding(.horizontal, 6)

                            Button {
                                targetWordBudget = min(range.upperBound, targetWordBudget + step)
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .frame(width: 24, height: 26)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .disabled(targetWordBudget >= range.upperBound)
                            .opacity(targetWordBudget >= range.upperBound ? 0.35 : 1)
                            .accessibilityLabel("Increase target word budget")
                        }
                        .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                    } else if action == .translateSpoken {
                        DanteStudioMenuPill(
                            icon: "globe",
                            options: Self.supportedLanguages,
                            selection: $targetLanguage,
                            palette: palette,
                            compact: true,
                            maxLabelWidth: 180
                        ) { $0 }
                        .accessibilityLabel("Target translation language")
                    }

                    if result != nil {
                        SettingsSegmentedPill(
                            options: CopilotPreviewMode.allCases,
                            selection: previewModeBinding,
                            palette: palette,
                            labelForOption: \.rawValue
                        )
                    }

                    Spacer()

                    DanteStudioButton(
                        isGenerating ? "Running…" : (result == nil ? "Run Gemini" : "Regenerate"),
                        icon: "sparkles",
                        style: .secondary,
                        compact: true,
                        isDisabled: isGenerating,
                        palette: palette
                    ) {
                        runGeneration()
                    }
                }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
        .background(palette.surface.opacity(0.45))
    }

    // MARK: - Content / Diff Preview

    @ViewBuilder
    private var contentArea: some View {
        if isGenerating {
            VStack(spacing: 12) {
                ProgressView()
                    .controlSize(.regular)
                Text("Generating with Gemini (\(snapshot.resolvedModelID(for: .fastStructured)))…")
                    .font(.callout.weight(.medium))
                    .foregroundStyle(palette.textPrimary)
                Text("Locked [LOCKED: ...] blocks are protected with single-use sentinels.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let errorMessage {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.statusDanger)
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                DanteStudioButton("Try Again", icon: "arrow.clockwise", style: .secondary, compact: true, palette: palette) {
                    runGeneration()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if let result {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text(result.summary)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)

                    Spacer()

                    if result.lockedBlockCount > 0 {
                        DanteStudioStatusPill(
                            label: "\(result.lockedBlockCount) [LOCKED] preserved",
                            color: palette.statusSuccess
                        )
                    }
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 9)
                .background(palette.surface.opacity(0.32))

                Divider().overlay(palette.borderSubtle)

                ScrollView {
                    if showCleanPreview || action == .draftFromBrief {
                        Text(result.proposedText)
                            .font(.system(size: 13.5, design: .default))
                            .foregroundStyle(palette.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(18)
                    } else {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(result.lineDiffs) { line in
                                diffRow(line)
                            }
                        }
                        .padding(16)
                    }
                }
            }
        } else {
            VStack(spacing: 8) {
                Image(systemName: "sparkles")
                    .font(.title2)
                    .foregroundStyle(palette.textTertiary)
                Text(action == .draftFromBrief
                    ? "Enter a brief above and click Generate Draft."
                    : "Choose your options above and click Run Gemini.")
                    .font(.callout)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func diffRow(_ line: AIScriptDiffLine) -> some View {
        let marker: String
        let bgColor: Color
        let fgColor: Color
        let railColor: Color
        switch line.kind {
        case .unchanged:
            marker = " "
            bgColor = Color.clear
            fgColor = palette.textSecondary
            railColor = Color.clear
        case .removed:
            marker = "−"
            bgColor = palette.statusDanger.opacity(palette.isDark ? 0.13 : 0.08)
            fgColor = palette.isDark ? Color(red: 1.0, green: 0.62, blue: 0.62) : palette.statusDanger
            railColor = palette.statusDanger.opacity(0.75)
        case .added:
            marker = "+"
            bgColor = palette.statusSuccess.opacity(palette.isDark ? 0.13 : 0.08)
            fgColor = palette.isDark ? Color(red: 0.56, green: 0.94, blue: 0.72) : palette.statusSuccess
            railColor = palette.statusSuccess.opacity(0.8)
        }
        return HStack(alignment: .top, spacing: 8) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(railColor)
                .frame(width: 2.5)
                .padding(.vertical, 2)
            Text(marker)
                .font(.system(size: 12, weight: .bold, design: .monospaced))
                .foregroundStyle(railColor == .clear ? palette.textTertiary : railColor)
                .frame(width: 12, alignment: .center)
            Text(line.text)
                .font(.system(size: 12.5, design: .monospaced))
                .foregroundStyle(fgColor)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(bgColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 10) {
            Text(action == .draftFromBrief
                 ? "Creates a new script without modifying your active draft."
                 : "Review before applying · ⌘Z undoes cleanly after applying.")
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textTertiary)
            Spacer()
            DanteStudioButton("Cancel", style: .secondary, palette: palette) {
                requestGeneration &+= 1
                activeTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            DanteStudioButton(
                action == .draftFromBrief ? "Create Script" : "Apply to Script",
                icon: "checkmark",
                style: .primary,
                isDisabled: result == nil || isGenerating || errorMessage != nil,
                palette: palette
            ) {
                if let proposed = result?.proposedText {
                    onApply(proposed)
                    dismiss()
                }
            }
            .accessibilityIdentifier("macAIScriptCopilotApplyButton")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
        .background(palette.surface)
    }

    // MARK: - Execution

    private func runGeneration() {
        requestGeneration &+= 1
        let expectedGeneration = requestGeneration
        activeTask?.cancel()
        isGenerating = true
        result = nil
        errorMessage = nil
        let currentSnapshot = snapshot
        let currentBrief = briefText
        let currentSeconds = targetSeconds
        let currentCues = includeStageCues
        let currentBudget = targetWordBudget
        let currentLang = targetLanguage
        let currentAction = action
        let currentText = originalText
        let currentWPM = targetWPM
        let currentPreset = presetName
        let diagnostics = speakabilityDiagnostics

        activeTask = Task {
            do {
                let output: AIScriptRewriteResult
                if currentAction == .draftFromBrief {
                    output = try await service.draftFromBrief(
                        brief: currentBrief,
                        presetName: currentPreset,
                        targetSeconds: currentSeconds,
                        targetWPM: currentWPM,
                        includeStageCues: currentCues,
                        snapshot: currentSnapshot
                    )
                } else {
                    output = try await service.transformScript(
                        action: currentAction,
                        scriptText: currentText,
                        targetWordBudget: currentBudget,
                        targetLanguage: currentLang,
                        speakabilityDiagnostics: diagnostics,
                        snapshot: currentSnapshot
                    )
                }
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    result = output
                    isGenerating = false
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    isGenerating = false
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    errorMessage = error.localizedDescription
                    isGenerating = false
                    activeTask = nil
                }
            }
        }
    }
}

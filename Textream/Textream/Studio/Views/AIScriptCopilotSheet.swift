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

    private var headerBar: some View {
        HStack(spacing: 10) {
            Image(systemName: action.systemImage)
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 30, height: 30)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(action.title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(action.subtitle)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
            }
            Spacer()

            Text(snapshot.resolvedModelID(for: .fastStructured))
                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.canvasBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
        .background(palette.surface)
    }

    // MARK: - Controls

    @ViewBuilder
    private var controlsBar: some View {
        VStack(alignment: .leading, spacing: 10) {
            if action == .draftFromBrief {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Topic brief or bullet points")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    TextEditor(text: $briefText)
                        .font(.system(size: 12.5))
                        .foregroundStyle(palette.textPrimary)
                        .scrollContentBackground(.hidden)
                        .frame(height: 82)
                        .padding(6)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .accessibilityLabel("Script topic brief")

                    HStack(spacing: 14) {
                        Picker("Length", selection: $targetSeconds) {
                            Text("60 sec").tag(60)
                            Text("3 min").tag(180)
                            Text("5 min").tag(300)
                            Text("8 min").tag(480)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 260)

                        Toggle("Include [stage cues]", isOn: $includeStageCues)
                            .toggleStyle(.checkbox)
                            .font(.caption)

                        Spacer()

                        Button {
                            runGeneration()
                        } label: {
                            Label(isGenerating ? "Drafting…" : "Generate Draft", systemImage: "sparkles")
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(palette.accent)
                        .controlSize(.small)
                        .disabled(isGenerating || briefText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                }
            } else {
                HStack(spacing: 12) {
                    if action == .tightenToBudget || action == .shortsCutdown {
                        let range = action == .shortsCutdown ? 80...180 : 50...2500
                        let step = action == .shortsCutdown ? 10 : 25
                        HStack(spacing: 6) {
                            Text("Target words:")
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                            Stepper(value: $targetWordBudget, in: range, step: step) {
                                Text("\(targetWordBudget)")
                                    .font(.caption.monospacedDigit().weight(.semibold))
                            }
                            .frame(width: 110)
                        }
                    } else if action == .translateSpoken {
                        Picker("Target Language", selection: $targetLanguage) {
                            ForEach(Self.supportedLanguages, id: \.self) { lang in
                                Text(lang).tag(lang)
                            }
                        }
                        .frame(width: 240)
                    }

                    if result != nil {
                        Picker("View", selection: $showCleanPreview) {
                            Text("Diff").tag(false)
                            Text("Clean Preview").tag(true)
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                        .frame(width: 190)
                    }

                    Spacer()

                    Button {
                        runGeneration()
                    } label: {
                        Label(
                            isGenerating ? "Running…" : (result == nil ? "Run Gemini" : "Regenerate"),
                            systemImage: "sparkles"
                        )
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isGenerating)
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
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.statusDanger)
                Text(errorMessage)
                    .font(.callout)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                Button("Try Again") {
                    runGeneration()
                }
                .buttonStyle(.bordered)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding()
        } else if let result {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 10) {
                    Text(result.summary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)

                    if result.lockedBlockCount > 0 {
                        Label(
                            "\(result.lockedBlockCount) [LOCKED] preserved",
                            systemImage: "lock.shield.fill"
                        )
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(palette.statusSuccess)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(palette.statusSuccess.opacity(0.14), in: Capsule())
                    }
                    Spacer()
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 8)
                .background(palette.surface.opacity(0.35))

                ScrollView {
                    if showCleanPreview || action == .draftFromBrief {
                        Text(result.proposedText)
                            .font(.system(size: 13.5, design: .default))
                            .foregroundStyle(palette.textPrimary)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(18)
                    } else {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(result.lineDiffs) { line in
                                diffRow(line)
                            }
                        }
                        .padding(14)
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
        let prefix: String
        let bgColor: Color
        let fgColor: Color
        switch line.kind {
        case .unchanged:
            prefix = "  "
            bgColor = Color.clear
            fgColor = palette.textSecondary
        case .removed:
            prefix = "− "
            bgColor = palette.statusDanger.opacity(0.14)
            fgColor = palette.statusDanger
        case .added:
            prefix = "+ "
            bgColor = palette.statusSuccess.opacity(0.14)
            fgColor = palette.statusSuccess
        }
        return Text("\(prefix)\(line.text)")
            .font(.system(size: 12.5, design: .monospaced))
            .foregroundStyle(fgColor)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(bgColor, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Text(action == .draftFromBrief
                 ? "Creates a new script in your library without modifying your current script."
                 : "Review before applying. Press ⌘Z after applying to undo this change.")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
            Spacer()
            Button("Cancel") {
                requestGeneration &+= 1
                activeTask?.cancel()
                dismiss()
            }
            .keyboardShortcut(.cancelAction)

            Button(action == .draftFromBrief ? "Create Script" : "Apply to Script") {
                if let proposed = result?.proposedText {
                    onApply(proposed)
                    dismiss()
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(palette.accent)
            .disabled(result == nil || isGenerating || errorMessage != nil)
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

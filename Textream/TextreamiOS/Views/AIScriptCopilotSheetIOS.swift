//
//  AIScriptCopilotSheetIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI sheet bringing full Phase 2 Gemini Script Copilot parity to iOS & iPadOS:
//  Draft from Brief, Tighten to Target Runtime, Insert Breathing & Stage Cues,
//  60s Shorts Cutdown, Translate for Teleprompter, and Rewrite Hard Lines with diff preview.
//

import SwiftUI

struct AIScriptCopilotSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let action: AIScriptActionKind
    let scriptTitle: String
    let originalText: String
    let targetWPM: Int
    let presetName: String
    let speakabilityDiagnostics: [SpeakabilityDiagnostic]
    let snapshot: GeminiSettingsSnapshot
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

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    init(
        action: AIScriptActionKind,
        scriptTitle: String,
        originalText: String,
        targetWPM: Int = 150,
        presetName: String = "YouTube Video",
        speakabilityDiagnostics: [SpeakabilityDiagnostic] = [],
        snapshot: GeminiSettingsSnapshot,
        onApply: @escaping (String) -> Void
    ) {
        self.action = action
        self.scriptTitle = scriptTitle
        self.originalText = originalText
        self.targetWPM = max(90, min(240, targetWPM))
        self.presetName = presetName
        self.speakabilityDiagnostics = speakabilityDiagnostics
        self.snapshot = snapshot
        self.onApply = onApply
        let currentWords = ScriptAIService.spokenWordCount(originalText)
        let defaultBudget = action == .shortsCutdown ? 135 : max(60, Int(Double(max(80, currentWords)) * 0.78))
        _targetWordBudget = State(initialValue: defaultBudget)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    controlsCard
                    resultArea
                }
                .padding(16)
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationTitle(action.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        requestGeneration &+= 1
                        activeTask?.cancel()
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(action == .draftFromBrief ? "Create" : "Apply") {
                        if let proposed = result?.proposedText {
                            onApply(proposed)
                            dismiss()
                        }
                    }
                    .disabled(result == nil || isGenerating || errorMessage != nil)
                    .accessibilityIdentifier("iosAIScriptCopilotApplyButton")
                }
            }
        }
        .onAppear {
            if action.requiresExistingScript && action != .translateSpoken {
                runGeneration()
            }
        }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    @ViewBuilder
    private var controlsCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(action.subtitle)
                .font(.caption)
                .foregroundStyle(palette.textSecondary)

            if action == .draftFromBrief {
                TextEditor(text: $briefText)
                    .scrollContentBackground(.hidden)
                    .foregroundStyle(palette.textPrimary)
                    .frame(minHeight: 96)
                    .padding(6)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .accessibilityLabel("Script topic brief")

                Picker("Length", selection: $targetSeconds) {
                    Text("60s").tag(60)
                    Text("3m").tag(180)
                    Text("5m").tag(300)
                    Text("8m").tag(480)
                }
                .pickerStyle(.segmented)

                Toggle("Include [stage cues]", isOn: $includeStageCues)
                    .font(.subheadline)

                DanteIOSButton(
                    isGenerating ? "Drafting…" : "Generate Draft",
                    icon: "sparkles",
                    style: .primary,
                    fullWidth: true,
                    isDisabled: isGenerating || briefText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                    palette: palette
                ) {
                    runGeneration()
                }
            } else {
                if action == .tightenToBudget || action == .shortsCutdown {
                    let range = action == .shortsCutdown ? 80...180 : 50...2500
                    let step = action == .shortsCutdown ? 10 : 25
                    Stepper("Target Words: \(targetWordBudget)", value: $targetWordBudget, in: range, step: step)
                        .font(.subheadline)
                } else if action == .translateSpoken {
                    Picker("Target Language", selection: $targetLanguage) {
                        ForEach(Self.supportedLanguages, id: \.self) { lang in
                            Text(lang).tag(lang)
                        }
                    }
                }

                HStack {
                    if result != nil {
                        Picker("View", selection: $showCleanPreview) {
                            Text("Diff").tag(false)
                            Text("Preview").tag(true)
                        }
                        .pickerStyle(.segmented)
                    }
                    DanteIOSButton(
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
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
    }

    @ViewBuilder
    private var resultArea: some View {
        if isGenerating {
            VStack(spacing: 10) {
                ProgressView()
                Text("Generating with Gemini (\(snapshot.resolvedModelID(for: .fastStructured)))…")
                    .font(.subheadline.weight(.medium))
                Text("Protected [LOCKED: ...] blocks are preserved verbatim.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 32)
        } else if let errorMessage {
            VStack(spacing: 10) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.title2)
                    .foregroundStyle(palette.statusDanger)
                Text(errorMessage)
                    .font(.subheadline)
                    .multilineTextAlignment(.center)
                DanteIOSButton("Try Again", style: .secondary, palette: palette) {
                    runGeneration()
                }
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 24)
        } else if let result {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(result.summary)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    if result.lockedBlockCount > 0 {
                        Label("\(result.lockedBlockCount) locked", systemImage: "lock.shield.fill")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.statusSuccess)
                    }
                }

                if showCleanPreview || action == .draftFromBrief {
                    Text(result.proposedText)
                        .font(.body)
                        .foregroundStyle(palette.textPrimary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(result.lineDiffs) { line in
                            let prefix = line.kind == .added ? "+ " : (line.kind == .removed ? "− " : "  ")
                            let color: Color = line.kind == .added
                                ? palette.statusSuccess
                                : (line.kind == .removed ? palette.statusDanger : palette.textSecondary)
                            let bg: Color = line.kind == .unchanged ? .clear : color.opacity(0.14)
                            Text("\(prefix)\(line.text)")
                                .font(.caption.monospaced())
                                .foregroundStyle(color)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(bg, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }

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

//
//  AIHookSuggestionsSheet.swift
//  Dante for Creators (macOS)
//
//  Generates 3 distinct, non-clickbait opening hooks (Curiosity Gap, Bold Claim,
//  Story Cold Open) from the active script and inserts selected hooks directly
//  into `HookVariantsStripView` (Hook A / B / C).
//

import SwiftUI

struct AIHookSuggestionsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptTitle: String
    let scriptText: String
    let existingHooks: [String]
    let targetWPM: Int
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette
    let onInsertHooks: ([String]) -> Void

    @State private var isLoading = false
    @State private var hooks: [AIHookSuggestion]
    @State private var selectedIDs: Set<String>
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let hasPreviewHooks: Bool
    private let service = ScriptAIService()

    init(
        scriptTitle: String,
        scriptText: String,
        existingHooks: [String],
        targetWPM: Int,
        snapshot: GeminiSettingsSnapshot,
        palette: DantePalette,
        initialPreviewHooks: [AIHookSuggestion]? = nil,
        onInsertHooks: @escaping ([String]) -> Void
    ) {
        self.scriptTitle = scriptTitle
        self.scriptText = scriptText
        self.existingHooks = existingHooks
        self.targetWPM = targetWPM
        self.snapshot = snapshot
        self.palette = palette
        self.hasPreviewHooks = initialPreviewHooks != nil
        self.onInsertHooks = onInsertHooks
        let seeded = initialPreviewHooks ?? []
        _hooks = State(initialValue: seeded)
        _selectedIDs = State(initialValue: Set(seeded.map(\.id)))
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "sparkles")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                    .frame(width: 30, height: 30)
                    .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Suggest Opening Hooks with Gemini")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Generate three grounded opening angles to test as Hook A, B, and C.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button {
                    runGeneration()
                } label: {
                    Label("Regenerate", systemImage: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isLoading)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.surface)

            Divider().overlay(palette.borderSubtle)

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Writing three distinct opening hooks…")
                        .font(.callout)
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
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 420)
                    Button("Try Again") { runGeneration() }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else {
                ScrollView {
                    LazyVStack(spacing: 10) {
                        ForEach(hooks) { hook in
                            hookCard(hook)
                        }
                    }
                    .padding(16)
                }
            }

            Divider().overlay(palette.borderSubtle)

            HStack {
                Text("Adds selected variants to your A/B Hook Strip (up to \(DanteScript.maxHookVariantsCount) total).")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
                Spacer()
                Button("Cancel") {
                    requestGeneration &+= 1
                    activeTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Add Selected Hooks") {
                    let chosen = hooks.filter { selectedIDs.contains($0.id) }.map(\.hookText)
                    onInsertHooks(chosen)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
                .disabled(selectedIDs.isEmpty || isLoading || errorMessage != nil)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.surface)
        }
        .frame(width: 620, height: 470)
        .background(palette.canvasBackground)
        .onAppear {
            if !hasPreviewHooks {
                runGeneration()
            }
        }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private func hookCard(_ hook: AIHookSuggestion) -> some View {
        let isSelected = selectedIDs.contains(hook.id)
        return Button {
            if isSelected {
                selectedIDs.remove(hook.id)
            } else {
                selectedIDs.insert(hook.id)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text(hook.angle)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(palette.accentSubtle, in: Capsule())
                        Spacer()
                        Text("~\(hook.estimatedSeconds)s")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    Text(hook.hookText)
                        .font(.callout)
                        .foregroundStyle(palette.textPrimary)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                    if !hook.rationale.isEmpty {
                        Text(hook.rationale)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .multilineTextAlignment(.leading)
                    }
                }
            }
            .padding(12)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? palette.accentText.opacity(0.5) : palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    private func runGeneration() {
        requestGeneration &+= 1
        let expectedGeneration = requestGeneration
        activeTask?.cancel()
        isLoading = true
        hooks = []
        selectedIDs = []
        errorMessage = nil
        let title = scriptTitle
        let text = scriptText
        let existing = existingHooks
        let wpm = targetWPM
        let snap = snapshot

        activeTask = Task {
            do {
                let pack = try await service.suggestHooks(
                    scriptText: text,
                    scriptTitle: title,
                    existingHooks: existing,
                    targetWPM: wpm,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    hooks = pack.hooks
                    selectedIDs = Set(pack.hooks.map(\.id))
                    isLoading = false
                    activeTask = nil
                }
            } catch is CancellationError {
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    isLoading = false
                    activeTask = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    errorMessage = error.localizedDescription
                    isLoading = false
                    activeTask = nil
                }
            }
        }
    }
}

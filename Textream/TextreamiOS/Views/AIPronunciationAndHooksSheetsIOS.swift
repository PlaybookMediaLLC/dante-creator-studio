//
//  AIPronunciationAndHooksSheetsIOS.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Native SwiftUI sheets for iOS/iPadOS Phase 2 parity:
//  - `AIHookSuggestionsSheetIOS`: 3 opening hook variants -> Hook A/B/C strip
//  - `AIPronunciationSuggestionsSheetIOS`: auto-extracted phonetic guides -> PronunciationDictionary
//

import SwiftUI

struct AIHookSuggestionsSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptTitle: String
    let scriptText: String
    let existingHooks: [String]
    let targetWPM: Int
    let snapshot: GeminiSettingsSnapshot
    let onInsertHooks: ([String]) -> Void

    @State private var isLoading = false
    @State private var hooks: [AIHookSuggestion] = []
    @State private var selectedIDs: Set<String> = []
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = ScriptAIService()

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("Writing opening hooks…")
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(palette.statusDanger)
                        Text(errorMessage)
                            .multilineTextAlignment(.center)
                        Button("Try Again") { runGeneration() }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                } else {
                    List(hooks) { hook in
                        let isSelected = selectedIDs.contains(hook.id)
                        Button {
                            if isSelected { selectedIDs.remove(hook.id) } else { selectedIDs.insert(hook.id) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(hook.angle)
                                            .font(.caption.weight(.bold))
                                            .foregroundStyle(palette.accentText)
                                        Spacer()
                                        Text("~\(hook.estimatedSeconds)s")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundStyle(.secondary)
                                    }
                                    Text(hook.hookText)
                                        .font(.subheadline)
                                        .foregroundStyle(.primary)
                                    if !hook.rationale.isEmpty {
                                        Text(hook.rationale)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Suggest Hooks")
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
                    Button("Add") {
                        let chosen = hooks.filter { selectedIDs.contains($0.id) }.map(\.hookText)
                        onInsertHooks(chosen)
                        dismiss()
                    }
                    .disabled(selectedIDs.isEmpty || isLoading || errorMessage != nil)
                }
            }
        }
        .onAppear { runGeneration() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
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

struct AIPronunciationSuggestionsSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptText: String
    let localeIdentifier: String
    let existingTerms: Set<String>
    let snapshot: GeminiSettingsSnapshot
    let onImportEntries: ([AIPronunciationSuggestion]) -> Void

    @State private var isLoading = false
    @State private var suggestions: [AIPronunciationSuggestion] = []
    @State private var selectedIDs: Set<String> = []
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = ScriptAIService()

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("Scanning for tricky pronunciations…")
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(palette.statusDanger)
                        Text(errorMessage)
                            .multilineTextAlignment(.center)
                        Button("Retry") { runExtraction() }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                } else if suggestions.isEmpty {
                    ContentUnavailableView(
                        "No Tricky Terms Found",
                        systemImage: "checkmark.seal",
                        description: Text("No new pronunciation entries were detected in this script.")
                    )
                } else {
                    List(suggestions) { item in
                        let isSelected = selectedIDs.contains(item.id)
                        Button {
                            if isSelected { selectedIDs.remove(item.id) } else { selectedIDs.insert(item.id) }
                        } label: {
                            HStack(alignment: .top, spacing: 10) {
                                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(item.term)
                                            .font(.subheadline.weight(.semibold))
                                        Text(item.displayPhoneticHint)
                                            .font(.caption.monospaced())
                                            .foregroundStyle(palette.accentText)
                                    }
                                    if !item.notes.isEmpty {
                                        Text(item.notes)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .navigationTitle("Extract Pronunciations")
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
                    Button("Add (\(selectedIDs.count))") {
                        let chosen = suggestions.filter { selectedIDs.contains($0.id) }
                        onImportEntries(chosen)
                        dismiss()
                    }
                    .disabled(selectedIDs.isEmpty || isLoading || errorMessage != nil)
                }
            }
        }
        .onAppear { runExtraction() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private func runExtraction() {
        requestGeneration &+= 1
        let expectedGeneration = requestGeneration
        activeTask?.cancel()
        isLoading = true
        suggestions = []
        selectedIDs = []
        errorMessage = nil
        let text = scriptText
        let locale = localeIdentifier
        let existing = existingTerms
        let snap = snapshot

        activeTask = Task {
            do {
                let pack = try await service.extractPronunciations(
                    scriptText: text,
                    localeIdentifier: locale,
                    existingTerms: existing,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    suggestions = pack.suggestions
                    selectedIDs = Set(pack.suggestions.map(\.id))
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

struct AIPacingCritiqueSheetIOS: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptText: String
    let targetWPM: Int
    let speakabilitySummary: String
    let snapshot: GeminiSettingsSnapshot

    @State private var isLoading = false
    @State private var critique: AIPacingCritique?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = ScriptAIService()

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        NavigationStack {
            Group {
                if isLoading {
                    ProgressView("Reviewing pacing and breath rhythm…")
                } else if let errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.title2)
                            .foregroundStyle(palette.statusDanger)
                        Text(errorMessage)
                            .multilineTextAlignment(.center)
                        Button("Try Again") { runCritique() }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                } else if let critique {
                    List {
                        Section("Overview") {
                            LabeledContent("Read Difficulty", value: critique.estimatedDifficulty)
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Verdict")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(critique.overallVerdict)
                                    .font(.subheadline)
                            }
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Energy Arc")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(critique.energyArcSummary)
                                    .font(.subheadline)
                            }
                        }

                        if !critique.hotspots.isEmpty {
                            Section("Pacing Hotspots") {
                                ForEach(critique.hotspots) { spot in
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text("\"\(spot.excerpt)\"")
                                            .font(.caption.italic())
                                        Text(spot.issue)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(palette.accentText)
                                        Text(spot.coachingTip)
                                            .font(.caption)
                                            .foregroundStyle(.secondary)
                                    }
                                    .padding(.vertical, 2)
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Pacing Critique")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        requestGeneration &+= 1
                        activeTask?.cancel()
                        dismiss()
                    }
                }
            }
        }
        .onAppear { runCritique() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private func runCritique() {
        requestGeneration &+= 1
        let expectedGeneration = requestGeneration
        activeTask?.cancel()
        isLoading = true
        critique = nil
        errorMessage = nil
        let text = scriptText
        let wpm = targetWPM
        let summary = speakabilitySummary
        let snap = snapshot

        activeTask = Task {
            do {
                let result = try await service.critiquePacing(
                    scriptText: text,
                    targetWPM: wpm,
                    speakabilitySummary: summary,
                    snapshot: snap
                )
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    guard requestGeneration == expectedGeneration else { return }
                    critique = result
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


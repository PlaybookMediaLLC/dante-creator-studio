//
//  AIPronunciationSuggestionsSheet.swift
//  Dante for Creators (macOS)
//
//  Gemini-powered pronunciation extractor sheet for Rehearse stage:
//  extracts tricky names, acronyms, and technical jargon from the active script
//  and imports selected guides directly into `PronunciationDictionary`.
//

import SwiftUI

struct AIPronunciationSuggestionsSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptText: String
    let localeIdentifier: String
    let existingTerms: Set<String>
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette
    let onImportEntries: ([AIPronunciationSuggestion]) -> Void

    @State private var isLoading = false
    @State private var suggestions: [AIPronunciationSuggestion] = []
    @State private var selectedIDs: Set<String> = []
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = ScriptAIService()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "character.phonetic")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                    .frame(width: 30, height: 30)
                    .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Extract Pronunciations with Gemini")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Detect tricky names, brands, and technical terms so Table Read and Smart Follow stay accurate.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .background(palette.surface)

            Divider().overlay(palette.borderSubtle)

            if isLoading {
                VStack(spacing: 10) {
                    ProgressView()
                    Text("Scanning script for tricky pronunciations…")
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
                    Button("Retry") { runExtraction() }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else if suggestions.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.seal.fill")
                        .font(.title2)
                        .foregroundStyle(palette.statusSuccess)
                    Text("No new tricky pronunciations detected in this script.")
                        .font(.callout.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    LazyVStack(spacing: 8) {
                        ForEach(suggestions) { item in
                            suggestionRow(item)
                        }
                    }
                    .padding(16)
                }
            }

            Divider().overlay(palette.borderSubtle)

            HStack {
                Text("\(selectedIDs.count) of \(suggestions.count) selected")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                Button("Cancel") {
                    requestGeneration &+= 1
                    activeTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)

                Button("Add Selected to Dictionary") {
                    let chosen = suggestions.filter { selectedIDs.contains($0.id) }
                    onImportEntries(chosen)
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
        .frame(width: 600, height: 460)
        .background(palette.canvasBackground)
        .onAppear { runExtraction() }
        .onDisappear {
            requestGeneration &+= 1
            activeTask?.cancel()
            activeTask = nil
        }
    }

    private func suggestionRow(_ item: AIPronunciationSuggestion) -> some View {
        let isSelected = selectedIDs.contains(item.id)
        return Button {
            if isSelected {
                selectedIDs.remove(item.id)
            } else {
                selectedIDs.insert(item.id)
            }
        } label: {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                    .padding(.top, 2)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 8) {
                        Text(item.term)
                            .font(.callout.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text(item.displayPhoneticHint)
                            .font(.caption.monospaced().weight(.medium))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(palette.accentSubtle, in: Capsule())
                        if let ipa = item.ipa, !ipa.isEmpty {
                            Text("/\(ipa)/")
                                .font(.caption2.monospaced())
                                .foregroundStyle(palette.textTertiary)
                        }
                    }
                    if !item.notes.isEmpty {
                        Text(item.notes)
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                    }
                }
                Spacer(minLength: 0)
            }
            .padding(10)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(isSelected ? palette.accentText.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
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

// MARK: - Pre-Shoot Pacing Critique Sheet (macOS)

struct AIPacingCritiqueSheet: View {
    @Environment(\.dismiss) private var dismiss

    let scriptText: String
    let targetWPM: Int
    let speakabilitySummary: String
    let snapshot: GeminiSettingsSnapshot
    let palette: DantePalette

    @State private var isLoading = false
    @State private var critique: AIPacingCritique?
    @State private var errorMessage: String?
    @State private var activeTask: Task<Void, Never>?
    @State private var requestGeneration: UInt64 = 0

    private let service = ScriptAIService()

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "metronome")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                    .frame(width: 30, height: 30)
                    .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text("Pre-Shoot Pacing Critique")
                        .font(.headline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Director-level read-aloud pacing notes before you hit Start Prompter (\(targetWPM) WPM).")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button {
                    runCritique()
                } label: {
                    Label("Refresh", systemImage: "arrow.clockwise")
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
                    Text("Reviewing pacing and breath rhythm…")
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
                    Button("Try Again") { runCritique() }
                        .buttonStyle(.bordered)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .padding()
            } else if let critique {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 8) {
                            Text("Read Difficulty:")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text(critique.estimatedDifficulty)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(palette.accentText)
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(palette.accentSubtle, in: Capsule())
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Overall Verdict")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text(critique.overallVerdict)
                                .font(.callout)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Energy Arc")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text(critique.energyArcSummary)
                                .font(.callout)
                                .foregroundStyle(palette.textPrimary)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))

                        if !critique.hotspots.isEmpty {
                            Text("Pacing Hotspots")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textSecondary)

                            ForEach(critique.hotspots) { spot in
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("\"\(spot.excerpt)\"")
                                        .font(.caption.italic())
                                        .foregroundStyle(palette.textPrimary)
                                    Text(spot.issue)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.accentText)
                                    Text(spot.coachingTip)
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                }
                                .padding(10)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                            }
                        }
                    }
                    .padding(16)
                }
            }

            Divider().overlay(palette.borderSubtle)

            HStack {
                Spacer()
                Button("Done") {
                    requestGeneration &+= 1
                    activeTask?.cancel()
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                .buttonStyle(.borderedProminent)
                .tint(palette.accent)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 12)
            .background(palette.surface)
        }
        .frame(width: 600, height: 470)
        .background(palette.canvasBackground)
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


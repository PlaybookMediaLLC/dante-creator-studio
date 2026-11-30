//
//  PronunciationEditorSheet.swift
//  Dante for Creators
//
//  Keyboard-accessible (`⇧⌘P`) custom pronunciation & speakability quick-fix sheet (`#97`, `#29`, `#39`).
//  Surfaces `SpeakabilityAnalyzer` OOV/acronym warnings, supports personal & per-project overrides,
//  validates custom IPA against Kokoro Misaki rules, and never mutates displayed script spelling.
//

import DanteSynthesisKit
import SwiftUI

struct PronunciationEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptID: UUID?
    let rawScriptText: String
    let localeIdentifier: String
    @Binding var dictionary: PronunciationDictionary
    let onSave: (PronunciationDictionary) -> Void

    @State private var term: String = ""
    @State private var spokenAlias: String = ""
    @State private var ipaOverride: String = ""
    @State private var asrAliasesText: String = ""
    @State private var isProjectScoped: Bool = true
    @State private var validationError: String?

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }
    private var speakabilityReport: SpeakabilityReport {
        SpeakabilityAnalyzer.analyze(
            rawText: rawScriptText,
            dictionary: dictionary,
            scriptID: scriptID,
            localeIdentifier: localeIdentifier
        )
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !speakabilityReport.issues.isEmpty {
                        speakabilityCard
                    }
                    entryFormCard
                    existingEntriesCard
                }
                .padding(20)
            }
            .background(palette.canvasBackground)
            .navigationTitle("Pronunciations & Speakability")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 520, minHeight: 500)
        #endif
    }

    private var speakabilityCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Detected Speakability Suggestions")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            ForEach(speakabilityReport.issues.prefix(6)) { issue in
                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(issue.kind.title): \(issue.term)")
                            .font(.caption.weight(.semibold))
                        Text(issue.suggestion)
                            .font(.caption2)
                            .foregroundStyle(palette.textSecondary)
                    }
                    Spacer()
                    if issue.kind.offersPronunciationQuickFix {
                        Button("Configure") {
                            term = issue.term
                            validationError = nil
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .frame(minHeight: 44)
                    }
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var entryFormCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Add or Update Pronunciation")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            TextField("Script term (e.g. DaVinci, Kubernetes, C++)", text: $term)
                .textFieldStyle(.roundedBorder)
            TextField("Spoken alias for TTS (e.g. Da Vinchi)", text: $spokenAlias)
                .textFieldStyle(.roundedBorder)
            TextField("Optional Misaki / IPA (e.g. ʤˈɪf — no periods)", text: $ipaOverride)
                .textFieldStyle(.roundedBorder)
            TextField("Optional Smart Follow ASR aliases (comma-separated)", text: $asrAliasesText)
                .textFieldStyle(.roundedBorder)

            if scriptID != nil {
                Toggle("Apply only to this script (Project override)", isOn: $isProjectScoped)
                    .font(.caption)
            }

            if let validationError {
                Text(validationError)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Button {
                saveEntry()
            } label: {
                Label("Save Pronunciation", systemImage: "checkmark.circle.fill")
                    .frame(minHeight: 44)
                    .padding(.horizontal, 14)
            }
            .buttonStyle(.borderedProminent)
            .disabled(term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var existingEntriesCard: some View {
        let resolved = dictionary.resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
        return VStack(alignment: .leading, spacing: 8) {
            Text("Active Dictionary (\(resolved.count))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            if resolved.isEmpty {
                Text("No custom pronunciations configured yet. Your script text is never modified.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            } else {
                ForEach(resolved) { entry in
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.term)
                                .font(.caption.weight(.semibold))
                            let detail = [entry.synthesisSpokenAlias, entry.synthesisIPA]
                                .compactMap { $0 }
                                .filter { !$0.isEmpty }
                                .joined(separator: " · ")
                            if !detail.isEmpty {
                                Text(detail)
                                    .font(.caption2)
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }
                        Spacer()
                        Button(role: .destructive) {
                            deleteEntry(entry)
                        } label: {
                            Image(systemName: "trash")
                                .frame(minWidth: 44, minHeight: 44)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Delete pronunciation for \(entry.term)")
                    }
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func saveEntry() {
        let cleanTerm = term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTerm.isEmpty else { return }

        var validatedIPA: String?
        let rawIPA = ipaOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawIPA.isEmpty {
            do {
                validatedIPA = try SpeechSynthesisPlanner.validateAndNormalizeIPA(rawIPA)
            } catch {
                validationError = error.localizedDescription
                return
            }
        }

        let aliases = asrAliasesText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let scope: PronunciationScope = (isProjectScoped && scriptID != nil) ? .project(scriptID!) : .personal

        let newEntry = PronunciationEntry(
            term: cleanTerm,
            asrRecognitionAliases: aliases,
            synthesisSpokenAlias: spokenAlias.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : spokenAlias,
            synthesisIPA: validatedIPA,
            localeIdentifier: localeIdentifier,
            scope: scope
        )

        var updated = dictionary
        updated.entries.removeAll { $0.normalizedTermKey == newEntry.normalizedTermKey && $0.scope == scope }
        updated.entries.append(newEntry)
        dictionary = updated
        onSave(updated)

        term = ""
        spokenAlias = ""
        ipaOverride = ""
        asrAliasesText = ""
        validationError = nil
    }

    private func deleteEntry(_ entry: PronunciationEntry) {
        var updated = dictionary
        if let idx = updated.entries.firstIndex(where: { $0.id == entry.id }) {
            updated.entries[idx].deletedAt = Date()
            updated.entries[idx].updatedAt = Date()
        }
        dictionary = updated
        onSave(updated)
    }
}

//
//  PronunciationEditorSheet.swift
//  Dante for Creators
//
//  Keyboard-accessible (`⇧⌘P`) custom pronunciation & speakability quick-fix sheet (`#97`, `#29`, `#39`).
//  Surfaces `SpeakabilityAnalyzer` OOV/acronym warnings, supports personal & per-project overrides,
//  teleprompter phonetic guides (`displayPhoneticHint`), Smart Follow ASR aliases, explicit edit-in-place,
//  Kokoro Misaki IPA validation, and never mutates displayed script spelling.
//

import DanteSynthesisKit
import SwiftUI

struct PronunciationEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    let scriptID: UUID?
    let rawScriptText: String
    let localeIdentifier: String
    var allowedKokoroVocabulary: Set<Character>? = nil
    @Binding var dictionary: PronunciationDictionary
    let onSave: (PronunciationDictionary) -> Void

    @State private var editingEntryID: UUID? = nil
    @State private var term: String = ""
    @State private var displayPhoneticHint: String = ""
    @State private var asrAliasesText: String = ""
    @State private var spokenAlias: String = ""
    @State private var ipaOverride: String = ""
    @State private var isProjectScoped: Bool = false
    @State private var showTTSOverrides: Bool = false
    @State private var validationError: String?
    @State private var scrollToFormRevision: Int = 0
    @State private var speakabilityReport: SpeakabilityReport = SpeakabilityReport(
        issues: [],
        totalSpokenWords: 0,
        longSentenceCount: 0,
        unconfiguredPronunciationTerms: [],
        elapsedMilliseconds: 0
    )

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    private var editingEntry: PronunciationEntry? {
        guard let editingEntryID else { return nil }
        return dictionary.entries.first(where: { $0.id == editingEntryID && !$0.isDeleted })
    }

    var body: some View {
        NavigationStack {
            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        if !speakabilityReport.issues.isEmpty {
                            speakabilityCard
                        }
                        entryFormCard
                            .id("entryFormCard")
                        existingEntriesCard
                    }
                    .padding(20)
                }
                .onChange(of: scrollToFormRevision) { _, _ in
                    withAnimation(.easeInOut(duration: 0.2)) {
                        proxy.scrollTo("entryFormCard", anchor: .top)
                    }
                }
            }
            .background(palette.canvasBackground)
            .navigationTitle("Pronunciations & Speakability")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                refreshSpeakabilityReport()
            }
            .onChange(of: dictionary) { _, updated in
                refreshSpeakabilityReport()
                if let currentID = editingEntryID,
                   !updated.entries.contains(where: { $0.id == currentID && !$0.isDeleted }) {
                    resetForm()
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 540, minHeight: 540)
        #endif
    }

    private func refreshSpeakabilityReport() {
        speakabilityReport = SpeakabilityAnalyzer.analyze(
            rawText: rawScriptText,
            dictionary: dictionary,
            scriptID: scriptID,
            localeIdentifier: localeIdentifier
        )
    }

    private var speakabilityCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Detected Speakability Suggestions")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            ForEach(speakabilityReport.issues.prefix(6)) { issue in
                ViewThatFits(in: .horizontal) {
                    HStack(alignment: .top, spacing: 10) {
                        issueSummary(issue)
                        Spacer()
                        configureIssueButton(issue)
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        issueSummary(issue)
                        configureIssueButton(issue)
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

    private func issueSummary(_ issue: SpeakabilityIssue) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("\(issue.kind.title): \(issue.term)")
                .font(.caption.weight(.semibold))
            Text(issue.suggestion)
                .font(.caption2)
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    @ViewBuilder
    private func configureIssueButton(_ issue: SpeakabilityIssue) -> some View {
        if issue.kind.offersPronunciationQuickFix {
            Button {
                configureTermFromSpeakability(issue.term)
            } label: {
                Text("Configure")
                    .font(.caption)
                    .frame(minWidth: 44, minHeight: 44)
                    .padding(.horizontal, 10)
            }
            .buttonStyle(.bordered)
            .accessibilityLabel("Configure pronunciation for \(issue.term)")
        }
    }

    private var entryFormCard: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(editingEntry != nil ? "Edit Pronunciation" : "Add Pronunciation")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                if editingEntry != nil {
                    Button {
                        resetForm()
                    } label: {
                        Text("Cancel Edit")
                            .font(.caption.weight(.medium))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel("Cancel editing pronunciation")
                }
            }

            if let editingEntry {
                HStack(spacing: 6) {
                    Image(systemName: "pencil.circle.fill")
                        .foregroundStyle(palette.accentText)
                    Text("Editing “\(editingEntry.term)”")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textSecondary)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Script term")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                TextField("e.g. NVIDIA, Kubernetes, DaVinci Resolve", text: $term)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Script term")
                    .accessibilityHint("Exact word or phrase as written in your script")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Phonetic guide (shown above word on teleprompter)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                TextField("e.g. en-VID-ee-uh, koo-ber-NET-eez", text: $displayPhoneticHint)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Phonetic guide shown above word on teleprompter")
                    .accessibilityHint("Subtle phonetic annotation displayed above matched words while reading")
            }

            let trimmedTerm = PronunciationEntryLimits.sanitizeTerm(term)
            let trimmedHint = PronunciationEntryLimits.sanitizeText(
                displayPhoneticHint,
                maxLength: PronunciationEntryLimits.maxDisplayPhoneticHintLength
            )
            if !trimmedTerm.isEmpty && !trimmedHint.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Teleprompter preview")
                        .font(.caption2)
                        .foregroundStyle(palette.textSecondary)
                    VStack(spacing: 1) {
                        Text(trimmedHint)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        Text(trimmedTerm)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Teleprompter preview: \(trimmedTerm), pronounced \(trimmedHint)")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Speech recognition aliases (comma-separated, optional)")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                TextField("e.g. en vidia, in vidia, kube er net ease", text: $asrAliasesText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Speech recognition aliases, comma-separated")
                    .accessibilityHint("Alternate transcriptions recognized by Smart Follow without stalling")
            }

            DisclosureGroup("Voiceover & TTS Overrides (Optional)", isExpanded: $showTTSOverrides) {
                VStack(alignment: .leading, spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Spoken alias for TTS")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        TextField("e.g. En Vidia, Da Vinchi", text: $spokenAlias)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Spoken alias for text-to-speech")
                    }

                    VStack(alignment: .leading, spacing: 4) {
                        Text("Misaki / IPA override (no periods)")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        TextField("e.g. ʤˈɪf", text: $ipaOverride)
                            .textFieldStyle(.roundedBorder)
                            .accessibilityLabel("Misaki or IPA override")
                    }
                }
                .padding(.top, 8)
            }
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.textSecondary)

            if scriptID != nil {
                Toggle("Apply only to this script (Project override)", isOn: $isProjectScoped)
                    .font(.caption)
                    .accessibilityHint("When off, this term syncs in your personal dictionary across all scripts")
            }

            if let validationError {
                Label(validationError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.statusDanger)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityLabel("Validation error: \(validationError)")
            }

            Button {
                saveEntry()
            } label: {
                Label(
                    editingEntry != nil ? "Update Pronunciation" : "Save Pronunciation",
                    systemImage: "checkmark.circle.fill"
                )
                .frame(minWidth: 44, minHeight: 44)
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
        return VStack(alignment: .leading, spacing: 10) {
            Text("Active Dictionary (\(resolved.count))")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            if resolved.isEmpty {
                Text("No custom pronunciations configured yet. Your script text is never modified.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
            } else {
                ForEach(resolved) { entry in
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 10) {
                            entrySummary(entry)
                            Spacer(minLength: 8)
                            entryActionButtons(entry)
                        }
                        VStack(alignment: .leading, spacing: 6) {
                            entrySummary(entry)
                            entryActionButtons(entry)
                        }
                    }
                    .padding(.vertical, 4)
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

    private func entrySummary(_ entry: PronunciationEntry) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(entry.term)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(entry.scope == .personal ? "Personal" : "Project")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.canvasBackground, in: Capsule())
            }
            if let hint = entry.displayPhoneticHint, !hint.isEmpty {
                Text(hint)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.accentText)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !entry.asrRecognitionAliases.isEmpty {
                Text("Aliases: \(entry.asrRecognitionAliases.joined(separator: ", "))")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            let ttsDetail = [entry.synthesisSpokenAlias, entry.synthesisIPA]
                .compactMap { $0 }
                .filter { !$0.isEmpty }
                .joined(separator: " · ")
            if !ttsDetail.isEmpty {
                Text("TTS: \(ttsDetail)")
                    .font(.caption2)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private func entryActionButtons(_ entry: PronunciationEntry) -> some View {
        HStack(spacing: 4) {
            Button {
                beginEditing(entry)
            } label: {
                Image(systemName: "pencil")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Edit pronunciation for \(entry.term)")

            Button(role: .destructive) {
                deleteEntry(entry)
            } label: {
                Image(systemName: "trash")
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Delete pronunciation for \(entry.term)")
        }
    }

    private func beginEditing(_ entry: PronunciationEntry) {
        editingEntryID = entry.id
        term = entry.term
        displayPhoneticHint = entry.displayPhoneticHint ?? ""
        asrAliasesText = entry.asrRecognitionAliases.joined(separator: ", ")
        spokenAlias = entry.synthesisSpokenAlias ?? ""
        ipaOverride = entry.synthesisIPA ?? ""
        isProjectScoped = (entry.scope != .personal)
        showTTSOverrides = (entry.synthesisSpokenAlias != nil || entry.synthesisIPA != nil)
        validationError = nil
        scrollToFormRevision &+= 1
    }

    private func configureTermFromSpeakability(_ suggestedTerm: String) {
        let normalizedKey = PronunciationEntryLimits.sanitizeTerm(suggestedTerm).lowercased()
        let resolved = dictionary.resolvedEntries(for: scriptID, localeIdentifier: localeIdentifier)
        if let existing = resolved.first(where: { $0.normalizedTermKey == normalizedKey }) {
            beginEditing(existing)
        } else {
            resetForm()
            term = suggestedTerm
            scrollToFormRevision &+= 1
        }
    }

    private func resetForm() {
        editingEntryID = nil
        term = ""
        displayPhoneticHint = ""
        asrAliasesText = ""
        spokenAlias = ""
        ipaOverride = ""
        isProjectScoped = false
        showTTSOverrides = false
        validationError = nil
    }

    private func saveEntry() {
        let cleanTerm = PronunciationEntryLimits.sanitizeTerm(term)
        guard !cleanTerm.isEmpty else {
            validationError = "Script term cannot be empty."
            return
        }

        var validatedIPA: String?
        let rawIPA = ipaOverride.trimmingCharacters(in: .whitespacesAndNewlines)
        if !rawIPA.isEmpty {
            do {
                validatedIPA = try SpeechSynthesisPlanner.validateAndNormalizeIPA(
                    rawIPA,
                    allowedVocabulary: allowedKokoroVocabulary
                )
            } catch {
                validationError = error.localizedDescription
                return
            }
        }

        let cleanHint = PronunciationEntryLimits.sanitizeText(
            displayPhoneticHint,
            maxLength: PronunciationEntryLimits.maxDisplayPhoneticHintLength
        )
        let aliases = PronunciationEntryLimits.sanitizeAliases(
            asrAliasesText
                .split(separator: ",")
                .map { String($0) }
        )
        let cleanSpoken = PronunciationEntryLimits.sanitizeText(
            spokenAlias,
            maxLength: PronunciationEntryLimits.maxSynthesisSpokenAliasLength
        )

        guard !cleanHint.isEmpty || !aliases.isEmpty || !cleanSpoken.isEmpty || validatedIPA != nil else {
            validationError = "Add a phonetic guide, speech recognition alias, or TTS override."
            return
        }

        let scope: PronunciationScope
        if isProjectScoped, let scriptID {
            scope = .project(scriptID)
        } else {
            scope = .personal
        }

        let existing = editingEntry
        let newEntry = PronunciationEntry(
            id: existing?.id ?? UUID(),
            term: cleanTerm,
            displayPhoneticHint: cleanHint.isEmpty ? nil : cleanHint,
            asrRecognitionAliases: aliases,
            synthesisSpokenAlias: cleanSpoken.isEmpty ? nil : cleanSpoken,
            synthesisIPA: validatedIPA,
            mandarinPinyin: existing?.mandarinPinyin,
            mandarinBopomofo: existing?.mandarinBopomofo,
            localeIdentifier: existing?.localeIdentifier ?? localeIdentifier,
            scope: scope
        )

        var updated = dictionary
        updated.upsert(newEntry, replacingID: existing?.id, mergeAliasesOnly: false)
        dictionary = updated
        onSave(updated)
        resetForm()
    }

    private func deleteEntry(_ entry: PronunciationEntry) {
        var updated = dictionary
        updated.deleteEntry(id: entry.id)
        dictionary = updated
        onSave(updated)
        if editingEntryID == entry.id {
            resetForm()
        }
    }
}

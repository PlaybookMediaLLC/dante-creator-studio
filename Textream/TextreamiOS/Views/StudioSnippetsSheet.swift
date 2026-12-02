//
//  StudioSnippetsSheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  iOS/iPadOS adaptive slash-command snippet tray (compact horizontal chip bar on
//  iPhone / compact width; compact vertical list on iPad) and Studio Snippets CRUD sheet.
//

import SwiftUI
import UIKit

struct SlashCommandTrayView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    let query: String
    let matches: [StudioSnippet]
    let selectedIndex: Int
    let onSelect: (StudioSnippet) -> Void
    let onCreateWithTrigger: (String) -> Void
    let onDismiss: () -> Void

    private var palette: DantePalette {
        DantePalette.forScheme(colorScheme)
    }

    private var increaseContrast: Bool {
        colorSchemeContrast == .increased
    }

    var body: some View {
        let lockedStyle = DanteLockedBlockStyle.editor(
            isDark: colorScheme == .dark,
            increaseContrast: increaseContrast
        )

        Group {
            if horizontalSizeClass == .regular {
                regularPopoverCard(lockedStyle: lockedStyle)
            } else {
                compactChipBar(lockedStyle: lockedStyle)
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Studio Snippets Autocomplete")
        .accessibilityIdentifier("iosSlashCommandTray")
        .onAppear {
            announceMatches()
        }
        .onChange(of: matches.count) { _, _ in
            announceMatches()
        }
    }

    private func compactChipBar(lockedStyle: DanteLockedBlockStyle.EditorTokens) -> some View {
        HStack(spacing: 6) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if matches.isEmpty {
                        Button {
                            onCreateWithTrigger(query)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "plus.circle.fill")
                                    .font(.caption.weight(.semibold))
                                Text(query.isEmpty ? "New Snippet" : "Create /\(StudioSnippet.normalizeTrigger(query))")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(palette.accentSubtle, in: Capsule())
                        }
                        .buttonStyle(.plain)
                    } else {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, snippet in
                            let isSelected = index == selectedIndex
                            Button {
                                onSelect(snippet)
                            } label: {
                                HStack(spacing: 5) {
                                    if snippet.isLocked {
                                        Image(systemName: "lock.fill")
                                            .font(.caption2.weight(.bold))
                                            .foregroundStyle(lockedStyle.delimiterColor.swiftUIColor)
                                    }
                                    Text(snippet.displayTrigger)
                                        .font(.caption.weight(.semibold).monospaced())
                                        .foregroundStyle(
                                            snippet.isLocked
                                                ? lockedStyle.delimiterColor.swiftUIColor
                                                : palette.accentText
                                        )
                                    Text(snippet.title)
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .frame(minHeight: 44)
                                .background(
                                    snippet.isLocked
                                        ? lockedStyle.contentBackground.swiftUIColor
                                        : (isSelected ? palette.activeTabBackground : palette.surface),
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(
                                            isSelected ? palette.accent : palette.borderSubtle,
                                            lineWidth: isSelected ? 1.5 : 1
                                        )
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(
                                snippet.isLocked
                                    ? "\(snippet.displayTrigger), \(snippet.title), Locked Verbatim"
                                    : "\(snippet.displayTrigger), \(snippet.title)"
                            )
                        }
                    }
                }
                .padding(.horizontal, 10)
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss snippets")
        }
        .frame(height: 48)
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 8, y: 3)
    }

    private func regularPopoverCard(lockedStyle: DanteLockedBlockStyle.EditorTokens) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "text.badge.plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(query.isEmpty ? "Studio Snippets" : "Snippets matching /\(query)")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                Button {
                    onDismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 32, height: 32)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss snippets")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if matches.isEmpty {
                Button {
                    onCreateWithTrigger(query)
                } label: {
                    Label(
                        query.isEmpty ? "Create a Snippet…" : "Create /\(StudioSnippet.normalizeTrigger(query)) Snippet…",
                        systemImage: "plus.circle.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(matches.enumerated()), id: \.element.id) { index, snippet in
                            let isSelected = index == selectedIndex
                            Button {
                                onSelect(snippet)
                            } label: {
                                HStack(spacing: 10) {
                                    Text(snippet.displayTrigger)
                                        .font(.subheadline.weight(.semibold).monospaced())
                                        .foregroundStyle(
                                            snippet.isLocked
                                                ? lockedStyle.delimiterColor.swiftUIColor
                                                : palette.accentText
                                        )
                                    VStack(alignment: .leading, spacing: 2) {
                                        HStack(spacing: 6) {
                                            Text(snippet.title)
                                                .font(.subheadline.weight(.semibold))
                                                .foregroundStyle(palette.textPrimary)
                                                .lineLimit(1)
                                            if snippet.isLocked {
                                                Label("Locked", systemImage: "lock.fill")
                                                    .font(.caption2.weight(.semibold))
                                                    .foregroundStyle(lockedStyle.delimiterColor.swiftUIColor)
                                                    .padding(.horizontal, 6)
                                                    .padding(.vertical, 2)
                                                    .background(lockedStyle.contentBackground.swiftUIColor, in: Capsule())
                                            }
                                        }
                                        Text(snippet.bodyPreview)
                                            .font(.caption)
                                            .foregroundStyle(palette.textSecondary)
                                            .lineLimit(1)
                                    }
                                    Spacer()
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .frame(minHeight: 44, alignment: .leading)
                                .background(
                                    isSelected ? palette.activeTabBackground : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(6)
                }
                .frame(maxHeight: 200)
            }
        }
        .frame(maxWidth: 420)
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.4 : 0.14), radius: 12, y: 4)
    }

    private func announceMatches() {
        let message = matches.isEmpty
            ? "No matching snippets"
            : "\(matches.count) matching snippet\(matches.count == 1 ? "" : "s")"
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

struct StudioSnippetsSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let model: AppModel
    let initialCreateTrigger: String?
    let onInsertSnippet: ((StudioSnippet) -> Void)?

    @State private var searchQuery: String = ""
    @State private var editingSnippet: StudioSnippet? = nil
    @State private var isCreatingNew: Bool = false

    private var palette: DantePalette {
        DantePalette.forScheme(colorScheme)
    }

    private var increaseContrast: Bool {
        colorSchemeContrast == .increased
    }

    private var filteredSnippets: [StudioSnippet] {
        model.filteredSnippets(query: searchQuery)
    }

    var body: some View {
        let lockedStyle = DanteLockedBlockStyle.editor(
            isDark: colorScheme == .dark,
            increaseContrast: increaseContrast
        )

        NavigationStack {
            List {
                if filteredSnippets.isEmpty {
                    ContentUnavailableView(
                        "No Studio Snippets",
                        systemImage: "text.badge.plus",
                        description: Text("Create reusable intros, CTAs, and verbatim sponsor blocks. Type / in any script to insert them.")
                    )
                } else {
                    ForEach(filteredSnippets) { snippet in
                        HStack(alignment: .top, spacing: 10) {
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    Text(snippet.displayTrigger)
                                        .font(.subheadline.weight(.semibold).monospaced())
                                        .foregroundStyle(
                                            snippet.isLocked
                                                ? lockedStyle.delimiterColor.swiftUIColor
                                                : palette.accentText
                                        )
                                    Text(snippet.title)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                }
                                if snippet.isLocked {
                                    Label("Locked · Verbatim", systemImage: "lock.fill")
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(lockedStyle.delimiterColor.swiftUIColor)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(lockedStyle.contentBackground.swiftUIColor, in: Capsule())
                                }
                                Text(snippet.bodyPreview)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(2)
                            }
                            Spacer()
                            if let onInsertSnippet {
                                Button("Insert") {
                                    onInsertSnippet(snippet)
                                    dismiss()
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingSnippet = snippet
                        }
                        .swipeActions(edge: .trailing) {
                            Button(role: .destructive) {
                                model.deleteSnippet(id: snippet.id)
                            } label: {
                                Label("Delete", systemImage: "trash")
                            }
                            Button {
                                editingSnippet = snippet
                            } label: {
                                Label("Edit", systemImage: "pencil")
                            }
                            .tint(.blue)
                        }
                    }
                }
            }
            .searchable(text: $searchQuery, prompt: "Filter snippets")
            .navigationTitle("Studio Snippets")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        isCreatingNew = true
                    } label: {
                        Label("New Snippet", systemImage: "plus")
                    }
                    .accessibilityIdentifier("iosNewSnippetButton")
                }
            }
            .sheet(isPresented: $isCreatingNew) {
                StudioSnippetEditorFormSheet(
                    model: model,
                    existing: nil,
                    initialTrigger: initialCreateTrigger ?? ""
                )
            }
            .sheet(item: $editingSnippet) { snippet in
                StudioSnippetEditorFormSheet(
                    model: model,
                    existing: snippet,
                    initialTrigger: snippet.trigger
                )
            }
            .onAppear {
                if let prefill = initialCreateTrigger, !prefill.isEmpty {
                    isCreatingNew = true
                }
            }
        }
    }
}

private struct StudioSnippetEditorFormSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let model: AppModel
    let existing: StudioSnippet?
    let initialTrigger: String

    @State private var trigger: String = ""
    @State private var title: String = ""
    @State private var snippetBody: String = ""
    @State private var isLocked: Bool = false
    @State private var errorMessage: String? = nil

    var body: some View {
        let lockedStyle = DanteLockedBlockStyle.editor(
            isDark: colorScheme == .dark,
            increaseContrast: colorSchemeContrast == .increased
        )

        NavigationStack {
            Form {
                Section("Trigger & Title") {
                    HStack {
                        Text("/")
                            .font(.body.weight(.bold).monospaced())
                            .foregroundStyle(.secondary)
                        TextField("sponsor", text: $trigger)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                    }
                    TextField("Title (e.g. Sponsor Read)", text: $title)
                }

                Section {
                    Toggle(isOn: $isLocked) {
                        Label("Lock as Verbatim Sponsor / Legal Block", systemImage: "lock.fill")
                    }
                } footer: {
                    Text("Wraps inserted copy in [LOCKED: …], highlights it in amber with a READ VERBATIM indicator on the prompter, and drops an automatic Sponsor Read NLE marker.")
                }

                Section("Snippet Text") {
                    TextEditor(text: $snippetBody)
                        .frame(minHeight: 140)
                }

                if isLocked, !snippetBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    let preview = StudioSnippet(
                        trigger: StudioSnippet.normalizeTrigger(trigger).isEmpty ? "sponsor" : trigger,
                        title: title,
                        body: snippetBody,
                        isLocked: true
                    )
                    Section("Inserted Markup Preview") {
                        Text(preview.insertionText)
                            .font(.caption.monospaced())
                            .padding(6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(lockedStyle.contentBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle(existing == nil ? "New Snippet" : "Edit Snippet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { save() }
                }
            }
            .onAppear {
                if let existing {
                    trigger = existing.trigger
                    title = existing.title
                    snippetBody = existing.body
                    isLocked = existing.isLocked
                } else {
                    trigger = StudioSnippet.normalizeTrigger(initialTrigger)
                }
            }
        }
    }

    private func save() {
        errorMessage = nil
        if let existing {
            switch model.updateSnippet(
                id: existing.id,
                trigger: trigger,
                title: title,
                body: snippetBody,
                isLocked: isLocked
            ) {
            case .success:
                dismiss()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        } else {
            switch model.createSnippet(
                trigger: trigger,
                title: title,
                body: snippetBody,
                isLocked: isLocked
            ) {
            case .success:
                dismiss()
            case .failure(let error):
                errorMessage = error.localizedDescription
            }
        }
    }
}

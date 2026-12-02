//
//  StudioSnippetsViews.swift
//  Dante for Creators
//
//  macOS slash-command autocomplete popover and Studio Snippets Manager sheet.
//

import AppKit
import SwiftUI

struct SlashCommandPopoverView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.layoutDirection) private var hostLayoutDirection

    let query: String
    let matches: [StudioSnippet]
    let selectedIndex: Int
    let caretRect: CGRect?
    let containerSize: CGSize
    let onSelect: (StudioSnippet) -> Void
    let onCreateWithTrigger: (String) -> Void
    let onDismiss: () -> Void

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var increaseContrast: Bool {
        colorSchemeContrast == .increased || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private let popoverWidth: CGFloat = 320
    private let maxListHeight: CGFloat = 228

    private var estimatedHeight: CGFloat {
        if matches.isEmpty {
            return 104
        }
        return min(maxListHeight, CGFloat(matches.count) * 52) + 46
    }

    private var resolvedOrigin: CGPoint {
        let padding: CGFloat = 12
        let width = min(popoverWidth, max(220, containerSize.width - padding * 2))
        let height = estimatedHeight
        let anchor = caretRect ?? CGRect(x: 40, y: 40, width: 2, height: 18)

        let rawX = anchor.minX
        let clampedX = min(max(padding, rawX), max(padding, containerSize.width - width - padding))

        let belowY = anchor.maxY + 6
        let spaceBelow = containerSize.height - belowY - padding
        let resolvedY: CGFloat
        if spaceBelow >= height || anchor.minY < height + padding {
            resolvedY = min(belowY, max(padding, containerSize.height - height - padding))
        } else {
            // Flip above the caret when near the bottom edge of the editor viewport.
            resolvedY = max(padding, anchor.minY - height - 6)
        }
        return CGPoint(x: clampedX, y: resolvedY)
    }

    var body: some View {
        let origin = resolvedOrigin
        let width = min(popoverWidth, max(220, containerSize.width - 24))
        let lockedEditorStyle = DanteLockedBlockStyle.editor(
            isDark: colorScheme == .dark,
            increaseContrast: increaseContrast
        )

        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.accent)
                Text(query.isEmpty ? "Studio Snippets" : "Snippets matching /\(query)")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                Spacer()
                Text("↑↓ · ↵ · Esc")
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)

            Divider()

            if matches.isEmpty {
                VStack(alignment: .leading, spacing: 8) {
                    Text(query.isEmpty ? "No snippets yet" : "No snippets match \"/\(query)\"")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)

                    Button {
                        onCreateWithTrigger(query)
                    } label: {
                        Label(
                            query.isEmpty ? "Create a Snippet…" : "Create \"/\(StudioSnippet.normalizeTrigger(query))\" Snippet…",
                            systemImage: "plus.circle.fill"
                        )
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("slashCreateSnippetButton")
                }
                .padding(12)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(matches.enumerated()), id: \.element.id) { index, snippet in
                                let isSelected = index == selectedIndex
                                Button {
                                    onSelect(snippet)
                                } label: {
                                    HStack(alignment: .top, spacing: 8) {
                                        Text(snippet.slashCommand)
                                            .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(snippet.isLocked ? lockedEditorStyle.delimiterColor.swiftUIColor : palette.accentText)
                                            .lineLimit(1)
                                            .fixedSize()

                                        VStack(alignment: .leading, spacing: 2) {
                                            HStack(spacing: 5) {
                                                Text(snippet.title)
                                                    .font(.system(size: 12, weight: .semibold))
                                                    .foregroundStyle(palette.textPrimary)
                                                    .lineLimit(1)
                                                if snippet.isLocked {
                                                    Label("Locked", systemImage: "lock.fill")
                                                        .font(.system(size: 9.5, weight: .semibold))
                                                        .foregroundStyle(lockedEditorStyle.delimiterColor.swiftUIColor)
                                                        .padding(.horizontal, 5)
                                                        .padding(.vertical, 1.5)
                                                        .background(
                                                            lockedEditorStyle.contentBackground.swiftUIColor,
                                                            in: Capsule()
                                                        )
                                                }
                                            }
                                            Text(snippet.bodyPreview)
                                                .font(.system(size: 10.5))
                                                .foregroundStyle(palette.textSecondary)
                                                .lineLimit(1)
                                        }
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 7)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(
                                        isSelected ? palette.accentSubtle : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                                            .strokeBorder(
                                                isSelected ? palette.accent.opacity(increaseContrast ? 0.9 : 0.45) : Color.clear,
                                                lineWidth: increaseContrast ? 1.5 : 1
                                            )
                                    )
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .id(snippet.id)
                                .accessibilityLabel(
                                    snippet.isLocked
                                        ? "\(snippet.slashCommand), \(snippet.title), Locked Verbatim"
                                        : "\(snippet.slashCommand), \(snippet.title)"
                                )
                                .accessibilityAddTraits(isSelected ? .isSelected : [])
                            }
                        }
                        .padding(5)
                    }
                    .frame(maxHeight: maxListHeight)
                    .onChange(of: selectedIndex) { _, nextIdx in
                        if matches.indices.contains(nextIdx) {
                            let chosen = matches[nextIdx]
                            if reduceMotion {
                                proxy.scrollTo(chosen.id, anchor: .center)
                            } else {
                                withAnimation(.easeOut(duration: 0.12)) {
                                    proxy.scrollTo(chosen.id, anchor: .center)
                                }
                            }
                            postVoiceOverAnnouncement(
                                chosen.isLocked
                                    ? "\(chosen.slashCommand), \(chosen.title), Locked Verbatim"
                                    : "\(chosen.slashCommand), \(chosen.title)"
                            )
                        }
                    }
                }
            }
        }
        .environment(\.layoutDirection, hostLayoutDirection)
        .frame(width: width, alignment: .leading)
        .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.45 : 0.16), radius: 14, y: 6)
        .offset(x: origin.x, y: origin.y)
        .environment(\.layoutDirection, .leftToRight)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Studio Snippets Autocomplete")
        .accessibilityIdentifier("slashCommandPopover")
        .onAppear {
            announceMatches()
        }
        .onChange(of: matches.count) { _, _ in
            announceMatches()
        }
        .onExitCommand {
            onDismiss()
        }
    }

    private func announceMatches() {
        let message = matches.isEmpty
            ? "No matching snippets"
            : "\(matches.count) matching snippet\(matches.count == 1 ? "" : "s")"
        postVoiceOverAnnouncement(message)
    }

    private func postVoiceOverAnnouncement(_ message: String) {
        guard let element: Any = NSApp?.keyWindow ?? NSApp?.mainWindow ?? NSApp else { return }
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }
}

struct StudioSnippetsManagerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let library: ScriptLibraryStore
    let initialCreateTrigger: String?
    let onInsertSnippet: ((StudioSnippet) -> Void)?

    @State private var searchQuery: String = ""
    @State private var selectedSnippetID: UUID? = nil
    @State private var isCreatingNew: Bool = false
    @State private var draftTrigger: String = ""
    @State private var draftTitle: String = ""
    @State private var draftBody: String = ""
    @State private var draftIsLocked: Bool = false
    @State private var validationError: String? = nil

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var increaseContrast: Bool {
        colorSchemeContrast == .increased || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

    private var visibleSnippets: [StudioSnippet] {
        library.filteredSnippets(query: searchQuery)
    }

    private var selectedSnippet: StudioSnippet? {
        guard let selectedSnippetID else { return nil }
        return library.snippets.first { $0.id == selectedSnippetID }
    }

    var body: some View {
        let lockedStyle = DanteLockedBlockStyle.editor(
            isDark: colorScheme == .dark,
            increaseContrast: increaseContrast
        )

        VStack(spacing: 0) {
            // Header
            HStack(spacing: 10) {
                Image(systemName: "text.badge.plus")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(palette.accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Studio Snippets")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Type / in any script to insert reusable intros, CTAs, and verbatim sponsor reads.")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button {
                    beginNewSnippet(prefillTrigger: "")
                } label: {
                    Label("New Snippet", systemImage: "plus")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .accessibilityIdentifier("newSnippetButton")

                Button("Done") {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)

            Divider()

            HStack(spacing: 0) {
                // Sidebar list
                VStack(spacing: 0) {
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                        TextField("Filter snippets…", text: $searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 7)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .padding(10)

                    Divider()

                    if visibleSnippets.isEmpty {
                        VStack(spacing: 8) {
                            Spacer()
                            Text("No Snippets")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text("Create a snippet or clear your filter.")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.textTertiary)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        List(visibleSnippets, selection: Binding(
                            get: { isCreatingNew ? nil : selectedSnippetID },
                            set: { nextID in
                                if let nextID, let snippet = library.snippets.first(where: { $0.id == nextID }) {
                                    selectSnippet(snippet)
                                }
                            }
                        )) { snippet in
                            VStack(alignment: .leading, spacing: 3) {
                                HStack(spacing: 6) {
                                    Text(snippet.slashCommand)
                                        .font(.system(size: 11.5, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(snippet.isLocked ? lockedStyle.delimiterColor.swiftUIColor : palette.accentText)
                                    Spacer()
                                    if snippet.isLocked {
                                        Label("Locked · Verbatim", systemImage: "lock.fill")
                                            .font(.system(size: 9.5, weight: .semibold))
                                            .foregroundStyle(lockedStyle.delimiterColor.swiftUIColor)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(lockedStyle.contentBackground.swiftUIColor, in: Capsule())
                                    }
                                }
                                Text(snippet.title)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                Text(snippet.bodyPreview)
                                    .font(.system(size: 10.5))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.vertical, 3)
                            .tag(snippet.id)
                        }
                        .listStyle(.sidebar)
                    }
                }
                .frame(width: 260)

                Divider()

                // Detail editor form
                VStack(alignment: .leading, spacing: 14) {
                    if !isCreatingNew && selectedSnippet == nil {
                        VStack(spacing: 10) {
                            Spacer()
                            Image(systemName: "text.badge.plus")
                                .font(.system(size: 28, weight: .light))
                                .foregroundStyle(palette.textTertiary)
                            Text("Select a snippet or create a new one")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                            Spacer()
                        }
                        .frame(maxWidth: .infinity)
                    } else {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text("Slash Trigger")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                HStack(spacing: 4) {
                                    Text("/")
                                        .font(.system(size: 13, weight: .bold, design: .monospaced))
                                        .foregroundStyle(palette.textTertiary)
                                    TextField("sponsor", text: $draftTrigger)
                                        .textFieldStyle(.roundedBorder)
                                        .font(.system(size: 12.5, design: .monospaced))
                                        .accessibilityLabel("Slash trigger")
                                        .accessibilityIdentifier("snippetTriggerField")
                                }
                            }
                            .frame(width: 170)

                            VStack(alignment: .leading, spacing: 4) {
                                Text("Title")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.textSecondary)
                                TextField("Sponsor Read", text: $draftTitle)
                                    .textFieldStyle(.roundedBorder)
                                    .font(.system(size: 12.5))
                                    .accessibilityLabel("Snippet title")
                                    .accessibilityIdentifier("snippetTitleField")
                            }
                        }

                        VStack(alignment: .leading, spacing: 5) {
                            Toggle(isOn: $draftIsLocked) {
                                HStack(spacing: 6) {
                                    Image(systemName: "lock.fill")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(draftIsLocked ? lockedStyle.delimiterColor.swiftUIColor : palette.textTertiary)
                                    Text("Lock as Verbatim Sponsor / Legal Block")
                                        .font(.system(size: 12, weight: .medium))
                                }
                            }
                            .toggleStyle(.checkbox)
                            .accessibilityIdentifier("snippetLockedToggle")

                            Text("Wraps inserted copy in [LOCKED: …], displays a READ VERBATIM indicator on the prompter, and automatically drops a Sponsor Read NLE marker.")
                                .font(.system(size: 10.5))
                                .foregroundStyle(palette.textSecondary)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Snippet Text")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                            TextEditor(text: $draftBody)
                                .font(.system(size: 13))
                                .scrollContentBackground(.hidden)
                                .padding(8)
                                .frame(minHeight: 120, maxHeight: .infinity)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            draftIsLocked ? lockedStyle.delimiterColor.swiftUIColor.opacity(0.6) : palette.borderSubtle,
                                            lineWidth: 1
                                        )
                                )
                                .accessibilityLabel("Snippet text")
                                .accessibilityIdentifier("snippetBodyEditor")
                        }

                        if draftIsLocked, !draftBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            let previewSnippet = StudioSnippet(
                                trigger: StudioSnippet.normalizeTrigger(draftTrigger).isEmpty ? "sponsor" : draftTrigger,
                                title: draftTitle,
                                body: draftBody,
                                isLocked: true
                            )
                            VStack(alignment: .leading, spacing: 3) {
                                Label("Inserted Markup Preview", systemImage: "lock.fill")
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(lockedStyle.delimiterColor.swiftUIColor)
                                Text(previewSnippet.insertionText)
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(3)
                                    .padding(8)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .background(lockedStyle.contentBackground.swiftUIColor, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                        }

                        if let validationError {
                            Label(validationError, systemImage: "exclamationmark.triangle.fill")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.statusDanger)
                        }

                        HStack(spacing: 10) {
                            if !isCreatingNew, let existing = selectedSnippet {
                                Button(role: .destructive) {
                                    library.deleteSnippet(id: existing.id)
                                    if let next = library.snippets.first {
                                        selectSnippet(next)
                                    } else {
                                        selectedSnippetID = nil
                                        isCreatingNew = false
                                    }
                                } label: {
                                    Label("Delete", systemImage: "trash")
                                }
                                .accessibilityIdentifier("deleteSnippetButton")

                                if let onInsertSnippet {
                                    Button {
                                        onInsertSnippet(existing)
                                        dismiss()
                                    } label: {
                                        Label("Insert at Caret", systemImage: "text.insert")
                                    }
                                }
                            }
                            Spacer()
                            Button(isCreatingNew ? "Create Snippet" : "Save Changes") {
                                saveDraft()
                            }
                            .buttonStyle(.borderedProminent)
                            .accessibilityIdentifier("saveSnippetButton")
                        }
                    }
                }
                .padding(18)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .frame(width: 720, height: 500)
        .onAppear {
            if let prefill = initialCreateTrigger {
                beginNewSnippet(prefillTrigger: prefill)
            } else if let first = library.snippets.first {
                selectSnippet(first)
            }
        }
    }

    private func selectSnippet(_ snippet: StudioSnippet) {
        isCreatingNew = false
        selectedSnippetID = snippet.id
        draftTrigger = snippet.trigger
        draftTitle = snippet.title
        draftBody = snippet.body
        draftIsLocked = snippet.isLocked
        validationError = nil
    }

    private func beginNewSnippet(prefillTrigger: String) {
        isCreatingNew = true
        selectedSnippetID = nil
        draftTrigger = StudioSnippet.normalizeTrigger(prefillTrigger)
        draftTitle = ""
        draftBody = ""
        draftIsLocked = false
        validationError = nil
    }

    private func saveDraft() {
        validationError = nil
        if isCreatingNew {
            switch library.createSnippet(
                trigger: draftTrigger,
                title: draftTitle,
                body: draftBody,
                isLocked: draftIsLocked
            ) {
            case .success(let created):
                selectSnippet(created)
            case .failure(let error):
                validationError = error.localizedDescription
            }
        } else if let id = selectedSnippetID {
            switch library.updateSnippet(
                id: id,
                trigger: draftTrigger,
                title: draftTitle,
                body: draftBody,
                isLocked: draftIsLocked
            ) {
            case .success:
                if let refreshed = library.snippets.first(where: { $0.id == id }) {
                    selectSnippet(refreshed)
                }
            case .failure(let error):
                validationError = error.localizedDescription
            }
        }
    }
}

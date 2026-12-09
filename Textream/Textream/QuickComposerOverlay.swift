//
//  QuickComposerOverlay.swift
//  Dante for Creators
//
//  Floating studio Quick Composer modal (⌘K) modeled after minimalist
//  command palettes: breadcrumb header, inline script composer, compact
//  preset/overlay/engine selectors, cobalt-blue launch button, and keycap footer.
//

import AppKit
import Foundation
import SwiftUI

struct QuickComposerOverlay: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var settings: NotchSettings
    let scripts: [DanteScript]
    var folders: [DanteFolder] = []
    var initialFolderID: UUID? = nil
    let onCreateScript: (_ title: String, _ text: String, _ preset: CreatorPreset, _ folderID: UUID?, _ startImmediately: Bool) -> Void
    let onSelectScript: (_ script: DanteScript) -> Void
    let onImportFile: () -> Void
    var onOpenRamble: ((_ presetID: CreatorPresetID) -> Void)? = nil
    let onDismiss: () -> Void
    var onImportFromURL: ((_ initialURLString: String?, _ folderID: UUID?) -> Void)? = nil

    @State private var draftText: String = ""
    @State private var selectedPresetID: CreatorPresetID = .youtubeStudio
    @State private var selectedFolderID: UUID? = nil
    @FocusState private var isComposerFocused: Bool

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var selectedPreset: CreatorPreset {
        CreatorPreset.preset(for: selectedPresetID)
    }

    private var selectedFolder: DanteFolder? {
        guard let selectedFolderID else { return nil }
        return folders.first { $0.id == selectedFolderID }
    }

    private var trimmedDraft: String {
        draftText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var detectedArticleURL: String? {
        guard onImportFromURL != nil else { return nil }
        return WebURLValidator.quickDetectedArticleURLString(in: draftText)
    }

    private var draftMetrics: ScriptMetrics {
        ScriptMetrics.measure(text: draftText, wordsPerMinute: settings.effectiveTargetWPM(for: selectedPreset))
    }

    private var matchingScripts: [DanteScript] {
        guard detectedArticleURL == nil,
              !trimmedDraft.isEmpty,
              trimmedDraft.count < 48,
              !trimmedDraft.contains("\n") else {
            return []
        }
        return Array(ScriptLibraryPersistence.filtered(scripts, query: trimmedDraft).prefix(3))
    }

    var body: some View {
        ZStack {
            palette.scrim
                .ignoresSafeArea()
                .onTapGesture {
                    onDismiss()
                }

            VStack(spacing: 0) {
                // Top breadcrumb bar
                HStack(spacing: 6) {
                    Image(systemName: "square.stack.3d.up")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                    Text("Studio")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                    Text("New script")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)

                    Spacer()

                    if let onOpenRamble {
                        Button {
                            onDismiss()
                            onOpenRamble(selectedPresetID)
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "waveform.and.mic")
                                    .font(.system(size: 11, weight: .semibold))
                                Text("Ramble")
                                    .font(.system(size: 11, weight: .semibold))
                                DanteKeycapBadge(label: "⇧⌘R", palette: palette)
                            }
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(palette.accentSubtle, in: Capsule())
                        }
                        .buttonStyle(.plain)
                        .help("Speak freely and transform your voice ramble into a formatted script (⇧⌘R)")
                    }

                    Button {
                        onDismiss()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                            .frame(width: 22, height: 22)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.escape, modifiers: [])
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.borderSubtle).frame(height: 1)
                }

                // Inline composer body
                ZStack(alignment: .topLeading) {
                    if draftText.isEmpty {
                        Text("Paste a script or HTTPS article URL, or search existing scripts…")
                            .font(.system(size: 14))
                            .foregroundStyle(palette.textTertiary)
                            .padding(.horizontal, 16)
                            .padding(.top, 14)
                            .allowsHitTesting(false)
                    }

                    TextEditor(text: $draftText)
                        .font(.system(size: 14))
                        .foregroundStyle(palette.textPrimary)
                        .scrollContentBackground(.hidden)
                        .focused($isComposerFocused)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .frame(minHeight: 116, maxHeight: 180)
                }

                // Smart pasted-URL detection strip (`Issue #40`, `UX-1`)
                if let detectedURL = detectedArticleURL, let onImportFromURL {
                    HStack(spacing: 10) {
                        Image(systemName: "globe")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Article URL detected")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Text("Extract clean headings and readable copy or Talking Points cue cards.")
                                .font(.caption2)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            let targetFolder = selectedFolderID
                            onDismiss()
                            onImportFromURL(detectedURL, targetFolder)
                        } label: {
                            HStack(spacing: 5) {
                                Text("Import from URL…")
                                    .font(.caption.weight(.semibold))
                                DanteKeycapBadge(label: "⌘↩", palette: palette)
                            }
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("macQuickComposerImportDetectedURLButton")
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .background(palette.sectionHeaderBackground)
                    .overlay(alignment: .top) {
                        Rectangle().fill(palette.borderSubtle).frame(height: 1)
                    }
                    .overlay(alignment: .bottom) {
                        Rectangle().fill(palette.borderSubtle).frame(height: 1)
                    }
                }

                // Quick-jump matches when user types a short search term
                if !matchingScripts.isEmpty {
                    VStack(spacing: 0) {
                        HStack {
                            Text("JUMP TO SCRIPT")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                            Spacer()
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                        .background(palette.sectionHeaderBackground)
                        .overlay(alignment: .top) {
                            Rectangle().fill(palette.borderSubtle).frame(height: 1)
                        }

                        ForEach(matchingScripts) { script in
                            Button {
                                onSelectScript(script)
                                onDismiss()
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: "doc.text")
                                        .font(.system(size: 11))
                                        .foregroundStyle(palette.textTertiary)
                                    Text(script.displayTitle)
                                        .font(.system(size: 12, weight: .medium))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    Spacer()
                                    Text(script.metrics.summaryLabel)
                                        .font(.system(size: 11, design: .monospaced))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 7)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }

                // Inline control strip (0pt width growth: `+` is a Menu when URL import is wired, `UX-1`)
                HStack(spacing: 8) {
                    if let onImportFromURL {
                        Menu {
                            Button {
                                onDismiss()
                                onImportFile()
                            } label: {
                                Label("Import Script or Presentation…", systemImage: "square.and.arrow.down")
                            }
                            Button {
                                let targetFolder = selectedFolderID
                                onDismiss()
                                onImportFromURL(detectedArticleURL, targetFolder)
                            } label: {
                                Label("Import from URL… (⇧⌘U)", systemImage: "globe")
                            }
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 26, height: 26)
                                .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .accessibilityLabel("Import script from file or URL")
                        .help("Import file or web article URL")
                    } else {
                        Button {
                            onDismiss()
                            onImportFile()
                        } label: {
                            Image(systemName: "plus")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 26, height: 26)
                                .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .help("Import script or presentation (.md, .docx, .rtf, .txt, .pptx, .key, .dante)")
                    }

                    // Creator preset picker
                    Menu {
                        ForEach(CreatorPreset.all) { preset in
                            Button {
                                selectedPresetID = preset.id
                                settings.apply(preset: preset)
                            } label: {
                                Label("\(preset.name) · \(settings.effectiveTargetWPM(for: preset)) WPM", systemImage: preset.systemImage)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: selectedPreset.systemImage)
                                .font(.system(size: 11, weight: .medium))
                            Text(selectedPreset.shortName)
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )

                    if !folders.isEmpty {
                        Menu {
                            Button {
                                selectedFolderID = nil
                            } label: {
                                HStack {
                                    Label("Unfiled", systemImage: "tray")
                                    if selectedFolderID == nil { Image(systemName: "checkmark") }
                                }
                            }
                            Divider()
                            ForEach(folders) { folder in
                                Button {
                                    selectedFolderID = folder.id
                                } label: {
                                    HStack {
                                        Label(folder.name, systemImage: folder.iconName)
                                        if selectedFolderID == folder.id { Image(systemName: "checkmark") }
                                    }
                                }
                            }
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: selectedFolder?.iconName ?? "folder")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(selectedFolder?.colorToken.resolvedColor(colorScheme: colorScheme) ?? palette.textTertiary)
                                Text(selectedFolder?.name ?? "Unfiled")
                                    .font(.system(size: 12, weight: .medium))
                                    .lineLimit(1)
                                    .frame(maxWidth: 88, alignment: .leading)
                                Image(systemName: "chevron.down")
                                    .font(.system(size: 8, weight: .semibold))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .fixedSize()
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .help("Choose Project")
                    }

                    // Guidance mode picker
                    Menu {
                        ForEach(ListeningMode.allCases) { mode in
                            Button {
                                settings.listeningMode = mode
                            } label: {
                                Label(mode.label, systemImage: mode.icon)
                            }
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: settings.listeningMode.icon)
                                .font(.system(size: 11, weight: .medium))
                            Text(settings.listeningMode.label)
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    Spacer(minLength: 8)

                    // Overlay mode picker
                    Menu {
                        ForEach(OverlayMode.allCases) { mode in
                            Button {
                                settings.overlayMode = mode
                            } label: {
                                Label(mode.label, systemImage: mode.icon)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: settings.overlayMode.icon)
                                .font(.system(size: 11))
                            Text(shortOverlayLabel(settings.overlayMode))
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    // Speech engine picker
                    Menu {
                        ForEach(SpeechEngine.allCases) { engine in
                            Button {
                                settings.speechEngine = engine
                            } label: {
                                Text(engine.label)
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: settings.speechEngine == .local ? "cpu" : "waveform")
                                .font(.system(size: 11))
                                .foregroundStyle(palette.accent)
                            Text(settings.speechEngine == .local ? "Local AI" : "Apple Speech")
                                .font(.system(size: 12, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()

                    // Signature cobalt-blue square-rounded submit / launch / import button
                    Button {
                        handlePrimaryCommandReturn()
                    } label: {
                        Image(systemName: detectedArticleURL != nil ? "globe" : (trimmedDraft.isEmpty ? "plus" : "play.fill"))
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help(detectedArticleURL != nil
                          ? "Import article from URL (⌘↩)"
                          : (trimmedDraft.isEmpty ? "Create blank script" : "Create script and start prompter (⌘↩)"))
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)

                // Footer strip with keycap shortcuts
                HStack(spacing: 12) {
                    if detectedArticleURL != nil {
                        Text("Press ⌘↩ to import article, or ⇧↩ to save raw URL text")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                    } else if draftMetrics.spokenWordCount > 0 {
                        Text("\(draftMetrics.summaryLabel) · \(settings.effectiveTargetWPM(for: selectedPreset)) WPM")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(palette.textTertiary)
                    } else {
                        Text("Tip: Press ⌘↩ to create & launch prompter")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                    }

                    Spacer()

                    Button {
                        submit(startImmediately: false)
                    } label: {
                        HStack(spacing: 5) {
                            DanteKeycapBadge(label: "⇧↩", palette: palette)
                            Text("Create")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .shift)

                    Button {
                        handlePrimaryCommandReturn()
                    } label: {
                        HStack(spacing: 5) {
                            DanteKeycapBadge(label: "⌘↩", palette: palette)
                            Text(detectedArticleURL != nil ? "Import URL" : "Start Prompter")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .keyboardShortcut(.return, modifiers: .command)

                    HStack(spacing: 5) {
                        DanteKeycapBadge(label: "Esc", palette: palette)
                        Text("Close")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
                .background(palette.surface)
                .overlay(alignment: .top) {
                    Rectangle().fill(palette.borderSubtle).frame(height: 1)
                }
            }
            .frame(width: folders.isEmpty ? 580 : 620)
            .background(palette.elevatedSurface)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderStrong, lineWidth: 1)
            )
            .shadow(color: .black.opacity(palette.isDark ? 0.55 : 0.16), radius: 28, y: 14)
        }
        .onAppear {
            selectedFolderID = initialFolderID
            isComposerFocused = true
        }
    }

    private func handlePrimaryCommandReturn() {
        if let detectedURL = detectedArticleURL, let onImportFromURL {
            let targetFolder = selectedFolderID
            onDismiss()
            onImportFromURL(detectedURL, targetFolder)
        } else {
            submit(startImmediately: !trimmedDraft.isEmpty)
        }
    }

    private func shortOverlayLabel(_ mode: OverlayMode) -> String {
        switch mode {
        case .pinned: return "Notch"
        case .floating: return "Floating"
        case .fullscreen: return "Fullscreen"
        }
    }

    private func submit(startImmediately: Bool) {
        let content = draftText
        let inferredTitle = trimmedDraft.isEmpty ? "Untitled Script" : ""
        onCreateScript(inferredTitle, content, selectedPreset, selectedFolderID, startImmediately)
        onDismiss()
    }
}

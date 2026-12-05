//
//  QuickComposerSheet.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Minimalist floating composer modal inspired by command-palette studio flows:
//  breadcrumb header, clean script composer, inline preset/mode/follow selectors,
//  and cobalt-blue launch CTA. Adapts seamlessly to Light and Dark Mode.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct QuickComposerSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: AppModel
    var onOpenRamble: ((CreatorPresetID, String) -> Void)? = nil
    var onImportFromURL: ((_ initialURLString: String?, _ folderID: UUID?) -> Void)? = nil

    @State private var draft = ""
    @State private var selectedPresetID: CreatorPresetID = .shortsReels
    @State private var selectedFolderID: UUID? = nil
    @State private var isShowingImporter = false
    @State private var importError: String? = nil
    @FocusState private var isFocused: Bool

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var selectedPreset: CreatorPreset {
        CreatorPreset.preset(for: selectedPresetID)
    }

    private var selectedFolder: DanteFolder? {
        guard let selectedFolderID else { return nil }
        return model.folders.first { $0.id == selectedFolderID }
    }

    private var trimmedDraft: String {
        draft.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var detectedArticleURL: String? {
        guard onImportFromURL != nil else { return nil }
        return WebURLValidator.quickDetectedArticleURLString(in: draft)
    }

    private var metrics: ScriptMetrics {
        ScriptMetrics.measure(text: draft, wordsPerMinute: model.effectiveTargetWPM(for: selectedPreset))
    }

    var body: some View {
        VStack(spacing: 0) {
            // Top breadcrumb bar (adaptive ViewThatFits for 375pt iPhone SE, `UX-6`)
            HStack(spacing: 6) {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 6) {
                        Image(systemName: "square.stack.3d.up")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textTertiary)
                        Text("Studio")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.textTertiary)
                        Text("New script")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                    }

                    Text("New script")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                }

                Spacer(minLength: 6)

                if let onOpenRamble {
                    Button {
                        let preset = selectedPresetID
                        let initialText = draft
                        isFocused = false
                        onOpenRamble(preset, initialText)
                        dismiss()
                    } label: {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 5) {
                                Image(systemName: "waveform.and.mic")
                                    .font(.caption.weight(.semibold))
                                Text("Ramble")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(palette.accentSubtle, in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(palette.accent.opacity(0.4), lineWidth: 1)
                            )

                            Image(systemName: "waveform.and.mic")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.accentText)
                                .frame(width: 32, height: 32)
                                .background(palette.accentSubtle, in: Circle())
                                .overlay(
                                    Circle().strokeBorder(palette.accent.opacity(0.4), lineWidth: 1)
                                )
                        }
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Voice Ramble to Script")
                    .accessibilityIdentifier("quickComposerRambleButton")
                }

                if let onImportFromURL {
                    Menu {
                        Button {
                            isShowingImporter = true
                        } label: {
                            Label("Import File…", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            let targetFolder = selectedFolderID
                            let seedURL = detectedArticleURL
                            isFocused = false
                            onImportFromURL(seedURL, targetFolder)
                            dismiss()
                        } label: {
                            Label("Import from URL…", systemImage: "globe")
                        }
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 28, height: 28)
                            .background(palette.surface, in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("Import script")
                    .accessibilityIdentifier("iosQuickComposerImportMenu")
                } else {
                    Button {
                        isShowingImporter = true
                    } label: {
                        Image(systemName: "square.and.arrow.down")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 28, height: 28)
                            .background(palette.surface, in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Import script")
                }

                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(palette.surface, in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close quick composer")
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.borderSubtle).frame(height: 1)
            }

            // Inline composer
            ZStack(alignment: .topLeading) {
                if draft.isEmpty {
                    Text("Paste or type your script, drop a web article URL, or import .md, .docx, .rtf, .txt, .pptx, or .key…")
                        .font(.body)
                        .foregroundStyle(palette.textTertiary)
                        .padding(.horizontal, 18)
                        .padding(.top, 16)
                        .allowsHitTesting(false)
                }

                TextEditor(text: $draft)
                    .font(.body)
                    .foregroundStyle(palette.textPrimary)
                    .scrollContentBackground(.hidden)
                    .focused($isFocused)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(palette.elevatedSurface)

            // Smart pasted-URL detection strip (`Issue #40`, `UX-3`, `UX-6`)
            if let detectedURL = detectedArticleURL, let onImportFromURL {
                let bannerLayout = dynamicTypeSize.isAccessibilitySize
                    ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10))
                    : AnyLayout(HStackLayout(spacing: 10))
                bannerLayout {
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "globe")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Article URL detected")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                                .fixedSize(horizontal: false, vertical: true)
                            Text("Extract clean headings or Talking Points cue cards.")
                                .font(.caption2)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(dynamicTypeSize.isAccessibilitySize ? nil : 2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    if !dynamicTypeSize.isAccessibilitySize {
                        Spacer(minLength: 6)
                    }
                    Button {
                        let targetFolder = selectedFolderID
                        isFocused = false
                        onImportFromURL(detectedURL, targetFolder)
                        dismiss()
                    } label: {
                        Text("Import URL")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .frame(minWidth: 44, minHeight: 44)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosQuickComposerImportDetectedURLButton")
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(palette.sectionHeaderBackground)
                .overlay(alignment: .top) {
                    Rectangle().fill(palette.borderSubtle).frame(height: 1)
                }
            }

            // Bottom selector strip + cobalt launch button
            VStack(spacing: 10) {
                HStack(spacing: 8) {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Menu {
                                ForEach(CreatorPreset.all) { preset in
                                    Button {
                                        selectedPresetID = preset.id
                                        model.apply(preset: preset)
                                    } label: {
                                        Label("\(preset.name) · \(model.effectiveTargetWPM(for: preset)) WPM", systemImage: preset.systemImage)
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: selectedPreset.systemImage)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.accent)
                                    Text(selectedPreset.shortName)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                            }

                            if !model.folders.isEmpty {
                                Menu {
                                    Button {
                                        selectedFolderID = nil
                                    } label: {
                                        Label("Unfiled", systemImage: selectedFolderID == nil ? "checkmark" : "tray")
                                    }
                                    Divider()
                                    ForEach(model.folders) { folder in
                                        Button {
                                            selectedFolderID = folder.id
                                        } label: {
                                            Label(folder.name, systemImage: selectedFolderID == folder.id ? "checkmark" : folder.iconName)
                                        }
                                    }
                                } label: {
                                    HStack(spacing: 5) {
                                        Image(systemName: selectedFolder?.iconName ?? "folder")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(selectedFolder?.colorToken.resolvedColor(colorScheme: colorScheme) ?? palette.textTertiary)
                                        Text(selectedFolder?.name ?? "Unfiled")
                                            .font(.caption.weight(.medium))
                                            .lineLimit(1)
                                    }
                                    .foregroundStyle(palette.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 7)
                                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                    )
                                }
                            }

                            Menu {
                                ForEach(SessionMode.allCases) { mode in
                                    Button {
                                        model.sessionMode = mode
                                        if mode == .record { model.cameraEnabled = true }
                                    } label: {
                                        Label(mode.label, systemImage: mode.icon)
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: model.sessionMode.icon)
                                        .font(.caption.weight(.medium))
                                    Text(model.sessionMode.label)
                                        .font(.caption.weight(.medium))
                                    Image(systemName: "chevron.down")
                                        .font(.system(size: 9, weight: .bold))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                            }

                            Menu {
                                ForEach(FollowMode.allCases) { mode in
                                    Button {
                                        model.followMode = mode
                                    } label: {
                                        Label(mode.label, systemImage: mode.icon)
                                    }
                                }
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: model.followMode.icon)
                                        .font(.caption.weight(.medium))
                                    Text(model.followMode.shortLabel)
                                        .font(.caption.weight(.medium))
                                }
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 7)
                                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                                )
                            }
                        }
                    }

                    Button {
                        if let detectedURL = detectedArticleURL, let onImportFromURL {
                            let targetFolder = selectedFolderID
                            isFocused = false
                            onImportFromURL(detectedURL, targetFolder)
                            dismiss()
                        } else {
                            commit(startImmediately: !trimmedDraft.isEmpty)
                        }
                    } label: {
                        Image(systemName: detectedArticleURL != nil ? "globe" : (trimmedDraft.isEmpty ? "plus" : "play.fill"))
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 36, height: 34)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(
                        detectedArticleURL != nil
                            ? "Import article from URL"
                            : (trimmedDraft.isEmpty ? "Create blank script" : "Create and start prompter")
                    )
                }

                HStack {
                    Text(metrics.spokenWordCount > 0
                         ? "\(metrics.summaryLabel) · \(model.effectiveTargetWPM(for: selectedPreset)) WPM"
                         : "Tap a starter preset or paste text to launch")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(palette.textTertiary)

                    Spacer()

                    if !trimmedDraft.isEmpty {
                        Button("Save Draft") {
                            commit(startImmediately: false)
                        }
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.surface)
            .overlay(alignment: .top) {
                Rectangle().fill(palette.borderSubtle).frame(height: 1)
            }
        }
        .background(palette.elevatedSurface.ignoresSafeArea())
        .preferredColorScheme(model.appAppearance.colorScheme)
        .fileImporter(
            isPresented: $isShowingImporter,
            allowedContentTypes: ScriptImportFormat.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                guard let url = urls.first else { return }
                Task {
                    do {
                        _ = try await model.importDocument(
                            from: url,
                            options: model.defaultImportOptions,
                            folderID: selectedFolderID
                        )
                        dismiss()
                    } catch {
                        importError = error.localizedDescription
                    }
                }
            case .failure(let error):
                importError = error.localizedDescription
            }
        }
        .alert("Import Error", isPresented: Binding(
            get: { importError != nil },
            set: { if !$0 { importError = nil } }
        )) {
            Button("OK") { importError = nil }
        } message: {
            Text(importError ?? "")
        }
        .onAppear {
            if let activePreset = model.activePreset {
                selectedPresetID = activePreset.id
            }
            if case .folder(let folderID) = model.selectedFolderFilter {
                selectedFolderID = folderID
            }
            isFocused = true
        }
    }

    private func commit(startImmediately: Bool) {
        let content = draft
        let title = trimmedDraft.isEmpty ? "Untitled Script" : ""
        model.createNewScript(title: title, text: content, folderID: selectedFolderID)
        model.apply(preset: selectedPreset)
        dismiss()
        if startImmediately && !trimmedDraft.isEmpty {
            Task { @MainActor in
                await Task.yield()
                model.startSession()
            }
        }
    }
}

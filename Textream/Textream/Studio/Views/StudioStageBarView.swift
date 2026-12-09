//
//  StudioStageBarView.swift
//  Dante for Creators
//
//  Unified stage switcher bar (`#146` Phase 4 / D10, D11, D14, UX-1, UX-2):
//  - `[ Write | Rehearse | ▶ Film | Review ]` stage pills (`⌘1–⌘4`)
//  - Persistent high-contrast red `Stop Prompter` pill whenever `isPrompterActive == true`
//  - Single `New Script ▾` menu consolidating Blank / Template / Import / Ramble (`D14`)
//  - Responsive `<920pt` title auto-hide so stage pills never compress
//

import SwiftUI

struct StudioStageBarView: View {
    let scriptTitle: String
    let activeStage: StudioStage
    let isInLibrary: Bool
    let isSidebarVisible: Bool
    let isInspectorVisible: Bool
    let isPrompterActive: Bool
    let availableWidth: CGFloat
    let palette: DantePalette
    let onToggleSidebar: () -> Void
    let onSelectStage: (StudioStage) -> Void
    let onStopPrompter: () -> Void
    let onNewBlankScript: () -> Void
    let onNewFromTemplate: (CreatorPreset) -> Void
    let onImportFile: () -> Void
    let onOpenRamble: () -> Void
    let onOpenCommandPalette: () -> Void
    let onToggleInspector: () -> Void
    var onImportFromURL: (() -> Void)? = nil
    var onDraftWithGemini: (() -> Void)? = nil

    private var showsTitlePill: Bool {
        availableWidth >= 920 && !isInLibrary
    }

    var body: some View {
        HStack(spacing: 8) {
            if !isSidebarVisible {
                Spacer().frame(width: 68)
            }

            Button(action: onToggleSidebar) {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(isSidebarVisible ? palette.textPrimary : palette.textSecondary)
                    .frame(width: 28, height: 28)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSidebarVisible ? "Hide sidebar" : "Show sidebar")
            .help("Toggle Sidebar (⌥⌘S)")
            .accessibilityIdentifier("macStudioToggleSidebarButton")

            if showsTitlePill {
                Text(scriptTitle)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 180, alignment: .leading)
            }

            Spacer(minLength: 4)

            // Primary Stage Switcher (`⌘1–⌘4`)
            HStack(spacing: 2) {
                ForEach(StudioStage.allCases) { stage in
                    let isSelected = !isInLibrary && activeStage == stage
                    Button {
                        onSelectStage(stage)
                    } label: {
                        Text(stage.barLabel)
                            .font(.caption.weight(isSelected ? .semibold : .medium))
                            .foregroundStyle(
                                isSelected
                                    ? (stage == .film ? Color.white : palette.textPrimary)
                                    : palette.textSecondary
                            )
                            .padding(.horizontal, 11)
                            .padding(.vertical, 5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(
                                        isSelected
                                            ? (stage == .film ? palette.accent : palette.elevatedSurface)
                                            : Color.clear
                                    )
                            )
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("\(stage.title) stage")
                    .accessibilityHint("Switch to \(stage.title) stage (⌘\(stage.shortcutDigit))")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier(stage.accessibilityID)
                    .help("\(stage.title) (⌘\(stage.shortcutDigit))")
                }
            }
            .padding(2)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            if isPrompterActive {
                Button(action: onStopPrompter) {
                    HStack(spacing: 5) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("Stop Prompter")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(palette.recordActionFill, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Stop active teleprompter")
                .accessibilityIdentifier("macStudioGlobalStopPrompterButton")
                .help("Stop Prompter")
            }

            Spacer(minLength: 4)

            // Single consolidated `New Script ▾` menu (`D14`)
            Menu {
                Button {
                    onNewBlankScript()
                } label: {
                    Label("Blank Script", systemImage: "doc.badge.plus")
                }
                Menu("From Creator Template") {
                    ForEach(CreatorPreset.all) { preset in
                        Button {
                            onNewFromTemplate(preset)
                        } label: {
                            Label(preset.name, systemImage: preset.systemImage)
                        }
                    }
                }
                Divider()
                Button {
                    onImportFile()
                } label: {
                    Label("Import Script or Presentation…", systemImage: "square.and.arrow.down")
                }
                if let onImportFromURL {
                    Button {
                        onImportFromURL()
                    } label: {
                        Label("Import from URL…", systemImage: "globe")
                    }
                }
                Button {
                    onOpenRamble()
                } label: {
                    Label("Ramble Idea to Script…", systemImage: "waveform")
                }
                if let onDraftWithGemini {
                    Divider()
                    Button {
                        onDraftWithGemini()
                    } label: {
                        Label("Draft Script with Gemini AI…", systemImage: "sparkles")
                    }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .semibold))
                    Text("New Script")
                        .font(.caption.weight(.medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.textTertiary)
                }
                .foregroundStyle(palette.textPrimary)
                .padding(.horizontal, 9)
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
            .accessibilityLabel("New script options")
            .accessibilityIdentifier("macStudioNewScriptMenu")
            .help("Create, import, or ramble a new script")

            Button(action: onOpenCommandPalette) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                    Text("⌘K")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                }
                .foregroundStyle(palette.textSecondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Open Search and Command Palette")
            .accessibilityIdentifier("macStudioCommandPaletteButton")
            .help("Search & Command Palette (⌘K)")

            if !isInLibrary {
                Button(action: onToggleInspector) {
                    Image(systemName: "sidebar.right")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(isInspectorVisible ? palette.accentText : palette.textSecondary)
                        .frame(width: 28, height: 28)
                        .background(
                            isInspectorVisible ? palette.accentSubtle : palette.surface,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isInspectorVisible ? palette.accentText.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isInspectorVisible ? "Hide script inspector" : "Show script inspector")
                .accessibilityIdentifier("macStudioToggleInspectorButton")
                .help("Toggle Script Inspector (⌥⌘I)")
            }
        }
        .padding(.horizontal, 12)
        .frame(height: 42)
        .background(palette.canvasBackground)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Studio stage switcher")
        .accessibilityIdentifier("macStudioStageBarLandmark")
    }
}

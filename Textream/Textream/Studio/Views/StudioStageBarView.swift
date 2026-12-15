//
//  StudioStageBarView.swift
//  Dante for Creators
//
//  Unified 44pt stage switcher bar (`#146` Phase 4 / D10, D11, D14, UX-1, UX-2):
//  - Shares `SettingsView.swift` seamless `sidebarBackground` top chrome
//  - `[ Write | Rehearse | ▶ Film | Review ]` Settings-aligned segmented switcher (`⌘1–⌘4`)
//  - Persistent high-contrast red `Stop Prompter` pill whenever `isPrompterActive == true`
//  - Single `New Script ▾` popover menu consolidating Blank / Template / Import / Ramble (`D14`)
//  - Responsive `<960pt` title auto-hide so stage pills never compress; max 5 toolbar items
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

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var hoveredStage: StudioStage? = nil
    @State private var isNewScriptPopoverPresented = false
    @State private var isNewScriptHovered = false
    @State private var isSearchHovered = false
    @State private var hoveredMenuActionID: String? = nil

    private var showsTitlePill: Bool {
        availableWidth >= 960 && !isInLibrary
    }

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    var body: some View {
        HStack(spacing: DanteSpacing.spaceSM) {
            if !isSidebarVisible {
                Spacer().frame(width: 66)
            }

            DanteStudioIconButton(
                systemImage: "sidebar.left",
                isActive: false,
                palette: palette,
                action: onToggleSidebar
            )
            .accessibilityLabel(isSidebarVisible ? "Hide sidebar" : "Show sidebar")
            .help("Toggle Sidebar (⌥⌘S)")
            .accessibilityIdentifier("macStudioToggleSidebarButton")

            if showsTitlePill {
                Text(scriptTitle)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 168, alignment: .leading)
            }

            Spacer(minLength: DanteSpacing.spaceXS)

            // Primary Stage Switcher (`⌘1–⌘4`) — mirrors SettingsSegmentedPill
            stageSwitcher

            if isPrompterActive {
                DanteStudioButton(
                    "Stop Prompter",
                    icon: "stop.fill",
                    style: .recording,
                    compact: true,
                    palette: palette,
                    action: onStopPrompter
                )
                .accessibilityLabel("Stop active teleprompter")
                .accessibilityIdentifier("macStudioGlobalStopPrompterButton")
                .help("Stop Prompter")
            }

            Spacer(minLength: DanteSpacing.spaceXS)

            // Single consolidated `New Script ▾` popover pill (`D14`) — preserves pill chrome on macOS 26
            Button {
                isNewScriptPopoverPresented.toggle()
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                    if availableWidth >= (isPrompterActive ? 780 : 640) {
                        Text("New Script")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                    }
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    isNewScriptHovered ? palette.surfaceHover : palette.elevatedSurface,
                    in: RoundedRectangle(cornerRadius: DanteRadius.button - 1, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DanteRadius.button - 1, style: .continuous)
                        .strokeBorder(
                            isNewScriptHovered || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                            lineWidth: strokeWidth
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: DanteRadius.button - 1, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hovering in isNewScriptHovered = hovering }
            .accessibilityLabel("New script options")
            .accessibilityIdentifier("macStudioNewScriptMenu")
            .help("Create, import, or ramble a new script")
            .onChange(of: isNewScriptPopoverPresented) { _, open in
                if !open { hoveredMenuActionID = nil }
            }
            .popover(isPresented: $isNewScriptPopoverPresented, arrowEdge: .bottom) {
                newScriptPopoverContent
                    .preferredColorScheme(palette.isDark ? .dark : .light)
            }

            Button(action: onOpenCommandPalette) {
                HStack(spacing: 4) {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 11, weight: .medium))
                        .accessibilityHidden(true)
                    if !(isPrompterActive && availableWidth < 680) {
                        Text("⌘K")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                    }
                }
                .foregroundStyle(isSearchHovered ? palette.textPrimary : palette.textSecondary)
                .padding(.horizontal, 8.5)
                .padding(.vertical, 5)
                .background(
                    isSearchHovered ? palette.surfaceHover : palette.elevatedSurface,
                    in: RoundedRectangle(cornerRadius: DanteRadius.button - 1, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DanteRadius.button - 1, style: .continuous)
                        .strokeBorder(
                            isSearchHovered || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                            lineWidth: strokeWidth
                        )
                )
                .contentShape(RoundedRectangle(cornerRadius: DanteRadius.button - 1, style: .continuous))
            }
            .buttonStyle(.plain)
            .fixedSize()
            .onHover { hovering in isSearchHovered = hovering }
            .accessibilityLabel("Open Search and Command Palette")
            .accessibilityIdentifier("macStudioCommandPaletteButton")
            .help("Search & Command Palette (⌘K)")

            if !isInLibrary {
                DanteStudioIconButton(
                    systemImage: "sidebar.right",
                    isActive: isInspectorVisible,
                    palette: palette,
                    action: onToggleInspector
                )
                .accessibilityLabel(isInspectorVisible ? "Hide script inspector" : "Show script inspector")
                .accessibilityIdentifier("macStudioToggleInspectorButton")
                .help("Toggle Script Inspector (⌥⌘I)")
            }
        }
        .padding(.horizontal, DanteSpacing.spaceMD)
        .frame(height: DanteLayout.stageBarHeight)
        .background(palette.sidebarBackground)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Studio stage switcher")
        .accessibilityIdentifier("macStudioStageBarLandmark")
    }

    private var newScriptPopoverContent: some View {
        VStack(alignment: .leading, spacing: 2) {
            popoverRow(id: "blank", title: "Blank Script", systemImage: "doc.badge.plus", shortcut: "⌘N") {
                isNewScriptPopoverPresented = false
                onNewBlankScript()
            }

            SettingsRowDivider(palette: palette)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)

            Text("From Creator Template")
                .font(DanteTypography.sectionLabel)
                .foregroundStyle(palette.textTertiary)
                .padding(.horizontal, 10)
                .padding(.vertical, 3)

            ForEach(CreatorPreset.all) { preset in
                popoverRow(id: "preset-\(preset.id.rawValue)", title: preset.name, systemImage: preset.systemImage) {
                    isNewScriptPopoverPresented = false
                    onNewFromTemplate(preset)
                }
            }

            SettingsRowDivider(palette: palette)
                .padding(.vertical, 4)
                .padding(.horizontal, 6)

            popoverRow(id: "import", title: "Import Script or Presentation…", systemImage: "square.and.arrow.down", shortcut: "⌘O") {
                isNewScriptPopoverPresented = false
                onImportFile()
            }

            if let onImportFromURL {
                popoverRow(id: "url", title: "Import from URL…", systemImage: "globe", shortcut: "⇧⌘U") {
                    isNewScriptPopoverPresented = false
                    onImportFromURL()
                }
            }

            popoverRow(id: "ramble", title: "Ramble Idea to Script…", systemImage: "waveform", shortcut: "⇧⌘R") {
                isNewScriptPopoverPresented = false
                onOpenRamble()
            }

            if let onDraftWithGemini {
                SettingsRowDivider(palette: palette)
                    .padding(.vertical, 4)
                    .padding(.horizontal, 6)

                popoverRow(id: "gemini", title: "Draft Script with Gemini AI…", systemImage: "sparkles", accent: true) {
                    isNewScriptPopoverPresented = false
                    onDraftWithGemini()
                }
            }
        }
        .padding(6)
        .frame(width: 256)
        .background(palette.elevatedSurface)
    }

    private func popoverRow(
        id: String,
        title: String,
        systemImage: String,
        shortcut: String? = nil,
        accent: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        let isHovered = hoveredMenuActionID == id
        return Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: systemImage)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(accent ? palette.accentText : palette.textSecondary)
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5, weight: accent ? .semibold : .regular))
                    .foregroundStyle(accent ? palette.accentText : palette.textPrimary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let shortcut {
                    Text(shortcut)
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                    .fill(isHovered ? palette.surfaceHover : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredMenuActionID = hovering ? id : (hoveredMenuActionID == id ? nil : hoveredMenuActionID)
        }
    }

    private var stageSwitcher: some View {
        let trackFill: Color = palette.isDark ? palette.surface : Color.black.opacity(0.045)
        return HStack(spacing: DanteSpacing.space2XS) {
            ForEach(StudioStage.allCases) { stage in
                stageButton(for: stage)
            }
        }
        .padding(3)
        .background(trackFill, in: RoundedRectangle(cornerRadius: DanteRadius.button, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.button, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
        )
        .fixedSize()
    }

    private func stageButton(for stage: StudioStage) -> some View {
        let isSelected = !isInLibrary && activeStage == stage
        let isHovered = hoveredStage == stage
        let labelColor: Color = isSelected || isHovered ? palette.textPrimary : palette.textSecondary
        let fillColor: Color = isSelected
            ? palette.activeTabBackground
            : (isHovered ? palette.surfaceHover.opacity(0.6) : Color.clear)
        let borderColor: Color = isSelected
            ? (colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle)
            : Color.clear
        let shadowColor: Color = (isSelected && !palette.isDark) ? Color.black.opacity(0.055) : .clear

        return Button {
            withAnimation(DanteMotion.easeInOut(DanteMotion.stageSwitch, reduceMotion: reduceMotion)) {
                onSelectStage(stage)
            }
        } label: {
            Text(stage.barLabel)
                .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                .foregroundStyle(labelColor)
                .lineLimit(1)
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                        .fill(fillColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: strokeWidth)
                )
                .shadow(color: shadowColor, radius: 1.5, x: 0, y: 1)
                .contentShape(RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            hoveredStage = hovering ? stage : (hoveredStage == stage ? nil : hoveredStage)
        }
        .accessibilityLabel("\(stage.title) stage")
        .accessibilityHint("Switch to \(stage.title) stage (⌘\(stage.shortcutDigit))")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(stage.accessibilityID)
        .help("\(stage.title) (⌘\(stage.shortcutDigit))")
    }
}

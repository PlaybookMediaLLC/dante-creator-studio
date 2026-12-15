//
//  StudioSidebarComponents.swift
//  Dante for Creators (macOS)
//
//  Settings-aligned presentation components for the Studio Sidebar:
//  - `StudioSidebarSearchButton` (32pt elevated search pill matching Settings)
//  - `StudioSidebarSectionHeader` (11pt medium section headers)
//  - `StudioSidebarNavRow` (30pt height, 8pt radius, `settingsSelectedSidebarBackground`)
//  - `StudioSidebarPresetCard` (Popover-backed preset selector preserving macOS 26 pill chrome)
//  - `StudioSidebarFooter` (Anchored bottom footer mirroring Settings brand & status bar)
//

import AppKit
import SwiftUI

// MARK: - Search Scripts Pill (32pt, Matches Settings Search Box)

struct StudioSidebarSearchButton: View {
    let palette: DantePalette
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 7) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)

                Text("Search scripts")
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                DanteKeycapBadge(label: "⌘K", palette: palette)
            }
            .padding(.horizontal, 10)
            .frame(height: DanteLayout.sidebarSearchHeight)
            .background(
                isHovered ? palette.surfaceHover : palette.elevatedSurface,
                in: RoundedRectangle(cornerRadius: DanteRadius.sidebarSelection, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DanteRadius.sidebarSelection, style: .continuous)
                    .strokeBorder(
                        isHovered || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DanteRadius.sidebarSelection, style: .continuous))
        }
        .buttonStyle(.plain)
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
        .accessibilityLabel("Search scripts and commands")
        .help("Quick Composer & Search (⌘K)")
    }
}

// MARK: - Sidebar Section Header

struct StudioSidebarSectionHeader<Trailing: View>: View {
    let title: String
    let isExpanded: Bool?
    let palette: DantePalette
    let onToggle: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        isExpanded: Bool? = nil,
        palette: DantePalette,
        onToggle: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.isExpanded = isExpanded
        self.palette = palette
        self.onToggle = onToggle
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: DanteSpacing.spaceXS) {
            if let onToggle, let isExpanded {
                Button(action: onToggle) {
                    HStack(spacing: 4) {
                        Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                            .frame(width: 10)
                        Text(title.uppercased())
                            .font(DanteTypography.sectionLabel)
                            .tracking(0.4)
                            .foregroundStyle(palette.textTertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(title)
                .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
                .accessibilityAddTraits(.isHeader)
            } else {
                Text(title.uppercased())
                    .font(DanteTypography.sectionLabel)
                    .tracking(0.4)
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityAddTraits(.isHeader)
            }

            Spacer(minLength: DanteSpacing.spaceXS)

            trailing()
        }
        .padding(.horizontal, DanteSpacing.spaceMD)
        .padding(.bottom, DanteSpacing.spaceXS)
    }
}

extension StudioSidebarSectionHeader where Trailing == EmptyView {
    init(
        title: String,
        isExpanded: Bool? = nil,
        palette: DantePalette,
        onToggle: (() -> Void)? = nil
    ) {
        self.init(title: title, isExpanded: isExpanded, palette: palette, onToggle: onToggle, trailing: { EmptyView() })
    }
}

// MARK: - Sidebar Navigation Row (30pt Height, 8pt Selected Pill)

struct StudioSidebarNavRow<Trailing: View>: View {
    let title: String
    let icon: String
    let iconTint: Color
    let isSelected: Bool
    let isDropTargeted: Bool
    let showLeadingBar: Bool
    let palette: DantePalette
    let action: () -> Void
    @ViewBuilder let trailing: () -> Trailing

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isHovered = false

    init(
        title: String,
        icon: String,
        iconTint: Color,
        isSelected: Bool,
        isDropTargeted: Bool = false,
        showLeadingBar: Bool = false,
        palette: DantePalette,
        action: @escaping () -> Void,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.icon = icon
        self.iconTint = iconTint
        self.isSelected = isSelected
        self.isDropTargeted = isDropTargeted
        self.showLeadingBar = showLeadingBar
        self.palette = palette
        self.action = action
        self.trailing = trailing
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: DanteSpacing.spaceSM) {
                if showLeadingBar {
                    RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                        .fill(isSelected ? palette.accent : Color.clear)
                        .frame(width: 2.5, height: 14)
                        .accessibilityHidden(true)
                }

                Image(systemName: icon)
                    .font(.system(size: 13, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? palette.accentText : iconTint)
                    .frame(width: 16)
                    .accessibilityHidden(true)

                Text(title)
                    .font(isSelected ? DanteTypography.navigationRowSelected : DanteTypography.navigationRow)
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: DanteSpacing.spaceXS)

                trailing()
            }
            .padding(.horizontal, 10)
            .frame(minHeight: DanteLayout.sidebarRowMinHeight)
            .background(
                rowBackground,
                in: RoundedRectangle(cornerRadius: DanteRadius.sidebarSelection, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DanteRadius.sidebarSelection, style: .continuous)
                    .strokeBorder(
                        isDropTargeted
                            ? palette.accent
                            : (isSelected && colorSchemeContrast == .increased ? palette.borderStrong : Color.clear),
                        lineWidth: 1.5
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DanteRadius.sidebarSelection, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .padding(.horizontal, DanteSpacing.spaceSM)
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
    }

    private var rowBackground: Color {
        if isDropTargeted { return palette.accentSubtle }
        if isSelected { return palette.settingsSelectedSidebarBackground }
        if isHovered { return palette.settingsSelectedSidebarBackground.opacity(0.55) }
        return .clear
    }
}

extension StudioSidebarNavRow where Trailing == EmptyView {
    init(
        title: String,
        icon: String,
        iconTint: Color,
        isSelected: Bool,
        isDropTargeted: Bool = false,
        showLeadingBar: Bool = false,
        palette: DantePalette,
        action: @escaping () -> Void
    ) {
        self.init(
            title: title,
            icon: icon,
            iconTint: iconTint,
            isSelected: isSelected,
            isDropTargeted: isDropTargeted,
            showLeadingBar: showLeadingBar,
            palette: palette,
            action: action,
            trailing: { EmptyView() }
        )
    }
}

// MARK: - Sidebar Preset Card (Popover Picker, Clean macOS 26 Chrome)

struct StudioSidebarPresetCard: View {
    let currentPreset: CreatorPreset
    let effectiveWPM: Int
    let listeningModeLabel: String
    let wpmForPreset: (CreatorPreset) -> Int
    let palette: DantePalette
    let onSelectPreset: (CreatorPreset) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isPresented = false
    @State private var isHovered = false
    @State private var hoveredPresetID: CreatorPresetID?

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 9) {
                ZStack {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(palette.accentSubtle)
                        .frame(width: 28, height: 28)
                    Image(systemName: currentPreset.systemImage)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                }
                .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 1) {
                    Text(currentPreset.name)
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Text("\(effectiveWPM) WPM · \(listeningModeLabel)")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
            .background(
                isHovered ? palette.surfaceHover : palette.settingsCardBackground,
                in: RoundedRectangle(cornerRadius: DanteRadius.button + 1, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DanteRadius.button + 1, style: .continuous)
                    .strokeBorder(
                        isHovered || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: DanteRadius.button + 1, style: .continuous))
        }
        .buttonStyle(.plain)
        .padding(.horizontal, DanteSpacing.spaceMD)
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
        .accessibilityLabel("Active preset: \(currentPreset.name)")
        .accessibilityValue("\(effectiveWPM) words per minute, \(listeningModeLabel)")
        .help("Switch Creator Format Preset")
        .onChange(of: isPresented) { _, open in
            if !open { hoveredPresetID = nil }
        }
        .popover(isPresented: $isPresented, arrowEdge: .trailing) {
            VStack(alignment: .leading, spacing: 2) {
                ForEach(CreatorPreset.all) { preset in
                    let isSelected = preset.id == currentPreset.id
                    let rowHovered = hoveredPresetID == preset.id
                    Button {
                        isPresented = false
                        onSelectPreset(preset)
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: preset.systemImage)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                .frame(width: 16)
                                .accessibilityHidden(true)
                            VStack(alignment: .leading, spacing: 1) {
                                Text(preset.name)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(palette.textPrimary)
                                Text("\(wpmForPreset(preset)) WPM")
                                    .font(.system(size: 10.5, design: .monospaced))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            Spacer(minLength: 10)
                            if isSelected {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 10.5, weight: .semibold))
                                    .foregroundStyle(palette.accentText)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                                .fill(rowHovered ? palette.surfaceHover : (isSelected ? palette.accentSubtle.opacity(0.7) : Color.clear))
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .onHover { hovering in
                        hoveredPresetID = hovering ? preset.id : (hoveredPresetID == preset.id ? nil : hoveredPresetID)
                    }
                }
            }
            .padding(6)
            .frame(width: 236)
            .background(palette.elevatedSurface)
            .preferredColorScheme(palette.isDark ? .dark : .light)
        }
    }
}

// MARK: - Grounded Sidebar Footer (Matches Settings Footer)

struct StudioSidebarFooter: View {
    let syncStatusLabel: String
    let syncStatusIcon: String
    let isSyncing: Bool
    let palette: DantePalette
    let onOpenAbout: () -> Void
    let onTriggerSync: () -> Void
    let onOpenFile: () -> Void
    let onOpenOnboarding: () -> Void
    let onOpenSettings: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            HStack(spacing: 6) {
                Button(action: onOpenAbout) {
                    HStack(spacing: 7) {
                        if let icon = NSImage(named: "AppIcon") {
                            Image(nsImage: icon)
                                .resizable()
                                .scaledToFit()
                                .frame(width: 22, height: 22)
                                .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        } else {
                            Text("D")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(.white)
                                .frame(width: 22, height: 22)
                                .background(palette.accent, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }

                        VStack(alignment: .leading, spacing: 1) {
                            Text("Dante Studio")
                                .font(.system(size: 11.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                            HStack(spacing: 3) {
                                Image(systemName: syncStatusIcon)
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(isSyncing ? palette.accentText : palette.statusSuccess)
                                Text(syncStatusLabel)
                                    .font(.system(size: 10))
                                    .foregroundStyle(palette.textTertiary)
                                    .lineLimit(1)
                            }
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityLabel("About Dante for Creators")
                .help("About Dante for Creators")

                Spacer(minLength: 2)

                HStack(spacing: 1) {
                    DanteStudioIconButton(
                        systemImage: syncStatusIcon,
                        isActive: isSyncing,
                        size: 22,
                        palette: palette,
                        action: onTriggerSync
                    )
                    .help("iCloud Sync: \(syncStatusLabel) (Click to sync now)")
                    .accessibilityLabel("Sync scripts with iCloud")

                    DanteStudioIconButton(
                        systemImage: "folder",
                        size: 22,
                        palette: palette,
                        action: onOpenFile
                    )
                    .accessibilityLabel("Open script or presentation")
                    .help("Open Script or Presentation (⌘O)")

                    DanteStudioIconButton(
                        systemImage: "sparkles",
                        size: 22,
                        palette: palette,
                        action: onOpenOnboarding
                    )
                    .accessibilityLabel("Open Creator Setup Guide")
                    .help("Creator Setup Guide")

                    DanteStudioIconButton(
                        systemImage: "gearshape",
                        size: 22,
                        palette: palette,
                        action: onOpenSettings
                    )
                    .accessibilityLabel("Open Settings")
                    .help("Settings (⌘,)")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 9)
        }
    }
}

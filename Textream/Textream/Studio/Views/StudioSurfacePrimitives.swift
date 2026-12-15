//
//  StudioSurfacePrimitives.swift
//  Dante for Creators (macOS)
//
//  Shared Studio visual compositions built directly on `DantePalette`,
//  `DanteDesignTokens`, and `SettingsComponents` so Write, Rehearse, Film,
//  Review, Sidebar, and Script Inspector share Settings' exact visual grammar.
//  Zero business state ownership (Script, Project, recording, or playback).
//

import SwiftUI

// MARK: - Centered Document Surface (Write Stage)

struct StudioDocumentSurface<Content: View>: View {
    let palette: DantePalette
    var maxWidth: CGFloat = DanteLayout.documentMaxWidth
    @ViewBuilder let content: () -> Content

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: maxWidth, maxHeight: .infinity, alignment: .topLeading)
        .background(
            palette.settingsCardBackground,
            in: RoundedRectangle(cornerRadius: DanteRadius.documentSurface, style: .continuous)
        )
        .clipShape(RoundedRectangle(cornerRadius: DanteRadius.documentSurface, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.documentSurface, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: strokeWidth
                )
        )
        .shadow(
            color: palette.isDark ? .clear : Color.black.opacity(0.045),
            radius: 10,
            x: 0,
            y: 2
        )
    }
}

// MARK: - Media & Rehearsal Elevated Surface (Rehearse / Film / Review)

struct StudioMediaSurface<Content: View>: View {
    let palette: DantePalette
    var padding: CGFloat = DanteSpacing.spaceLG
    @ViewBuilder let content: () -> Content

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .padding(padding)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            palette.settingsCardBackground,
            in: RoundedRectangle(cornerRadius: DanteRadius.mediaSurface, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.mediaSurface, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .shadow(
            color: palette.isDark ? .clear : Color.black.opacity(0.04),
            radius: 8,
            x: 0,
            y: 2
        )
    }
}

// MARK: - Aligned Bottom Action Dock (All Stages)

struct StudioActionDock<Content: View>: View {
    let palette: DantePalette
    var maxWidth: CGFloat = DanteLayout.documentMaxWidth
    @ViewBuilder let content: () -> Content

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        HStack(spacing: DanteSpacing.spaceSM) {
            content()
        }
        .padding(.horizontal, DanteSpacing.spaceMD + 2)
        .padding(.vertical, DanteSpacing.spaceSM + 1)
        .frame(maxWidth: maxWidth, minHeight: DanteLayout.actionDockMinHeight)
        .background(
            palette.settingsCardBackground,
            in: RoundedRectangle(cornerRadius: DanteRadius.actionDock, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.actionDock, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .shadow(
            color: palette.isDark ? .clear : Color.black.opacity(0.055),
            radius: 10,
            x: 0,
            y: 3
        )
    }
}

// MARK: - Stage Header (Mirrors SettingsPageHeader Hierarchy)

struct StudioStageHeader<Trailing: View>: View {
    let title: String
    let subtitle: String?
    let palette: DantePalette
    @ViewBuilder let trailing: () -> Trailing

    init(
        title: String,
        subtitle: String? = nil,
        palette: DantePalette,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.title = title
        self.subtitle = subtitle
        self.palette = palette
        self.trailing = trailing
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .center, spacing: DanteSpacing.spaceMD) {
                titleBlock
                Spacer(minLength: DanteSpacing.spaceSM)
                trailing()
            }

            VStack(alignment: .leading, spacing: DanteSpacing.spaceSM) {
                titleBlock
                HStack(spacing: DanteSpacing.spaceSM) {
                    trailing()
                    Spacer(minLength: 0)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(DanteTypography.pageTitle)
                .tracking(-0.3)
                .foregroundStyle(palette.textPrimary)
            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

extension StudioStageHeader where Trailing == EmptyView {
    init(title: String, subtitle: String? = nil, palette: DantePalette) {
        self.init(title: title, subtitle: subtitle, palette: palette, trailing: { EmptyView() })
    }
}

// MARK: - Empty State

struct DanteEmptyState<ActionContent: View>: View {
    let icon: String
    let title: String
    let message: String
    let palette: DantePalette
    @ViewBuilder let action: () -> ActionContent

    init(
        icon: String,
        title: String,
        message: String,
        palette: DantePalette,
        @ViewBuilder action: @escaping () -> ActionContent
    ) {
        self.icon = icon
        self.title = title
        self.message = message
        self.palette = palette
        self.action = action
    }

    var body: some View {
        VStack(spacing: DanteSpacing.spaceMD) {
            ZStack {
                RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
                    .fill(palette.surface)
                    .frame(width: 44, height: 44)
                RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    .frame(width: 44, height: 44)
                Image(systemName: icon)
                    .font(.system(size: 18, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            .accessibilityHidden(true)

            VStack(spacing: DanteSpacing.spaceXS) {
                Text(title)
                    .font(DanteTypography.sectionTitle)
                    .foregroundStyle(palette.textPrimary)
                    .multilineTextAlignment(.center)
                Text(message)
                    .font(.system(size: 12.5))
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 380)
            }

            action()
        }
        .padding(.vertical, DanteSpacing.space3XL)
        .padding(.horizontal, DanteSpacing.space2XL)
        .frame(maxWidth: .infinity)
    }
}

extension DanteEmptyState where ActionContent == EmptyView {
    init(icon: String, title: String, message: String, palette: DantePalette) {
        self.init(icon: icon, title: title, message: message, palette: palette, action: { EmptyView() })
    }
}

// MARK: - Inline Notice Banner

enum DanteInlineNoticeTone {
    case neutral
    case accent
    case warning
    case success
}

struct DanteInlineNotice<Trailing: View>: View {
    let icon: String
    let message: String
    let tone: DanteInlineNoticeTone
    let palette: DantePalette
    @ViewBuilder let trailing: () -> Trailing

    init(
        icon: String,
        message: String,
        tone: DanteInlineNoticeTone = .neutral,
        palette: DantePalette,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.icon = icon
        self.message = message
        self.tone = tone
        self.palette = palette
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: DanteSpacing.spaceSM + 2) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(tintColor)
                .accessibilityHidden(true)
            Text(message)
                .font(.system(size: 12.5))
                .foregroundStyle(palette.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: DanteSpacing.spaceSM)
            trailing()
        }
        .padding(.horizontal, DanteSpacing.spaceMD)
        .padding(.vertical, 10)
        .background(
            palette.settingsCardBackground,
            in: RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
                .strokeBorder(borderColor, lineWidth: 1)
        )
    }

    private var tintColor: Color {
        switch tone {
        case .neutral: return palette.textSecondary
        case .accent:  return palette.accentText
        case .warning: return palette.statusWarningText
        case .success: return palette.statusSuccess
        }
    }

    private var borderColor: Color {
        switch tone {
        case .neutral: return palette.borderSubtle
        case .accent:  return palette.accent.opacity(0.32)
        case .warning: return palette.statusWarningText.opacity(0.38)
        case .success: return palette.statusSuccess.opacity(0.35)
        }
    }
}

extension DanteInlineNotice where Trailing == EmptyView {
    init(
        icon: String,
        message: String,
        tone: DanteInlineNoticeTone = .neutral,
        palette: DantePalette
    ) {
        self.init(icon: icon, message: message, tone: tone, palette: palette, trailing: { EmptyView() })
    }
}

// MARK: - Compact Inspector Row (Shares SettingsRow Grammar)

struct StudioInspectorRow<Control: View>: View {
    let label: String
    let palette: DantePalette
    @ViewBuilder let control: () -> Control

    var body: some View {
        HStack(alignment: .center, spacing: DanteSpacing.spaceSM) {
            Text(label)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
            Spacer(minLength: DanteSpacing.spaceSM)
            control()
        }
        .padding(.horizontal, DanteSpacing.spaceMD)
        .padding(.vertical, 9)
    }
}

// MARK: - Popover Action Pill (Preserves Clean Pill Chrome on macOS 26)

struct StudioPopoverActionOption: Identifiable, Hashable {
    let id: String
    let title: String
    let subtitle: String?
    let systemImage: String?
    let isSelected: Bool
    let isDividerAbove: Bool

    init(
        id: String,
        title: String,
        subtitle: String? = nil,
        systemImage: String? = nil,
        isSelected: Bool = false,
        isDividerAbove: Bool = false
    ) {
        self.id = id
        self.title = title
        self.subtitle = subtitle
        self.systemImage = systemImage
        self.isSelected = isSelected
        self.isDividerAbove = isDividerAbove
    }
}

struct StudioPopoverDropdownPill: View {
    let title: String
    let icon: String?
    let iconColor: Color?
    let accentText: Bool
    let isDisabled: Bool
    let options: [StudioPopoverActionOption]
    let palette: DantePalette
    let onSelect: (String) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isPresented = false
    @State private var isHovered = false
    @State private var hoveredID: String?

    init(
        title: String,
        icon: String? = nil,
        iconColor: Color? = nil,
        accentText: Bool = false,
        isDisabled: Bool = false,
        options: [StudioPopoverActionOption],
        palette: DantePalette,
        onSelect: @escaping (String) -> Void
    ) {
        self.title = title
        self.icon = icon
        self.iconColor = iconColor
        self.accentText = accentText
        self.isDisabled = isDisabled
        self.options = options
        self.palette = palette
        self.onSelect = onSelect
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(iconColor ?? (accentText ? palette.accentText : palette.textSecondary))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(accentText ? palette.accentText : palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 4.5)
            .background(
                (isHovered && !isDisabled)
                    ? palette.surfaceHover
                    : (palette.isDark ? palette.elevatedSurface : palette.surface),
                in: RoundedRectangle(cornerRadius: DanteRadius.controlSmall + 1, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: DanteRadius.controlSmall + 1, style: .continuous)
                    .strokeBorder(
                        (isHovered && !isDisabled) || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                    )
            )
            .opacity(isDisabled ? 0.45 : 1)
            .contentShape(RoundedRectangle(cornerRadius: DanteRadius.controlSmall + 1, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .fixedSize()
        .accessibilityValue(title)
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ScrollView(.vertical, showsIndicators: options.count > 10) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(options) { option in
                        if option.isDividerAbove {
                            SettingsRowDivider(palette: palette)
                                .padding(.vertical, 4)
                                .padding(.horizontal, 6)
                        }
                        let rowHovered = hoveredID == option.id
                        Button {
                            isPresented = false
                            onSelect(option.id)
                        } label: {
                            HStack(spacing: 8) {
                                if let systemImage = option.systemImage {
                                    Image(systemName: systemImage)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(option.isSelected ? palette.accentText : palette.textSecondary)
                                        .frame(width: 15)
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(option.title)
                                        .font(.system(size: 12.5, weight: option.isSelected ? .semibold : .regular))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    if let subtitle = option.subtitle {
                                        Text(subtitle)
                                            .font(.system(size: 10.5))
                                            .foregroundStyle(palette.textTertiary)
                                            .lineLimit(1)
                                    }
                                }
                                Spacer(minLength: 10)
                                if option.isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                                    .fill(rowHovered ? palette.surfaceHover : (option.isSelected ? palette.accentSubtle.opacity(0.7) : Color.clear))
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            hoveredID = hovering ? option.id : (hoveredID == option.id ? nil : hoveredID)
                        }
                    }
                }
                .padding(6)
            }
            .frame(minWidth: 196, maxWidth: 280)
            .frame(maxHeight: 300)
            .background(palette.elevatedSurface)
        }
    }
}

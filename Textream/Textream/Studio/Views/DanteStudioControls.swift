//
//  DanteStudioControls.swift
//  Dante for Creators (macOS)
//
//  Bespoke Linear / Capy-inspired macOS control primitives for Dante Studio views.
//  Eliminates stock AppKit Aqua bevels (.bordered, .borderedProminent, .roundedBorder,
//  NSPopUpButton) so every modal sheet, inspector, and dashboard shares Dante's
//  exact layered achromatic surfaces, 1px hairline strokes, and #456AF6 cobalt CTAs.
//

import SwiftUI

// MARK: - Studio Button

enum DanteStudioButtonStyle {
    case primary
    case secondary
    case ghost
    case danger
    case recording

    static var destructive: DanteStudioButtonStyle { .danger }
}

private struct DanteStudioPressableButtonStyle: ButtonStyle {
    let reduceMotion: Bool

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.985 : 1.0)
            .opacity(configuration.isPressed ? 0.90 : 1.0)
            .animation(DanteMotion.easeOut(DanteMotion.press, reduceMotion: reduceMotion), value: configuration.isPressed)
    }
}

struct DanteStudioButton: View {
    let title: String
    let icon: String?
    let shortcutBadge: String?
    let style: DanteStudioButtonStyle
    let compact: Bool
    let fullWidth: Bool
    let isDisabled: Bool
    let isLoading: Bool
    let palette: DantePalette
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isHovered = false

    init(
        _ title: String,
        icon: String? = nil,
        shortcutBadge: String? = nil,
        style: DanteStudioButtonStyle = .secondary,
        compact: Bool = false,
        fullWidth: Bool = false,
        isDisabled: Bool = false,
        isLoading: Bool = false,
        palette: DantePalette,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.shortcutBadge = shortcutBadge
        self.style = style
        self.compact = compact
        self.fullWidth = fullWidth
        self.isDisabled = isDisabled
        self.isLoading = isLoading
        self.palette = palette
        self.action = action
    }

    private var cornerRadius: CGFloat {
        compact ? 7 : DanteRadius.button
    }

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    var body: some View {
        Button(role: style == .danger ? .destructive : nil, action: action) {
            HStack(spacing: compact ? 5 : 6) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                        .frame(width: 12, height: 12)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: compact ? 12 : 13, weight: (style == .primary || style == .recording) ? .semibold : .medium))
                    .lineLimit(1)
                    .fixedSize(horizontal: !fullWidth, vertical: false)
                if let shortcutBadge {
                    Text(shortcutBadge)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle((style == .primary || style == .recording) ? Color.white : palette.textTertiary)
                        .padding(.horizontal, 4.5)
                        .padding(.vertical, 1.5)
                        .background(
                            (style == .primary || style == .recording)
                                ? Color.black.opacity(0.22)
                                : palette.keycapBackground,
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                        .accessibilityHidden(true)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 10 : 13)
            .padding(.vertical, compact ? 5.5 : 7)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .fill(solidHoverDarkenOverlay)
            )
            .overlay(
                RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: strokeWidth)
            )
            .shadow(
                color: buttonShadowColor,
                radius: (style == .primary || style == .recording) ? 6 : 0,
                y: (style == .primary || style == .recording) ? 2 : 0
            )
            .opacity(isDisabled ? 0.42 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
        .buttonStyle(DanteStudioPressableButtonStyle(reduceMotion: reduceMotion))
        .disabled(isDisabled || isLoading)
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
    }

    private var solidHoverDarkenOverlay: Color {
        guard isHovered && !isDisabled && !isLoading else { return .clear }
        switch style {
        case .primary, .recording:
            return Color.black.opacity(0.10)
        default:
            return .clear
        }
    }

    private var buttonShadowColor: Color {
        switch style {
        case .primary:
            return palette.accent.opacity(palette.isDark ? 0.28 : 0.16)
        case .recording:
            return palette.recordActionFill.opacity(palette.isDark ? 0.30 : 0.18)
        default:
            return .clear
        }
    }

    private var foregroundColor: Color {
        switch style {
        case .primary, .recording: return .white
        case .secondary: return palette.textPrimary
        case .ghost:     return (isHovered && !isDisabled) ? palette.textPrimary : palette.textSecondary
        case .danger:    return palette.statusDanger
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary:
            return palette.accent
        case .recording:
            return palette.recordActionFill
        case .secondary:
            if isHovered && !isDisabled { return palette.surfaceHover }
            return palette.isDark ? palette.elevatedSurface : palette.settingsCardBackground
        case .ghost:
            return isHovered && !isDisabled ? palette.surfaceHover : .clear
        case .danger:
            return palette.statusDanger.opacity(isHovered && !isDisabled ? 0.18 : 0.10)
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary, .recording:
            return Color.white.opacity(palette.isDark ? 0.16 : 0.12)
        case .secondary:
            return (isHovered && !isDisabled) || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle
        case .ghost:
            return .clear
        case .danger:
            return palette.statusDanger.opacity(0.32)
        }
    }
}

// MARK: - Studio Compact Icon Button

struct DanteStudioIconButton: View {
    let systemImage: String
    let isActive: Bool
    let isDisabled: Bool
    let size: CGFloat
    let palette: DantePalette
    let action: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isHovered = false

    init(
        systemImage: String,
        isActive: Bool = false,
        isDisabled: Bool = false,
        size: CGFloat = 28,
        palette: DantePalette,
        action: @escaping () -> Void
    ) {
        self.systemImage = systemImage
        self.isActive = isActive
        self.isDisabled = isDisabled
        self.size = size
        self.palette = palette
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            let activeHover = isHovered && !isDisabled
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(isActive ? palette.accentText : (activeHover ? palette.textPrimary : palette.textSecondary))
                .frame(width: size, height: size)
                .background(
                    isActive
                        ? palette.accentSubtle
                        : (activeHover ? palette.surfaceHover : Color.clear),
                    in: RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous)
                        .strokeBorder(
                            isActive
                                ? palette.accentText.opacity(colorSchemeContrast == .increased ? 0.65 : 0.35)
                                : (activeHover ? palette.borderSubtle : Color.clear),
                            lineWidth: colorSchemeContrast == .increased ? 1.25 : 1
                        )
                )
                .opacity(isDisabled ? 0.42 : 1.0)
                .contentShape(RoundedRectangle(cornerRadius: DanteRadius.controlSmall, style: .continuous))
        }
        .buttonStyle(DanteStudioPressableButtonStyle(reduceMotion: reduceMotion))
        .disabled(isDisabled)
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
    }
}

// MARK: - Studio Dropdown Menu Pill (SwiftUI Popover — Preserves Pill Chrome on macOS 26)

struct DanteStudioMenuPill<Option: Hashable>: View {
    let icon: String?
    let options: [Option]
    @Binding var selection: Option
    let palette: DantePalette
    let compact: Bool
    let maxLabelWidth: CGFloat?
    let labelForOption: (Option) -> String

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isHovered = false
    @State private var isPresented = false
    @State private var hoveredOption: Option?

    init(
        icon: String? = nil,
        options: [Option],
        selection: Binding<Option>,
        palette: DantePalette,
        compact: Bool = true,
        maxLabelWidth: CGFloat? = nil,
        labelForOption: @escaping (Option) -> String
    ) {
        self.icon = icon
        self.options = options
        self._selection = selection
        self.palette = palette
        self.compact = compact
        self.maxLabelWidth = maxLabelWidth
        self.labelForOption = labelForOption
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            HStack(spacing: 5) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .accessibilityHidden(true)
                }
                Text(labelForOption(selection))
                    .font(.system(size: compact ? 11.5 : 12.5, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .frame(maxWidth: maxLabelWidth, alignment: .leading)
                Image(systemName: "chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, compact ? 9 : 11)
            .padding(.vertical, compact ? 5 : 6.5)
            .background(
                (isHovered ? palette.surfaceHover : (palette.isDark ? palette.elevatedSurface : palette.settingsCardBackground)),
                in: RoundedRectangle(cornerRadius: compact ? 7 : DanteRadius.button, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 7 : DanteRadius.button, style: .continuous)
                    .strokeBorder(
                        isHovered || colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: compact ? 7 : DanteRadius.button, style: .continuous))
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityValue(labelForOption(selection))
        .onHover { hovering in
            withAnimation(DanteMotion.easeInOut(DanteMotion.hover, reduceMotion: reduceMotion)) {
                isHovered = hovering
            }
        }
        .onChange(of: isPresented) { _, open in
            if !open { hoveredOption = nil }
        }
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            Group {
                if options.count > 10 {
                    ScrollView(.vertical, showsIndicators: true) {
                        menuOptionsList
                    }
                    .frame(maxHeight: 280)
                } else {
                    menuOptionsList
                }
            }
            .frame(minWidth: 168, maxWidth: 260)
            .background(palette.elevatedSurface)
            .preferredColorScheme(palette.isDark ? .dark : .light)
        }
    }

    private var menuOptionsList: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(options, id: \.self) { option in
                let isSelected = option == selection
                let rowHovered = hoveredOption == option
                Button {
                    selection = option
                    isPresented = false
                } label: {
                    HStack(spacing: 8) {
                        Text(labelForOption(option))
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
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
                    hoveredOption = hovering ? option : (hoveredOption == option ? nil : hoveredOption)
                }
            }
        }
        .padding(6)
    }
}

// MARK: - Studio Flat Input Field (with Optional Micro-Label & Color Swatch)

struct DanteStudioInputField: View {
    let label: String?
    let placeholder: String
    @Binding var text: String
    let icon: String?
    let colorSwatchHex: String?
    let isMonospaced: Bool
    let isSecure: Bool
    let accessibilityLabelText: String?
    let palette: DantePalette

    init(
        label: String? = nil,
        placeholder: String,
        text: Binding<String>,
        icon: String? = nil,
        colorSwatchHex: String? = nil,
        isMonospaced: Bool = false,
        isSecure: Bool = false,
        accessibilityLabel: String? = nil,
        palette: DantePalette
    ) {
        self.label = label
        self.placeholder = placeholder
        self._text = text
        self.icon = icon
        self.colorSwatchHex = colorSwatchHex
        self.isMonospaced = isMonospaced
        self.isSecure = isSecure
        self.accessibilityLabelText = accessibilityLabel ?? label
        self.palette = palette
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let label {
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(palette.textTertiary)
            }
            HStack(spacing: 6) {
                if let hex = colorSwatchHex, let swatch = Self.parseHexColor(hex) {
                    Circle()
                        .fill(swatch)
                        .frame(width: 11, height: 11)
                        .overlay(Circle().strokeBorder(palette.borderStrong, lineWidth: 0.75))
                        .accessibilityHidden(true)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)
                }

                Group {
                    if isSecure {
                        SecureField(placeholder, text: $text)
                    } else {
                        TextField(placeholder, text: $text)
                    }
                }
                .textFieldStyle(.plain)
                .font(isMonospaced ? .system(size: 12, design: .monospaced) : .system(size: 12.5))
                .foregroundStyle(palette.textPrimary)
                .accessibilityLabel(accessibilityLabelText ?? placeholder)
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 6)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
    }

    static func parseHexColor(_ raw: String) -> Color? {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).replacingOccurrences(of: "#", with: "")
        guard cleaned.count == 6, let value = UInt64(cleaned, radix: 16) else { return nil }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return Color(red: r, green: g, blue: b)
    }
}

// MARK: - Studio Modal Sheet Header

struct DanteStudioSheetHeader<Trailing: View>: View {
    let icon: String
    let title: String
    let subtitle: String
    let modelBadge: String?
    let palette: DantePalette
    let onClose: (() -> Void)?
    @ViewBuilder let trailing: () -> Trailing

    @State private var isCloseHovered = false

    init(
        icon: String,
        title: String,
        subtitle: String,
        modelBadge: String? = nil,
        palette: DantePalette,
        onClose: (() -> Void)? = nil,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.icon = icon
        self.title = title
        self.subtitle = subtitle
        self.modelBadge = modelBadge
        self.palette = palette
        self.onClose = onClose
        self.trailing = trailing
    }

    var body: some View {
        HStack(spacing: 11) {
            Image(systemName: icon)
                .font(.system(size: 14.5, weight: .semibold))
                .foregroundStyle(palette.accentText)
                .frame(width: 30, height: 30)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.accentText.opacity(0.22), lineWidth: 1)
                )
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 14.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(subtitle)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 10)

            trailing()

            if let modelBadge {
                HStack(spacing: 5) {
                    Circle()
                        .fill(palette.statusSuccess)
                        .frame(width: 5.5, height: 5.5)
                        .accessibilityHidden(true)
                    Text(modelBadge)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .padding(.horizontal, 8.5)
                .padding(.vertical, 4)
                .background(palette.canvasBackground, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
            }

            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(isCloseHovered ? palette.textPrimary : palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .background(
                            isCloseHovered ? palette.surfaceHover : Color.clear,
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close \(title)")
                .onHover { hovering in isCloseHovered = hovering }
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 13)
        .background(palette.surface)
    }
}

extension DanteStudioSheetHeader where Trailing == EmptyView {
    init(
        icon: String,
        title: String,
        subtitle: String,
        modelBadge: String? = nil,
        palette: DantePalette,
        onClose: (() -> Void)? = nil
    ) {
        self.init(
            icon: icon,
            title: title,
            subtitle: subtitle,
            modelBadge: modelBadge,
            palette: palette,
            onClose: onClose,
            trailing: { EmptyView() }
        )
    }
}

// MARK: - Studio Thin Progress Bar & Semantic Status Pill

struct DanteStudioThinProgressBar: View {
    let progress: Double
    let tint: Color
    let palette: DantePalette
    var height: CGFloat = 5

    static func clampedProgress(_ progress: Double) -> Double {
        guard progress.isFinite else { return 0.0 }
        return min(1.0, max(0.0, progress))
    }

    private var clamped: Double {
        Self.clampedProgress(progress)
    }

    var body: some View {
        GeometryReader { geo in
            let fillWidth = clamped > 0
                ? min(geo.size.width, max(height, geo.size.width * clamped))
                : 0
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(palette.isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08))
                Capsule()
                    .fill(tint)
                    .frame(width: fillWidth)
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityValue("\(Int((clamped * 100).rounded()))%")
    }
}

struct DanteStudioStatusPill: View {
    let label: String
    let color: Color
    var showDot: Bool = true

    var body: some View {
        HStack(spacing: 5) {
            if showDot {
                Circle()
                    .fill(color)
                    .frame(width: 5.5, height: 5.5)
                    .accessibilityHidden(true)
            }
            Text(label)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 8.5)
        .padding(.vertical, 3.5)
        .background(color.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.28), lineWidth: 1))
    }
}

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
}

struct DanteStudioButton: View {
    let title: String
    let icon: String?
    let style: DanteStudioButtonStyle
    let compact: Bool
    let fullWidth: Bool
    let isDisabled: Bool
    let palette: DantePalette
    let action: () -> Void

    @State private var isHovered = false

    init(
        _ title: String,
        icon: String? = nil,
        style: DanteStudioButtonStyle = .secondary,
        compact: Bool = false,
        fullWidth: Bool = false,
        isDisabled: Bool = false,
        palette: DantePalette,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.style = style
        self.compact = compact
        self.fullWidth = fullWidth
        self.isDisabled = isDisabled
        self.palette = palette
        self.action = action
    }

    var body: some View {
        Button(role: style == .danger ? .destructive : nil, action: action) {
            HStack(spacing: compact ? 5 : 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.system(size: compact ? 11.5 : 12.5, weight: style == .primary ? .semibold : .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, compact ? 10 : 13)
            .padding(.vertical, compact ? 5 : 6.5)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .shadow(
                color: style == .primary ? palette.accent.opacity(palette.isDark ? 0.28 : 0.18) : .clear,
                radius: style == .primary ? 6 : 0,
                y: style == .primary ? 2 : 0
            )
            .opacity(isDisabled ? 0.42 : 1.0)
            .contentShape(RoundedRectangle(cornerRadius: compact ? 7 : 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .onHover { hovering in isHovered = hovering }
    }

    private var foregroundColor: Color {
        switch style {
        case .primary:   return .white
        case .secondary: return palette.textPrimary
        case .ghost:     return isHovered ? palette.textPrimary : palette.textSecondary
        case .danger:    return palette.statusDanger
        }
    }

    private var backgroundColor: Color {
        switch style {
        case .primary:
            return isHovered && !isDisabled ? palette.accent.opacity(0.88) : palette.accent
        case .secondary:
            if isHovered && !isDisabled { return palette.surfaceHover }
            return palette.isDark ? palette.elevatedSurface : palette.surface
        case .ghost:
            return isHovered && !isDisabled ? palette.surfaceHover : .clear
        case .danger:
            return palette.statusDanger.opacity(isHovered && !isDisabled ? 0.18 : 0.11)
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary:   return Color.white.opacity(palette.isDark ? 0.16 : 0.12)
        case .secondary: return isHovered && !isDisabled ? palette.borderStrong : palette.borderSubtle
        case .ghost:     return .clear
        case .danger:    return palette.statusDanger.opacity(0.32)
        }
    }
}

// MARK: - Studio Dropdown Menu Pill

struct DanteStudioMenuPill<Option: Hashable>: View {
    let icon: String?
    let options: [Option]
    @Binding var selection: Option
    let palette: DantePalette
    let compact: Bool
    let maxLabelWidth: CGFloat?
    let labelForOption: (Option) -> String

    @State private var isHovered = false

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
        Menu {
            ForEach(options, id: \.self) { option in
                Button {
                    selection = option
                } label: {
                    if option == selection {
                        Label(labelForOption(option), systemImage: "checkmark")
                    } else {
                        Text(labelForOption(option))
                    }
                }
            }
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
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8.5, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, compact ? 8.5 : 11)
            .padding(.vertical, compact ? 5 : 6.5)
            .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .background(
            (isHovered ? palette.surfaceHover : (palette.isDark ? palette.elevatedSurface : palette.surface)),
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(isHovered ? palette.borderStrong : palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityValue(labelForOption(selection))
        .onHover { hovering in isHovered = hovering }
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

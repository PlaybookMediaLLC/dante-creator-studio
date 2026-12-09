//
//  DanteStudioControlsIOS.swift
//  TextreamiOS
//
//  Bespoke Capy / Linear-inspired iOS & iPadOS control kit mirroring macOS
//  `DanteStudioControls.swift` while enforcing 44pt minimum touch targets and
//  full VoiceOver accessibility across all iOS Gemini AI & Studio parity views.
//

import SwiftUI

// MARK: - Studio Action Button (iOS / iPadOS)

enum DanteIOSButtonStyleKind {
    case primary
    case secondary
    case ghost
    case danger
}

struct DanteIOSButton: View {
    let title: String
    let icon: String?
    let style: DanteIOSButtonStyleKind
    let compact: Bool
    let fullWidth: Bool
    let isDisabled: Bool
    let accessibilityLabelText: String?
    let palette: DantePalette
    let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    init(
        _ title: String,
        icon: String? = nil,
        style: DanteIOSButtonStyleKind = .secondary,
        compact: Bool = false,
        fullWidth: Bool = false,
        isDisabled: Bool = false,
        accessibilityLabel: String? = nil,
        palette: DantePalette,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.style = style
        self.compact = compact
        self.fullWidth = fullWidth
        self.isDisabled = isDisabled
        self.accessibilityLabelText = accessibilityLabel
        self.palette = palette
        self.action = action
    }

    var body: some View {
        Button(role: style == .danger ? .destructive : nil, action: action) {
            HStack(spacing: title.isEmpty ? 0 : 6) {
                if let icon {
                    Image(systemName: icon)
                        .font((compact ? Font.footnote : Font.subheadline).weight(.semibold))
                        .accessibilityHidden(true)
                }
                if !title.isEmpty {
                    Text(title)
                        .font((compact ? Font.footnote : Font.subheadline).weight(.semibold))
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                        .multilineTextAlignment(.center)
                        .minimumScaleFactor(0.85)
                }
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, title.isEmpty ? 10 : (compact ? 12 : 16))
            .padding(.vertical, compact ? 6 : 8)
            .frame(minWidth: title.isEmpty ? 44 : nil, minHeight: compact ? 38 : 44)
            .frame(maxWidth: fullWidth ? .infinity : nil)
            .background(backgroundFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            // Always preserve Apple's 44×44pt minimum HIG touch target even for compact visual pills.
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .accessibilityLabel(accessibilityLabelText ?? title)
    }

    private var foregroundColor: Color {
        switch style {
        case .primary:   return .white
        case .secondary: return palette.textPrimary
        case .ghost:     return palette.textSecondary
        case .danger:    return palette.statusDanger
        }
    }

    private var backgroundFill: Color {
        switch style {
        case .primary:
            return palette.accent
        case .secondary:
            return palette.isDark ? palette.elevatedSurface : palette.surface
        case .ghost:
            return .clear
        case .danger:
            return palette.statusDanger.opacity(0.12)
        }
    }

    private var borderColor: Color {
        switch style {
        case .primary:   return palette.accent.opacity(0.35)
        case .secondary: return palette.borderSubtle
        case .ghost:     return .clear
        case .danger:    return palette.statusDanger.opacity(0.28)
        }
    }
}

// MARK: - Studio Flat Input Field with Optional Hex Color Swatch (iOS / iPadOS)

struct DanteIOSInputField: View {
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
        VStack(alignment: .leading, spacing: 5) {
            if let label {
                Text(label)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textTertiary)
                    .accessibilityHidden(true)
            }
            HStack(spacing: colorSwatchHex != nil ? 6 : 8) {
                if let hex = colorSwatchHex {
                    let swatch = Self.parseHexColor(hex)
                    Circle()
                        .fill(swatch ?? palette.surfaceHover)
                        .frame(width: 14, height: 14)
                        .overlay(
                            Circle().strokeBorder(
                                swatch == nil ? palette.borderSubtle : palette.borderStrong,
                                lineWidth: 0.75
                            )
                        )
                        .accessibilityHidden(true)
                } else if let icon {
                    Image(systemName: icon)
                        .font(.footnote.weight(.medium))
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
                .font(isMonospaced ? .footnote.monospaced() : .subheadline)
                .foregroundStyle(palette.textPrimary)
                .accessibilityLabel(accessibilityLabelText ?? placeholder)
            }
            .padding(.horizontal, colorSwatchHex != nil ? 9 : 12)
            .frame(minHeight: 44)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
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

// MARK: - Studio Thin Progress Bar (iOS / iPadOS)

struct DanteIOSThinProgressBar: View {
    let progress: Double
    let tint: Color
    let palette: DantePalette
    var height: CGFloat = 5

    static func clampedProgress(_ progress: Double) -> Double {
        guard progress.isFinite else { return 0 }
        return min(1, max(0, progress))
    }

    private var clamped: Double {
        Self.clampedProgress(progress)
    }

    var body: some View {
        GeometryReader { geo in
            let fillWidth = clamped > 0 ? min(geo.size.width, max(height, geo.size.width * clamped)) : 0
            ZStack(alignment: .leading) {
                Capsule().fill(palette.borderSubtle)
                if fillWidth > 0 {
                    Capsule()
                        .fill(tint)
                        .frame(width: fillWidth)
                }
            }
        }
        .frame(height: height)
        .accessibilityElement(children: .ignore)
        .accessibilityValue("\(Int((clamped * 100).rounded())) percent")
    }
}

// MARK: - Studio Status Pill (iOS / iPadOS)

struct DanteIOSStatusPill: View {
    let label: String
    let color: Color

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
                .accessibilityHidden(true)
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(color)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(color.opacity(0.13), in: Capsule())
        .overlay(Capsule().strokeBorder(color.opacity(0.28), lineWidth: 1))
    }
}

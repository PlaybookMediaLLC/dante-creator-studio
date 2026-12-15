//
//  SettingsComponents.swift
//  Dante for Creators
//
//  Reusable modern Settings UI primitives: clean grouped cards, hairline row
//  dividers, bordered dropdown pills, visual appearance thumbnails, color
//  swatch + hex controls, copyable pills, cached QR codes, and live prompt preview.
//

import AppKit
import CoreImage.CIFilterBuiltins
import SwiftUI

// MARK: - Page Header

struct SettingsPageHeader: View {
    let title: String
    let subtitle: String?
    let palette: DantePalette

    init(title: String, subtitle: String? = nil, palette: DantePalette) {
        self.title = title
        self.subtitle = subtitle
        self.palette = palette
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.3)
                .foregroundStyle(palette.textPrimary)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Section & Card Container

struct SettingsSection<Trailing: View, Content: View>: View {
    let title: String?
    let subtitle: String?
    let palette: DantePalette
    @ViewBuilder let trailing: () -> Trailing
    @ViewBuilder let content: () -> Content

    init(
        title: String? = nil,
        subtitle: String? = nil,
        palette: DantePalette,
        @ViewBuilder trailing: @escaping () -> Trailing,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.title = title
        self.subtitle = subtitle
        self.palette = palette
        self.trailing = trailing
        self.content = content
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            if title != nil || subtitle != nil || Trailing.self != EmptyView.self {
                HStack(alignment: .lastTextBaseline, spacing: 12) {
                    VStack(alignment: .leading, spacing: 3) {
                        if let title {
                            Text(title)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                                .accessibilityAddTraits(.isHeader)
                        }
                        if let subtitle {
                            Text(subtitle)
                                .font(.system(size: 12))
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }

                    Spacer(minLength: 12)

                    trailing()
                }
            }

            SettingsCard(palette: palette) {
                content()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

extension SettingsSection where Trailing == EmptyView {
    init(
        title: String? = nil,
        subtitle: String? = nil,
        palette: DantePalette,
        @ViewBuilder content: @escaping () -> Content
    ) {
        self.init(
            title: title,
            subtitle: subtitle,
            palette: palette,
            trailing: { EmptyView() },
            content: content
        )
    }
}

struct SettingsCard<Content: View>: View {
    let palette: DantePalette
    var cornerRadius: CGFloat = DanteRadius.card
    var elevated: Bool = false
    @ViewBuilder let content: () -> Content

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            palette.settingsCardBackground,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: strokeWidth
                )
        )
        .shadow(
            color: (elevated && !palette.isDark) ? Color.black.opacity(0.045) : .clear,
            radius: elevated ? 8 : 0,
            x: 0,
            y: elevated ? 2 : 0
        )
    }
}

// MARK: - Hairline Row Divider

struct SettingsRowDivider: View {
    let palette: DantePalette

    var body: some View {
        Rectangle()
            .fill(palette.settingsDivider)
            .frame(height: 1)
    }
}

// MARK: - Standard Horizontal Setting Row

struct SettingsRow<Control: View>: View {
    let title: String
    let subtitle: String?
    let icon: String?
    let iconColor: Color?
    let palette: DantePalette
    @ViewBuilder let control: () -> Control

    init(
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        iconColor: Color? = nil,
        palette: DantePalette,
        @ViewBuilder control: @escaping () -> Control
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.iconColor = iconColor
        self.palette = palette
        self.control = control
    }

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            if let icon {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(palette.surface)
                        .frame(width: 34, height: 34)
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        .frame(width: 34, height: 34)
                    Image(systemName: icon)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(iconColor ?? palette.textSecondary)
                }
                .accessibilityHidden(true)
            }

            VStack(alignment: .leading, spacing: 2.5) {
                Text(title)
                    .font(.system(size: 13.5, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .fixedSize(horizontal: false, vertical: true)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            control()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
        .frame(minHeight: 54)
    }
}

// MARK: - Cobalt Switch Toggle Style

struct SettingsSwitchToggleStyle: ToggleStyle {
    let palette: DantePalette
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    func makeBody(configuration: Configuration) -> some View {
        let isOn = configuration.isOn
        Button {
            withAnimation(reduceMotion ? nil : .spring(response: 0.22, dampingFraction: 0.85)) {
                configuration.isOn.toggle()
            }
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(
                        isOn
                            ? palette.accent
                            : (palette.isDark ? Color.white.opacity(0.16) : Color.black.opacity(0.14))
                    )
                    .frame(width: 34, height: 20)
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                isOn
                                    ? (colorSchemeContrast == .increased ? palette.borderStrong : Color.clear)
                                    : (colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle),
                                lineWidth: colorSchemeContrast == .increased ? 1.25 : 0.75
                            )
                    )

                Circle()
                    .fill(Color.white)
                    .frame(width: 16, height: 16)
                    .shadow(color: Color.black.opacity(0.18), radius: 1.5, x: 0, y: 1)
                    .padding(2)
            }
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityValue(isOn ? "On" : "Off")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Toggle Switch Row

struct SettingsToggleRow: View {
    let title: String
    let subtitle: String?
    let icon: String?
    let iconColor: Color?
    @Binding var isOn: Bool
    let palette: DantePalette

    init(
        title: String,
        subtitle: String? = nil,
        icon: String? = nil,
        iconColor: Color? = nil,
        isOn: Binding<Bool>,
        palette: DantePalette
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.iconColor = iconColor
        self._isOn = isOn
        self.palette = palette
    }

    var body: some View {
        SettingsRow(
            title: title,
            subtitle: subtitle,
            icon: icon,
            iconColor: iconColor,
            palette: palette
        ) {
            Toggle("", isOn: $isOn)
                .labelsHidden()
                .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                .accessibilityLabel(title)
        }
    }
}

// MARK: - Bordered Dropdown Picker (SwiftUI Popover — Preserves Pill Chrome on macOS 26)

struct SettingsMenuPicker<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let labelForOption: (Option) -> String
    let iconForOption: ((Option) -> String)?
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let accessibilityTitle: String?
    let palette: DantePalette

    @State private var isPresented = false
    @State private var hoveredID: Option.ID?

    init(
        options: [Option],
        selection: Binding<Option>,
        minWidth: CGFloat = 132,
        maxWidth: CGFloat = 220,
        accessibilityTitle: String? = nil,
        palette: DantePalette,
        iconForOption: ((Option) -> String)? = nil,
        labelForOption: @escaping (Option) -> String
    ) {
        self.options = options
        self._selection = selection
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.accessibilityTitle = accessibilityTitle
        self.palette = palette
        self.iconForOption = iconForOption
        self.labelForOption = labelForOption
    }

    var body: some View {
        Button {
            isPresented.toggle()
        } label: {
            SettingsDropdownPillLabel(
                text: labelForOption(selection),
                icon: iconForOption?(selection),
                minWidth: minWidth,
                maxWidth: maxWidth,
                palette: palette
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(accessibilityTitle ?? labelForOption(selection))
        .accessibilityValue(labelForOption(selection))
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ScrollView(.vertical, showsIndicators: options.count > 10) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(options) { option in
                        let isSelected = option == selection
                        let isHovered = hoveredID == option.id
                        Button {
                            selection = option
                            isPresented = false
                        } label: {
                            HStack(spacing: 8) {
                                if let icon = iconForOption?(option) {
                                    Image(systemName: icon)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                        .frame(width: 15)
                                }
                                Text(labelForOption(option))
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 10)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isHovered ? palette.surfaceHover : (isSelected ? palette.accentSubtle.opacity(0.7) : Color.clear))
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
            .frame(minWidth: max(minWidth + 24, 196), maxWidth: 280)
            .frame(maxHeight: 300)
            .background(palette.elevatedSurface)
        }
    }
}

/// String-keyed dropdown option for dynamic lists (locales, microphones, local models).
struct SettingsDropdownOption: Identifiable, Hashable, Sendable {
    let id: String
    let label: String
    let icon: String?

    init(id: String, label: String, icon: String? = nil) {
        self.id = id
        self.label = label
        self.icon = icon
    }
}

struct SettingsStringMenuPicker: View {
    let options: [SettingsDropdownOption]
    @Binding var selectedID: String
    let placeholder: String
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let accessibilityTitle: String
    let palette: DantePalette

    @State private var isPresented = false
    @State private var hoveredID: String?

    init(
        options: [SettingsDropdownOption],
        selectedID: Binding<String>,
        placeholder: String = "Select…",
        minWidth: CGFloat = 160,
        maxWidth: CGFloat = 220,
        accessibilityTitle: String,
        palette: DantePalette
    ) {
        self.options = options
        self._selectedID = selectedID
        self.placeholder = placeholder
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.accessibilityTitle = accessibilityTitle
        self.palette = palette
    }

    private var activeOption: SettingsDropdownOption? {
        options.first(where: { $0.id == selectedID })
    }

    var body: some View {
        let displayLabel = activeOption?.label ?? placeholder
        Button {
            isPresented.toggle()
        } label: {
            SettingsDropdownPillLabel(
                text: displayLabel,
                icon: activeOption?.icon,
                minWidth: minWidth,
                maxWidth: maxWidth,
                palette: palette
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
        .accessibilityLabel(accessibilityTitle)
        .accessibilityValue(displayLabel)
        .popover(isPresented: $isPresented, arrowEdge: .bottom) {
            ScrollView(.vertical, showsIndicators: options.count > 10) {
                VStack(alignment: .leading, spacing: 2) {
                    ForEach(options) { option in
                        let isSelected = option.id == selectedID
                        let isHovered = hoveredID == option.id
                        Button {
                            selectedID = option.id
                            isPresented = false
                        } label: {
                            HStack(spacing: 8) {
                                if let icon = option.icon {
                                    Image(systemName: icon)
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                        .frame(width: 15)
                                }
                                Text(option.label)
                                    .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                Spacer(minLength: 10)
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 10.5, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6.5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isHovered ? palette.surfaceHover : (isSelected ? palette.accentSubtle.opacity(0.7) : Color.clear))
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
            .frame(minWidth: max(minWidth + 24, 210), maxWidth: 300)
            .frame(maxHeight: 300)
            .background(palette.elevatedSurface)
        }
    }
}

/// Shared bordered dropdown pill surface used across settings pickers.
struct SettingsDropdownPillLabel: View {
    let text: String
    let icon: String?
    let minWidth: CGFloat
    let maxWidth: CGFloat
    let palette: DantePalette

    init(
        text: String,
        icon: String? = nil,
        minWidth: CGFloat = 148,
        maxWidth: CGFloat = 220,
        palette: DantePalette
    ) {
        self.text = text
        self.icon = icon
        self.minWidth = minWidth
        self.maxWidth = maxWidth
        self.palette = palette
    }

    var body: some View {
        HStack(spacing: 8) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            Text(text)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            Image(systemName: "chevron.down")
                .font(.system(size: 9.5, weight: .semibold))
                .foregroundStyle(palette.textTertiary)
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .frame(minWidth: minWidth, maxWidth: maxWidth)
        .background(
            palette.elevatedSurface,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Segmented Pill Control

struct SettingsSegmentedPill<Option: Hashable & Identifiable>: View {
    let options: [Option]
    @Binding var selection: Option
    let palette: DantePalette
    let labelForOption: (Option) -> String
    var accessibilityLabelForOption: ((Option) -> String)? = nil

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    var body: some View {
        let strokeColor = colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle
        let strokeWidth: CGFloat = colorSchemeContrast == .increased ? 1.5 : 1
        HStack(spacing: 2) {
            ForEach(options) { option in
                let isSelected = option == selection
                let label = labelForOption(option)
                let accessibilityLabel = accessibilityLabelForOption?(option) ?? label
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        selection = option
                    }
                } label: {
                    Text(label)
                        .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                        .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                        .lineLimit(1)
                        .padding(.horizontal, 11)
                        .padding(.vertical, 5)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isSelected ? palette.activeTabBackground : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isSelected ? strokeColor : Color.clear, lineWidth: strokeWidth)
                        )
                        .shadow(
                            color: (isSelected && !palette.isDark) ? Color.black.opacity(0.05) : Color.clear,
                            radius: 1.5,
                            x: 0,
                            y: 1
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(accessibilityLabel)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(3)
        .background(
            palette.surface,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: strokeWidth)
        )
        .fixedSize()
    }
}

// MARK: - Slider Row

struct SettingsSliderRow: View {
    let title: String
    let subtitle: String?
    let valueLabel: String
    let accessibilityValueLabel: String?
    @Binding var value: Double
    let range: ClosedRange<Double>
    let step: Double
    let leadingLabel: String?
    let trailingLabel: String?
    let palette: DantePalette

    init(
        title: String,
        subtitle: String? = nil,
        valueLabel: String,
        accessibilityValueLabel: String? = nil,
        value: Binding<Double>,
        range: ClosedRange<Double>,
        step: Double,
        leadingLabel: String? = nil,
        trailingLabel: String? = nil,
        palette: DantePalette
    ) {
        self.title = title
        self.subtitle = subtitle
        self.valueLabel = valueLabel
        self.accessibilityValueLabel = accessibilityValueLabel
        self._value = value
        self.range = range
        self.step = step
        self.leadingLabel = leadingLabel
        self.trailingLabel = trailingLabel
        self.palette = palette
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Text(valueLabel)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 4)
                    .background(
                        palette.surface,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .fixedSize()
            }

            VStack(spacing: 4) {
                Slider(value: $value, in: range, step: step)
                    .tint(palette.accent)
                    .accessibilityLabel(title)
                    .accessibilityValue(accessibilityValueLabel ?? valueLabel)

                if leadingLabel != nil || trailingLabel != nil {
                    HStack {
                        Text(leadingLabel ?? "")
                        Spacer()
                        Text(trailingLabel ?? "")
                    }
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textTertiary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

// MARK: - Copyable Value Pill

struct SettingsCopyablePill: View {
    let value: String
    let accentValue: Bool
    let isSensitive: Bool
    let accessibilityContext: String
    let palette: DantePalette

    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    init(
        value: String,
        accentValue: Bool = false,
        isSensitive: Bool = false,
        accessibilityContext: String = "value",
        palette: DantePalette
    ) {
        self.value = value
        self.accentValue = accentValue
        self.isSensitive = isSensitive
        self.accessibilityContext = accessibilityContext
        self.palette = palette
    }

    var body: some View {
        HStack(spacing: 8) {
            Text(value)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(accentValue ? palette.accentText : palette.textPrimary)
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)

            Button {
                copyToPasteboard()
                withAnimation(.easeInOut(duration: 0.15)) {
                    didCopy = true
                }
                resetTask?.cancel()
                resetTask = Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(1500))
                    guard !Task.isCancelled else { return }
                    withAnimation(.easeInOut(duration: 0.15)) {
                        didCopy = false
                    }
                }
            } label: {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(didCopy ? palette.statusSuccess : palette.textSecondary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(didCopy ? "Copied" : "Copy to clipboard")
            .accessibilityLabel(didCopy ? "Copied \(accessibilityContext)" : "Copy \(accessibilityContext)")
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .padding(.vertical, 5)
        .background(
            palette.surface,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .onDisappear {
            resetTask?.cancel()
        }
    }

    private func copyToPasteboard() {
        let pasteboard = NSPasteboard.general
        if isSensitive {
            pasteboard.prepareForNewContents(with: .currentHostOnly)
            pasteboard.setString(value, forType: .string)
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.TransientType"))
            pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        } else {
            pasteboard.clearContents()
            pasteboard.setString(value, forType: .string)
        }
    }
}

// MARK: - Cached QR Code View

struct SettingsQRCodeView: View {
    private static let ciContext = CIContext()

    let url: String
    let size: CGFloat
    let palette: DantePalette

    @State private var renderedImage: NSImage?

    init(url: String, size: CGFloat = 86, palette: DantePalette) {
        self.url = url
        self.size = size
        self.palette = palette
    }

    var body: some View {
        Group {
            if let renderedImage {
                Image(nsImage: renderedImage)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
            } else {
                Color.clear
            }
        }
        .frame(width: size, height: size)
        .padding(6)
        .background(Color.white, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityLabel("QR code for \(url)")
        .task(id: url) {
            renderedImage = Self.renderQRCode(from: url)
        }
    }

    private static func renderQRCode(from string: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let ciImage = filter.outputImage else { return nil }
        let scale = 10.0
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }
}

// MARK: - Status Pill

struct SettingsStatusPill: View {
    let label: String
    let color: Color
    let palette: DantePalette

    var body: some View {
        HStack(spacing: 5) {
            Circle()
                .fill(color)
                .frame(width: 6, height: 6)
            Text(label)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            palette.surface,
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .fixedSize()
    }
}

// MARK: - Action & External Link Buttons

struct SettingsActionButton: View {
    let title: String
    let icon: String?
    let isDestructive: Bool
    let isProminent: Bool
    let isDisabled: Bool
    let palette: DantePalette
    let action: () -> Void

    init(
        _ title: String,
        icon: String? = nil,
        isDestructive: Bool = false,
        isProminent: Bool = false,
        isDisabled: Bool = false,
        palette: DantePalette,
        action: @escaping () -> Void
    ) {
        self.title = title
        self.icon = icon
        self.isDestructive = isDestructive
        self.isProminent = isProminent
        self.isDisabled = isDisabled
        self.palette = palette
        self.action = action
    }

    var body: some View {
        Button(role: isDestructive ? .destructive : nil, action: action) {
            HStack(spacing: 6) {
                if let icon {
                    Image(systemName: icon)
                        .font(.system(size: 11.5, weight: .medium))
                }
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(foregroundColor)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(backgroundColor, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(borderColor, lineWidth: 1)
            )
            .opacity(isDisabled ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .fixedSize()
    }

    private var foregroundColor: Color {
        if isDestructive { return palette.statusDanger }
        if isProminent { return .white }
        return palette.textPrimary
    }

    private var backgroundColor: Color {
        if isProminent { return palette.accent }
        if isDestructive { return palette.statusDanger.opacity(palette.isDark ? 0.14 : 0.08) }
        return palette.elevatedSurface
    }

    private var borderColor: Color {
        if isProminent { return Color.clear }
        if isDestructive { return palette.statusDanger.opacity(0.28) }
        return palette.borderSubtle
    }
}

struct SettingsExternalLinkPill: View {
    let title: String
    let destination: URL
    let palette: DantePalette

    var body: some View {
        Link(destination: destination) {
            HStack(spacing: 4) {
                Text(title)
                Image(systemName: "arrow.up.right")
                    .font(.system(size: 10, weight: .semibold))
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(palette.textPrimary)
            .padding(.horizontal, 10)
            .padding(.vertical, 5.5)
            .background(
                palette.elevatedSurface,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .fixedSize()
    }
}

// MARK: - Visual Mode Preview Picker (System / Light / Dark)

struct SettingsVisualModePicker: View {
    @Binding var selection: AppAppearance
    let palette: DantePalette

    var body: some View {
        HStack(spacing: 10) {
            ForEach(AppAppearance.allCases) { appearance in
                let isSelected = selection == appearance
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        selection = appearance
                    }
                } label: {
                    VStack(spacing: 5) {
                        modeThumbnail(for: appearance)
                            .frame(width: 68, height: 46)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(
                                        isSelected ? palette.accent : palette.borderSubtle,
                                        lineWidth: isSelected ? 2 : 1
                                    )
                            )
                            .shadow(
                                color: isSelected ? palette.accent.opacity(0.22) : Color.clear,
                                radius: 4,
                                x: 0,
                                y: 1
                            )

                        Text(appearance.label)
                            .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(appearance.label) appearance")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .fixedSize()
    }

    @ViewBuilder
    private func modeThumbnail(for appearance: AppAppearance) -> some View {
        switch appearance {
        case .light:
            miniWindowArtwork(isDark: false)
        case .dark:
            miniWindowArtwork(isDark: true)
        case .system:
            ZStack {
                miniWindowArtwork(isDark: false)
                miniWindowArtwork(isDark: true)
                    .mask(
                        HStack(spacing: 0) {
                            Color.clear
                            Color.black
                        }
                    )
            }
        }
    }

    private func miniWindowArtwork(isDark: Bool) -> some View {
        let rail = isDark
            ? Color(red: 15.0 / 255.0, green: 15.0 / 255.0, blue: 17.0 / 255.0)
            : Color(red: 242.0 / 255.0, green: 242.0 / 255.0, blue: 246.0 / 255.0)
        let canvas = isDark
            ? Color(red: 26.0 / 255.0, green: 26.0 / 255.0, blue: 29.0 / 255.0)
            : Color.white
        let lineStrong = isDark ? Color.white.opacity(0.55) : Color.black.opacity(0.55)
        let lineSoft = isDark ? Color.white.opacity(0.22) : Color.black.opacity(0.18)

        return HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 4) {
                RoundedRectangle(cornerRadius: 1.5).fill(lineSoft).frame(width: 9, height: 2.5)
                RoundedRectangle(cornerRadius: 1.5).fill(lineSoft).frame(width: 11, height: 2.5)
                RoundedRectangle(cornerRadius: 1.5).fill(lineSoft).frame(width: 8, height: 2.5)
                Spacer(minLength: 0)
            }
            .padding(.top, 9)
            .padding(.leading, 5)
            .frame(width: 19)
            .frame(maxHeight: .infinity, alignment: .topLeading)
            .background(rail)

            VStack(alignment: .leading, spacing: 5) {
                RoundedRectangle(cornerRadius: 1.5).fill(lineStrong).frame(width: 22, height: 3)
                RoundedRectangle(cornerRadius: 1.5).fill(lineSoft).frame(width: 30, height: 2.5)
                RoundedRectangle(cornerRadius: 1.5).fill(lineSoft).frame(width: 18, height: 2.5)
                Spacer(minLength: 0)
                HStack {
                    Spacer()
                    Circle()
                        .fill(palette.accent)
                        .frame(width: 6, height: 6)
                }
            }
            .padding(6)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(canvas)
        }
    }
}

// MARK: - Visual Font Family Preview Grid

struct SettingsFontCardGrid: View {
    @Binding var selection: FontFamilyPreset
    let highlightColor: Color
    let palette: DantePalette

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(FontFamilyPreset.allCases) { preset in
                let isSelected = selection == preset
                Button {
                    withAnimation(.easeInOut(duration: 0.16)) {
                        selection = preset
                    }
                } label: {
                    VStack(spacing: 7) {
                        ZStack(alignment: .bottomTrailing) {
                            VStack(alignment: .leading, spacing: 5) {
                                Text("Ag")
                                    .font(Font(preset.font(size: 19, weight: .semibold)))
                                    .foregroundStyle(isSelected ? palette.accentText : palette.textPrimary)

                                VStack(alignment: .leading, spacing: 3) {
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(palette.textTertiary.opacity(0.45))
                                        .frame(width: 58, height: 3)
                                    RoundedRectangle(cornerRadius: 1.5)
                                        .fill(palette.textTertiary.opacity(0.25))
                                        .frame(width: 40, height: 3)
                                }
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(11)

                            Circle()
                                .fill(highlightColor == .white && !palette.isDark ? palette.accent : highlightColor)
                                .frame(width: 7, height: 7)
                                .padding(9)
                        }
                        .frame(height: 68)
                        .background(
                            isSelected ? palette.accentSubtle : palette.surface,
                            in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    isSelected ? palette.accent : palette.borderSubtle,
                                    lineWidth: isSelected ? 1.75 : 1
                                )
                        )

                        Text(preset.label)
                            .font(.system(size: 12, weight: isSelected ? .semibold : .medium))
                            .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(preset.label) font")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
        .padding(16)
    }
}

// MARK: - Color Swatch + Hex Row

struct SettingsColorSwatchRow: View {
    let title: String
    let subtitle: String
    @Binding var selection: FontColorPreset
    let palette: DantePalette

    var body: some View {
        SettingsRow(title: title, subtitle: subtitle, palette: palette) {
            HStack(spacing: 10) {
                HStack(spacing: 6) {
                    ForEach(FontColorPreset.allCases) { preset in
                        let isSelected = selection == preset
                        Button {
                            withAnimation(.easeInOut(duration: 0.15)) {
                                selection = preset
                            }
                        } label: {
                            ZStack {
                                Circle()
                                    .fill(preset.color)
                                    .frame(width: 20, height: 20)
                                    .overlay(
                                        Circle()
                                            .strokeBorder(
                                                preset == .white ? palette.borderStrong : Color.black.opacity(0.14),
                                                lineWidth: 1
                                            )
                                    )
                                if isSelected {
                                    Image(systemName: "checkmark")
                                        .font(.system(size: 9.5, weight: .bold))
                                        .foregroundStyle(checkmarkColor(for: preset))
                                }
                            }
                            .padding(2)
                            .overlay(
                                Circle()
                                    .strokeBorder(isSelected ? palette.accent : Color.clear, lineWidth: 1.5)
                            )
                        }
                        .buttonStyle(.plain)
                        .help(preset.label)
                        .accessibilityLabel("\(title): \(preset.label)")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }

                // Active color swatch + monospaced hex badge
                HStack(spacing: 6) {
                    RoundedRectangle(cornerRadius: 4, style: .continuous)
                        .fill(selection.color)
                        .frame(width: 14, height: 14)
                        .overlay(
                            RoundedRectangle(cornerRadius: 4, style: .continuous)
                                .strokeBorder(palette.borderStrong, lineWidth: 1)
                        )
                    Text(selection.hexString)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textPrimary)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
                .background(
                    palette.surface,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
            .fixedSize()
        }
    }

    private func checkmarkColor(for preset: FontColorPreset) -> Color {
        switch preset {
        case .white, .yellow, .green, .orange:
            return .black
        case .blue, .pink:
            return .white
        }
    }
}

// MARK: - Font Size Stepper & Slider Controls

struct SettingsFontSizeStepper: View {
    let title: String
    @Binding var value: CGFloat
    let range: ClosedRange<CGFloat>
    let step: CGFloat
    let palette: DantePalette

    private var roundedValue: Int {
        Int(value.rounded())
    }

    private var canDecrement: Bool {
        value - step >= range.lowerBound - 0.001
    }

    private var canIncrement: Bool {
        value + step <= range.upperBound + 0.001
    }

    var body: some View {
        HStack(spacing: 0) {
            Button {
                value = max(range.lowerBound, (value - step).rounded())
            } label: {
                Image(systemName: "minus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(canDecrement ? palette.textPrimary : palette.textTertiary.opacity(0.5))
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canDecrement)
            .help("Decrease \(title.lowercased())")
            .accessibilityLabel("Decrease \(title)")
            .accessibilityValue("\(roundedValue) points")

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(width: 1, height: 14)

            Text("\(roundedValue) pt")
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(palette.textPrimary)
                .frame(minWidth: 46)
                .padding(.horizontal, 6)
                .accessibilityLabel("\(title) \(roundedValue) points")

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(width: 1, height: 14)

            Button {
                value = min(range.upperBound, (value + step).rounded())
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(canIncrement ? palette.textPrimary : palette.textTertiary.opacity(0.5))
                    .frame(width: 28, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!canIncrement)
            .help("Increase \(title.lowercased())")
            .accessibilityLabel("Increase \(title)")
            .accessibilityValue("\(roundedValue) points")
        }
        .background(
            palette.surface,
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .fixedSize()
    }
}

struct SettingsFontSizeSliderRow: View {
    let title: String
    let subtitle: String?
    @Binding var value: CGFloat
    let range: ClosedRange<CGFloat>
    let step: CGFloat
    let presets: [FontSizePreset]
    let palette: DantePalette

    init(
        title: String,
        subtitle: String? = nil,
        value: Binding<CGFloat>,
        range: ClosedRange<CGFloat>,
        step: CGFloat = 1,
        presets: [FontSizePreset] = [],
        palette: DantePalette
    ) {
        self.title = title
        self.subtitle = subtitle
        self._value = value
        self.range = range
        self.step = step
        self.presets = presets
        self.palette = palette
    }

    private var sliderBinding: Binding<Double> {
        Binding(
            get: { Double(value) },
            set: { value = CGFloat($0.rounded()) }
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center, spacing: 12) {
                VStack(alignment: .leading, spacing: 2.5) {
                    Text(title)
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .fixedSize(horizontal: false, vertical: true)
                    if let subtitle, !subtitle.isEmpty {
                        Text(subtitle)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                SettingsFontSizeStepper(
                    title: title,
                    value: $value,
                    range: range,
                    step: step,
                    palette: palette
                )
            }

            if !presets.isEmpty {
                let exactPreset = FontSizePreset.exactMatch(for: value)
                HStack(spacing: 6) {
                    Text("Quick presets")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textTertiary)

                    Spacer(minLength: 8)

                    HStack(spacing: 2) {
                        ForEach(presets) { preset in
                            let isSelected = exactPreset == preset
                            Button {
                                withAnimation(.easeInOut(duration: 0.16)) {
                                    value = preset.pointSize
                                }
                            } label: {
                                Text("\(preset.label) · \(Int(preset.pointSize))pt")
                                    .font(.system(size: 11.5, weight: isSelected ? .semibold : .medium))
                                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                                    .lineLimit(1)
                                    .padding(.horizontal, 9)
                                    .padding(.vertical, 4.5)
                                    .background(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .fill(isSelected ? palette.activeTabBackground : Color.clear)
                                    )
                                    .overlay(
                                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                                            .strokeBorder(isSelected ? palette.borderSubtle : Color.clear, lineWidth: 1)
                                    )
                                    .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .help("Set \(title.lowercased()) to \(Int(preset.pointSize)) pt")
                            .accessibilityLabel("\(preset.label) \(Int(preset.pointSize)) points")
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                        }
                    }
                    .padding(3)
                    .background(
                        palette.surface,
                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
            }

            VStack(spacing: 4) {
                Slider(
                    value: sliderBinding,
                    in: Double(range.lowerBound)...Double(range.upperBound),
                    step: Double(step)
                )
                .tint(palette.accent)
                .accessibilityLabel(title)
                .accessibilityValue("\(Int(value.rounded())) points")

                HStack {
                    Text("\(Int(range.lowerBound)) pt")
                    Spacer()
                    Text("\(Int(range.upperBound)) pt")
                }
                .font(.system(size: 10.5))
                .foregroundStyle(palette.textTertiary)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 13)
    }
}

// MARK: - Live Settings Phonetic Hint Preview Support

nonisolated enum SettingsPhoneticPreviewSample {
    static let fallbackEntries: [PronunciationEntry] = [
        PronunciationEntry(
            term: "Dante",
            displayPhoneticHint: "DAHN-tay",
            localeIdentifier: "en-US",
            scope: .personal,
            updatedAt: .distantPast
        ),
        PronunciationEntry(
            term: "DaVinci Resolve",
            displayPhoneticHint: "duh-VIN-chee",
            localeIdentifier: "en-US",
            scope: .personal,
            updatedAt: .distantPast
        )
    ]

    static let fallbackDictionary = PronunciationDictionary(entries: fallbackEntries)

    /// Resolves live phonetic guides for macOS Settings preview surfaces in a single
    /// longest-term-first pass. Returns empty when `showPhoneticHints` is off; when on,
    /// combines personal entries from the creator's dictionary with built-in English sample
    /// fallbacks so overlapping multi-word spans resolve cleanly without colliding rubies.
    static func resolvedHints(
        for script: PromptScript,
        showPhoneticHints: Bool,
        userDictionary: PronunciationDictionary? = nil,
        localeIdentifier: String = "en-US"
    ) -> [Int: String] {
        guard showPhoneticHints else { return [:] }
        let sanitizedLocale = PronunciationEntryLimits.sanitizeLocale(localeIdentifier)
        let targetBaseLang = sanitizedLocale
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .first
            .map { String($0).lowercased() } ?? "en"

        var combinedEntries: [PronunciationEntry] = []
        var userPersonalKeys: Set<String> = []
        if let userDictionary, !userDictionary.entries.isEmpty {
            combinedEntries.reserveCapacity(userDictionary.entries.count + fallbackEntries.count)
            for entry in userDictionary.entries where !entry.isDeleted && entry.scope == .personal {
                guard entry.baseLanguageCode == targetBaseLang else { continue }
                combinedEntries.append(entry)
                userPersonalKeys.insert(entry.normalizedTermKey)
            }
        } else {
            combinedEntries.reserveCapacity(fallbackEntries.count)
        }

        for fallback in fallbackEntries where !userPersonalKeys.contains(fallback.normalizedTermKey) {
            if fallback.baseLanguageCode == targetBaseLang {
                combinedEntries.append(fallback)
            } else {
                combinedEntries.append(
                    PronunciationEntry(
                        id: fallback.id,
                        term: fallback.term,
                        displayPhoneticHint: fallback.displayPhoneticHint,
                        localeIdentifier: sanitizedLocale,
                        scope: .personal,
                        updatedAt: .distantPast
                    )
                )
            }
        }

        return PronunciationDictionary(entries: combinedEntries).phoneticHints(
            for: script,
            scriptID: nil,
            localeIdentifier: sanitizedLocale
        )
    }
}

// MARK: - Inline Live Teleprompter Preview Strip

struct SettingsInlinePrompterPreview: View {
    let fontFamily: FontFamilyPreset
    let fontSize: CGFloat
    let highlightColor: FontColorPreset
    let cueColor: FontColorPreset
    let cueBrightness: CueBrightness
    let palette: DantePalette
    var marginPercent: Double = ReadingErgonomicsBounds.defaultMargin
    var lineSpacingMultiplier: Double = ReadingErgonomicsBounds.defaultLineSpacing
    var eyeLineIndicatorStyle: EyeLineIndicatorStyle = .off
    var emphasisColorPreset: EmphasisColorPreset = .auto
    var showPhoneticHints: Bool = false
    var pronunciationDictionary: PronunciationDictionary? = nil

    static let previewText = "Clear delivery in Dante begins when we **slow down** [look at camera] and connect one on one."
    static let previewScript = PromptScript(previewText)
    private static let previewWords = previewScript.words.map(\.text)
    /// Anchors active-word tracking directly on "Dante" so the preview showcases read dimming,
    /// active-word ruby contrast (0.92), bold emphasis, stage cues, and upcoming text together.
    static let activeWordIndex = 3
    private static let highlightedCharCount: Int = {
        guard activeWordIndex < previewScript.words.count else { return 0 }
        return previewScript.words[activeWordIndex].characterRange.lowerBound
    }()

    @State private var availableWidth: CGFloat = 480
    @State private var cachedHints: [Int: String]

    init(
        fontFamily: FontFamilyPreset,
        fontSize: CGFloat,
        highlightColor: FontColorPreset,
        cueColor: FontColorPreset,
        cueBrightness: CueBrightness,
        palette: DantePalette,
        marginPercent: Double = ReadingErgonomicsBounds.defaultMargin,
        lineSpacingMultiplier: Double = ReadingErgonomicsBounds.defaultLineSpacing,
        eyeLineIndicatorStyle: EyeLineIndicatorStyle = .off,
        emphasisColorPreset: EmphasisColorPreset = .auto,
        showPhoneticHints: Bool = false,
        pronunciationDictionary: PronunciationDictionary? = nil
    ) {
        self.fontFamily = fontFamily
        self.fontSize = fontSize
        self.highlightColor = highlightColor
        self.cueColor = cueColor
        self.cueBrightness = cueBrightness
        self.palette = palette
        self.marginPercent = marginPercent
        self.lineSpacingMultiplier = lineSpacingMultiplier
        self.eyeLineIndicatorStyle = eyeLineIndicatorStyle
        self.emphasisColorPreset = emphasisColorPreset
        self.showPhoneticHints = showPhoneticHints
        self.pronunciationDictionary = pronunciationDictionary
        _cachedHints = State(
            initialValue: SettingsPhoneticPreviewSample.resolvedHints(
                for: Self.previewScript,
                showPhoneticHints: showPhoneticHints,
                userDictionary: pronunciationDictionary
            )
        )
    }

    private var previewPointSize: CGFloat {
        min(max(fontSize, 12), 36)
    }

    private var sizeDescriptor: String {
        let rounded = Int(fontSize.rounded())
        if let preset = FontSizePreset.exactMatch(for: fontSize) {
            return "\(preset.label) (\(rounded)pt)"
        }
        return "Custom (\(rounded)pt)"
    }

    private var emphasisColor: Color {
        emphasisColorPreset.resolvedColor(
            isDarkSurface: true,
            primaryColorRawValue: highlightColor.rawValue
        )
    }

    private func refreshCachedHints() {
        cachedHints = SettingsPhoneticPreviewSample.resolvedHints(
            for: Self.previewScript,
            showPhoneticHints: showPhoneticHints,
            userDictionary: pronunciationDictionary
        )
    }

    var body: some View {
        let nsFont = fontFamily.font(size: previewPointSize, weight: .semibold)
        let empFont = fontFamily.emphasizedFont(size: previewPointSize)
        let intrinsicH = nsFont.ascender - nsFont.descender + nsFont.leading
        let baseRowHeight = ceil(intrinsicH)
        let empRowHeight = ceil(empFont.ascender - empFont.descender + empFont.leading)
        let flowRowHeight = max(1, max(baseRowHeight, empRowHeight))
        let computedLineSpacing = ReadingErgonomicsLayout.macOSLineSpacing(
            fontPointSize: previewPointSize,
            intrinsicLineHeight: intrinsicH,
            multiplier: lineSpacingMultiplier
        )
        let hints = cachedHints
        let rubyHeadroom = PhoneticHintTypography.headroom(forBodyPointSize: previewPointSize)
        let inset = ReadingErgonomicsLayout.horizontalInset(
            containerWidth: availableWidth,
            baseInset: 16,
            marginPercent: marginPercent,
            minTextWidth: 160
        )
        let flowWidth = max(160, availableWidth - inset * 2)
        let flow = WordFlowLayout(
            words: Self.previewWords,
            highlightedCharCount: Self.highlightedCharCount,
            font: nsFont,
            highlightColor: highlightColor.color,
            cueColor: cueColor.color,
            cueUnreadOpacity: cueBrightness.unreadOpacity,
            cueReadOpacity: cueBrightness.readOpacity,
            highlightWords: true,
            containerWidth: flowWidth,
            promptScript: Self.previewScript,
            lineSpacingMultiplier: lineSpacingMultiplier,
            emphasizedFont: empFont,
            emphasisColor: emphasisColor,
            phoneticHints: hints,
            isDarkSurface: true,
            isTranslucentSurface: false
        )
        let layout = flow.cachedLayout()
        let activeLineIndex = layout.lines.firstIndex { line in
            line.contains { $0.id == Self.activeWordIndex }
        } ?? 0
        let rubyLinesThroughActive = layout.rubyPrefixCounts.count > activeLineIndex + 1
            ? layout.rubyPrefixCounts[activeLineIndex + 1]
            : 0
        let topPad: CGFloat = 7
        let anchorY = topPad
            + CGFloat(activeLineIndex) * (flowRowHeight + computedLineSpacing)
            + CGFloat(rubyLinesThroughActive) * rubyHeadroom
            + flowRowHeight * 0.5
        let minPreviewHeight = max(58, flowRowHeight * 2 + computedLineSpacing + topPad * 2)

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(palette.accent)
                    .frame(width: 6, height: 6)
                Text("LIVE PROMPTER PREVIEW")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.6))
                    .tracking(0.6)
                Spacer()
                Text("\(fontFamily.label) · \(sizeDescriptor)")
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(Color.white.opacity(0.5))
            }

            flow
                .padding(.top, topPad)
                .padding(.bottom, topPad)
                .padding(.horizontal, inset)
                .frame(maxWidth: .infinity, minHeight: minPreviewHeight, alignment: .topLeading)
                .allowsHitTesting(false)
                .background {
                    if eyeLineIndicatorStyle.showsBand {
                        EyeLineGuideOverlay(
                            style: eyeLineIndicatorStyle,
                            anchorY: anchorY,
                            lineHeight: flowRowHeight,
                            leadingInset: inset,
                            trailingInset: inset,
                            accentColor: emphasisColor,
                            isDarkSurface: true,
                            rendersBar: true,
                            rendersArrows: false
                        )
                    }
                }
                .overlay {
                    if eyeLineIndicatorStyle.showsArrows {
                        EyeLineGuideOverlay(
                            style: eyeLineIndicatorStyle,
                            anchorY: anchorY,
                            lineHeight: flowRowHeight,
                            leadingInset: inset,
                            trailingInset: inset,
                            accentColor: emphasisColor,
                            isDarkSurface: true,
                            rendersBar: false,
                            rendersArrows: true
                        )
                    }
                }
                .onGeometryChange(for: CGFloat.self) { proxy in
                    proxy.size.width
                } action: { newWidth in
                    if newWidth > 0 && abs(newWidth - availableWidth) > 0.5 {
                        availableWidth = newWidth
                    }
                }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            Color(red: 13.0 / 255.0, green: 13.0 / 255.0, blue: 15.0 / 255.0),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.1), lineWidth: 1)
        )
        .onChange(of: showPhoneticHints) { _, _ in
            refreshCachedHints()
        }
        .onChange(of: pronunciationDictionary) { _, _ in
            refreshCachedHints()
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Live prompter preview")
        .accessibilityValue(
            "\(fontFamily.label) \(sizeDescriptor), phonetic guides \(hints.isEmpty ? "hidden" : "shown")"
        )
    }
}

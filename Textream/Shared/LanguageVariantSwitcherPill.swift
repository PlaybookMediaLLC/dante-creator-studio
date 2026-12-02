//
//  LanguageVariantSwitcherPill.swift
//  Dante for Creators
//
//  Compact cross-platform language variant switcher pill (`EN` | `ES` | `FR` + `+` menu),
//  non-nested library project-card badge strip, and shared context-menu actions (`#43`).
//  Swift 5.9 / macOS 14+ & Swift 6 `nonisolated` compatible (`Foundation` + `SwiftUI` only).
//

import Foundation
import SwiftUI

/// Compact editor-header language switcher pill (`EN` | `ES` | `FR` + `+` menu).
/// - Uses 2 clean layout branches:
///   1. Inline segmented pills (`2...3` linked variants) + `+` menu when horizontal space permits.
///   2. Compact dropdown menu pill (`EN ▾` / `EN · N ▾`) for standalone scripts, `4+` variants,
///      constrained macOS widths (via `ViewThatFits`), or iOS Dynamic Type accessibility sizes.
/// - Visually distinguishes inherited global default vs explicit per-script locale override.
struct LanguageVariantSwitcherPill: View {
    let activeScript: DanteScript
    let variants: [DanteScript]
    let globalSpeechLocale: String
    let isDisabled: Bool
    let palette: DantePalette
    let onSelectVariant: (DanteScript) -> Void
    let onAddVariant: (String) -> Void
    let onSetLocale: (String?) -> Void
    let onUnlinkVariant: () -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    #if os(iOS)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif

    private var increasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    private var strokeWidth: CGFloat {
        increasedContrast ? 1.5 : 1
    }

    private var orderedVariants: [DanteScript] {
        variants.isEmpty ? [activeScript] : variants
    }

    private var badgeLabels: [UUID: String] {
        ScriptLanguageVariants.badgeLabels(for: orderedVariants, fallbackLocale: globalSpeechLocale)
    }

    private var isMultiVariant: Bool {
        orderedVariants.count > 1
    }

    private var hasExplicitOverride: Bool {
        activeScript.localeIdentifier != nil
    }

    private var activeBadge: String {
        badgeLabels[activeScript.id]
            ?? ScriptLanguageVariants.compactBadge(for: activeScript.localeIdentifier, fallbackLocale: globalSpeechLocale)
    }

    private var activeLocalizedName: String {
        ScriptLanguageVariants.localizedDisplayName(
            for: activeScript.localeIdentifier,
            fallbackLocale: globalSpeechLocale
        )
    }

    private var existingCanonicalKeys: Set<String> {
        Self.canonicalKeys(for: orderedVariants, globalSpeechLocale: globalSpeechLocale)
    }

    static func canonicalKeys(for variants: [DanteScript], globalSpeechLocale: String) -> Set<String> {
        var keys = Set<String>()
        for variant in variants {
            let effective = variant.localeIdentifier ?? globalSpeechLocale
            if let key = ScriptLanguageVariants.canonicalDeduplicationKey(for: effective) {
                keys.insert(key)
            }
        }
        return keys
    }

    @ViewBuilder
    static func addVariantSubmenu(
        existingKeys: Set<String>,
        canAddMoreVariants: Bool,
        onAddVariant: @escaping (String) -> Void
    ) -> some View {
        Menu {
            ForEach(ScriptLanguageVariants.curatedPresets) { preset in
                let key = ScriptLanguageVariants.canonicalDeduplicationKey(for: preset.localeIdentifier)
                let alreadyExists = key.map { existingKeys.contains($0) } ?? false
                Button {
                    onAddVariant(preset.localeIdentifier)
                } label: {
                    HStack {
                        Text("\(preset.shortCode) · \(preset.displayName)")
                        if alreadyExists {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(!canAddMoreVariants && !alreadyExists)
            }
        } label: {
            Label("Add Language Variant…", systemImage: "plus.circle")
        }
    }

    private var canAddMoreVariants: Bool {
        orderedVariants.count < ScriptLanguageVariants.maxVariantsPerGroup
    }

    var body: some View {
        Group {
            #if os(iOS)
            if isMultiVariant && orderedVariants.count <= 3 && !dynamicTypeSize.isAccessibilitySize {
                inlineSegmentedControl
            } else {
                dropdownMenuPill
            }
            #else
            if isMultiVariant && orderedVariants.count <= 3 {
                ViewThatFits(in: .horizontal) {
                    inlineSegmentedControl
                    dropdownMenuPill
                }
            } else {
                dropdownMenuPill
            }
            #endif
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.5 : 1)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Script language tracks")
    }

    private var inlineSegmentedControl: some View {
        let labels = badgeLabels
        return HStack(spacing: 3) {
            ForEach(orderedVariants) { variant in
                let isSelected = variant.id == activeScript.id
                let badge = labels[variant.id]
                    ?? ScriptLanguageVariants.compactBadge(for: variant.localeIdentifier, fallbackLocale: globalSpeechLocale)
                let fullName = ScriptLanguageVariants.localizedDisplayName(
                    for: variant.localeIdentifier,
                    fallbackLocale: globalSpeechLocale
                )
                Button {
                    if !isSelected {
                        onSelectVariant(variant)
                    }
                } label: {
                    pillSegmentLabel(badge: badge, isSelected: isSelected)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(
                    isSelected
                        ? "\(fullName), active language variant"
                        : "Switch to \(fullName) language variant"
                )
                .accessibilityValue(
                    variant.localeIdentifier != nil
                        ? "Script language override"
                        : "Using global default"
                )
                .accessibilityHint(
                    isSelected
                        ? "Current language track for this script"
                        : "Switches script text and Word Tracking to \(fullName) without changing your global default"
                )
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                #if os(macOS)
                .help("\(fullName)\(isSelected ? " (Active track)" : " — switch language track")")
                #endif
            }

            addOrManageMenuButton
        }
        #if os(iOS)
        .padding(.horizontal, 4)
        .background {
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .fill(palette.canvasBackground)
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(
                            increasedContrast ? palette.borderStrong : palette.borderSubtle,
                            lineWidth: strokeWidth
                        )
                )
                .frame(height: 32)
        }
        #else
        .padding(.horizontal, 4)
        .padding(.vertical, 2)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(
                    increasedContrast ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: strokeWidth
                )
        )
        #endif
        .fixedSize()
    }

    @ViewBuilder
    private func pillSegmentLabel(badge: String, isSelected: Bool) -> some View {
        #if os(iOS)
        Text(badge)
            .font(.caption2.monospaced().weight(isSelected ? .bold : .semibold))
            .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 5)
            .background(
                isSelected ? palette.accentSubtle : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        isSelected ? palette.accent.opacity(increasedContrast ? 0.9 : 0.55) : Color.clear,
                        lineWidth: strokeWidth
                    )
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        #else
        Text(badge)
            .font(.system(size: 10, weight: isSelected ? .bold : .semibold, design: .monospaced))
            .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(
                isSelected ? palette.accentSubtle : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        isSelected ? palette.accent.opacity(increasedContrast ? 0.9 : 0.55) : Color.clear,
                        lineWidth: strokeWidth
                    )
            )
        #endif
    }

    private var addOrManageMenuButton: some View {
        Menu {
            manageVariantsMenuContent
        } label: {
            #if os(iOS)
            Image(systemName: "plus")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            #else
            Image(systemName: "plus")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 20, height: 20)
                .contentShape(Rectangle())
            #endif
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help("Add or manage language variants")
        #endif
        .fixedSize()
        .accessibilityLabel("Add or manage language variants")
    }

    private var dropdownMenuPill: some View {
        let labels = badgeLabels
        return Menu {
            if isMultiVariant {
                Section("Language Tracks") {
                    ForEach(orderedVariants) { variant in
                        let isSelected = variant.id == activeScript.id
                        let badge = labels[variant.id]
                            ?? ScriptLanguageVariants.compactBadge(for: variant.localeIdentifier, fallbackLocale: globalSpeechLocale)
                        let fullName = ScriptLanguageVariants.localizedDisplayName(
                            for: variant.localeIdentifier,
                            fallbackLocale: globalSpeechLocale
                        )
                        Button {
                            if !isSelected {
                                onSelectVariant(variant)
                            }
                        } label: {
                            HStack {
                                Text("\(badge) · \(fullName)")
                                if isSelected {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                }
                Divider()
            }
            manageVariantsMenuContent
        } label: {
            dropdownLabelContent
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .help(
            isMultiVariant
                ? "Switch language track (\(activeLocalizedName)) or add a language variant"
                : (hasExplicitOverride
                    ? "Script language override: \(activeLocalizedName) (Global default unchanged)"
                    : "Using global speech language (\(activeLocalizedName)) — click to add a linked language variant")
        )
        #endif
        .fixedSize()
        .accessibilityLabel(
            isMultiVariant
                ? "\(activeLocalizedName), active language variant, \(orderedVariants.count) linked tracks"
                : "\(activeLocalizedName) script language"
        )
        .accessibilityValue(
            hasExplicitOverride
                ? "Script language override"
                : "Using global default"
        )
        .accessibilityHint("Opens menu to switch, add, or configure linked language variants")
    }

    @ViewBuilder
    private var dropdownLabelContent: some View {
        let isHighlighted = hasExplicitOverride || isMultiVariant
        #if os(iOS)
        HStack(spacing: 5) {
            Image(systemName: "globe")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(isHighlighted ? palette.accentText : palette.textSecondary)
            Text(isMultiVariant ? "\(activeBadge) · \(orderedVariants.count)" : activeBadge)
                .font(.caption2.monospaced().weight(isHighlighted ? .bold : .semibold))
                .foregroundStyle(isHighlighted ? palette.accentText : palette.textSecondary)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(palette.textSecondary)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5)
        .background(
            isHighlighted ? palette.accentSubtle : palette.canvasBackground,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isHighlighted
                        ? palette.accent.opacity(increasedContrast ? 0.9 : 0.55)
                        : (increasedContrast ? palette.borderStrong : palette.borderSubtle),
                    lineWidth: strokeWidth
                )
        )
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        #else
        HStack(spacing: 4) {
            Image(systemName: "globe")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isHighlighted ? palette.accentText : palette.textSecondary)
            Text(isMultiVariant ? "\(activeBadge) · \(orderedVariants.count)" : activeBadge)
                .font(.system(size: 10, weight: isHighlighted ? .bold : .semibold, design: .monospaced))
                .foregroundStyle(isHighlighted ? palette.accentText : palette.textSecondary)
            Image(systemName: "chevron.down")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(palette.textSecondary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(
            isHighlighted ? palette.accentSubtle : palette.surface,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(
                    isHighlighted
                        ? palette.accent.opacity(increasedContrast ? 0.9 : 0.55)
                        : (increasedContrast ? palette.borderStrong : palette.borderSubtle),
                    lineWidth: strokeWidth
                )
        )
        #endif
    }

    @ViewBuilder
    private var manageVariantsMenuContent: some View {
        Self.addVariantSubmenu(
            existingKeys: existingCanonicalKeys,
            canAddMoreVariants: canAddMoreVariants,
            onAddVariant: onAddVariant
        )

        Menu {
            if !isMultiVariant {
                let globalName = ScriptLanguageVariants.localizedDisplayName(for: globalSpeechLocale)
                Button {
                    onSetLocale(nil)
                } label: {
                    HStack {
                        Text("Use Global Default (\(globalName))")
                        if activeScript.localeIdentifier == nil {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                Divider()
            }
            ForEach(ScriptLanguageVariants.curatedPresets) { preset in
                let presetKey = ScriptLanguageVariants.canonicalDeduplicationKey(for: preset.localeIdentifier)
                let activeKey = ScriptLanguageVariants.canonicalDeduplicationKey(for: activeScript.localeIdentifier)
                let isCurrent = activeScript.localeIdentifier != nil && presetKey == activeKey
                let occupiedBySibling = orderedVariants.contains { sibling in
                    sibling.id != activeScript.id
                        && ScriptLanguageVariants.canonicalDeduplicationKey(for: sibling.localeIdentifier) == presetKey
                }
                Button {
                    onSetLocale(preset.localeIdentifier)
                } label: {
                    HStack {
                        Text("\(preset.shortCode) · \(preset.displayName)")
                        if isCurrent {
                            Image(systemName: "checkmark")
                        }
                    }
                }
                .disabled(occupiedBySibling)
            }
        } label: {
            Label("Set Script Language…", systemImage: "globe")
        }

        if isMultiVariant {
            Divider()
            Button {
                onUnlinkVariant()
            } label: {
                Label("Unlink \(activeBadge) Variant", systemImage: "link.badge.minus")
            }
        }
    }
}

/// Non-nested clickable/tappable language track badge strip placed as a sibling inside
/// grouped library project cards (capped at 4 inline badges + `+N` overflow chip).
struct ScriptVariantBadgesStrip: View {
    let group: ScriptLibraryVariantGroup
    let selectedScriptID: UUID
    let globalSpeechLocale: String
    let palette: DantePalette
    let onSelectVariant: (DanteScript) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    private var increasedContrast: Bool {
        colorSchemeContrast == .increased
    }

    var body: some View {
        let visibleVariants = Array(group.variants.prefix(ScriptLanguageVariants.maxInlineLibraryBadges))
        let overflowCount = max(0, group.variants.count - visibleVariants.count)

        HStack(spacing: 4) {
            ForEach(visibleVariants) { variant in
                let isSelected = variant.id == selectedScriptID
                let badge = group.badge(for: variant.id, fallbackLocale: globalSpeechLocale)
                let fullName = ScriptLanguageVariants.localizedDisplayName(
                    for: variant.localeIdentifier,
                    fallbackLocale: globalSpeechLocale
                )
                Button {
                    onSelectVariant(variant)
                } label: {
                    #if os(iOS)
                    Text(badge)
                        .font(.caption2.monospaced().weight(isSelected ? .bold : .semibold))
                        .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(
                            isSelected ? palette.accentSubtle : palette.canvasBackground,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isSelected
                                        ? palette.accent.opacity(increasedContrast ? 0.9 : 0.6)
                                        : (increasedContrast ? palette.borderStrong : palette.borderSubtle),
                                    lineWidth: increasedContrast ? 1.5 : 1
                                )
                        )
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                    #else
                    Text(badge)
                        .font(.system(size: 9.5, weight: isSelected ? .bold : .semibold, design: .monospaced))
                        .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                        .padding(.horizontal, 5.5)
                        .padding(.vertical, 2)
                        .background(
                            isSelected ? palette.accentSubtle : palette.surface,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(
                                    isSelected
                                        ? palette.accent.opacity(increasedContrast ? 0.9 : 0.6)
                                        : (increasedContrast ? palette.borderStrong : palette.borderSubtle),
                                    lineWidth: increasedContrast ? 1.5 : 1
                                )
                        )
                    #endif
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open \(fullName) variant of \(group.representative.displayTitle)")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                #if os(macOS)
                .help("Open \(fullName) track")
                #endif
            }

            if overflowCount > 0 {
                #if os(iOS)
                Text("+\(overflowCount)")
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(palette.canvasBackground, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                increasedContrast ? palette.borderStrong : palette.borderSubtle,
                                lineWidth: increasedContrast ? 1.5 : 1
                            )
                    )
                    .accessibilityLabel("\(overflowCount) more language variants")
                #else
                Text("+\(overflowCount)")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(palette.surface, in: Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(
                                increasedContrast ? palette.borderStrong : palette.borderSubtle,
                                lineWidth: increasedContrast ? 1.5 : 1
                            )
                    )
                    .accessibilityLabel("\(overflowCount) more language variants")
                #endif
            }
        }
        .fixedSize()
    }
}

/// Shared context-menu items for creating, switching, or unlinking language variants on macOS and iOS.
struct ScriptLanguageVariantContextMenuContent: View {
    let script: DanteScript
    let variants: [DanteScript]
    let globalSpeechLocale: String
    let onSelectVariant: (DanteScript) -> Void
    let onAddVariant: (String) -> Void
    let onUnlinkVariant: () -> Void

    private var orderedVariants: [DanteScript] {
        variants.isEmpty ? [script] : variants
    }

    private var badgeLabels: [UUID: String] {
        ScriptLanguageVariants.badgeLabels(for: orderedVariants, fallbackLocale: globalSpeechLocale)
    }

    private var activeBadge: String {
        badgeLabels[script.id]
            ?? ScriptLanguageVariants.compactBadge(for: script.localeIdentifier, fallbackLocale: globalSpeechLocale)
    }

    var body: some View {
        let labels = badgeLabels
        let existingKeys = LanguageVariantSwitcherPill.canonicalKeys(
            for: orderedVariants,
            globalSpeechLocale: globalSpeechLocale
        )
        let canAddMoreVariants = orderedVariants.count < ScriptLanguageVariants.maxVariantsPerGroup

        if orderedVariants.count > 1 {
            Menu {
                ForEach(orderedVariants) { variant in
                    let badge = labels[variant.id]
                        ?? ScriptLanguageVariants.compactBadge(for: variant.localeIdentifier, fallbackLocale: globalSpeechLocale)
                    let fullName = ScriptLanguageVariants.localizedDisplayName(
                        for: variant.localeIdentifier,
                        fallbackLocale: globalSpeechLocale
                    )
                    Button {
                        onSelectVariant(variant)
                    } label: {
                        HStack {
                            Text("\(badge) · \(fullName)")
                            if variant.id == script.id {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                }
            } label: {
                Label("Switch Language Track", systemImage: "globe")
            }
        }

        LanguageVariantSwitcherPill.addVariantSubmenu(
            existingKeys: existingKeys,
            canAddMoreVariants: canAddMoreVariants,
            onAddVariant: onAddVariant
        )

        if orderedVariants.count > 1 {
            Button {
                onUnlinkVariant()
            } label: {
                Label("Unlink \(activeBadge) Variant", systemImage: "link.badge.minus")
            }
        }
    }
}

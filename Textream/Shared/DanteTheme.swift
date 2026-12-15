//
//  DanteTheme.swift
//  Dante for Creators
//
//  Shared adaptive Dark & Light studio design system inspired by sleek
//  minimalist command workspaces: achromatic layered surfaces, crisp 1px
//  hairline borders, restrained typography, and cobalt-blue primary accents.
//

import Foundation
import SwiftUI

#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - App Appearance

enum AppAppearance: String, CaseIterable, Identifiable, Sendable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var label: String {
        switch self {
        case .system: return "System"
        case .light:  return "Light"
        case .dark:   return "Dark"
        }
    }

    var systemImage: String {
        switch self {
        case .system: return "circle.lefthalf.filled"
        case .light:  return "sun.max"
        case .dark:   return "moon"
        }
    }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light:  return .light
        case .dark:   return .dark
        }
    }

    /// Cycles System -> Dark -> Light -> System for one-click theme switching.
    func next() -> AppAppearance {
        switch self {
        case .system: return .dark
        case .dark:   return .light
        case .light:  return .system
        }
    }

    #if os(macOS)
    var nsAppearance: NSAppearance? {
        switch self {
        case .system: return nil
        case .light:  return NSAppearance(named: .aqua)
        case .dark:   return NSAppearance(named: .darkAqua)
        }
    }

    @MainActor
    func applyToApplication() {
        guard let app = NSApp else { return }
        app.appearance = nsAppearance
    }
    #endif
}

// MARK: - Studio Palette

struct DantePalette: Sendable {
    let colorScheme: ColorScheme

    var isDark: Bool { colorScheme == .dark }

    /// Left navigation rail & outer window chrome (`#09090A` dark / `#F4F4F6` light).
    var sidebarBackground: Color {
        isDark
            ? Color(red: 9.0 / 255.0, green: 9.0 / 255.0, blue: 10.0 / 255.0)
            : Color(red: 244.0 / 255.0, green: 244.0 / 255.0, blue: 246.0 / 255.0)
    }

    /// Primary workspace canvas (`#121213` dark / `#FFFFFF` light).
    var canvasBackground: Color {
        isDark
            ? Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 19.0 / 255.0)
            : Color.white
    }

    /// Card, template tile, and control surface (`#1A1A1B` dark / `#F7F7F9` light).
    var surface: Color {
        isDark
            ? Color(red: 26.0 / 255.0, green: 26.0 / 255.0, blue: 27.0 / 255.0)
            : Color(red: 247.0 / 255.0, green: 247.0 / 255.0, blue: 249.0 / 255.0)
    }

    /// Hover / active pill fill (`#212123` dark / `#EFEFF2` light).
    var surfaceHover: Color {
        isDark
            ? Color(red: 33.0 / 255.0, green: 33.0 / 255.0, blue: 35.0 / 255.0)
            : Color(red: 239.0 / 255.0, green: 239.0 / 255.0, blue: 242.0 / 255.0)
    }

    /// Floating Quick Composer / elevated modal card (`#222223` dark / `#FFFFFF` light).
    var elevatedSurface: Color {
        isDark
            ? Color(red: 34.0 / 255.0, green: 34.0 / 255.0, blue: 35.0 / 255.0)
            : Color.white
    }

    /// Hover / active control fill on top of `elevatedSurface` (`#2E2E32` dark / `#EFEFF2` light).
    var elevatedSurfaceHover: Color {
        isDark
            ? Color(red: 46.0 / 255.0, green: 46.0 / 255.0, blue: 50.0 / 255.0)
            : Color(red: 239.0 / 255.0, green: 239.0 / 255.0, blue: 242.0 / 255.0)
    }

    /// Full-width grouped list section band (`#181819` dark / `#F5F5F7` light).
    var sectionHeaderBackground: Color {
        isDark
            ? Color(red: 24.0 / 255.0, green: 24.0 / 255.0, blue: 25.0 / 255.0)
            : Color(red: 245.0 / 255.0, green: 245.0 / 255.0, blue: 247.0 / 255.0)
    }

    /// Active tab / segmented control pill (`#242426` dark / `#FFFFFF` light).
    var activeTabBackground: Color {
        isDark
            ? Color(red: 36.0 / 255.0, green: 36.0 / 255.0, blue: 38.0 / 255.0)
            : Color.white
    }

    /// Crisp 1px hairline border (`rgba(255,255,255,0.08)` dark / `rgba(0,0,0,0.08)` light).
    var borderSubtle: Color {
        isDark ? Color.white.opacity(0.08) : Color.black.opacity(0.08)
    }

    /// Emphasized hairline border for floating modals and active chips.
    var borderStrong: Color {
        isDark ? Color.white.opacity(0.14) : Color.black.opacity(0.14)
    }

    /// Settings detail pane canvas (`#121213` dark / `#FAFAFB` light so pure-white cards pop softly).
    var settingsCanvasBackground: Color {
        isDark
            ? Color(red: 18.0 / 255.0, green: 18.0 / 255.0, blue: 19.0 / 255.0)
            : Color(red: 250.0 / 255.0, green: 250.0 / 255.0, blue: 251.0 / 255.0)
    }

    /// Grouped settings card surface (`#1A1A1B` dark / `#FFFFFF` light).
    var settingsCardBackground: Color {
        isDark
            ? Color(red: 26.0 / 255.0, green: 26.0 / 255.0, blue: 27.0 / 255.0)
            : Color.white
    }

    /// Hairline divider between rows inside a grouped settings card.
    var settingsDivider: Color {
        isDark ? Color.white.opacity(0.07) : Color.black.opacity(0.06)
    }

    /// Selected sidebar navigation pill inside Settings (`rgba(255,255,255,0.09)` dark / `rgba(0,0,0,0.065)` light).
    var settingsSelectedSidebarBackground: Color {
        isDark ? Color.white.opacity(0.09) : Color.black.opacity(0.065)
    }

    /// Primary ink (`#F4F4F5` dark / `#111113` light).
    var textPrimary: Color {
        isDark
            ? Color(red: 244.0 / 255.0, green: 244.0 / 255.0, blue: 245.0 / 255.0)
            : Color(red: 17.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0)
    }

    /// Secondary ink (`#9A9AA0` dark / `#5C5C64` light).
    var textSecondary: Color {
        isDark
            ? Color(red: 154.0 / 255.0, green: 154.0 / 255.0, blue: 160.0 / 255.0)
            : Color(red: 92.0 / 255.0, green: 92.0 / 255.0, blue: 100.0 / 255.0)
    }

    /// Muted metadata / timestamps / shortcut hints (`#9696A0` dark / `#666670` light — WCAG AA >= 4.80:1 on keycapBackground & elevatedSurface).
    var textTertiary: Color {
        isDark
            ? Color(red: 150.0 / 255.0, green: 150.0 / 255.0, blue: 160.0 / 255.0)
            : Color(red: 102.0 / 255.0, green: 102.0 / 255.0, blue: 112.0 / 255.0)
    }

    /// Signature cobalt blue primary action & indicator accent (`#456AF6` dark / `#3B5FEF` light).
    var accent: Color {
        isDark
            ? Color(red: 69.0 / 255.0, green: 106.0 / 255.0, blue: 246.0 / 255.0)
            : Color(red: 59.0 / 255.0, green: 95.0 / 255.0, blue: 239.0 / 255.0)
    }

    /// High-contrast accent ink for tinted text, icons, and badges on `surface`/`canvasBackground` (WCAG AA: 6.44–7.37:1 dark, 5.7:1+ light).
    var accentText: Color {
        isDark
            ? Color(red: 123.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0)
            : Color(red: 45.0 / 255.0, green: 79.0 / 255.0, blue: 214.0 / 255.0)
    }

    var accentSubtle: Color {
        accent.opacity(isDark ? 0.16 : 0.11)
    }

    var keycapBackground: Color {
        isDark
            ? Color(red: 43.0 / 255.0, green: 43.0 / 255.0, blue: 46.0 / 255.0)
            : Color(red: 235.0 / 255.0, green: 235.0 / 255.0, blue: 240.0 / 255.0)
    }

    var scrim: Color {
        isDark ? Color.black.opacity(0.56) : Color.black.opacity(0.24)
    }

    var statusSuccess: Color {
        isDark
            ? Color(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0)
            : Color(red: 11.0 / 255.0, green: 107.0 / 255.0, blue: 68.0 / 255.0)
    }

    var statusWarning: Color {
        isDark
            ? Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
            : Color(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0)
    }

    /// High-contrast warning ink for tinted badges and text (WCAG AA: 5.65:1–6.63:1 in Light mode).
    var statusWarningText: Color {
        isDark
            ? Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
            : Color(red: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0)
    }

    var statusDanger: Color {
        isDark
            ? Color(red: 248.0 / 255.0, green: 113.0 / 255.0, blue: 113.0 / 255.0)
            : Color(red: 185.0 / 255.0, green: 28.0 / 255.0, blue: 28.0 / 255.0)
    }

    /// Okabe-Ito-inspired color-blind-safe speaker palette meeting WCAG AA contrast (>= 4.5:1)
    /// across Light, Dark, and Increased Contrast modes (`#102`), always paired with role text + icon.
    struct SpeakerRoleColorToken: Equatable, Sendable {
        let foreground: Color
        let background: Color
        let border: Color
        let symbolName: String
    }

    func speakerPalette(increasedContrast: Bool = false) -> [SpeakerRoleColorToken] {
        // Keep background tint light (or darkened in dark mode) so increasedContrast ALWAYS increases fg:bg contrast (>= 5.5:1)
        let bgAlpha = increasedContrast ? (isDark ? 0.14 : 0.06) : (isDark ? 0.16 : 0.08)
        let borderAlpha = increasedContrast ? 0.90 : 0.45

        let colors: [(Color, String)] = isDark
            ? [
                (Color(red: 147.0 / 255.0, green: 197.0 / 255.0, blue: 253.0 / 255.0), "person.fill"),
                (Color(red: 253.0 / 255.0, green: 224.0 / 255.0, blue: 71.0 / 255.0), "person.wave.2.fill"),
                (Color(red: 110.0 / 255.0, green: 231.0 / 255.0, blue: 183.0 / 255.0), "person.2.fill"),
                (Color(red: 216.0 / 255.0, green: 180.0 / 255.0, blue: 254.0 / 255.0), "questionmark.bubble.fill"),
                (Color(red: 253.0 / 255.0, green: 164.0 / 255.0, blue: 175.0 / 255.0), "waveform"),
            ]
            : [
                (Color(red: 23.0 / 255.0, green: 58.0 / 255.0, blue: 168.0 / 255.0), "person.fill"),
                (Color(red: 138.0 / 255.0, green: 60.0 / 255.0, blue: 4.0 / 255.0), "person.wave.2.fill"),
                (Color(red: 6.0 / 255.0, green: 95.0 / 255.0, blue: 70.0 / 255.0), "person.2.fill"),
                (Color(red: 91.0 / 255.0, green: 33.0 / 255.0, blue: 182.0 / 255.0), "questionmark.bubble.fill"),
                (Color(red: 153.0 / 255.0, green: 27.0 / 255.0, blue: 27.0 / 255.0), "waveform"),
            ]

        return colors.map { fg, symbol in
            SpeakerRoleColorToken(
                foreground: fg,
                background: fg.opacity(bgAlpha),
                border: fg.opacity(borderAlpha),
                symbolName: symbol
            )
        }
    }

    func speakerToken(forIndex index: Int, increasedContrast: Bool = false) -> SpeakerRoleColorToken {
        let palette = speakerPalette(increasedContrast: increasedContrast)
        return palette[abs(index) % palette.count]
    }

    /// Solid recording button fill (`#DC2626`) achieving 4.83:1 WCAG AA contrast against white text/icons.
    var recordActionFill: Color {
        Color(red: 220.0 / 255.0, green: 38.0 / 255.0, blue: 38.0 / 255.0)
    }

    /// Removed filler diff foreground (`#FCD34D` dark / `#92400E` light — WCAG AA >= 5.7:1 on `diffFillerBackground`).
    var diffFillerText: Color {
        isDark
            ? Color(red: 252.0 / 255.0, green: 211.0 / 255.0, blue: 77.0 / 255.0)
            : Color(red: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0)
    }

    /// Removed filler diff highlight background.
    var diffFillerBackground: Color {
        isDark
            ? Color(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0).opacity(0.18)
            : Color(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0).opacity(0.14)
    }

    /// Collapsed false-start diff foreground (`#FDA4AF` dark / `#9F1239` light — WCAG AA >= 6.1:1 on `diffFalseStartBackground`).
    var diffFalseStartText: Color {
        isDark
            ? Color(red: 253.0 / 255.0, green: 164.0 / 255.0, blue: 175.0 / 255.0)
            : Color(red: 159.0 / 255.0, green: 18.0 / 255.0, blue: 57.0 / 255.0)
    }

    /// Collapsed false-start diff highlight background.
    var diffFalseStartBackground: Color {
        isDark
            ? Color(red: 244.0 / 255.0, green: 63.0 / 255.0, blue: 94.0 / 255.0).opacity(0.20)
            : Color(red: 225.0 / 255.0, green: 29.0 / 255.0, blue: 72.0 / 255.0).opacity(0.13)
    }

    /// Appearance-resolved WCAG AA (>= 5.7:1) stage-cue tokens for `[Pause]`, `[Look at camera]`, etc.
    struct StageCueColorTokens: Equatable, Sendable {
        let foreground: DanteRGBAColor
        let background: DanteRGBAColor
        let border: DanteRGBAColor
    }

    static func stageCueTokens(isDark: Bool, increasedContrast: Bool = false) -> StageCueColorTokens {
        if isDark {
            let fg = increasedContrast
                ? DanteRGBAColor(red: 204.0 / 255.0, green: 219.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                : DanteRGBAColor(red: 153.0 / 255.0, green: 179.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
            let bg = DanteRGBAColor(
                red: 123.0 / 255.0,
                green: 152.0 / 255.0,
                blue: 255.0 / 255.0,
                alpha: increasedContrast ? 0.18 : 0.16
            )
            let border = DanteRGBAColor(
                red: 153.0 / 255.0,
                green: 179.0 / 255.0,
                blue: 255.0 / 255.0,
                alpha: increasedContrast ? 0.55 : 0.26
            )
            return StageCueColorTokens(foreground: fg, background: bg, border: border)
        } else {
            let fg = increasedContrast
                ? DanteRGBAColor(red: 24.0 / 255.0, green: 50.0 / 255.0, blue: 166.0 / 255.0, alpha: 1.0)
                : DanteRGBAColor(red: 45.0 / 255.0, green: 79.0 / 255.0, blue: 214.0 / 255.0, alpha: 1.0)
            let bg = DanteRGBAColor(
                red: 59.0 / 255.0,
                green: 95.0 / 255.0,
                blue: 239.0 / 255.0,
                alpha: increasedContrast ? 0.12 : 0.09
            )
            let border = DanteRGBAColor(
                red: 24.0 / 255.0,
                green: 50.0 / 255.0,
                blue: 166.0 / 255.0,
                alpha: increasedContrast ? 0.45 : 0.20
            )
            return StageCueColorTokens(foreground: fg, background: bg, border: border)
        }
    }

    func stageCueTokens(increasedContrast: Bool = false) -> StageCueColorTokens {
        Self.stageCueTokens(isDark: isDark, increasedContrast: increasedContrast)
    }

    var stageCueForeground: Color {
        stageCueTokens(increasedContrast: false).foreground.swiftUIColor
    }

    var stageCueBackground: Color {
        stageCueTokens(increasedContrast: false).background.swiftUIColor
    }
}

// MARK: - Folder Color Resolver (Dark & Light Adaptive)

extension FolderColorToken {
    func color(isDark: Bool) -> Color {
        switch self {
        case .blue:
            return isDark
                ? Color(red: 96.0 / 255.0, green: 165.0 / 255.0, blue: 250.0 / 255.0)
                : Color(red: 37.0 / 255.0, green: 99.0 / 255.0, blue: 235.0 / 255.0)
        case .purple:
            return isDark
                ? Color(red: 192.0 / 255.0, green: 132.0 / 255.0, blue: 252.0 / 255.0)
                : Color(red: 126.0 / 255.0, green: 34.0 / 255.0, blue: 206.0 / 255.0)
        case .emerald:
            return isDark
                ? Color(red: 52.0 / 255.0, green: 211.0 / 255.0, blue: 153.0 / 255.0)
                : Color(red: 5.0 / 255.0, green: 150.0 / 255.0, blue: 105.0 / 255.0)
        case .amber:
            return isDark
                ? Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)
                : Color(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0)
        case .rose:
            return isDark
                ? Color(red: 251.0 / 255.0, green: 113.0 / 255.0, blue: 133.0 / 255.0)
                : Color(red: 190.0 / 255.0, green: 18.0 / 255.0, blue: 60.0 / 255.0)
        case .slate:
            return isDark
                ? Color(red: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0)
                : Color(red: 71.0 / 255.0, green: 85.0 / 255.0, blue: 105.0 / 255.0)
        }
    }

    func color(in palette: DantePalette) -> Color {
        color(isDark: palette.isDark)
    }

    func resolvedColor(colorScheme: ColorScheme) -> Color {
        color(isDark: colorScheme == .dark)
    }
}

// MARK: - Setup Checklist Progress Model

struct CreatorSetupStep: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let isCompleted: Bool
}

struct CreatorSetupChecklistState: Equatable, Sendable {
    let steps: [CreatorSetupStep]

    var completedCount: Int {
        steps.filter(\.isCompleted).count
    }

    var totalCount: Int {
        steps.count
    }

    var progress: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    var progressLabel: String {
        "\(completedCount) of \(totalCount)"
    }

    var isAllComplete: Bool {
        totalCount > 0 && completedCount == totalCount
    }

    static let calibratePaceStepID = "calibratePace"

    static func evaluate(
        hasChosenPreset: Bool,
        hasConfiguredGuidance: Bool,
        hasCustomScript: Bool,
        hasRunSession: Bool,
        hasCalibratedPace: Bool? = nil
    ) -> CreatorSetupChecklistState {
        var steps = [
            CreatorSetupStep(id: "preset", title: "Pick a format preset", isCompleted: hasChosenPreset),
            CreatorSetupStep(id: "guidance", title: "Set up Smart Follow", isCompleted: hasConfiguredGuidance),
            CreatorSetupStep(id: "script", title: "Create or import a script", isCompleted: hasCustomScript),
            CreatorSetupStep(id: "session", title: "Run your first take", isCompleted: hasRunSession)
        ]
        if let hasCalibratedPace {
            steps.append(
                CreatorSetupStep(
                    id: calibratePaceStepID,
                    title: "Calibrate speaking pace",
                    isCompleted: hasCalibratedPace
                )
            )
        }
        return CreatorSetupChecklistState(steps: steps)
    }
}

/// Lean 3-step journey progress card (`#146` D15–D18 / `API-4`) kept separate from
/// `CreatorSetupChecklistState` so existing 4- and 5-step checklist contracts remain intact.
struct CreatorJourneyProgressState: Equatable, Sendable {
    let steps: [CreatorSetupStep]

    var completedCount: Int {
        steps.filter(\.isCompleted).count
    }

    var totalCount: Int {
        steps.count
    }

    var progress: Double {
        guard totalCount > 0 else { return 0 }
        return Double(completedCount) / Double(totalCount)
    }

    var progressLabel: String {
        "\(completedCount) of \(totalCount)"
    }

    var isAllComplete: Bool {
        totalCount > 0 && completedCount == totalCount
    }

    static let voiceOrClassicStepID = "journey.guidance"
    static let scriptReadyStepID = "journey.script"
    static let firstTakeStepID = "journey.firstTake"

    static func evaluate(
        hasConfiguredGuidance: Bool,
        hasNonSeedPlayableScript: Bool,
        hasCompletedFirstTake: Bool
    ) -> CreatorJourneyProgressState {
        CreatorJourneyProgressState(steps: [
            CreatorSetupStep(
                id: voiceOrClassicStepID,
                title: "Set up Voice Follow or Classic Auto-Scroll",
                isCompleted: hasConfiguredGuidance
            ),
            CreatorSetupStep(
                id: scriptReadyStepID,
                title: "Write or import your first script",
                isCompleted: hasNonSeedPlayableScript
            ),
            CreatorSetupStep(
                id: firstTakeStepID,
                title: "Complete your first teleprompter read",
                isCompleted: hasCompletedFirstTake
            )
        ])
    }
}

// MARK: - Reusable Studio Chrome Components

/// Minimal monochrome keycap badge (e.g., `⌘K`, `↩`, `Esc`).
struct DanteKeycapBadge: View {
    let label: String
    let palette: DantePalette

    var body: some View {
        Text(label)
            .font(.system(size: 11, weight: .medium, design: .monospaced))
            .foregroundStyle(palette.textSecondary)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(palette.keycapBackground, in: RoundedRectangle(cornerRadius: 4, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
    }
}

/// Full-width collapsible section header band matching sleek studio tables (`Pinned  2`, `Templates  4`).
struct DanteSectionHeaderBand: View {
    let title: String
    let count: Int
    var isExpanded: Bool = true
    var onToggle: (() -> Void)? = nil
    let palette: DantePalette

    var body: some View {
        let content = HStack(spacing: 6) {
            if onToggle != nil {
                Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .frame(width: 10)
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            Text("\(count)")
                .font(.caption2.monospacedDigit().weight(.medium))
                .foregroundStyle(palette.textTertiary)
            Spacer()
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.sectionHeaderBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .contentShape(Rectangle())

        if let onToggle {
            Button(action: onToggle) {
                content
            }
            .buttonStyle(.plain)
            .accessibilityValue(isExpanded ? "Expanded" : "Collapsed")
            .padding(.horizontal, 8)
        } else {
            content
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, 8)
        }
    }
}

/// Filter pill matching `Preset | is | YouTube Studio | ×`.
struct DanteFilterPill: View {
    let icon: String
    let field: String
    let relation: String
    let value: String
    let palette: DantePalette
    let onClear: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 4) {
                Image(systemName: icon)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(palette.textTertiary)
                Text(field)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 4)

            Rectangle().fill(palette.borderSubtle).frame(width: 1, height: 14)

            Text(relation)
                .font(.system(size: 11))
                .foregroundStyle(palette.textTertiary)
                .padding(.horizontal, 6)
                .padding(.vertical, 4)

            Rectangle().fill(palette.borderSubtle).frame(width: 1, height: 14)

            Text(value)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)

            Rectangle().fill(palette.borderSubtle).frame(width: 1, height: 14)

            Button(action: onClear) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 5)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Clear \(field.lowercased()) filter")
        }
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }
}

// MARK: - Locked Sponsor Read Block Visual Tokens (#30)

nonisolated struct DanteRGBAColor: Equatable, Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let alpha: Double

    nonisolated init(red: Double, green: Double, blue: Double, alpha: Double = 1.0) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    var swiftUIColor: Color {
        Color(red: red, green: green, blue: blue).opacity(alpha)
    }

    #if os(macOS)
    var nsColor: NSColor {
        NSColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
    }
    #endif

    #if canImport(UIKit)
    var uiColor: UIColor {
        UIColor(red: red, green: green, blue: blue, alpha: alpha)
    }
    #endif
}

/// Centralized WCAG AA/AAA surface-adaptive visual tokens for `[LOCKED: ...]`
/// verbatim-read blocks across macOS snapped notch, floating (Dark/Light/Glass),
/// external display, iOS prompter (over live camera preview), and both script editors.
nonisolated enum DanteLockedBlockStyle {
    static let fullBadgeLabel = "LOCKED · READ VERBATIM"
    static let compactBadgeLabel = "LOCKED · VERBATIM"
    static let badgeSymbolName = "lock.fill"

    nonisolated struct OverlayTokens: Equatable, Sendable {
        let cardBackground: DanteRGBAColor
        let railColor: DanteRGBAColor
        let badgeForeground: DanteRGBAColor
        let badgeBackground: DanteRGBAColor
        let badgeBorder: DanteRGBAColor
        let rowBorder: DanteRGBAColor
        let railWidth: CGFloat
        let headerHeight: CGFloat
        let badgeFontSize: CGFloat
        let badgeLabel: String
    }

    nonisolated struct EditorTokens: Equatable, Sendable {
        let delimiterColor: DanteRGBAColor
        let delimiterBackground: DanteRGBAColor
        let contentBackground: DanteRGBAColor
    }

    /// Adapts label text cleanly in narrow snapped-notch or Smart Text Fit columns (< 240pt).
    nonisolated static func badgeLabel(forColumnWidth width: CGFloat) -> String {
        width < 240 ? compactBadgeLabel : fullBadgeLabel
    }

    /// Scaled badge font size (10pt in compact notch up to 24pt on 96pt external displays).
    nonisolated static func badgeFontSize(forPromptFontSize fontSize: CGFloat) -> CGFloat {
        min(24, max(10, fontSize * 0.36))
    }

    /// Scaled amber leading rail thickness (3pt compact up to 7pt on large external displays).
    nonisolated static func railWidth(forPromptFontSize fontSize: CGFloat) -> CGFloat {
        min(7, max(3, fontSize * 0.14))
    }

    /// Vertical headroom reserved above the first line of a locked block for the scrim badge pill.
    nonisolated static func headerHeight(forPromptFontSize fontSize: CGFloat) -> CGFloat {
        ceil(badgeFontSize(forPromptFontSize: fontSize) * 1.65 + 8)
    }

    /// Resolves WCAG AA/AAA (>= 6:1 on light scrim, >= 9.6:1 on dark scrim) tokens for any prompter surface.
    nonisolated static func overlay(
        fontSize: CGFloat,
        containerWidth: CGFloat,
        isDarkSurface: Bool,
        isTranslucentSurface: Bool = false,
        increaseContrast: Bool = false
    ) -> OverlayTokens {
        let resolvedRailWidth = railWidth(forPromptFontSize: fontSize)
        let resolvedHeaderHeight = headerHeight(forPromptFontSize: fontSize)
        let resolvedBadgeFontSize = badgeFontSize(forPromptFontSize: fontSize)
        let resolvedBadgeLabel = badgeLabel(forColumnWidth: containerWidth)

        if isDarkSurface {
            let scrimAlpha = isTranslucentSurface ? 0.94 : (increaseContrast ? 0.96 : 0.90)
            let fillAlpha = isTranslucentSurface ? 0.24 : (increaseContrast ? 0.22 : 0.14)
            let borderAlpha = increaseContrast ? 0.85 : (isTranslucentSurface ? 0.72 : 0.55)
            return OverlayTokens(
                cardBackground: DanteRGBAColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: fillAlpha),
                railColor: DanteRGBAColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0),
                badgeForeground: DanteRGBAColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0),
                badgeBackground: DanteRGBAColor(red: 24.0 / 255.0, green: 18.0 / 255.0, blue: 8.0 / 255.0, alpha: scrimAlpha),
                badgeBorder: DanteRGBAColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: borderAlpha),
                rowBorder: DanteRGBAColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: borderAlpha),
                railWidth: resolvedRailWidth,
                headerHeight: resolvedHeaderHeight,
                badgeFontSize: resolvedBadgeFontSize,
                badgeLabel: resolvedBadgeLabel
            )
        } else {
            // Light / Floating Light / Light Translucent Glass: deep amber #92400E (7.05:1 on #FFFBEB)
            let scrimAlpha = isTranslucentSurface ? 0.95 : 0.92
            let fillAlpha = isTranslucentSurface ? 0.18 : (increaseContrast ? 0.16 : 0.10)
            let borderAlpha = increaseContrast ? 0.85 : 0.60
            return OverlayTokens(
                cardBackground: DanteRGBAColor(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: fillAlpha),
                railColor: DanteRGBAColor(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0, alpha: 1.0),
                badgeForeground: DanteRGBAColor(red: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0, alpha: 1.0),
                badgeBackground: DanteRGBAColor(red: 255.0 / 255.0, green: 251.0 / 255.0, blue: 235.0 / 255.0, alpha: scrimAlpha),
                badgeBorder: DanteRGBAColor(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0, alpha: borderAlpha),
                rowBorder: DanteRGBAColor(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0, alpha: borderAlpha),
                railWidth: resolvedRailWidth,
                headerHeight: resolvedHeaderHeight,
                badgeFontSize: resolvedBadgeFontSize,
                badgeLabel: resolvedBadgeLabel
            )
        }
    }

    /// Resolves editor syntax-highlighting tokens: bold amber delimiters + subtle amber tint
    /// while preserving primary body ink so Speakability underlines stay distinct.
    nonisolated static func editor(
        isDark: Bool,
        increaseContrast: Bool
    ) -> EditorTokens {
        if isDark {
            let ink = increaseContrast
                ? DanteRGBAColor(red: 253.0 / 255.0, green: 224.0 / 255.0, blue: 71.0 / 255.0, alpha: 1.0)
                : DanteRGBAColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 1.0)
            let delimBg = DanteRGBAColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: increaseContrast ? 0.24 : 0.16)
            let contentBg = DanteRGBAColor(red: 245.0 / 255.0, green: 158.0 / 255.0, blue: 11.0 / 255.0, alpha: increaseContrast ? 0.14 : 0.09)
            return EditorTokens(
                delimiterColor: ink,
                delimiterBackground: delimBg,
                contentBackground: contentBg
            )
        } else {
            let ink = increaseContrast
                ? DanteRGBAColor(red: 120.0 / 255.0, green: 53.0 / 255.0, blue: 15.0 / 255.0, alpha: 1.0)
                : DanteRGBAColor(red: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0, alpha: 1.0)
            let delimBg = DanteRGBAColor(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: increaseContrast ? 0.20 : 0.13)
            let contentBg = DanteRGBAColor(red: 217.0 / 255.0, green: 119.0 / 255.0, blue: 6.0 / 255.0, alpha: increaseContrast ? 0.12 : 0.08)
            return EditorTokens(
                delimiterColor: ink,
                delimiterBackground: delimBg,
                contentBackground: contentBg
            )
        }
    }
}


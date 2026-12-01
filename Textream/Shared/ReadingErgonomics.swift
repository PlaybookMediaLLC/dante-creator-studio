//
//  ReadingErgonomics.swift
//  Dante for Creators
//

import CoreGraphics
import Foundation
#if canImport(SwiftUI)
import SwiftUI
#endif
#if canImport(AppKit)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Ergonomics Enums & Bounds

enum EyeLineIndicatorStyle: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case off
    case arrows
    case bar
    case arrowsAndBar

    nonisolated var id: String { rawValue }

    nonisolated var shortLabel: String {
        switch self {
        case .off:          return "Off"
        case .arrows:       return "Arrows"
        case .bar:          return "Band"
        case .arrowsAndBar: return "Both"
        }
    }

    nonisolated var displayName: String {
        switch self {
        case .off:          return "Off"
        case .arrows:       return "Side Arrows"
        case .bar:          return "Focus Band"
        case .arrowsAndBar: return "Arrows & Band"
        }
    }

    nonisolated var showsArrows: Bool {
        self == .arrows || self == .arrowsAndBar
    }

    nonisolated var showsBand: Bool {
        self == .bar || self == .arrowsAndBar
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? Self.off.rawValue
        self = EyeLineIndicatorStyle(rawValue: raw) ?? .off
    }
}

struct ErgonomicsRGBColor: Equatable, Hashable, Sendable {
    let red: Double
    let green: Double
    let blue: Double
    let hex: String

    nonisolated init(red: Double, green: Double, blue: Double, hex: String) {
        self.red = red
        self.green = green
        self.blue = blue
        self.hex = hex
    }
}

enum EmphasisColorPreset: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case auto
    case yellow
    case orange
    case pink
    case blue
    case green
    case white

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .auto:   return "Auto"
        case .yellow: return "Gold"
        case .orange: return "Amber"
        case .pink:   return "Coral"
        case .blue:   return "Cobalt"
        case .green:  return "Emerald"
        case .white:  return "Ink"
        }
    }

    nonisolated init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        let raw = (try? container.decode(String.self)) ?? Self.auto.rawValue
        self = EmphasisColorPreset(rawValue: raw) ?? .auto
    }

    /// Resolves WCAG AA (>= 4.5:1) emphasis RGB inks across all 7 presets for both Dark and
    /// Light surfaces, including Floating Glass translucent surfaces.
    nonisolated func resolvedRGB(
        isDarkSurface: Bool,
        primaryColorRawValue: String = "white",
        isTranslucentSurface: Bool = false
    ) -> ErgonomicsRGBColor {
        let lowerPrimary = primaryColorRawValue.lowercased()
        let effectivePreset: EmphasisColorPreset
        if self == .auto {
            if isDarkSurface {
                effectivePreset = (lowerPrimary == "yellow" || lowerPrimary == "orange") ? .pink : .yellow
            } else {
                effectivePreset = (lowerPrimary == "yellow" || lowerPrimary == "orange") ? .blue : .orange
            }
        } else {
            effectivePreset = self
        }

        if isDarkSurface {
            switch effectivePreset {
            case .auto, .yellow:
                return ErgonomicsRGBColor(red: 1.00, green: 0.84, blue: 0.04, hex: "#FFD60A")
            case .orange:
                return ErgonomicsRGBColor(red: 1.00, green: 0.62, blue: 0.04, hex: "#FF9F0A")
            case .pink:
                return ErgonomicsRGBColor(red: 1.00, green: 0.46, blue: 0.63, hex: "#FF75A0")
            case .blue:
                return ErgonomicsRGBColor(red: 0.22, green: 0.74, blue: 0.97, hex: "#38BDF8")
            case .green:
                return ErgonomicsRGBColor(red: 0.29, green: 0.87, blue: 0.50, hex: "#4ADE80")
            case .white:
                return ErgonomicsRGBColor(red: 1.00, green: 1.00, blue: 1.00, hex: "#FFFFFF")
            }
        } else {
            // Light / Floating Light / Translucent Glass surfaces: darkened high-contrast inks (>= 4.5:1)
            switch effectivePreset {
            case .auto, .yellow:
                return isTranslucentSurface
                    ? ErgonomicsRGBColor(red: 0.46, green: 0.27, blue: 0.00, hex: "#754600")
                    : ErgonomicsRGBColor(red: 0.55, green: 0.33, blue: 0.02, hex: "#8C5405")
            case .orange:
                return isTranslucentSurface
                    ? ErgonomicsRGBColor(red: 0.52, green: 0.23, blue: 0.00, hex: "#853B00")
                    : ErgonomicsRGBColor(red: 0.64, green: 0.29, blue: 0.03, hex: "#A34A08")
            case .pink:
                return isTranslucentSurface
                    ? ErgonomicsRGBColor(red: 0.61, green: 0.06, blue: 0.29, hex: "#9B1049")
                    : ErgonomicsRGBColor(red: 0.75, green: 0.09, blue: 0.36, hex: "#BE185D")
            case .blue:
                return isTranslucentSurface
                    ? ErgonomicsRGBColor(red: 0.08, green: 0.24, blue: 0.66, hex: "#153CA8")
                    : ErgonomicsRGBColor(red: 0.11, green: 0.31, blue: 0.85, hex: "#1D4ED8")
            case .green:
                return isTranslucentSurface
                    ? ErgonomicsRGBColor(red: 0.04, green: 0.36, blue: 0.17, hex: "#0B5C2B")
                    : ErgonomicsRGBColor(red: 0.07, green: 0.46, blue: 0.22, hex: "#127538")
            case .white:
                return ErgonomicsRGBColor(red: 0.06, green: 0.09, blue: 0.16, hex: "#0F172A")
            }
        }
    }

    nonisolated func cssHex(
        isDarkSurface: Bool = true,
        primaryColorRawValue: String = "white",
        isTranslucentSurface: Bool = false
    ) -> String {
        resolvedRGB(
            isDarkSurface: isDarkSurface,
            primaryColorRawValue: primaryColorRawValue,
            isTranslucentSurface: isTranslucentSurface
        ).hex
    }

    #if canImport(SwiftUI)
    nonisolated func resolvedColor(
        isDarkSurface: Bool,
        primaryColorRawValue: String = "white",
        isTranslucentSurface: Bool = false
    ) -> Color {
        let rgb = resolvedRGB(
            isDarkSurface: isDarkSurface,
            primaryColorRawValue: primaryColorRawValue,
            isTranslucentSurface: isTranslucentSurface
        )
        return Color(red: rgb.red, green: rgb.green, blue: rgb.blue)
    }
    #endif

    #if canImport(UIKit)
    nonisolated func resolvedUIColor(
        isDarkSurface: Bool,
        primaryColorRawValue: String = "white",
        isTranslucentSurface: Bool = false
    ) -> UIColor {
        let rgb = resolvedRGB(
            isDarkSurface: isDarkSurface,
            primaryColorRawValue: primaryColorRawValue,
            isTranslucentSurface: isTranslucentSurface
        )
        return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1.0)
    }
    #endif

    #if canImport(AppKit)
    nonisolated func resolvedNSColor(
        isDarkSurface: Bool,
        primaryColorRawValue: String = "white",
        isTranslucentSurface: Bool = false
    ) -> NSColor {
        let rgb = resolvedRGB(
            isDarkSurface: isDarkSurface,
            primaryColorRawValue: primaryColorRawValue,
            isTranslucentSurface: isTranslucentSurface
        )
        return NSColor(srgbRed: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1.0)
    }
    #endif
}

// MARK: - Ergonomics Layout Math

enum ReadingErgonomicsBounds {
    nonisolated static let marginRange: ClosedRange<Double> = 0.0...0.35
    nonisolated static let marginStep: Double = 0.02
    nonisolated static let defaultMargin: Double = 0.0

    nonisolated static let lineSpacingRange: ClosedRange<Double> = 1.0...2.2
    nonisolated static let lineSpacingStep: Double = 0.05
    nonisolated static let defaultLineSpacing: Double = 1.2

    nonisolated static func clampMargin(_ value: Double) -> Double {
        guard value.isFinite else { return defaultMargin }
        return min(marginRange.upperBound, max(marginRange.lowerBound, value))
    }

    nonisolated static func clampLineSpacing(_ value: Double) -> Double {
        guard value.isFinite else { return defaultLineSpacing }
        return min(lineSpacingRange.upperBound, max(lineSpacingRange.lowerBound, value))
    }
}

enum ReadingErgonomicsLayout {
    /// Two-edge horizontal inset calculation preserving asymmetric safe areas (e.g., iPhone
    /// Dynamic Island landscape or Book-fold halves) while guaranteeing `minTextWidth`.
    nonisolated static func horizontalInsets(
        containerWidth: CGFloat,
        baseLeading: CGFloat,
        baseTrailing: CGFloat,
        marginPercent: Double,
        minTextWidth: CGFloat
    ) -> (leading: CGFloat, trailing: CGFloat) {
        let safeWidth = max(0, containerWidth)
        let clampedLeading = max(0, baseLeading)
        let clampedTrailing = max(0, baseTrailing)
        let clampedPct = ReadingErgonomicsBounds.clampMargin(marginPercent)
        let requestedExtra = safeWidth * CGFloat(clampedPct)
        let availableForExtra = max(0, safeWidth - clampedLeading - clampedTrailing - max(0, minTextWidth))
        let extraPerSide = min(requestedExtra, availableForExtra * 0.5)
        return (clampedLeading + extraPerSide, clampedTrailing + extraPerSide)
    }

    /// Symmetric convenience wrapper over `horizontalInsets`.
    nonisolated static func horizontalInset(
        containerWidth: CGFloat,
        baseInset: CGFloat,
        marginPercent: Double,
        minTextWidth: CGFloat
    ) -> CGFloat {
        horizontalInsets(
            containerWidth: containerWidth,
            baseLeading: baseInset,
            baseTrailing: baseInset,
            marginPercent: marginPercent,
            minTextWidth: minTextWidth
        ).leading
    }

    /// Computes macOS inter-line spacing, preserving exact historical defaults (`ratio > 1.5 ? 2 : 8`)
    /// at `multiplier == 1.2` (including OpenDyslexic's taller intrinsic metrics) and scaling smoothly
    /// across `1.0...2.2`.
    nonisolated static func macOSLineSpacing(
        fontPointSize: CGFloat,
        intrinsicLineHeight: CGFloat,
        multiplier: Double
    ) -> CGFloat {
        let safeSize = max(1, fontPointSize)
        let safeIntrinsic = max(1, intrinsicLineHeight)
        let clamped = ReadingErgonomicsBounds.clampLineSpacing(multiplier)
        let ratio = safeIntrinsic / safeSize
        let baseSpacing: CGFloat = ratio > 1.5 ? 2 : 8
        let delta = CGFloat(clamped - ReadingErgonomicsBounds.defaultLineSpacing)
        return max(0, baseSpacing + safeSize * delta)
    }

    /// Computes iOS TextKit paragraph `lineSpacing`, preserving exact historical default
    /// `max(8, fontPointSize * 0.28)` at `multiplier == 1.2` and scaling smoothly across `1.0...2.2`.
    nonisolated static func iOSLineSpacing(
        fontPointSize: CGFloat,
        multiplier: Double
    ) -> CGFloat {
        let safeSize = max(1, fontPointSize)
        let clamped = ReadingErgonomicsBounds.clampLineSpacing(multiplier)
        let baseSpacing = max(8, safeSize * 0.28)
        let delta = CGFloat(clamped - ReadingErgonomicsBounds.defaultLineSpacing)
        return max(0, baseSpacing + safeSize * delta)
    }
}

// MARK: - Eye-Line Focal Guide Overlay (SwiftUI)

#if canImport(SwiftUI)
struct EyeLineGuideOverlay: View {
    let style: EyeLineIndicatorStyle
    let anchorY: CGFloat
    let lineHeight: CGFloat
    let leadingInset: CGFloat
    let trailingInset: CGFloat
    let accentColor: Color
    let isDarkSurface: Bool
    let rendersBar: Bool
    let rendersArrows: Bool

    init(
        style: EyeLineIndicatorStyle,
        anchorY: CGFloat,
        lineHeight: CGFloat,
        leadingInset: CGFloat = 12,
        trailingInset: CGFloat? = nil,
        accentColor: Color = Color(red: 1.0, green: 0.84, blue: 0.04),
        isDarkSurface: Bool = true,
        rendersBar: Bool = true,
        rendersArrows: Bool = true
    ) {
        self.style = style
        self.anchorY = anchorY
        self.lineHeight = max(12, lineHeight)
        self.leadingInset = max(0, leadingInset)
        self.trailingInset = max(0, trailingInset ?? leadingInset)
        self.accentColor = accentColor
        self.isDarkSurface = isDarkSurface
        self.rendersBar = rendersBar
        self.rendersArrows = rendersArrows
    }

    var body: some View {
        let shouldShowBand = rendersBar && style.showsBand
        let shouldShowArrows = rendersArrows && style.showsArrows
        if shouldShowBand || shouldShowArrows {
            GeometryReader { geo in
                let bandHeight = max(20, lineHeight + 10)
                let minY = bandHeight * 0.5 + 2
                let maxY = max(minY, geo.size.height - bandHeight * 0.5 - 2)
                let clampedY = min(maxY, max(minY, anchorY))
                let arrowSize: CGFloat = min(14, max(8, lineHeight * 0.34))
                let bandFillOpacity: Double = isDarkSurface ? 0.14 : 0.12
                let bandStrokeOpacity: Double = isDarkSurface ? 0.36 : 0.30
                let arrowOpacity: Double = isDarkSurface ? 0.90 : 0.85

                // Frame the active text column independently on leading & trailing edges so
                // asymmetric safe areas (e.g. Dynamic Island landscape, Book fold) and wide
                // horizontal margins remain properly aligned without clipping.
                let leftEdge = min(geo.size.width * 0.5 - 20, max(4, leadingInset - 10))
                let rightEdge = max(geo.size.width * 0.5 + 20, min(geo.size.width - 4, geo.size.width - trailingInset + 10))
                let bandWidth = max(40, rightEdge - leftEdge)
                let bandCenterX = (leftEdge + rightEdge) * 0.5

                ZStack(alignment: .topLeading) {
                    if shouldShowBand {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(accentColor.opacity(bandFillOpacity))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(accentColor.opacity(bandStrokeOpacity), lineWidth: 1)
                            )
                            .frame(width: bandWidth, height: bandHeight)
                            .position(x: bandCenterX, y: clampedY)
                    }

                    if shouldShowArrows {
                        let minLeftX = arrowSize * 0.6 + 3
                        let maxRightX = geo.size.width - arrowSize * 0.6 - 3
                        let leftX = min(geo.size.width * 0.5 - 20, max(minLeftX, leadingInset - arrowSize * 0.7 - 4))
                        let rightX = max(geo.size.width * 0.5 + 20, min(maxRightX, geo.size.width - trailingInset + arrowSize * 0.7 + 4))

                        EyeLineArrowShape(pointsRight: true)
                            .fill(accentColor.opacity(arrowOpacity))
                            .frame(width: arrowSize, height: arrowSize * 1.15)
                            .position(x: leftX, y: clampedY)

                        EyeLineArrowShape(pointsRight: false)
                            .fill(accentColor.opacity(arrowOpacity))
                            .frame(width: arrowSize, height: arrowSize * 1.15)
                            .position(x: rightX, y: clampedY)
                    }
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

private struct EyeLineArrowShape: Shape {
    let pointsRight: Bool

    func path(in rect: CGRect) -> Path {
        var path = Path()
        if pointsRight {
            path.move(to: CGPoint(x: rect.minX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        } else {
            path.move(to: CGPoint(x: rect.maxX, y: rect.minY))
            path.addLine(to: CGPoint(x: rect.minX, y: rect.midY))
            path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        }
        path.closeSubpath()
        return path
    }
}
#endif

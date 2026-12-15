//
//  DanteDesignTokens.swift
//  Dante for Creators
//
//  Shared cross-platform visual foundation tokens (spacing, corner radii,
//  typography, layout geometry, and motion timings) consumed by both
//  Settings and Studio surfaces. Pure Foundation/SwiftUI — zero feature state.
//

import Foundation
import SwiftUI

// MARK: - Spacing Scale

nonisolated enum DanteSpacing {
    static let space2XS: CGFloat = 2
    static let spaceXS: CGFloat = 4
    static let spaceSM: CGFloat = 8
    static let spaceMD: CGFloat = 12
    static let spaceLG: CGFloat = 16
    static let spaceXL: CGFloat = 20
    static let space2XL: CGFloat = 24
    static let space3XL: CGFloat = 32
    static let space4XL: CGFloat = 40
}

// MARK: - Corner Radii

nonisolated enum DanteRadius {
    static let controlSmall: CGFloat = 6
    static let button: CGFloat = 8
    static let sidebarSelection: CGFloat = 8
    static let card: CGFloat = 10
    static let documentSurface: CGFloat = 12
    static let mediaSurface: CGFloat = 12
    static let actionDock: CGFloat = 12
}

// MARK: - Layout Geometry

nonisolated enum DanteLayout {
    static let sidebarWidth: CGFloat = 240
    static let sidebarMinWidth: CGFloat = 200
    static let sidebarMaxWidth: CGFloat = 320
    static let stageBarHeight: CGFloat = 44
    static let inspectorWidth: CGFloat = 280
    static let inspectorMinWidth: CGFloat = 250
    static let documentMaxWidth: CGFloat = 820
    static let stageContentMaxWidth: CGFloat = 860
    static let documentHeaderHeight: CGFloat = 40
    static let actionDockMinHeight: CGFloat = 52
    static let sidebarSearchHeight: CGFloat = 32
    static let sidebarRowMinHeight: CGFloat = 30

    /// Adaptive outer workspace gutter (`16pt` compact -> `24pt` regular/expanded).
    static func workspaceGutter(forAvailableWidth width: CGFloat) -> CGFloat {
        width < 720 ? DanteSpacing.spaceLG : DanteSpacing.space2XL
    }

    /// Adaptive document horizontal text padding (`20pt` compact -> `32pt` regular/expanded).
    static func documentHorizontalPadding(forAvailableWidth width: CGFloat) -> CGFloat {
        width < 680 ? DanteSpacing.spaceXL : DanteSpacing.space3XL
    }
}

// MARK: - Typography Roles

nonisolated enum DanteTypography {
    static let pageTitle: Font = .system(size: 24, weight: .semibold)
    static let sectionTitle: Font = .system(size: 15, weight: .semibold)
    static let documentTitle: Font = .system(size: 18, weight: .semibold)
    static let editorBody: Font = .system(size: 16, weight: .regular)
    static let primaryControl: Font = .system(size: 13, weight: .medium)
    static let navigationRow: Font = .system(size: 13, weight: .regular)
    static let navigationRowSelected: Font = .system(size: 13, weight: .medium)
    static let metadata: Font = .system(size: 12, weight: .regular)
    static let metadataMono: Font = .system(size: 12, weight: .medium, design: .monospaced)
    static let sectionLabel: Font = .system(size: 11, weight: .medium)
    static let statusPill: Font = .system(size: 11.5, weight: .medium)
}

// MARK: - Motion Durations (Reduce Motion Aware)

nonisolated enum DanteMotion {
    static let hover: Double = 0.10
    static let press: Double = 0.08
    static let statusUpdate: Double = 0.12
    static let stageSwitch: Double = 0.15
    static let disclosure: Double = 0.18
    static let panelToggle: Double = 0.20

    static func easeInOut(_ duration: Double, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeInOut(duration: duration)
    }

    static func easeOut(_ duration: Double, reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: duration)
    }
}

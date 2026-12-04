//
//  MacFramingGuidesOverlay.swift
//  Dante for Creators
//
//  Preview-only high-contrast Center Crosshair and Rule-of-Thirds framing guide
//  overlay for macOS Continuity Camera & webcam framing preview (`#56`).
//  - Dual-stroke rendering (subtle dark halo + crisp light hairline) stays legible
//    across both dark studio walls and sunlit white backdrops.
//  - Strictly `.allowsHitTesting(false)` and `.accessibilityHidden(true)`.
//  - Zero continuous timers: redraws only when `coordinateBridge.geometryRevision`
//    or guide toggle preferences change.
//

import CoreGraphics
import SwiftUI

struct MacFramingGuidesOverlay: View {
    @Environment(\.displayScale) private var displayScale

    let showCrosshair: Bool
    let showRuleOfThirds: Bool
    let coordinateBridge: MacCameraPreviewCoordinateBridge

    var body: some View {
        if showCrosshair || showRuleOfThirds {
            GeometryReader { geo in
                let _ = coordinateBridge.geometryRevision
                let liveVideoRect = coordinateBridge.videoPreviewRect()
                let guides = MacFramingGuideGeometry.compute(
                    in: geo.size,
                    videoRectOverride: liveVideoRect
                )

                if !guides.isEmpty {
                    let hairline = max(0.75, 1.0 / max(1.0, displayScale))

                    Canvas { context, _ in
                        let rect = guides.activeRect

                        if showRuleOfThirds {
                            var thirdsPath = Path()
                            for x in guides.ruleOfThirdsVerticalX {
                                thirdsPath.move(to: CGPoint(x: x, y: rect.minY))
                                thirdsPath.addLine(to: CGPoint(x: x, y: rect.maxY))
                            }
                            for y in guides.ruleOfThirdsHorizontalY {
                                thirdsPath.move(to: CGPoint(x: rect.minX, y: y))
                                thirdsPath.addLine(to: CGPoint(x: rect.maxX, y: y))
                            }
                            context.stroke(
                                thirdsPath,
                                with: .color(.black.opacity(0.38)),
                                lineWidth: hairline + 1.0
                            )
                            context.stroke(
                                thirdsPath,
                                with: .color(.white.opacity(0.45)),
                                lineWidth: hairline
                            )

                            // Subtle upper-third eye-line intersection ticks (standard talking-head eye anchor).
                            let tick: CGFloat = 4.5
                            var eyeTicks = Path()
                            for pt in guides.upperThirdEyeIntersections {
                                eyeTicks.move(to: CGPoint(x: pt.x - tick, y: pt.y))
                                eyeTicks.addLine(to: CGPoint(x: pt.x + tick, y: pt.y))
                                eyeTicks.move(to: CGPoint(x: pt.x, y: pt.y - tick))
                                eyeTicks.addLine(to: CGPoint(x: pt.x, y: pt.y + tick))
                            }
                            context.stroke(
                                eyeTicks,
                                with: .color(.black.opacity(0.55)),
                                lineWidth: hairline + 1.25
                            )
                            context.stroke(
                                eyeTicks,
                                with: .color(.white.opacity(0.82)),
                                lineWidth: hairline + 0.25
                            )
                        }

                        if showCrosshair {
                            let cx = guides.centerX
                            let cy = guides.centerY
                            let gap = guides.reticleRadius
                            let axisSpan = min(rect.width, rect.height) * 0.28

                            var crossPath = Path()
                            // Horizontal arms leaving an open center reticle for eye alignment
                            crossPath.move(to: CGPoint(x: max(rect.minX + 6, cx - axisSpan), y: cy))
                            crossPath.addLine(to: CGPoint(x: cx - gap, y: cy))
                            crossPath.move(to: CGPoint(x: cx + gap, y: cy))
                            crossPath.addLine(to: CGPoint(x: min(rect.maxX - 6, cx + axisSpan), y: cy))

                            // Vertical arms
                            crossPath.move(to: CGPoint(x: cx, y: max(rect.minY + 6, cy - axisSpan)))
                            crossPath.addLine(to: CGPoint(x: cx, y: cy - gap))
                            crossPath.move(to: CGPoint(x: cx, y: cy + gap))
                            crossPath.addLine(to: CGPoint(x: cx, y: min(rect.maxY - 6, cy + axisSpan)))

                            // Center reticle ring
                            let ringRect = CGRect(
                                x: cx - gap,
                                y: cy - gap,
                                width: gap * 2,
                                height: gap * 2
                            )
                            crossPath.addEllipse(in: ringRect)

                            context.stroke(
                                crossPath,
                                with: .color(.black.opacity(0.52)),
                                lineWidth: hairline + 1.25
                            )
                            context.stroke(
                                crossPath,
                                with: .color(.white.opacity(0.84)),
                                lineWidth: hairline + 0.25
                            )

                            // Subtle center pip
                            let pipRect = CGRect(x: cx - 1.5, y: cy - 1.5, width: 3, height: 3)
                            context.fill(Path(ellipseIn: pipRect), with: .color(.white.opacity(0.9)))
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .accessibilityIdentifier("macFramingGuidesOverlay")
        }
    }
}

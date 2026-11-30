import CoreGraphics
import Foundation
import SwiftUI

nonisolated enum FramingVideoGravity: Equatable, Sendable {
    case resizeAspect
    case resizeAspectFill
}

/// Pure, unit-testable framing guide geometry for preview-only 9:16 Reels/TikTok/Shorts
/// safe zones and Rule-of-Thirds overlays. Never attached to `AVCaptureMovieFileOutput`.
nonisolated enum FramingGuideGeometry {
    static let socialAspectRatio: CGFloat = 9.0 / 16.0

    nonisolated struct Rects: Equatable, Sendable {
        let recordedVideoRect: CGRect
        let socialFrameRect: CGRect
        let topUnsafeRect: CGRect
        let bottomUnsafeRect: CGRect
        let trailingActionRect: CGRect
        let safeInteriorRect: CGRect
        let ruleOfThirdsRect: CGRect
        let ruleOfThirdsVerticalX: [CGFloat]
        let ruleOfThirdsHorizontalY: [CGFloat]

        static let zero = Rects(
            recordedVideoRect: .zero,
            socialFrameRect: .zero,
            topUnsafeRect: .zero,
            bottomUnsafeRect: .zero,
            trailingActionRect: .zero,
            safeInteriorRect: .zero,
            ruleOfThirdsRect: .zero,
            ruleOfThirdsVerticalX: [],
            ruleOfThirdsHorizontalY: []
        )
    }

    static func compute(
        in containerSize: CGSize,
        videoAspect: CGFloat = socialAspectRatio,
        videoGravity: FramingVideoGravity = .resizeAspect,
        showSocialSafeZones: Bool = true,
        recordedVideoRectOverride: CGRect? = nil
    ) -> Rects {
        guard containerSize.width > 0,
              containerSize.height > 0,
              containerSize.width.isFinite,
              containerSize.height.isFinite,
              videoAspect > 0,
              videoAspect.isFinite else {
            return .zero
        }

        let containerBounds = CGRect(origin: .zero, size: containerSize)
        let recordedVideoRect: CGRect
        if let override = recordedVideoRectOverride,
           override.origin.x.isFinite,
           override.origin.y.isFinite,
           override.width.isFinite,
           override.height.isFinite,
           override.width > 1,
           override.height > 1 {
            recordedVideoRect = override
        } else {
            let containerAspect = containerSize.width / containerSize.height
            let videoSize: CGSize
            switch videoGravity {
            case .resizeAspect:
                if containerAspect > videoAspect {
                    let height = containerSize.height
                    videoSize = CGSize(width: height * videoAspect, height: height)
                } else {
                    let width = containerSize.width
                    videoSize = CGSize(width: width, height: width / videoAspect)
                }
            case .resizeAspectFill:
                if containerAspect > videoAspect {
                    let width = containerSize.width
                    videoSize = CGSize(width: width, height: width / videoAspect)
                } else {
                    let height = containerSize.height
                    videoSize = CGSize(width: height * videoAspect, height: height)
                }
            }
            recordedVideoRect = CGRect(
                x: (containerSize.width - videoSize.width) * 0.5,
                y: (containerSize.height - videoSize.height) * 0.5,
                width: videoSize.width,
                height: videoSize.height
            )
        }
        let visibleRecordedRect = recordedVideoRect.intersection(containerBounds)
        guard !visibleRecordedRect.isNull, !visibleRecordedRect.isEmpty else {
            return .zero
        }

        // 2. Compute exact 9:16 social crop inscribed within the visible recorded frame.
        let recordedAspect = visibleRecordedRect.width / visibleRecordedRect.height
        let socialSize: CGSize
        if recordedAspect > socialAspectRatio {
            let height = visibleRecordedRect.height
            socialSize = CGSize(width: height * socialAspectRatio, height: height)
        } else {
            let width = visibleRecordedRect.width
            socialSize = CGSize(width: width, height: width / socialAspectRatio)
        }
        let socialFrameRect = CGRect(
            x: visibleRecordedRect.midX - socialSize.width * 0.5,
            y: visibleRecordedRect.midY - socialSize.height * 0.5,
            width: socialSize.width,
            height: socialSize.height
        )

        // 3. Reels / TikTok / YouTube Shorts UI chrome safe zones inside socialFrameRect.
        let topUnsafeHeight = socialFrameRect.height * 0.14
        let bottomUnsafeHeight = socialFrameRect.height * 0.22
        let trailingActionWidth = socialFrameRect.width * 0.16
        let trailingActionTop = socialFrameRect.minY + socialFrameRect.height * 0.38
        let trailingActionBottom = socialFrameRect.minY + socialFrameRect.height * 0.78
        let leadingSafeInset = socialFrameRect.width * 0.04

        let topUnsafeRect = CGRect(
            x: socialFrameRect.minX,
            y: socialFrameRect.minY,
            width: socialFrameRect.width,
            height: topUnsafeHeight
        )
        let bottomUnsafeRect = CGRect(
            x: socialFrameRect.minX,
            y: socialFrameRect.maxY - bottomUnsafeHeight,
            width: socialFrameRect.width,
            height: bottomUnsafeHeight
        )
        let trailingActionRect = CGRect(
            x: socialFrameRect.maxX - trailingActionWidth,
            y: trailingActionTop,
            width: trailingActionWidth,
            height: max(0, trailingActionBottom - trailingActionTop)
        )
        let safeInteriorRect = CGRect(
            x: socialFrameRect.minX + leadingSafeInset,
            y: socialFrameRect.minY + topUnsafeHeight,
            width: max(0, socialFrameRect.width - leadingSafeInset - trailingActionWidth),
            height: max(0, socialFrameRect.height - topUnsafeHeight - bottomUnsafeHeight)
        )

        // 4. Rule-of-Thirds tracks socialFrameRect when safe zones are active,
        //    otherwise tracks the visible recorded video rect.
        let thirdsRect = showSocialSafeZones ? socialFrameRect : visibleRecordedRect
        let verticalX = [
            thirdsRect.minX + thirdsRect.width / 3.0,
            thirdsRect.minX + thirdsRect.width * 2.0 / 3.0
        ]
        let horizontalY = [
            thirdsRect.minY + thirdsRect.height / 3.0,
            thirdsRect.minY + thirdsRect.height * 2.0 / 3.0
        ]

        return Rects(
            recordedVideoRect: recordedVideoRect,
            socialFrameRect: socialFrameRect,
            topUnsafeRect: topUnsafeRect,
            bottomUnsafeRect: bottomUnsafeRect,
            trailingActionRect: trailingActionRect,
            safeInteriorRect: safeInteriorRect,
            ruleOfThirdsRect: thirdsRect,
            ruleOfThirdsVerticalX: verticalX,
            ruleOfThirdsHorizontalY: horizontalY
        )
    }
}

/// Preview-only 9:16 social safe-zone and Rule-of-Thirds overlay.
/// Strictly `.allowsHitTesting(false)` and never composited into recorded video.
struct FramingGuidesOverlay: View {
    @Environment(\.displayScale) private var displayScale
    let showSocialSafeZones: Bool
    let showRuleOfThirdsGrid: Bool
    let videoGravity: FramingVideoGravity
    var coordinateBridge: CameraPreviewCoordinateBridge? = nil

    var body: some View {
        if showSocialSafeZones || showRuleOfThirdsGrid {
            GeometryReader { geometry in
                let _ = coordinateBridge?.geometryRevision
                let liveVideoRect = coordinateBridge?.videoPreviewRect()
                let videoAspect: CGFloat = geometry.size.width > geometry.size.height
                    ? (16.0 / 9.0)
                    : (9.0 / 16.0)
                let rects = FramingGuideGeometry.compute(
                    in: geometry.size,
                    videoAspect: videoAspect,
                    videoGravity: videoGravity,
                    showSocialSafeZones: showSocialSafeZones,
                    recordedVideoRectOverride: liveVideoRect
                )

                if !rects.socialFrameRect.isEmpty {
                    ZStack(alignment: .topLeading) {
                        if showSocialSafeZones {
                            socialSafeZonesCanvas(
                                containerSize: geometry.size,
                                rects: rects
                            )
                        }

                        if showRuleOfThirdsGrid {
                            ruleOfThirdsCanvas(rects: rects)
                        }
                    }
                }
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .accessibilityIdentifier("framingGuidesOverlay")
        }
    }

    private func socialSafeZonesCanvas(
        containerSize: CGSize,
        rects: FramingGuideGeometry.Rects
    ) -> some View {
        ZStack(alignment: .topLeading) {
            // Dim outside the 9:16 social frame on wide/aspect-fit screens.
            Path { path in
                path.addRect(CGRect(origin: .zero, size: containerSize))
                path.addRect(rects.socialFrameRect)
            }
            .fill(Color.black.opacity(0.32), style: FillStyle(eoFill: true))

            // Subtle red-tinted UI exclusion masks (top header, right action column, bottom caption/nav).
            Rectangle()
                .fill(Color.red.opacity(0.11))
                .frame(width: rects.topUnsafeRect.width, height: rects.topUnsafeRect.height)
                .position(x: rects.topUnsafeRect.midX, y: rects.topUnsafeRect.midY)

            Rectangle()
                .fill(Color.red.opacity(0.11))
                .frame(width: rects.bottomUnsafeRect.width, height: rects.bottomUnsafeRect.height)
                .position(x: rects.bottomUnsafeRect.midX, y: rects.bottomUnsafeRect.midY)

            Rectangle()
                .fill(Color.red.opacity(0.13))
                .frame(width: rects.trailingActionRect.width, height: rects.trailingActionRect.height)
                .position(x: rects.trailingActionRect.midX, y: rects.trailingActionRect.midY)

            // 9:16 frame boundary
            Rectangle()
                .stroke(Color.white.opacity(0.45), lineWidth: 1)
                .frame(width: rects.socialFrameRect.width, height: rects.socialFrameRect.height)
                .position(x: rects.socialFrameRect.midX, y: rects.socialFrameRect.midY)

            // Dashed unobstructed safe-interior boundary
            Rectangle()
                .stroke(
                    Color.white.opacity(0.62),
                    style: StrokeStyle(lineWidth: 1, dash: [6, 4])
                )
                .frame(width: rects.safeInteriorRect.width, height: rects.safeInteriorRect.height)
                .position(x: rects.safeInteriorRect.midX, y: rects.safeInteriorRect.midY)

            // Concise zone tags
            if rects.socialFrameRect.width >= 200 {
                zoneTag("9:16 SAFE · TOP UI")
                    .position(
                        x: rects.topUnsafeRect.midX,
                        y: rects.topUnsafeRect.maxY - 12
                    )

                zoneTag("ACTIONS")
                    .rotationEffect(.degrees(-90))
                    .position(
                        x: rects.trailingActionRect.midX,
                        y: rects.trailingActionRect.midY
                    )

                zoneTag("CAPTION / NAV")
                    .position(
                        x: rects.bottomUnsafeRect.midX,
                        y: rects.bottomUnsafeRect.minY + 14
                    )
            }
        }
    }

    private func ruleOfThirdsCanvas(rects: FramingGuideGeometry.Rects) -> some View {
        let hairline = max(0.5, 1.0 / max(1.0, displayScale))
        return Canvas { context, _ in
            let r = rects.ruleOfThirdsRect
            var path = Path()
            for x in rects.ruleOfThirdsVerticalX {
                path.move(to: CGPoint(x: x, y: r.minY))
                path.addLine(to: CGPoint(x: x, y: r.maxY))
            }
            for y in rects.ruleOfThirdsHorizontalY {
                path.move(to: CGPoint(x: r.minX, y: y))
                path.addLine(to: CGPoint(x: r.maxX, y: y))
            }
            context.stroke(path, with: .color(.white.opacity(0.34)), lineWidth: hairline)
        }
    }

    private func zoneTag(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(.white.opacity(0.78))
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(.black.opacity(0.42), in: Capsule())
    }
}

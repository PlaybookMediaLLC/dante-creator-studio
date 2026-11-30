//
//  SmartTextFitViews.swift
//  Dante for Creators
//
//  Shared cross-platform SwiftUI views for Smart Text Fit:
//  - CameraSafeZoneGuideOverlay: unobtrusive viewfinder overlay showing optimal
//    camera/lens reading bounds during live teleprompter sessions.
//  - SmartTextFitLivePreviewCard: real-time Portrait/Landscape teleprompter preview
//    reflecting compression, expansion, safe-zone adjustments, and mirroring.
//

import Foundation
import SwiftUI

// MARK: - Camera / Lens Viewing-Area Boundary Overlay

struct CameraSafeZoneGuideOverlay: View {
    let safeZoneRect: CGRect
    let fontSize: CGFloat
    let fitsInSafeZone: Bool
    let preset: CameraLensPreset
    var accentColor: Color = DantePalette(colorScheme: .dark).accent
    var compact: Bool = false

    init(
        result: SmartTextFitResult,
        preset: CameraLensPreset,
        accentColor: Color = DantePalette(colorScheme: .dark).accent,
        compact: Bool = false
    ) {
        self.safeZoneRect = result.safeZoneRect
        self.fontSize = result.fontSize
        self.fitsInSafeZone = result.fitsInSafeZone
        self.preset = preset
        self.accentColor = accentColor
        self.compact = compact
    }

    init(
        safeZoneRect: CGRect,
        fontSize: CGFloat,
        fitsInSafeZone: Bool,
        preset: CameraLensPreset,
        accentColor: Color = DantePalette(colorScheme: .dark).accent,
        compact: Bool = false
    ) {
        self.safeZoneRect = safeZoneRect
        self.fontSize = fontSize
        self.fitsInSafeZone = fitsInSafeZone
        self.preset = preset
        self.accentColor = accentColor
        self.compact = compact
    }

    private var borderColor: Color {
        fitsInSafeZone ? accentColor : Color.orange
    }

    var body: some View {
        let rect = safeZoneRect
        let hasValidRect = rect.width.isFinite && rect.height.isFinite && rect.width > 1 && rect.height > 1
        let clampedRadius = hasValidRect ? min(10, min(rect.width, rect.height) * 0.5) : 0
        let bracketLength = hasValidRect ? max(6, min(22, min(rect.width, rect.height) * 0.14)) : 0

        ZStack(alignment: .topLeading) {
            if hasValidRect {
                // Subtle dim mask outside the camera viewing area for spatial framing
                Canvas { context, size in
                    let fullRect = CGRect(origin: .zero, size: size)
                    var path = Path()
                    path.addRect(fullRect)
                    if clampedRadius > 0.5 {
                        path.addRoundedRect(
                            in: rect,
                            cornerSize: CGSize(width: clampedRadius, height: clampedRadius)
                        )
                    } else {
                        path.addRect(rect)
                    }
                    context.fill(
                        path,
                        with: .color(Color.black.opacity(compact ? 0.18 : 0.24)),
                        style: FillStyle(eoFill: true)
                    )
                }

                // Dashed viewing boundary + corner viewfinder brackets
                ZStack(alignment: .top) {
                    RoundedRectangle(cornerRadius: clampedRadius, style: .continuous)
                        .strokeBorder(
                            borderColor.opacity(0.45),
                            style: StrokeStyle(lineWidth: 1, dash: [5, 4])
                        )

                    ViewfinderBracketsShape(cornerLength: bracketLength, cornerRadius: clampedRadius)
                        .stroke(borderColor.opacity(0.92), style: StrokeStyle(lineWidth: 2, lineCap: .round))

                    // Lens eye-contact anchor marker
                    if !compact {
                        HStack(spacing: 5) {
                            Circle()
                                .fill(borderColor)
                                .frame(width: 5, height: 5)
                            Text("\(preset.shortLabel) · \(Int(fontSize.rounded()))pt")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(Color.white.opacity(0.9))
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.62), in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(borderColor.opacity(0.45), lineWidth: 0.75)
                        )
                        .padding(.top, 6)
                    }

                    // Subtle center lens crosshair for DSLR / mirrorless beamsplitter rigs
                    if preset.lensMarkerAtCenter {
                        Image(systemName: "plus")
                            .font(.system(size: compact ? 8 : 11, weight: .light))
                            .foregroundStyle(borderColor.opacity(0.42))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                    }
                }
                .frame(width: rect.width, height: rect.height)
                .offset(x: rect.minX, y: rect.minY)
            }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

private nonisolated struct ViewfinderBracketsShape: Shape {
    let cornerLength: CGFloat
    let cornerRadius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path()
        guard rect.width > 1, rect.height > 1 else { return path }
        let len = min(cornerLength, min(rect.width, rect.height) * 0.35)
        let r = min(cornerRadius, len * 0.6)

        // Top-left
        path.move(to: CGPoint(x: rect.minX, y: rect.minY + len))
        path.addLine(to: CGPoint(x: rect.minX, y: rect.minY + r))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX + r, y: rect.minY),
            control: CGPoint(x: rect.minX, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.minX + len, y: rect.minY))

        // Top-right
        path.move(to: CGPoint(x: rect.maxX - len, y: rect.minY))
        path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.minY))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX, y: rect.minY + r),
            control: CGPoint(x: rect.maxX, y: rect.minY)
        )
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY + len))

        // Bottom-right
        path.move(to: CGPoint(x: rect.maxX, y: rect.maxY - len))
        path.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY - r))
        path.addQuadCurve(
            to: CGPoint(x: rect.maxX - r, y: rect.maxY),
            control: CGPoint(x: rect.maxX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.maxX - len, y: rect.maxY))

        // Bottom-left
        path.move(to: CGPoint(x: rect.minX + len, y: rect.maxY))
        path.addLine(to: CGPoint(x: rect.minX + r, y: rect.maxY))
        path.addQuadCurve(
            to: CGPoint(x: rect.minX, y: rect.maxY - r),
            control: CGPoint(x: rect.minX, y: rect.maxY)
        )
        path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - len))

        return path
    }
}

// MARK: - Live Preview Orientation

nonisolated enum SmartTextFitPreviewOrientation: String, CaseIterable, Identifiable, Sendable {
    case landscape
    case portrait

    var id: String { rawValue }

    var label: String {
        switch self {
        case .landscape: return "Landscape"
        case .portrait:  return "Portrait"
        }
    }

    var systemImage: String {
        switch self {
        case .landscape: return "rectangle"
        case .portrait:  return "rectangle.portrait"
        }
    }

    /// Reference logical teleprompter viewport size for accurate proportional layout calculation.
    func referenceViewport(for preset: CameraLensPreset) -> CGSize {
        switch (preset, self) {
        case (.smartphone, .portrait):
            return CGSize(width: 390, height: 844)
        case (.smartphone, .landscape):
            return CGSize(width: 844, height: 390)
        case (.tablet, .portrait):
            return CGSize(width: 820, height: 1180)
        case (.tablet, .landscape):
            return CGSize(width: 1180, height: 820)
        case (.laptopNotch, .landscape):
            return CGSize(width: 440, height: 220)
        case (.laptopNotch, .portrait):
            return CGSize(width: 360, height: 480)
        case (.externalMonitor, .landscape), (.dslrMirrorless, .landscape), (.custom, .landscape):
            return CGSize(width: 1280, height: 720)
        case (.externalMonitor, .portrait), (.dslrMirrorless, .portrait), (.custom, .portrait):
            return CGSize(width: 720, height: 1280)
        }
    }

    func referenceBaseFont(
        for preset: CameraLensPreset,
        configuredBaseFont: CGFloat,
        alreadyFullscreen: Bool = false
    ) -> CGFloat {
        if alreadyFullscreen {
            let bounds = referenceBounds(for: preset)
            let scaled = self == .landscape ? configuredBaseFont * 0.86 : configuredBaseFont
            return min(max(scaled, bounds.minFontSize), bounds.maxFontSize)
        }
        switch preset {
        case .laptopNotch:
            return configuredBaseFont
        case .smartphone:
            return max(26, min(46, configuredBaseFont * 1.5))
        case .tablet:
            return max(32, min(56, configuredBaseFont * 1.8))
        case .externalMonitor, .dslrMirrorless, .custom:
            return max(38, min(68, configuredBaseFont * 2.2))
        }
    }

    func referenceBounds(for preset: CameraLensPreset) -> SmartTextFitReadabilityBounds {
        switch preset {
        case .laptopNotch:
            return .macOverlay
        case .smartphone:
            return .ios(isTablet: false)
        case .tablet:
            return .ios(isTablet: true)
        case .externalMonitor, .dslrMirrorless, .custom:
            return .fullscreenDisplay
        }
    }
}

// MARK: - Live Teleprompter Preview Card

struct SmartTextFitLivePreviewCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let scriptText: String
    let configuration: SmartTextFitConfiguration
    let baseFontSize: CGFloat
    let textColor: Color
    var mirrored: Bool = false
    var baseFontAlreadyFullscreen: Bool = false
    var paletteOverride: DantePalette? = nil

    @State private var orientation: SmartTextFitPreviewOrientation = .landscape
    @State private var previewMirrored: Bool = false

    private var palette: DantePalette {
        paletteOverride ?? DantePalette(colorScheme: colorScheme)
    }

    static let defaultSampleScript = """
    Welcome back to the studio. Look directly into the lens and breathe comfortably before your opening line.

    Smart Text Fit optimizes line spacing, paragraph spacing, and margins first so your eyes stay locked on the camera without scanning wide across the screen.

    Speak naturally, keep a steady cadence, and let every key point land clearly.
    """

    private var effectiveScript: String {
        let trimmed = scriptText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? Self.defaultSampleScript : trimmed
    }

    /// Cap thumbnail paragraphs to a bounded prefix so 50k-word scripts render instantaneously.
    private var previewParagraphs: [String] {
        let prefix = String(effectiveScript.prefix(1200))
        return Array(
            prefix
                .replacingOccurrences(of: "\r\n", with: "\n")
                .replacingOccurrences(of: "\r", with: "\n")
                .split(separator: "\n", omittingEmptySubsequences: true)
                .map { String($0).trimmingCharacters(in: .whitespaces) }
                .filter { !$0.isEmpty }
                .prefix(6)
        )
    }

    var body: some View {
        let refViewport = orientation.referenceViewport(for: configuration.lensPreset)
        let refBounds = orientation.referenceBounds(for: configuration.lensPreset)
        let refBaseFont = orientation.referenceBaseFont(
            for: configuration.lensPreset,
            configuredBaseFont: baseFontSize,
            alreadyFullscreen: baseFontAlreadyFullscreen
        )
        let previewResult = SmartTextFitCache.resolve(
            script: effectiveScript,
            baseFontSize: refBaseFont,
            viewport: refViewport,
            configuration: configuration,
            bounds: refBounds
        )
        // XOR lets the user toggle Mirror preview on or off even when global Mirror Mode is enabled.
        let isMirrored = mirrored != previewMirrored
        let layoutAnimation: Animation? = reduceMotion ? nil : .easeInOut(duration: 0.2)

        VStack(alignment: .leading, spacing: 12) {
            // Header controls: Portrait / Landscape + Mirror preview
            HStack(spacing: 8) {
                Label("Live Teleprompter Preview", systemImage: "viewfinder")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Spacer(minLength: 8)

                HStack(spacing: 4) {
                    ForEach(SmartTextFitPreviewOrientation.allCases) { option in
                        let isSelected = orientation == option
                        Button {
                            withAnimation(layoutAnimation) {
                                orientation = option
                            }
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: option.systemImage)
                                    .font(.system(size: 10.5, weight: .semibold))
                                Text(option.label)
                                    .font(.system(size: 11, weight: .medium))
                            }
                            .padding(.horizontal, 9)
                            .padding(.vertical, 6)
                            .foregroundStyle(isSelected ? Color.white : palette.textSecondary)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isSelected ? palette.accent : palette.canvasBackground)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(isSelected ? Color.clear : palette.borderSubtle, lineWidth: 0.75)
                            )
                            #if os(iOS)
                            .frame(minHeight: 36)
                            .contentShape(Rectangle())
                            #endif
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("\(option.label) preview")
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                        .accessibilityIdentifier("smartFitPreviewOrientation_\(option.rawValue)")
                    }
                }

                Button {
                    withAnimation(layoutAnimation) {
                        previewMirrored.toggle()
                    }
                } label: {
                    Image(systemName: "arrow.left.and.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isMirrored ? Color.white : palette.textSecondary)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(isMirrored ? palette.accent : palette.canvasBackground)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(isMirrored ? Color.clear : palette.borderSubtle, lineWidth: 0.75)
                        )
                        #if os(iOS)
                        .frame(minWidth: 36, minHeight: 36)
                        .contentShape(Rectangle())
                        #endif
                }
                .buttonStyle(.plain)
                .help("Preview mirrored teleprompter glass")
                .accessibilityLabel("Preview mirrored mode")
                .accessibilityValue(isMirrored ? "On" : "Off")
                .accessibilityAddTraits(.isToggle)
                .accessibilityIdentifier("smartFitPreviewMirrorButton")
            }

            // Scaled Teleprompter Viewport Canvas
            let canvasHeight: CGFloat = orientation == .portrait ? 268 : 206
            let aspect = refViewport.width / max(1, refViewport.height)

            HStack {
                Spacer(minLength: 0)
                GeometryReader { geo in
                    let scale = min(
                        geo.size.width / max(1, refViewport.width),
                        geo.size.height / max(1, refViewport.height)
                    )
                    let scaledSafeRect = CGRect(
                        x: previewResult.safeZoneRect.minX * scale,
                        y: previewResult.safeZoneRect.minY * scale,
                        width: previewResult.safeZoneRect.width * scale,
                        height: previewResult.safeZoneRect.height * scale
                    )
                    let scaledFont = max(6.5, previewResult.fontSize * scale)
                    let scaledLineSpacing = max(0.5, previewResult.extraLineSpacing * scale)
                    let scaledParagraphSpacing = max(2, previewResult.paragraphSpacing * scale)
                    let scaledInnerMargin = max(3, previewResult.innerMargin * scale)

                    ZStack(alignment: .topLeading) {
                        // Teleprompter glass dark background
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .fill(Color(red: 0.04, green: 0.04, blue: 0.055))

                        // Camera lens hardware indicator
                        Circle()
                            .fill(Color.white.opacity(0.22))
                            .frame(width: 7, height: 7)
                            .overlay(
                                Circle()
                                    .fill(palette.accent.opacity(0.85))
                                    .frame(width: 3, height: 3)
                            )
                            .frame(
                                maxWidth: .infinity,
                                maxHeight: .infinity,
                                alignment: configuration.lensPreset.lensMarkerAtCenter ? .center : .top
                            )
                            .padding(.top, configuration.lensPreset.lensMarkerAtCenter ? 0 : 6)

                        // Script positioned inside the exact camera viewing area.
                        // Apply scaleEffect BEFORE offset so horizontal mirroring reflects around
                        // the safe-zone frame's own center rather than clipping off the left edge.
                        VStack(
                            alignment: (configuration.isEnabled && configuration.centerTextInSafeZone) ? .center : .leading,
                            spacing: scaledParagraphSpacing
                        ) {
                            ForEach(Array(previewParagraphs.enumerated()), id: \.offset) { _, paragraph in
                                Text(paragraph)
                                    .font(.system(size: scaledFont, weight: .semibold))
                                    .lineSpacing(scaledLineSpacing)
                                    .multilineTextAlignment(
                                        (configuration.isEnabled && configuration.centerTextInSafeZone) ? .center : .leading
                                    )
                                    .foregroundStyle(textColor)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(
                            width: max(20, scaledSafeRect.width - scaledInnerMargin * 2),
                            alignment: (configuration.isEnabled && configuration.centerTextInSafeZone) ? .center : .leading
                        )
                        .frame(
                            width: scaledSafeRect.width,
                            height: scaledSafeRect.height,
                            alignment: .top
                        )
                        .clipped()
                        .scaleEffect(x: isMirrored ? -1 : 1, y: 1)
                        .offset(x: scaledSafeRect.minX, y: scaledSafeRect.minY)

                        // Camera / lens viewing-area guide overlay
                        if configuration.isEnabled && configuration.showViewingGuide {
                            CameraSafeZoneGuideOverlay(
                                safeZoneRect: scaledSafeRect,
                                fontSize: previewResult.fontSize,
                                fitsInSafeZone: previewResult.fitsInSafeZone,
                                preset: configuration.lensPreset,
                                accentColor: palette.accent,
                                compact: true
                            )
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.borderStrong, lineWidth: 1)
                    )
                    .animation(layoutAnimation, value: previewResult)
                }
                .aspectRatio(aspect, contentMode: .fit)
                .frame(height: canvasHeight)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel(
                    "Teleprompter preview, \(orientation.label), \(configuration.lensPreset.label), \(Int(previewResult.fontSize.rounded())) points, \(previewResult.fitsInSafeZone ? "fits inside lens zone" : "scrollable at readable floor")"
                )
                Spacer(minLength: 0)
            }

            // Live metrics & optimization stage readout
            HStack(spacing: 8) {
                metricPill(
                    title: "Font",
                    value: "\(Int(previewResult.fontSize.rounded()))pt",
                    highlighted: previewResult.activeStages.contains(.fontSize)
                )
                metricPill(
                    title: "Line",
                    value: String(format: "%.2f×", previewResult.lineSpacingMultiplier),
                    highlighted: previewResult.activeStages.contains(.lineSpacing)
                )
                metricPill(
                    title: "Safe Zone",
                    value: "\(Int((configuration.safeZone.widthRatio * 100).rounded()))×\(Int((configuration.safeZone.heightRatio * 100).rounded()))%",
                    highlighted: previewResult.activeStages.contains(.marginsAndWidth)
                )
                Spacer(minLength: 4)
                Text(
                    !configuration.isEnabled
                        ? "Default Layout"
                        : (previewResult.fitsInSafeZone ? "Fits Lens Zone" : "Scrollable · Readable Floor")
                )
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(
                    !configuration.isEnabled
                        ? palette.textSecondary
                        : (previewResult.fitsInSafeZone ? palette.statusSuccess : palette.statusWarning)
                )
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(
                            (!configuration.isEnabled
                                ? palette.textSecondary
                                : (previewResult.fitsInSafeZone ? palette.statusSuccess : palette.statusWarning))
                                .opacity(0.14)
                        )
                )
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func metricPill(title: String, value: String, highlighted: Bool) -> some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 10, weight: .medium))
                .foregroundStyle(palette.textTertiary)
            Text(value)
                .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(highlighted ? palette.accentText : palette.textPrimary)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 4)
        .background(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .fill(highlighted ? palette.accentSubtle : palette.canvasBackground)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 6, style: .continuous)
                .strokeBorder(highlighted ? palette.accent.opacity(0.35) : palette.borderSubtle, lineWidth: 0.75)
        )
    }
}

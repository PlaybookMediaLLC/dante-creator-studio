//
//  SmartTextFitEngine.swift
//  Dante for Creators
//
//  Adaptive teleprompter text compression and expansion engine that fits script
//  presentation within a camera or teleprompter lens viewing area while strictly
//  prioritizing layout adjustments before changing font size.
//

import CoreGraphics
import Foundation

// MARK: - Camera & Lens Viewing Area Presets

nonisolated enum CameraLensPreset: String, CaseIterable, Identifiable, Codable, Hashable, Sendable {
    case smartphone
    case tablet
    case laptopNotch
    case externalMonitor
    case dslrMirrorless
    case custom

    var id: String { rawValue }

    var label: String {
        switch self {
        case .smartphone:      return "Smartphone"
        case .tablet:          return "Tablet"
        case .laptopNotch:     return "Laptop / Notch"
        case .externalMonitor: return "External Monitor"
        case .dslrMirrorless:  return "DSLR / Mirrorless"
        case .custom:          return "Custom Lens"
        }
    }

    var shortLabel: String {
        switch self {
        case .smartphone:      return "Phone"
        case .tablet:          return "Tablet"
        case .laptopNotch:     return "Laptop"
        case .externalMonitor: return "Monitor"
        case .dslrMirrorless:  return "DSLR Rig"
        case .custom:          return "Custom"
        }
    }

    var systemImage: String {
        switch self {
        case .smartphone:      return "iphone"
        case .tablet:          return "ipad"
        case .laptopNotch:     return "laptopcomputer"
        case .externalMonitor: return "display"
        case .dslrMirrorless:  return "camera.aperture"
        case .custom:          return "viewfinder"
        }
    }

    var eyeContactGuidance: String {
        switch self {
        case .smartphone:
            return "Keeps lines tight beneath the front camera so eyes stay locked on the lens."
        case .tablet:
            return "Frames a comfortable center-top reading band for tablet rigs and stands."
        case .laptopNotch:
            return "Balances narrow horizontal sweep directly below the MacBook camera notch."
        case .externalMonitor:
            return "Narrows wide desktop displays into a focused eye-contact cone beneath the webcam."
        case .dslrMirrorless:
            return "Centers script directly across the beamsplitter glass over the camera lens axis."
        case .custom:
            return "Uses your custom horizontal, vertical, and lens-offset safe-zone bounds."
        }
    }

    /// Default camera safe zone for this hardware configuration.
    var defaultSafeZone: CameraSafeZone {
        switch self {
        case .smartphone:
            return CameraSafeZone(widthRatio: 0.86, heightRatio: 0.48, verticalOffsetRatio: -0.18)
        case .tablet:
            return CameraSafeZone(widthRatio: 0.76, heightRatio: 0.56, verticalOffsetRatio: -0.12)
        case .laptopNotch:
            return CameraSafeZone(widthRatio: 0.88, heightRatio: 0.78, verticalOffsetRatio: -0.06)
        case .externalMonitor:
            return CameraSafeZone(widthRatio: 0.62, heightRatio: 0.52, verticalOffsetRatio: -0.14)
        case .dslrMirrorless:
            return CameraSafeZone(widthRatio: 0.58, heightRatio: 0.50, verticalOffsetRatio: 0.0)
        case .custom:
            return CameraSafeZone(widthRatio: 0.74, heightRatio: 0.60, verticalOffsetRatio: -0.08)
        }
    }

    /// Indicates where the camera lens marker should be drawn in the viewing-area guide.
    var lensMarkerAtCenter: Bool {
        self == .dslrMirrorless
    }
}

// MARK: - Camera Safe Zone

nonisolated struct CameraSafeZone: Equatable, Codable, Hashable, Sendable {
    static let minWidthRatio: Double = 0.30
    static let maxWidthRatio: Double = 0.96
    static let minHeightRatio: Double = 0.25
    static let maxHeightRatio: Double = 0.94
    static let minVerticalOffsetRatio: Double = -0.35
    static let maxVerticalOffsetRatio: Double = 0.35

    var widthRatio: Double
    var heightRatio: Double
    var verticalOffsetRatio: Double

    init(
        widthRatio: Double = 0.76,
        heightRatio: Double = 0.56,
        verticalOffsetRatio: Double = -0.10
    ) {
        self.widthRatio = Self.clamp(widthRatio, min: Self.minWidthRatio, max: Self.maxWidthRatio, fallback: 0.76)
        self.heightRatio = Self.clamp(heightRatio, min: Self.minHeightRatio, max: Self.maxHeightRatio, fallback: 0.56)
        self.verticalOffsetRatio = Self.clamp(
            verticalOffsetRatio,
            min: Self.minVerticalOffsetRatio,
            max: Self.maxVerticalOffsetRatio,
            fallback: -0.10
        )
    }

    var clamped: CameraSafeZone {
        CameraSafeZone(
            widthRatio: widthRatio,
            heightRatio: heightRatio,
            verticalOffsetRatio: verticalOffsetRatio
        )
    }

    /// Resolves the safe-zone rectangle strictly within `viewport`, horizontally centered
    /// on the camera axis so eye movement stays minimal and symmetrical.
    func resolvedRect(in viewport: CGSize) -> CGRect {
        let safeW = viewport.width.isFinite ? max(1, viewport.width) : 340
        let safeH = viewport.height.isFinite ? max(1, viewport.height) : 150
        let norm = clamped

        let rectW = max(1, min(safeW, safeW * CGFloat(norm.widthRatio)))
        let rectH = max(1, min(safeH, safeH * CGFloat(norm.heightRatio)))
        let originX = (safeW - rectW) * 0.5

        let centeredY = (safeH - rectH) * 0.5 + safeH * CGFloat(norm.verticalOffsetRatio)
        let originY = min(max(0, centeredY), max(0, safeH - rectH))

        return CGRect(x: originX, y: originY, width: rectW, height: rectH)
    }

    private static func clamp(_ value: Double, min lower: Double, max upper: Double, fallback: Double) -> Double {
        guard value.isFinite else { return fallback }
        return Swift.min(Swift.max(value, lower), upper)
    }
}

// MARK: - Smart Text Fit Configuration

nonisolated struct SmartTextFitConfiguration: Equatable, Codable, Hashable, Sendable {
    static let minAdjustment: Double = -1.0
    static let maxAdjustment: Double = 1.0
    static let oneTapStep: Double = 0.20

    var isEnabled: Bool
    var autoFit: Bool
    /// Continuous footprint control: `-1.0` = maximum compression, `0.0` = neutral, `+1.0` = maximum expansion.
    var adjustment: Double
    var lensPreset: CameraLensPreset
    var safeZone: CameraSafeZone
    var showViewingGuide: Bool
    var centerTextInSafeZone: Bool

    init(
        isEnabled: Bool = false,
        autoFit: Bool = false,
        adjustment: Double = 0.0,
        lensPreset: CameraLensPreset = .laptopNotch,
        safeZone: CameraSafeZone? = nil,
        showViewingGuide: Bool = true,
        centerTextInSafeZone: Bool = true
    ) {
        self.isEnabled = isEnabled
        self.autoFit = autoFit
        self.adjustment = Self.clampedAdjustment(adjustment)
        self.lensPreset = lensPreset
        self.safeZone = (safeZone ?? lensPreset.defaultSafeZone).clamped
        self.showViewingGuide = showViewingGuide
        self.centerTextInSafeZone = centerTextInSafeZone
    }

    static func defaultForMac() -> SmartTextFitConfiguration {
        SmartTextFitConfiguration(
            isEnabled: false,
            autoFit: false,
            adjustment: 0.0,
            lensPreset: .laptopNotch,
            safeZone: CameraLensPreset.laptopNotch.defaultSafeZone,
            showViewingGuide: true,
            centerTextInSafeZone: true
        )
    }

    static func defaultForIOS(isTablet: Bool = false) -> SmartTextFitConfiguration {
        let preset: CameraLensPreset = isTablet ? .tablet : .smartphone
        return SmartTextFitConfiguration(
            isEnabled: false,
            autoFit: false,
            adjustment: 0.0,
            lensPreset: preset,
            safeZone: preset.defaultSafeZone,
            showViewingGuide: true,
            centerTextInSafeZone: true
        )
    }

    static func clampedAdjustment(_ value: Double) -> Double {
        guard value.isFinite else { return 0.0 }
        return min(max(value, minAdjustment), maxAdjustment)
    }

    mutating func applyPreset(_ preset: CameraLensPreset) {
        lensPreset = preset
        if preset != .custom {
            safeZone = preset.defaultSafeZone
        }
    }

    mutating func stepCompress() {
        isEnabled = true
        autoFit = false
        adjustment = Self.clampedAdjustment(adjustment - Self.oneTapStep)
    }

    mutating func stepExpand() {
        isEnabled = true
        autoFit = false
        adjustment = Self.clampedAdjustment(adjustment + Self.oneTapStep)
    }

    mutating func resetFormatting() {
        isEnabled = false
        autoFit = false
        adjustment = 0.0
        safeZone = lensPreset.defaultSafeZone
        showViewingGuide = true
        centerTextInSafeZone = true
    }
}

// MARK: - Optimization Stages & Readability Bounds

/// Ordered strictly according to the Smart Text Fit layout optimization priority:
/// 1. Line spacing -> 2. Paragraph spacing -> 3. Text width & margins -> 4. Font size (last resort).
nonisolated enum SmartTextFitStage: String, CaseIterable, Equatable, Codable, Hashable, Sendable {
    case lineSpacing
    case paragraphSpacing
    case marginsAndWidth
    case fontSize

    var label: String {
        switch self {
        case .lineSpacing:      return "Line Spacing"
        case .paragraphSpacing: return "Paragraph Spacing"
        case .marginsAndWidth:  return "Width & Margins"
        case .fontSize:         return "Font Size"
        }
    }
}

nonisolated struct SmartTextFitReadabilityBounds: Equatable, Hashable, Sendable {
    let minFontSize: CGFloat
    let maxFontSize: CGFloat
    let baseLineSpacingMultiplier: CGFloat
    let minLineSpacingMultiplier: CGFloat
    let maxLineSpacingMultiplier: CGFloat
    let baseParagraphSpacingRatio: CGFloat
    let minParagraphSpacingRatio: CGFloat
    let maxParagraphSpacingRatio: CGFloat
    let baseInnerMarginRatio: CGFloat
    let minInnerMarginRatio: CGFloat

    /// Compact macOS Notch or Floating Window bounds.
    static let macOverlay = SmartTextFitReadabilityBounds(
        minFontSize: 13,
        maxFontSize: 34,
        baseLineSpacingMultiplier: 1.38,
        minLineSpacingMultiplier: 1.12,
        maxLineSpacingMultiplier: 1.72,
        baseParagraphSpacingRatio: 0.72,
        minParagraphSpacingRatio: 0.22,
        maxParagraphSpacingRatio: 1.15,
        baseInnerMarginRatio: 0.08,
        minInnerMarginRatio: 0.02
    )

    /// Fullscreen macOS / External Display / Mirror Rig bounds.
    static let fullscreenDisplay = SmartTextFitReadabilityBounds(
        minFontSize: 20,
        maxFontSize: 108,
        baseLineSpacingMultiplier: 1.38,
        minLineSpacingMultiplier: 1.14,
        maxLineSpacingMultiplier: 1.72,
        baseParagraphSpacingRatio: 0.72,
        minParagraphSpacingRatio: 0.22,
        maxParagraphSpacingRatio: 1.15,
        baseInnerMarginRatio: 0.08,
        minInnerMarginRatio: 0.02
    )

    /// iOS iPhone / iPad teleprompter bounds.
    static func ios(isTablet: Bool) -> SmartTextFitReadabilityBounds {
        SmartTextFitReadabilityBounds(
            minFontSize: isTablet ? 24 : 20,
            maxFontSize: isTablet ? 76 : 62,
            baseLineSpacingMultiplier: 1.38,
            minLineSpacingMultiplier: 1.14,
            maxLineSpacingMultiplier: 1.70,
            baseParagraphSpacingRatio: 0.68,
            minParagraphSpacingRatio: 0.22,
            maxParagraphSpacingRatio: 1.12,
            baseInnerMarginRatio: 0.07,
            minInnerMarginRatio: 0.02
        )
    }
}

// MARK: - Smart Text Fit Result

nonisolated struct SmartTextFitResult: Equatable, Sendable {
    let fontSize: CGFloat
    let baseFontSize: CGFloat
    let lineSpacingMultiplier: CGFloat
    /// Extra vertical spacing (pt) added between wrapped lines beyond intrinsic glyph height (~1.18em).
    let extraLineSpacing: CGFloat
    let paragraphSpacing: CGFloat
    /// Horizontal inset applied to each side of the full viewport to keep text strictly inside the safe zone.
    let horizontalInset: CGFloat
    /// Effective inner margin (pt) inside the safe-zone rectangle on each side.
    let innerMargin: CGFloat
    let textColumnWidth: CGFloat
    let safeZoneRect: CGRect
    let estimatedContentHeight: CGFloat
    let estimatedLineCount: Int
    let fitsInSafeZone: Bool
    let fillRatio: Double
    let effectiveAdjustment: Double
    let activeStages: [SmartTextFitStage]
    let reachedReadabilityFloor: Bool
    let reachedReadabilityCeiling: Bool

    var summaryLabel: String {
        let pt = Int(fontSize.rounded())
        let fillPct = Int((min(fillRatio, 9.99) * 100).rounded())
        if effectiveAdjustment < -0.01 {
            if reachedReadabilityFloor && !fitsInSafeZone {
                return "Min readable · \(pt)pt"
            }
            return fitsInSafeZone ? "Fits lens · \(pt)pt" : "Compressed · \(pt)pt"
        }
        if effectiveAdjustment > 0.01 {
            return reachedReadabilityCeiling ? "Max comfort · \(pt)pt" : "Expanded · \(fillPct)% · \(pt)pt"
        }
        return fitsInSafeZone ? "Balanced · \(pt)pt" : "\(fillPct)% height · \(pt)pt"
    }

    var adjustmentPercentLabel: String {
        let pct = Int((effectiveAdjustment * 100).rounded())
        if pct > 0 { return "+\(pct)%" }
        return "\(pct)%"
    }

    /// Returns a copy with `safeZoneRect` reflected vertically inside `viewportHeight`
    /// so vertical mirror modes keep the viewfinder guide aligned with mirrored text.
    func withVerticallyMirroredSafeZone(in viewportHeight: CGFloat) -> SmartTextFitResult {
        let safeH = viewportHeight.isFinite ? max(1, viewportHeight) : safeZoneRect.maxY
        let mirroredY = max(0, min(safeH - safeZoneRect.height, safeH - safeZoneRect.maxY))
        let mirroredRect = CGRect(
            x: safeZoneRect.minX,
            y: mirroredY,
            width: safeZoneRect.width,
            height: safeZoneRect.height
        )
        return SmartTextFitResult(
            fontSize: fontSize,
            baseFontSize: baseFontSize,
            lineSpacingMultiplier: lineSpacingMultiplier,
            extraLineSpacing: extraLineSpacing,
            paragraphSpacing: paragraphSpacing,
            horizontalInset: horizontalInset,
            innerMargin: innerMargin,
            textColumnWidth: textColumnWidth,
            safeZoneRect: mirroredRect,
            estimatedContentHeight: estimatedContentHeight,
            estimatedLineCount: estimatedLineCount,
            fitsInSafeZone: fitsInSafeZone,
            fillRatio: fillRatio,
            effectiveAdjustment: effectiveAdjustment,
            activeStages: activeStages,
            reachedReadabilityFloor: reachedReadabilityFloor,
            reachedReadabilityCeiling: reachedReadabilityCeiling
        )
    }
}

// MARK: - Smart Text Fit Engine

nonisolated enum SmartTextFitEngine {
    // Priority band boundaries within |adjustment| ∈ [0, 1]
    static let lineSpacingBandEnd: Double = 0.25
    static let paragraphSpacingBandEnd: Double = 0.45
    static let marginsBandEnd: Double = 0.70

    /// Target vertical fill range when solving automatic "Fit Text".
    static let fitCompressionMaxFill: Double = 0.96
    static let fitExpansionTriggerFill: Double = 0.60
    static let fitExpansionTargetFill: Double = 0.82
    static let fitExpansionCeilingFill: Double = 0.94

    /// Computes the resolved Smart Text Fit layout for a given script, viewport, base font size,
    /// readability bounds, and user configuration.
    ///
    /// When `configuration.isEnabled == false`, returns the neutral baseline (`adjustment = 0`,
    /// `activeStages = []`) without running the optimization solver.
    /// Never modifies, truncates, summarizes, or alters script content.
    static func resolve(
        script: String,
        baseFontSize: CGFloat,
        viewport: CGSize,
        configuration: SmartTextFitConfiguration,
        bounds: SmartTextFitReadabilityBounds
    ) -> SmartTextFitResult {
        let tokens = tokenizeForLayout(script)
        return resolve(
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFontSize,
            viewport: viewport,
            configuration: configuration,
            bounds: bounds
        )
    }

    /// Computes the resolved Smart Text Fit layout from pre-tokenized words and paragraph breaks.
    static func resolve(
        words: [String],
        paragraphBreakIndices: Set<Int>,
        baseFontSize: CGFloat,
        viewport: CGSize,
        configuration: SmartTextFitConfiguration,
        bounds: SmartTextFitReadabilityBounds
    ) -> SmartTextFitResult {
        let safeBaseFont = sanitizeFontSize(baseFontSize, bounds: bounds)
        let safeViewport = sanitizeViewport(viewport)

        guard configuration.isEnabled else {
            return evaluate(
                adjustment: 0.0,
                words: words,
                paragraphBreakIndices: paragraphBreakIndices,
                baseFontSize: safeBaseFont,
                viewport: safeViewport,
                safeZone: configuration.safeZone,
                bounds: bounds
            )
        }

        let effectiveAdjustment: Double
        if configuration.autoFit {
            effectiveAdjustment = computeOptimalFitAdjustment(
                words: words,
                paragraphBreakIndices: paragraphBreakIndices,
                baseFontSize: safeBaseFont,
                viewport: safeViewport,
                safeZone: configuration.safeZone,
                bounds: bounds
            )
        } else {
            effectiveAdjustment = SmartTextFitConfiguration.clampedAdjustment(configuration.adjustment)
        }

        return evaluate(
            adjustment: effectiveAdjustment,
            words: words,
            paragraphBreakIndices: paragraphBreakIndices,
            baseFontSize: safeBaseFont,
            viewport: safeViewport,
            safeZone: configuration.safeZone,
            bounds: bounds
        )
    }

    /// Computes the optimal adjustment in `[-1.0, +1.0]` for one-tap **Fit Text** or **Auto-Fit**.
    ///
    /// - When the script exceeds the camera safe zone, finds the smallest compression magnitude
    ///   (strictly exhausting line spacing -> paragraph spacing -> width/margins -> font size)
    ///   that fits the script inside the safe zone without dropping below readability floors.
    /// - When the script under-utilizes the safe zone (`fillRatio < 0.60`), finds the balanced
    ///   expansion that fills the optimal reading zone without overflowing the safe zone.
    static func computeOptimalFitAdjustment(
        script: String,
        baseFontSize: CGFloat,
        viewport: CGSize,
        safeZone: CameraSafeZone,
        bounds: SmartTextFitReadabilityBounds
    ) -> Double {
        let tokens = tokenizeForLayout(script)
        return computeOptimalFitAdjustment(
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFontSize,
            viewport: viewport,
            safeZone: safeZone,
            bounds: bounds
        )
    }

    static func computeOptimalFitAdjustment(
        words: [String],
        paragraphBreakIndices: Set<Int>,
        baseFontSize: CGFloat,
        viewport: CGSize,
        safeZone: CameraSafeZone,
        bounds: SmartTextFitReadabilityBounds
    ) -> Double {
        guard !words.isEmpty else { return 0.0 }
        let safeBaseFont = sanitizeFontSize(baseFontSize, bounds: bounds)
        let safeViewport = sanitizeViewport(viewport)
        let safeRect = safeZone.resolvedRect(in: safeViewport)
        // Early-exit cap during solver iterations keeps 50,000-word scripts O(visible lines).
        let solverCapHeight = max(120, safeRect.height * 1.15)

        let baseline = evaluate(
            adjustment: 0.0,
            words: words,
            paragraphBreakIndices: paragraphBreakIndices,
            baseFontSize: safeBaseFont,
            viewport: safeViewport,
            safeZone: safeZone,
            bounds: bounds,
            earlyExitHeight: solverCapHeight
        )

        // Case 1: Script overflows the camera safe zone -> compress in strict priority order.
        if baseline.fillRatio > fitCompressionMaxFill {
            let maxCompressed = evaluate(
                adjustment: -1.0,
                words: words,
                paragraphBreakIndices: paragraphBreakIndices,
                baseFontSize: safeBaseFont,
                viewport: safeViewport,
                safeZone: safeZone,
                bounds: bounds,
                earlyExitHeight: solverCapHeight
            )
            if maxCompressed.fillRatio > fitCompressionMaxFill {
                // Respect readability floor; never shrink beyond minFontSize.
                return -1.0
            }

            // Monotonic binary search for the adjustment closest to 0.0 that fits within safe zone.
            var low: Double = -1.0
            var high: Double = 0.0
            for _ in 0..<18 {
                let mid = (low + high) * 0.5
                let candidate = evaluate(
                    adjustment: mid,
                    words: words,
                    paragraphBreakIndices: paragraphBreakIndices,
                    baseFontSize: safeBaseFont,
                    viewport: safeViewport,
                    safeZone: safeZone,
                    bounds: bounds,
                    earlyExitHeight: solverCapHeight
                )
                if candidate.fillRatio <= fitCompressionMaxFill {
                    low = mid
                } else {
                    high = mid
                }
            }
            return roundToThreeDecimals(low)
        }

        // Case 2: Script occupies too little of the safe zone -> expand carefully within eye-contact zone.
        if baseline.fillRatio < fitExpansionTriggerFill {
            let stepCount = 50
            var bestAdjustment: Double = 0.0
            var bestDistance = abs(baseline.fillRatio - fitExpansionTargetFill)
            var lastFitting: Double = 0.0

            for step in 1...stepCount {
                let candidateAdj = Double(step) / Double(stepCount)
                let candidate = evaluate(
                    adjustment: candidateAdj,
                    words: words,
                    paragraphBreakIndices: paragraphBreakIndices,
                    baseFontSize: safeBaseFont,
                    viewport: safeViewport,
                    safeZone: safeZone,
                    bounds: bounds,
                    earlyExitHeight: solverCapHeight
                )

                if candidate.fillRatio <= fitExpansionCeilingFill {
                    lastFitting = candidateAdj
                    let distance = abs(candidate.fillRatio - fitExpansionTargetFill)
                    if distance < bestDistance {
                        bestDistance = distance
                        bestAdjustment = candidateAdj
                    }
                    if candidate.fillRatio >= fitExpansionTargetFill {
                        var lo = Double(step - 1) / Double(stepCount)
                        var hi = candidateAdj
                        for _ in 0..<10 {
                            let mid = (lo + hi) * 0.5
                            let res = evaluate(
                                adjustment: mid,
                                words: words,
                                paragraphBreakIndices: paragraphBreakIndices,
                                baseFontSize: safeBaseFont,
                                viewport: safeViewport,
                                safeZone: safeZone,
                                bounds: bounds,
                                earlyExitHeight: solverCapHeight
                            )
                            if res.fillRatio <= fitExpansionTargetFill {
                                lo = mid
                            } else {
                                hi = mid
                            }
                        }
                        return roundToThreeDecimals(lo)
                    }
                } else {
                    var lo = lastFitting
                    var hi = candidateAdj
                    for _ in 0..<10 {
                        let mid = (lo + hi) * 0.5
                        let res = evaluate(
                            adjustment: mid,
                            words: words,
                            paragraphBreakIndices: paragraphBreakIndices,
                            baseFontSize: safeBaseFont,
                            viewport: safeViewport,
                            safeZone: safeZone,
                            bounds: bounds,
                            earlyExitHeight: solverCapHeight
                        )
                        if res.fillRatio <= fitExpansionCeilingFill {
                            lo = mid
                        } else {
                            hi = mid
                        }
                    }
                    return roundToThreeDecimals(lo)
                }
            }
            return roundToThreeDecimals(bestAdjustment)
        }

        // Case 3: Already comfortably balanced inside the camera viewing zone.
        return 0.0
    }

    /// Evaluates exact staged layout parameters for a specific adjustment in `[-1.0, +1.0]`.
    static func evaluate(
        adjustment rawAdjustment: Double,
        words: [String],
        paragraphBreakIndices: Set<Int>,
        baseFontSize rawBaseFont: CGFloat,
        viewport rawViewport: CGSize,
        safeZone: CameraSafeZone,
        bounds: SmartTextFitReadabilityBounds,
        earlyExitHeight: CGFloat? = nil
    ) -> SmartTextFitResult {
        let adjustment = SmartTextFitConfiguration.clampedAdjustment(rawAdjustment)
        let baseFontSize = sanitizeFontSize(rawBaseFont, bounds: bounds)
        let viewport = sanitizeViewport(rawViewport)
        let safeRect = safeZone.resolvedRect(in: viewport)

        let magnitude = abs(adjustment)
        let isCompressing = adjustment < -0.0005
        let isExpanding = adjustment > 0.0005

        // Stage progress values in [0, 1] following strict optimization priority:
        // 1) Line spacing  2) Paragraph spacing  3) Width & margins  4) Font size
        let stage1 = bandProgress(magnitude, start: 0.0, end: lineSpacingBandEnd)
        let stage2 = bandProgress(magnitude, start: lineSpacingBandEnd, end: paragraphSpacingBandEnd)
        let stage3 = bandProgress(magnitude, start: paragraphSpacingBandEnd, end: marginsBandEnd)
        let stage4 = bandProgress(magnitude, start: marginsBandEnd, end: 1.0)

        var activeStages: [SmartTextFitStage] = []
        if stage1 > 0 { activeStages.append(.lineSpacing) }
        if stage2 > 0 { activeStages.append(.paragraphSpacing) }
        if stage3 > 0 { activeStages.append(.marginsAndWidth) }
        if stage4 > 0 { activeStages.append(.fontSize) }

        // 1. Line spacing multiplier
        let lineSpacingMultiplier: CGFloat
        if isCompressing {
            lineSpacingMultiplier = lerp(
                bounds.baseLineSpacingMultiplier,
                bounds.minLineSpacingMultiplier,
                t: CGFloat(stage1)
            )
        } else if isExpanding {
            lineSpacingMultiplier = lerp(
                bounds.baseLineSpacingMultiplier,
                bounds.maxLineSpacingMultiplier,
                t: CGFloat(stage1)
            )
        } else {
            lineSpacingMultiplier = bounds.baseLineSpacingMultiplier
        }

        // 2. Paragraph spacing ratio
        let paragraphSpacingRatio: CGFloat
        if isCompressing {
            paragraphSpacingRatio = lerp(
                bounds.baseParagraphSpacingRatio,
                bounds.minParagraphSpacingRatio,
                t: CGFloat(stage2)
            )
        } else if isExpanding {
            paragraphSpacingRatio = lerp(
                bounds.baseParagraphSpacingRatio,
                bounds.maxParagraphSpacingRatio,
                t: CGFloat(stage2)
            )
        } else {
            paragraphSpacingRatio = bounds.baseParagraphSpacingRatio
        }

        // 3. Text width & inner margins (strictly inside safeRect)
        // Both compression (fit more words per line) and expansion (use more of the lens zone)
        // relax inner margins inside the safe zone while NEVER crossing outside safeRect.
        let innerMarginRatio: CGFloat
        if isCompressing || isExpanding {
            innerMarginRatio = lerp(
                bounds.baseInnerMarginRatio,
                bounds.minInnerMarginRatio,
                t: CGFloat(stage3)
            )
        } else {
            innerMarginRatio = bounds.baseInnerMarginRatio
        }

        // 4. Font size (last resort only!)
        let fontSize: CGFloat
        if isCompressing {
            let targetMin = min(baseFontSize, bounds.minFontSize)
            fontSize = max(bounds.minFontSize, lerp(baseFontSize, targetMin, t: CGFloat(stage4)))
        } else if isExpanding {
            let targetMax = max(baseFontSize, bounds.maxFontSize)
            fontSize = min(bounds.maxFontSize, lerp(baseFontSize, targetMax, t: CGFloat(stage4)))
        } else {
            fontSize = baseFontSize
        }

        let innerMargin = max(0, min(safeRect.width * 0.25, safeRect.width * innerMarginRatio))
        let textColumnWidth = max(24, safeRect.width - innerMargin * 2)
        // Total horizontal inset from each side of the full viewport so text stays inside safeRect
        let horizontalInset = max(0, (viewport.width - textColumnWidth) * 0.5)

        // Approximate intrinsic font height (~1.18em) so extra line spacing maps cleanly to
        // SwiftUI VStack spacing / NSParagraphStyle.lineSpacing.
        let intrinsicLineHeight = fontSize * 1.18
        let totalLineHeight = fontSize * lineSpacingMultiplier
        let extraLineSpacing = max(0, totalLineHeight - intrinsicLineHeight)
        let paragraphSpacing = max(0, fontSize * paragraphSpacingRatio)

        // Cap scanning at 10x safeRect height (matching the 999% display cap) so 50k-word
        // scripts resolve in O(visible lines) rather than scanning every word.
        let scanCapHeight = earlyExitHeight ?? max(200, safeRect.height * 10.0)
        let (lineCount, paragraphBreaksUsed) = estimateLineCount(
            words: words,
            paragraphBreakIndices: paragraphBreakIndices,
            fontSize: fontSize,
            columnWidth: textColumnWidth,
            lineHeight: totalLineHeight,
            paragraphSpacing: paragraphSpacing,
            maxHeight: scanCapHeight
        )

        let estimatedContentHeight: CGFloat
        if lineCount == 0 {
            estimatedContentHeight = 0
        } else {
            estimatedContentHeight = CGFloat(lineCount) * totalLineHeight
                + CGFloat(paragraphBreaksUsed) * paragraphSpacing
        }

        let fillRatio = safeRect.height > 0 ? Double(estimatedContentHeight / safeRect.height) : 0
        let fitsInSafeZone = estimatedContentHeight <= safeRect.height * CGFloat(fitCompressionMaxFill)
        let reachedFloor = isCompressing && stage4 >= 0.999 && fontSize <= bounds.minFontSize + 0.05
        let reachedCeiling = isExpanding && stage4 >= 0.999 && fontSize >= bounds.maxFontSize - 0.05

        return SmartTextFitResult(
            fontSize: fontSize,
            baseFontSize: baseFontSize,
            lineSpacingMultiplier: lineSpacingMultiplier,
            extraLineSpacing: extraLineSpacing,
            paragraphSpacing: paragraphSpacing,
            horizontalInset: horizontalInset,
            innerMargin: innerMargin,
            textColumnWidth: textColumnWidth,
            safeZoneRect: safeRect,
            estimatedContentHeight: estimatedContentHeight,
            estimatedLineCount: lineCount,
            fitsInSafeZone: fitsInSafeZone,
            fillRatio: fillRatio,
            effectiveAdjustment: adjustment,
            activeStages: activeStages,
            reachedReadabilityFloor: reachedFloor,
            reachedReadabilityCeiling: reachedCeiling
        )
    }

    // MARK: - Deterministic Cross-Platform Text Measurement

    nonisolated struct LayoutTokens: Equatable, Sendable {
        let words: [String]
        let paragraphBreakIndices: Set<Int>
    }

    /// Tokenizes raw script text into words and paragraph break indices without altering any text content.
    static func tokenizeForLayout(_ script: String) -> LayoutTokens {
        let normalized = script
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)

        var words: [String] = []
        var breaks = Set<Int>()
        var hasContent = false
        var hasPendingBreak = false

        for (index, rawLine) in lines.enumerated() {
            let lineWords = splitPromptTextIntoWords(String(rawLine))
            if !lineWords.isEmpty {
                if hasContent && hasPendingBreak {
                    breaks.insert(words.count)
                }
                words.append(contentsOf: lineWords)
                hasContent = true
                hasPendingBreak = false
            }
            if index < lines.count - 1, hasContent {
                hasPendingBreak = true
            }
        }
        return LayoutTokens(words: words, paragraphBreakIndices: breaks)
    }

    /// Estimates wrapped line count and active paragraph breaks for a given font size and column width.
    /// Exits early as soon as cumulative height exceeds `maxHeight`, ensuring O(visible lines)
    /// performance even on 50,000-word scripts.
    static func estimateLineCount(
        words: [String],
        paragraphBreakIndices: Set<Int>,
        fontSize: CGFloat,
        columnWidth: CGFloat,
        lineHeight: CGFloat = 0,
        paragraphSpacing: CGFloat = 0,
        maxHeight: CGFloat? = nil
    ) -> (lines: Int, paragraphBreaks: Int) {
        guard !words.isEmpty else { return (0, 0) }
        let safeWidth = max(24, columnWidth)
        let safeFont = max(1, fontSize)
        let spaceWidth = safeFont * 0.30
        let checkHeightCap = maxHeight != nil && lineHeight > 0
        let heightCap = maxHeight ?? .greatestFiniteMagnitude

        var lineCount = 1
        var currentLineWidth: CGFloat = 0
        var paragraphBreaksCount = 0

        for (index, word) in words.enumerated() {
            if index > 0, paragraphBreakIndices.contains(index), currentLineWidth > 0 {
                lineCount += 1
                paragraphBreaksCount += 1
                currentLineWidth = 0
            }

            let wordWidth = estimatedWordWidth(word, fontSize: safeFont)
            if currentLineWidth == 0 {
                if wordWidth > safeWidth {
                    let extraLines = Int(ceil(wordWidth / safeWidth)) - 1
                    lineCount += max(0, extraLines)
                    let remainder = wordWidth.truncatingRemainder(dividingBy: safeWidth)
                    currentLineWidth = remainder > 0 ? remainder : safeWidth
                } else {
                    currentLineWidth = wordWidth
                }
            } else if currentLineWidth + spaceWidth + wordWidth > safeWidth {
                lineCount += 1
                if wordWidth > safeWidth {
                    let extraLines = Int(ceil(wordWidth / safeWidth)) - 1
                    lineCount += max(0, extraLines)
                    let remainder = wordWidth.truncatingRemainder(dividingBy: safeWidth)
                    currentLineWidth = remainder > 0 ? remainder : safeWidth
                } else {
                    currentLineWidth = wordWidth
                }
            } else {
                currentLineWidth += spaceWidth + wordWidth
            }

            if checkHeightCap {
                let currentHeight = CGFloat(lineCount) * lineHeight
                    + CGFloat(paragraphBreaksCount) * paragraphSpacing
                if currentHeight > heightCap {
                    return (lineCount, paragraphBreaksCount)
                }
            }
        }

        return (lineCount, paragraphBreaksCount)
    }

    private static func estimatedWordWidth(_ word: String, fontSize: CGFloat) -> CGFloat {
        var emUnits: CGFloat = 0
        for scalar in word.unicodeScalars {
            if scalar.isPromptCJK {
                emUnits += 1.04
            } else if scalar == "i" || scalar == "l" || scalar == "I" || scalar == "1"
                || scalar == "." || scalar == "," || scalar == ":" || scalar == ";" || scalar == "!" {
                emUnits += 0.34
            } else if scalar == "m" || scalar == "w" || scalar == "M" || scalar == "W" {
                emUnits += 0.88
            } else if scalar.value >= 0x41 && scalar.value <= 0x5A {
                emUnits += 0.72
            } else {
                emUnits += 0.60
            }
        }
        return max(fontSize * 0.32, emUnits * fontSize)
    }

    // MARK: - Math Helpers

    private static func bandProgress(_ magnitude: Double, start: Double, end: Double) -> Double {
        guard end > start, magnitude > start else { return 0 }
        return min(1.0, max(0.0, (magnitude - start) / (end - start)))
    }

    private static func lerp(_ a: CGFloat, _ b: CGFloat, t: CGFloat) -> CGFloat {
        a + (b - a) * min(1, max(0, t))
    }

    private static func sanitizeFontSize(_ value: CGFloat, bounds: SmartTextFitReadabilityBounds) -> CGFloat {
        guard value.isFinite, value > 0 else { return bounds.minFontSize }
        return min(max(value, bounds.minFontSize), bounds.maxFontSize)
    }

    private static func sanitizeViewport(_ size: CGSize) -> CGSize {
        let w = size.width.isFinite && size.width > 1 ? size.width : 340
        let h = size.height.isFinite && size.height > 1 ? size.height : 150
        return CGSize(width: w, height: h)
    }

    /// Floors to 3 decimals (more negative on compression, smaller on expansion)
    /// so rounding never crosses back over a discrete line-wrap threshold.
    private static func roundToThreeDecimals(_ value: Double) -> Double {
        SmartTextFitConfiguration.clampedAdjustment(floor(value * 1000.0) / 1000.0)
    }
}

// MARK: - Main-Actor Memoization Cache for 60Hz Live Overlays

/// Keeps live teleprompter SwiftUI `body` redraws (driven by 20-60Hz scroll ticks,
/// speech updates, and audio waveform levels) strictly O(1) when layout inputs
/// haven't changed.
@MainActor
enum SmartTextFitCache {
    private struct CacheKey: Hashable {
        let wordCount: Int
        let firstWord: String
        let lastWord: String
        let paragraphBreakCount: Int
        let baseFontDeciPt: Int
        let viewportW: Int
        let viewportH: Int
        let configuration: SmartTextFitConfiguration
        let bounds: SmartTextFitReadabilityBounds
    }

    private struct TokenCacheKey: Hashable {
        let length: Int
        let prefix: String
        let suffix: String
    }

    private static let maxResultEntries = 16
    private static let maxTokenEntries = 8
    private static var entries: [CacheKey: SmartTextFitResult] = [:]
    private static var tokenEntries: [TokenCacheKey: SmartTextFitEngine.LayoutTokens] = [:]

    static func resolve(
        words: [String],
        paragraphBreakIndices: Set<Int>,
        baseFontSize: CGFloat,
        viewport: CGSize,
        configuration: SmartTextFitConfiguration,
        bounds: SmartTextFitReadabilityBounds
    ) -> SmartTextFitResult {
        let key = CacheKey(
            wordCount: words.count,
            firstWord: words.first ?? "",
            lastWord: words.last ?? "",
            paragraphBreakCount: paragraphBreakIndices.count,
            baseFontDeciPt: Int(((baseFontSize.isFinite ? baseFontSize : 0) * 10).rounded()),
            viewportW: Int((viewport.width.isFinite ? viewport.width : 0).rounded()),
            viewportH: Int((viewport.height.isFinite ? viewport.height : 0).rounded()),
            configuration: configuration,
            bounds: bounds
        )
        if let cached = entries[key] {
            return cached
        }
        let result = SmartTextFitEngine.resolve(
            words: words,
            paragraphBreakIndices: paragraphBreakIndices,
            baseFontSize: baseFontSize,
            viewport: viewport,
            configuration: configuration,
            bounds: bounds
        )
        if entries.count >= maxResultEntries {
            entries.removeAll(keepingCapacity: true)
        }
        entries[key] = result
        return result
    }

    static func resolve(
        script: String,
        baseFontSize: CGFloat,
        viewport: CGSize,
        configuration: SmartTextFitConfiguration,
        bounds: SmartTextFitReadabilityBounds
    ) -> SmartTextFitResult {
        let tokenKey = TokenCacheKey(
            length: script.utf16.count,
            prefix: String(script.prefix(64)),
            suffix: String(script.suffix(64))
        )
        let tokens: SmartTextFitEngine.LayoutTokens
        if let cached = tokenEntries[tokenKey] {
            tokens = cached
        } else {
            tokens = SmartTextFitEngine.tokenizeForLayout(script)
            if tokenEntries.count >= maxTokenEntries {
                tokenEntries.removeAll(keepingCapacity: true)
            }
            tokenEntries[tokenKey] = tokens
        }
        return resolve(
            words: tokens.words,
            paragraphBreakIndices: tokens.paragraphBreakIndices,
            baseFontSize: baseFontSize,
            viewport: viewport,
            configuration: configuration,
            bounds: bounds
        )
    }
}

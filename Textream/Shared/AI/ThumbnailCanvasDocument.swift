//
//  ThumbnailCanvasDocument.swift
//  Dante for Creators
//
//  Non-destructive hybrid AI + native CoreGraphics/CoreImage/Vision layered thumbnail canvas
//  for Dante Thumbnail Studio Pro (Phase 3, macOS + iOS/iPadOS parity).
//  Zero AppKit/UIKit/SwiftUI imports; Swift 5.9 / Swift 5 / Swift 6 `Sendable` clean.
//

import Foundation
#if canImport(CoreFoundation)
import CoreFoundation
#endif
#if canImport(CoreGraphics)
import CoreGraphics
#endif
#if canImport(CoreText)
import CoreText
#endif
#if canImport(CoreImage)
import CoreImage
#endif
#if canImport(CoreVideo)
import CoreVideo
#endif
#if canImport(ImageIO)
import ImageIO
#endif
#if canImport(Vision)
import Vision
#endif
#if canImport(UniformTypeIdentifiers)
import UniformTypeIdentifiers
#endif

// MARK: - Presets, Modes & Non-Destructive Models

nonisolated enum ThumbnailAspectPreset: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case youtube16x9
    case shorts9x16
    case feed4x5
    case podcast1x1

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .youtube16x9: return "16:9 YouTube"
        case .shorts9x16:  return "9:16 Shorts / Reels"
        case .feed4x5:     return "4:5 Feed"
        case .podcast1x1:  return "1:1 Podcast"
        }
    }

    nonisolated var geminiAspectRatio: String {
        switch self {
        case .youtube16x9: return "16:9"
        case .shorts9x16:  return "9:16"
        case .feed4x5:     return "3:4"
        case .podcast1x1:  return "1:1"
        }
    }

    nonisolated var pixelWidth: Int {
        switch self {
        case .youtube16x9: return 1280
        case .shorts9x16:  return 1080
        case .feed4x5:     return 1080
        case .podcast1x1:  return 1080
        }
    }

    nonisolated var pixelHeight: Int {
        switch self {
        case .youtube16x9: return 720
        case .shorts9x16:  return 1920
        case .feed4x5:     return 1350
        case .podcast1x1:  return 1080
        }
    }

    nonisolated var aspectRatio: Double {
        Double(pixelWidth) / Double(pixelHeight)
    }
}

nonisolated enum ThumbnailBlendMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case normal
    case screen
    case overlay
    case multiply
    case add

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .normal:   return "Normal"
        case .screen:   return "Screen"
        case .overlay:  return "Overlay"
        case .multiply: return "Multiply"
        case .add:      return "Add (Glow)"
        }
    }
}

nonisolated enum ThumbnailColorLUTPreset: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case none
    case cleanTech
    case cinemaTealOrange
    case highEnergyPop
    case noirDoc
    case warmStudio

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .none:             return "Natural"
        case .cleanTech:        return "Clean Tech"
        case .cinemaTealOrange: return "Cinema Teal & Orange"
        case .highEnergyPop:    return "High-Energy Pop"
        case .noirDoc:          return "Noir Documentary"
        case .warmStudio:       return "Warm Studio"
        }
    }
}

nonisolated enum ThumbnailDiagnosticMode: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case none
    case safeZones
    case squintBlur
    case protanopia
    case deuteranopia
    case monochrome
    case gazeHeatmap

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .none:         return "Clean"
        case .safeZones:    return "Safe Zones"
        case .squintBlur:   return "Squint Test (6px)"
        case .protanopia:   return "Protanopia"
        case .deuteranopia: return "Deuteranopia"
        case .monochrome:   return "Luminance Mono"
        case .gazeHeatmap:  return "Gaze Heatmap"
        }
    }
}

nonisolated enum ThumbnailPreviewSurface: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case studioCanvas
    case youtubeDesktopHome
    case youtubeMobile168
    case youtubeSearch
    case livingRoomTV
    case shortsShelf
    case beforeAfterSplit

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .studioCanvas:       return "Studio Canvas"
        case .youtubeDesktopHome: return "YT Desktop Home"
        case .youtubeMobile168:   return "Mobile 168px"
        case .youtubeSearch:      return "YT Search"
        case .livingRoomTV:       return "TV 10-Foot"
        case .shortsShelf:        return "Shorts 9:16"
        case .beforeAfterSplit:   return "Before / After"
        }
    }
}

// MARK: - Color Grading, Relighting & AI Recipe Models

nonisolated struct ThumbnailColorGrade: Codable, Equatable, Hashable, Sendable {
    var exposure: Double = 0.0             // -1.0 ... +1.0
    var contrast: Double = 1.04            //  0.5 ... 1.6
    var saturation: Double = 1.06          //  0.0 ... 1.8
    var clarity: Double = 0.15             //  0.0 ... 1.0
    var backgroundBokeh: Double = 0.0      //  0.0 ... 1.0
    var vignette: Double = 0.22            //  0.0 ... 1.0
    var leftRimHex: String = "#38BDF8"
    var leftRimIntensity: Double = 0.28    //  0.0 ... 1.0
    var rightRimHex: String = "#F59E0B"
    var rightRimIntensity: Double = 0.22   //  0.0 ... 1.0
    var lutPreset: ThumbnailColorLUTPreset = .cleanTech

    nonisolated static let neutral = ThumbnailColorGrade(
        exposure: 0.0,
        contrast: 1.0,
        saturation: 1.0,
        clarity: 0.0,
        backgroundBokeh: 0.0,
        vignette: 0.0,
        leftRimHex: "#38BDF8",
        leftRimIntensity: 0.0,
        rightRimHex: "#F59E0B",
        rightRimIntensity: 0.0,
        lutPreset: .none
    )
}

nonisolated struct ThumbnailPromptRecipe: Codable, Equatable, Hashable, Sendable {
    var cameraLens: String = "50mm Portrait"
    var lightingRig: String = "Dual-Tone Neon"
    var artStyle: String = "Hyper-Real Photo"
    var negativePrompt: String = "blurry face, extra fingers, watermark, low contrast, illegible small text"
    var thinkingLevel: String = "medium"
    var seedLock: Int? = nil

    nonisolated static let cameraLenses = [
        "24mm Wide Editorial", "35mm Documentary", "50mm Portrait", "85mm Shallow DOF"
    ]
    nonisolated static let lightingRigs = [
        "Dual-Tone Neon", "Softbox Clean Studio", "Chiaroscuro Dramatic", "Daylight Window"
    ]
    nonisolated static let artStyles = [
        "Hyper-Real Photo", "Clean Tech Editorial", "3D Product Render", "Bold Graphic Collage"
    ]

    nonisolated func renderedDirective() -> String {
        let lens = ScriptPackaging.sanitizeSingleLine(cameraLens, maxCharacters: 48, maxUTF8Bytes: 128)
        let rig = ScriptPackaging.sanitizeSingleLine(lightingRig, maxCharacters: 48, maxUTF8Bytes: 128)
        let style = ScriptPackaging.sanitizeSingleLine(artStyle, maxCharacters: 48, maxUTF8Bytes: 128)
        let neg = ScriptPackaging.sanitizeSingleLine(negativePrompt, maxCharacters: 280, maxUTF8Bytes: 768)
        var parts = [
            "Camera: \(lens).",
            "Lighting: \(rig).",
            "Visual style: \(style)."
        ]
        if !neg.isEmpty {
            parts.append("Avoid: \(neg).")
        }
        return parts.joined(separator: " ")
    }
}

// MARK: - Layer Stack Models

nonisolated enum ThumbnailLayerKind: String, CaseIterable, Codable, Hashable, Sendable {
    case background
    case subjectCutout
    case prop
    case text
    case callout
    case logo
}

nonisolated enum ThumbnailCalloutKind: String, CaseIterable, Codable, Identifiable, Hashable, Sendable {
    case badgePill
    case highlightRing
    case arrowPointer

    nonisolated var id: String { rawValue }

    nonisolated var displayName: String {
        switch self {
        case .badgePill:     return "Badge Pill"
        case .highlightRing: return "Highlight Ring"
        case .arrowPointer:  return "Arrow Callout"
        }
    }
}

nonisolated struct ThumbnailTextStyle: Codable, Equatable, Hashable, Sendable {
    var fontName: String = "HelveticaNeue-CondensedBlack"
    /// Font height as fraction of canvas height (`0.06...0.30`).
    var fontSizeRatio: Double = 0.145
    var fillHex: String = "#FFFFFF"
    var gradientEndHex: String? = "#E2E8F0"
    var strokeHex: String = "#090D16"
    var strokeWidth: Double = 6.0
    var shadowHex: String = "#000000"
    var shadowOffsetY: Double = 8.0
    var backdropHex: String? = nil
    var uppercase: Bool = true
    /// Places text cleanly behind the Apple Vision foreground cutout layer.
    var behindSubjectDepthMask: Bool = false
}

nonisolated struct ThumbnailLayer: Identifiable, Codable, Equatable, Hashable, Sendable {
    let id: UUID
    var name: String
    var kind: ThumbnailLayerKind
    var isVisible: Bool = true
    var isLocked: Bool = false
    var opacity: Double = 1.0
    var blendMode: ThumbnailBlendMode = .normal
    /// Normalized center position (`0...1`) and box size (`0.05...1.0`).
    var normalizedX: Double = 0.5
    var normalizedY: Double = 0.5
    var normalizedWidth: Double = 0.8
    var normalizedHeight: Double = 0.25
    var rotationDegrees: Double = 0.0
    var isFlippedHorizontally: Bool = false
    /// Optional asset ID in `ScriptThumbnailStore` (for cutouts, props, or logos).
    var assetID: String? = nil
    var text: String = ""
    var textStyle: ThumbnailTextStyle = ThumbnailTextStyle()
    var calloutKind: ThumbnailCalloutKind = .badgePill
    var accentHex: String = "#FACC15"

    nonisolated static func defaultHeadlineLayer(text: String) -> ThumbnailLayer {
        ThumbnailLayer(
            id: UUID(),
            name: "Headline",
            kind: .text,
            normalizedX: 0.34,
            normalizedY: 0.36,
            normalizedWidth: 0.58,
            normalizedHeight: 0.28,
            text: text,
            textStyle: ThumbnailTextStyle()
        )
    }

    nonisolated static func defaultBadgeLayer(text: String = "NEW") -> ThumbnailLayer {
        ThumbnailLayer(
            id: UUID(),
            name: "Badge",
            kind: .callout,
            normalizedX: 0.16,
            normalizedY: 0.15,
            normalizedWidth: 0.18,
            normalizedHeight: 0.10,
            text: text,
            calloutKind: .badgePill,
            accentHex: "#EF4444"
        )
    }
}

nonisolated struct ThumbnailCanvasDocument: Codable, Equatable, Sendable {
    var aspectPreset: ThumbnailAspectPreset = .youtube16x9
    var layers: [ThumbnailLayer] = []
    var colorGrade: ThumbnailColorGrade = ThumbnailColorGrade()
    var promptRecipe: ThumbnailPromptRecipe = ThumbnailPromptRecipe()
    var diagnosticMode: ThumbnailDiagnosticMode = .none

    nonisolated init(
        aspectPreset: ThumbnailAspectPreset = .youtube16x9,
        layers: [ThumbnailLayer] = [],
        colorGrade: ThumbnailColorGrade = ThumbnailColorGrade(),
        promptRecipe: ThumbnailPromptRecipe = ThumbnailPromptRecipe(),
        diagnosticMode: ThumbnailDiagnosticMode = .none
    ) {
        self.aspectPreset = aspectPreset
        self.layers = layers
        self.colorGrade = colorGrade
        self.promptRecipe = promptRecipe
        self.diagnosticMode = diagnosticMode
    }

    /// Applies an instant zero-cost deterministic fix from the 5-Pillar Thumbnail Evaluator.
    mutating func applyOneClickFix(_ fix: ThumbnailFixSuggestion) {
        switch fix.actionType {
        case .boostTextContrast:
            for idx in layers.indices where layers[idx].kind == .text {
                layers[idx].textStyle.fillHex = "#FFFFFF"
                layers[idx].textStyle.gradientEndHex = nil
                layers[idx].textStyle.backdropHex = "#0B1120"
            }
        case .addTextStrokeAndShadow:
            for idx in layers.indices where layers[idx].kind == .text {
                layers[idx].textStyle.strokeHex = "#090D16"
                layers[idx].textStyle.strokeWidth = max(8.0, layers[idx].textStyle.strokeWidth + 3.0)
                layers[idx].textStyle.shadowOffsetY = max(10.0, layers[idx].textStyle.shadowOffsetY)
            }
        case .nudgeClearOfDurationBadge:
            // Keep all text/callout layers out of YouTube's bottom-right timestamp safe zone (x > 0.72, y > 0.76).
            for idx in layers.indices where layers[idx].kind == .text || layers[idx].kind == .callout {
                if layers[idx].normalizedX > 0.65 && layers[idx].normalizedY > 0.70 {
                    layers[idx].normalizedY = 0.56
                }
            }
        case .boostRimLightAndClarity:
            colorGrade.leftRimIntensity = min(1.0, max(0.45, colorGrade.leftRimIntensity + 0.22))
            colorGrade.rightRimIntensity = min(1.0, max(0.35, colorGrade.rightRimIntensity + 0.18))
            colorGrade.clarity = min(1.0, max(0.35, colorGrade.clarity + 0.20))
            colorGrade.contrast = min(1.35, max(1.12, colorGrade.contrast + 0.08))
        case .softenBackgroundBokeh:
            colorGrade.backgroundBokeh = min(1.0, max(0.40, colorGrade.backgroundBokeh + 0.30))
            colorGrade.vignette = min(0.85, max(0.32, colorGrade.vignette + 0.15))
        case .refineWithGeminiPrompt:
            break
        }
    }

    /// Generates a concise spatial blocking summary describing layer placements for layout-locked AI rendering.
    nonisolated func spatialBlockingPromptSummary() -> String {
        let visible = layers.filter(\.isVisible)
        guard !visible.isEmpty else { return "" }
        let items = visible.prefix(8).map { layer -> String in
            let horiz = layer.normalizedX < 0.36 ? "left" : (layer.normalizedX > 0.64 ? "right" : "center")
            let vert = layer.normalizedY < 0.36 ? "top" : (layer.normalizedY > 0.64 ? "bottom" : "middle")
            let detail = layer.text.isEmpty ? layer.name : "\"\(ScriptPackaging.sanitizeSingleLine(layer.text, maxCharacters: 48, maxUTF8Bytes: 128))\""
            return "- \(layer.kind.rawValue) (\(detail)) positioned at \(vert)-\(horiz) (x:\(Int(layer.normalizedX * 100))%, y:\(Int(layer.normalizedY * 100))%)"
        }
        return "Respect this exact canvas blocking layout:\n" + items.joined(separator: "\n")
    }
}

// MARK: - Deterministic WCAG Contrast & Hex Color Utilities

nonisolated enum ThumbnailColorMath {
    nonisolated static func rgbComponents(from hex: String) -> (r: Double, g: Double, b: Double) {
        let stripped = hex.trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: "#", with: "")
        guard stripped.count == 6, let value = UInt32(stripped, radix: 16) else {
            return (1.0, 1.0, 1.0)
        }
        let r = Double((value >> 16) & 0xFF) / 255.0
        let g = Double((value >> 8) & 0xFF) / 255.0
        let b = Double(value & 0xFF) / 255.0
        return (r, g, b)
    }

    nonisolated static func relativeLuminance(hex: String) -> Double {
        let (r, g, b) = rgbComponents(from: hex)
        func linearize(_ c: Double) -> Double {
            c <= 0.04045 ? c / 12.92 : pow((c + 0.055) / 1.055, 2.4)
        }
        return 0.2126 * linearize(r) + 0.7152 * linearize(g) + 0.0722 * linearize(b)
    }

    nonisolated static func wcagContrastRatio(foregroundHex: String, backgroundHex: String) -> Double {
        let l1 = relativeLuminance(hex: foregroundHex)
        let l2 = relativeLuminance(hex: backgroundHex)
        let lighter = max(l1, l2)
        let darker = min(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}

// MARK: - Native CoreGraphics / CoreImage / Apple Vision Renderer

nonisolated enum ThumbnailCanvasRenderer {
    static let maxYouTubeExportBytes = 2 * 1024 * 1024 // 2 MB YouTube thumbnail limit

    #if canImport(CoreGraphics) && canImport(CoreImage) && canImport(ImageIO)
    /// Composites the base image, color grade, dual-tone rim lighting, text-behind-subject,
    /// Vision cutout, foreground text/callouts, and diagnostic simulation into a `< 2 MB` sRGB JPEG.
    nonisolated static func renderCompositeJPEG(
        document: ThumbnailCanvasDocument,
        baseImageData: Data?,
        subjectCutoutPNGData: Data? = nil,
        maxDimension: Int? = nil,
        maxBytes: Int = maxYouTubeExportBytes
    ) throws -> Data {
        let ciContext = CIContext(options: [.useSoftwareRenderer: false])
        let baseW = document.aspectPreset.pixelWidth
        let baseH = document.aspectPreset.pixelHeight
        let targetW: Int
        let targetH: Int
        if let maxDimension, maxDimension > 0 {
            let scale = min(1.0, Double(maxDimension) / Double(max(baseW, baseH)))
            targetW = max(16, Int((Double(baseW) * scale).rounded()))
            targetH = max(16, Int((Double(baseH) * scale).rounded()))
        } else {
            targetW = baseW
            targetH = baseH
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: targetW,
            height: targetH,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ScriptThumbnailError.decodeFailed
        }

        let canvasRect = CGRect(x: 0, y: 0, width: targetW, height: targetH)
        ctx.setFillColor(CGColor(colorSpace: colorSpace, components: [0.06, 0.09, 0.16, 1.0]) ?? CGColor(gray: 0.08, alpha: 1.0))
        ctx.fill(canvasRect)

        // 1. Base background + CoreImage grade / bokeh / LUT / dual-tone rim light
        if let baseImageData, let baseCG = decodeCGImage(from: baseImageData) {
            let graded = applyColorGradeAndDiagnostics(
                to: baseCG,
                grade: document.colorGrade,
                diagnosticMode: .none,
                targetSize: canvasRect.size,
                ciContext: ciContext
            ) ?? baseCG
            drawAspectFill(graded, in: canvasRect, context: ctx)
        }

        // 2. Dual-Tone Split Rim-Light radial gradients (Left + Right edges)
        drawDualToneRimLight(grade: document.colorGrade, in: canvasRect, context: ctx, colorSpace: colorSpace)

        // 3. Text layers placed BEHIND subject cutout
        for layer in document.layers where layer.isVisible && layer.kind == .text && layer.textStyle.behindSubjectDepthMask {
            drawTextLayer(layer, in: canvasRect, context: ctx, colorSpace: colorSpace)
        }

        // 4. Optional Apple Vision foreground subject cutout layer (transparent PNG)
        if let subjectCutoutPNGData, let cutoutCG = decodeCGImage(from: subjectCutoutPNGData) {
            drawAspectFill(cutoutCG, in: canvasRect, context: ctx)
        }

        // 5. Foreground text & callout layers
        for layer in document.layers where layer.isVisible {
            if layer.kind == .text && !layer.textStyle.behindSubjectDepthMask {
                drawTextLayer(layer, in: canvasRect, context: ctx, colorSpace: colorSpace)
            } else if layer.kind == .callout {
                drawCalloutLayer(layer, in: canvasRect, context: ctx, colorSpace: colorSpace)
            }
        }

        guard var compositeImage = ctx.makeImage() else {
            throw ScriptThumbnailError.decodeFailed
        }

        // 6. Optional whole-canvas diagnostic simulation (Squint blur / Colorblindness)
        if document.diagnosticMode == .squintBlur
            || document.diagnosticMode == .protanopia
            || document.diagnosticMode == .deuteranopia
            || document.diagnosticMode == .monochrome {
            if let simulated = applyColorGradeAndDiagnostics(
                to: compositeImage,
                grade: .neutral,
                diagnosticMode: document.diagnosticMode,
                targetSize: canvasRect.size,
                ciContext: ciContext
            ) {
                compositeImage = simulated
            }
        }

        return try encodeBoundedJPEG(compositeImage, maxBytes: maxBytes)
    }

    /// Renders a crisp 168×94px mobile YouTube feed thumbnail used by the 5-Pillar Evaluator.
    nonisolated static func renderMobile168pxJPEG(
        document: ThumbnailCanvasDocument,
        baseImageData: Data?,
        subjectCutoutPNGData: Data? = nil
    ) throws -> Data {
        try renderCompositeJPEG(
            document: document,
            baseImageData: baseImageData,
            subjectCutoutPNGData: subjectCutoutPNGData,
            maxDimension: 168,
            maxBytes: 128 * 1024
        )
    }

    /// On-device Apple Vision 1-click foreground subject cutout (returns transparent PNG data).
    nonisolated static func extractForegroundCutoutPNG(from imageData: Data) throws -> Data {
        guard let cgImage = decodeCGImage(from: imageData) else {
            throw ScriptThumbnailError.decodeFailed
        }
        #if canImport(Vision)
        if #available(macOS 14.0, iOS 17.0, *) {
            let request = VNGenerateForegroundInstanceMaskRequest()
            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])
            guard let observation = request.results?.first else {
                throw ScriptThumbnailError.decodeFailed
            }
            let maskedBuffer = try observation.generateMaskedImage(
                ofInstances: observation.allInstances,
                from: handler,
                croppedToInstancesExtent: false
            )
            let ciMasked = CIImage(cvPixelBuffer: maskedBuffer)
            let ciContext = CIContext(options: [.useSoftwareRenderer: false])
            guard let outCG = ciContext.createCGImage(ciMasked, from: ciMasked.extent) else {
                throw ScriptThumbnailError.decodeFailed
            }
            return try encodePNG(outCG)
        }
        #endif
        throw GeminiAPIError.invalidConfiguration("Foreground subject cutout requires macOS 14+ or iOS 17+ with Apple Vision.")
    }

    /// Local Apple Vision attention saliency hotspots for Gaze Heatmap overlay.
    nonisolated static func computeLocalAttentionHotspots(from imageData: Data) -> [ThumbnailGazeHotspot] {
        guard let cgImage = decodeCGImage(from: imageData) else { return [] }
        #if canImport(Vision)
        let request = VNGenerateAttentionBasedSaliencyImageRequest()
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        guard (try? handler.perform([request])) != nil,
              let observation = request.results?.first,
              let objects = observation.salientObjects else {
            return []
        }
        return objects.prefix(4).enumerated().map { idx, rectObs in
            let box = rectObs.boundingBox
            let cx = Double(box.midX)
            let cy = 1.0 - Double(box.midY) // Flip Vision bottom-left origin to UI top-left
            return ThumbnailGazeHotspot(
                order: idx + 1,
                label: "Focus #\(idx + 1)",
                normalizedX: cx,
                normalizedY: cy,
                weight: max(0.35, 1.0 - Double(idx) * 0.18)
            )
        }
        #else
        return []
        #endif
    }

    // MARK: - CoreGraphics / CoreImage Helpers

    private nonisolated static let maxDecodeDimension = 16_384
    private nonisolated static let maxDecodePixels = 100_000_000

    private nonisolated static func makeSRGBColor(
        r: Double,
        g: Double,
        b: Double,
        alpha: Double,
        colorSpace: CGColorSpace
    ) -> CGColor {
        let components: [CGFloat] = [CGFloat(r), CGFloat(g), CGFloat(b), CGFloat(alpha)]
        return CGColor(colorSpace: colorSpace, components: components) ?? CGColor(gray: 0.5, alpha: CGFloat(alpha))
    }

    private nonisolated static func decodeCGImage(from data: Data) -> CGImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        guard let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0,
              height > 0,
              width <= maxDecodeDimension,
              height <= maxDecodeDimension,
              Int64(width) * Int64(height) <= Int64(maxDecodePixels) else {
            return nil
        }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private nonisolated static func drawAspectFill(_ image: CGImage, in rect: CGRect, context: CGContext) {
        let imgW = Double(image.width)
        let imgH = Double(image.height)
        guard imgW > 0, imgH > 0 else { return }
        let scale = max(Double(rect.width) / imgW, Double(rect.height) / imgH)
        let drawW = imgW * scale
        let drawH = imgH * scale
        let originX = (Double(rect.width) - drawW) * 0.5
        let originY = (Double(rect.height) - drawH) * 0.5
        context.draw(image, in: CGRect(x: originX, y: originY, width: drawW, height: drawH))
    }

    private nonisolated static func drawDualToneRimLight(
        grade: ThumbnailColorGrade,
        in rect: CGRect,
        context: CGContext,
        colorSpace: CGColorSpace
    ) {
        let edges: [(String, Double, CGPoint)] = [
            (grade.leftRimHex, grade.leftRimIntensity, CGPoint(x: 0, y: rect.midY)),
            (grade.rightRimHex, grade.rightRimIntensity, CGPoint(x: rect.maxX, y: rect.midY))
        ]
        for (hex, intensity, center) in edges where intensity > 0.01 {
            let (r, g, b) = ThumbnailColorMath.rgbComponents(from: hex)
            let alpha = min(0.55, max(0.0, intensity * 0.45))
            let startColor = makeSRGBColor(r: r, g: g, b: b, alpha: alpha, colorSpace: colorSpace)
            let endColor = makeSRGBColor(r: r, g: g, b: b, alpha: 0.0, colorSpace: colorSpace)
            let locations: [CGFloat] = [0.0, 1.0]
            guard let gradient = CGGradient(colorsSpace: colorSpace, colors: [startColor, endColor] as CFArray, locations: locations) else {
                continue
            }
            context.saveGState()
            context.setBlendMode(.screen)
            context.drawRadialGradient(
                gradient,
                startCenter: center,
                startRadius: 0,
                endCenter: center,
                endRadius: rect.width * 0.48,
                options: []
            )
            context.restoreGState()
        }
    }

    private nonisolated static func drawTextLayer(
        _ layer: ThumbnailLayer,
        in rect: CGRect,
        context: CGContext,
        colorSpace: CGColorSpace
    ) {
        let raw = layer.textStyle.uppercase ? layer.text.uppercased() : layer.text
        let displayText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !displayText.isEmpty else { return }

        let fontSize = max(18.0, CGFloat(layer.textStyle.fontSizeRatio) * rect.height)
        let boxW = CGFloat(layer.normalizedWidth) * rect.width
        let boxH = CGFloat(layer.normalizedHeight) * rect.height
        let centerX = CGFloat(layer.normalizedX) * rect.width
        // CoreGraphics origin is bottom-left; normalizedY is top-left (0 = top).
        let centerY = rect.height - (CGFloat(layer.normalizedY) * rect.height)
        let boxRect = CGRect(x: centerX - boxW * 0.5, y: centerY - boxH * 0.5, width: boxW, height: boxH)

        context.saveGState()
        context.setAlpha(CGFloat(max(0.05, min(1.0, layer.opacity))))

        if let backdropHex = layer.textStyle.backdropHex, !backdropHex.isEmpty {
            let (br, bg, bb) = ThumbnailColorMath.rgbComponents(from: backdropHex)
            context.setFillColor(makeSRGBColor(r: br, g: bg, b: bb, alpha: 0.82, colorSpace: colorSpace))
            let bgPath = CGPath(roundedRect: boxRect.insetBy(dx: -12, dy: -8), cornerWidth: 16, cornerHeight: 16, transform: nil)
            context.addPath(bgPath)
            context.fillPath()
        }

        #if canImport(CoreText)
        let font = CTFontCreateWithName(layer.textStyle.fontName as CFString, fontSize, nil)
        let (fr, fg, fb) = ThumbnailColorMath.rgbComponents(from: layer.textStyle.fillHex)
        let fillCG = makeSRGBColor(r: fr, g: fg, b: fb, alpha: 1.0, colorSpace: colorSpace)
        let (sr, sg, sb) = ThumbnailColorMath.rgbComponents(from: layer.textStyle.strokeHex)
        let strokeCG = makeSRGBColor(r: sr, g: sg, b: sb, alpha: 1.0, colorSpace: colorSpace)
        let strokePct = -Float(max(0, min(16, layer.textStyle.strokeWidth)))

        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: fillCG,
            kCTStrokeColorAttributeName: strokeCG,
            kCTStrokeWidthAttributeName: NSNumber(value: strokePct)
        ]
        let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, displayText as CFString, attributes as CFDictionary)
        if let attrStr {
            let framesetter = CTFramesetterCreateWithAttributedString(attrStr)
            let path = CGPath(rect: boxRect, transform: nil)
            let frame = CTFramesetterCreateFrame(framesetter, CFRange(location: 0, length: 0), path, nil)
            context.setShadow(
                offset: CGSize(width: 0, height: -CGFloat(layer.textStyle.shadowOffsetY)),
                blur: 10,
                color: makeSRGBColor(r: 0, g: 0, b: 0, alpha: 0.75, colorSpace: colorSpace)
            )
            CTFrameDraw(frame, context)
        }
        #endif
        context.restoreGState()
    }

    private nonisolated static func drawCalloutLayer(
        _ layer: ThumbnailLayer,
        in rect: CGRect,
        context: CGContext,
        colorSpace: CGColorSpace
    ) {
        let boxW = CGFloat(layer.normalizedWidth) * rect.width
        let boxH = CGFloat(layer.normalizedHeight) * rect.height
        let centerX = CGFloat(layer.normalizedX) * rect.width
        let centerY = rect.height - (CGFloat(layer.normalizedY) * rect.height)
        let boxRect = CGRect(x: centerX - boxW * 0.5, y: centerY - boxH * 0.5, width: boxW, height: boxH)
        let (r, g, b) = ThumbnailColorMath.rgbComponents(from: layer.accentHex)
        let accentCG = makeSRGBColor(r: r, g: g, b: b, alpha: 0.95, colorSpace: colorSpace)

        context.saveGState()
        context.setAlpha(CGFloat(max(0.05, min(1.0, layer.opacity))))
        switch layer.calloutKind {
        case .badgePill:
            let pillPath = CGPath(roundedRect: boxRect, cornerWidth: boxH * 0.45, cornerHeight: boxH * 0.45, transform: nil)
            context.setFillColor(accentCG)
            context.addPath(pillPath)
            context.fillPath()
            #if canImport(CoreText)
            let badgeText = layer.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !badgeText.isEmpty {
                let whiteContrast = ThumbnailColorMath.wcagContrastRatio(foregroundHex: "#FFFFFF", backgroundHex: layer.accentHex)
                let darkContrast = ThumbnailColorMath.wcagContrastRatio(foregroundHex: "#090D16", backgroundHex: layer.accentHex)
                let inkHex = whiteContrast >= darkContrast ? "#FFFFFF" : "#090D16"
                let (ir, ig, ib) = ThumbnailColorMath.rgbComponents(from: inkHex)
                let inkCG = makeSRGBColor(r: ir, g: ig, b: ib, alpha: 1.0, colorSpace: colorSpace)
                let fontSize = max(12.0, boxH * 0.52)
                let font = CTFontCreateWithName("HelveticaNeue-Bold" as CFString, fontSize, nil)
                let attrs: [CFString: Any] = [
                    kCTFontAttributeName: font,
                    kCTForegroundColorAttributeName: inkCG
                ]
                if let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, badgeText as CFString, attrs as CFDictionary) {
                    let line = CTLineCreateWithAttributedString(attrStr)
                    var ascent: CGFloat = 0
                    var descent: CGFloat = 0
                    var leading: CGFloat = 0
                    let lineWidth = CGFloat(CTLineGetTypographicBounds(line, &ascent, &descent, &leading))
                    let drawX = boxRect.midX - lineWidth * 0.5
                    let drawY = boxRect.midY - (ascent - descent) * 0.5
                    context.textPosition = CGPoint(x: drawX, y: drawY)
                    CTLineDraw(line, context)
                }
            }
            #endif
        case .highlightRing:
            context.setStrokeColor(accentCG)
            context.setLineWidth(max(4.0, rect.height * 0.012))
            context.strokeEllipse(in: boxRect)
        case .arrowPointer:
            context.setStrokeColor(accentCG)
            context.setLineWidth(max(5.0, rect.height * 0.014))
            context.setLineCap(.round)
            context.move(to: CGPoint(x: boxRect.minX, y: boxRect.minY))
            context.addLine(to: CGPoint(x: boxRect.maxX, y: boxRect.maxY))
            context.strokePath()
        }
        context.restoreGState()
    }

    private nonisolated static func applyColorGradeAndDiagnostics(
        to image: CGImage,
        grade: ThumbnailColorGrade,
        diagnosticMode: ThumbnailDiagnosticMode,
        targetSize: CGSize,
        ciContext: CIContext
    ) -> CGImage? {
        var ci = CIImage(cgImage: image)
        let extent = ci.extent

        // Color controls (contrast / saturation / exposure)
        if let controls = CIFilter(name: "CIColorControls") {
            controls.setValue(ci, forKey: kCIInputImageKey)
            controls.setValue(grade.contrast, forKey: kCIInputContrastKey)
            controls.setValue(grade.saturation, forKey: kCIInputSaturationKey)
            controls.setValue(grade.exposure * 0.15, forKey: kCIInputBrightnessKey)
            if let out = controls.outputImage { ci = out }
        }

        // Clarity micro-contrast sharpening
        if grade.clarity > 0.01, let sharpen = CIFilter(name: "CISharpenLuminance") {
            sharpen.setValue(ci, forKey: kCIInputImageKey)
            sharpen.setValue(min(1.5, grade.clarity * 0.85), forKey: kCIInputSharpnessKey)
            if let out = sharpen.outputImage { ci = out }
        }

        // LUT-inspired tone presets
        switch grade.lutPreset {
        case .none:
            break
        case .cleanTech:
            if let vibrance = CIFilter(name: "CIVibrance") {
                vibrance.setValue(ci, forKey: kCIInputImageKey)
                vibrance.setValue(0.22, forKey: "inputAmount")
                if let out = vibrance.outputImage { ci = out }
            }
        case .cinemaTealOrange:
            if let temp = CIFilter(name: "CITemperatureAndTint") {
                temp.setValue(ci, forKey: kCIInputImageKey)
                temp.setValue(CIVector(x: 6800, y: 0), forKey: "inputNeutral")
                temp.setValue(CIVector(x: 5900, y: -12), forKey: "inputTargetNeutral")
                if let out = temp.outputImage { ci = out }
            }
        case .highEnergyPop:
            if let controls = CIFilter(name: "CIColorControls") {
                controls.setValue(ci, forKey: kCIInputImageKey)
                controls.setValue(1.16, forKey: kCIInputSaturationKey)
                controls.setValue(1.08, forKey: kCIInputContrastKey)
                if let out = controls.outputImage { ci = out }
            }
        case .noirDoc:
            if let mono = CIFilter(name: "CIPhotoEffectNoir") {
                mono.setValue(ci, forKey: kCIInputImageKey)
                if let out = mono.outputImage { ci = out }
            }
        case .warmStudio:
            if let temp = CIFilter(name: "CITemperatureAndTint") {
                temp.setValue(ci, forKey: kCIInputImageKey)
                temp.setValue(CIVector(x: 6500, y: 0), forKey: "inputNeutral")
                temp.setValue(CIVector(x: 5600, y: 8), forKey: "inputTargetNeutral")
                if let out = temp.outputImage { ci = out }
            }
        }

        // Background bokeh blur
        if grade.backgroundBokeh > 0.01, let blur = CIFilter(name: "CIGaussianBlur") {
            blur.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
            blur.setValue(grade.backgroundBokeh * 14.0, forKey: kCIInputRadiusKey)
            if let out = blur.outputImage { ci = out.cropped(to: extent) }
        }

        // Vignette
        if grade.vignette > 0.01, let vig = CIFilter(name: "CIVignette") {
            vig.setValue(ci, forKey: kCIInputImageKey)
            vig.setValue(grade.vignette * 1.4, forKey: kCIInputIntensityKey)
            vig.setValue(1.8, forKey: kCIInputRadiusKey)
            if let out = vig.outputImage { ci = out }
        }

        // Diagnostic modes (Squint test, Colorblindness matrices, Luminance mono)
        switch diagnosticMode {
        case .squintBlur:
            if let blur = CIFilter(name: "CIGaussianBlur") {
                blur.setValue(ci.clampedToExtent(), forKey: kCIInputImageKey)
                blur.setValue(max(4.0, Double(targetSize.width) / 210.0), forKey: kCIInputRadiusKey)
                if let out = blur.outputImage { ci = out.cropped(to: extent) }
            }
        case .protanopia:
            if let matrix = CIFilter(name: "CIColorMatrix") {
                matrix.setValue(ci, forKey: kCIInputImageKey)
                matrix.setValue(CIVector(x: 0.567, y: 0.433, z: 0.0, w: 0), forKey: "inputRVector")
                matrix.setValue(CIVector(x: 0.558, y: 0.442, z: 0.0, w: 0), forKey: "inputGVector")
                matrix.setValue(CIVector(x: 0.0, y: 0.242, z: 0.758, w: 0), forKey: "inputBVector")
                if let out = matrix.outputImage { ci = out }
            }
        case .deuteranopia:
            if let matrix = CIFilter(name: "CIColorMatrix") {
                matrix.setValue(ci, forKey: kCIInputImageKey)
                matrix.setValue(CIVector(x: 0.625, y: 0.375, z: 0.0, w: 0), forKey: "inputRVector")
                matrix.setValue(CIVector(x: 0.70, y: 0.30, z: 0.0, w: 0), forKey: "inputGVector")
                matrix.setValue(CIVector(x: 0.0, y: 0.30, z: 0.70, w: 0), forKey: "inputBVector")
                if let out = matrix.outputImage { ci = out }
            }
        case .monochrome:
            if let mono = CIFilter(name: "CIPhotoEffectMono") {
                mono.setValue(ci, forKey: kCIInputImageKey)
                if let out = mono.outputImage { ci = out }
            }
        case .none, .safeZones, .gazeHeatmap:
            break
        }

        return ciContext.createCGImage(ci, from: extent)
    }

    private nonisolated static func encodeBoundedJPEG(_ image: CGImage, maxBytes: Int) throws -> Data {
        for quality in [0.90, 0.82, 0.72, 0.60, 0.48] {
            let mutable = NSMutableData()
            let uti = "public.jpeg" as CFString
            guard let dest = CGImageDestinationCreateWithData(mutable, uti, 1, nil) else {
                throw ScriptThumbnailError.writeFailed
            }
            let opts: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: quality]
            CGImageDestinationAddImage(dest, image, opts as CFDictionary)
            guard CGImageDestinationFinalize(dest) else {
                throw ScriptThumbnailError.writeFailed
            }
            let data = mutable as Data
            if data.count <= maxBytes {
                return data
            }
        }
        throw ScriptThumbnailError.outputTooLarge(maxBytes: maxBytes)
    }

    private nonisolated static func encodePNG(_ image: CGImage) throws -> Data {
        let mutable = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(mutable, "public.png" as CFString, 1, nil) else {
            throw ScriptThumbnailError.writeFailed
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw ScriptThumbnailError.writeFailed
        }
        return mutable as Data
    }
    #endif
}

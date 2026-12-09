//
//  ThumbnailStudioInspectorPanel.swift
//  Dante for Creators (macOS)
//
//  Modular right-hand inspector for Dante Thumbnail Studio Pro:
//  - Layers (non-destructive CoreText typography, Text-Behind-Subject depth mask, Callouts)
//  - Relight & LUT (Dual-Tone Split Rim Light, LUT presets, Exposure/Contrast/Bokeh/Vignette)
//  - AI Recipe (Camera Lens, Lighting Rig, Art Style, Negative Prompt)
//  - 5-Pillar Evaluator (Scores, 168px mobile check, Safe-Zone collision, One-Click Fix)
//

import AppKit
import SwiftUI

enum ThumbnailInspectorTab: String, CaseIterable, Identifiable {
    case layers = "Layers"
    case relight = "Relight"
    case recipe = "Recipe"
    case evaluate = "Audit"

    var id: String { rawValue }
}

struct ThumbnailStudioInspectorPanel: View {
    @Binding var document: ThumbnailCanvasDocument
    @Binding var selectedTab: ThumbnailInspectorTab
    let evaluation: ThumbnailEvaluationReport?
    let isEvaluating: Bool
    let hasSubjectCutout: Bool
    let palette: DantePalette
    let onRunEvaluate: () -> Void
    let onApplyFix: (ThumbnailFixSuggestion) -> Void

    var body: some View {
        VStack(spacing: 0) {
            SettingsSegmentedPill(
                options: ThumbnailInspectorTab.allCases,
                selection: $selectedTab,
                palette: palette,
                labelForOption: \.rawValue
            )
            .padding(.horizontal, 10)
            .padding(.vertical, 9)

            Divider().overlay(palette.borderSubtle)

            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    switch selectedTab {
                    case .layers:
                        layersSection
                    case .relight:
                        relightSection
                    case .recipe:
                        recipeSection
                    case .evaluate:
                        evaluateSection
                    }
                }
                .padding(12)
            }
        }
        .frame(width: 285)
        .background(palette.surface.opacity(0.55))
    }

    // MARK: - Layers & Typography

    @ViewBuilder
    private var layersSection: some View {
        HStack(spacing: 6) {
            DanteStudioButton("Headline", icon: "textformat", style: .secondary, compact: true, palette: palette) {
                document.layers.append(.defaultHeadlineLayer(text: "NEW HOOK"))
            }

            DanteStudioButton("Badge", icon: "tag", style: .secondary, compact: true, palette: palette) {
                document.layers.append(.defaultBadgeLayer(text: "2026"))
            }

            DanteStudioButton("Ring", icon: "circle.dashed", style: .secondary, compact: true, palette: palette) {
                document.layers.append(
                    ThumbnailLayer(
                        id: UUID(),
                        name: "Highlight Ring",
                        kind: .callout,
                        normalizedX: 0.68,
                        normalizedY: 0.45,
                        normalizedWidth: 0.22,
                        normalizedHeight: 0.34,
                        calloutKind: .highlightRing,
                        accentHex: "#FACC15"
                    )
                )
            }
        }

        if document.layers.isEmpty {
            Text("Add a crisp vector Headline, Badge, or Highlight Ring layer. Native CoreText avoids AI text misspellings.")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
                .padding(.vertical, 6)
        } else {
            ForEach($document.layers) { $layer in
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Toggle("", isOn: $layer.isVisible)
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                        Text(layer.name)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Button {
                            document.layers.removeAll { $0.id == layer.id }
                        } label: {
                            Image(systemName: "trash")
                                .font(.caption)
                                .foregroundStyle(palette.textTertiary)
                        }
                        .buttonStyle(.plain)
                    }

                    if layer.kind == .text {
                        DanteStudioInputField(
                            placeholder: "Overlay Headline",
                            text: $layer.text,
                            accessibilityLabel: "Overlay Headline",
                            palette: palette
                        )

                        Toggle("Behind Subject Cutout", isOn: $layer.textStyle.behindSubjectDepthMask)
                            .toggleStyle(.checkbox)
                            .font(.caption2)
                            .disabled(!hasSubjectCutout)

                        Toggle("Uppercase", isOn: $layer.textStyle.uppercase)
                            .toggleStyle(.checkbox)
                            .font(.caption2)

                        labeledSlider("Size", value: $layer.textStyle.fontSizeRatio, range: 0.07...0.26)
                        labeledSlider("Stroke", value: $layer.textStyle.strokeWidth, range: 0...14)
                    } else if layer.kind == .callout && layer.calloutKind == .badgePill {
                        DanteStudioInputField(
                            placeholder: "Badge Text",
                            text: $layer.text,
                            accessibilityLabel: "Badge Text",
                            palette: palette
                        )
                    }

                    labeledSlider("X Pos", value: $layer.normalizedX, range: 0.1...0.9)
                    labeledSlider("Y Pos", value: $layer.normalizedY, range: 0.1...0.9)
                    labeledSlider("Opacity", value: $layer.opacity, range: 0.1...1.0)
                }
                .padding(10)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
        }
    }

    // MARK: - Relight & Color LUT Lab

    @ViewBuilder
    private var relightSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Color LUT Preset")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                DanteStudioButton("Reset", style: .ghost, compact: true, palette: palette) {
                    document.colorGrade = .neutral
                }
            }

            DanteStudioMenuPill(
                icon: "camera.filters",
                options: ThumbnailColorLUTPreset.allCases,
                selection: $document.colorGrade.lutPreset,
                palette: palette,
                compact: true,
                maxLabelWidth: 210
            ) { $0.displayName }
            .accessibilityLabel("Color grade LUT")

            Divider().overlay(palette.borderSubtle)

            Text("Dual-Tone Split Rim Light")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            labeledSlider("Left Rim (Cyan)", value: $document.colorGrade.leftRimIntensity, range: 0...1)
            labeledSlider("Right Rim (Amber)", value: $document.colorGrade.rightRimIntensity, range: 0...1)

            Divider().overlay(palette.borderSubtle)

            Text("Subject Pop & Atmosphere")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            labeledSlider("Exposure", value: $document.colorGrade.exposure, range: -0.6...0.6)
            labeledSlider("Contrast", value: $document.colorGrade.contrast, range: 0.7...1.45)
            labeledSlider("Saturation", value: $document.colorGrade.saturation, range: 0.3...1.6)
            labeledSlider("BG Bokeh", value: $document.colorGrade.backgroundBokeh, range: 0...1)
            labeledSlider("Vignette", value: $document.colorGrade.vignette, range: 0...1)
        }
    }

    // MARK: - Transparent AI Prompt Recipe

    @ViewBuilder
    private var recipeSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Transparent AI Prompt Recipe")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
            Text("Sent explicitly with every Nano Banana generation so you control lens, lighting, and exclusions.")
                .font(.caption2)
                .foregroundStyle(palette.textSecondary)

            VStack(alignment: .leading, spacing: 4) {
                Text("Camera Lens").font(.system(size: 10.5, weight: .medium)).foregroundStyle(palette.textTertiary)
                DanteStudioMenuPill(
                    icon: "camera.aperture",
                    options: ThumbnailPromptRecipe.cameraLenses,
                    selection: $document.promptRecipe.cameraLens,
                    palette: palette,
                    compact: true,
                    maxLabelWidth: 205
                ) { $0 }
                .accessibilityLabel("Camera lens")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Lighting Rig").font(.system(size: 10.5, weight: .medium)).foregroundStyle(palette.textTertiary)
                DanteStudioMenuPill(
                    icon: "light.max",
                    options: ThumbnailPromptRecipe.lightingRigs,
                    selection: $document.promptRecipe.lightingRig,
                    palette: palette,
                    compact: true,
                    maxLabelWidth: 205
                ) { $0 }
                .accessibilityLabel("Lighting rig")
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Art Style").font(.system(size: 10.5, weight: .medium)).foregroundStyle(palette.textTertiary)
                DanteStudioMenuPill(
                    icon: "paintbrush",
                    options: ThumbnailPromptRecipe.artStyles,
                    selection: $document.promptRecipe.artStyle,
                    palette: palette,
                    compact: true,
                    maxLabelWidth: 205
                ) { $0 }
                .accessibilityLabel("Art style")
            }

            Text("Negative Prompt / Avoid")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(palette.textSecondary)
            TextEditor(text: $document.promptRecipe.negativePrompt)
                .font(.caption)
                .foregroundStyle(palette.textPrimary)
                .scrollContentBackground(.hidden)
                .frame(height: 68)
                .padding(4)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(palette.borderSubtle, lineWidth: 1))
        }
    }

    // MARK: - 5-Pillar Evaluator & One-Click Fix

    @ViewBuilder
    private var evaluateSection: some View {
        DanteStudioButton(
            isEvaluating ? "Evaluating…" : "Run 5-Pillar Evaluation",
            icon: "checkmark.shield",
            style: .primary,
            compact: true,
            fullWidth: true,
            isDisabled: isEvaluating,
            palette: palette
        ) {
            onRunEvaluate()
        }

        if let eval = evaluation {
            HStack(alignment: .center) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(alignment: .firstTextBaseline, spacing: 3) {
                        Text("\(eval.compositeScore)")
                            .font(.system(size: 24, weight: .bold).monospacedDigit())
                            .foregroundStyle(palette.textPrimary)
                        Text("/ 100")
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }
                    DanteStudioStatusPill(
                        label: eval.gradeLabel,
                        color: eval.compositeScore >= 75 ? palette.statusSuccess : palette.statusWarningText
                    )
                }
                Spacer()
                if eval.safeZoneCollisionDetected {
                    DanteStudioStatusPill(label: "Badge Overlap", color: palette.statusWarningText, showDot: false)
                }
            }
            .padding(11)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            VStack(spacing: 9) {
                pillarRow("Legibility (168px)", score: eval.legibilityScore)
                pillarRow("Visual Hierarchy", score: eval.visualHierarchyScore)
                pillarRow("Scroll-Stop Energy", score: eval.scrollStopEnergyScore)
                pillarRow("Brand Consistency", score: eval.brandConsistencyScore)
                pillarRow("Argument Alignment", score: eval.argumentAlignmentScore)
            }
            .padding(11)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(RoundedRectangle(cornerRadius: 9, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))

            Text(eval.overallVerdict)
                .font(.system(size: 11.5))
                .foregroundStyle(palette.textPrimary)
                .fixedSize(horizontal: false, vertical: true)

            if !eval.mobile168pxNotes.isEmpty {
                Text("168px Mobile: \(eval.mobile168pxNotes)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if !eval.fixSuggestions.isEmpty {
                Text("ONE-CLICK FIXES")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .tracking(0.5)
                ForEach(eval.fixSuggestions) { fix in
                    VStack(alignment: .leading, spacing: 6) {
                        Text(fix.title)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text(fix.rationale)
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textSecondary)
                        DanteStudioButton(
                            fix.actionType == .refineWithGeminiPrompt ? "Queue Gemini Edit" : "Apply Native Fix",
                            icon: "wand.and.stars",
                            style: .secondary,
                            compact: true,
                            palette: palette
                        ) {
                            onApplyFix(fix)
                        }
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(palette.borderSubtle, lineWidth: 1))
                }
            }
        } else if !isEvaluating {
            Text("Evaluate your current thumbnail composite against your title, Core Viewer Promise, and 168px mobile feed legibility.")
                .font(.caption)
                .foregroundStyle(palette.textSecondary)
        }
    }

    private func pillarRow(_ label: String, score: Int) -> some View {
        let barTint = score >= 85 ? palette.statusSuccess : (score >= 65 ? palette.accentText : palette.statusWarningText)
        return VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(label)
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                Text("\(score)")
                    .font(.system(size: 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(palette.textPrimary)
            }
            DanteStudioThinProgressBar(
                progress: Double(score) / 100.0,
                tint: barTint,
                palette: palette,
                height: 4.5
            )
        }
    }

    private func labeledSlider(_ title: String, value: Binding<Double>, range: ClosedRange<Double>) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(palette.textSecondary)
                .frame(width: 82, alignment: .leading)
            Slider(value: value, in: range)
                .controlSize(.mini)
        }
    }
}

struct ThumbnailStudioPreviewStage: View {
    let image: NSImage
    let previewSurface: ThumbnailPreviewSurface
    let diagnosticMode: ThumbnailDiagnosticMode
    let workingTitle: String
    let gazeHotspots: [ThumbnailGazeHotspot]

    var body: some View {
        switch previewSurface {
        case .youtubeMobile168:
            VStack(spacing: 10) {
                Text("168px Mobile Feed Simulation")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))
                HStack(alignment: .top, spacing: 10) {
                    Image(nsImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 168, height: 94)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(workingTitle.isEmpty ? "Your Working Video Title" : workingTitle)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Text("Dante Creator Channel · 12K views · 2 hours ago")
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.65))
                    }
                    .frame(width: 190, alignment: .leading)
                }
                .padding(12)
                .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            }
        case .youtubeDesktopHome, .youtubeSearch, .livingRoomTV:
            let isSearch = previewSurface == .youtubeSearch
            let isTV = previewSurface == .livingRoomTV
            VStack(alignment: .leading, spacing: 8) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(16 / 9, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(alignment: .bottomTrailing) {
                        Text("12:04")
                            .font(.caption2.bold())
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.black.opacity(0.82), in: RoundedRectangle(cornerRadius: 4))
                            .padding(6)
                    }
                Text(workingTitle.isEmpty ? "Your Working Video Title" : workingTitle)
                    .font(.system(size: isTV ? 15 : 13, weight: .semibold))
                    .foregroundStyle(isSearch ? Color.black : Color.white)
                    .lineLimit(2)
                Text(isTV ? "Living Room 10-ft TV Preview" : "Dante Creator Channel · 24K views · 3 hours ago")
                    .font(.caption2)
                    .foregroundStyle(isSearch ? Color.black.opacity(0.6) : Color.white.opacity(0.65))
            }
            .frame(maxWidth: isTV ? 420 : (isSearch ? 310 : 360))
            .padding(14)
            .background(isSearch ? Color.white : Color(white: 0.11), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        case .shortsShelf:
            ZStack(alignment: .bottomLeading) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .frame(width: 185, height: 328)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                Text(workingTitle.isEmpty ? "Shorts Title" : workingTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .padding(10)
                    .background(Color.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                    .padding(8)
            }
        case .beforeAfterSplit, .studioCanvas:
            Image(nsImage: image)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .overlay {
                    if diagnosticMode == .safeZones {
                        GeometryReader { geo in
                            RoundedRectangle(cornerRadius: 4)
                                .fill(Color.red.opacity(0.55))
                                .frame(width: geo.size.width * 0.16, height: geo.size.height * 0.12)
                                .overlay(Text("8:04").font(.caption2.bold()).foregroundStyle(.white))
                                .position(x: geo.size.width * 0.89, y: geo.size.height * 0.90)
                        }
                    } else if diagnosticMode == .gazeHeatmap, !gazeHotspots.isEmpty {
                        GeometryReader { geo in
                            ForEach(gazeHotspots) { spot in
                                Circle()
                                    .fill(Color.orange.opacity(0.45))
                                    .frame(width: 44, height: 44)
                                    .overlay(Text("\(spot.order)").font(.caption.bold()).foregroundStyle(.white))
                                    .position(x: geo.size.width * spot.normalizedX, y: geo.size.height * spot.normalizedY)
                            }
                        }
                    }
                }
                .padding(12)
        }
    }
}

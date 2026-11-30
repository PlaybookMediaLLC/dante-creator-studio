//
//  SmartTextFitOverlayControls.swift
//  Dante for Creators
//
//  Non-interrupting live Smart Text Fit controls for macOS Notch, Floating,
//  Fullscreen, and External Display teleprompter overlays.
//

import Foundation
import SwiftUI

struct SmartTextFitPopoverView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var settings: NotchSettings
    let words: [String]
    let paragraphBreakIndices: Set<Int>
    let baseFontSize: CGFloat
    let viewportSize: CGSize
    let bounds: SmartTextFitReadabilityBounds
    var palette: DantePalette = DantePalette(colorScheme: .dark)

    private var currentResult: SmartTextFitResult {
        SmartTextFitCache.resolve(
            words: words,
            paragraphBreakIndices: paragraphBreakIndices,
            baseFontSize: baseFontSize,
            viewport: viewportSize,
            configuration: settings.smartTextFitConfig,
            bounds: bounds
        )
    }

    private var layoutAnimation: Animation? {
        reduceMotion ? nil : .easeInOut(duration: 0.2)
    }

    var body: some View {
        let result = currentResult
        VStack(alignment: .leading, spacing: 12) {
            // Header + Font Size Indicator
            HStack(spacing: 8) {
                Image(systemName: "viewfinder")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.accent)
                    .accessibilityHidden(true)
                Text("Smart Text Fit")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                Spacer()

                Text("\(Int(result.fontSize.rounded())) pt")
                    .font(.system(size: 11, weight: .semibold, design: .monospaced))
                    .foregroundStyle(palette.accentText)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.accentSubtle, in: Capsule())
                    .accessibilityLabel("Active font size \(Int(result.fontSize.rounded())) points")
            }

            // One-tap controls: Fit Text, Compress, Expand, Reset
            HStack(spacing: 6) {
                Button {
                    withAnimation(layoutAnimation) {
                        settings.applySmartFitForViewport(
                            words: words,
                            paragraphBreakIndices: paragraphBreakIndices,
                            baseFontSize: baseFontSize,
                            viewport: viewportSize,
                            bounds: bounds
                        )
                    }
                } label: {
                    Label("Fit Text", systemImage: "sparkles")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 6)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Fit Text to camera viewing area")

                Button {
                    withAnimation(layoutAnimation) {
                        settings.stepCompressSmartTextFit()
                    }
                } label: {
                    Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Compress text footprint")

                Button {
                    withAnimation(layoutAnimation) {
                        settings.stepExpandSmartTextFit()
                    }
                } label: {
                    Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Expand text footprint")

                Button {
                    withAnimation(layoutAnimation) {
                        settings.resetSmartTextFit()
                    }
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 28, height: 26)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("Reset Smart Text Fit formatting")
                .accessibilityLabel("Reset Smart Text Fit formatting")
            }

            // Continuous compression <-> expansion slider
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Compress")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                    Spacer()
                    Text(result.summaryLabel)
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(result.fitsInSafeZone ? palette.statusSuccess : palette.statusWarning)
                    Spacer()
                    Text("Expand")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                }

                Slider(
                    value: Binding(
                        get: { settings.smartTextFitAutoFit ? result.effectiveAdjustment : settings.smartTextFitAdjustment },
                        set: { newValue in
                            settings.smartTextFitEnabled = true
                            settings.smartTextFitAutoFit = false
                            settings.smartTextFitAdjustment = newValue
                        }
                    ),
                    in: SmartTextFitConfiguration.minAdjustment...SmartTextFitConfiguration.maxAdjustment
                )
                .tint(palette.accent)
                .accessibilityLabel("Text compression and expansion")
                .accessibilityValue(result.adjustmentPercentLabel)
            }

            Divider()

            // Camera / Lens Preset Picker
            VStack(alignment: .leading, spacing: 6) {
                Text("Camera / Lens Setup")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(palette.textSecondary)

                Picker(
                    "Camera Setup",
                    selection: Binding(
                        get: { settings.smartTextFitLensPreset },
                        set: { preset in
                            withAnimation(layoutAnimation) {
                                settings.smartTextFitEnabled = true
                                settings.applySmartTextFitPreset(preset)
                            }
                        }
                    )
                ) {
                    ForEach(CameraLensPreset.allCases) { preset in
                        Label(preset.label, systemImage: preset.systemImage).tag(preset)
                    }
                }
                .labelsHidden()
                .pickerStyle(.menu)
                .accessibilityLabel("Camera or teleprompter setup")
            }

            // Safe Zone H / V / Vertical Offset Sliders
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Text("H Safe Zone")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 72, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { settings.smartTextFitSafeZoneWidth },
                            set: { val in
                                settings.smartTextFitEnabled = true
                                settings.smartTextFitLensPreset = .custom
                                settings.smartTextFitSafeZoneWidth = val
                            }
                        ),
                        in: CameraSafeZone.minWidthRatio...CameraSafeZone.maxWidthRatio
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Horizontal safe zone")
                    .accessibilityValue("\(Int((settings.smartTextFitSafeZoneWidth * 100).rounded())) percent")
                    Text("\(Int((settings.smartTextFitSafeZoneWidth * 100).rounded()))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 34, alignment: .trailing)
                }

                HStack(spacing: 8) {
                    Text("V Safe Zone")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 72, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { settings.smartTextFitSafeZoneHeight },
                            set: { val in
                                settings.smartTextFitEnabled = true
                                settings.smartTextFitLensPreset = .custom
                                settings.smartTextFitSafeZoneHeight = val
                            }
                        ),
                        in: CameraSafeZone.minHeightRatio...CameraSafeZone.maxHeightRatio
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Vertical safe zone")
                    .accessibilityValue("\(Int((settings.smartTextFitSafeZoneHeight * 100).rounded())) percent")
                    Text("\(Int((settings.smartTextFitSafeZoneHeight * 100).rounded()))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 34, alignment: .trailing)
                }

                HStack(spacing: 8) {
                    Text("Lens Offset")
                        .font(.system(size: 10.5))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 72, alignment: .leading)
                    Slider(
                        value: Binding(
                            get: { settings.smartTextFitSafeZoneVerticalOffset },
                            set: { val in
                                settings.smartTextFitEnabled = true
                                settings.smartTextFitLensPreset = .custom
                                settings.smartTextFitSafeZoneVerticalOffset = val
                            }
                        ),
                        in: CameraSafeZone.minVerticalOffsetRatio...CameraSafeZone.maxVerticalOffsetRatio
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Lens vertical offset")
                    .accessibilityValue("\(Int((settings.smartTextFitSafeZoneVerticalOffset * 100).rounded())) percent")
                    Text("\(Int((settings.smartTextFitSafeZoneVerticalOffset * 100).rounded()))%")
                        .font(.system(size: 10.5, design: .monospaced))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 34, alignment: .trailing)
                }
            }

            Divider()

            // Auto-Fit + Guide toggles
            HStack {
                Toggle(
                    isOn: Binding(
                        get: { settings.smartTextFitAutoFit },
                        set: { enabled in
                            withAnimation(layoutAnimation) {
                                if enabled { settings.smartTextFitEnabled = true }
                                settings.smartTextFitAutoFit = enabled
                            }
                        }
                    )
                ) {
                    Text("Auto-Fit")
                        .foregroundStyle(palette.textPrimary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11, weight: .medium))

                Spacer()

                Toggle(isOn: $settings.smartTextFitShowGuide) {
                    Text("Lens Guide")
                        .foregroundStyle(palette.textPrimary)
                }
                .toggleStyle(.switch)
                .controlSize(.mini)
                .font(.system(size: 11, weight: .medium))
            }
        }
        .padding(14)
        .frame(width: 316)
        .background(palette.elevatedSurface)
        .preferredColorScheme(palette.colorScheme)
    }
}

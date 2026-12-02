import SwiftUI

/// Shows the script on iPhone Duo's outer display while the camera runs.
///
/// With the device open, the inner display faces the person holding it and
/// the outer display faces the same way as the rear cameras. Showing the
/// script there lets the person being filmed read it, and lets someone record
/// themselves with the rear cameras. The system offers the accessory only
/// while the app fills the inner display with a capture session running, and
/// reports that through `isAvailable`.
struct OuterDisplayPromptAccessory<Prompt: View>: ViewModifier {
    @Binding var isEnabled: Bool
    @Binding var isAvailable: Bool
    let prompt: () -> Prompt

    func body(content: Content) -> some View {
        #if DANTE_ENABLE_IOS27_DUO
        if #available(iOS 27.1, *) {
            content.sceneAccessory {
                CameraCaptureAccessory(isEnabled: $isEnabled) {
                    prompt()
                }
                .onAvailabilityChange { isAvailable = $0 }
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// The script as the person in front of the outer display sees it. It reads
/// directly, never mirrored, and follows the session without taking touches,
/// so nobody on that side can move the prompt.
struct OuterDisplayPromptView: View {
    let controller: PromptSessionController
    let settings: PromptDisplaySettings

    var body: some View {
        let configuration = controller.configuration
        let capture = controller.captureController

        VStack(spacing: 0) {
            // A fixed-height header keeps the text from moving when
            // recording starts or stops.
            HStack(spacing: 8) {
                if let badge = controller.hookStageBadge {
                    Text(badge)
                        .font(.caption2.weight(.heavy).monospacedDigit())
                        .tracking(0.6)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(
                            controller.isOnHookStage ? Color.purple.opacity(0.65) : Color.green.opacity(0.55),
                            in: Capsule()
                        )
                }
                if capture.isActivelyRecording {
                    Circle()
                        .fill(.red)
                        .frame(width: 8, height: 8)
                    Text(PromptSessionController.durationString(capture.elapsedRecordingTime))
                        .font(.caption.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white.opacity(0.8))
                }
            }
            .frame(height: 28)
            .frame(maxWidth: .infinity)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(
                [
                    controller.hookStageAccessibilityBadge,
                    capture.isActivelyRecording ? "Recording \(PromptSessionController.durationString(capture.elapsedRecordingTime))" : nil
                ]
                .compactMap { $0 }
                .joined(separator: ", ")
            )
            .accessibilityHidden(!capture.isActivelyRecording && controller.hookStageBadge == nil)

            GeometryReader { geo in
                let baseFontPt = settings.fontSize.pointSize
                let fitResult: SmartTextFitResult? = (!controller.isTalkingPoints && settings.smartTextFit.isEnabled)
                    ? SmartTextFitCache.resolve(
                        script: controller.prompt.text,
                        baseFontSize: baseFontPt,
                        viewport: geo.size,
                        configuration: settings.smartTextFit,
                        bounds: .ios(isTablet: false)
                    )
                    : nil
                let activeFontPt = fitResult?.fontSize ?? baseFontPt
                let promptFont = configuration.fontFamily.uiFont(
                    size: activeFontPt,
                    weight: .semibold
                )
                let ergonomicsInsets = ReadingErgonomicsLayout.horizontalInsets(
                    containerWidth: geo.size.width,
                    baseLeading: 16,
                    baseTrailing: 16,
                    marginPercent: fitResult != nil ? 0 : settings.readingMarginPercent,
                    minTextWidth: 160
                )
                let leadingInset = max(ergonomicsInsets.leading, fitResult?.horizontalInset ?? 16)
                let trailingInset = max(ergonomicsInsets.trailing, fitResult?.horizontalInset ?? 16)
                let topClearance = fitResult?.safeZoneRect.minY ?? 0
                let bottomClearance = fitResult.map { max(0, geo.size.height - $0.safeZoneRect.maxY) } ?? 0
                let outerRubyTopClearance: CGFloat = (settings.showPhoneticHints && !controller.phoneticHints.isEmpty)
                    ? PhoneticHintTypography.headroom(forBodyPointSize: activeFontPt)
                    : 0
                let anchorY = PromptReadingAnchorLayout.effectiveAnchorY(
                    viewportHeight: geo.size.height,
                    lineHeight: promptFont.lineHeight,
                    position: settings.readingPosition,
                    topOverlayClearance: topClearance,
                    bottomOverlayClearance: bottomClearance,
                    rubyTopClearance: outerRubyTopClearance
                )

                ZStack {
                    if controller.isTalkingPoints {
                        OuterDisplayTalkingPointsView(
                            controller: controller,
                            settings: settings
                        )
                    } else {
                        if settings.eyeLineIndicatorStyle.showsBand {
                            EyeLineGuideOverlay(
                                style: settings.eyeLineIndicatorStyle,
                                anchorY: anchorY,
                                lineHeight: promptFont.lineHeight,
                                leadingInset: leadingInset,
                                trailingInset: trailingInset,
                                accentColor: configuration.textColor.color,
                                isDarkSurface: true,
                                rendersBar: true,
                                rendersArrows: false
                            )
                            .opacity(controller.isPreRollActive ? 0.25 : 1)
                        }

                        PromptTextView(
                            prompt: controller.prompt,
                            highlightedCharacterCount: controller.effectiveCharacterCount,
                            font: promptFont,
                            textColor: configuration.textColor.uiColor,
                            cueColor: configuration.cueColor.uiColor,
                            cueUnreadOpacity: configuration.cueBrightness.unreadOpacity,
                            cueReadOpacity: configuration.cueBrightness.readOpacity,
                            wordTracking: configuration.followMode == .wordTracking,
                            continuousWordProgress: controller.continuousWordProgress,
                            allowsHorizontalSpeedAdjustment: false,
                            readingPosition: settings.readingPosition,
                            topOverlayClearance: topClearance,
                            bottomOverlayClearance: bottomClearance,
                            horizontalTextInsets: UIEdgeInsets(
                                top: 0,
                                left: leadingInset,
                                bottom: 0,
                                right: trailingInset
                            ),
                            lineSpacingOverride: fitResult?.extraLineSpacing,
                            paragraphSpacingOverride: fitResult?.paragraphSpacing,
                            centerText: fitResult != nil && settings.smartTextFit.centerTextInSafeZone,
                            onWordTap: { _ in },
                            onManualScrollBegan: {},
                            onManualScrollEnded: { _ in },
                            onSpeedAdjustmentBegan: {},
                            onSpeedAdjustmentChanged: { _, _ in },
                            onSpeedAdjustmentEnded: {},
                            emphasizedFont: configuration.fontFamily.emphasizedUIFont(size: activeFontPt),
                            emphasisColor: configuration.resolvedEmphasisUIColor,
                            isDyslexiaFont: configuration.fontFamily == .dyslexia,
                            lineSpacingMultiplier: settings.lineSpacingMultiplier,
                            phoneticHints: settings.showPhoneticHints ? controller.phoneticHints : [:],
                            phoneticHintsRevision: controller.phoneticHintsRevision,
                            isCameraBackdrop: false
                        )
                        .opacity(controller.isPreRollActive ? 0.25 : 1)
                        .mask {
                            LinearGradient(
                                stops: [
                                    .init(color: .clear, location: 0),
                                    .init(color: .white, location: 0.06),
                                    .init(color: .white, location: 0.9),
                                    .init(color: .clear, location: 1)
                                ],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        }
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("outerDisplayPromptText")

                        if settings.eyeLineIndicatorStyle.showsArrows {
                            EyeLineGuideOverlay(
                                style: settings.eyeLineIndicatorStyle,
                                anchorY: anchorY,
                                lineHeight: promptFont.lineHeight,
                                leadingInset: leadingInset,
                                trailingInset: trailingInset,
                                accentColor: configuration.textColor.color,
                                isDarkSurface: true,
                                rendersBar: false,
                                rendersArrows: true
                            )
                            .opacity(controller.isPreRollActive ? 0.25 : 1)
                        }
                    }

                    if controller.isPreRollActive {
                        let minSide = min(geo.size.width, geo.size.height)
                        let ringSize = min(132, max(64, minSide * 0.42))
                        let progress = controller.preRollState.progress

                        VStack(spacing: 10) {
                            Text(controller.hookResetCueHeadline?.uppercased() ?? "GET READY")
                                .font(.caption.weight(.bold))
                                .tracking(1.4)
                                .foregroundStyle(.white.opacity(0.75))

                            ZStack {
                                Circle()
                                    .stroke(.white.opacity(0.2), lineWidth: 5)
                                Circle()
                                    .trim(from: 0, to: progress)
                                    .stroke(
                                        Color.accentColor,
                                        style: StrokeStyle(lineWidth: 5, lineCap: .round)
                                    )
                                    .rotationEffect(.degrees(-90))
                                Text("\(controller.preRollRemaining)")
                                    .font(.system(size: max(30, ringSize * 0.48), weight: .bold, design: .rounded))
                                    .monospacedDigit()
                                    .foregroundStyle(.white)
                            }
                            .frame(width: ringSize, height: ringSize)
                        }
                        .padding(20)
                        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 22, style: .continuous)
                                .stroke(.white.opacity(0.18), lineWidth: 1)
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityIdentifier("outerDisplayPreRollBadge")
                    }
                }
            }
        }
        .background(Color.black.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }
}

#if DEBUG
/// Renders the outer display's script as the main view, so its layout can be
/// checked on the closed display without a camera to make the accessory
/// available.
struct OuterDisplayPromptPreview: View {
    @State private var controller: PromptSessionController
    private let settings: PromptDisplaySettings

    init(configuration: PromptSessionConfiguration) {
        _controller = State(initialValue: PromptSessionController(configuration: configuration))
        settings = PromptDisplaySettings(configuration: configuration)
    }

    var body: some View {
        OuterDisplayPromptView(controller: controller, settings: settings)
    }
}
#endif

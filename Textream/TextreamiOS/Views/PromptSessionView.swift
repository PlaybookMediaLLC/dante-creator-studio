import AVFoundation
import Foundation
import SwiftUI
import UIKit

struct PromptSessionView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var isCameraRigButtonFocused: Bool
    private enum ActiveSessionSheet: String, Identifiable {
        case savedRecordings
        case inlineEdit
        case multiTakeAssembly

        var id: String { rawValue }
    }

    @State private var controller: PromptSessionController
    @State private var displaySettings: PromptDisplaySettings
    @State private var coordinateBridge = CameraPreviewCoordinateBridge()
    @State private var isClosing = false
    @State private var isConfirmingDiscard = false
    @State private var activeSheet: ActiveSessionSheet?
    @State private var isSavedRecordingPlaced = false
    @State private var closeControlMaxY: CGFloat = 0
    @State private var bottomControlOverlayHeight: CGFloat = 0
    @State private var idleTimerOwner = UUID()
    @State private var isPromptSessionVisible = false
    @State private var isShowingMirrorSettings = false
    @State private var isShowingCameraRigSettings = false
    @State private var isCameraFocusTouchMode = false
    @State private var isShowingSmartFitPanel = false
    @State private var showsSessionControls = true
    @State private var isOuterDisplayAvailable = false
    @State private var showsRetakeBadge = false
    @FocusState private var isStageFocused: Bool
    @AccessibilityFocusState private var isPreRollFocused: Bool
    @State private var lastAnnouncementTime: TimeInterval = 0
    @AppStorage("ios.showsScriptOnOuterDisplay") private var showsScriptOnOuterDisplay = true
    private let onScrollSpeedChanged: (Double) -> Void
    private let onDisplaySettingsChanged: (PromptDisplaySettings) -> Void
    private let onCaptureSettingsChanged: (CaptureRigSettings) -> Void
    private let onPagesDidUpdate: ([String], UUID?) -> Void
    private let onHookVariantsDidUpdate: ([String], UUID?) -> Void
    private let onHookVariantDidUpdate: (UUID?, Int, String, String) -> Void
    #if DEBUG
    private let usesCameraRigPreviewFixture: Bool
    #endif

    private static let amberLockFill = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)

    private var isShowingAnySettingsPanel: Bool {
        isShowingMirrorSettings || isShowingCameraRigSettings || isShowingSmartFitPanel
    }

    init(
        configuration: PromptSessionConfiguration,
        onScrollSpeedChanged: @escaping (Double) -> Void = { _ in },
        onDisplaySettingsChanged: @escaping (PromptDisplaySettings) -> Void = { _ in },
        onCaptureSettingsChanged: @escaping (CaptureRigSettings) -> Void = { _ in },
        onPagesDidUpdate: @escaping ([String], UUID?) -> Void = { _, _ in },
        onHookVariantsDidUpdate: @escaping ([String], UUID?) -> Void = { _, _ in },
        onHookVariantDidUpdate: @escaping (UUID?, Int, String, String) -> Void = { _, _, _, _ in }
    ) {
        self.onScrollSpeedChanged = onScrollSpeedChanged
        self.onDisplaySettingsChanged = onDisplaySettingsChanged
        self.onCaptureSettingsChanged = onCaptureSettingsChanged
        self.onPagesDidUpdate = onPagesDidUpdate
        self.onHookVariantsDidUpdate = onHookVariantsDidUpdate
        self.onHookVariantDidUpdate = onHookVariantDidUpdate
        #if DEBUG
        self.usesCameraRigPreviewFixture = false
        #endif
        _controller = State(initialValue: PromptSessionController(configuration: configuration))
        _displaySettings = State(
            initialValue: PromptDisplaySettings(configuration: configuration)
        )
    }

    #if DEBUG
    init(
        configuration: PromptSessionConfiguration,
        usesCameraRigPreviewFixture: Bool
    ) {
        self.onScrollSpeedChanged = { _ in }
        self.onDisplaySettingsChanged = { _ in }
        self.onCaptureSettingsChanged = { _ in }
        self.onPagesDidUpdate = { _, _ in }
        self.onHookVariantsDidUpdate = { _, _ in }
        self.onHookVariantDidUpdate = { _, _, _, _ in }
        self.usesCameraRigPreviewFixture = usesCameraRigPreviewFixture
        let sessionController = PromptSessionController(configuration: configuration)
        if usesCameraRigPreviewFixture {
            sessionController.applyCameraRigPreviewFixture()
        }
        _controller = State(initialValue: sessionController)
        _displaySettings = State(
            initialValue: PromptDisplaySettings(configuration: configuration)
        )
    }
    #endif

    var body: some View {
        GeometryReader { geometry in
            let isLandscape = geometry.size.width > geometry.size.height
            // On a partially folded display the stage and the controls each
            // take one side of the hinge, so nothing is drawn across the fold.
            let foldLayout = PromptFoldLayout.current(in: geometry)
            let stageSize = foldLayout?.stage.size ?? geometry.size
            let controlsSize = foldLayout?.controls.size ?? geometry.size
            let isCompactLandscape = controlsSize.height < 460
            let isMirrorActive = PromptMirrorPresentation.isActive(
                enabled: displaySettings.mirrorEnabled,
                sessionMode: controller.configuration.sessionMode,
                viewportSize: geometry.size
            )
            let canInteractWithCameraFocus = controller.showsCamera
                && controller.captureController.isCameraAvailable
                && !isShowingAnySettingsPanel
                && !isPreRollOrLaunching
            let isFocusModeActive = isCameraFocusTouchMode && canInteractWithCameraFocus
            let showsZoomPills = controller.showsCamera
                && controller.captureController.isCameraAvailable
                && controller.captureController.availableZoomPresets.count > 1
            // PromptTextView & FocusReticleOverlay ignore safeAreaInsets.top, while
            // closeControlMaxY is measured inside the safe-area-bounded stage coordinate space.
            let fullBleedTopClearance = geometry.safeAreaInsets.top + max(0, closeControlMaxY)
            let safeAreaTopClearance = max(0, closeControlMaxY)
            let isBookFold = foldLayout?.posture == .book
            let isTabletopFold = foldLayout?.posture == .tabletop
            let isTabletStage = min(stageSize.width, stageSize.height) >= 600
            let fitBounds = SmartTextFitReadabilityBounds.ios(isTablet: isTabletStage)
            let baseFontPt = responsiveFontSize(isLandscape: stageSize.width > stageSize.height)
            let smartFitResult: SmartTextFitResult? = (!controller.isTalkingPoints && displaySettings.smartTextFit.isEnabled)
                ? SmartTextFitCache.resolve(
                    script: controller.prompt.text,
                    baseFontSize: baseFontPt,
                    viewport: stageSize,
                    configuration: displaySettings.smartTextFit,
                    bounds: fitBounds
                )
                : nil
            // Keep mask and lens guide in the unflipped camera-lens safe zone; `textTopClearance` /
            // `textBottomClearance` already compensate for `.scaleEffect(y: -1)` when vertically mirrored.
            let displaySafeZoneResult: SmartTextFitResult? = smartFitResult
            let effectiveFontPt = smartFitResult?.fontSize ?? baseFontPt
            let safeLeading = foldLayout == nil ? geometry.safeAreaInsets.leading : 0
            let safeTrailing = foldLayout == nil ? geometry.safeAreaInsets.trailing : 0
            let safeTop = (foldLayout == nil || isTabletopFold) ? geometry.safeAreaInsets.top : 0
            let safeBottom = foldLayout == nil ? geometry.safeAreaInsets.bottom : 0
            let fullViewportWidth = foldLayout == nil
                ? (geometry.size.width + geometry.safeAreaInsets.leading + geometry.safeAreaInsets.trailing)
                : stageSize.width
            let fullViewportHeight = foldLayout == nil
                ? (geometry.size.height + geometry.safeAreaInsets.top + geometry.safeAreaInsets.bottom)
                : (isTabletopFold ? (stageSize.height + geometry.safeAreaInsets.top) : stageSize.height)
            let baseLeadingSafe = max(16, geometry.safeAreaInsets.leading + 12)
            // On a foldable in Book posture, the trailing edge of the stage touches the inner hinge, not the outer bezel.
            let verticalZoomPillClearance: CGFloat = (showsZoomPills && isCompactLandscape && showsSessionControls) ? 62 : 0
            let baseTrailingSafe = (isBookFold ? 16 : max(16, geometry.safeAreaInsets.trailing + 12)) + verticalZoomPillClearance
            let ergonomicsInsets = ReadingErgonomicsLayout.horizontalInsets(
                containerWidth: fullViewportWidth,
                baseLeading: baseLeadingSafe,
                baseTrailing: baseTrailingSafe,
                marginPercent: smartFitResult != nil ? 0 : displaySettings.readingMarginPercent,
                minTextWidth: 180
            )
            let combinedLeadingInset = max(ergonomicsInsets.leading, (smartFitResult?.horizontalInset ?? 0) + safeLeading)
            let combinedTrailingInset = max(ergonomicsInsets.trailing, (smartFitResult?.horizontalInset ?? 0) + safeTrailing)
            let baseBottomClearance = foldLayout == nil ? bottomControlOverlayHeight : 0
            let effectiveTopClearance = smartFitResult.map {
                max(fullBleedTopClearance, safeTop + $0.safeZoneRect.minY)
            } ?? fullBleedTopClearance
            let effectiveBottomClearance = smartFitResult.map {
                max(baseBottomClearance, safeBottom + max(0, stageSize.height - $0.safeZoneRect.maxY))
            } ?? baseBottomClearance

            // When mirrored horizontally (`scaleX < 0`), swap UIEdgeInsets left/right so the rendered
            // text still clears the physical Dynamic Island / safe area after the flip!
            let isFlippedX = isMirrorActive && displaySettings.mirrorAxis.scaleX < 0
            let isFlippedY = isMirrorActive && displaySettings.mirrorAxis.scaleY < 0
            let textLeftInset = isFlippedX ? combinedTrailingInset : combinedLeadingInset
            let textRightInset = isFlippedX ? combinedLeadingInset : combinedTrailingInset

            let textTopClearance = isFlippedY ? effectiveBottomClearance : effectiveTopClearance
            let textBottomClearance = isFlippedY ? effectiveTopClearance : effectiveBottomClearance
            let activePromptFont = controller.configuration.fontFamily.uiFont(
                size: effectiveFontPt,
                weight: .semibold
            )

            let activeRubyTopClearance: CGFloat = (displaySettings.showPhoneticHints && !controller.phoneticHints.isEmpty)
                ? PhoneticHintTypography.headroom(forBodyPointSize: effectiveFontPt)
                : 0
            let rawAnchorY = PromptReadingAnchorLayout.effectiveAnchorY(
                viewportHeight: fullViewportHeight,
                lineHeight: activePromptFont.lineHeight,
                position: displaySettings.readingPosition,
                topOverlayClearance: textTopClearance,
                bottomOverlayClearance: textBottomClearance,
                rubyTopClearance: activeRubyTopClearance
            )
            let guideAnchorY = isFlippedY
                ? max(0, fullViewportHeight - rawAnchorY)
                : rawAnchorY
            let stageTextOpacity: Double = controller.isPreRollActive ? 0.28 : (isFocusModeActive ? 0.22 : 1.0)

            ZStack {
                // Dedicated hidden 1x1 keyboard focus sink (never on the root stage container).
                Color.clear
                    .frame(width: 1, height: 1)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .focusable()
                    .focusEffectDisabled()
                    .focused($isStageFocused)
                    .onKeyPress { press in
                        guard activeSheet == nil, !isShowingAnySettingsPanel else { return .ignored }
                        return handleStageKeyPress(press)
                    }

                ZStack {
                    stageBackground
                        .accessibilityHidden(isShowingAnySettingsPanel)

                    if controller.showsCamera {
                        Color.black.opacity(controller.configuration.overlayOpacity)
                            .ignoresSafeArea()
                            .allowsHitTesting(false)
                            .zIndex(0.1)
                    }

                    if controller.showsCamera, controller.captureController.isCameraAvailable {
                        FramingGuidesOverlay(
                            showSocialSafeZones: controller.captureRigSettings.showSocialSafeZones,
                            showRuleOfThirdsGrid: controller.captureRigSettings.showRuleOfThirdsGrid,
                            videoGravity: controller.captureRigSettings.showSocialSafeZones
                                ? .resizeAspect
                                : .resizeAspectFill,
                            coordinateBridge: coordinateBridge
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .clipped()
                        .zIndex(0.25)
                    }

                    if controller.isTalkingPoints {
                        TalkingPointsSessionView(
                            deck: controller.talkingPointsDeck,
                            activeCardIndex: controller.activeCardIndex,
                            elapsedSeconds: controller.cardElapsedSeconds,
                            fontFamily: controller.configuration.fontFamily,
                            fontSize: displaySettings.fontSize,
                            textColor: controller.configuration.textColor.color,
                            cueColor: controller.configuration.cueColor.color,
                            mirrorEnabled: isMirrorActive,
                            mirrorAxis: displaySettings.mirrorAxis,
                            topOverlayClearance: fullBleedTopClearance,
                            bottomOverlayClearance: foldLayout == nil ? bottomControlOverlayHeight : 0,
                            allowsInteractiveNavigation: !controller.isPreRollActive
                                && !controller.isLaunchingRecording
                                && !isFocusModeActive
                                && !controller.isMultiTakeActive,
                            onPreviousCard: { controller.rewindCard() },
                            onNextCard: { controller.advanceCard() }
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .opacity(stageTextOpacity)
                        .allowsHitTesting(!controller.isPreRollActive && !controller.isLaunchingRecording && !isFocusModeActive)
                        .accessibilityHidden(isShowingAnySettingsPanel || controller.isPreRollActive || isFocusModeActive)
                        .zIndex(0.5)
                    } else {
                        // Focus band sits behind the text in exact unflipped screen-space coordinates.
                        if displaySettings.eyeLineIndicatorStyle.showsBand {
                            EyeLineGuideOverlay(
                                style: displaySettings.eyeLineIndicatorStyle,
                                anchorY: guideAnchorY,
                                lineHeight: activePromptFont.lineHeight,
                                leadingInset: combinedLeadingInset,
                                trailingInset: combinedTrailingInset,
                                accentColor: controller.configuration.textColor.color,
                                isDarkSurface: true,
                                rendersBar: true,
                                rendersArrows: false
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .ignoresSafeArea()
                            .opacity(stageTextOpacity)
                            .zIndex(0.35)
                        }

                        PromptTextView(
                            prompt: controller.prompt,
                            highlightedCharacterCount: controller.effectiveCharacterCount,
                            font: activePromptFont,
                            textColor: controller.configuration.textColor.uiColor,
                            cueColor: controller.configuration.cueColor.uiColor,
                            cueUnreadOpacity: controller.configuration.cueBrightness.unreadOpacity,
                            cueReadOpacity: controller.configuration.cueBrightness.readOpacity,
                            wordTracking: controller.activeFollowMode == .wordTracking,
                            continuousWordProgress: controller.continuousWordProgress,
                            allowsHorizontalSpeedAdjustment: controller.canAdjustScrollSpeed && !controller.isPreRollActive,
                            readingPosition: displaySettings.readingPosition,
                            topOverlayClearance: textTopClearance,
                            // Controls on the far side of a fold never cover the text.
                            bottomOverlayClearance: textBottomClearance,
                            horizontalTextInsets: UIEdgeInsets(
                                top: 0,
                                left: textLeftInset,
                                bottom: 0,
                                right: textRightInset
                            ),
                            lineSpacingOverride: smartFitResult?.extraLineSpacing,
                            paragraphSpacingOverride: smartFitResult?.paragraphSpacing,
                            centerText: smartFitResult != nil && displaySettings.smartTextFit.centerTextInSafeZone,
                            onWordTap: controller.jump,
                            onManualScrollBegan: controller.beginManualScroll,
                            onManualScrollEnded: controller.finishManualScroll,
                            onSpeedAdjustmentBegan: controller.beginScrollSpeedAdjustment,
                            onSpeedAdjustmentChanged: { translation, width in
                                controller.updateScrollSpeedAdjustment(
                                    horizontalTranslation: PromptMirrorPresentation.deviceHorizontalTranslation(
                                        from: translation,
                                        isActive: isMirrorActive,
                                        axis: displaySettings.mirrorAxis
                                    ),
                                    viewWidth: width
                                )
                            },
                            onSpeedAdjustmentEnded: finishScrollSpeedAdjustment,
                            emphasizedFont: controller.configuration.fontFamily.emphasizedUIFont(
                                size: effectiveFontPt
                            ),
                            emphasisColor: controller.configuration.resolvedEmphasisUIColor,
                            isDyslexiaFont: controller.configuration.fontFamily == .dyslexia,
                            lineSpacingMultiplier: displaySettings.lineSpacingMultiplier,
                            allowsCameraFocusGestures: canInteractWithCameraFocus && !isFocusModeActive,
                            onCameraFocusWindowTap: handleCameraFocusWindowTap,
                            onCameraFocusLockWindowLongPress: handleCameraFocusLockWindowLongPress,
                            phoneticHints: displaySettings.showPhoneticHints ? controller.phoneticHints : [:],
                            phoneticHintsRevision: controller.phoneticHintsRevision,
                            isCameraBackdrop: controller.showsCamera
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .opacity(stageTextOpacity)
                        .allowsHitTesting(!controller.isPreRollActive && !controller.isLaunchingRecording && !isFocusModeActive)
                        .scaleEffect(
                            x: isMirrorActive ? displaySettings.mirrorAxis.scaleX : 1,
                            y: isMirrorActive ? displaySettings.mirrorAxis.scaleY : 1
                        )
                        .mask {
                            if let zone = displaySafeZoneResult?.safeZoneRect {
                                ZStack(alignment: .topLeading) {
                                    Color.clear
                                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                                        .frame(width: zone.width, height: zone.height)
                                        .offset(x: safeLeading + zone.minX, y: safeTop + zone.minY)
                                }
                            } else {
                                verticalFade
                            }
                        }
                        .animation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.2), value: smartFitResult)
                        .accessibilityHidden(isShowingAnySettingsPanel || controller.isPreRollActive || isFocusModeActive)
                        .accessibilityIdentifier("promptText")
                        .zIndex(0.5)

                        // Side arrows sit crisp and unmasked above the text column margins.
                        if displaySettings.eyeLineIndicatorStyle.showsArrows {
                            EyeLineGuideOverlay(
                                style: displaySettings.eyeLineIndicatorStyle,
                                anchorY: guideAnchorY,
                                lineHeight: activePromptFont.lineHeight,
                                leadingInset: combinedLeadingInset,
                                trailingInset: combinedTrailingInset,
                                accentColor: controller.configuration.textColor.color,
                                isDarkSurface: true,
                                rendersBar: false,
                                rendersArrows: true
                            )
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .ignoresSafeArea()
                            .opacity(stageTextOpacity)
                            .zIndex(0.75)
                        }
                    }

                    if isFocusModeActive {
                        CameraFocusGestureView(
                            onWindowTap: handleCameraFocusWindowTap,
                            onWindowLongPress: handleCameraFocusLockWindowLongPress
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .zIndex(1.0)
                    }

                    if controller.showsCamera, controller.captureController.isCameraAvailable {
                        FocusReticleOverlay(
                            state: controller.captureController.focusExposureState,
                            coordinateBridge: coordinateBridge,
                            topChromeClearance: fullBleedTopClearance
                        )
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .ignoresSafeArea()
                        .clipped()
                        .zIndex(1.5)
                    }

                    if showsZoomPills, isCompactLandscape, showsSessionControls {
                        zoomQuickPills(axis: .vertical)
                            .padding(.trailing, 12)
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .trailing)
                            .accessibilityHidden(isShowingAnySettingsPanel)
                            .zIndex(1.8)
                    }

                    if let displaySafeZoneResult, displaySettings.smartTextFit.showViewingGuide, !controller.isPreRollActive, !controller.isTalkingPoints {
                        CameraSafeZoneGuideOverlay(
                            result: displaySafeZoneResult,
                            preset: displaySettings.smartTextFit.lensPreset,
                            accentColor: DantePalette(colorScheme: .dark).accent,
                            compact: false
                        )
                        .zIndex(1)
                    }

                    if controller.isAdjustingScrollSpeed {
                        scrollSpeedIndicator
                            .allowsHitTesting(false)
                            .zIndex(3)
                    }
                }
                .frame(width: foldLayout?.stage.width, height: foldLayout?.stage.height)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

                if showsSessionControls {
                    VStack(spacing: 0) {
                        Spacer(minLength: 0)

                        bottomControls(
                            isLandscape: controlsSize.width > controlsSize.height,
                            showsInlineZoomPills: showsZoomPills && !isCompactLandscape
                        )
                        .padding(.horizontal, 18)
                        .padding(.bottom, 10)
                        .background {
                            GeometryReader { controlsGeometry in
                                Color.clear.preference(
                                    key: BottomControlOverlayHeightKey.self,
                                    value: controlsGeometry.size.height
                                )
                            }
                        }

                        // On a tabletop the controls sit in the middle of the
                        // half that rests on the table.
                        if foldLayout?.posture == .tabletop {
                            Spacer(minLength: 0)
                        }
                    }
                    .frame(width: foldLayout?.controls.width, height: foldLayout?.controls.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .transition(.opacity)
                    .accessibilityHidden(isShowingAnySettingsPanel)
                    .zIndex(3)
                }

                if controller.isPreRollActive {
                    IOSPreRollOverlayView(
                        remaining: controller.preRollRemaining,
                        total: controller.preRollTotal,
                        isRecordMode: controller.configuration.sessionMode == .record,
                        isMirrorActive: isMirrorActive,
                        mirrorAxis: displaySettings.mirrorAxis,
                        showsControls: !(isMirrorActive && !showsSessionControls),
                        reduceMotion: accessibilityReduceMotion,
                        headlineOverride: controller.hookResetCueHeadline,
                        skipTitleOverride: controller.isHookResetCueActive ? "Next Now" : nil,
                        suppressVoiceOverAnnouncements: controller.isHookResetCueActive
                            && (controller.captureController.isRecording || controller.configuration.followMode.requiresMicrophone),
                        onSkip: { controller.skipPreRoll() },
                        onCancel: { controller.cancelPreRollOrStopRecording() }
                    )
                    .padding(.top, safeAreaTopClearance + 8)
                    .padding(
                        .bottom,
                        (foldLayout == nil && showsSessionControls)
                            ? bottomControlOverlayHeight + 8
                            : 8
                    )
                    .padding(.horizontal, 16)
                    .frame(width: foldLayout?.stage.width, height: foldLayout?.stage.height)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .accessibilityFocused($isPreRollFocused)
                    .accessibilityHidden(isShowingAnySettingsPanel)
                    .zIndex(3.6)
                }

                // Passive status banners sit BELOW settings panels (zIndex 3.5) and
                // never intercept touches or cover the open settings panel.
                if !isShowingAnySettingsPanel {
                    VStack(spacing: 8) {
                        if isFocusModeActive {
                            focusTouchModeBanner
                        }
                        passiveStatusBanners
                            .allowsHitTesting(false)
                    }
                    .padding(.top, safeAreaTopClearance + 8)
                    .padding(.horizontal, 16)
                    .frame(
                        maxWidth: foldLayout?.posture == .book ? stageSize.width : .infinity,
                        maxHeight: .infinity,
                        alignment: .top
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .zIndex(3.5)
                }

                if isShowingAnySettingsPanel {
                    Color.black.opacity(0.24)
                        .ignoresSafeArea()
                        .contentShape(Rectangle())
                        .onTapGesture {
                            dismissAllSettingsPanels()
                        }
                        .accessibilityHidden(true)
                        .zIndex(4)
                }

                if isShowingMirrorSettings {
                    MirrorSessionSettingsPanel(
                        settings: $displaySettings,
                        scrollSpeed: Binding(
                            get: { controller.scrollSpeed },
                            set: { speed in
                                controller.setScrollSpeed(speed)
                                onScrollSpeedChanged(controller.scrollSpeed)
                            }
                        ),
                        canAdjustScrollSpeed: controller.canAdjustScrollSpeed,
                        isReadMode: controller.configuration.sessionMode == .read,
                        isLandscape: isLandscape,
                        // Half of a book is too narrow for two columns.
                        usesColumns: isLandscape && foldLayout?.posture != .book,
                        matchedPhoneticHintCount: controller.phoneticHints.count,
                        showsSessionControls: $showsSessionControls,
                        onClose: {
                            dismissAllSettingsPanels()
                        }
                    )
                    // The panel opens from the top-trailing button, so it stays on
                    // that side of a fold without crossing a tabletop hinge.
                    .frame(
                        width: min(
                            isLandscape ? 680 : 360,
                            max(
                                280,
                                (foldLayout?.posture == .book
                                    ? controlsSize.width
                                    : geometry.size.width) - 32
                            )
                        )
                    )
                    .frame(
                        maxHeight: max(
                            180,
                            (foldLayout?.posture == .tabletop
                                ? stageSize.height
                                : geometry.size.height) - safeAreaTopClearance - 22
                        )
                    )
                    .padding(.top, safeAreaTopClearance + 6)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity))
                    .zIndex(5)
                }

                if isShowingCameraRigSettings {
                    CameraRigSettingsPanel(
                        showsCamera: controller.showsCamera,
                        captureController: controller.captureController,
                        rigSettings: controller.captureRigSettings,
                        usesColumns: isLandscape && foldLayout?.posture != .book,
                        onSelectResolution: { resolution in
                            controller.setCaptureResolution(resolution)
                            announceVoiceOver("\(resolution.label) selected")
                        },
                        onSelectFrameRate: { fps in
                            controller.setCaptureFrameRate(fps)
                            announceVoiceOver("\(fps.rawValue) frames per second")
                        },
                        onEnterFocusTouchMode: {
                            withAnimation(accessibilityReduceMotion ? nil : .snappy) {
                                isShowingCameraRigSettings = false
                                isCameraFocusTouchMode = true
                            }
                            announceVoiceOver("Focus mode active. Tap camera to focus, or use Lock Center Focus.")
                        },
                        onToggleFocusExposureLock: {
                            let willLock = !controller.captureController.focusExposureState.isLocked
                            controller.toggleFocusExposureLock()
                            announceVoiceOver(willLock ? "Focus and exposure locked" : "Focus and exposure unlocked")
                        },
                        onSetExposureBias: { ev in
                            controller.setExposureBias(ev)
                        },
                        onSelectAudioInput: { uid in
                            controller.selectAudioInput(uid: uid)
                            let name = uid.flatMap { id in
                                controller.captureController.availableAudioInputs.first(where: { $0.id == id })?.name
                            } ?? "Automatic"
                            announceVoiceOver("Microphone set to \(name)")
                        },
                        onResetAudioClipLatch: {
                            controller.resetAudioMeterClipLatch()
                        },
                        onToggleSocialSafeZones: { enabled in
                            controller.setShowSocialSafeZones(enabled)
                        },
                        onToggleRuleOfThirds: { enabled in
                            controller.setShowRuleOfThirdsGrid(enabled)
                        },
                        onClose: {
                            dismissAllSettingsPanels(restoreCameraRigFocus: true)
                        }
                    )
                    .frame(
                        width: min(
                            isLandscape ? 680 : 372,
                            max(
                                280,
                                (foldLayout?.posture == .book
                                    ? controlsSize.width
                                    : geometry.size.width) - 32
                            )
                        )
                    )
                    .frame(
                        maxHeight: max(
                            180,
                            (foldLayout?.posture == .tabletop
                                ? stageSize.height
                                : geometry.size.height) - safeAreaTopClearance - 22
                        )
                    )
                    .padding(.top, safeAreaTopClearance + 6)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(.scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity))
                    .zIndex(5)
                }

                if isShowingSmartFitPanel {
                    SmartTextFitSessionPanel(
                        smartTextFit: $displaySettings.smartTextFit,
                        script: controller.prompt.text,
                        baseFontSize: baseFontPt,
                        stageSize: stageSize,
                        bounds: fitBounds,
                        onClose: {
                            dismissAllSettingsPanels()
                        }
                    )
                    .frame(
                        width: min(
                            isLandscape ? 440 : 360,
                            max(
                                280,
                                (foldLayout?.posture == .book
                                    ? controlsSize.width
                                    : geometry.size.width) - 32
                            )
                        )
                    )
                    .frame(
                        maxHeight: max(
                            200,
                            (foldLayout?.posture == .tabletop
                                ? stageSize.height
                                : geometry.size.height) - safeAreaTopClearance - 22
                        )
                    )
                    .padding(.top, safeAreaTopClearance + 6)
                    .padding(.trailing, 16)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                    .transition(
                        accessibilityReduceMotion
                            ? .opacity
                            : .scale(scale: 0.94, anchor: .topTrailing).combined(with: .opacity)
                    )
                    .zIndex(5)
                }

                // Floating top chrome (Adaptive 2-Row: Row 1 controls + Row 2 Pro Rig telemetry)
                VStack(spacing: 0) {
                    topChromeHeader(
                        geometry: geometry,
                        foldLayout: foldLayout,
                        stageWidth: stageSize.width,
                        isMirrorActive: isMirrorActive,
                        activeFontSize: effectiveFontPt
                    )

                    Spacer(minLength: 0)
                }
                .ignoresSafeArea(edges: .top)
                .zIndex(6)
            }
            .coordinateSpace(name: "promptSessionStage")
            .onPreferenceChange(BottomControlOverlayHeightKey.self) { height in
                guard abs(bottomControlOverlayHeight - height) > 0.5 else { return }
                bottomControlOverlayHeight = height
            }
            .onPreferenceChange(CloseControlMaxYKey.self) { maxY in
                guard abs(closeControlMaxY - maxY) > 0.5 else { return }
                closeControlMaxY = maxY
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.ignoresSafeArea())
        }
        .statusBarHidden()
        .persistentSystemOverlays(.hidden)
        .modifier(
            OuterDisplayPromptAccessory(
                isEnabled: Binding(
                    get: {
                        showsScriptOnOuterDisplay
                            && controller.configuration.sessionMode == .record
                    },
                    set: { isEnabled in
                        guard controller.configuration.sessionMode == .record else { return }
                        showsScriptOnOuterDisplay = isEnabled
                    }
                ),
                isAvailable: $isOuterDisplayAvailable
            ) {
                OuterDisplayPromptView(controller: controller, settings: displaySettings)
            }
        )
        .onChange(of: displaySettings) { _, settings in
            onDisplaySettingsChanged(settings)
        }
        .onChange(of: controller.captureRigSettings) { _, rigSettings in
            onCaptureSettingsChanged(rigSettings)
        }
        .onChange(of: controller.showsCamera) { _, showsCamera in
            if !showsCamera {
                isCameraFocusTouchMode = false
            }
        }
        .onChange(of: controller.captureController.isCameraAvailable) { _, available in
            if !available {
                isCameraFocusTouchMode = false
            }
        }
        .onChange(of: showsSessionControls) { _, isVisible in
            if !isVisible { bottomControlOverlayHeight = 0 }
        }
        .onAppear {
            isPromptSessionVisible = true
            controller.onPagesDidUpdate = onPagesDidUpdate
            controller.onHookVariantsDidUpdate = onHookVariantsDidUpdate
            controller.onHookVariantDidUpdate = onHookVariantDidUpdate
            controller.onRequestOpenInlineEdit = {
                openInlineEditSheet()
            }
            updateIdleTimer(for: scenePhase)
            if activeSheet == nil && !isShowingAnySettingsPanel {
                isStageFocused = true
            }
        }
        .task {
            #if DEBUG
            if usesCameraRigPreviewFixture { return }
            #endif
            await controller.prepare()
        }
        .onChange(of: scenePhase) { _, phase in
            updateIdleTimer(for: phase)
            if phase == .active {
                controller.handleSceneDidBecomeActive()
            } else {
                isCameraFocusTouchMode = false
                finishScrollSpeedAdjustment()
                controller.handleSceneBecameInactive()
            }
        }
        .onDisappear {
            finishScrollSpeedAdjustment()
            isCameraFocusTouchMode = false
            isShowingMirrorSettings = false
            isShowingCameraRigSettings = false
            isStageFocused = false
            isShowingSmartFitPanel = false
            if activeSheet == nil {
                isPromptSessionVisible = false
                PromptSessionIdleTimerCoordinator.shared.release(owner: idleTimerOwner)
                controller.shutdown()
            }
        }
        .confirmationDialog(
            "Discard pending recording?",
            isPresented: $isConfirmingDiscard,
            titleVisibility: .visible
        ) {
            Button("Discard Recording", role: .destructive) {
                controller.discardPendingRecording()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("This permanently deletes the recording that has not been saved to Photos.")
        }
        .sheet(
            item: $activeSheet,
            onDismiss: {
                if controller.isInlineEditing {
                    controller.cancelInlineEdit()
                }
                if controller.isReviewingMultiTake {
                    controller.endMultiTakeReview()
                }
                if activeSheet == nil && !isShowingAnySettingsPanel {
                    isStageFocused = true
                }
            }
        ) { sheet in
            switch sheet {
            case .savedRecordings:
                SavedRecordingsGallery(
                    store: controller.captureController.savedRecordingsStore,
                    roughCutOptions: controller.configuration.roughCutOptions,
                    fallbackLocaleIdentifier: controller.configuration.fallbackSpeechLocaleIdentifier
                        ?? controller.configuration.speechLocaleIdentifier,
                    pronunciationDictionaryProvider: { [weak controller] in
                        await MainActor.run { controller?.configuration.pronunciationDictionary }
                    }
                )
            case .inlineEdit:
                if let editContext = controller.inlineEditContext {
                    InlineScriptEditSheet(
                        context: editContext,
                        errorMessage: controller.inlineEditError,
                        showsResumeAction: controller.configuration.sessionMode == .read,
                        onSavePaused: { edited in
                            if controller.commitInlineEdit(editedText: edited, resumeAfterSave: false) {
                                activeSheet = nil
                            }
                        },
                        onSaveAndResume: { edited in
                            if controller.commitInlineEdit(editedText: edited, resumeAfterSave: true) {
                                activeSheet = nil
                            }
                        },
                        onCancel: {
                            controller.cancelInlineEdit()
                            activeSheet = nil
                        }
                    )
                }
            case .multiTakeAssembly:
                MultiTakeAssemblySheet(
                    controller: controller,
                    recordingsStore: controller.captureController.savedRecordingsStore,
                    onDismissComplete: {
                        controller.endMultiTakeReview()
                    }
                )
            }
        }
        .onChange(of: controller.captureController.lastSavedRecording?.assetIdentifier) { _, identifier in
            guard let identifier else {
                isSavedRecordingPlaced = false
                return
            }
            if controller.hasRecordedTimeline {
                controller.captureController.savedRecordingsStore.saveTakeRecord(
                    controller.makeTakeRecord(),
                    for: identifier,
                    options: controller.configuration.roughCutOptions
                )
            }
            guard !accessibilityReduceMotion else {
                isSavedRecordingPlaced = true
                return
            }
            isSavedRecordingPlaced = false
            Task { @MainActor in
                await Task.yield()
                withAnimation(.spring(response: 0.68, dampingFraction: 0.7)) {
                    isSavedRecordingPlaced = true
                }
            }
        }
        .onChange(of: controller.isPreRollActive) { _, isActive in
            if isActive {
                isCameraFocusTouchMode = false
                isShowingMirrorSettings = false
                isShowingCameraRigSettings = false
                isShowingSmartFitPanel = false
                guard !controller.isHookResetCueActive else { return }
                Task { @MainActor in
                    await Task.yield()
                    if controller.isPreRollActive && !controller.isHookResetCueActive {
                        isPreRollFocused = true
                    }
                }
            }
        }
        .onChange(of: controller.isLaunchingRecording) { _, isLaunching in
            if isLaunching {
                isCameraFocusTouchMode = false
                isShowingMirrorSettings = false
                isShowingCameraRigSettings = false
                isShowingSmartFitPanel = false
            }
        }
        .onChange(of: controller.retakeBannerRevision) { _, revision in
            guard revision > 0 else { return }
            withAnimation(.easeOut(duration: 0.16)) {
                showsRetakeBadge = true
            }
            Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(1400))
                if controller.retakeBannerRevision == revision {
                    withAnimation(.easeIn(duration: 0.2)) {
                        showsRetakeBadge = false
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var stageBackground: some View {
        #if DEBUG
        if usesCameraRigPreviewFixture {
            LinearGradient(
                colors: [
                    Color(red: 0.12, green: 0.15, blue: 0.22),
                    Color(red: 0.06, green: 0.08, blue: 0.12),
                    Color(red: 0.03, green: 0.03, blue: 0.05)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .ignoresSafeArea()
            .accessibilityIdentifier("cameraPreview")
        } else {
            liveStageBackground
        }
        #else
        liveStageBackground
        #endif
    }

    @ViewBuilder
    private var liveStageBackground: some View {
        if controller.showsCamera, controller.captureController.isCameraAvailable {
            CameraPreview(
                controller: controller.captureController,
                coordinateBridge: coordinateBridge,
                usesAspectFitFraming: controller.captureRigSettings.showSocialSafeZones
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .ignoresSafeArea()
            .accessibilityIdentifier("cameraPreview")
        } else {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.055, green: 0.055, blue: 0.085), .black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                if controller.showsCamera, controller.isPrepared {
                    VStack(spacing: 12) {
                        Image(systemName: "camera.fill")
                            .font(.system(size: 36, weight: .light))
                        Text(cameraUnavailableMessage)
                            .font(.subheadline.weight(.medium))
                    }
                    .foregroundStyle(.white.opacity(0.2))
                    .accessibilityIdentifier("cameraUnavailablePlaceholder")
                }
            }
        }
    }

    private func topChromeHeader(
        geometry: GeometryProxy,
        foldLayout: PromptFoldLayout?,
        stageWidth: CGFloat,
        isMirrorActive: Bool,
        activeFontSize: CGFloat
    ) -> some View {
        let showsRigButton = controller.showsCamera || controller.captureController.isAudioAvailable
        let showsTelemetryRow = (controller.showsCamera && controller.captureController.isCameraAvailable)
            || controller.captureController.isAudioAvailable
            || (controller.paceSnapshot?.rollingWPM ?? 0) > 0
            || controller.hookStageBadge != nil
        let telemetryWidth = foldLayout?.posture == .book ? stageWidth : geometry.size.width
        let topSafePadding = max(geometry.safeAreaInsets.top, 12)

        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                closeButton
                Spacer(minLength: 0)
                smartFitSettingsButton(activeFontSize: activeFontSize)
                if showsRigButton {
                    cameraRigButton
                }
                if controller.configuration.sessionMode == .read {
                    mirrorSettingsButton(isMirrorActive: isMirrorActive)
                } else {
                    if isOuterDisplayAvailable {
                        outerDisplayButton
                    }
                    displaySettingsButton
                }
            }
            .frame(minHeight: 44)
            .padding(.leading, 24)
            .padding(.trailing, 16)

            if showsTelemetryRow {
                HStack(spacing: 8) {
                    if let badge = controller.hookStageBadge {
                        let isHook = controller.isOnHookStage
                        let accentTint = isHook
                            ? Color(red: 196.0 / 255.0, green: 148.0 / 255.0, blue: 1.0)
                            : Color(red: 74.0 / 255.0, green: 222.0 / 255.0, blue: 128.0 / 255.0)
                        HStack(spacing: 5) {
                            Image(systemName: isHook ? "bolt.horizontal.fill" : "doc.text.fill")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(accentTint)
                            Text(badge)
                                .font(.caption2.monospacedDigit().weight(.heavy))
                                .tracking(0.6)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 10)
                        .frame(minHeight: 30)
                        .background(Color.black.opacity(0.64), in: Capsule())
                        .glassEffect(.regular.tint(.black.opacity(0.28)), in: .capsule)
                        .overlay(
                            Capsule()
                                .stroke(accentTint.opacity(0.65), lineWidth: 1)
                        )
                        .scaleEffect(
                            x: isMirrorActive ? displaySettings.mirrorAxis.scaleX : 1,
                            y: isMirrorActive ? displaySettings.mirrorAxis.scaleY : 1
                        )
                        .padding(.leading, 18)
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(controller.hookStageAccessibilityBadge ?? badge)
                        .accessibilityIdentifier("iosHookStageBadge")
                    }

                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            if controller.showsCamera, controller.captureController.isCameraAvailable {
                                formatStatusPill
                                focusLockStatusPill
                            }

                            if controller.captureController.isAudioAvailable {
                                AudioRigHUDChip(
                                    meterStore: controller.captureController.audioMeterStore,
                                    activeInput: controller.captureController.activeAudioInput,
                                    showsMicName: telemetryWidth >= 360,
                                    onTap: {
                                        guard !isPreRollOrLaunching else { return }
                                        if controller.captureController.audioMeterStore.snapshot.isClippingLatched {
                                            controller.resetAudioMeterClipLatch()
                                        }
                                        openCameraRigSettings()
                                    }
                                )
                                .disabled(isPreRollOrLaunching)
                                .opacity(isPreRollOrLaunching ? 0.45 : 1)
                            }

                            if let snapshot = controller.paceSnapshot, snapshot.rollingWPM > 0 {
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(iosPaceIndicatorColor(for: snapshot.status))
                                        .frame(width: 6, height: 6)
                                    Text(snapshot.compactReadout)
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(.white.opacity(0.94))
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 10)
                                .frame(minHeight: 30)
                                .background(.black.opacity(0.46), in: Capsule())
                                .glassEffect(.regular.tint(.black.opacity(0.24)), in: .capsule)
                            }
                        }
                        .padding(.leading, controller.hookStageBadge == nil ? 18 : 0)
                        .padding(.trailing, 18)
                    }
                }
                .frame(minHeight: 44)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: foldLayout?.posture == .book ? stageWidth : .infinity, alignment: .leading)
                .accessibilityHidden(isShowingAnySettingsPanel)
            }
        }
        .padding(.top, topSafePadding)
        .background {
            GeometryReader { closeGeometry in
                Color.clear.preference(
                    key: CloseControlMaxYKey.self,
                    value: closeGeometry.frame(in: .named("promptSessionStage")).maxY
                )
            }
        }
    }

    private var formatStatusPill: some View {
        Button {
            openCameraRigSettings()
        } label: {
            HStack(spacing: 4) {
                Text(controller.captureController.activeResolution.shortLabel)
                Text("·")
                    .foregroundStyle(.white.opacity(0.55))
                Text(controller.captureController.activeFrameRate.shortLabel)
            }
            .font(.caption2.monospacedDigit().weight(.bold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(minHeight: 30)
            .background(.black.opacity(0.46), in: Capsule())
            .glassEffect(.regular.tint(.black.opacity(0.24)).interactive(), in: .capsule)
            .overlay {
                Capsule()
                    .stroke(.white.opacity(0.16), lineWidth: 1)
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityLabel(
            "Video format: \(controller.captureController.activeResolution.label) at \(controller.captureController.activeFrameRate.rawValue) frames per second"
        )
        .accessibilityHint("Double tap to adjust resolution and frame rate")
        .accessibilityIdentifier("videoFormatStatusPill")
    }

    private var focusLockStatusPill: some View {
        let isLocked = controller.captureController.focusExposureState.isLocked
        return Button {
            guard !isPreRollOrLaunching else { return }
            if isLocked {
                controller.toggleFocusExposureLock()
                announceVoiceOver("Focus and exposure unlocked")
            } else {
                withAnimation(accessibilityReduceMotion ? nil : .snappy) {
                    isShowingCameraRigSettings = false
                    isShowingMirrorSettings = false
                    isShowingSmartFitPanel = false
                    isCameraFocusTouchMode.toggle()
                }
                if isCameraFocusTouchMode {
                    announceVoiceOver("Focus mode active. Tap camera to focus, or use Lock Center Focus.")
                }
            }
        } label: {
            Group {
                if isLocked {
                    HStack(spacing: 4) {
                        Image(systemName: "lock.fill")
                            .font(.system(size: 10, weight: .bold))
                        Text("AE/AF LOCK")
                            .font(.system(size: 10, weight: .heavy, design: .rounded))
                    }
                    .foregroundStyle(.black)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .background(Self.amberLockFill, in: Capsule())
                } else {
                    HStack(spacing: 5) {
                        Image(systemName: "viewfinder")
                            .font(.system(size: 11, weight: .semibold))
                        Text(isCameraFocusTouchMode ? "Focusing" : "Focus")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(isCameraFocusTouchMode ? Self.amberLockFill : .white)
                    .padding(.horizontal, 10)
                    .frame(minHeight: 30)
                    .background(.black.opacity(0.46), in: Capsule())
                    .glassEffect(.regular.tint(.black.opacity(0.24)).interactive(), in: .capsule)
                    .overlay {
                        Capsule()
                            .stroke(
                                isCameraFocusTouchMode ? Self.amberLockFill.opacity(0.85) : .white.opacity(0.16),
                                lineWidth: 1
                            )
                    }
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityLabel(isLocked ? "Auto exposure and focus locked" : "Camera focus mode")
        .accessibilityValue(isLocked ? "Locked" : (isCameraFocusTouchMode ? "Active" : "Automatic"))
        .accessibilityHint(
            isLocked
                ? "Double tap to unlock focus and exposure"
                : "Double tap to tap anywhere on the camera preview to focus or lock exposure"
        )
        .accessibilityIdentifier("focusLockStatusPill")
    }

    private var focusTouchModeBanner: some View {
        let bannerLayout = dynamicTypeSize.isAccessibilitySize
            ? AnyLayout(VStackLayout(spacing: 6))
            : AnyLayout(HStackLayout(spacing: 8))

        return bannerLayout {
            Text("Tap subject to focus · Hold to lock")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.white)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                .minimumScaleFactor(0.82)

            HStack(spacing: 8) {
                Button {
                    controller.focusAndExpose(atDevicePoint: CGPoint(x: 0.5, y: 0.5), lock: true)
                    announceVoiceOver("Focus and exposure locked at center")
                } label: {
                    Text("Lock Center")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Self.amberLockFill, in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Lock center focus and exposure")
                .accessibilityIdentifier("lockCenterFocusButton")

                Button {
                    withAnimation(accessibilityReduceMotion ? nil : .snappy) {
                        isCameraFocusTouchMode = false
                    }
                    announceVoiceOver("Focus mode closed")
                } label: {
                    Text("Done")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.white.opacity(0.18), in: Capsule())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("doneFocusModeButton")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
        .background(.black.opacity(0.68), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .glassEffect(.regular.tint(.black.opacity(0.32)), in: .rect(cornerRadius: 22))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .stroke(Self.amberLockFill.opacity(0.65), lineWidth: 1)
        }
        .accessibilityIdentifier("cameraFocusModeBanner")
    }

    @ViewBuilder
    private var passiveStatusBanners: some View {
        VStack(spacing: 8) {
            if controller.captureController.isInterrupted {
                Label("Camera session interrupted", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.black)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Self.amberLockFill, in: Capsule())
                    .accessibilityIdentifier("sessionInterruptedBanner")
            }

            if let notice = controller.captureController.sessionNoticeMessage {
                Label(notice, systemImage: "info.circle.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.64), in: Capsule())
                    .glassEffect(.regular.tint(.black.opacity(0.35)), in: .capsule)
                    .lineLimit(2)
                    .accessibilityIdentifier("sessionNoticeBanner")
            }

            if let toast = controller.captureController.audioRouteToastMessage {
                Label(toast, systemImage: controller.captureController.activeAudioInput?.kind.systemImage ?? "mic.fill")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(.black.opacity(0.64), in: Capsule())
                    .glassEffect(.regular.tint(.black.opacity(0.32)), in: .capsule)
                    .accessibilityIdentifier("audioRouteToastBanner")
            }
        }
    }

    private var cameraRigButton: some View {
        Button {
            if isShowingCameraRigSettings {
                dismissAllSettingsPanels(restoreCameraRigFocus: true)
            } else {
                openCameraRigSettings()
            }
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.46), in: Circle())
                .glassEffect(
                    .regular
                        .tint(
                            isShowingCameraRigSettings
                                ? Color.accentColor.opacity(0.38)
                                : Color.black.opacity(0.18)
                        )
                        .interactive(),
                    in: .circle
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityFocused($isCameraRigButtonFocused)
        .accessibilityLabel(controller.showsCamera ? "Camera and audio rig settings" : "Audio rig settings")
        .accessibilityValue(isShowingCameraRigSettings ? "Open" : "Closed")
        .accessibilityIdentifier("cameraRigSettingsButton")
        .accessibilityHidden(isShowingAnySettingsPanel)
    }

    private func zoomQuickPills(axis: Axis) -> some View {
        let presets = controller.captureController.availableZoomPresets
        let active = controller.captureController.activeZoomPreset
        let isDisabled = isPreRollOrLaunching
            || controller.captureController.isSwitchingCamera
            || controller.captureController.isConfiguringFormat

        let content = ForEach(presets) { preset in
            let isSelected = active == preset
            Button {
                controller.selectZoomPreset(preset)
                announceVoiceOver("Zoom \(preset.accessibilityLabel)")
            } label: {
                Text(preset.label)
                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .foregroundStyle(isSelected ? .black : .white)
                    .frame(width: 34, height: 34)
                    .background(
                        isSelected ? Self.amberLockFill : Color.white.opacity(0.10),
                        in: Circle()
                    )
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .disabled(isDisabled)
            .opacity(isDisabled ? 0.45 : 1.0)
            .accessibilityLabel(preset.accessibilityLabel)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityIdentifier("zoomPreset_\(preset.rawValue)")
        }

        return Group {
            if axis == .horizontal {
                HStack(spacing: 2) { content }
                    .padding(.horizontal, 4)
            } else {
                VStack(spacing: 2) { content }
                    .padding(.vertical, 4)
            }
        }
        .background(.black.opacity(0.46), in: Capsule())
        .glassEffect(.regular.tint(.black.opacity(0.24)), in: .capsule)
        .overlay {
            Capsule().stroke(.white.opacity(0.16), lineWidth: 1)
        }
    }

    private var closeButton: some View {
        Button {
            closeSession()
        } label: {
            HStack(spacing: 7) {
                if isClosing {
                    ProgressView()
                        .controlSize(.small)
                        .tint(.white)
                }
                Text("Close")
            }
            .font(.body.weight(.semibold))
            .foregroundStyle(.white)
            .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isClosing)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("closeSessionButton")
        .accessibilityHidden(isShowingAnySettingsPanel)
    }

    private func iosPaceIndicatorColor(for status: PaceStatus) -> Color {
        let palette = DantePalette(colorScheme: .dark)
        switch status {
        case .onPace: return palette.statusSuccess
        case .slow:   return palette.statusWarning
        case .fast:   return palette.accent
        }
    }

    private var isPreRollOrLaunching: Bool {
        controller.isPreRollActive || controller.isLaunchingRecording
    }

    private func smartFitSettingsButton(activeFontSize: CGFloat) -> some View {
        let isActive = isShowingSmartFitPanel || displaySettings.smartTextFit.isEnabled
        return Button {
            withAnimation(accessibilityReduceMotion ? nil : .snappy) {
                isCameraFocusTouchMode = false
                isShowingCameraRigSettings = false
                isShowingMirrorSettings = false
                isShowingSmartFitPanel.toggle()
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "viewfinder")
                    .font(.system(size: 12, weight: .semibold))
                Text("\(Int(activeFontSize.rounded()))pt")
                    .font(.caption2.monospacedDigit().weight(.semibold))
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(.black.opacity(0.46), in: Capsule())
            .glassEffect(
                .regular
                    .tint(
                        isActive
                            ? Color.accentColor.opacity(0.32)
                            : Color.black.opacity(0.12)
                    )
                    .interactive(),
                in: .capsule
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityLabel("Smart Text Fit")
        .accessibilityValue("\(Int(activeFontSize.rounded())) points")
        .accessibilityIdentifier("smartFitSessionSettingsButton")
        .accessibilityHidden(isShowingAnySettingsPanel)
    }

    private func mirrorSettingsButton(isMirrorActive: Bool) -> some View {
        Button {
            withAnimation(accessibilityReduceMotion ? nil : .snappy) {
                isCameraFocusTouchMode = false
                isShowingCameraRigSettings = false
                isShowingSmartFitPanel = false
                isShowingMirrorSettings.toggle()
                if isShowingMirrorSettings {
                    isStageFocused = false
                } else if activeSheet == nil {
                    isStageFocused = true
                }
            }
        } label: {
            Image(systemName: "arrow.left.and.right")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.46), in: Circle())
                .glassEffect(
                    .regular
                        .tint(
                            (isShowingMirrorSettings || isMirrorActive)
                                ? Color.accentColor.opacity(0.32)
                                : Color.black.opacity(0.12)
                        )
                        .interactive(),
                    in: .circle
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityLabel("Mirror settings")
        .accessibilityValue(isMirrorActive ? "Mirror active" : "Mirror inactive")
        .accessibilityIdentifier("mirrorSessionSettingsButton")
        .accessibilityHidden(isShowingAnySettingsPanel)
    }

    /// Turns the script on iPhone Duo's outer display on or off. It appears only
    /// while the system can show that display during capture.
    private var outerDisplayButton: some View {
        Button {
            showsScriptOnOuterDisplay.toggle()
        } label: {
            Image(systemName: outerDisplaySymbolName)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.46), in: Circle())
                .glassEffect(
                    .regular
                        .tint(
                            showsScriptOnOuterDisplay
                                ? Color.accentColor.opacity(0.32)
                                : Color.black.opacity(0.12)
                        )
                        .interactive(),
                    in: .circle
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityLabel("Script on outer display")
        .accessibilityValue(showsScriptOnOuterDisplay ? "On" : "Off")
        .accessibilityAddTraits(.isToggle)
        .accessibilityIdentifier("outerDisplayScriptButton")
        .accessibilityHidden(isShowingAnySettingsPanel)
    }

    private var outerDisplaySymbolName: String {
        #if DANTE_ENABLE_IOS27_DUO
        if #available(iOS 27.2, *) {
            "iphone.duo.rear.camera"
        } else {
            "iphone.rear.camera"
        }
        #else
        "iphone.rear.camera"
        #endif
    }

    private func multiTakeSceneStrip(session: MultiTakeSession) -> some View {
        let locked = !controller.canSwitchScene
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(session.scenes) { scene in
                    let isSelected = scene.index == controller.activeSceneIndex
                    let takeCount = session.takes(for: scene.id).count
                    Button {
                        controller.selectScene(at: scene.index)
                    } label: {
                        HStack(spacing: 5) {
                            if takeCount > 0 {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2.weight(.bold))
                                    .foregroundStyle(.green)
                            }
                            Text("S\(scene.index + 1)")
                                .font(.caption.weight(.bold).monospacedDigit())
                            if takeCount > 0 {
                                Text("×\(takeCount)")
                                    .font(.caption2.weight(.semibold).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.75))
                            }
                        }
                        .foregroundStyle(isSelected ? .white : .white.opacity(0.78))
                        .padding(.horizontal, 12)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(
                            isSelected ? Color.accentColor : Color.black.opacity(0.46),
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(isSelected ? Color.white.opacity(0.35) : Color.white.opacity(0.16), lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(locked)
                    .opacity(locked && !isSelected ? 0.45 : 1)
                    .accessibilityLabel("Scene \(scene.index + 1), \(takeCount) recorded takes")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .accessibilityIdentifier("multiTakeScenePill_\(scene.index)")
                }
            }
            .padding(.horizontal, 4)
        }
        .frame(maxWidth: 500)
    }

    private var displaySettingsButton: some View {
        Button {
            withAnimation(accessibilityReduceMotion ? nil : .snappy) {
                isCameraFocusTouchMode = false
                isShowingCameraRigSettings = false
                isShowingSmartFitPanel = false
                isShowingMirrorSettings.toggle()
            }
        } label: {
            Image(systemName: "textformat.size")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: 30, height: 30)
                .background(.black.opacity(0.46), in: Circle())
                .glassEffect(
                    .regular
                        .tint(
                            isShowingMirrorSettings
                                ? Color.accentColor.opacity(0.32)
                                : Color.black.opacity(0.12)
                        )
                        .interactive(),
                    in: .circle
                )
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isPreRollOrLaunching)
        .opacity(isPreRollOrLaunching ? 0.45 : 1)
        .accessibilityLabel("Display ergonomics settings")
        .accessibilityIdentifier("recordDisplaySettingsButton")
        .accessibilityHidden(isShowingAnySettingsPanel)
    }

    private func bottomControls(
        isLandscape: Bool,
        showsInlineZoomPills: Bool
    ) -> some View {
        VStack(spacing: isLandscape ? 8 : 12) {
            if showsInlineZoomPills {
                zoomQuickPills(axis: .horizontal)
            }

            if controller.isMultiTakeActive, let session = controller.multiTakeSession {
                multiTakeSceneStrip(session: session)
            } else if !controller.isTalkingPoints && controller.pageCount > 1 {
                HStack(spacing: 8) {
                    Button {
                        controller.goToPreviousPage()
                    } label: {
                        Image(systemName: "chevron.left")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(controller.hasPreviousPage && !isPreRollOrLaunching ? 0.9 : 0.3))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.hasPreviousPage || isPreRollOrLaunching)
                    .accessibilityLabel("Previous page")
                    .accessibilityIdentifier("sessionPreviousPageButton")

                    HStack(spacing: 5) {
                        Text("Page \(controller.currentPageIndex + 1)/\(controller.pageCount)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.white.opacity(0.92))
                        if let title = controller.currentPageTitle {
                            Text("· \(title)")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.white.opacity(0.68))
                                .lineLimit(1)
                        }
                    }

                    Button {
                        controller.goToNextPage()
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(controller.hasNextPage && !isPreRollOrLaunching ? 0.9 : 0.3))
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.hasNextPage || isPreRollOrLaunching)
                    .accessibilityLabel("Next page")
                    .accessibilityIdentifier("sessionNextPageButton")
                }
                .padding(.horizontal, 6)
                .frame(minHeight: 44)
                .glassEffect(.regular.tint(.black.opacity(0.24)), in: .capsule)
                .frame(maxWidth: isLandscape ? 500 : .infinity)
            }

            if !controller.isMultiTakeActive && !controller.isTalkingPoints && controller.isFinished && controller.hasNextPage {
                Button {
                    controller.goToNextPage()
                } label: {
                    HStack(spacing: 6) {
                        Text(controller.nextPageTitle.map { "Next: \($0)" } ?? "Next Page")
                            .font(.subheadline.weight(.semibold))
                            .lineLimit(1)
                        Image(systemName: "arrow.right")
                            .font(.caption.weight(.bold))
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                }
                .buttonStyle(.glassProminent)
                .tint(Color.accentColor)
                .frame(minHeight: 44)
                .accessibilityIdentifier("sessionNextChapterCTA")
            }

            HStack(spacing: 6) {
                if controller.configuration.audioAnalysisEnabled && controller.activeFollowMode != .classic {
                    AudioMeter(follower: controller.speechFollower)
                        .frame(width: 82, height: 18)
                }

                ProgressView(value: controller.progress)
                    .tint(controller.configuration.textColor.color)

                Text("\(Int(controller.progress * 100))%")
                    .font(.caption2.monospacedDigit().weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 34, alignment: .trailing)

                if controller.canEditInline {
                    Button {
                        openInlineEditSheet()
                    } label: {
                        Image(systemName: "pencil.line")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.9))
                            .frame(width: 28, height: 28)
                            .background(.white.opacity(0.14), in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(controller.isTalkingPoints ? "Edit current card" : "Edit current line")
                    .accessibilityIdentifier("inlineQuickEditButton")
                }

                if controller.configuration.sessionMode == .record,
                   controller.effectiveCharacterCount > 0,
                   !controller.captureController.isRecording,
                   !isPreRollOrLaunching {
                    Button {
                        controller.restartScriptToTop()
                    } label: {
                        Image(systemName: "backward.end.fill")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .frame(width: 28, height: 28)
                            .background(.white.opacity(0.12), in: Circle())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Restart script from top")
                    .accessibilityIdentifier("restartRecordScriptButton")
                }

                Button {
                    controller.rewindSentence()
                } label: {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .frame(width: 28, height: 28)
                        .background(.white.opacity(0.12), in: Circle())
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isPreRollOrLaunching)
                .opacity(isPreRollOrLaunching ? 0.4 : 1)
                .accessibilityLabel(controller.isTalkingPoints ? "Restart card or go back" : "Rewind sentence")
                .accessibilityIdentifier("rewindSentenceButton")
            }
            .padding(.horizontal, 12)
            .frame(minHeight: 44)
            .glassEffect(.regular.tint(.black.opacity(0.2)), in: .capsule)
            .frame(maxWidth: isLandscape ? 500 : .infinity)
            .frame(maxWidth: .infinity)

            if showsRetakeBadge {
                HStack(spacing: 5) {
                    Image(systemName: "arrow.counterclockwise")
                        .font(.caption2.weight(.semibold))
                    Text("Retake · rewound")
                        .font(.caption2.weight(.semibold))
                }
                .foregroundStyle(DantePalette(colorScheme: .dark).accent)
                .padding(.horizontal, 10)
                .padding(.vertical, 4)
                .background(
                    Capsule()
                        .fill(DantePalette(colorScheme: .dark).accentSubtle)
                )
                .transition(.opacity)
            } else if controller.activeFollowMode == .wordTracking,
               !controller.speechFollower.lastSpokenText.isEmpty {
                Text(controller.speechFollower.lastSpokenText.split(separator: " ").suffix(4).joined(separator: " "))
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.55))
                    .lineLimit(1)
                    .transition(.opacity)
                    .frame(maxWidth: isLandscape ? 500 : .infinity)
            }

            if controller.configuration.sessionMode == .record {
                if !controller.isMultiTakeActive && controller.captureController.canRetrySave {
                    GlassEffectContainer(spacing: 10) {
                        HStack(spacing: 10) {
                            Button("Retry Save") {
                                Task { await controller.retrySaving() }
                            }
                            .buttonStyle(.glassProminent)
                            .tint(Color.accentColor)
                            .frame(minHeight: 44)
                            .accessibilityIdentifier("retrySaveButton")

                            Button(role: .destructive) {
                                isConfirmingDiscard = true
                            } label: {
                                Image(systemName: "trash")
                                    .frame(width: 44, height: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.glass)
                            .accessibilityLabel("Discard pending recording")
                            .accessibilityIdentifier("discardPendingRecordingButton")
                        }
                    }
                    .font(.subheadline.weight(.semibold))
                }

                sessionFeedback(isLandscape: isLandscape)

                // Keep the recording row after every state-dependent view.
                // The bottom status has a fixed height, so clearing a saved
                // banner or showing recovery controls cannot move the record
                // button when capture changes state.
                recordingControls
            } else {
                GlassEffectContainer(spacing: 18) {
                    HStack(spacing: 18) {
                        Button {
                            Task { await controller.toggleCameraVisibility() }
                        } label: {
                            Image(systemName: controller.showsCamera ? "camera.fill" : "camera")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.glass)
                        .disabled(isPreRollOrLaunching)
                        .accessibilityLabel(controller.showsCamera ? "Hide camera" : "Show camera")
                        .accessibilityIdentifier("sessionCameraToggle")

                        Button {
                            controller.toggleReadPause()
                        } label: {
                            Image(systemName: controller.isPreRollActive ? "play.fill" : (controller.isPromptRunning ? "pause.fill" : "play.fill"))
                                .font(.system(size: 22, weight: .bold))
                                .frame(width: 58, height: 52)
                        }
                        .buttonStyle(.glassProminent)
                        .tint(Color.accentColor)
                        .disabled(!controller.canStartPrompt || controller.isFinished)
                        .accessibilityLabel(controller.isPreRollActive ? "Start now" : (controller.isPromptRunning ? "Pause" : "Play"))
                        .accessibilityIdentifier("playPauseButton")

                        Button {
                            controller.jump(to: 0)
                        } label: {
                            Image(systemName: "backward.end.fill")
                                .frame(width: 44, height: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.glass)
                        .disabled(isPreRollOrLaunching)
                        .accessibilityLabel("Restart script")
                        .accessibilityIdentifier("restartScriptButton")
                    }
                }

                sessionFeedback(isLandscape: isLandscape)
            }

            bottomStatus
                .frame(maxWidth: isLandscape ? 500 : .infinity)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
    }

    private func openInlineEditSheet() {
        guard controller.canEditInline else { return }
        isCameraFocusTouchMode = false
        isShowingMirrorSettings = false
        isShowingCameraRigSettings = false
        isStageFocused = false
        if controller.beginInlineEdit() != nil {
            activeSheet = .inlineEdit
        } else {
            isStageFocused = true
        }
    }

    private func openMultiTakeAssemblySheet() {
        guard controller.isMultiTakeActive,
              controller.captureController.recordingState == .idle,
              !isPreRollOrLaunching else { return }
        isCameraFocusTouchMode = false
        isShowingMirrorSettings = false
        isShowingCameraRigSettings = false
        isStageFocused = false
        controller.beginMultiTakeReview()
        activeSheet = .multiTakeAssembly
    }

    private func handleStageKeyPress(_ press: KeyPress) -> KeyPress.Result {
        switch press.key {
        case .space:
            controller.handleHardwareAction(.togglePause)
            return .handled
        case .leftArrow:
            controller.handleHardwareAction(.rewindSentence)
            return .handled
        case .rightArrow:
            controller.handleHardwareAction(.nextPage)
            return .handled
        case .upArrow:
            controller.handleHardwareAction(.speedUp)
            return .handled
        case .downArrow:
            controller.handleHardwareAction(.speedDown)
            return .handled
        default:
            let chars = press.characters.lowercased()
            let cleanModifiers = press.modifiers.intersection([.command, .option, .control, .shift])
            if chars == "e", cleanModifiers.isEmpty || cleanModifiers == .command {
                if controller.canEditInline {
                    openInlineEditSheet()
                    return .handled
                }
            } else if chars == "m", cleanModifiers.isEmpty {
                controller.handleHardwareAction(.dropMarker)
                return .handled
            }
            return .ignored
        }
    }

    private func handleCameraFocusWindowTap(_ windowPoint: CGPoint) {
        guard let devicePoint = coordinateBridge.devicePoint(forWindowPoint: windowPoint) else { return }
        controller.focusAndExpose(atDevicePoint: devicePoint, lock: false)
    }

    private func handleCameraFocusLockWindowLongPress(_ windowPoint: CGPoint) {
        guard let devicePoint = coordinateBridge.devicePoint(forWindowPoint: windowPoint) else { return }
        controller.focusAndExpose(atDevicePoint: devicePoint, lock: true)
        announceVoiceOver("Focus and exposure locked")
    }

    private func openCameraRigSettings() {
        guard !isPreRollOrLaunching else { return }
        withAnimation(accessibilityReduceMotion ? nil : .snappy) {
            isCameraFocusTouchMode = false
            isShowingMirrorSettings = false
            isShowingSmartFitPanel = false
            isShowingCameraRigSettings = true
            isStageFocused = false
        }
    }

    private func dismissAllSettingsPanels(restoreCameraRigFocus: Bool = false) {
        withAnimation(accessibilityReduceMotion ? nil : .snappy) {
            isShowingMirrorSettings = false
            isShowingCameraRigSettings = false
            isShowingSmartFitPanel = false
        }
        if activeSheet == nil {
            isStageFocused = true
        }
        if restoreCameraRigFocus {
            Task { @MainActor in
                await Task.yield()
                isCameraRigButtonFocused = true
            }
        }
    }

    private func announceVoiceOver(_ message: String) {
        guard !controller.captureController.isRecording && !controller.isLaunchingRecording else { return }
        let now = ProcessInfo.processInfo.systemUptime
        guard now - lastAnnouncementTime >= 0.4 else { return }
        lastAnnouncementTime = now
        AccessibilityNotification.Announcement(message).post()
    }

    private var recordingControls: some View {
        GeometryReader { controlsGeometry in
            let sideControlSize: CGFloat = 58
            let recordControlSize: CGFloat = 84
            let controlSpacing: CGFloat = 12
            let preferredSideOffset = recordControlSize / 2 + controlSpacing + sideControlSize / 2
            let sideOffset = min(
                preferredSideOffset,
                max(0, controlsGeometry.size.width / 2 - sideControlSize / 2)
            )
            let canSwitchCamera = controller.canSwitchCamera

            ZStack {
                if controller.isMultiTakeActive, let session = controller.multiTakeSession {
                    multiTakeAssembleButton(session: session)
                        .offset(x: -sideOffset)
                } else {
                    savedRecordingsButton(dropOffset: sideOffset)
                        .offset(x: -sideOffset)
                }

                RecordButton(
                    recordingState: controller.captureController.recordingState,
                    canStartRecording: controller.canRecord,
                    isCountingDown: controller.isPreRollActive && !controller.isHookResetCueActive,
                    countdownRemaining: controller.preRollRemaining,
                    isLaunchingRecording: controller.isLaunchingRecording,
                    reduceMotion: accessibilityReduceMotion,
                    action: { Task { await controller.toggleRecording() } }
                )

                Button {
                    controller.switchCamera()
                } label: {
                    RecordSideControlSurface {
                        RecordSideControlSymbol(
                            systemName: "arrow.triangle.2.circlepath.camera.fill"
                        )
                    }
                }
                .buttonStyle(.plain)
                .disabled(!canSwitchCamera)
                .opacity(canSwitchCamera ? 1 : 0.45)
                .accessibilityLabel("Switch camera")
                .accessibilityIdentifier("switchCameraButton")
                .offset(x: sideOffset)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(height: 84)
        .frame(maxWidth: .infinity)
    }

    private func multiTakeAssembleButton(session: MultiTakeSession) -> some View {
        let recordedCount = session.completedSceneCount
        let isDisabled = controller.captureController.recordingState != .idle || isPreRollOrLaunching || recordedCount == 0
        return Button {
            openMultiTakeAssemblySheet()
        } label: {
            RecordSideControlSurface {
                VStack(spacing: 2) {
                    Image(systemName: "film.stack")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(.white)
                    Text("\(recordedCount)/\(session.scenes.count)")
                        .font(.system(size: 10, weight: .bold).monospacedDigit())
                        .foregroundStyle(recordedCount > 0 ? Color.accentColor : .white.opacity(0.65))
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.45 : 1)
        .accessibilityLabel("Assemble and export \(recordedCount) of \(session.scenes.count) recorded scenes")
        .accessibilityIdentifier("multiTakeAssembleButton")
    }

    @ViewBuilder
    private func savedRecordingsButton(dropOffset: CGFloat) -> some View {
        let isGalleryDisabled = controller.captureController.recordingState != .idle || isPreRollOrLaunching
        if let savedRecording = controller.captureController.lastSavedRecording,
           controller.captureController.savedRecordingsStore.recordedAssetIdentifiers.contains(
               savedRecording.assetIdentifier
           ) {
            Button {
                isStageFocused = false
                activeSheet = .savedRecordings
            } label: {
                SavedRecordingThumbnail(image: savedRecording.thumbnail)
            }
            .buttonStyle(.plain)
            .disabled(isGalleryDisabled)
            .offset(
                x: isSavedRecordingPlaced ? 0 : dropOffset,
                y: isSavedRecordingPlaced ? 0 : -24
            )
            .scaleEffect(isSavedRecordingPlaced ? 1 : 0.28)
            .rotationEffect(.degrees(isSavedRecordingPlaced ? 0 : 14))
            .opacity(isSavedRecordingPlaced ? (isGalleryDisabled ? 0.45 : 1) : 0.15)
            .allowsHitTesting(isSavedRecordingPlaced)
            .accessibilityLabel("Show Dante recordings")
            .accessibilityHint("Opens videos saved by Dante for Creators in Photos")
            .accessibilityIdentifier("savedRecordingsButton")
        } else if controller.captureController.savedRecordingsStore.hasRememberedRecordings {
            Button {
                isStageFocused = false
                activeSheet = .savedRecordings
            } label: {
                SavedRecordingsLibraryIcon()
            }
            .buttonStyle(.plain)
            .disabled(isGalleryDisabled)
            .opacity(isGalleryDisabled ? 0.45 : 1)
            .accessibilityLabel("Show Dante recordings")
            .accessibilityHint("Opens videos saved by Dante for Creators in Photos")
            .accessibilityIdentifier("savedRecordingsButton")
        } else {
            Color.clear
                .frame(width: 58, height: 58)
                .accessibilityHidden(true)
        }
    }

    private var bottomStatus: some View {
        HStack(spacing: 6) {
            if controller.captureController.isActivelyRecording {
                Circle()
                    .fill(.red)
                    .frame(width: 6, height: 6)
            }

            Text(controller.statusText)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.caption2.weight(.medium).monospacedDigit())
        .foregroundStyle(.white.opacity(0.68))
        .frame(minHeight: 16)
        .accessibilityIdentifier("sessionStatus")
    }

    @ViewBuilder
    private func sessionFeedback(isLandscape: Bool) -> some View {
        if let message = controller.errorMessage {
            errorBanner(message)
                .frame(maxWidth: isLandscape ? 500 : .infinity)
        } else if let saved = controller.captureController.lastSavedMessage {
            savedBanner(saved)
                .frame(maxWidth: isLandscape ? 500 : .infinity)
        }
    }

    private var verticalFade: some View {
        LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: .white, location: 0.07),
                .init(color: .white, location: 0.9),
                .init(color: .clear, location: 1)
            ],
            startPoint: .top,
            endPoint: .bottom
        )
    }

    private var scrollSpeedIndicator: some View {
        HStack(spacing: 12) {
            Image(systemName: "chevron.left")
            Text(String(format: "%.1f words/s", controller.scrollSpeed))
                .font(.headline.monospacedDigit())
            Image(systemName: "chevron.right")
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18)
        .frame(height: 50)
        .glassEffect(.regular.tint(.black.opacity(0.38)), in: .capsule)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Scroll speed")
        .accessibilityValue(String(format: "%.1f words per second", controller.scrollSpeed))
        .accessibilityIdentifier("scrollSpeedSwipeIndicator")
    }

    private func responsiveFontSize(isLandscape: Bool) -> CGFloat {
        displaySettings.fontSize.pointSize * (isLandscape ? 0.86 : 1)
    }

    private func errorBanner(_ message: String) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .accessibilityHidden(true)
                Text(message)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack(spacing: 8) {
                if controller.activeFollowMode != .classic {
                    Button {
                        controller.switchToClassicFallback()
                    } label: {
                        Label("Switch to Classic Auto-Scroll", systemImage: "play.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.black)
                            .padding(.horizontal, 12)
                            .frame(minHeight: 44)
                            .background(.white, in: Capsule())
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("sessionSwitchToClassicButton")
                }

                Button {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                } label: {
                    Label("Open Settings", systemImage: "gearshape.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .frame(minHeight: 44)
                        .background(.white.opacity(0.22), in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sessionErrorOpenSettingsButton")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 12)
        .background(.red.opacity(0.62), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .glassEffect(.regular.tint(.red.opacity(0.42)), in: .rect(cornerRadius: 16))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(.white.opacity(0.22), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sessionErrorBanner")
    }

    private func savedBanner(_ message: String) -> some View {
        Label(message, systemImage: "checkmark.circle.fill")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .glassEffect(.regular.tint(.green.opacity(0.35)), in: .capsule)
            .accessibilityIdentifier("savedToPhotosBanner")
    }

    private func closeSession() {
        guard !isClosing else { return }
        isClosing = true
        Task {
            await controller.finish()
            dismiss()
        }
    }

    private func finishScrollSpeedAdjustment() {
        guard controller.isAdjustingScrollSpeed else { return }
        controller.finishScrollSpeedAdjustment()
        onScrollSpeedChanged(controller.scrollSpeed)
    }

    private func updateIdleTimer(for phase: ScenePhase) {
        PromptSessionIdleTimerCoordinator.shared.update(
            isActive: isPromptSessionVisible && phase == .active,
            owner: idleTimerOwner
        )
    }

    private var cameraUnavailableMessage: String {
        #if targetEnvironment(simulator)
        "Camera unavailable in Simulator"
        #else
        "Camera unavailable"
        #endif
    }
}

private struct MirrorSessionSettingsPanel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Binding var settings: PromptDisplaySettings
    let scrollSpeed: Binding<Double>
    let canAdjustScrollSpeed: Bool
    let isReadMode: Bool
    let isLandscape: Bool
    let usesColumns: Bool
    let matchedPhoneticHintCount: Int
    @Binding var showsSessionControls: Bool
    let onClose: () -> Void

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                panelHeader

                if usesColumns && !dynamicTypeSize.isAccessibilitySize {
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 12) {
                            if isReadMode {
                                mirrorControls
                                Divider()
                            }
                            ergonomicsControls
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                        Divider()

                        readingControls
                            .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    if isReadMode {
                        mirrorControls
                        Divider()
                    }
                    ergonomicsControls
                    Divider()
                    readingControls
                }
            }
            .padding(16)
        }
        .scrollIndicators(.visible)
        .scrollBounceBehavior(.basedOnSize)
        .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(
            .regular.tint(.black.opacity(0.36)),
            in: .rect(cornerRadius: 24)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("mirrorSessionSettingsPanel")
    }

    private var panelHeader: some View {
        HStack(spacing: 10) {
            Label(
                isReadMode ? "Mirror & display" : "Display ergonomics",
                systemImage: isReadMode ? "arrow.left.and.right" : "textformat.size"
            )
            .font(.headline)

            Spacer(minLength: 8)

            if isReadMode {
                Text(isLandscape ? "LANDSCAPE" : "ROTATE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(isLandscape ? Color.green : Color.orange)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.08), in: Capsule())
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.08), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close display settings")
            .accessibilityIdentifier("closeMirrorSettingsButton")
        }
    }

    private var mirrorControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle("Mirror prompt", isOn: $settings.mirrorEnabled)
                .font(.subheadline.weight(.semibold))
                .tint(Color.accentColor)
                .accessibilityIdentifier("sessionMirrorToggle")

            if settings.mirrorEnabled {
                VStack(alignment: .leading, spacing: 6) {
                    settingLabel("MIRROR AXIS")

                    if dynamicTypeSize.isAccessibilitySize {
                        Picker("Mirror axis", selection: $settings.mirrorAxis) {
                            ForEach(PromptMirrorAxis.allCases) { axis in
                                Text(axis.label).tag(axis)
                            }
                        }
                        .pickerStyle(.menu)
                        .accessibilityIdentifier("sessionMirrorAxisPicker")
                    } else {
                        Picker("Mirror axis", selection: $settings.mirrorAxis) {
                            ForEach(PromptMirrorAxis.allCases) { axis in
                                Text(axis.label).tag(axis)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("sessionMirrorAxisPicker")
                    }

                    Text(
                        isLandscape
                            ? settings.mirrorAxis.description
                            : "Rotate the device to landscape to activate mirroring."
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }

    private var ergonomicsControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    settingLabel("SIDE MARGINS")
                    Spacer()
                    Text("\(Int((settings.readingMarginPercent * 100).rounded()))%")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: $settings.readingMarginPercent,
                    in: ReadingErgonomicsBounds.marginRange,
                    step: 0.01
                )
                .tint(Color.accentColor)
                .accessibilityIdentifier("sessionReadingMarginSlider")
            }

            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    settingLabel("LINE SPACING")
                    Spacer()
                    Text(String(format: "%.1f×", settings.lineSpacingMultiplier))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                Slider(
                    value: $settings.lineSpacingMultiplier,
                    in: ReadingErgonomicsBounds.lineSpacingRange,
                    step: 0.1
                )
                .tint(Color.accentColor)
                .accessibilityIdentifier("sessionLineSpacingSlider")
            }

            VStack(alignment: .leading, spacing: 6) {
                settingLabel("EYE-LINE GUIDE")

                if dynamicTypeSize.isAccessibilitySize {
                    Picker("Eye-line guide", selection: $settings.eyeLineIndicatorStyle) {
                        ForEach(EyeLineIndicatorStyle.allCases) { style in
                            Text(style.displayName).tag(style)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("sessionEyeLineGuidePicker")
                } else {
                    Picker("Eye-line guide", selection: $settings.eyeLineIndicatorStyle) {
                        ForEach(EyeLineIndicatorStyle.allCases) { style in
                            Text(style.shortLabel).tag(style)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sessionEyeLineGuidePicker")
                }
            }
        }
    }

    private var readingControls: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 6) {
                settingLabel("READING POSITION")

                if dynamicTypeSize.isAccessibilitySize {
                    Picker("Reading position", selection: $settings.readingPosition) {
                        ForEach(PromptReadingPosition.allCases) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("sessionReadingPositionPicker")
                } else {
                    Picker("Reading position", selection: $settings.readingPosition) {
                        ForEach(PromptReadingPosition.allCases) { position in
                            Text(position.label).tag(position)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sessionReadingPositionPicker")
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                settingLabel("TEXT SIZE")

                if dynamicTypeSize.isAccessibilitySize {
                    Picker("Text size", selection: $settings.fontSize) {
                        ForEach(PromptFontSize.allCases) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("sessionFontSizePicker")
                } else {
                    Picker("Text size", selection: $settings.fontSize) {
                        ForEach(PromptFontSize.allCases) { size in
                            Text(size.label).tag(size)
                        }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityIdentifier("sessionFontSizePicker")
                }
            }

            if canAdjustScrollSpeed {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        settingLabel("SCROLL SPEED")
                        Spacer()
                        Text(String(format: "%.1f words/s", scrollSpeed.wrappedValue))
                            .font(.caption.monospacedDigit().weight(.semibold))
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: scrollSpeed,
                        in: PromptScrollSpeedAdjustment.minimumSpeed...PromptScrollSpeedAdjustment.maximumSpeed,
                        step: PromptScrollSpeedAdjustment.speedStep
                    )
                    .tint(Color.accentColor)
                    .accessibilityIdentifier("sessionScrollSpeedSlider")
                }
            }

            Toggle(isOn: $settings.showPhoneticHints) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Show phonetic guides")
                        .font(.subheadline.weight(.semibold))
                    Text(
                        matchedPhoneticHintCount > 0
                            ? "\(matchedPhoneticHintCount) in script"
                            : "None in script"
                    )
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                }
            }
            .tint(Color.accentColor)
            .accessibilityIdentifier("sessionPhoneticHintsToggle")

            Toggle("Show playback controls", isOn: $showsSessionControls)
                .font(.subheadline.weight(.semibold))
                .tint(Color.accentColor)
                .accessibilityIdentifier("sessionControlsToggle")
        }
    }

    private func settingLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.secondary)
    }
}

private struct SmartTextFitSessionPanel: View {
    @Environment(\.accessibilityReduceMotion) private var accessibilityReduceMotion
    @Binding var smartTextFit: SmartTextFitConfiguration
    let script: String
    let baseFontSize: CGFloat
    let stageSize: CGSize
    let bounds: SmartTextFitReadabilityBounds
    let onClose: () -> Void

    private var currentResult: SmartTextFitResult {
        SmartTextFitCache.resolve(
            script: script,
            baseFontSize: baseFontSize,
            viewport: stageSize,
            configuration: smartTextFit,
            bounds: bounds
        )
    }

    var body: some View {
        let result = currentResult
        let palette = DantePalette(colorScheme: .dark)
        let activeAdjustment = smartTextFit.autoFit ? result.effectiveAdjustment : smartTextFit.adjustment
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Label("Smart Text Fit", systemImage: "viewfinder")
                        .font(.headline)

                    Spacer(minLength: 6)

                    Text("\(Int(result.fontSize.rounded())) pt")
                        .font(.caption.monospacedDigit().weight(.bold))
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(palette.accentSubtle, in: Capsule())
                        .accessibilityLabel("Current font size")
                        .accessibilityValue("\(Int(result.fontSize.rounded())) points")

                    Button(action: onClose) {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                            .frame(width: 32, height: 32)
                            .background(.white.opacity(0.08), in: Circle())
                            .frame(width: 44, height: 44)
                            .contentShape(Circle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Close Smart Text Fit")
                    .accessibilityIdentifier("closeSmartFitPanelButton")
                }

                // One-tap Fit Text, Reset, Compress, Expand (44pt minimum tap targets)
                VStack(spacing: 8) {
                    HStack(spacing: 8) {
                        Button {
                            withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                let optimal = SmartTextFitEngine.computeOptimalFitAdjustment(
                                    script: script,
                                    baseFontSize: baseFontSize,
                                    viewport: stageSize,
                                    safeZone: smartTextFit.safeZone,
                                    bounds: bounds
                                )
                                smartTextFit.isEnabled = true
                                smartTextFit.autoFit = false
                                smartTextFit.adjustment = optimal
                            }
                        } label: {
                            Label("Fit Text", systemImage: "sparkles")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(palette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sessionSmartFitButton")

                        Button {
                            withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                smartTextFit.resetFormatting()
                            }
                        } label: {
                            Label("Reset", systemImage: "arrow.counterclockwise")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 14)
                                .frame(minWidth: 44, minHeight: 44)
                                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset Smart Text Fit")
                        .accessibilityIdentifier("sessionSmartResetButton")
                    }

                    HStack(spacing: 8) {
                        Button {
                            withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                smartTextFit.stepCompress()
                            }
                        } label: {
                            Label("Compress", systemImage: "arrow.down.right.and.arrow.up.left")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sessionSmartCompressButton")

                        Button {
                            withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                smartTextFit.stepExpand()
                            }
                        } label: {
                            Label("Expand", systemImage: "arrow.up.left.and.arrow.down.right")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("sessionSmartExpandButton")
                    }
                }

                // Compression / Expansion Slider
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("COMPRESS")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(result.summaryLabel)
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(result.fitsInSafeZone ? palette.statusSuccess : palette.statusWarning)
                        Spacer()
                        Text("EXPAND")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }

                    Slider(
                        value: Binding(
                            get: { activeAdjustment },
                            set: { newValue in
                                smartTextFit.isEnabled = true
                                smartTextFit.autoFit = false
                                smartTextFit.adjustment = newValue
                            }
                        ),
                        in: SmartTextFitConfiguration.minAdjustment...SmartTextFitConfiguration.maxAdjustment
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Text compression and expansion")
                    .accessibilityValue("\(Int((activeAdjustment * 100).rounded())) percent")
                    .accessibilityIdentifier("sessionSmartFitSlider")
                }

                Divider()

                // Camera / Lens Preset
                VStack(alignment: .leading, spacing: 6) {
                    Text("CAMERA / LENS VIEWING AREA")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)

                    Picker(
                        "Camera setup",
                        selection: Binding(
                            get: { smartTextFit.lensPreset },
                            set: { preset in
                                withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                    smartTextFit.isEnabled = true
                                    smartTextFit.applyPreset(preset)
                                }
                            }
                        )
                    ) {
                        ForEach(CameraLensPreset.allCases) { preset in
                            Text(preset.label).tag(preset)
                        }
                    }
                    .pickerStyle(.menu)
                    .accessibilityIdentifier("sessionLensPresetPicker")

                    HStack {
                        Text("Horizontal safe zone")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((smartTextFit.safeZone.widthRatio * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                    }
                    Slider(
                        value: Binding(
                            get: { smartTextFit.safeZone.widthRatio },
                            set: { val in
                                smartTextFit.isEnabled = true
                                smartTextFit.lensPreset = .custom
                                smartTextFit.safeZone = CameraSafeZone(
                                    widthRatio: val,
                                    heightRatio: smartTextFit.safeZone.heightRatio,
                                    verticalOffsetRatio: smartTextFit.safeZone.verticalOffsetRatio
                                )
                            }
                        ),
                        in: CameraSafeZone.minWidthRatio...CameraSafeZone.maxWidthRatio
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Horizontal safe zone")
                    .accessibilityValue("\(Int((smartTextFit.safeZone.widthRatio * 100).rounded())) percent")

                    HStack {
                        Text("Vertical safe zone")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("\(Int((smartTextFit.safeZone.heightRatio * 100).rounded()))%")
                            .font(.caption.monospacedDigit())
                    }
                    Slider(
                        value: Binding(
                            get: { smartTextFit.safeZone.heightRatio },
                            set: { val in
                                smartTextFit.isEnabled = true
                                smartTextFit.lensPreset = .custom
                                smartTextFit.safeZone = CameraSafeZone(
                                    widthRatio: smartTextFit.safeZone.widthRatio,
                                    heightRatio: val,
                                    verticalOffsetRatio: smartTextFit.safeZone.verticalOffsetRatio
                                )
                            }
                        ),
                        in: CameraSafeZone.minHeightRatio...CameraSafeZone.maxHeightRatio
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Vertical safe zone")
                    .accessibilityValue("\(Int((smartTextFit.safeZone.heightRatio * 100).rounded())) percent")

                    HStack {
                        Text("Lens vertical offset")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text(String(format: "%+d%%", Int((smartTextFit.safeZone.verticalOffsetRatio * 100).rounded())))
                            .font(.caption.monospacedDigit())
                    }
                    Slider(
                        value: Binding(
                            get: { smartTextFit.safeZone.verticalOffsetRatio },
                            set: { val in
                                smartTextFit.isEnabled = true
                                smartTextFit.lensPreset = .custom
                                smartTextFit.safeZone = CameraSafeZone(
                                    widthRatio: smartTextFit.safeZone.widthRatio,
                                    heightRatio: smartTextFit.safeZone.heightRatio,
                                    verticalOffsetRatio: val
                                )
                            }
                        ),
                        in: CameraSafeZone.minVerticalOffsetRatio...CameraSafeZone.maxVerticalOffsetRatio
                    )
                    .tint(palette.accent)
                    .accessibilityLabel("Lens vertical offset")
                    .accessibilityValue(String(format: "%+d percent", Int((smartTextFit.safeZone.verticalOffsetRatio * 100).rounded())))
                }

                Divider()

                Toggle(
                    "Auto-fit to viewing area",
                    isOn: Binding(
                        get: { smartTextFit.autoFit },
                        set: { enabled in
                            withAnimation(accessibilityReduceMotion ? nil : .easeInOut(duration: 0.2)) {
                                if enabled { smartTextFit.isEnabled = true }
                                smartTextFit.autoFit = enabled
                            }
                        }
                    )
                )
                .font(.subheadline.weight(.semibold))
                .tint(palette.accent)
                .accessibilityIdentifier("sessionAutoFitToggle")

                Toggle("Show lens boundary guide", isOn: $smartTextFit.showViewingGuide)
                    .font(.subheadline.weight(.semibold))
                    .tint(palette.accent)
                    .accessibilityIdentifier("sessionLensGuideToggle")
            }
            .padding(16)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(.black.opacity(0.48), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(
            .regular.tint(.black.opacity(0.36)),
            in: .rect(cornerRadius: 24)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.14), lineWidth: 1)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityIdentifier("smartTextFitSessionPanel")
    }
}

private struct BottomControlOverlayHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct CloseControlMaxYKey: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct AudioMeter: View {
    @Bindable var follower: SpeechFollower

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(follower.audioLevels.suffix(14).enumerated()), id: \.offset) { _, level in
                Capsule()
                    .fill(.white.opacity(0.38 + min(0.5, level * 2)))
                    .frame(width: 3, height: max(3, min(18, 3 + level * 30)))
            }
        }
        .frame(maxHeight: .infinity)
    }
}

struct RecordControlPresentation: Equatable {
    let showsStopShape: Bool
    let showsActivity: Bool
    let isEnabled: Bool
    let isCountingDown: Bool
    let countdownRemaining: Int
    let accessibilityLabel: String
    let accessibilityValue: String

    init(
        recordingState: CaptureRecordingState,
        canStartRecording: Bool,
        isCountingDown: Bool = false,
        countdownRemaining: Int = 0,
        isLaunchingRecording: Bool = false
    ) {
        if isCountingDown && recordingState == .idle {
            showsStopShape = false
            showsActivity = false
            isEnabled = true
            self.isCountingDown = true
            self.countdownRemaining = countdownRemaining
            accessibilityLabel = "Cancel countdown"
            accessibilityValue = "Starting in \(countdownRemaining) \(countdownRemaining == 1 ? "second" : "seconds")"
            return
        }

        if isLaunchingRecording && recordingState == .idle {
            showsStopShape = false
            showsActivity = true
            isEnabled = false
            self.isCountingDown = false
            self.countdownRemaining = 0
            accessibilityLabel = "Preparing recording"
            accessibilityValue = "Preparing recording"
            return
        }

        self.isCountingDown = false
        self.countdownRemaining = 0

        switch recordingState {
        case .idle:
            showsStopShape = false
            showsActivity = false
            isEnabled = canStartRecording
            accessibilityLabel = "Start recording"
            accessibilityValue = canStartRecording ? "Ready" : "Unavailable"
        case .starting:
            showsStopShape = false
            showsActivity = true
            isEnabled = true
            accessibilityLabel = "Stop recording"
            accessibilityValue = "Preparing recording"
        case .recording:
            showsStopShape = true
            showsActivity = false
            isEnabled = true
            accessibilityLabel = "Stop recording"
            accessibilityValue = "Recording"
        case .stopping:
            showsStopShape = true
            showsActivity = true
            isEnabled = false
            accessibilityLabel = "Finishing recording"
            accessibilityValue = "Finishing recording"
        case .saving:
            showsStopShape = false
            showsActivity = true
            isEnabled = false
            accessibilityLabel = "Saving recording"
            accessibilityValue = "Saving to Photos"
        }
    }
}

private struct RecordButton: View {
    let recordingState: CaptureRecordingState
    let canStartRecording: Bool
    var isCountingDown: Bool = false
    var countdownRemaining: Int = 0
    var isLaunchingRecording: Bool = false
    let reduceMotion: Bool
    let action: () -> Void

    private var presentation: RecordControlPresentation {
        RecordControlPresentation(
            recordingState: recordingState,
            canStartRecording: canStartRecording,
            isCountingDown: isCountingDown,
            countdownRemaining: countdownRemaining,
            isLaunchingRecording: isLaunchingRecording
        )
    }

    private var stateAnimation: Animation? {
        reduceMotion ? nil : .snappy(duration: 0.3)
    }

    var body: some View {
        Button(action: action) {
            ZStack {
                Circle()
                    .stroke(.white.opacity(presentation.isEnabled ? 0.95 : 0.42), lineWidth: 4)
                    .frame(width: 76, height: 76)

                if presentation.isCountingDown {
                    Circle()
                        .fill(.red.opacity(0.28))
                        .frame(width: 60, height: 60)

                    VStack(spacing: 1) {
                        Text("\(presentation.countdownRemaining)")
                            .font(.system(size: 24, weight: .bold, design: .rounded))
                            .monospacedDigit()
                            .foregroundStyle(.white)
                        Text("CANCEL")
                            .font(.system(size: 8, weight: .bold))
                            .tracking(0.6)
                            .foregroundStyle(.white.opacity(0.82))
                    }
                } else {
                    RoundedRectangle(
                        cornerRadius: presentation.showsStopShape ? 7 : 30,
                        style: .continuous
                    )
                    .fill(.red)
                    .frame(
                        width: presentation.showsStopShape ? 30 : 60,
                        height: presentation.showsStopShape ? 30 : 60
                    )
                    .animation(stateAnimation, value: presentation.showsStopShape)
                }

                if presentation.showsActivity {
                    ProgressView()
                        .controlSize(.mini)
                        .tint(.white)
                        .padding(5)
                        .background(.black.opacity(0.55), in: Circle())
                        .offset(x: 27, y: -27)
                        .transition(.scale.combined(with: .opacity))
                        .accessibilityHidden(true)
                }
            }
            .frame(width: 84, height: 84)
            .animation(stateAnimation, value: presentation.showsActivity)
            .animation(stateAnimation, value: presentation.isCountingDown)
        }
        .buttonStyle(.plain)
        .disabled(!presentation.isEnabled)
        .accessibilityLabel(presentation.accessibilityLabel)
        .accessibilityValue(presentation.accessibilityValue)
        .accessibilityIdentifier("recordButton")
    }
}

private struct IOSPreRollOverlayView: View {
    let remaining: Int
    let total: Int
    let isRecordMode: Bool
    let isMirrorActive: Bool
    let mirrorAxis: PromptMirrorAxis
    let showsControls: Bool
    let reduceMotion: Bool
    var headlineOverride: String? = nil
    var skipTitleOverride: String? = nil
    var suppressVoiceOverAnnouncements: Bool = false
    let onSkip: () -> Void
    let onCancel: () -> Void

    private var resolvedHeadline: String {
        headlineOverride?.uppercased() ?? "GET READY"
    }

    private var progress: Double {
        guard total > 0 else { return 0 }
        return min(1, max(0, Double(remaining) / Double(total)))
    }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let minSide = min(geo.size.width, height)
            let compactThreshold: CGFloat = showsControls ? 224 : 168

            Group {
                if height < compactThreshold {
                    compactHorizontalCard
                } else {
                    standardVerticalCard(minSide: minSide)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(
            headlineOverride.map { "\($0), starting in \(remaining) \(remaining == 1 ? "second" : "seconds")" }
                ?? "Starting in \(remaining) \(remaining == 1 ? "second" : "seconds")"
        )
        .accessibilityIdentifier("iosPreRollOverlay")
        .onAppear {
            announceRemaining(remaining)
        }
        .onChange(of: remaining) { _, newValue in
            announceRemaining(newValue)
        }
    }

    private func announceRemaining(_ value: Int) {
        // Announce positive countdown beats only; stay silent at t=0 and during
        // live inter-hook reset cues so VoiceOver never bleeds into an open microphone.
        guard !suppressVoiceOverAnnouncements, value > 0 else { return }
        AccessibilityNotification.Announcement("\(value)").post()
    }

    private var compactHorizontalCard: some View {
        HStack(spacing: 12) {
            HStack(spacing: 10) {
                countdownRing(diameter: 44, lineWidth: 3.5, fontSize: 22)

                VStack(alignment: .leading, spacing: 2) {
                    Text(resolvedHeadline)
                        .font(.caption2.weight(.bold))
                        .tracking(1.1)
                        .foregroundStyle(.white.opacity(0.76))
                        .lineLimit(1)
                    Text(
                        headlineOverride != nil
                            ? "Next hook in \(remaining)s"
                            : (isRecordMode ? "Recording soon" : "Starting in \(remaining)s")
                    )
                        .font(.footnote.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .accessibilityLabel(
                            headlineOverride.map { "\($0) in \(remaining) \(remaining == 1 ? "second" : "seconds")" }
                                ?? (isRecordMode
                                    ? "Recording in \(remaining) \(remaining == 1 ? "second" : "seconds")"
                                    : "Starting in \(remaining) \(remaining == 1 ? "second" : "seconds")")
                        )
                }
            }
            .scaleEffect(
                x: isMirrorActive ? mirrorAxis.scaleX : 1,
                y: isMirrorActive ? mirrorAxis.scaleY : 1
            )

            if showsControls {
                actionControls
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(.black.opacity(0.42), in: Capsule())
        .glassEffect(.regular.tint(.black.opacity(0.32)), in: .capsule)
        .overlay(Capsule().stroke(.white.opacity(0.16), lineWidth: 1))
    }

    private func standardVerticalCard(minSide: CGFloat) -> some View {
        let ringDiameter = min(132, max(84, minSide * 0.36))
        let numeralSize = max(40, ringDiameter * 0.48)

        return VStack(spacing: 14) {
            VStack(spacing: 12) {
                Text(resolvedHeadline)
                    .font(.caption.weight(.bold))
                    .tracking(1.6)
                    .foregroundStyle(.white.opacity(0.76))

                countdownRing(
                    diameter: ringDiameter,
                    lineWidth: 5,
                    fontSize: numeralSize
                )
            }
            .scaleEffect(
                x: isMirrorActive ? mirrorAxis.scaleX : 1,
                y: isMirrorActive ? mirrorAxis.scaleY : 1
            )

            if showsControls {
                actionControls
            }
        }
        .padding(.horizontal, 26)
        .padding(.vertical, 22)
        .background(.black.opacity(0.42), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(.regular.tint(.black.opacity(0.34)), in: .rect(cornerRadius: 24))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        )
    }

    private var actionControls: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                if let skipTitleOverride {
                    Button(skipTitleOverride, action: onSkip)
                        .buttonStyle(.glassProminent)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("skipPreRollButton")
                } else if !isRecordMode {
                    Button("Start Now", action: onSkip)
                        .buttonStyle(.glassProminent)
                        .tint(Color.accentColor)
                        .accessibilityIdentifier("skipPreRollButton")
                } else {
                    Button("Record Now", action: onSkip)
                        .buttonStyle(.glassProminent)
                        .tint(.red)
                        .accessibilityIdentifier("skipPreRollButton")
                }

                Button("Cancel", role: .cancel, action: onCancel)
                    .buttonStyle(.glass)
                    .accessibilityIdentifier("cancelPreRollButton")
            }

            HStack(spacing: 8) {
                Button(skipTitleOverride ?? "Skip", action: onSkip)
                    .buttonStyle(.glassProminent)
                    .tint((skipTitleOverride == nil && isRecordMode) ? .red : Color.accentColor)
                    .accessibilityIdentifier("skipPreRollButton")

                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.glass)
                .accessibilityLabel("Cancel countdown")
                .accessibilityIdentifier("cancelPreRollButton")
            }
        }
        .font(.subheadline.weight(.semibold))
    }

    private func countdownRing(diameter: CGFloat, lineWidth: CGFloat, fontSize: CGFloat) -> some View {
        ZStack {
            Circle()
                .stroke(.white.opacity(0.22), lineWidth: lineWidth)

            Circle()
                .trim(from: 0, to: progress)
                .stroke(
                    isRecordMode ? Color.red : Color.accentColor,
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.28), value: remaining)

            Text("\(remaining)")
                .font(.system(size: fontSize, weight: .bold, design: .rounded))
                .monospacedDigit()
                .foregroundStyle(.white)
                .contentTransition(reduceMotion ? .identity : .numericText())
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: remaining)
        }
        .frame(width: diameter, height: diameter)
    }
}

private struct SavedRecordingThumbnail: View {
    let image: UIImage

    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.18))
                .glassEffect(.regular.tint(.white.opacity(0.08)).interactive(), in: .circle)

            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: 54, height: 54)
                .clipShape(Circle())
                .accessibilityHidden(true)

            RecordSideControlSymbol(systemName: "photo.on.rectangle.angled")
                .background(.black.opacity(0.36), in: Circle())
        }
        .frame(width: 58, height: 58)
        .overlay {
            Circle()
                .stroke(.white.opacity(0.5), lineWidth: 1)
        }
        .contentShape(Circle())
    }
}

private struct SavedRecordingsLibraryIcon: View {
    var body: some View {
        RecordSideControlSurface {
            RecordSideControlSymbol(systemName: "photo.on.rectangle.angled")
        }
    }
}

private struct RecordSideControlSurface<Content: View>: View {
    let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        ZStack {
            Circle()
                .fill(.black.opacity(0.18))

            content
        }
        .frame(width: 58, height: 58)
        .glassEffect(.regular.tint(.white.opacity(0.08)).interactive(), in: .circle)
        .overlay {
            Circle()
                .stroke(.white.opacity(0.5), lineWidth: 1)
        }
        .contentShape(Circle())
    }
}

private struct RecordSideControlSymbol: View {
    let systemName: String

    var body: some View {
        Image(systemName: systemName)
            .symbolRenderingMode(.monochrome)
            .imageScale(.medium)
            .font(.system(size: 20, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 42, height: 42)
            .accessibilityHidden(true)
    }
}

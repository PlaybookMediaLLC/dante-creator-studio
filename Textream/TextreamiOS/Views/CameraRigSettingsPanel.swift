import Foundation
import SwiftUI

/// Floating Liquid Glass Pro Camera & Audio Rig panel matching `MirrorSessionSettingsPanel`.
/// Uses custom `44pt` Liquid Glass pill buttons (supporting per-option disabled state cleanly),
/// adapts to fold postures and Accessibility Dynamic Type, and manages VoiceOver modal focus.
struct CameraRigSettingsPanel: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @AccessibilityFocusState private var isHeaderFocused: Bool

    let showsCamera: Bool
    let captureController: CaptureController
    let rigSettings: CaptureRigSettings
    let usesColumns: Bool
    let onSelectResolution: (CaptureResolution) -> Void
    let onSelectFrameRate: (CaptureFrameRate) -> Void
    let onEnterFocusTouchMode: () -> Void
    let onToggleFocusExposureLock: () -> Void
    let onSetExposureBias: (Float) -> Void
    let onSelectAudioInput: (String?) -> Void
    let onResetAudioClipLatch: () -> Void
    let onToggleSocialSafeZones: (Bool) -> Void
    let onToggleRuleOfThirds: (Bool) -> Void
    let onClose: () -> Void

    private static let amberAccent = Color(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0)

    private var isRecordingLocked: Bool {
        captureController.recordingState != .idle
            || captureController.isConfiguringFormat
            || captureController.isSwitchingCamera
    }

    private var shouldUseTwoColumns: Bool {
        usesColumns && showsCamera && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                panelHeader

                if shouldUseTwoColumns {
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 14) {
                            videoFormatSection
                            Divider()
                            focusExposureSection
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)

                        Divider()

                        VStack(alignment: .leading, spacing: 14) {
                            audioRigSection
                            Divider()
                            framingGuidesSection
                        }
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                    }
                } else {
                    if showsCamera {
                        videoFormatSection
                        Divider()
                        focusExposureSection
                        Divider()
                    }
                    audioRigSection
                    if showsCamera {
                        Divider()
                        framingGuidesSection
                    }
                }
            }
            .padding(16)
        }
        .scrollIndicators(.hidden)
        .scrollBounceBehavior(.basedOnSize)
        .background(.black.opacity(0.60), in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .glassEffect(
            .regular.tint(.black.opacity(0.38)),
            in: .rect(cornerRadius: 24)
        )
        .overlay {
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .stroke(.white.opacity(0.16), lineWidth: 1)
        }
        .accessibilityAddTraits(.isModal)
        .accessibilityAction(.escape) { onClose() }
        .accessibilityIdentifier("cameraRigSettingsPanel")
        .onAppear {
            Task { @MainActor in
                await Task.yield()
                isHeaderFocused = true
            }
        }
    }

    private var panelHeader: some View {
        HStack(spacing: 10) {
            Label(
                showsCamera ? "Camera & Audio Rig" : "Audio Rig",
                systemImage: showsCamera ? "camera.aperture" : "mic.fill"
            )
            .font(.headline)
            .foregroundStyle(.white)
            .accessibilityAddTraits(.isHeader)
            .accessibilityFocused($isHeaderFocused)

            Spacer(minLength: 8)

            if showsCamera && captureController.isCameraAvailable {
                Text("\(captureController.activeResolution.shortLabel) · \(captureController.activeFrameRate.shortLabel)")
                    .font(.caption2.monospacedDigit().weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(.white.opacity(0.12), in: Capsule())
            }

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.10), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close camera and audio rig settings")
            .accessibilityIdentifier("closeCameraRigSettingsButton")
        }
    }

    // MARK: - Section 1: Video Format (AC-1)

    private var videoFormatSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("VIDEO FORMAT")

            VStack(alignment: .leading, spacing: 6) {
                Text("Resolution")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))

                HStack(spacing: 8) {
                    ForEach(CaptureResolution.allCases) { resolution in
                        let isSupported = captureController.supportedResolutions.contains(resolution)
                        let isSelected = captureController.activeResolution == resolution
                        pillOptionButton(
                            title: resolution.label,
                            isSelected: isSelected,
                            isEnabled: isSupported && captureController.isCameraAvailable && !isRecordingLocked,
                            identifier: "rigResolution_\(resolution.rawValue)"
                        ) {
                            onSelectResolution(resolution)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Frame Rate")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.8))

                HStack(spacing: 8) {
                    ForEach(CaptureFrameRate.allCases) { fps in
                        let isSupported = captureController.supportedFrameRates.contains(fps)
                        let isSelected = captureController.activeFrameRate == fps
                        pillOptionButton(
                            title: fps.label,
                            isSelected: isSelected,
                            isEnabled: isSupported && captureController.isCameraAvailable && !isRecordingLocked,
                            identifier: "rigFrameRate_\(fps.rawValue)"
                        ) {
                            onSelectFrameRate(fps)
                        }
                    }
                }
            }

            if captureController.recordingState != .idle {
                Label("Format locked while recording", systemImage: "lock.fill")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.76))
            } else if !captureController.supportedResolutions.contains(.uhd4K) && captureController.isCameraAvailable {
                Text("4K is unavailable on this camera lens.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.74))
            } else if !captureController.supportedFrameRates.contains(.fps60) && captureController.isCameraAvailable {
                Text("60 fps is unavailable for \(captureController.activeResolution.label) on this lens.")
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.74))
            }
        }
    }

    // MARK: - Section 2: Focus & Exposure (AC-2)

    private var focusExposureSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("FOCUS & EXPOSURE")

            Button(action: onEnterFocusTouchMode) {
                HStack(spacing: 8) {
                    Image(systemName: "viewfinder")
                        .font(.subheadline.weight(.semibold))
                    Text("Tap Camera to Focus / Lock")
                        .font(.subheadline.weight(.semibold))
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(.white.opacity(0.65))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(.white.opacity(0.14), lineWidth: 1)
                }
            }
            .buttonStyle(.plain)
            .disabled(!captureController.isCameraAvailable)
            .opacity(captureController.isCameraAvailable ? 1 : 0.45)
            .accessibilityIdentifier("enterFocusTouchModeButton")

            Toggle(
                isOn: Binding(
                    get: { captureController.focusExposureState.isLocked },
                    set: { _ in onToggleFocusExposureLock() }
                )
            ) {
                HStack(spacing: 6) {
                    Image(systemName: captureController.focusExposureState.isLocked ? "lock.fill" : "lock.open")
                        .foregroundStyle(captureController.focusExposureState.isLocked ? Self.amberAccent : .white.opacity(0.85))
                    Text("Lock AE / AF")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .tint(Self.amberAccent)
            .disabled(!captureController.isCameraAvailable)
            .accessibilityIdentifier("lockAEAFSwitch")

            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text("Exposure (EV)")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))
                    Spacer()
                    Text(String(format: "%+.1f EV", captureController.focusExposureState.exposureBiasEV))
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(
                            abs(captureController.focusExposureState.exposureBiasEV) > 0.05
                                ? Self.amberAccent
                                : .white.opacity(0.8)
                        )
                    if abs(captureController.focusExposureState.exposureBiasEV) > 0.05 {
                        Button {
                            onSetExposureBias(0)
                        } label: {
                            Text("Reset")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(.white.opacity(0.16), in: Capsule())
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Reset exposure bias to zero")
                        .accessibilityIdentifier("resetExposureBiasButton")
                    }
                }

                let evRange = captureController.exposureBiasRange
                if evRange.lowerBound < evRange.upperBound {
                    Slider(
                        value: Binding(
                            get: { captureController.focusExposureState.exposureBiasEV },
                            set: { onSetExposureBias($0) }
                        ),
                        in: evRange,
                        step: 0.1
                    )
                    .tint(Self.amberAccent)
                    .disabled(!captureController.isCameraAvailable)
                    .accessibilityLabel("Exposure bias")
                    .accessibilityValue(
                        String(format: "%+.1f EV", captureController.focusExposureState.exposureBiasEV)
                    )
                    .accessibilityIdentifier("exposureBiasSlider")
                }
            }
        }
    }

    // MARK: - Section 3: Audio Input & Levels (AC-3)

    private var audioRigSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("MICROPHONE & LEVELS")

            if !captureController.isAudioAvailable {
                Label("Microphone inactive in Read · Classic mode", systemImage: "mic.slash")
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.white.opacity(0.76))
                    .padding(.vertical, 4)
            } else {
                StudioAudioPeakMeterBar(
                    meterStore: captureController.audioMeterStore,
                    onResetClip: onResetAudioClipLatch
                )

                VStack(alignment: .leading, spacing: 6) {
                    Text("Audio Input")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white.opacity(0.8))

                    audioInputRow(
                        title: "Automatic (System Default)",
                        subtitle: rigSettings.preferredAudioInputUID == nil
                            ? (captureController.activeAudioInput.map { "Using \($0.name)" } ?? "System default")
                            : nil,
                        icon: "sparkles",
                        isSelected: rigSettings.preferredAudioInputUID == nil,
                        isEnabled: !isRecordingLocked,
                        identifier: "audioInput_automatic"
                    ) {
                        onSelectAudioInput(nil)
                    }

                    ForEach(Array(captureController.availableAudioInputs.enumerated()), id: \.element.id) { index, input in
                        let isExplicitSelection = rigSettings.preferredAudioInputUID == input.id
                        let isActiveFallback = !isExplicitSelection
                            && captureController.activeAudioInput?.id == input.id
                        audioInputRow(
                            title: input.name,
                            subtitle: input.kind.shortCategoryLabel,
                            icon: input.kind.systemImage,
                            isSelected: isExplicitSelection,
                            isActiveFallback: isActiveFallback,
                            isEnabled: !isRecordingLocked,
                            identifier: "audioInput_\(input.kind.rawValue)_\(index)"
                        ) {
                            onSelectAudioInput(input.id)
                        }
                    }

                    if captureController.recordingState != .idle {
                        Label("Microphone locked while recording", systemImage: "lock.fill")
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.white.opacity(0.76))
                    }
                }
            }
        }
    }

    // MARK: - Section 4: Framing Guides (AC-4)

    private var framingGuidesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            sectionLabel("FRAMING GUIDES")

            Toggle(
                isOn: Binding(
                    get: { rigSettings.showSocialSafeZones },
                    set: { onToggleSocialSafeZones($0) }
                )
            ) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("9:16 Safe Zones")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                    Text("Reels / TikTok / Shorts · Preview only, never recorded")
                        .font(.caption2)
                        .foregroundStyle(.white.opacity(0.74))
                }
            }
            .tint(Color.accentColor)
            .accessibilityIdentifier("socialSafeZonesToggle")

            Toggle(
                isOn: Binding(
                    get: { rigSettings.showRuleOfThirdsGrid },
                    set: { onToggleRuleOfThirds($0) }
                )
            ) {
                Text("Rule of Thirds Grid")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
            }
            .tint(Color.accentColor)
            .accessibilityIdentifier("ruleOfThirdsToggle")
        }
    }

    // MARK: - Reusable Controls

    private func sectionLabel(_ title: String) -> some View {
        Text(title)
            .font(.caption2.weight(.bold))
            .foregroundStyle(.white.opacity(0.74))
    }

    private func pillOptionButton(
        title: String,
        isSelected: Bool,
        isEnabled: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.78)
                .foregroundStyle(isSelected ? .black : .white)
                .padding(.horizontal, 6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .background(
                    isSelected ? Color.white : Color.white.opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .stroke(isSelected ? Color.white : Color.white.opacity(0.15), lineWidth: 1)
                }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.36)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }

    private func audioInputRow(
        title: String,
        subtitle: String?,
        icon: String,
        isSelected: Bool,
        isActiveFallback: Bool = false,
        isEnabled: Bool,
        identifier: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isSelected || isActiveFallback ? Self.amberAccent : .white.opacity(0.78))
                    .frame(width: 22)

                VStack(alignment: .leading, spacing: 1) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                    if let subtitle {
                        Text(subtitle)
                            .font(.caption2)
                            .foregroundStyle(.white.opacity(0.74))
                            .lineLimit(dynamicTypeSize.isAccessibilitySize ? 2 : 1)
                    }
                }

                Spacer(minLength: 6)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(Self.amberAccent)
                } else if isActiveFallback {
                    Text("ACTIVE")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.white.opacity(0.16), in: Capsule())
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .background(
                (isSelected ? Color.white.opacity(0.16) : Color.white.opacity(0.07)),
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(
                        isSelected ? Self.amberAccent.opacity(0.7) : Color.white.opacity(0.12),
                        lineWidth: 1
                    )
            }
        }
        .buttonStyle(.plain)
        .disabled(!isEnabled)
        .opacity(isEnabled ? 1.0 : 0.45)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier(identifier)
    }
}

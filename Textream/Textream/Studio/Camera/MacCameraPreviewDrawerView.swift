//
//  MacCameraPreviewDrawerView.swift
//  Dante for Creators
//
//  Slim docked Continuity Camera & USB webcam framing preview strip for
//  live macOS teleprompter overlays + opt-in collapsible preflight card for
//  the Film stage (`#56`).
//

import SwiftUI

// MARK: - Shared Camera Picker Menu Content

private struct MacCameraPickerMenuContent: View {
    @Bindable var coordinator: MacCameraSessionCoordinator
    @Bindable var settings: NotchSettings

    var body: some View {
        Button {
            settings.selectedCameraUID = ""
            coordinator.switchCamera(to: "")
        } label: {
            if settings.selectedCameraUID.isEmpty {
                Label("Automatic (System Preferred)", systemImage: "checkmark")
            } else {
                Text("Automatic (System Preferred)")
            }
        }

        let selectable = coordinator.availableDevices.filter(\.isSelectable)
        if !selectable.isEmpty {
            Divider()
            ForEach(selectable) { device in
                Button {
                    settings.selectedCameraUID = device.uniqueID
                    coordinator.switchCamera(to: device.uniqueID)
                } label: {
                    let isSelected = settings.selectedCameraUID == device.uniqueID
                    Label(
                        "\(device.localizedName) (\(device.kind.shortBadge))",
                        systemImage: isSelected ? "checkmark" : device.kind.systemImage
                    )
                }
            }
        }

        Divider()
        Button("Refresh Cameras") {
            _ = coordinator.refreshAvailableDevicesSnapshot()
            coordinator.retry()
        }
    }
}

private func resolvedCameraLabel(
    coordinator: MacCameraSessionCoordinator,
    settings: NotchSettings,
    automaticFallback: String
) -> String {
    if let active = coordinator.state.activeDevice {
        return active.localizedName
    }
    if settings.selectedCameraUID.isEmpty {
        return automaticFallback
    }
    if let saved = coordinator.availableDevices.first(where: { $0.uniqueID == settings.selectedCameraUID }) {
        return saved.localizedName
    }
    return "Saved Camera"
}

// MARK: - Docked Overlay Framing Preview Drawer

struct MacCameraPreviewDrawerView: View {
    @Bindable var coordinator: MacCameraSessionCoordinator
    @Bindable var settings: NotchSettings
    let usesDarkSurfaceOnly: Bool
    let usesGlassSurface: Bool
    var showDockSideButton: Bool = true
    let onClose: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @State private var coordinateBridge = MacCameraPreviewCoordinateBridge()

    private var palette: DantePalette {
        let dark = usesDarkSurfaceOnly || (usesGlassSurface && !reduceTransparency)
        return DantePalette(colorScheme: dark ? .dark : colorScheme)
    }

    private var isHiddenFromScreenShare: Bool {
        settings.hideFromScreenShare
    }

    private var activeCameraLabel: String {
        resolvedCameraLabel(
            coordinator: coordinator,
            settings: settings,
            automaticFallback: "Automatic"
        )
    }

    private var activeCameraIcon: String {
        coordinator.state.activeDevice?.kind.systemImage ?? "video"
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            ZStack {
                Color.black

                MacCameraPreviewSurfaceView(
                    coordinator: coordinator,
                    coordinateBridge: coordinateBridge,
                    isMirrored: settings.framingPreviewMirrored
                )

                if case .running = coordinator.state {
                    MacFramingGuidesOverlay(
                        showCrosshair: settings.framingPreviewShowCrosshair,
                        showRuleOfThirds: settings.framingPreviewShowRuleOfThirds,
                        coordinateBridge: coordinateBridge
                    )
                }

                stateOverlay
            }
            .frame(
                width: settings.framingPreviewSizePreset.videoCanvasSize.width,
                height: settings.framingPreviewSizePreset.videoCanvasSize.height
            )
            .clipped()

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            footerControlBar
        }
        .frame(
            width: settings.framingPreviewSizePreset.panelSize.width,
            height: settings.framingPreviewSizePreset.panelSize.height
        )
        .background(drawerBackground)
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderStrong, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Framing preview")
        .accessibilityIdentifier("macOverlayCameraPreviewDrawer")
    }

    @ViewBuilder
    private var drawerBackground: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        if usesGlassSurface && !reduceTransparency {
            ZStack {
                GlassEffectView()
                shape.fill(Color.black.opacity(max(NotchSettings.minGlassScrimOpacity, settings.glassOpacity)))
            }
        } else {
            shape.fill(palette.sidebarBackground)
        }
    }

    private var headerBar: some View {
        HStack(spacing: 6) {
            Menu {
                MacCameraPickerMenuContent(coordinator: coordinator, settings: settings)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: activeCameraIcon)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.accent)
                    Text(activeCameraLabel)
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(palette.textTertiary)
                }
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityLabel("Select camera, currently \(activeCameraLabel)")
            .help("Choose built-in camera, USB webcam, or iPhone Continuity Camera")

            Spacer(minLength: 4)

            Image(systemName: isHiddenFromScreenShare ? "eye.slash" : "eye.fill")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(isHiddenFromScreenShare ? palette.textTertiary : palette.statusWarningText)
                .help(
                    isHiddenFromScreenShare
                        ? "Hidden from screen sharing and recordings"
                        : "Visible in screen sharing (configured in Settings → Prompter → Overlay)"
                )
                .accessibilityLabel(
                    isHiddenFromScreenShare
                        ? "Hidden from screen sharing"
                        : "Visible in screen sharing"
                )

            Button(action: onClose) {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 20, height: 20)
                    .background(palette.surface, in: Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Close framing preview")
            .help("Close framing preview and release camera immediately (⌥⌘K)")
        }
        .padding(.horizontal, 8)
        .frame(height: 26)
        .background(palette.sidebarBackground.opacity(usesGlassSurface && !reduceTransparency ? 0.6 : 1.0))
    }

    @ViewBuilder
    private var stateOverlay: some View {
        switch coordinator.state {
        case .idle:
            EmptyView()

        case .requestingPermission:
            statusCard(
                icon: "camera.badge.ellipsis",
                title: "Allow camera access",
                detail: "Confirm macOS camera permission to preview framing.",
                primaryActionTitle: nil,
                primaryAction: nil
            )

        case .starting:
            VStack(spacing: 6) {
                ProgressView()
                    .controlSize(.small)
                    .tint(.white)
                Text("Connecting camera…")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.55))

        case .running:
            if let notice = coordinator.statusBannerMessage {
                VStack {
                    Spacer()
                    Text(notice)
                        .font(.system(size: 9.5, weight: .medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(.bottom, 6)
                }
            }

        case .permissionDenied:
            statusCard(
                icon: "video.slash.fill",
                title: "Camera access turned off",
                detail: "Allow Dante in System Settings → Privacy & Security → Camera.",
                primaryActionTitle: "Open Settings",
                primaryAction: { coordinator.openCameraPrivacySettings() }
            )

        case .noCameraAvailable:
            statusCard(
                icon: "web.camera",
                title: "No camera detected",
                detail: "Connect a webcam or mount your iPhone for Continuity Camera.",
                primaryActionTitle: "Retry",
                primaryAction: { coordinator.retry() }
            )

        case .interrupted(let detail), .failed(let detail):
            statusCard(
                icon: "exclamationmark.triangle.fill",
                title: "Camera unavailable",
                detail: detail,
                primaryActionTitle: "Retry",
                primaryAction: { coordinator.retry() }
            )
        }
    }

    private func statusCard(
        icon: String,
        title: String,
        detail: String,
        primaryActionTitle: String?,
        primaryAction: (() -> Void)?
    ) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.statusWarning)
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.white)
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 9.5))
                .foregroundStyle(.white.opacity(0.78))
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .fixedSize(horizontal: false, vertical: true)

            if let primaryActionTitle, let primaryAction {
                Button(primaryActionTitle, action: primaryAction)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(palette.accent, in: Capsule())
                    .buttonStyle(.plain)
                    .padding(.top, 2)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.78))
    }

    private var footerControlBar: some View {
        HStack(spacing: 4) {
            guideToggleButton(
                systemImage: "plus.viewfinder",
                isActive: settings.framingPreviewShowCrosshair,
                isBooleanToggle: true,
                accessibilityLabel: "Center crosshair",
                helpText: "Center crosshair"
            ) {
                settings.framingPreviewShowCrosshair.toggle()
            }

            guideToggleButton(
                systemImage: "grid",
                isActive: settings.framingPreviewShowRuleOfThirds,
                isBooleanToggle: true,
                accessibilityLabel: "Rule of thirds grid",
                helpText: "Rule of thirds grid"
            ) {
                settings.framingPreviewShowRuleOfThirds.toggle()
            }

            guideToggleButton(
                systemImage: "arrow.left.and.right.righttriangle.left.righttriangle.right",
                isActive: settings.framingPreviewMirrored,
                isBooleanToggle: true,
                accessibilityLabel: "Mirror camera preview horizontally",
                helpText: "Mirror preview (preview only)"
            ) {
                settings.framingPreviewMirrored.toggle()
            }

            Spacer(minLength: 4)

            if showDockSideButton {
                guideToggleButton(
                    systemImage: settings.framingPreviewDockSide.flipped.systemImage,
                    isActive: false,
                    isBooleanToggle: false,
                    accessibilityLabel: "Dock preview on \(settings.framingPreviewDockSide.flipped.label.lowercased()) side",
                    helpText: "Move preview to \(settings.framingPreviewDockSide.flipped.label.lowercased()) side"
                ) {
                    settings.framingPreviewDockSide = settings.framingPreviewDockSide.flipped
                }
            }

            guideToggleButton(
                systemImage: settings.framingPreviewSizePreset == .compact
                    ? "arrow.up.left.and.arrow.down.right"
                    : "arrow.down.right.and.arrow.up.left",
                isActive: settings.framingPreviewSizePreset == .expanded,
                isBooleanToggle: false,
                accessibilityLabel: settings.framingPreviewSizePreset == .compact
                    ? "Expand framing preview"
                    : "Shrink framing preview",
                helpText: settings.framingPreviewSizePreset == .compact ? "Expand preview" : "Compact preview"
            ) {
                settings.framingPreviewSizePreset = settings.framingPreviewSizePreset.toggled
            }
        }
        .padding(.horizontal, 8)
        .frame(height: 28)
        .background(palette.surface.opacity(usesGlassSurface && !reduceTransparency ? 0.72 : 1.0))
    }

    private func guideToggleButton(
        systemImage: String,
        isActive: Bool,
        isBooleanToggle: Bool,
        accessibilityLabel: String,
        helpText: String,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(isActive ? Color.white : palette.textSecondary)
                .frame(width: 22, height: 20)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(isActive ? palette.accent : palette.elevatedSurface)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .strokeBorder(
                            isActive ? palette.accent.opacity(0.6) : palette.borderSubtle,
                            lineWidth: 1
                        )
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
        .accessibilityValue(isBooleanToggle ? (isActive ? "On" : "Off") : "")
        .accessibilityAddTraits(isBooleanToggle && isActive ? .isSelected : [])
        .help(helpText)
    }
}

// MARK: - Film Stage Opt-In Framing Preflight Card

struct FilmStageFramingPreflightCard: View {
    @Bindable var settings: NotchSettings
    @Bindable var coordinator: MacCameraSessionCoordinator
    let isPrompterActive: Bool
    var isFramingDisabled: Bool = false
    let palette: DantePalette

    @State private var coordinateBridge = MacCameraPreviewCoordinateBridge()

    private var isPreviewOpen: Bool {
        coordinator.activeOwner == .filmPreflight && coordinator.state != .idle
    }

    private var filmCameraLabel: String {
        resolvedCameraLabel(
            coordinator: coordinator,
            settings: settings,
            automaticFallback: "Automatic (System Preferred)"
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 10) {
                Image(systemName: isPreviewOpen ? "video.fill" : "video")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isPreviewOpen ? palette.accent : palette.accentText)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Framing Preview")
                        .font(.headline)
                        .foregroundStyle(palette.textPrimary)
                    Text(
                        isPreviewOpen
                            ? "Live preview active — automatically released before Start Prompter so OBS and Zoom never contend."
                            : "Verify posture, eye-line, and background with your Mac camera, USB webcam, or iPhone Continuity Camera."
                    )
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 8)

                DanteStudioButton(
                    isPreviewOpen ? "Stop Preview" : "Check Framing",
                    icon: isPreviewOpen ? "stop.fill" : "video",
                    style: isPreviewOpen ? .danger : .secondary,
                    compact: true,
                    isDisabled: isPrompterActive || (!isPreviewOpen && isFramingDisabled),
                    palette: palette
                ) {
                    if isPreviewOpen {
                        coordinator.stop(owner: .filmPreflight, reason: .userToggledOff)
                    } else {
                        coordinator.start(
                            owner: .filmPreflight,
                            preferredCameraUID: settings.selectedCameraUID
                        )
                    }
                }
                .accessibilityIdentifier("macFilmCheckFramingButton")
                .help("Toggle live camera framing preview (⌥⌘K)")
            }

            if isPreviewOpen {
                HStack(alignment: .top, spacing: 14) {
                    ZStack {
                        Color.black

                        MacCameraPreviewSurfaceView(
                            coordinator: coordinator,
                            coordinateBridge: coordinateBridge,
                            isMirrored: settings.framingPreviewMirrored
                        )

                        if case .running = coordinator.state {
                            MacFramingGuidesOverlay(
                                showCrosshair: settings.framingPreviewShowCrosshair,
                                showRuleOfThirds: settings.framingPreviewShowRuleOfThirds,
                                coordinateBridge: coordinateBridge
                            )
                        }

                        filmStateOverlay
                    }
                    .frame(width: 280, height: 158)
                    .clipShape(RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
                            .strokeBorder(palette.borderStrong, lineWidth: 1)
                    )

                    VStack(alignment: .leading, spacing: 8) {
                        Menu {
                            MacCameraPickerMenuContent(coordinator: coordinator, settings: settings)
                        } label: {
                            Label(
                                filmCameraLabel,
                                systemImage: coordinator.state.activeDevice?.kind.systemImage ?? "video"
                            )
                            .font(.caption.weight(.medium))
                            .lineLimit(1)
                        }
                        .menuStyle(.borderlessButton)
                        .accessibilityLabel("Camera source, currently \(filmCameraLabel)")

                        // Two compact rows fit cleanly even at 1040pt window width with Sidebar + Inspector open.
                        VStack(alignment: .leading, spacing: 5) {
                            HStack(spacing: 10) {
                                Toggle("Crosshair", isOn: $settings.framingPreviewShowCrosshair)
                                    .toggleStyle(.checkbox)
                                    .controlSize(.small)
                                Toggle("Mirror", isOn: $settings.framingPreviewMirrored)
                                    .toggleStyle(.checkbox)
                                    .controlSize(.small)
                            }
                            Toggle("Rule of Thirds", isOn: $settings.framingPreviewShowRuleOfThirds)
                                .toggleStyle(.checkbox)
                                .controlSize(.small)
                        }
                        .font(.caption)

                        Text("This preflight preview is inside the main Studio window. The live overlay preview strip is hidden from screen sharing by default.")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            SettingsRowDivider(palette: palette)

            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Open framing check during pre-roll countdown")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                    if settings.framingPreviewAutoCheckOnPreRoll && settings.preRollCountdown.isEnabled {
                        Text(
                            settings.framingPreviewAutoHideAfterPreRoll
                                ? "Auto-releases camera when take starts"
                                : "Stays docked while reading"
                        )
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                    }
                }

                Spacer()

                if settings.framingPreviewAutoCheckOnPreRoll && !settings.preRollCountdown.isEnabled {
                    DanteStudioButton(
                        "Enable 3s Pre-Roll",
                        style: .secondary,
                        compact: true,
                        palette: palette
                    ) {
                        settings.preRollCountdown = .threeSeconds
                    }
                    .accessibilityIdentifier("macFilmEnableThreeSecondPreRollButton")
                }

                Toggle("", isOn: $settings.framingPreviewAutoCheckOnPreRoll)
                    .labelsHidden()
                    .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                    .disabled(isPrompterActive)
                    .accessibilityLabel("Open framing check during pre-roll countdown")
                    .accessibilityIdentifier("macFilmPreRollFramingToggle")
            }
        }
        .padding(DanteSpacing.spaceLG)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(palette.settingsCardBackground, in: RoundedRectangle(cornerRadius: DanteRadius.mediaSurface, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.mediaSurface, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .shadow(
            color: palette.isDark ? .clear : Color.black.opacity(0.04),
            radius: 8,
            x: 0,
            y: 2
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("macFilmFramingPreflightCard")
    }

    @ViewBuilder
    private var filmStateOverlay: some View {
        switch coordinator.state {
        case .idle:
            EmptyView()
        case .running:
            if let notice = coordinator.statusBannerMessage {
                VStack {
                    Spacer()
                    Text(notice)
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Color.black.opacity(0.68), in: Capsule())
                        .padding(.bottom, 6)
                }
            }
        case .requestingPermission:
            compactFilmOverlay(
                icon: "camera.badge.ellipsis",
                message: "Allow camera access in macOS prompt…",
                buttonTitle: nil,
                action: nil
            )
        case .starting:
            VStack(spacing: 6) {
                ProgressView().controlSize(.small).tint(.white)
                Text("Connecting camera…")
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.white.opacity(0.85))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.black.opacity(0.55))
        case .permissionDenied:
            compactFilmOverlay(
                icon: "video.slash.fill",
                message: "Camera access denied.",
                buttonTitle: "Open Settings",
                action: { coordinator.openCameraPrivacySettings() }
            )
        case .noCameraAvailable:
            compactFilmOverlay(
                icon: "web.camera",
                message: "No camera detected.",
                buttonTitle: "Retry",
                action: { coordinator.retry() }
            )
        case .interrupted(let detail), .failed(let detail):
            compactFilmOverlay(
                icon: "exclamationmark.triangle.fill",
                message: detail,
                buttonTitle: "Retry",
                action: { coordinator.retry() }
            )
        }
    }

    private func compactFilmOverlay(
        icon: String,
        message: String,
        buttonTitle: String?,
        action: (() -> Void)?
    ) -> some View {
        VStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.statusWarning)
            Text(message)
                .font(.caption2)
                .foregroundStyle(.white.opacity(0.85))
                .multilineTextAlignment(.center)
                .lineLimit(2)
            if let buttonTitle, let action {
                Button(buttonTitle, action: action)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 9)
                    .padding(.vertical, 3)
                    .background(palette.accent, in: Capsule())
                    .buttonStyle(.plain)
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black.opacity(0.76))
    }
}

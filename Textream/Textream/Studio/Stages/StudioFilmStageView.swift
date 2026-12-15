//
//  StudioFilmStageView.swift
//  Dante for Creators
//
//  Stage 3 ("▶ Film") of the unified macOS Studio workflow (`#146` Phase 4 / D10, D22, D26,
//  PERF-1, SEC-6, UX-2, UX-3):
//  - Uses shared `StudioStageHeader`, `SettingsSection`, `SettingsCard`, `SettingsRow`,
//    `SettingsSwitchToggleStyle`, `DanteInlineNotice`, and `StudioActionDock`
//  - Clear preflight summary, opt-in "Test Mic" (`MacAudioMeterMonitor`), session-scoped
//    screen-share override, Framing Preview card, Studio Rig status, and single primary
//    Start / Stop Prompter CTA (`⌘↩`)
//

import AVFoundation
import SwiftUI

nonisolated enum StudioFilmFramingGate {
    nonisolated struct ModalState: Equatable, Sendable {
        var showSettings: Bool = false
        var showOnboarding: Bool = false
        var showAbout: Bool = false
        var showQuickComposer: Bool = false
        var showRambleSheet: Bool = false
        var showURLImportSheet: Bool = false
        var showPaceCalibration: Bool = false
        var showRehearsalStudio: Bool = false
        var showPronunciationEditor: Bool = false
        var showVoiceoverStudio: Bool = false
        var showTakesHistory: Bool = false
        var showSnippetsManager: Bool = false
        var showFolderEditorSheet: Bool = false
        var hasPendingImportRequest: Bool = false
        var showKeyboardShortcutsSheet: Bool = false
        var showWhatMovedSheet: Bool = false
        var showFeatureGuideSheet: Bool = false
        var showPackagingThumbnailLightbox: Bool = false
        var showAIScriptSheet: Bool = false

        var hasBlockingModal: Bool {
            showSettings
                || showOnboarding
                || showAbout
                || showQuickComposer
                || showRambleSheet
                || showURLImportSheet
                || showPaceCalibration
                || showRehearsalStudio
                || showPronunciationEditor
                || showVoiceoverStudio
                || showTakesHistory
                || showSnippetsManager
                || showFolderEditorSheet
                || hasPendingImportRequest
                || showKeyboardShortcutsSheet
                || showWhatMovedSheet
                || showFeatureGuideSheet
                || showPackagingThumbnailLightbox
                || showAIScriptSheet
        }
    }

    static func isEligibleForFilmPreflight(
        isInEditor: Bool,
        isOnFilmStage: Bool,
        isRunning: Bool,
        isRecording: Bool,
        isDirectorModeEnabled: Bool,
        modals: ModalState
    ) -> Bool {
        isInEditor
            && isOnFilmStage
            && !isRunning
            && !isRecording
            && !isDirectorModeEnabled
            && !modals.hasBlockingModal
    }

    static func canHandleToggleFramingShortcut(
        isRecording: Bool,
        isDirectorModeEnabled: Bool,
        modals: ModalState
    ) -> Bool {
        !isRecording
            && !isDirectorModeEnabled
            && !modals.hasBlockingModal
    }
}

struct StudioFilmStageView: View {
    let scriptTitle: String
    let metrics: ScriptMetrics
    let pageCount: Int
    @Bindable var settings: NotchSettings
    let audioMeter: MacAudioMeterMonitor
    var cameraCoordinator: MacCameraSessionCoordinator = .shared
    let isPrompterActive: Bool
    let isRecordingDictation: Bool
    let hasPlayableContent: Bool
    let isOBSTwoWayArmed: Bool
    let isOBSConnected: Bool
    let browserViewerCount: Int
    let directorClientCount: Int
    @Binding var showOnScreenShareThisTakeOnly: Bool
    let startHelpText: String
    let palette: DantePalette
    let onStartOrStopPrompter: () -> Void
    let onOpenSettingsTab: (SettingsTab) -> Void
    let onBackToWrite: () -> Void
    var packagingSnapshot: PackagingReferenceSnapshot? = nil
    var thumbnailStore: ScriptThumbnailStore? = nil
    var thumbnailHydrationRevision: Int = 0
    var onEditPackaging: (() -> Void)? = nil
    var onRequestHydrateThumbnail: ((String) -> Void)? = nil

    private var canTestMic: Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return settings.listeningMode != .classic
            && !isPrompterActive
            && (status == .authorized || status == .notDetermined)
    }

    private var micReadinessLabel: String {
        if settings.listeningMode == .classic {
            return "Classic Auto-Scroll"
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:    return "Microphone Ready"
        case .notDetermined: return "Microphone Pending"
        default:             return "Microphone Blocked"
        }
    }

    private var micReadinessColor: Color {
        if settings.listeningMode == .classic {
            return palette.accent
        }
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:    return palette.statusSuccess
        case .notDetermined: return palette.statusWarningText
        default:             return palette.statusDanger
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            ScrollView(.vertical, showsIndicators: true) {
                HStack {
                    Spacer(minLength: 0)
                    VStack(alignment: .leading, spacing: DanteSpacing.spaceXL) {
                        StudioStageHeader(
                            title: "Film",
                            subtitle: "\(scriptTitle) · \(metrics.summaryLabel) · \(pageCount) \(pageCount == 1 ? "page" : "pages")",
                            palette: palette
                        ) {
                            HStack(spacing: DanteSpacing.spaceSM) {
                                if isPrompterActive {
                                    SettingsStatusPill(
                                        label: "Prompter Live",
                                        color: palette.statusDanger,
                                        palette: palette
                                    )
                                }
                                SettingsStatusPill(
                                    label: micReadinessLabel,
                                    color: micReadinessColor,
                                    palette: palette
                                )
                            }
                        }

                        if !hasPlayableContent && !isPrompterActive {
                            DanteInlineNotice(
                                icon: "info.circle.fill",
                                message: "Your script is empty. Add or import script text in Write before starting the teleprompter.",
                                tone: .warning,
                                palette: palette
                            ) {
                                DanteStudioButton(
                                    "Go to Write",
                                    style: .secondary,
                                    compact: true,
                                    palette: palette,
                                    action: onBackToWrite
                                )
                            }
                        }

                        if let packagingSnapshot, packagingSnapshot.hasContent {
                            PackagingReferenceBanner(
                                snapshot: packagingSnapshot,
                                style: .preShootCard,
                                thumbnailStore: thumbnailStore,
                                hydrationRevision: thumbnailHydrationRevision,
                                palette: palette,
                                compact: false,
                                onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                                onAction: (isPrompterActive || isRecordingDictation) ? nil : onEditPackaging,
                                actionLabel: "Edit"
                            )
                            .accessibilityIdentifier("macFilmPackagingBanner")
                        }

                        // Opt-In Framing Preview Card (`#56`, collapsed by default; zero idle camera/CPU)
                        FilmStageFramingPreflightCard(
                            settings: settings,
                            coordinator: cameraCoordinator,
                            isPrompterActive: isPrompterActive,
                            isFramingDisabled: isRecordingDictation || settings.directorModeEnabled,
                            palette: palette
                        )

                        // Preflight Configuration Section (mirrors Settings cards 1:1)
                        SettingsSection(
                            title: "Prompter & Audio Preflight",
                            subtitle: "Verify scrolling mode, microphone input, and screen-share privacy before starting.",
                            palette: palette
                        ) {
                            // Scrolling mode row
                            VStack(alignment: .leading, spacing: 10) {
                                HStack(alignment: .center, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 2.5) {
                                        Text("Scrolling Mode")
                                            .font(.system(size: 13.5, weight: .medium))
                                            .foregroundStyle(palette.textPrimary)
                                        Text(listeningModeExplanation)
                                            .font(.system(size: 12))
                                            .foregroundStyle(palette.textSecondary)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                    .frame(maxWidth: .infinity, alignment: .leading)

                                    ViewThatFits(in: .horizontal) {
                                        SettingsSegmentedPill(
                                            options: [ListeningMode.wordTracking, .silencePaused, .classic],
                                            selection: $settings.listeningMode,
                                            palette: palette,
                                            labelForOption: { mode in
                                                switch mode {
                                                case .wordTracking: return "Smart Follow"
                                                case .silencePaused: return "Voice-Activated"
                                                case .classic: return "Classic Auto-Scroll"
                                                }
                                            },
                                            accessibilityLabelForOption: \.label
                                        )
                                        SettingsSegmentedPill(
                                            options: [ListeningMode.wordTracking, .silencePaused, .classic],
                                            selection: $settings.listeningMode,
                                            palette: palette,
                                            labelForOption: { mode in
                                                switch mode {
                                                case .wordTracking: return "Smart Follow"
                                                case .silencePaused: return "Voice"
                                                case .classic: return "Auto-Scroll"
                                                }
                                            },
                                            accessibilityLabelForOption: \.label
                                        )
                                    }
                                    .disabled(isPrompterActive)
                                }

                                FilmStageMicTestRow(
                                    audioMeter: audioMeter,
                                    listeningMode: settings.listeningMode,
                                    canTestMic: canTestMic,
                                    palette: palette,
                                    onOpenVoiceSettings: {
                                        audioMeter.stop()
                                        onOpenSettingsTab(.guidance)
                                    }
                                )
                            }
                            .padding(.horizontal, DanteSpacing.spaceLG)
                            .padding(.vertical, 13)

                            SettingsRowDivider(palette: palette)

                            // Display mode row
                            SettingsRow(
                                title: "Teleprompter Display",
                                subtitle: "Choose how the live prompter overlay appears while filming.",
                                icon: "macwindow",
                                iconColor: palette.accentText,
                                palette: palette
                            ) {
                                SettingsSegmentedPill(
                                    options: [OverlayMode.pinned, .floating, .fullscreen],
                                    selection: $settings.overlayMode,
                                    palette: palette,
                                    labelForOption: { mode in
                                        switch mode {
                                        case .pinned: return "Notch"
                                        case .floating: return "Floating"
                                        case .fullscreen: return "Fullscreen"
                                        }
                                    }
                                )
                                .disabled(isPrompterActive)
                            }

                            SettingsRowDivider(palette: palette)

                            // Screen-share privacy row (`D22`, `UX-3`, `SEC-6`)
                            if settings.hideFromScreenShare {
                                SettingsRow(
                                    title: "Show in screen share for this take only",
                                    subtitle: showOnScreenShareThisTakeOnly
                                        ? "Overlay will be visible to Zoom/OBS during this take, then automatically revert to hidden."
                                        : "Hidden from Zoom, OBS, and screen recordings (default).",
                                    icon: showOnScreenShareThisTakeOnly ? "eye.fill" : "eye.slash",
                                    iconColor: showOnScreenShareThisTakeOnly ? palette.statusWarningText : palette.textSecondary,
                                    palette: palette
                                ) {
                                    Toggle("", isOn: $showOnScreenShareThisTakeOnly)
                                        .labelsHidden()
                                        .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                                        .disabled(isPrompterActive)
                                        .accessibilityLabel("Show in screen share for this take only")
                                        .accessibilityIdentifier("macFilmScreenShareThisTakeToggle")
                                }
                            } else {
                                SettingsRow(
                                    title: "Screen-share visibility",
                                    subtitle: "Always visible in screen sharing (configured in Settings → Prompter).",
                                    icon: "eye.fill",
                                    iconColor: palette.statusWarningText,
                                    palette: palette
                                ) {
                                    DanteStudioButton(
                                        "Prompter Settings…",
                                        style: .secondary,
                                        compact: true,
                                        palette: palette
                                    ) {
                                        onOpenSettingsTab(.teleprompter)
                                    }
                                }
                            }
                        }

                        // Studio Rig & Connections Status (`J7`)
                        SettingsSection(
                            title: "Studio Rig & Connections",
                            palette: palette
                        ) {
                            DanteStudioButton(
                                "Configure…",
                                style: .ghost,
                                compact: true,
                                palette: palette
                            ) {
                                onOpenSettingsTab(.browser)
                            }
                        } content: {
                            rigStatusRow(
                                icon: "globe",
                                title: "Browser Monitor",
                                status: settings.browserServerEnabled
                                    ? "Live · \(browserViewerCount) \(browserViewerCount == 1 ? "viewer" : "viewers")"
                                    : "Off",
                                isLive: settings.browserServerEnabled
                            ) { onOpenSettingsTab(.browser) }

                            SettingsRowDivider(palette: palette)

                            rigStatusRow(
                                icon: "ipad.and.iphone",
                                title: "Director Console",
                                status: settings.directorModeEnabled
                                    ? "Live · \(directorClientCount) \(directorClientCount == 1 ? "client" : "clients")"
                                    : "Off",
                                isLive: settings.directorModeEnabled
                            ) { onOpenSettingsTab(.director) }

                            SettingsRowDivider(palette: palette)

                            rigStatusRow(
                                icon: "record.circle",
                                title: "OBS Studio",
                                status: isOBSConnected ? "Connected" : (settings.obsWebSocketEnabled ? "Enabled" : "Off"),
                                isLive: isOBSConnected
                            ) { onOpenSettingsTab(.obs) }
                        }

                        if settings.browserServerEnabled || settings.directorModeEnabled {
                            DanteInlineNotice(
                                icon: "network.badge.shield.half.filled",
                                message: "Browser Monitor and Director Console run over unencrypted local Wi-Fi (LAN). Use only on trusted studio networks.",
                                tone: .warning,
                                palette: palette
                            )
                        }
                    }
                    .frame(maxWidth: DanteLayout.stageContentMaxWidth, alignment: .leading)
                    .padding(.horizontal, DanteSpacing.space2XL)
                    .padding(.top, DanteSpacing.space2XL)
                    .padding(.bottom, DanteSpacing.spaceXL)
                    Spacer(minLength: 0)
                }
            }

            // Aligned Bottom Action Dock with Single Primary CTA (`⌘↩`)
            HStack {
                Spacer(minLength: 0)
                StudioActionDock(palette: palette, maxWidth: DanteLayout.stageContentMaxWidth) {
                    HStack(spacing: DanteSpacing.spaceSM) {
                        Image(systemName: settings.overlayMode == .pinned ? "macwindow.on.rectangle" : "macwindow")
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        Text("\(settings.overlayMode.label) · \(settings.listeningMode.label)")
                            .font(DanteTypography.metadata)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: DanteSpacing.spaceSM)

                    DanteStudioButton(
                        "Edit Script",
                        icon: "pencil.line",
                        style: .secondary,
                        compact: true,
                        isDisabled: isPrompterActive,
                        palette: palette,
                        action: onBackToWrite
                    )
                    .help("Return to Write stage (⌘1)")

                    DanteStudioButton(
                        isPrompterActive
                            ? "Stop Prompter"
                            : (isOBSTwoWayArmed ? "Start Prompter + OBS" : "Start Prompter"),
                        icon: isPrompterActive ? "stop.fill" : "play.fill",
                        shortcutBadge: isPrompterActive ? nil : "⌘↩",
                        style: isPrompterActive ? .recording : .primary,
                        compact: false,
                        isDisabled: (!isPrompterActive && !hasPlayableContent) || isRecordingDictation,
                        palette: palette
                    ) {
                        audioMeter.stop()
                        onStartOrStopPrompter()
                    }
                    .accessibilityIdentifier("macFilmStartPrompterButton")
                    .help(startHelpText)
                }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, DanteSpacing.space2XL)
            .padding(.top, DanteSpacing.spaceSM)
            .padding(.bottom, DanteSpacing.spaceMD)
        }
        .background(palette.settingsCanvasBackground)
        .onChange(of: settings.listeningMode) { _, newMode in
            if newMode == .classic {
                audioMeter.stop()
            }
        }
        .onDisappear {
            audioMeter.stop()
            cameraCoordinator.stop(owner: .filmPreflight, reason: .filmStageIneligible)
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Film stage preflight")
        .accessibilityIdentifier("macStudioFilmStage")
    }

    private var listeningModeExplanation: String {
        switch settings.listeningMode {
        case .wordTracking:
            return "Smart Follow (voice-synced scrolling) locks highlight progress to every word you speak."
        case .silencePaused:
            return "Voice-Activated scrolls smoothly while you speak and pauses whenever you stop."
        case .classic:
            return "Classic Auto-Scroll glides at your target pace without needing a microphone."
        }
    }

    private func rigStatusRow(
        icon: String,
        title: String,
        status: String,
        isLive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            SettingsRow(
                title: title,
                icon: icon,
                iconColor: isLive ? palette.statusSuccess : palette.textSecondary,
                palette: palette
            ) {
                HStack(spacing: 8) {
                    SettingsStatusPill(
                        label: status,
                        color: isLive ? palette.statusSuccess : palette.textTertiary,
                        palette: palette
                    )
                    Image(systemName: "chevron.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

/// Isolated leaf view so 15 Hz `audioMeter.level` mutations never invalidate
/// `StudioFilmStageView.body` or the live `MacCameraPreviewSurfaceView`.
private struct FilmStageMicTestRow: View {
    let audioMeter: MacAudioMeterMonitor
    let listeningMode: ListeningMode
    let canTestMic: Bool
    let palette: DantePalette
    let onOpenVoiceSettings: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                DanteStudioButton(
                    audioMeter.isRunning ? "Stop Mic Test" : "Test Mic",
                    icon: audioMeter.isRunning ? "stop.fill" : "mic.fill",
                    style: audioMeter.isRunning ? .danger : .secondary,
                    compact: true,
                    isDisabled: !canTestMic && !audioMeter.isRunning,
                    palette: palette
                ) {
                    if audioMeter.isRunning {
                        audioMeter.stop()
                    } else {
                        audioMeter.start(listeningMode: listeningMode)
                    }
                }
                .accessibilityIdentifier("macFilmTestMicButton")

                if audioMeter.isRunning {
                    DanteStudioThinProgressBar(
                        progress: Double(audioMeter.level),
                        tint: palette.statusSuccess,
                        palette: palette,
                        height: 6
                    )
                    .frame(maxWidth: 220)
                    .accessibilityLabel("Live microphone input level")
                }

                Spacer(minLength: 8)

                DanteStudioButton(
                    "Voice Settings…",
                    style: .ghost,
                    compact: true,
                    palette: palette,
                    action: onOpenVoiceSettings
                )
            }

            if let status = audioMeter.statusMessage {
                Text(status)
                    .font(.system(size: 11.5))
                    .foregroundStyle(palette.textSecondary)
            }
        }
    }
}

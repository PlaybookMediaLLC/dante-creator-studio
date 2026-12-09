//
//  StudioFilmStageView.swift
//  Dante for Creators
//
//  Stage 3 ("▶ Film") of the unified macOS Studio workflow (`#146` Phase 4 / D10, D22, D26,
//  PERF-1, SEC-6, UX-2, UX-3):
//  - Clear preflight summary (Script metrics, Voice Follow vs Classic Auto-Scroll, Display mode)
//  - Default-OFF opt-in "Test Mic" button using `MacAudioMeterMonitor` (zero idle CPU/HFP shift)
//  - Session-scoped "Show for this take only" screen-share override (`D22` / `UX-3` / `SEC-6`)
//  - Studio rig cards (Browser Monitor, Director Console, OBS Studio) with unencrypted-LAN disclosure
//  - Single primary Start / Stop Prompter CTA (`⌘↩`) with disabled-reason explanation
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

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                // Hero Preflight Header & Single Primary CTA
                HStack(alignment: .center, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Film")
                            .font(.title2.weight(.bold))
                            .foregroundStyle(palette.textPrimary)
                        Text("\(scriptTitle) · \(metrics.summaryLabel) · \(pageCount) \(pageCount == 1 ? "page" : "pages")")
                            .font(.callout)
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(2)
                    }
                    Spacer()

                    Button {
                        audioMeter.stop()
                        onStartOrStopPrompter()
                    } label: {
                        HStack(spacing: 8) {
                            Image(systemName: isPrompterActive ? "stop.fill" : "play.fill")
                                .font(.system(size: 13, weight: .bold))
                            Text(
                                isPrompterActive
                                    ? "Stop Prompter"
                                    : (isOBSTwoWayArmed ? "Start Prompter + OBS" : "Start Prompter")
                            )
                            .font(.callout.weight(.semibold))
                            if !isPrompterActive {
                                Text("⌘↩")
                                    .font(.system(size: 11, weight: .medium, design: .monospaced))
                                    .opacity(0.85)
                            }
                        }
                        .foregroundStyle(.white)
                        .padding(.horizontal, 18)
                        .padding(.vertical, 10)
                        .background(
                            isPrompterActive ? palette.recordActionFill : palette.accent,
                            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled((!isPrompterActive && !hasPlayableContent) || isRecordingDictation)
                    .opacity(((!isPrompterActive && !hasPlayableContent) || isRecordingDictation) ? 0.5 : 1)
                    .accessibilityIdentifier("macFilmStartPrompterButton")
                    .help(startHelpText)
                }
                .padding(16)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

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

                if !hasPlayableContent && !isPrompterActive {
                    HStack(spacing: 10) {
                        Image(systemName: "info.circle.fill")
                            .foregroundStyle(palette.statusWarningText)
                        Text("Your script is empty. Add or import script text in Write before starting the teleprompter.")
                            .font(.callout)
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        DanteStudioButton(
                            "Go to Write",
                            style: .secondary,
                            compact: true,
                            palette: palette
                        ) {
                            onBackToWrite()
                        }
                    }
                    .padding(12)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(palette.statusWarningText.opacity(0.4), lineWidth: 1)
                    )
                }

                // Preflight Cards
                LazyVGrid(columns: [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)], spacing: 12) {
                    // Voice & Opt-In Mic Test Card (`PERF-1`, `SEC-6`)
                    preflightCard(icon: "waveform.path.ecg", title: "Scrolling Mode") {
                        VStack(alignment: .leading, spacing: 10) {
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

                            Text(listeningModeExplanation)
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)

                            HStack(spacing: 10) {
                                DanteStudioButton(
                                    audioMeter.isRunning ? "Stop Mic Test" : "Test Mic",
                                    icon: audioMeter.isRunning ? "stop.fill" : "mic.fill",
                                    style: .secondary,
                                    compact: true,
                                    isDisabled: !canTestMic && !audioMeter.isRunning,
                                    palette: palette
                                ) {
                                    if audioMeter.isRunning {
                                        audioMeter.stop()
                                    } else {
                                        audioMeter.start(listeningMode: settings.listeningMode)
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
                                    .accessibilityLabel("Live microphone input level")
                                }

                                Spacer()

                                Button("Voice Settings…") {
                                    audioMeter.stop()
                                    onOpenSettingsTab(.guidance)
                                }
                                .buttonStyle(.plain)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.accentText)
                            }

                            if let status = audioMeter.statusMessage {
                                Text(status)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }
                    }

                    // Display & Screen-Share Privacy Card (`D22`, `UX-3`, `SEC-6`)
                    preflightCard(icon: "macwindow", title: "Teleprompter & Privacy") {
                        VStack(alignment: .leading, spacing: 10) {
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

                            if settings.hideFromScreenShare {
                                Toggle(isOn: $showOnScreenShareThisTakeOnly) {
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text("Show in screen share for this take only")
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(palette.textPrimary)
                                        Text(
                                            showOnScreenShareThisTakeOnly
                                                ? "Overlay will be visible to Zoom/OBS during this take, then automatically revert to hidden."
                                                : "Hidden from Zoom, OBS, and screen recordings (default)."
                                        )
                                        .font(.caption)
                                        .foregroundStyle(
                                            showOnScreenShareThisTakeOnly
                                                ? palette.statusWarningText
                                                : palette.textSecondary
                                        )
                                        .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                .toggleStyle(.switch)
                                .controlSize(.small)
                                .disabled(isPrompterActive)
                                .accessibilityIdentifier("macFilmScreenShareThisTakeToggle")
                            } else {
                                HStack(alignment: .top, spacing: 8) {
                                    Image(systemName: "eye.fill")
                                        .foregroundStyle(palette.statusWarningText)
                                    Text("Always visible in screen sharing (configured in Settings → Prompter).")
                                        .font(.caption)
                                        .foregroundStyle(palette.statusWarningText)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }

                            HStack {
                                Spacer()
                                Button("Prompter Settings…") {
                                    onOpenSettingsTab(.teleprompter)
                                }
                                .buttonStyle(.borderless)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.accentText)
                            }
                        }
                    }
                }

                // Opt-In Framing Preview Card (`#56`, collapsed by default; zero idle camera/CPU)
                FilmStageFramingPreflightCard(
                    settings: settings,
                    coordinator: cameraCoordinator,
                    isPrompterActive: isPrompterActive,
                    isFramingDisabled: isRecordingDictation || settings.directorModeEnabled,
                    palette: palette
                )

                // Studio Rig & Connections Status (`J7`)
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Studio Rig & Connections")
                            .font(.headline)
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Button("Configure Connections…") {
                            onOpenSettingsTab(.browser)
                        }
                        .buttonStyle(.borderless)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.accentText)
                    }

                    HStack(spacing: 10) {
                        rigStatusPill(
                            title: "Browser Monitor",
                            status: settings.browserServerEnabled
                                ? "Live · \(browserViewerCount) \(browserViewerCount == 1 ? "viewer" : "viewers")"
                                : "Off",
                            isLive: settings.browserServerEnabled
                        ) { onOpenSettingsTab(.browser) }

                        rigStatusPill(
                            title: "Director Console",
                            status: settings.directorModeEnabled
                                ? "Live · \(directorClientCount) \(directorClientCount == 1 ? "client" : "clients")"
                                : "Off",
                            isLive: settings.directorModeEnabled
                        ) { onOpenSettingsTab(.director) }

                        rigStatusPill(
                            title: "OBS Studio",
                            status: isOBSConnected ? "Connected" : (settings.obsWebSocketEnabled ? "Enabled" : "Off"),
                            isLive: isOBSConnected
                        ) { onOpenSettingsTab(.obs) }
                    }

                    if settings.browserServerEnabled || settings.directorModeEnabled {
                        HStack(spacing: 8) {
                            Image(systemName: "network.badge.shield.half.filled")
                                .foregroundStyle(palette.statusWarningText)
                            Text("Browser Monitor and Director Console run over unencrypted local Wi-Fi (LAN). Use only on trusted studio networks.")
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                }
                .padding(14)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
            .padding(22)
        }
        .background(palette.canvasBackground)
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

    private func preflightCard<Content: View>(
        icon: String,
        title: String,
        @ViewBuilder content: () -> Content
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(palette.accentText)
                Text(title)
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
            }
            content()
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func rigStatusPill(
        title: String,
        status: String,
        isLive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Circle()
                    .fill(isLive ? palette.statusSuccess : palette.textTertiary.opacity(0.5))
                    .frame(width: 8, height: 8)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(status)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer(minLength: 4)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }
}

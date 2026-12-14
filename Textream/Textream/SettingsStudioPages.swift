//
//  SettingsStudioPages.swift
//  Dante for Creators
//
//  Voice & AI, Studio, Integrations, and System pages for SettingsView.
//

import AppKit
import SwiftUI

struct LocalizedSpeechLocale: Identifiable, Hashable, Sendable {
    let id: String
    let displayName: String
}

extension SettingsView {

    // MARK: - Guidance Page

    var guidanceTab: some View {
        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.guidance.label,
                subtitle: SettingsTab.guidance.subtitle,
                palette: palette
            )

            SettingsSection(title: "Tracking mode", palette: palette) {
                SettingsRow(
                    title: "Listening mode",
                    subtitle: settings.listeningMode.description,
                    icon: settings.listeningMode.icon,
                    iconColor: palette.accent,
                    palette: palette
                ) {
                    SettingsMenuPicker(
                        options: ListeningMode.allCases,
                        selection: $settings.listeningMode,
                        minWidth: 152,
                        accessibilityTitle: "Listening mode",
                        palette: palette,
                        iconForOption: \.icon,
                        labelForOption: \.label
                    )
                }

                if settings.listeningMode == .wordTracking {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Smart Follow active",
                        subtitle: "Automatically recovers when you ad-lib, pause, skip a paragraph, or re-read a line.",
                        icon: "waveform.path.ecg",
                        iconColor: palette.accent,
                        palette: palette
                    ) {
                        SettingsStatusPill(
                            label: "Active",
                            color: palette.statusSuccess,
                            palette: palette
                        )
                    }

                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Speech engine",
                        subtitle: settings.speechEngine.description,
                        icon: settings.speechEngine == .local ? "cpu" : "apple.logo",
                        palette: palette
                    ) {
                        SettingsSegmentedPill(
                            options: SpeechEngine.allCases,
                            selection: $settings.speechEngine,
                            palette: palette,
                            labelForOption: \.label
                        )
                    }

                    if settings.speechEngine == .local {
                        SettingsRowDivider(palette: palette)
                        localModelSummaryRow
                    }

                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Speech language",
                        subtitle: settings.speechEngine == .local
                            ? "Used when supported by the selected model; some local models auto-detect language."
                            : "Select the spoken language for macOS speech recognition.",
                        icon: "globe",
                        palette: palette
                    ) {
                        if supportedLocales.isEmpty {
                            ProgressView()
                                .controlSize(.small)
                                .accessibilityLabel("Loading speech languages")
                        } else {
                            SettingsStringMenuPicker(
                                options: supportedLocales.map {
                                    SettingsDropdownOption(id: $0.id, label: $0.displayName)
                                },
                                selectedID: $settings.speechLocale,
                                placeholder: selectedLocaleDisplayName,
                                minWidth: 168,
                                maxWidth: 224,
                                accessibilityTitle: "Speech language",
                                palette: palette
                            )
                        }
                    }

                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Test guidance",
                        subtitle: isPrompterActive
                            ? "Stop the active teleprompter before running a live transcription test."
                            : "Listen with \(settings.speechEngine.label) and verify live transcription accuracy.",
                        icon: "play.circle",
                        palette: palette
                    ) {
                        SettingsActionButton(
                            "Test Guidance",
                            icon: "waveform",
                            isDisabled: isPrompterActive,
                            palette: palette
                        ) {
                            activeSheet = .guidanceTest(settings.speechEngine)
                        }
                    }
                }
            }

            SettingsSection(
                title: "Audio & pacing",
                palette: palette,
                trailing: {
                    if settings.listeningMode != .classic {
                        Button {
                            refreshMicrophones()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("Refresh")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Refresh microphones")
                    }
                }
            ) {
                if settings.listeningMode != .classic {
                    SettingsRow(
                        title: "Microphone input",
                        subtitle: "Select the audio device used for voice tracking and dictation.",
                        icon: "mic",
                        palette: palette
                    ) {
                        SettingsStringMenuPicker(
                            options: [SettingsDropdownOption(id: "", label: "System Default")]
                                + availableMics.map { SettingsDropdownOption(id: $0.uid, label: $0.name) },
                            selectedID: $settings.selectedMicUID,
                            placeholder: "System Default",
                            minWidth: 168,
                            maxWidth: 224,
                            accessibilityTitle: "Microphone input",
                            palette: palette
                        )
                    }
                }

                if settings.listeningMode != .classic && settings.listeningMode != .wordTracking {
                    SettingsRowDivider(palette: palette)
                }

                if settings.listeningMode != .wordTracking {
                    SettingsSliderRow(
                        title: "Scroll speed",
                        subtitle: "Target reading rate used in Classic and Voice-Activated scrolling modes.",
                        valueLabel: String(format: "%.1f wps", settings.scrollSpeed),
                        value: $settings.scrollSpeed,
                        range: 0.5...8.0,
                        step: 0.5,
                        leadingLabel: "Slower (0.5 wps)",
                        trailingLabel: "Faster (8.0 wps)",
                        palette: palette
                    )
                }
            }
        }
    }

    private var localModelSummaryRow: some View {
        let installed = modelStore.model(named: settings.localModelFilename)
        let hasAnyInstalled = !modelStore.models.isEmpty
        let subtitle: String
        if let installed {
            subtitle = "\(installed.displayName) (\(installed.sizeMB) MB) — runs 100% on this Mac."
        } else if hasAnyInstalled {
            subtitle = "\(modelStore.models.count) local model(s) installed. Choose one to enable offline tracking."
        } else {
            subtitle = "No local model installed yet. Open Speech Models to download from Hugging Face."
        }

        return SettingsRow(
            title: "Active local model",
            subtitle: subtitle,
            icon: "cpu",
            iconColor: installed != nil ? palette.statusSuccess : palette.textTertiary,
            palette: palette
        ) {
            HStack(spacing: 8) {
                if hasAnyInstalled {
                    SettingsStringMenuPicker(
                        options: modelStore.models.map {
                            SettingsDropdownOption(id: $0.filename, label: "\($0.displayName) — \($0.sizeMB) MB")
                        },
                        selectedID: $settings.localModelFilename,
                        placeholder: "Select model…",
                        minWidth: 140,
                        maxWidth: 196,
                        accessibilityTitle: "Active local speech model",
                        palette: palette
                    )
                }

                SettingsActionButton("Manage…", palette: palette) {
                    activeSheet = .modelManager
                }
            }
        }
    }

    // MARK: - Speech Models Page

    var modelsTab: some View {
        let activeDownloads = modelDownloads.states.values.filter(\.isActive).count
        let firstFailure = modelDownloads.states
            .sorted { $0.key < $1.key }
            .compactMap { if case .failed(let msg) = $0.value { return msg } else { return nil } }
            .first
        let installedModel = modelStore.model(named: settings.localModelFilename)
        let hasAnyModels = !modelStore.models.isEmpty

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.models.label,
                subtitle: SettingsTab.models.subtitle,
                palette: palette
            )

            SettingsSection(title: "Engine & hardware", palette: palette) {
                SettingsRow(
                    title: "Speech engine",
                    subtitle: "Switch Smart Follow to Local Model so audio never leaves this Mac.",
                    icon: "lock.shield",
                    iconColor: settings.speechEngine == .local ? palette.accent : palette.textSecondary,
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: SpeechEngine.allCases,
                        selection: $settings.speechEngine,
                        palette: palette,
                        labelForOption: \.label
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: LocalSpeechHardwareAdvisor.isAppleSilicon ? "Apple Silicon ready" : "Intel Mac detected",
                    subtitle: LocalSpeechHardwareAdvisor.isAppleSilicon
                        ? "\(LocalSpeechHardwareAdvisor.physicalMemoryGB) GB unified memory available for Metal-accelerated streaming models."
                        : "\(LocalSpeechHardwareAdvisor.physicalMemoryGB) GB RAM. Lightweight models and Apple Speech are recommended for real-time tracking.",
                    icon: "cpu",
                    iconColor: LocalSpeechHardwareAdvisor.isAppleSilicon ? palette.statusSuccess : palette.statusWarning,
                    palette: palette
                ) {
                    SettingsStatusPill(
                        label: LocalSpeechHardwareAdvisor.isAppleSilicon ? "Metal GPU" : "CPU Mode",
                        color: LocalSpeechHardwareAdvisor.isAppleSilicon ? palette.statusSuccess : palette.statusWarning,
                        palette: palette
                    )
                }
            }

            SettingsSection(
                title: "Installed models",
                subtitle: "Models marked Live stream words as you speak. All weights stay locally on disk.",
                palette: palette,
                trailing: {
                    SettingsActionButton("Manage Models…", icon: "plus", isProminent: true, palette: palette) {
                        activeSheet = .modelManager
                    }
                }
            ) {
                SettingsRow(
                    title: "Model status",
                    subtitle: localModelStatusText(
                        activeDownloads: activeDownloads,
                        failure: firstFailure,
                        installed: installedModel,
                        hasAnyModels: hasAnyModels
                    ),
                    icon: "waveform",
                    iconColor: localModelStatusColor(
                        activeDownloads: activeDownloads,
                        failure: firstFailure,
                        installed: installedModel
                    ),
                    palette: palette
                ) {
                    SettingsStatusPill(
                        label: localModelStatusBadge(
                            activeDownloads: activeDownloads,
                            installed: installedModel,
                            hasAnyModels: hasAnyModels
                        ),
                        color: localModelStatusColor(
                            activeDownloads: activeDownloads,
                            failure: firstFailure,
                            installed: installedModel
                        ),
                        palette: palette
                    )
                }

                if hasAnyModels {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Selected model",
                        subtitle: "Active model loaded when Smart Follow starts in Local Model mode.",
                        palette: palette
                    ) {
                        SettingsStringMenuPicker(
                            options: modelStore.models.map {
                                SettingsDropdownOption(id: $0.filename, label: "\($0.displayName) — \($0.sizeMB) MB")
                            },
                            selectedID: $settings.localModelFilename,
                            placeholder: "Select a model…",
                            minWidth: 168,
                            maxWidth: 224,
                            accessibilityTitle: "Selected local speech model",
                            palette: palette
                        )
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Local models folder",
                    subtitle: "Inspect downloaded GGUF weights or drag custom model files directly into Finder.",
                    icon: "folder",
                    palette: palette
                ) {
                    SettingsActionButton("Reveal in Finder", icon: "arrow.up.forward", palette: palette) {
                        modelStore.revealInFinder()
                    }
                }
            }

            rambleLocalLLMSection
        }
    }

    private var rambleLocalLLMSection: some View {
        let policy: LocalLLMEndpointPolicy = settings.rambleLocalLLMAllowLAN
            ? .loopbackAndPrivateLAN
            : .loopbackOnly
        let endpointValidation = LocalLLMEndpointValidator.validate(rambleLLMEndpointDraft, policy: policy)
        let modelValidation = LocalLLMEndpointValidator.validateModelName(rambleLLMModelDraft)

        return SettingsSection(title: "Ramble script refinement", palette: palette) {
            SettingsRow(
                title: "Optional Local LLM Server (Loopback)",
                subtitle: "Optionally tighten voice rambles with a local Ollama or OpenAI-compatible server on this Mac. Disabled by default; deterministic cleanup works 100% offline without it.",
                icon: "sparkles",
                iconColor: settings.rambleLocalLLMEnabled ? palette.accentText : palette.textSecondary,
                palette: palette
            ) {
                Toggle("", isOn: $settings.rambleLocalLLMEnabled)
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .accessibilityLabel("Enable optional local LLM server for Ramble tightening")
            }

            if settings.rambleLocalLLMEnabled {
                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Server URL",
                    subtitle: {
                        if case .failure(let error) = endpointValidation {
                            return error.localizedDescription
                        }
                        return "Loopback only by default (e.g. http://127.0.0.1:11434 or http://localhost:1234/v1). HTTP redirects and proxies are blocked."
                    }(),
                    palette: palette
                ) {
                    TextField("http://127.0.0.1:11434", text: $rambleLLMEndpointDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 224)
                        .accessibilityLabel("Local LLM server URL")
                        .onChange(of: rambleLLMEndpointDraft) { _, updated in
                            settings.rambleLocalLLMEndpoint = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                            rambleLLMProbeMessage = nil
                        }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Model name",
                    subtitle: {
                        if !rambleLLMModelDraft.isEmpty, case .failure(let error) = modelValidation {
                            return error.localizedDescription
                        }
                        return "Exact model ID served locally (e.g. llama3.2, qwen2.5:7b)."
                    }(),
                    palette: palette
                ) {
                    TextField("llama3.2", text: $rambleLLMModelDraft)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 224)
                        .accessibilityLabel("Local LLM model name")
                        .onChange(of: rambleLLMModelDraft) { _, updated in
                            settings.rambleLocalLLMModel = updated.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Allow private LAN hosts",
                    subtitle: "Opt in to connect to another machine on your private studio network (10.x, 172.16-31.x, 192.168.x, or .local). Public cloud URLs are always blocked.",
                    palette: palette
                ) {
                    Toggle("", isOn: $settings.rambleLocalLLMAllowLAN)
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .accessibilityLabel("Allow private LAN hosts for local LLM")
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Connection check",
                    subtitle: rambleLLMProbeMessage ?? "Verify your local server responds before using it in Ramble.",
                    icon: rambleLLMProbeMessage == nil
                        ? "network"
                        : (rambleLLMProbeSucceeded ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"),
                    iconColor: rambleLLMProbeMessage == nil
                        ? palette.textSecondary
                        : (rambleLLMProbeSucceeded ? palette.statusSuccess : palette.statusDanger),
                    palette: palette
                ) {
                    SettingsActionButton(
                        isProbingRambleLLM ? "Testing…" : "Test Local Endpoint",
                        icon: "bolt.horizontal",
                        palette: palette
                    ) {
                        guard !isProbingRambleLLM else { return }
                        isProbingRambleLLM = true
                        rambleLLMProbeMessage = nil
                        let urlString = settings.rambleLocalLLMEndpoint
                        let allowLAN = settings.rambleLocalLLMAllowLAN
                        Task {
                            let service = RambleRefinementService()
                            do {
                                let result = try await service.testLocalLLMEndpoint(
                                    endpointURL: urlString,
                                    allowLAN: allowLAN
                                )
                                await MainActor.run {
                                    rambleLLMProbeSucceeded = result.reachable
                                    rambleLLMProbeMessage = result.summary
                                    if settings.rambleLocalLLMModel.isEmpty, let first = result.availableModels.first {
                                        settings.rambleLocalLLMModel = first
                                        rambleLLMModelDraft = first
                                    }
                                    isProbingRambleLLM = false
                                }
                            } catch {
                                await MainActor.run {
                                    rambleLLMProbeSucceeded = false
                                    rambleLLMProbeMessage = error.localizedDescription
                                    isProbingRambleLLM = false
                                }
                            }
                        }
                    }
                    .disabled(isProbingRambleLLM)
                }
            }
        }
    }

    // MARK: - External Display Page

    var externalTab: some View {
        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.external.label,
                subtitle: SettingsTab.external.subtitle,
                palette: palette
            )

            SettingsSection(title: "Output mode", palette: palette) {
                SettingsRow(
                    title: "External display output",
                    subtitle: settings.externalDisplayMode.description,
                    icon: "rectangle.on.rectangle",
                    iconColor: settings.externalDisplayMode == .off ? palette.textSecondary : palette.accent,
                    palette: palette
                ) {
                    SettingsSegmentedPill(
                        options: ExternalDisplayMode.allCases,
                        selection: $settings.externalDisplayMode,
                        palette: palette,
                        labelForOption: \.label
                    )
                }

                if settings.externalDisplayMode == .mirror {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Mirror axis",
                        subtitle: settings.mirrorAxis.description,
                        icon: "arrow.left.and.right",
                        palette: palette
                    ) {
                        SettingsSegmentedPill(
                            options: MirrorAxis.allCases,
                            selection: $settings.mirrorAxis,
                            palette: palette,
                            labelForOption: \.label
                        )
                    }
                }
            }

            SettingsSection(
                title: "Elgato Prompter Software Brain",
                subtitle: "Drive an Elgato Prompter or glass beamsplitter rig directly with Dante Smart Follow and offline speech models — no Camera Hub Voice Sync required.",
                palette: palette
            ) {
                let primaryDisplayID = CGMainDisplayID()
                let mainID: CGDirectDisplayID = primaryDisplayID != 0
                    ? primaryDisplayID
                    : (NSScreen.screens.first?.displayID ?? 0)
                let displayDescriptors = availableScreens.map { screen in
                    ExternalDisplayDescriptor(
                        displayID: screen.displayID,
                        localizedName: screen.localizedName,
                        pixelWidth: Int(screen.frame.width * screen.backingScaleFactor),
                        pixelHeight: Int(screen.frame.height * screen.backingScaleFactor),
                        isMainDisplay: screen.displayID == mainID
                    )
                }
                let elgatoMatch = ElgatoPrompterDetector.detectBestMatch(in: displayDescriptors)

                SettingsRow(
                    title: elgatoMatch.map { "Detected: \($0.model.displayName)" } ?? "One-click Elgato Prompter rig setup",
                    subtitle: elgatoMatch.map {
                        "Matched \"\($0.display.localizedName)\" (\($0.display.pixelWidth)×\($0.display.pixelHeight)). Configures horizontal mirror, anti-blue-flare tint, and Smart Follow."
                    } ?? "Connect your Elgato Prompter via USB or click Apply to configure mirror mode, anti-blue-flare dimming, and Smart Follow.",
                    icon: "sparkles.tv",
                    iconColor: elgatoMatch != nil ? palette.accent : palette.textSecondary,
                    palette: palette
                ) {
                    Button("Apply Rig Mode") {
                        settings.applyElgatoPrompterSoftwareBrain(
                            displayID: elgatoMatch?.display.displayID ?? settings.externalScreenID,
                            model: elgatoMatch?.model ?? .prompter9Inch,
                            preferOfflineASR: true
                        )
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Anti-blue-flare beamsplitter filter",
                    subtitle: "Applies a warm low-blue text tint and luminance cap on mirrored displays to prevent blue lens flare.",
                    icon: "sun.min",
                    palette: palette
                ) {
                    Toggle("", isOn: $settings.elgatoAntiBlueFlareEnabled)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Auto-recover DisplayLink reconnects",
                    subtitle: "Re-seats the external prompter automatically after macOS sleep/wake or USB DisplayLink drops.",
                    icon: "arrow.triangle.2.circlepath",
                    palette: palette
                ) {
                    Toggle("", isOn: $settings.elgatoAutoRecoverDisplayLink)
                        .labelsHidden()
                        .toggleStyle(.switch)
                }
            }

            if settings.externalDisplayMode != .off {
                SettingsSection(
                    title: "Target display",
                    subtitle: "Choose the monitor or Sidecar iPad that receives the external teleprompter feed.",
                    palette: palette,
                    trailing: {
                        Button {
                            refreshScreens()
                        } label: {
                            HStack(spacing: 4) {
                                Image(systemName: "arrow.clockwise")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("Refresh")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(palette.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Refresh external displays")
                    }
                ) {
                    displaySelectionRows(
                        screens: availableScreens,
                        selectedID: $settings.externalScreenID,
                        emptyMessage: "No external displays detected. Connect a monitor or enable Sidecar, then click Refresh."
                    )
                }
            }
        }
    }

    // MARK: - Remote Page

    var browserTab: some View {
        let _ = browserRestartNonce
        let browserIsRunning = service.browserServer.isRunning
        let remoteURL = "http://\(localIP):\(settings.browserServerPort)"
        let parsedPort = SettingsNetworkValidator.parseLANPort(browserPortDraft)
        let directorBridgeActive = settings.directorModeEnabled || settings.lanScriptSyncEnabled
        let hasCollision = parsedPort.map {
            directorBridgeActive && SettingsNetworkValidator.lanPortsCollide($0, settings.directorServerPort)
        } ?? false
        let portValidationMessage: String? = {
            if parsedPort == nil {
                return "Enter a port between 1024 and 65534."
            }
            if hasCollision {
                return "Port collides with Director / Wi-Fi Sync (\(settings.directorServerPort)–\(settings.directorServerPort + 1))."
            }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.browser.label,
                subtitle: SettingsTab.browser.subtitle,
                palette: palette
            )

            SettingsSection(title: "LAN browser server", palette: palette) {
                SettingsRow(
                    title: "Enable Browser Monitor",
                    subtitle: "Serve a live web teleprompter to any iPhone, Android, tablet, or TV browser on the same Wi-Fi.",
                    icon: "antenna.radiowaves.left.and.right",
                    iconColor: settings.browserServerEnabled ? palette.accent : palette.textSecondary,
                    palette: palette
                ) {
                    HStack(spacing: 12) {
                        SettingsStatusPill(
                            label: settings.browserServerEnabled
                                ? (browserIsRunning ? "Running" : "Starting")
                                : "Off",
                            color: settings.browserServerEnabled
                                ? (browserIsRunning ? palette.statusSuccess : palette.statusWarning)
                                : palette.textTertiary,
                            palette: palette
                        )
                        Toggle("", isOn: $settings.browserServerEnabled)
                            .labelsHidden()
                            .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                            .accessibilityLabel("Enable Browser Monitor")
                    }
                }

                if settings.browserServerEnabled {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Browser Monitor URL",
                        subtitle: "Open this address on any device connected to your local Wi-Fi network.",
                        icon: "link",
                        palette: palette
                    ) {
                        SettingsCopyablePill(
                            value: remoteURL,
                            accentValue: true,
                            accessibilityContext: "Browser Monitor URL",
                            palette: palette
                        )
                    }

                    SettingsRowDivider(palette: palette)

                    qrCodeSectionRow(
                        title: "Quick scan QR code",
                        subtitle: "Point your phone or tablet camera at the QR code to launch Browser Monitor instantly.",
                        url: remoteURL
                    )
                }
            }

            if settings.browserServerEnabled {
                SettingsSection(
                    title: "Network port",
                    subtitle: "Uses port \(settings.browserServerPort) (HTTP) and \(settings.browserServerPort + 1) (WebSocket).",
                    palette: palette
                ) {
                    SettingsRow(
                        title: "Server port",
                        subtitle: portValidationMessage ?? "Click Restart after changing the port number (1024–65534).",
                        icon: "network",
                        iconColor: portValidationMessage != nil ? palette.statusDanger : nil,
                        palette: palette
                    ) {
                        HStack(spacing: 8) {
                            DanteStudioInputField(
                                placeholder: "7373",
                                text: $browserPortDraft,
                                isMonospaced: true,
                                accessibilityLabel: "Browser Monitor server port",
                                palette: palette
                            )
                            .frame(width: 82)
                            .onSubmit { commitBrowserPortAndRestart() }

                            SettingsActionButton(
                                "Restart",
                                icon: "arrow.clockwise",
                                isDisabled: parsedPort == nil || hasCollision,
                                palette: palette
                            ) {
                                commitBrowserPortAndRestart()
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - Director Page

    var directorTab: some View {
        let directorURL = "http://\(directorLocalIP):\(settings.directorServerPort)"
        let activePIN = service.directorPairingCode
        let directorBridgeActive = settings.directorModeEnabled || settings.lanScriptSyncEnabled
        let directorFullyActive = service.directorServer.isHTTPRunning && service.directorServer.isWebSocketRunning
        let obsState = service.obsClient.state
        let parsedPort = SettingsNetworkValidator.parseLANPort(directorPortDraft)
        let hasCollision = parsedPort.map {
            settings.browserServerEnabled && SettingsNetworkValidator.lanPortsCollide($0, settings.browserServerPort)
        } ?? false
        let portValidationMessage: String? = {
            if parsedPort == nil {
                return "Enter a port between 1024 and 65534."
            }
            if hasCollision {
                return "Port collides with Browser Monitor (\(settings.browserServerPort)–\(settings.browserServerPort + 1))."
            }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.director.label,
                subtitle: SettingsTab.director.subtitle,
                palette: palette
            )

            SettingsSection(title: "Director server", palette: palette) {
                SettingsRow(
                    title: "Enable Director Console",
                    subtitle: "Locks the local script editor so a remote director or iOS Studio Remote can drive live reads.",
                    icon: "megaphone",
                    iconColor: settings.directorModeEnabled ? palette.accent : palette.textSecondary,
                    palette: palette
                ) {
                    HStack(spacing: 12) {
                        SettingsStatusPill(
                            label: settings.directorModeEnabled
                                ? (directorFullyActive ? "Active" : (service.directorBindError != nil ? "Error" : "Starting"))
                                : "Off",
                            color: settings.directorModeEnabled
                                ? (directorFullyActive ? palette.statusSuccess : (service.directorBindError != nil ? palette.statusDanger : palette.statusWarning))
                                : palette.textTertiary,
                            palette: palette
                        )
                        Toggle("", isOn: $settings.directorModeEnabled)
                            .labelsHidden()
                            .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                            .accessibilityLabel("Enable Director Console")
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Allow Wi-Fi Script Sync Bridge",
                    subtitle: "Sync scripts over local Wi-Fi (Bonjour) with PIN-paired Dante iOS devices without locking the Mac editor.",
                    icon: "wifi",
                    iconColor: settings.lanScriptSyncEnabled ? palette.accent : palette.textSecondary,
                    palette: palette
                ) {
                    HStack(spacing: 12) {
                        if settings.lanScriptSyncEnabled {
                            SettingsStatusPill(
                                label: service.isDirectorLocalNetworkDenied
                                    ? "Permission Denied"
                                    : (service.isDirectorBridgeRunning ? "Listening" : (service.directorBindError != nil ? "Error" : "Starting")),
                                color: service.isDirectorLocalNetworkDenied || service.directorBindError != nil
                                    ? palette.statusDanger
                                    : (service.isDirectorBridgeRunning ? palette.statusSuccess : palette.statusWarning),
                                palette: palette
                            )
                        }
                        Toggle("", isOn: $settings.lanScriptSyncEnabled)
                            .labelsHidden()
                            .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                            .accessibilityLabel("Allow Wi-Fi Script Sync Bridge")
                    }
                }

                if let bindError = service.directorBindError, directorBridgeActive {
                    SettingsRowDivider(palette: palette)
                    SettingsRow(
                        title: service.isDirectorLocalNetworkDenied ? "Local Network access required" : "Network listener error",
                        subtitle: service.isDirectorLocalNetworkDenied
                            ? "Allow Dante for Creators in System Settings → Privacy & Security → Local Network, then toggle back on."
                            : bindError,
                        icon: "exclamationmark.triangle.fill",
                        iconColor: palette.statusDanger,
                        palette: palette
                    ) {
                        EmptyView()
                    }
                }

                if settings.directorModeEnabled {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Director web URL",
                        subtitle: "Smart Follow is automatically enabled whenever a remote director starts reading.",
                        icon: "globe",
                        palette: palette
                    ) {
                        SettingsCopyablePill(
                            value: directorURL,
                            accentValue: true,
                            accessibilityContext: "Director URL",
                            palette: palette
                        )
                    }
                }

                if directorBridgeActive && !activePIN.isEmpty {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "iOS Studio Remote PIN",
                        subtitle: "Discovered automatically via Bonjour on trusted local Wi-Fi (unencrypted LAN ws://).",
                        icon: "iphone.radiowaves.left.and.right",
                        iconColor: palette.accent,
                        palette: palette
                    ) {
                        SettingsCopyablePill(
                            value: activePIN,
                            accentValue: true,
                            isSensitive: true,
                            accessibilityContext: "iOS Studio Remote PIN",
                            palette: palette
                        )
                    }
                }

                if settings.directorModeEnabled {
                    SettingsRowDivider(palette: palette)

                    qrCodeSectionRow(
                        title: "Director QR code",
                        subtitle: "Scan from an iPad or producer laptop to open the Director control panel.",
                        url: directorURL
                    )
                }
            }

            if directorBridgeActive {
                SettingsSection(
                    title: "Network port",
                    subtitle: settings.directorModeEnabled
                        ? "Uses port \(settings.directorServerPort) (HTTP) and \(settings.directorServerPort + 1) (WebSocket)."
                        : "Studio Remote & Wi-Fi Sync bridge uses port \(settings.directorServerPort + 1) (WebSocket).",
                    palette: palette
                ) {
                    SettingsRow(
                        title: "Director server port",
                        subtitle: portValidationMessage ?? "Click Restart after updating the port (1024–65534). Generates a fresh pairing PIN.",
                        icon: "network",
                        iconColor: portValidationMessage != nil ? palette.statusDanger : nil,
                        palette: palette
                    ) {
                        HStack(spacing: 8) {
                            TextField("7575", text: $directorPortDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 82)
                                .accessibilityLabel("Director server port")
                                .onSubmit { commitDirectorPortAndRestart() }

                            SettingsActionButton(
                                "Restart",
                                icon: "arrow.clockwise",
                                isDisabled: parsedPort == nil || hasCollision,
                                palette: palette
                            ) {
                                commitDirectorPortAndRestart()
                            }
                        }
                    }
                }
            }

            SettingsSection(
                title: "Studio integrations",
                subtitle: "Connect broadcast automation and hands-free hardware controllers.",
                palette: palette
            ) {
                SettingsRow(
                    title: "OBS Studio WebSocket v5",
                    subtitle: "Auto-start and stop your teleprompter in sync with OBS recordings.",
                    icon: "record.circle",
                    iconColor: obsState.isConnected ? palette.statusSuccess : palette.textSecondary,
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        SettingsStatusPill(
                            label: obsState.label,
                            color: obsStateColor(obsState),
                            palette: palette
                        )
                        SettingsActionButton("Configure", palette: palette) {
                            selectedTab = .obs
                        }
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Clickers, foot pedals & controllers",
                    subtitle: "Presenter clickers, USB/Bluetooth foot pedals (F13–F19), and gamepads.",
                    icon: "gamecontroller",
                    iconColor: globalHotkeyStatusColor,
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        SettingsStatusPill(
                            label: globalHotkeyCompactStatusLabel,
                            color: globalHotkeyStatusColor,
                            palette: palette
                        )
                        SettingsActionButton("View Bindings", palette: palette) {
                            selectedTab = .shortcuts
                        }
                    }
                }

                if settings.globalHotkeysEnabled && !accessibilityMonitor.canMonitorGlobally {
                    SettingsRowDivider(palette: palette)

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Local hotkeys are active. Grant macOS background input permission so clickers, foot pedals, Spacebar, ←, and M keep working while OBS, Keynote, or Zoom is focused.")
                            .font(.system(size: 11.5))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            SettingsActionButton(
                                "Grant Access…",
                                icon: "hand.raised",
                                isProminent: true,
                                palette: palette
                            ) {
                                accessibilityMonitor.requestAccess()
                            }
                            .accessibilityLabel("Grant macOS background input permission")

                            SettingsActionButton(
                                "Open System Settings",
                                icon: "gearshape",
                                palette: palette
                            ) {
                                accessibilityMonitor.openSystemSettings()
                            }
                            .accessibilityLabel("Open macOS Privacy settings")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
        }
        .onAppear {
            accessibilityMonitor.refresh()
        }
    }

    // MARK: - OBS Studio Page

    var obsTab: some View {
        let obsState = service.obsClient.state
        let sanitizedHost = SettingsNetworkValidator.sanitizeOBSHost(obsHostDraft)
        let parsedOBSPort = SettingsNetworkValidator.parseOBSPort(obsPortDraft)
        let hostIsRemote = sanitizedHost.map { !SettingsNetworkValidator.isLoopbackHost($0) } ?? false
        let endpointValidationMessage: String? = {
            if sanitizedHost == nil {
                return "Enter a hostname or IP address without a scheme (e.g., 127.0.0.1)."
            }
            if parsedOBSPort == nil {
                return "Enter a valid TCP port between 1 and 65535."
            }
            if hostIsRemote {
                return "Uses unencrypted ws:// on your local network. Use only on a trusted studio LAN."
            }
            return nil
        }()

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.obs.label,
                subtitle: SettingsTab.obs.subtitle,
                palette: palette
            )

            SettingsSection(title: "WebSocket connection", palette: palette) {
                let isOBSRecording = obsState.isConnected && service.obsClient.isOBSRecording
                let statusPillLabel = isOBSRecording ? "Recording" : obsState.label
                let statusPillColor = isOBSRecording ? palette.statusDanger : obsStateColor(obsState)
                let connectionSubtitle: String = {
                    if let reqErr = service.obsClient.lastRequestError, !reqErr.isEmpty {
                        return reqErr
                    }
                    return "Enable Tools → WebSocket Server Settings inside OBS Studio (v28+)."
                }()

                SettingsRow(
                    title: "Connect to OBS WebSocket",
                    subtitle: connectionSubtitle,
                    icon: "record.circle",
                    iconColor: isOBSRecording
                        ? palette.statusDanger
                        : (obsState.isConnected ? palette.statusSuccess : palette.textSecondary),
                    palette: palette
                ) {
                    HStack(spacing: 12) {
                        SettingsStatusPill(
                            label: statusPillLabel,
                            color: statusPillColor,
                            palette: palette
                        )
                        .help(isOBSRecording ? "\(obsState.label) — Recording active" : obsState.label)
                        Toggle("", isOn: $settings.obsWebSocketEnabled)
                            .labelsHidden()
                            .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                            .accessibilityLabel("Connect to OBS WebSocket")
                    }
                }

                if settings.obsWebSocketEnabled {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Server host & port",
                        subtitle: endpointValidationMessage
                            ?? "Use 127.0.0.1 for OBS running on this Mac, or a trusted studio LAN IP.",
                        icon: "server.rack",
                        iconColor: (sanitizedHost == nil || parsedOBSPort == nil)
                            ? palette.statusDanger
                            : (hostIsRemote ? palette.statusWarning : nil),
                        palette: palette
                    ) {
                        HStack(spacing: 8) {
                            TextField("127.0.0.1", text: $obsHostDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 136)
                                .accessibilityLabel("OBS server host")
                                .onSubmit { commitOBSConnection() }

                            TextField("4455", text: $obsPortDraft)
                                .textFieldStyle(.roundedBorder)
                                .font(.system(size: 12.5, design: .monospaced))
                                .frame(width: 68)
                                .accessibilityLabel("OBS server port")
                                .onSubmit { commitOBSConnection() }
                        }
                    }

                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Password",
                        subtitle: "Optional OBS WebSocket authentication password.",
                        icon: "key",
                        palette: palette
                    ) {
                        HStack(spacing: 8) {
                            SecureField("Optional", text: $settings.obsPassword)
                                .textFieldStyle(.roundedBorder)
                                .frame(width: 152)
                                .accessibilityLabel("OBS WebSocket password")
                                .onSubmit { commitOBSConnection() }

                            SettingsActionButton(
                                "Reconnect",
                                icon: "arrow.clockwise",
                                isDisabled: sanitizedHost == nil || parsedOBSPort == nil,
                                palette: palette
                            ) {
                                commitOBSConnection()
                            }
                        }
                    }
                }
            }

            if settings.obsWebSocketEnabled {
                SettingsSection(
                    title: "Recording automation",
                    subtitle: "Keep OBS recording and Dante captions/markers anchored to 00:00:00:00.",
                    palette: palette
                ) {
                    SettingsToggleRow(
                        title: "Trigger OBS recording when starting prompter",
                        subtitle: "Send StartRecord to OBS and anchor take captions/markers to the confirmed Record Start event.",
                        icon: "record.circle.fill",
                        iconColor: palette.statusDanger,
                        isOn: $settings.obsTriggerRecordingOnStart,
                        palette: palette
                    )

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Stop OBS recording when prompter stops",
                        subtitle: "Send StopRecord when you dismiss a take that Dante started in OBS.",
                        icon: "stop.circle",
                        isOn: $settings.obsStopRecordingOnStop,
                        palette: palette
                    )
                    .disabled(!settings.obsTriggerRecordingOnStart)
                    .opacity(settings.obsTriggerRecordingOnStart ? 1 : 0.45)
                    .accessibilityHint(
                        settings.obsTriggerRecordingOnStart
                            ? ""
                            : "Enable Trigger OBS recording when starting prompter first"
                    )

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Auto-start teleprompter on OBS Record Start",
                        subtitle: "Launch the active script immediately when OBS begins recording.",
                        icon: "play.fill",
                        iconColor: palette.accent,
                        isOn: $settings.obsAutoStartTeleprompter,
                        palette: palette
                    )

                    SettingsRowDivider(palette: palette)

                    SettingsToggleRow(
                        title: "Auto-stop teleprompter on OBS Record Stop",
                        subtitle: "Dismiss the teleprompter cleanly as soon as OBS stops recording.",
                        icon: "stop.fill",
                        isOn: $settings.obsAutoStopTeleprompter,
                        palette: palette
                    )
                }
            }
        }
    }

    // MARK: - Shortcuts & Hardware Page

    var globalHotkeyCompactStatusLabel: String {
        guard settings.globalHotkeysEnabled else { return "Local Only" }
        return accessibilityMonitor.canMonitorGlobally ? "Global Active" : "Local Only"
    }

    var globalHotkeyPermissionBadgeLabel: String {
        guard settings.globalHotkeysEnabled else { return "Local Only" }
        return accessibilityMonitor.canMonitorGlobally ? "Granted" : "Permission Needed"
    }

    var globalHotkeyStatusColor: Color {
        guard settings.globalHotkeysEnabled else { return palette.textTertiary }
        return accessibilityMonitor.canMonitorGlobally ? palette.statusSuccess : palette.statusWarning
    }

    var shortcutsTab: some View {
        let isTrusted = accessibilityMonitor.canMonitorGlobally
        let permissionTitle = accessibilityMonitor.isSandboxed
            ? "macOS Input Monitoring permission"
            : "macOS Accessibility permission"
        let permissionSubtitle: String = {
            if !settings.globalHotkeysEnabled {
                return "Global background key monitoring is off. Hotkeys still work when Dante is focused, and Bluetooth game controllers work in the background."
            }
            if isTrusted {
                return "Active — presenter clickers, USB/Bluetooth foot pedals (F13–F19), Spacebar, ←, and M keep working while OBS, Keynote, Zoom, or Loom is focused."
            }
            return "Falling back to local-only hotkeys until macOS background input permission is granted."
        }()

        return VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.shortcuts.label,
                subtitle: SettingsTab.shortcuts.subtitle,
                palette: palette
            )

            SettingsSection(
                title: "Global hotkeys & background hardware",
                subtitle: "Observe presenter clickers, foot pedals (F13–F19), and studio keys while OBS, Keynote, Zoom, or Loom remains foreground.",
                palette: palette
            ) {
                SettingsToggleRow(
                    title: "Enable global hotkeys & clickers",
                    subtitle: "Keep clickers, USB/Bluetooth foot pedals, Spacebar, ←, and M active while another app has focus. Typed text is never read or logged.",
                    icon: "keyboard",
                    iconColor: globalHotkeyStatusColor,
                    isOn: $settings.globalHotkeysEnabled,
                    palette: palette
                )

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: permissionTitle,
                    subtitle: permissionSubtitle,
                    icon: isTrusted ? "checkmark.shield" : "hand.raised",
                    iconColor: globalHotkeyStatusColor,
                    palette: palette
                ) {
                    SettingsStatusPill(
                        label: globalHotkeyPermissionBadgeLabel,
                        color: globalHotkeyStatusColor,
                        palette: palette
                    )
                }
                .accessibilityElement(children: .combine)

                if settings.globalHotkeysEnabled && !isTrusted {
                    SettingsRowDivider(palette: palette)

                    VStack(alignment: .leading, spacing: 10) {
                        Text("Because Dante's teleprompter stays non-activating so OBS, Keynote, and Zoom remain focused, macOS requires background input access to observe hardware clickers and foot pedals while another app is active. Only virtual key codes are checked during live sessions, and Secure Event Input (password fields) is always respected.")
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 8) {
                            SettingsActionButton(
                                "Grant Access…",
                                icon: "hand.raised",
                                isProminent: true,
                                palette: palette
                            ) {
                                accessibilityMonitor.requestAccess()
                            }
                            .accessibilityLabel("Grant macOS background input permission")

                            SettingsActionButton(
                                "Open System Settings",
                                icon: "gearshape",
                                palette: palette
                            ) {
                                accessibilityMonitor.openSystemSettings()
                            }
                            .accessibilityLabel("Open macOS Privacy settings")
                        }
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 13)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }

                SettingsRowDivider(palette: palette)

                VStack(alignment: .leading, spacing: 4) {
                    Text("Studio compatibility tip")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("Global hotkeys are observe-only: the active app also receives shared keys (for example, Space in Keynote/Zoom or . in Keynote). Typing inside foreground text fields automatically suppresses Space/M/arrows while keeping F13–F19 foot pedals active. For Logitech Spotlight or AirTurn pedals, use keyboard/HID mode (PgUp/PgDn, Arrows, or F13–F19).")
                        .font(.system(size: 11.5))
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            SettingsSection(
                title: "Clickers, foot pedals & game controllers",
                subtitle: "Hands-free hardware controls work automatically during any live teleprompter session.",
                palette: palette
            ) {
                shortcutBindingRow(
                    title: "Play or pause",
                    subtitle: "Toggle scrolling and voice tracking mid-take (also skips an active pre-roll countdown).",
                    icon: "playpause",
                    keys: ["Space", ".", "F13", "Btn A"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Rewind sentence or restart card",
                    subtitle: "Jump back cleanly to re-deliver the current sentence, or restart/go back in Talking Points mode.",
                    icon: "arrow.counterclockwise",
                    keys: ["←", "F14", "Btn B"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Next page or cue card",
                    subtitle: "Advance to the following script page, slide note, or Talking Points card.",
                    icon: "arrow.right.square",
                    keys: ["PgDn", "→", "F17"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Previous page or cue card",
                    subtitle: "Return to the previous page or Talking Points card.",
                    icon: "arrow.left.square",
                    keys: ["PgUp", "F16"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Adjust scroll speed",
                    subtitle: "Fine-tune scrolling speed in ±0.5 words/sec increments.",
                    icon: "speedometer",
                    keys: ["↑", "↓", "F18", "F19"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Drop NLE timeline marker",
                    subtitle: "Stamp a timestamped marker for Final Cut Pro / DaVinci / Premiere export.",
                    icon: "bookmark",
                    keys: ["M", "F15", "Btn X"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Quick-edit current line or card",
                    subtitle: "Local only — pause and fix wording inline without leaving the prompter (Save & Resume with ⌘↩, Cancel with Esc).",
                    icon: "pencil.line",
                    keys: ["E", "⌘E"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Stop live teleprompter",
                    subtitle: "Local only — dismiss the active overlay when Dante is focused so pressing Esc in OBS or Keynote never ends a take.",
                    icon: "escape",
                    keys: ["Esc"]
                )
            }

            SettingsSection(title: "Studio workspace shortcuts", palette: palette) {
                shortcutBindingRow(
                    title: "Quick Composer & script search",
                    subtitle: "Open the command palette from anywhere in Dante.",
                    icon: "magnifyingglass",
                    keys: ["⌘K"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Start teleprompter",
                    subtitle: "Begin reading the current script page immediately.",
                    icon: "play.fill",
                    keys: ["⌘↩"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Format for Teleprompter",
                    subtitle: "Split long breath traps and dense blocks into clean spoken lines while preserving [stage cues] and Undo.",
                    icon: "wand.and.stars",
                    keys: ["⇧⌘F"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Takes History",
                    subtitle: "Browse saved takes and export captions or NLE markers.",
                    icon: "clock.arrow.circlepath",
                    keys: ["⌘⇧T"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "New script",
                    subtitle: "Create a fresh script in your studio library.",
                    icon: "square.and.pencil",
                    keys: ["⌘N"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Open file or presentation",
                    subtitle: "Import .dante, text, or Keynote/PowerPoint speaker notes.",
                    icon: "folder",
                    keys: ["⌘O"]
                )
                SettingsRowDivider(palette: palette)
                shortcutBindingRow(
                    title: "Toggle settings",
                    subtitle: "Open or close the Settings workspace.",
                    icon: "gearshape",
                    keys: ["⌘,"]
                )
            }
        }
        .onAppear {
            accessibilityMonitor.refresh()
        }
    }

    // MARK: - About & Reset Page

    var aboutTab: some View {
        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.about.label,
                subtitle: SettingsTab.about.subtitle,
                palette: palette
            )

            SettingsSection(title: "Application", palette: palette) {
                SettingsRow(
                    title: DanteAppLinks.appName,
                    subtitle: DanteAppLinks.companyName,
                    palette: palette
                ) {
                    if let icon = NSImage(named: "AppIcon") {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 34, height: 34)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    } else {
                        Text("D")
                            .font(.system(size: 14, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: 34, height: 34)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Version",
                    subtitle: "Copy for support diagnostics and bug reports.",
                    palette: palette
                ) {
                    SettingsCopyablePill(
                        value: appVersionLabel,
                        accessibilityContext: "app version",
                        palette: palette
                    )
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Creator Setup Guide",
                    subtitle: "Re-open the quick studio onboarding tour and format presets.",
                    icon: "sparkles",
                    palette: palette
                ) {
                    SettingsActionButton("Open Guide", palette: palette) {
                        closeSettings()
                        NotificationCenter.default.post(name: .openOnboarding, object: nil)
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Open source acknowledgements",
                    subtitle: AppUpdateController.isSupportedByBuild
                        ? "View licenses for Textream, OpenDyslexic, TranscribeCpp, Sparkle, and local speech models."
                        : "View licenses for Textream, OpenDyslexic, TranscribeCpp, and local speech models.",
                    icon: "doc.text",
                    palette: palette
                ) {
                    SettingsActionButton("View Licenses", palette: palette) {
                        activeSheet = .acknowledgements
                    }
                }

                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: "Support & privacy",
                    subtitle: DanteAppLinks.copyrightNotice,
                    icon: "hand.raised",
                    palette: palette
                ) {
                    HStack(spacing: 8) {
                        SettingsExternalLinkPill(
                            title: "Support",
                            destination: DanteAppLinks.supportURL,
                            palette: palette
                        )
                        SettingsExternalLinkPill(
                            title: "Privacy",
                            destination: DanteAppLinks.privacyURL,
                            palette: palette
                        )
                    }
                }
            }

            #if !APP_STORE
            softwareUpdatesSection
            #endif

            SettingsSection(title: "Danger zone", palette: palette) {
                SettingsRow(
                    title: "Reset all settings",
                    subtitle: "Restore every appearance, teleprompter, speech, and studio integration option to factory defaults.",
                    palette: palette
                ) {
                    Button(role: .destructive) {
                        showResetConfirmation = true
                    } label: {
                        Text("Reset all settings")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(palette.statusDanger)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .fixedSize()
                }
            }
        }
    }

    #if !APP_STORE
    private var softwareUpdatesStatusColor: Color {
        switch updateController.status {
        case .readyToInstall, .updateAvailable:
            return palette.accent
        case .upToDate:
            return palette.statusSuccess
        case .checking, .downloading:
            return palette.statusWarning
        case .error:
            return palette.statusDanger
        case .idle, .unconfigured:
            return palette.textTertiary
        }
    }

    private var softwareUpdatesSubtitle: String {
        if let notice = updateController.deferralNotice {
            return notice
        }
        if isPrompterActive {
            return "Stop the active teleprompter session before checking for or installing updates."
        }
        if updateController.readyToInstallVersion != nil && modelDownloads.hasActiveDownload {
            return "Wait for the active speech model download to finish before restarting to install."
        }
        switch updateController.status {
        case .unconfigured:
            return "Automatic signed updates are active in notarized release builds."
        case .checking:
            return "Checking creators.usedante.app for signed Dante for Creators updates…"
        case .updateAvailable(let version):
            return "Dante for Creators v\(version) is available. Click Check Now to review and install."
        case .downloading(let version):
            return "Downloading and verifying Dante for Creators v\(version) in the background…"
        case .readyToInstall(let version):
            return "Dante for Creators v\(version) is verified and will install automatically when you quit, or restart now."
        case .error(let message):
            return message
        case .upToDate(let checkedAt):
            return "Last checked \(checkedAt.formatted(date: .abbreviated, time: .shortened))."
        case .idle:
            if let lastChecked = updateController.lastUpdateCheckDate {
                return "Last checked \(lastChecked.formatted(date: .abbreviated, time: .shortened))."
            }
            return "EdDSA-signed updates with zero hardware profiling or tracking."
        }
    }

    @ViewBuilder
    private var softwareUpdatesSection: some View {
        SettingsSection(
            title: "Software updates",
            subtitle: "Direct macOS builds verify every update with Ed25519 and Apple Developer ID signatures.",
            palette: palette,
            trailing: {
                SettingsStatusPill(
                    label: updateController.status.badgeLabel,
                    color: softwareUpdatesStatusColor,
                    palette: palette
                )
            }
        ) {
            SettingsRow(
                title: updateController.readyToInstallVersion != nil ? "Update ready to install" : "Check for updates",
                subtitle: softwareUpdatesSubtitle,
                icon: updateController.readyToInstallVersion != nil ? "arrow.clockwise.circle" : "arrow.down.circle",
                iconColor: updateController.readyToInstallVersion != nil ? palette.accent : palette.textSecondary,
                palette: palette
            ) {
                if let readyVersion = updateController.readyToInstallVersion {
                    SettingsActionButton(
                        "Restart to v\(readyVersion)",
                        icon: "arrow.clockwise",
                        isProminent: true,
                        isDisabled: isPrompterActive || modelDownloads.hasActiveDownload,
                        palette: palette
                    ) {
                        updateController.installStagedUpdateNow()
                    }
                } else {
                    SettingsActionButton(
                        "Check Now",
                        icon: "arrow.triangle.2.circlepath",
                        isDisabled: !updateController.canTriggerManualCheck || isPrompterActive,
                        palette: palette
                    ) {
                        updateController.checkForUpdates()
                    }
                }
            }

            SettingsRowDivider(palette: palette)

            SettingsToggleRow(
                title: "Check for updates automatically",
                subtitle: "Checks on launch and in the background when no active take is running.",
                icon: "clock.arrow.circlepath",
                isOn: $updateController.automaticallyChecksForUpdates,
                palette: palette
            )
            .disabled(!updateController.isConfiguredForSignedUpdates)
            .opacity(updateController.isConfiguredForSignedUpdates ? 1 : 0.55)

            SettingsRowDivider(palette: palette)

            SettingsToggleRow(
                title: "Download updates automatically",
                subtitle: "Downloads verified updates in the background and installs them on quit — never interrupts an active take.",
                icon: "arrow.down.to.line.circle",
                isOn: $updateController.automaticallyDownloadsUpdates,
                palette: palette
            )
            .disabled(!updateController.isConfiguredForSignedUpdates || !updateController.automaticallyChecksForUpdates)
            .opacity(updateController.isConfiguredForSignedUpdates && updateController.automaticallyChecksForUpdates ? 1 : 0.55)
        }
    }
    #endif

    // MARK: - Shared Helpers

    func shortcutBindingRow(
        title: String,
        subtitle: String,
        icon: String,
        keys: [String]
    ) -> some View {
        SettingsRow(title: title, subtitle: subtitle, icon: icon, palette: palette) {
            HStack(spacing: 5) {
                ForEach(keys, id: \.self) { key in
                    DanteKeycapBadge(label: key, palette: palette)
                }
            }
            .fixedSize()
        }
    }

    @ViewBuilder
    func displaySelectionRows(
        screens: [NSScreen],
        selectedID: Binding<UInt32>,
        emptyMessage: String
    ) -> some View {
        if screens.isEmpty {
            SettingsRow(
                title: "No displays available",
                subtitle: emptyMessage,
                icon: "exclamationmark.triangle",
                iconColor: palette.statusWarning,
                palette: palette
            ) {
                EmptyView()
            }
        } else {
            ForEach(Array(screens.enumerated()), id: \.element.displayID) { index, screen in
                if index > 0 {
                    SettingsRowDivider(palette: palette)
                }
                let isSelected = selectedID.wrappedValue == screen.displayID
                Button {
                    selectedID.wrappedValue = screen.displayID
                } label: {
                    SettingsRow(
                        title: screen.displayName,
                        subtitle: "\(Int(screen.frame.width)) × \(Int(screen.frame.height))",
                        icon: "display",
                        iconColor: isSelected ? palette.accent : palette.textSecondary,
                        palette: palette
                    ) {
                        if isSelected {
                            Image(systemName: "checkmark.circle.fill")
                                .font(.system(size: 15))
                                .foregroundStyle(palette.accentText)
                        } else {
                            Circle()
                                .strokeBorder(palette.borderStrong, lineWidth: 1.25)
                                .frame(width: 15, height: 15)
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(screen.displayName), \(Int(screen.frame.width)) by \(Int(screen.frame.height))")
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }

    func qrCodeSectionRow(title: String, subtitle: String, url: String) -> some View {
        SettingsRow(title: title, subtitle: subtitle, icon: "qrcode", palette: palette) {
            SettingsQRCodeView(url: url, size: 86, palette: palette)
        }
    }

    private func commitBrowserPortAndRestart() {
        guard let port = SettingsNetworkValidator.parseLANPort(browserPortDraft) else { return }
        if (settings.directorModeEnabled || settings.lanScriptSyncEnabled)
            && SettingsNetworkValidator.lanPortsCollide(port, settings.directorServerPort) {
            return
        }
        settings.browserServerPort = port
        browserPortDraft = String(port)
        service.browserServer.stop()
        browserRestartNonce &+= 1
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            if settings.browserServerEnabled {
                service.browserServer.start()
            }
            localIP = BrowserServer.localIPAddress() ?? "localhost"
            browserRestartNonce &+= 1
        }
    }

    private func commitDirectorPortAndRestart() {
        guard let port = SettingsNetworkValidator.parseLANPort(directorPortDraft) else { return }
        if settings.browserServerEnabled && SettingsNetworkValidator.lanPortsCollide(port, settings.browserServerPort) {
            return
        }
        settings.directorServerPort = port
        directorPortDraft = String(port)
        service.directorServer.stop()
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            service.updateDirectorServer()
            directorLocalIP = BrowserServer.localIPAddress() ?? "localhost"
        }
    }

    private func commitOBSConnection() {
        guard let host = SettingsNetworkValidator.sanitizeOBSHost(obsHostDraft),
              let port = SettingsNetworkValidator.parseOBSPort(obsPortDraft) else { return }
        settings.obsHost = host
        settings.obsPort = port
        obsHostDraft = host
        obsPortDraft = String(port)
        service.updateOBSConnection()
    }

    private var selectedLocaleDisplayName: String {
        if let match = supportedLocales.first(where: { $0.id == settings.speechLocale }) {
            return match.displayName
        }
        return Locale.current.localizedString(forIdentifier: settings.speechLocale) ?? settings.speechLocale
    }

    private func obsStateColor(_ state: OBSConnectionState) -> Color {
        switch state {
        case .connected:    return palette.statusSuccess
        case .connecting:   return palette.statusWarning
        case .error:        return palette.statusDanger
        case .disconnected: return palette.textTertiary
        }
    }

    private func localModelStatusColor(
        activeDownloads: Int,
        failure: String?,
        installed: LocalSpeechModel?
    ) -> Color {
        if activeDownloads > 0 { return palette.accent }
        if failure != nil { return palette.statusDanger }
        if installed != nil { return palette.statusSuccess }
        return palette.textTertiary
    }

    private func localModelStatusBadge(
        activeDownloads: Int,
        installed: LocalSpeechModel?,
        hasAnyModels: Bool
    ) -> String {
        if activeDownloads > 0 {
            return "\(Int(modelDownloads.overallProgress * 100))%"
        }
        if installed != nil { return "Ready" }
        return hasAnyModels ? "Not selected" : "Not installed"
    }

    private func localModelStatusText(
        activeDownloads: Int,
        failure: String?,
        installed: LocalSpeechModel?,
        hasAnyModels: Bool
    ) -> String {
        if activeDownloads > 0 {
            let pct = Int(modelDownloads.overallProgress * 100)
            return activeDownloads == 1
                ? "Downloading model — \(pct)% complete."
                : "Downloading \(activeDownloads) models — \(pct)% complete."
        }
        if let failure {
            return failure
        }
        if let installed {
            return "\(installed.displayName) ready (\(installed.sizeMB) MB)."
        }
        if hasAnyModels {
            return "\(modelStore.models.count) local model(s) installed. Choose one below to activate offline tracking."
        }
        return "No on-device model installed. Click Manage Models to download from Hugging Face."
    }

    // MARK: - Dante Cloud Page

    var danteCloudTab: some View {
        DanteCloudSettingsMacSection(
            settings: settings,
            palette: palette
        )
    }
}

// MARK: - Dante Cloud Settings View (macOS Connections)

struct DanteCloudSettingsMacSection: View {
    @Bindable var settings: NotchSettings
    let palette: DantePalette
    let tokenStore: any DanteCloudTokenStoring

    private static let fallbackApprovalURLString = "https://creators.usedante.app/app/security#device-auth"

    @State private var deviceClient: BetterAuthDeviceClient
    @State private var activeAttemptID: UUID?
    @State private var storedSession: DanteCloudAuthSession?
    @State private var activeUserCode: String?
    @State private var activeApprovalURL: URL?
    @State private var isRequestingCode = false
    @State private var isPollingApproval = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?
    @State private var authTask: Task<Void, Never>?
    @State private var resetTask: Task<Void, Never>?

    init(
        settings: NotchSettings,
        palette: DantePalette,
        tokenStore: any DanteCloudTokenStoring = DanteCloudKeychainStore.shared,
        deviceClient: BetterAuthDeviceClient = BetterAuthDeviceClient()
    ) {
        self.settings = settings
        self.palette = palette
        self.tokenStore = tokenStore
        _deviceClient = State(initialValue: deviceClient)
    }

    var body: some View {
        let ndaPolicy = settings.effectiveEnterpriseNDAPolicy

        VStack(alignment: .leading, spacing: 26) {
            SettingsPageHeader(
                title: SettingsTab.danteCloud.label,
                subtitle: SettingsTab.danteCloud.subtitle,
                palette: palette
            )

            accountSection
            cloudSyncSection
            enterpriseNDASection(policy: ndaPolicy)
        }
        .onAppear {
            refreshStoredSession()
        }
        .onDisappear {
            cancelDeviceAuthorization()
        }
    }

    // MARK: - Account & 6-Character Device Code Sign-In

    private var accountSection: some View {
        SettingsSection(
            title: "Dante Cloud Account",
            subtitle: "Device-only Apple Keychain authentication using RFC 8628 6-character device codes. Local Scripts stored on this Mac are never deleted when you sign out.",
            palette: palette
        ) {
            if let session = storedSession {
                SettingsRow(
                    title: session.userEmail ?? "Dante Cloud Account",
                    subtitle: signedInSubtitle(for: session),
                    icon: "checkmark.shield.fill",
                    iconColor: palette.statusSuccess,
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        SettingsStatusPill(
                            label: "Signed In",
                            color: palette.statusSuccess,
                            palette: palette
                        )

                        SettingsActionButton(
                            "Sign Out",
                            icon: "rectangle.portrait.and.arrow.right",
                            isDestructive: true,
                            palette: palette
                        ) {
                            signOut()
                        }
                        .accessibilityIdentifier("macSettingsDanteCloudSignOutButton")
                    }
                }
            } else {
                SettingsRow(
                    title: "Sign in with 6-Character Device Code",
                    subtitle: signedOutSubtitle,
                    icon: isPollingApproval ? "clock.badge.checkmark" : "person.crop.circle.badge.checkmark",
                    iconColor: errorMessage != nil
                        ? palette.statusDanger
                        : (isPollingApproval ? palette.accentText : palette.textSecondary),
                    palette: palette
                ) {
                    HStack(spacing: 10) {
                        SettingsStatusPill(
                            label: isPollingApproval ? "Awaiting Approval" : "Signed Out",
                            color: isPollingApproval ? palette.statusWarning : palette.textTertiary,
                            palette: palette
                        )

                        if isRequestingCode || isPollingApproval {
                            SettingsActionButton(
                                "Cancel",
                                icon: "xmark",
                                palette: palette
                            ) {
                                cancelDeviceAuthorization()
                            }
                            .accessibilityIdentifier("macSettingsDanteCloudCancelAuthButton")
                        } else {
                            SettingsActionButton(
                                "Sign in with 6-Character Device Code",
                                icon: "key.horizontal",
                                isProminent: true,
                                palette: palette
                            ) {
                                beginDeviceCodeSignIn()
                            }
                            .accessibilityIdentifier("macSettingsDanteCloudSignInButton")
                        }
                    }
                }

                if let userCode = activeUserCode {
                    SettingsRowDivider(palette: palette)

                    SettingsRow(
                        title: "Enter this code on creators.usedante.app",
                        subtitle: "Approve this Mac at https://creators.usedante.app/app/security#device-auth. Waiting for confirmation…",
                        icon: "number.square",
                        iconColor: palette.accentText,
                        palette: palette
                    ) {
                        HStack(spacing: 8) {
                            SettingsCopyablePill(
                                value: userCode,
                                accentValue: true,
                                accessibilityContext: "Dante Cloud 6-character device code",
                                palette: palette
                            )

                            SettingsActionButton(
                                "Open Approval Page",
                                icon: "arrow.up.right.square",
                                palette: palette
                            ) {
                                openApprovalPage()
                            }
                            .accessibilityIdentifier("macSettingsDanteCloudOpenApprovalButton")
                        }
                    }
                }
            }

            if let message = errorMessage ?? statusMessage {
                SettingsRowDivider(palette: palette)

                SettingsRow(
                    title: errorMessage != nil ? "Authentication status" : "Status",
                    subtitle: message,
                    icon: errorMessage != nil ? "exclamationmark.triangle.fill" : "info.circle",
                    iconColor: errorMessage != nil ? palette.statusDanger : palette.accentText,
                    palette: palette
                ) {
                    EmptyView()
                }
            }
        }
    }

    // MARK: - Cloud Script Sync (Opt-In)

    private var cloudSyncSection: some View {
        SettingsSection(
            title: "Cloud Script Sync (Opt-In)",
            subtitle: "Zero-cloud-by-default. Scripts stay strictly local on this Mac unless you opt in.",
            palette: palette
        ) {
            SettingsRow(
                title: "Cloud Script Sync (Opt-In)",
                subtitle: settings.cloudSyncEnabled
                    ? (storedSession != nil
                        ? "Enabled. Syncs Scripts with your Dante Cloud workspace while keeping full local copies on this Mac."
                        : "Enabled. Sign in with a 6-character device code above to start syncing Scripts.")
                    : "Off by default. Zero Scripts leave this Mac via Dante Cloud unless enabled.",
                icon: "icloud.and.arrow.up",
                iconColor: settings.cloudSyncEnabled ? palette.accentText : palette.textSecondary,
                palette: palette
            ) {
                HStack(spacing: 12) {
                    SettingsStatusPill(
                        label: settings.cloudSyncEnabled
                            ? (storedSession != nil ? "Enabled" : "Sign In Required")
                            : "Off",
                        color: settings.cloudSyncEnabled
                            ? (storedSession != nil ? palette.statusSuccess : palette.statusWarning)
                            : palette.textTertiary,
                        palette: palette
                    )

                    Toggle("", isOn: $settings.cloudSyncEnabled)
                        .labelsHidden()
                        .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                        .accessibilityLabel("Cloud Script Sync (Opt-In)")
                        .accessibilityIdentifier("macSettingsDanteCloudSyncToggle")
                }
            }
        }
    }

    // MARK: - Enterprise NDA Status Badge

    private func enterpriseNDASection(policy: EnterpriseNDAPolicy) -> some View {
        SettingsSection(
            title: "Enterprise NDA Protection",
            subtitle: "Controls local-only audio and media isolation across speech tracking, uploads, and hosted AI.",
            palette: palette
        ) {
            SettingsRow(
                title: "Enterprise NDA Status",
                subtitle: policy.localOnlyNDAMode
                    ? "Local-only audio and media protection active. Cloud speech recognition, cloud media uploads, and hosted AI proxy calls are blocked."
                    : "Standard cloud policy. Enable Local-Only Media below to lock speech audio and media assets strictly on this Mac.",
                icon: policy.localOnlyNDAMode ? "lock.shield.fill" : "shield",
                iconColor: policy.localOnlyNDAMode ? palette.statusSuccess : palette.textSecondary,
                palette: palette
            ) {
                SettingsStatusPill(
                    label: policy.shieldStatusLabel,
                    color: policy.localOnlyNDAMode ? palette.statusSuccess : palette.textTertiary,
                    palette: palette
                )
                .accessibilityIdentifier("macSettingsEnterpriseNDABadge")
            }

            SettingsRowDivider(palette: palette)

            SettingsRow(
                title: "Enforce Local-Only Media (Enterprise NDA)",
                subtitle: "Forces offline on-device speech recognition and blocks cloud thumbnail/media uploads and hosted AI proxy requests.",
                icon: "hand.raised.fill",
                iconColor: settings.enterpriseNDALocalOnly ? palette.statusSuccess : palette.textSecondary,
                palette: palette
            ) {
                Toggle("", isOn: $settings.enterpriseNDALocalOnly)
                    .labelsHidden()
                    .toggleStyle(SettingsSwitchToggleStyle(palette: palette))
                    .accessibilityLabel("Enforce Local-Only Media (Enterprise NDA)")
                    .accessibilityIdentifier("macSettingsEnterpriseNDAToggle")
            }
        }
    }

    // MARK: - Helpers & Device Auth Lifecycle

    private var signedOutSubtitle: String {
        if isRequestingCode {
            return "Requesting a 6-character device code from creators.usedante.app…"
        }
        if isPollingApproval {
            return "Approve the code in your browser to link this Mac. Token is stored only in device-only Apple Keychain."
        }
        return "Link this Mac without embedding a web login view. Session tokens stay in device-only Apple Keychain."
    }

    private func signedInSubtitle(for session: DanteCloudAuthSession) -> String {
        var parts: [String] = []
        if let orgID = session.orgID, !orgID.isEmpty {
            parts.append("Org: \(orgID)")
        }
        if session.isExpired() && !session.canRefresh() {
            parts.append("Session expired — sign in again to refresh")
        } else {
            parts.append("Stored in device-only Apple Keychain")
        }
        parts.append("Local Scripts stored on this Mac are never deleted.")
        return parts.joined(separator: " · ")
    }

    private func refreshStoredSession() {
        storedSession = try? tokenStore.loadSession()
    }

    private func openApprovalPage() {
        if let url = activeApprovalURL ?? URL(string: Self.fallbackApprovalURLString) {
            NSWorkspace.shared.open(url)
        }
    }

    private static func resolvedApprovalURL(from response: DeviceAuthCodeResponse) -> URL? {
        if let verified = BetterAuthDeviceAuthEndpointValidator.validatedVerificationURI(response.verificationURI),
           var components = URLComponents(url: verified, resolvingAgainstBaseURL: false) {
            if components.path == "/app/security" {
                components.fragment = "device-auth"
            }
            if let urlWithFragment = components.url {
                return urlWithFragment
            }
            return verified
        }
        return URL(string: fallbackApprovalURLString)
    }

    private func beginDeviceCodeSignIn() {
        let attemptID = UUID()
        activeAttemptID = attemptID
        resetTask?.cancel()
        resetTask = nil
        authTask?.cancel()
        authTask = nil

        errorMessage = nil
        statusMessage = nil
        activeUserCode = nil
        activeApprovalURL = nil
        isPollingApproval = false
        isRequestingCode = true

        let client = deviceClient
        let store = tokenStore

        authTask = Task { @MainActor in
            do {
                await client.reset()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }

                let codeResponse = try await client.requestDeviceCode()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }

                let approvalURL = Self.resolvedApprovalURL(from: codeResponse)
                let displayCode = codeResponse.normalizedUserCode

                isRequestingCode = false
                isPollingApproval = true
                activeUserCode = displayCode
                activeApprovalURL = approvalURL
                statusMessage = "Enter \(displayCode) at creators.usedante.app/app/security#device-auth to approve this Mac."
                if let approvalURL {
                    NSWorkspace.shared.open(approvalURL)
                }

                let envelope = try await client.pollUntilAuthorized()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }

                let session = DanteCloudAuthSession(envelope: envelope)
                try store.saveSession(session)

                storedSession = session
                activeUserCode = nil
                activeApprovalURL = nil
                isPollingApproval = false
                isRequestingCode = false
                authTask = nil
                activeAttemptID = nil
                errorMessage = nil
                statusMessage = "Signed in to Dante Cloud. Session saved securely in device-only Apple Keychain."
            } catch is CancellationError {
                guard activeAttemptID == attemptID else { return }
                await client.reset()
                guard activeAttemptID == attemptID else { return }
                isRequestingCode = false
                isPollingApproval = false
                activeUserCode = nil
                activeApprovalURL = nil
                authTask = nil
                activeAttemptID = nil
            } catch {
                guard activeAttemptID == attemptID else { return }
                if let urlError = error as? URLError, urlError.code == .cancelled {
                    await client.reset()
                    guard activeAttemptID == attemptID else { return }
                    isRequestingCode = false
                    isPollingApproval = false
                    activeUserCode = nil
                    activeApprovalURL = nil
                    authTask = nil
                    activeAttemptID = nil
                    return
                }
                await client.reset()
                guard activeAttemptID == attemptID, !Task.isCancelled else { return }
                isRequestingCode = false
                isPollingApproval = false
                activeUserCode = nil
                activeApprovalURL = nil
                authTask = nil
                activeAttemptID = nil
                statusMessage = nil
                errorMessage = Self.userFacingAuthError(error)
            }
        }
    }

    private func cancelDeviceAuthorization() {
        let wasActive = activeAttemptID != nil || authTask != nil || isRequestingCode || isPollingApproval
        activeAttemptID = nil
        authTask?.cancel()
        authTask = nil
        resetTask?.cancel()
        resetTask = nil
        isRequestingCode = false
        isPollingApproval = false
        activeUserCode = nil
        activeApprovalURL = nil
        guard wasActive else { return }
        let client = deviceClient
        resetTask = Task { @MainActor in
            guard !Task.isCancelled, activeAttemptID == nil else { return }
            await client.reset()
            guard !Task.isCancelled, activeAttemptID == nil else { return }
            resetTask = nil
        }
    }

    private func signOut() {
        cancelDeviceAuthorization()
        errorMessage = nil
        let loadedSession = try? tokenStore.loadSession()
        let existingToken = loadedSession?.refreshToken
            ?? loadedSession?.accessToken
            ?? storedSession?.refreshToken
            ?? storedSession?.accessToken
        do {
            try tokenStore.clearSession()
            storedSession = nil
            settings.cloudSyncEnabled = false
            statusMessage = "Signed out of Dante Cloud. Local Scripts stored on this Mac are never deleted."
            if let token = existingToken, !token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                let client = deviceClient
                Task {
                    await client.signOut(accessToken: token)
                }
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private static func userFacingAuthError(_ error: Error) -> String {
        if let authError = error as? BetterAuthDeviceAuthError {
            switch authError {
            case .accessDenied:
                return "Device sign-in request was denied."
            case .expiredToken:
                return "Device code expired before approval. Request a new code to try again."
            case .httpStatusError(let code):
                return "Dante Cloud returned HTTP \(code). Please try again."
            case .maxPollAttemptsExceeded:
                return "Timed out waiting for device approval. Request a new code to try again."
            case .invalidEndpoint, .invalidVerificationURI:
                return "Blocked an untrusted Dante Cloud endpoint or verification URL."
            case .invalidClientID, .invalidDeviceCodeResponse, .invalidResponsePayload, .staleSessionResponse:
                return "Unexpected response from Dante Cloud device authorization."
            case .authorizationFailed(let detail):
                return "Device sign-in failed (\(detail))."
            }
        }
        if let keychainError = error as? DanteCloudKeychainError {
            return keychainError.localizedDescription
        }
        return "Could not complete Dante Cloud sign-in. Check your network connection and try again."
    }
}

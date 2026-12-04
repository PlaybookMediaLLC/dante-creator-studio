//
//  SpeechSynthesisSettingsView.swift
//  Dante for Creators
//
//  Settings -> Speech Synthesis panel (`#94`, `#95`, `#101a`).
//  Manages on-device FluidAudio Kokoro v3 packs, curated English stock voices,
//  Apple System Speech fallback status, isolated secondary headphone cue routing,
//  and separate offline-safe cache vs. model pack deletion controls.
//

import DanteSynthesisKit
import Foundation
import SwiftUI

struct SpeechSynthesisSettingsView: View {
    @Bindable var settings: NotchSettings
    let palette: DantePalette

    @State private var modelManager = SynthesisModelManager.shared
    @State private var routingCoordinator = AudioRoutingCoordinator.shared
    @State private var availableOutputDevices: [OutputRouteDescriptor] = []
    @State private var capabilityDecision: SpeechSynthesisCapabilityDecision = SpeechSynthesisCapabilityRegistry.evaluate(
        hardware: HardwareCapabilitySnapshot.current(),
        isKokoroPackInstalled: false
    )
    @State private var statusBanner: String?
    @State private var showDeleteModelsConfirm = false
    @State private var showDeleteAllConfirm = false

    private var kokoroVoices: [SpeechVoiceDescriptor] {
        SpeechVoiceCatalog.kokoroEnglishVoices(from: modelManager.catalog)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 24) {
            SettingsPageHeader(
                title: "Speech Synthesis",
                subtitle: "100% on-device Kokoro neural voices for table-read playback, rehearsal coaching, and voiceover export — with explicit Apple System Speech fallback.",
                palette: palette
            )

            // 1. Hardware & Provider Status
            SettingsSection(
                title: "On-device engine & compatibility",
                subtitle: "Core ML Kokoro runs locally on Apple Silicon without cloud audio uploads.",
                palette: palette
            ) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack(alignment: .center, spacing: 10) {
                        Image(systemName: capabilityDecision.kokoroEligible ? "cpu.fill" : "speaker.wave.2.fill")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(capabilityDecision.kokoroEligible ? Color.accentColor : palette.textSecondary)

                        VStack(alignment: .leading, spacing: 2) {
                            Text(capabilityDecision.preferredProvider.displayName)
                                .font(.system(size: 13.5, weight: .semibold))
                                .foregroundStyle(palette.textPrimary)
                            if let route = capabilityDecision.routeProfile {
                                Text("Route Profile: \(route.rawValue) · Stock Synthetic Voices Only")
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.textSecondary)
                            }
                        }

                        Spacer()

                        Text(capabilityDecision.kokoroEligible ? "Apple Silicon Ready" : "Fallback Mode")
                            .font(.system(size: 11, weight: .medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                (capabilityDecision.kokoroEligible ? Color.accentColor : Color.secondary).opacity(0.14),
                                in: Capsule()
                            )
                            .foregroundStyle(capabilityDecision.kokoroEligible ? Color.accentColor : palette.textSecondary)
                    }

                    if let reason = capabilityDecision.fallbackReason {
                        Text(reason)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let advisory = capabilityDecision.advisoryMessage {
                        Text(advisory)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(14)
            }

            // 2. Voice & Playback Defaults
            SettingsSection(
                title: "Default voice & pacing",
                subtitle: "Applies to Table Read and Rehearsal Studio. Table Read automatically uses each script's Target WPM.",
                palette: palette
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Table Read Voice (100% Offline)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("Automatically picks your highest-quality installed offline Apple Neural voice (Premium/Enhanced) or downloaded Kokoro voice.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        SynthesisVoicePickerMenu(
                            localeIdentifier: settings.speechLocale,
                            preferredProvider: $settings.preferredSynthesisProvider,
                            selectedKokoroVoiceID: $settings.synthesisVoiceID,
                            selectedAppleVoiceID: $settings.appleSynthesisVoiceID,
                            compact: false
                        )
                    }
                    .padding(14)

                    SettingsRowDivider(palette: palette)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Kokoro Stock Voice (Optional Pack)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("Curated Apache-2.0 Kokoro English stock voices used on Apple Silicon when the local pack is installed.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Picker("Kokoro Stock Voice", selection: $settings.synthesisVoiceID) {
                            if !kokoroVoices.contains(where: { $0.id == SpeechVoiceCatalog.defaultKokoroEnglishVoiceID }) {
                                Text("Heart · American English").tag(SpeechVoiceCatalog.defaultKokoroEnglishVoiceID)
                            }
                            ForEach(kokoroVoices) { voice in
                                Text("\(voice.displayName) · \(voice.accentLabel)").tag(voice.id)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    .padding(14)

                    SettingsRowDivider(palette: palette)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Reference Speaking Rate (Rehearsal & Voiceover)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("Fallback speed multiplier (0.75× – 1.50×). Table Read calibrates directly to each script's Target WPM (90 – 240 WPM).")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Slider(value: $settings.synthesisSpeakingRate, in: 0.75...1.50, step: 0.05)
                            .frame(width: 140)
                        Text(String(format: "%.2f×", settings.synthesisSpeakingRate))
                            .font(.system(size: 12, weight: .medium).monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                            .frame(width: 44, alignment: .trailing)
                    }
                    .padding(14)
                }
            }

            // 3. Verified Model Packs & Storage Controls
            SettingsSection(
                title: "Verified offline packs & storage",
                subtitle: "Stored inside Application Support/Dante for Creators/SynthesisModels (excluded from iCloud Backup).",
                palette: palette
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(modelManager.catalog.packs.enumerated()), id: \.element.id) { idx, pack in
                        if idx > 0 {
                            SettingsRowDivider(palette: palette)
                        }
                        HStack(alignment: .center, spacing: 12) {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(pack.displayName)
                                    .font(.system(size: 13, weight: .medium))
                                    .foregroundStyle(palette.textPrimary)
                                Text(pack.summary)
                                    .font(.system(size: 11.5))
                                    .foregroundStyle(palette.textSecondary)
                                Text("Est. \(ByteCountFormatter.string(fromByteCount: pack.estimatedDownloadBytes, countStyle: .file)) · Pin \(String(pack.revision.prefix(8)))")
                                    .font(.system(size: 11).monospacedDigit())
                                    .foregroundStyle(palette.textTertiary)
                            }

                            Spacer()

                            packStatusBadge(for: modelManager.state(for: pack.id))
                        }
                        .padding(14)
                    }

                    SettingsRowDivider(palette: palette)

                    HStack(spacing: 12) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Models: \(ByteCountFormatter.string(fromByteCount: modelManager.modelDiskUsageBytes, countStyle: .file)) · Audio Cache: \(ByteCountFormatter.string(fromByteCount: modelManager.audioCacheDiskUsageBytes, countStyle: .file))")
                                .font(.system(size: 12, weight: .medium).monospacedDigit())
                                .foregroundStyle(palette.textPrimary)
                            Text("Available disk space: \(ByteCountFormatter.string(fromByteCount: modelManager.availableDiskSpaceBytes, countStyle: .file))")
                                .font(.system(size: 11).monospacedDigit())
                                .foregroundStyle(palette.textSecondary)
                        }

                        Spacer()

                        Button("Clear Audio Cache") {
                            do {
                                try modelManager.clearGeneratedAudioCache()
                                refreshHardwareAndRouteState()
                                statusBanner = "Cleared generated audio cache. Installed model packs remain offline-ready."
                            } catch {
                                statusBanner = error.localizedDescription
                            }
                        }
                        .buttonStyle(.bordered)

                        Button("Delete Model Packs", role: .destructive) {
                            showDeleteModelsConfirm = true
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                }
            }

            // 4. Private Live Recording Cues (#101a Fail-Closed)
            SettingsSection(
                title: "Live recording audio isolation",
                subtitle: "Fail-closed by default so synthetic cues never leak into Smart Follow, microphones, or OBS recordings.",
                palette: palette
            ) {
                VStack(alignment: .leading, spacing: 0) {
                    Toggle(isOn: $settings.allowDirectorSpokenCues) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Allow PIN-Authenticated Director Spoken Cues")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("Default OFF. Requires Director pairing PIN and an isolated secondary wired headphone output.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(14)

                    SettingsRowDivider(palette: palette)

                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Dedicated Cue Output Device (Non-Default)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("Select a secondary physical headphone device separate from macOS's default system output.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                        Spacer()
                        Picker("Dedicated Cue Output", selection: $settings.selectedSecondaryCueDeviceUID) {
                            Text("None (Blocked Fail-Closed)").tag("")
                            ForEach(availableOutputDevices, id: \.identifier) { dev in
                                Text("\(dev.name)\(dev.isDefaultSystemOutput ? " (System Default)" : "")")
                                    .tag(dev.identifier)
                            }
                        }
                        .labelsHidden()
                        .frame(width: 240)
                    }
                    .padding(14)

                    SettingsRowDivider(palette: palette)

                    Toggle(isOn: $settings.screenCaptureCueDisclosureAccepted) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("Confirm Isolated Secondary Output (ScreenCaptureKit Disclosure)")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("I confirm desktop/screen audio capture is not recording my dedicated cue headphone output.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(14)

                    SettingsRowDivider(palette: palette)

                    Toggle(isOn: $settings.usbLoopbackVerified) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text("USB Audio Interface Loopback Disabled & Self-Tested")
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                            Text("Required only when routing private cues to a secondary USB audio interface.")
                                .font(.system(size: 11.5))
                                .foregroundStyle(palette.textSecondary)
                        }
                    }
                    .toggleStyle(.switch)
                    .padding(14)

                    SettingsRowDivider(palette: palette)

                    HStack {
                        Image(systemName: routingCoordinator.lastPrivateCueDecision.isAllowed ? "checkmark.shield.fill" : "shield.lefthalf.filled")
                            .foregroundStyle(routingCoordinator.lastPrivateCueDecision.isAllowed ? .green : palette.textSecondary)
                        Text(routingCoordinator.lastPrivateCueDecision.reason)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textSecondary)
                        Spacer()
                        Button("Refresh Route") {
                            refreshHardwareAndRouteState()
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(14)
                }
            }

            // 5. Privacy Purge Control
            HStack {
                if let statusBanner {
                    Text(statusBanner)
                        .font(.system(size: 12))
                        .foregroundStyle(palette.textSecondary)
                }
                Spacer()
                Button("Delete All Speech Synthesis & Rehearsal Data", role: .destructive) {
                    showDeleteAllConfirm = true
                }
                .buttonStyle(.bordered)
            }
        }
        .onAppear {
            refreshHardwareAndRouteState()
        }
        .confirmationDialog("Delete Installed Synthesis Model Packs?", isPresented: $showDeleteModelsConfirm) {
            Button("Delete Model Packs", role: .destructive) {
                Task {
                    do {
                        try await modelManager.deleteInstalledModelPacks()
                        refreshHardwareAndRouteState()
                        statusBanner = "Deleted installed speech synthesis model packs."
                    } catch {
                        statusBanner = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("You can re-download verified Kokoro packs later. Apple System Speech remains available offline.")
        }
        .confirmationDialog("Delete All Speech Synthesis & Rehearsal Data?", isPresented: $showDeleteAllConfirm) {
            Button("Delete All Data", role: .destructive) {
                Task {
                    do {
                        try await modelManager.deleteAllSynthesisAndRehearsalData()
                        refreshHardwareAndRouteState()
                        statusBanner = "Deleted all synthesis models, audio caches, voiceover assets, and rehearsal sessions."
                    } catch {
                        statusBanner = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes all downloaded synthesis packs, generated audio caches, and local rehearsal history.")
        }
    }

    private func refreshHardwareAndRouteState() {
        modelManager.refreshStateFromDisk()
        let hw = HardwareCapabilitySnapshot.current()
        let baseline = SpeechSynthesisCapabilityRegistry.evaluate(hardware: hw, isKokoroPackInstalled: true)
        let installed: Bool
        if let route = baseline.routeProfile {
            installed = modelManager.isCorePackInstalled(for: route)
        } else {
            installed = false
        }
        capabilityDecision = SpeechSynthesisCapabilityRegistry.evaluate(hardware: hw, isKokoroPackInstalled: installed)

        availableOutputDevices = AudioRoutePolicy.macOSOutputDevices()
        routingCoordinator.livePrivateCuesOptIn = settings.allowDirectorSpokenCues
        routingCoordinator.screenCaptureDisclosureAccepted = settings.screenCaptureCueDisclosureAccepted
        routingCoordinator.usbLoopbackVerified = settings.usbLoopbackVerified
        routingCoordinator.selectedSecondaryCueDeviceUID = settings.selectedSecondaryCueDeviceUID.isEmpty
            ? nil
            : settings.selectedSecondaryCueDeviceUID
        _ = routingCoordinator.evaluatePrivateCueEligibility()
    }

    @ViewBuilder
    private func packStatusBadge(for state: SynthesisPackInstallState) -> some View {
        switch state {
        case .notInstalled:
            Text("Not Installed")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.textSecondary)
        case .downloading(let progress, _, _):
            HStack(spacing: 6) {
                ProgressView(value: progress)
                    .frame(width: 64)
                Text("\(Int(progress * 100))%")
                    .font(.system(size: 11).monospacedDigit())
            }
        case .verifying:
            Text("Verifying SHA-256…")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
        case .compiling:
            Text("Compiling Core ML…")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(Color.accentColor)
        case .installed(_, let bytes):
            Label(
                "Installed (\(ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)))",
                systemImage: "checkmark.circle.fill"
            )
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.green)
        case .failed(let msg):
            Text("Failed: \(msg)")
                .font(.system(size: 11))
                .foregroundStyle(.red)
                .lineLimit(2)
        }
    }
}

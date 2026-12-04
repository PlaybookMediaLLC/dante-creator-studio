//
//  SpeechSynthesisSettingsView.swift
//  Dante for Creators (iOS / iPadOS)
//
//  iOS Settings -> Speech Synthesis detail view (`#94`, `#95`, `#101a`).
//

import DanteSynthesisKit
import Foundation
import SwiftUI

struct SpeechSynthesisSettingsView: View {
    @State private var modelManager = SynthesisModelManager.shared
    @State private var routingCoordinator = AudioRoutingCoordinator.shared
    @AppStorage("ios.speechLocale") private var speechLocaleIdentifier = Locale.current.identifier
    @AppStorage("dante.ios.synthesisVoiceID") private var selectedVoiceID = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID
    @AppStorage("dante.ios.appleSynthesisVoiceID") private var appleSynthesisVoiceID = ""
    @AppStorage("dante.ios.preferredSynthesisProvider") private var preferredSynthesisProvider = "automatic"
    @AppStorage("dante.ios.synthesisSpeakingRate") private var speakingRate = 1.0
    @AppStorage("dante.ios.livePrivateCuesOptIn") private var livePrivateCuesOptIn = false
    @AppStorage("dante.ios.usbLoopbackVerified") private var usbLoopbackVerified = false
    @State private var statusMessage: String?
    @State private var showDeleteAllAlert = false

    private var capabilityDecision: SpeechSynthesisCapabilityDecision {
        let hw = HardwareCapabilitySnapshot.current()
        let installed = modelManager.isCorePackInstalled(for: .enV3CPUBase)
        return SpeechSynthesisCapabilityRegistry.evaluate(hardware: hw, isKokoroPackInstalled: installed)
    }

    var body: some View {
        Form {
            Section {
                HStack {
                    Label(
                        capabilityDecision.preferredProvider.displayName,
                        systemImage: capabilityDecision.kokoroEligible ? "cpu.fill" : "speaker.wave.2.fill"
                    )
                    .font(.subheadline.weight(.semibold))
                    Spacer()
                    Text(capabilityDecision.kokoroEligible ? "On-Device" : "Offline Apple")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }

                if let reason = capabilityDecision.fallbackReason {
                    Text(reason)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Engine & Device Compatibility")
            } footer: {
                Text("All speech synthesis runs 100% on-device. Stock synthetic voices only — zero voice cloning or cloud uploads.")
            }

            Section {
                LabeledContent("Table Read Voice") {
                    SynthesisVoicePickerMenu(
                        localeIdentifier: speechLocaleIdentifier,
                        preferredProvider: $preferredSynthesisProvider,
                        selectedKokoroVoiceID: $selectedVoiceID,
                        selectedAppleVoiceID: $appleSynthesisVoiceID,
                        compact: true
                    )
                }

                HStack {
                    Text("Reference Rate")
                    Slider(value: $speakingRate, in: 0.75...1.50, step: 0.05)
                    Text(String(format: "%.2f×", speakingRate))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 44, alignment: .trailing)
                }
            } header: {
                Text("Voice & Reference Pace")
            } footer: {
                Text("Table Read calibrates automatically to each script's Target WPM (90–240 WPM) and uses your best installed offline Apple Neural voice.")
            }

            Section {
                ForEach(modelManager.catalog.packs) { pack in
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Text(pack.displayName)
                                .font(.subheadline.weight(.medium))
                            Spacer()
                            Text(packStateLabel(modelManager.state(for: pack.id)))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Text(pack.summary)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 2)
                }

                LabeledContent("Model Storage") {
                    Text(ByteCountFormatter.string(fromByteCount: modelManager.modelDiskUsageBytes, countStyle: .file))
                        .monospacedDigit()
                }
                LabeledContent("Audio Cache") {
                    Text(ByteCountFormatter.string(fromByteCount: modelManager.audioCacheDiskUsageBytes, countStyle: .file))
                        .monospacedDigit()
                }

                Button("Clear Generated Audio Cache") {
                    do {
                        try modelManager.clearGeneratedAudioCache()
                        statusMessage = "Cleared generated audio cache."
                    } catch {
                        statusMessage = error.localizedDescription
                    }
                }

                Button("Delete All Speech Synthesis & Rehearsal Data", role: .destructive) {
                    showDeleteAllAlert = true
                }
            } header: {
                Text("Offline Packs & Storage")
            } footer: {
                Text("Synthesis packs are excluded from iCloud Backup and protected with complete-until-first-user-authentication file protection.")
            }

            Section {
                Toggle("Private Live Recording Cues", isOn: $livePrivateCuesOptIn)
                    .onChange(of: livePrivateCuesOptIn) { _, newValue in
                        routingCoordinator.livePrivateCuesOptIn = newValue
                    }

                Toggle("USB Interface Loopback Verified", isOn: $usbLoopbackVerified)
                    .onChange(of: usbLoopbackVerified) { _, newValue in
                        routingCoordinator.usbLoopbackVerified = newValue
                    }

                Text(routingCoordinator.lastPrivateCueDecision.reason)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } header: {
                Text("Live Audio Isolation")
            } footer: {
                Text("Disabled by default. Wired headphones are required so cues never leak into camera recordings. Bluetooth and speaker routes are blocked.")
            }

            if let statusMessage {
                Section {
                    Text(statusMessage)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .navigationTitle("Speech Synthesis")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            modelManager.refreshStateFromDisk()
            routingCoordinator.livePrivateCuesOptIn = livePrivateCuesOptIn
            routingCoordinator.usbLoopbackVerified = usbLoopbackVerified
            _ = routingCoordinator.evaluatePrivateCueEligibility()
        }
        .alert("Delete All Speech Synthesis & Rehearsal Data?", isPresented: $showDeleteAllAlert) {
            Button("Delete All", role: .destructive) {
                Task {
                    do {
                        try await modelManager.deleteAllSynthesisAndRehearsalData()
                        statusMessage = "Deleted all synthesis models, audio caches, and rehearsal history."
                    } catch {
                        statusMessage = error.localizedDescription
                    }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Removes downloaded packs, generated audio caches, and rehearsal history from this device.")
        }
    }

    private func packStateLabel(_ state: SynthesisPackInstallState) -> String {
        switch state {
        case .notInstalled: return "Not Installed"
        case .downloading(let p, _, _): return "\(Int(p * 100))%"
        case .verifying: return "Verifying"
        case .compiling: return "Compiling"
        case .installed: return "Installed"
        case .failed: return "Failed"
        }
    }
}

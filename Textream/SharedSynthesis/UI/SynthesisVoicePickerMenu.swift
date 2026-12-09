//
//  SynthesisVoicePickerMenu.swift
//  Dante for Creators
//
//  Shared macOS + iOS offline voice picker consuming `AppleVoiceCatalogStore` off `@MainActor`
//  plus optional downloaded Kokoro neural voices on Apple Silicon macOS (`#45`, `D7`, `MNT-3`).
//

import DanteSynthesisKit
import SwiftUI

struct SynthesisVoicePickerMenu: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let localeIdentifier: String
    @Binding var preferredProvider: String
    @Binding var selectedKokoroVoiceID: String
    @Binding var selectedAppleVoiceID: String
    var compact: Bool = false
    var onSelectionChanged: (() -> Void)? = nil

    @State private var appleVoices: [SpeechVoiceDescriptor] = []
    @State private var installedKokoroVoices: [SpeechVoiceDescriptor] = []
    @State private var isLoadingVoices: Bool = false

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    private var premiumAppleVoices: [SpeechVoiceDescriptor] {
        appleVoices.filter { $0.qualityTier == .premium }
    }

    private var enhancedAppleVoices: [SpeechVoiceDescriptor] {
        appleVoices.filter { $0.qualityTier == .enhanced }
    }

    private var standardAppleVoices: [SpeechVoiceDescriptor] {
        appleVoices.filter { $0.qualityTier == .standard }
    }

    private var hasEnhancedOrPremiumAppleVoice: Bool {
        !premiumAppleVoices.isEmpty || !enhancedAppleVoices.isEmpty
    }

    private var currentDisplayLabel: String {
        if preferredProvider == "kokoro",
           let match = installedKokoroVoices.first(where: { $0.id == selectedKokoroVoiceID })
        {
            return compact ? match.displayName : "\(match.displayName) · Kokoro"
        }
        if !selectedAppleVoiceID.isEmpty,
           let match = appleVoices.first(where: { $0.id == selectedAppleVoiceID })
        {
            let suffix = match.qualityTier == .standard ? "" : " (\(match.qualityTier.displayBadge))"
            return compact ? match.displayName : "\(match.displayName)\(suffix)"
        }
        if preferredProvider == "automatic",
           let kokoro = installedKokoroVoices.first(where: { $0.id == selectedKokoroVoiceID })
        {
            return compact ? kokoro.displayName : "Auto · \(kokoro.displayName)"
        }
        if let best = appleVoices.first {
            return compact ? best.displayName : "Auto · \(best.displayName)"
        }
        return "Auto (Offline)"
    }

    var body: some View {
        Menu {
            Button {
                preferredProvider = "automatic"
                selectedAppleVoiceID = ""
                onSelectionChanged?()
            } label: {
                if preferredProvider == "automatic" && selectedAppleVoiceID.isEmpty {
                    Label("Automatic (Best Installed)", systemImage: "checkmark")
                } else {
                    Text("Automatic (Best Installed)")
                }
            }

            if !installedKokoroVoices.isEmpty {
                Section("Local Neural Voices (Kokoro)") {
                    ForEach(installedKokoroVoices) { voice in
                        Button {
                            preferredProvider = "kokoro"
                            selectedKokoroVoiceID = voice.id
                            onSelectionChanged?()
                        } label: {
                            let isSelected = preferredProvider == "kokoro" && selectedKokoroVoiceID == voice.id
                            let title = "\(voice.displayName) · \(voice.accentLabel)"
                            if isSelected {
                                Label(title, systemImage: "checkmark")
                            } else {
                                Text(title)
                            }
                        }
                    }
                }
            }

            if !premiumAppleVoices.isEmpty {
                Section("Apple Neural · Premium (Offline)") {
                    ForEach(premiumAppleVoices) { voice in
                        appleVoiceRow(voice)
                    }
                }
            }

            if !enhancedAppleVoices.isEmpty {
                Section("Apple Neural · Enhanced (Offline)") {
                    ForEach(enhancedAppleVoices) { voice in
                        appleVoiceRow(voice)
                    }
                }
            }

            if !standardAppleVoices.isEmpty {
                Section("Apple Built-In (Offline)") {
                    ForEach(standardAppleVoices.prefix(16)) { voice in
                        appleVoiceRow(voice)
                    }
                }
            }

            if !hasEnhancedOrPremiumAppleVoice && !isLoadingVoices {
                Divider()
                #if os(macOS)
                Text("Tip: Download Enhanced or Premium voices in System Settings → Accessibility → Spoken Content.")
                #else
                Text("Tip: Download Enhanced or Premium voices in Settings → Accessibility → Spoken Content → Voices.")
                #endif
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "waveform")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                Text(currentDisplayLabel)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.horizontal, compact ? 8 : 10)
            #if os(iOS)
            .frame(minWidth: 44, minHeight: 44)
            #else
            .padding(.vertical, 5)
            #endif
            .contentShape(Rectangle())
        }
        #if os(macOS)
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        #endif
        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .accessibilityLabel("Table Read Voice")
        .accessibilityValue(currentDisplayLabel)
        .accessibilityIdentifier("tableReadVoicePicker")
        .task(id: localeIdentifier) {
            isLoadingVoices = true
            let targetLocale = localeIdentifier
            let preferredKokoro = selectedKokoroVoiceID
            async let loadedApple = AppleVoiceCatalogStore.shared.voices(localePrefix: targetLocale)
            async let loadedKokoro: [SpeechVoiceDescriptor] = Task.detached(priority: .utility) {
                let policy = LocalizedNarrationCoordinator.evaluatePolicy(
                    localeIdentifier: targetLocale,
                    voiceID: preferredKokoro
                )
                guard policy.rolloutStatus.isKokoroEnabled else { return [] }
                let capability = SpeechSynthesisCapabilityRegistry.evaluate(
                    hardware: .current(),
                    isKokoroPackInstalled: true
                )
                guard capability.kokoroEligible, let routeProfile = capability.routeProfile else { return [] }
                return SpeechVoiceCatalog.kokoroEnglishVoices().filter { voice in
                    SynthesisStorageController.shared.isOfflineClosureComplete(
                        routeProfile: routeProfile,
                        voiceID: voice.id,
                        catalog: .bundled
                    )
                }
            }.value

            appleVoices = await loadedApple
            installedKokoroVoices = await loadedKokoro
            isLoadingVoices = false
        }
    }

    @ViewBuilder
    private func appleVoiceRow(_ voice: SpeechVoiceDescriptor) -> some View {
        Button {
            preferredProvider = "apple"
            selectedAppleVoiceID = voice.id
            onSelectionChanged?()
        } label: {
            let isSelected = preferredProvider == "apple" && selectedAppleVoiceID == voice.id
            let label = "\(voice.displayName) · \(voice.localeIdentifier)"
            if isSelected {
                Label(label, systemImage: "checkmark")
            } else {
                Text(label)
            }
        }
    }
}

//
//  TableReadEngineResolver.swift
//  Dante for Creators
//
//  Provider & offline neural voice routing for `TableReadController` (`#45`, `D7`, `SEC-1`, `FAIL-5`, `FAIL-7`).
//

import DanteSynthesisKit
import Foundation

@MainActor
enum TableReadEngineResolver {
    struct ResolvedSelection {
        let engine: any SpeechSynthesisEngine
        let routeProfileTag: String
        let modelRevision: String
        let cacheVoiceKey: String
        let requestVoiceID: String
        let voiceDisplayLabel: String
    }

    static func resolve(
        localeIdentifier: String,
        preferredProvider: String,
        selectedKokoroVoiceID: String,
        selectedAppleVoiceID: String,
        injectedEngine: (any SpeechSynthesisEngine)?,
        existingActiveEngine: (any SpeechSynthesisEngine)?
    ) -> ResolvedSelection {
        if let injectedEngine {
            let rev = injectedEngine.providerID == .fluidAudioKokoroV3 ? "kokoro-v3-pinned" : "apple-system-v2"
            return ResolvedSelection(
                engine: injectedEngine,
                routeProfileTag: injectedEngine.providerID.rawValue,
                modelRevision: rev,
                cacheVoiceKey: selectedKokoroVoiceID,
                requestVoiceID: selectedKokoroVoiceID,
                voiceDisplayLabel: selectedKokoroVoiceID
            )
        }

        let policy = LocalizedNarrationCoordinator.evaluatePolicy(for: localeIdentifier)
        let capability = SpeechSynthesisCapabilityRegistry.evaluate(
            hardware: .current(),
            isKokoroPackInstalled: true
        )
        let prefersKokoro = preferredProvider == "kokoro"
            || (preferredProvider == "automatic" && selectedAppleVoiceID.isEmpty)

        if prefersKokoro,
           capability.kokoroEligible,
           policy.rolloutStatus.isKokoroEnabled,
           SpeechVoiceCatalog.isValidKokoroEnglishVoiceID(selectedKokoroVoiceID),
           let routeProfile = capability.routeProfile,
           SynthesisStorageController.shared.isOfflineClosureComplete(
               routeProfile: routeProfile,
               voiceID: selectedKokoroVoiceID,
               catalog: .bundled
           )
        {
            let kokoro: FluidAudioSpeechEngine
            if let existing = existingActiveEngine as? FluidAudioSpeechEngine, existing.routeProfile == routeProfile {
                kokoro = existing
            } else {
                kokoro = FluidAudioSpeechEngine(
                    storage: .shared,
                    routeProfile: routeProfile,
                    catalog: .bundled,
                    offlineOnly: true
                )
            }
            let displayName = SpeechVoiceCatalog.kokoroEnglishVoices()
                .first(where: { $0.id == selectedKokoroVoiceID })?.displayName ?? selectedKokoroVoiceID
            return ResolvedSelection(
                engine: kokoro,
                routeProfileTag: routeProfile.rawValue,
                modelRevision: "kokoro-v3-pinned",
                cacheVoiceKey: selectedKokoroVoiceID,
                requestVoiceID: selectedKokoroVoiceID,
                voiceDisplayLabel: "\(displayName) (Kokoro)"
            )
        }

        let apple: AppleSpeechEngine = (existingActiveEngine as? AppleSpeechEngine) ?? AppleSpeechEngine()
        let resolvedVoice = SpeechVoiceCatalog.bestAppleVoice(
            preferredIdentifier: selectedAppleVoiceID.isEmpty ? nil : selectedAppleVoiceID,
            localeIdentifier: localeIdentifier
        )
        let resolvedID = resolvedVoice?.identifier ?? "apple-default-\(localeIdentifier)"
        let tier = resolvedVoice.map(SpeechVoiceCatalog.qualityTier(for:)) ?? .standard
        let label = resolvedVoice.map { voice in
            tier == .standard ? voice.name : "\(voice.name) (\(tier.displayBadge))"
        } ?? "Apple Neural"

        return ResolvedSelection(
            engine: apple,
            routeProfileTag: "apple-system-v2",
            modelRevision: "apple-system-v2",
            cacheVoiceKey: "\(resolvedID)|\(tier.rawValue)",
            requestVoiceID: resolvedVoice?.identifier ?? "",
            voiceDisplayLabel: label
        )
    }
}

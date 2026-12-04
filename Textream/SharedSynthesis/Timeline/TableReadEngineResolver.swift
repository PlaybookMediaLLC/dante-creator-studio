//
//  TableReadEngineResolver.swift
//  Dante for Creators
//
//  Provider & offline neural voice routing for `TableReadController` (`#45`, `D7`, `SEC-1`, `FAIL-5`, `FAIL-7`).
//

import DanteSynthesisKit
import Foundation

nonisolated enum TableReadEngineResolver {
    struct ResolvedSelection: Sendable {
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
    ) async -> ResolvedSelection {
        if let injectedEngine {
            let isKokoro = injectedEngine.providerID == .fluidAudioKokoroV3
            let rev = isKokoro ? "kokoro-v3-pinned" : "apple-system-v2"
            let voiceKey = isKokoro
                ? selectedKokoroVoiceID
                : (selectedAppleVoiceID.isEmpty ? selectedKokoroVoiceID : selectedAppleVoiceID)
            return ResolvedSelection(
                engine: injectedEngine,
                routeProfileTag: injectedEngine.providerID.rawValue,
                modelRevision: rev,
                cacheVoiceKey: voiceKey,
                requestVoiceID: voiceKey,
                voiceDisplayLabel: voiceKey
            )
        }

        let policy = LocalizedNarrationCoordinator.evaluatePolicy(
            localeIdentifier: localeIdentifier,
            voiceID: selectedKokoroVoiceID
        )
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
           let routeProfile = capability.routeProfile
        {
            let closureComplete = await Task.detached(priority: .userInitiated) {
                SynthesisStorageController.shared.isOfflineClosureComplete(
                    routeProfile: routeProfile,
                    voiceID: selectedKokoroVoiceID,
                    catalog: .bundled
                )
            }.value

            if closureComplete {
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
        }

        let apple: AppleSpeechEngine = (existingActiveEngine as? AppleSpeechEngine) ?? AppleSpeechEngine()
        let preferredApple = selectedAppleVoiceID.isEmpty ? nil : selectedAppleVoiceID
        let resolvedDescriptor = await AppleVoiceCatalogStore.shared.bestVoiceDescriptor(
            preferredIdentifier: preferredApple,
            localeIdentifier: localeIdentifier
        )
        let resolvedID = resolvedDescriptor?.id ?? "apple-default-\(localeIdentifier)"
        let tier = resolvedDescriptor?.qualityTier ?? .standard
        let label = resolvedDescriptor.map { desc in
            desc.qualityTier == .standard ? desc.displayName : "\(desc.displayName) (\(desc.qualityTier.displayBadge))"
        } ?? "Apple Neural"

        return ResolvedSelection(
            engine: apple,
            routeProfileTag: "apple-system-v2",
            modelRevision: "apple-system-v2",
            cacheVoiceKey: "\(resolvedID)|\(tier.rawValue)",
            requestVoiceID: resolvedDescriptor?.id ?? "",
            voiceDisplayLabel: label
        )
    }
}

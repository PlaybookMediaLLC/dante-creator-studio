//
//  StudioOnboardingProgressEvaluator.swift
//  Dante for Creators
//
//  Pure, unit-testable progress evaluators for `#146` D15–D17 (`COR-7`, `API-4`):
//  - 3-mode `ListeningMode` guidance readiness matching `SpeechRecognizer.shouldBypassPreRoll`
//  - Non-seed playable script detection (`D16`)
//  - Explicit preset selection with upgrade backfill (`D15`)
//  - Meaningful prompter read progress check (`D17`)
//

import Foundation

enum StudioOnboardingProgressEvaluator {
    /// Mirrors `SpeechRecognizer.shouldBypassPreRoll`'s 3-case `ListeningMode` switch (`COR-7`).
    static func hasConfiguredGuidance(
        listeningMode: ListeningMode,
        speechEngine: SpeechEngine,
        localModelFilename: String,
        hasInstalledLocalModel: Bool,
        micAuthorized: Bool,
        speechAuthorized: Bool
    ) -> Bool {
        switch listeningMode {
        case .classic:
            return true
        case .silencePaused:
            return micAuthorized
        case .wordTracking:
            switch speechEngine {
            case .local:
                return micAuthorized && !localModelFilename.isEmpty && hasInstalledLocalModel
            case .apple:
                return micAuthorized && speechAuthorized
            }
        }
    }

    /// Returns `true` only when the creator has authored, edited, or imported a playable script
    /// beyond the untouched first-launch Welcome seed (`#146` D16).
    static func hasNonSeedPlayableScript(
        scripts: [DanteScript],
        externalFileURL: URL?,
        hasPlayableExternalContent: Bool
    ) -> Bool {
        if externalFileURL != nil && hasPlayableExternalContent {
            return true
        }
        return scripts.contains { script in
            let isNonSeedOrEdited = script.id != DanteScript.welcomeScriptID
                || script.updatedAt > DanteScript.welcomeSeedEpoch
            guard isNonSeedOrEdited else { return false }
            return script.pages.contains {
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }
        }
    }

    /// Backfills the explicit-preset flag once on app launch for existing users upgrading from
    /// an earlier release (when the key has never been written yet). Never overwrites an explicit `false`
    /// stored by "Skip Setup".
    static func backfillExplicitPresetSelectionIfNeeded(
        defaults: UserDefaults = .standard,
        hasCompletedOnboarding: Bool,
        hasCompletedFirstSession: Bool
    ) {
        guard defaults.object(forKey: CreatorOnboardingView.explicitPresetChosenDefaultsKey) == nil else {
            return
        }
        if hasCompletedOnboarding || hasCompletedFirstSession {
            defaults.set(true, forKey: CreatorOnboardingView.explicitPresetChosenDefaultsKey)
        }
    }

    /// Pure evaluator returning `true` when the user explicitly chose a creator preset (`#146` D15 / API-4).
    /// Respects an explicit `false` saved by "Skip Setup", and treats legacy upgraded users
    /// (key absent + onboarding/session already completed) as configured without mutating UserDefaults in `body`.
    static func hasExplicitlyChosenPreset(
        defaults: UserDefaults = .standard,
        hasCompletedOnboarding: Bool,
        hasCompletedFirstSession: Bool
    ) -> Bool {
        if defaults.object(forKey: CreatorOnboardingView.explicitPresetChosenDefaultsKey) != nil {
            return defaults.bool(forKey: CreatorOnboardingView.explicitPresetChosenDefaultsKey)
        }
        return hasCompletedOnboarding || hasCompletedFirstSession
    }

    /// Determines whether an active prompter session has made meaningful read progress (`#146` D17)
    /// across Smart Follow, Classic Auto-Scroll, Voice-Activated, and Talking Points modes.
    static func isMeaningfulPrompterProgress(
        characterOffset: Int,
        totalCharacterCount: Int
    ) -> Bool {
        guard totalCharacterCount > 0 else { return false }
        let threshold = min(20, max(1, totalCharacterCount / 2))
        return characterOffset >= threshold
    }
}

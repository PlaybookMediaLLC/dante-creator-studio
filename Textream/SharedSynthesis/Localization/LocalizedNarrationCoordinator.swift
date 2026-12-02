//
//  LocalizedNarrationCoordinator.swift
//  Dante for Creators
//
//  License- and hardware-gated multilingual narration coordinator (`#103`, extends `#43`, `#63`):
//  - Wave 1 (Active): English (`en-US` G2P; British `bf_*`/`bm_*` voices honestly labeled as
//    British timbre + US G2P until a GB lexicon path is wired).
//  - Wave 2 (Legally Gated OFF): Spanish (`es-ES` Castilian; `es-419`/`es-MX` fallback) &
//    French (`fr-FR`) blocked until espeak-ng GPL-3.0 / Wiktionary CC-BY-SA lexicons are replaced/cleared.
//  - Wave 3 (Hardware & Notice Gated OFF): Japanese (`ja-JP` + NINJAL BSD-3 notice) & Mandarin (`zh-CN`).
//  - Per-script locale precedence: `script.localeIdentifier ?? globalSpeechLocale`.
//  - Mixed-locale code-switching guard: splits Hanzi vs Latin runs for Mandarin; NEVER feeds
//    pure-ASCII runs to Japanese `synthesizeDetailed(text:)` (avoiding `looksLikePrecomputedJapaneseIPA`).
//  - Opt-in duration mismatch reconciliation against fixed video (`independentTrack`, bounded
//    `0.85x-1.15x` rate, or `reviseScript`) — zero auto-dubbing, zero silent trimming.
//

import DanteSynthesisKit
import Foundation

nonisolated enum LanguageRolloutStatus: Equatable, Codable, Sendable {
    case activeWave1
    case gatedLegalClearance(reason: String)
    case gatedHardwareSoak(reason: String)
    case fallbackToAppleSpeech(reason: String)

    var isKokoroEnabled: Bool {
        if case .activeWave1 = self { return true }
        return false
    }
}

nonisolated struct LocaleNarrationPolicy: Equatable, Sendable {
    let requestedLocale: String
    let canonicalLocale: String
    let rolloutStatus: LanguageRolloutStatus
    /// Honest UI label (e.g. British timbre + US G2P disclosure or Castilian es-ES warning).
    let disclosureNote: String?
    let recommendedFallbackProvider: SpeechSynthesisProviderID
}

nonisolated enum MixedScriptRunKind: String, Equatable, Sendable {
    case nativeScript
    case latinASCII
}

nonisolated struct MixedLocaleRun: Equatable, Sendable {
    let kind: MixedScriptRunKind
    let text: String
    /// True when this run must be routed through English G2P / katakana alias rather than raw Japanese G2P.
    let requiresAlternatePhonemizer: Bool
}

nonisolated enum DurationReconciliationStrategy: Equatable, Codable, Sendable {
    /// Keep localized audio at natural 1.0x speed as an independent audio track.
    case independentTrack
    /// Apply bounded speaking rate strictly within `0.85x...1.15x` (refuses excessive stretching).
    case boundedRateAdjustment(rate: Double)
    /// Prompt creator to revise/tighten translated script copy rather than distorting speech.
    case reviseScript
}

nonisolated struct DurationReconciliationPlan: Equatable, Sendable {
    let sourceVideoDurationSeconds: Double
    let localizedAudioDurationSeconds: Double
    let deltaSeconds: Double
    let requiredRateMultiplier: Double
    let isWithinSafeRateBounds: Bool
    let recommendedStrategy: DurationReconciliationStrategy
    let userFacingSummary: String
}

nonisolated enum LocalizedNarrationCoordinator {
    static let minSafeRateMultiplier: Double = 0.85
    static let maxSafeRateMultiplier: Double = 1.15

    /// Extracts the normalized lowercase BCP-47 primary language subtag (e.g. `"en"`, `"es"`, `"ja"`),
    /// preventing 3-letter ISO-639-2 codes such as `"est"`, `"fry"`, or `"jav"` from false-matching 2-letter prefixes.
    private static func primaryLanguageSubtag(of localeIdentifier: String) -> String {
        let normalized = localeIdentifier
            .replacingOccurrences(of: "_", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
        return normalized.split(separator: "-").first.map(String.init) ?? ""
    }

    /// Resolves effective script locale using strict `#103` precedence:
    /// `script.localeIdentifier ?? globalSpeechLocale` (never mutating global default).
    static func effectiveLocale(
        scriptLocaleIdentifier: String?,
        globalSpeechLocale: String
    ) -> String {
        if let scriptLocale = ScriptLanguageVariants.normalizeLocaleIdentifier(scriptLocaleIdentifier) {
            return scriptLocale
        }
        if let global = ScriptLanguageVariants.normalizeLocaleIdentifier(globalSpeechLocale) {
            return global
        }
        let fallback = globalSpeechLocale.trimmingCharacters(in: .whitespacesAndNewlines)
        return fallback.isEmpty ? "en-US" : fallback
    }

    /// Evaluates license & hardware rollout policy for `localeIdentifier` and `voiceID`.
    static func evaluatePolicy(
        localeIdentifier: String,
        voiceID: String = SpeechVoiceCatalog.defaultKokoroEnglishVoiceID
    ) -> LocaleNarrationPolicy {
        let normalized = localeIdentifier
            .replacingOccurrences(of: "_", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = normalized.lowercased()
        let primary = primaryLanguageSubtag(of: normalized)

        // Wave 1: English (`en` / `en-*`)
        if primary == "en" {
            let isBritishVoice = voiceID.hasPrefix("bf_") || voiceID.hasPrefix("bm_")
            let disclosure = isBritishVoice
                ? "British voice timbre rendered with US English (en-US) G2P lexicon."
                : nil
            return LocaleNarrationPolicy(
                requestedLocale: localeIdentifier,
                canonicalLocale: "en-US",
                rolloutStatus: .activeWave1,
                disclosureNote: disclosure,
                recommendedFallbackProvider: .appleSystemSpeech
            )
        }

        // Wave 2: Spanish & French — strictly blocked until permissive lexicons replace GPL-3.0 / CC-BY-SA
        if lower == "es-es" {
            return LocaleNarrationPolicy(
                requestedLocale: localeIdentifier,
                canonicalLocale: "es-ES",
                rolloutStatus: .gatedLegalClearance(
                    reason: "Kokoro Spanish (Castilian es-ES) is gated pending permissive lexicon clearance. Use Apple System Speech fallback."
                ),
                disclosureNote: "Castilian Spanish (es-ES) only — Latin American Spanish variants route to Apple Speech.",
                recommendedFallbackProvider: .appleSystemSpeech
            )
        }
        if primary == "es" {
            return LocaleNarrationPolicy(
                requestedLocale: localeIdentifier,
                canonicalLocale: normalized,
                rolloutStatus: .fallbackToAppleSpeech(
                    reason: "Regional Spanish (\(normalized)) uses Apple System Speech so Castilian es-ES pronunciation is never substituted silently."
                ),
                disclosureNote: "Uses Apple System Speech for regional Spanish fidelity.",
                recommendedFallbackProvider: .appleSystemSpeech
            )
        }
        if primary == "fr" {
            return LocaleNarrationPolicy(
                requestedLocale: localeIdentifier,
                canonicalLocale: "fr-FR",
                rolloutStatus: .gatedLegalClearance(
                    reason: "Kokoro French (fr-FR) is gated pending permissive lexicon clearance. Use Apple System Speech fallback."
                ),
                disclosureNote: "Uses Apple System Speech until French Wave 2 lexicon clearance completes.",
                recommendedFallbackProvider: .appleSystemSpeech
            )
        }

        // Wave 3: Japanese & Mandarin — gated pending NINJAL BSD-3 notice & physical device soak
        if primary == "ja" {
            return LocaleNarrationPolicy(
                requestedLocale: localeIdentifier,
                canonicalLocale: "ja-JP",
                rolloutStatus: .gatedHardwareSoak(
                    reason: "Kokoro Japanese (ja-JP) is Wave 3 gated pending unidic-lite NINJAL BSD-3 attribution and device soak."
                ),
                disclosureNote: "Mixed Latin words in Japanese scripts are routed via katakana/English fallback to avoid IPA misparsing.",
                recommendedFallbackProvider: .appleSystemSpeech
            )
        }
        if primary == "zh" {
            return LocaleNarrationPolicy(
                requestedLocale: localeIdentifier,
                canonicalLocale: "zh-CN",
                rolloutStatus: .gatedHardwareSoak(
                    reason: "Kokoro Mandarin (zh-CN) is Wave 3 gated pending physical device soak and native speaker listening audit."
                ),
                disclosureNote: "Mixed Latin runs in Mandarin scripts are split and phonemized separately.",
                recommendedFallbackProvider: .appleSystemSpeech
            )
        }

        return LocaleNarrationPolicy(
            requestedLocale: localeIdentifier,
            canonicalLocale: normalized.isEmpty ? "en-US" : normalized,
            rolloutStatus: .fallbackToAppleSpeech(
                reason: "Kokoro offline pack does not support \(normalized); explicit Apple System Speech fallback is available."
            ),
            disclosureNote: "Unsupported by Kokoro offline packs — uses Apple System Speech.",
            recommendedFallbackProvider: .appleSystemSpeech
        )
    }

    /// Splits mixed-locale CJK + Latin/ASCII text into safe code-switching runs (`#103`):
    /// - For Japanese (`ja-*`), pure-ASCII runs are flagged `requiresAlternatePhonemizer = true`
    ///   so they are NEVER passed to `synthesizeDetailed(text:)` where `looksLikePrecomputedJapaneseIPA`
    ///   would misinterpret ASCII letters as IPA!
    /// - For Mandarin (`zh-*`), Latin runs are separated from Hanzi runs for `englishPhonemes(for:)`.
    static func segmentMixedLocaleRuns(
        text: String,
        localeIdentifier: String
    ) -> [MixedLocaleRun] {
        let primary = primaryLanguageSubtag(of: localeIdentifier)
        let isJapaneseOrChinese = (primary == "ja" || primary == "zh")
        guard isJapaneseOrChinese else {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? [] : [MixedLocaleRun(kind: .nativeScript, text: trimmed, requiresAlternatePhonemizer: false)]
        }

        var runs: [MixedLocaleRun] = []
        var buffer = ""
        var currentKind: MixedScriptRunKind?

        func flush() {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, let kind = currentKind {
                runs.append(MixedLocaleRun(
                    kind: kind,
                    text: trimmed,
                    requiresAlternatePhonemizer: (kind == .latinASCII)
                ))
            }
            buffer = ""
        }

        for scalar in text.unicodeScalars {
            let isASCIIAlpha = (scalar.value >= 0x41 && scalar.value <= 0x5A)
                || (scalar.value >= 0x61 && scalar.value <= 0x7A)
            let isNeutral = CharacterSet.whitespacesAndNewlines.contains(scalar)
                || CharacterSet.decimalDigits.contains(scalar)
                || CharacterSet.punctuationCharacters.contains(scalar)

            let kind: MixedScriptRunKind
            if isASCIIAlpha {
                kind = .latinASCII
            } else if isNeutral, let existing = currentKind {
                kind = existing
            } else {
                kind = .nativeScript
            }

            if currentKind != nil && currentKind != kind {
                flush()
            }
            currentKind = kind
            buffer.unicodeScalars.append(scalar)
        }
        flush()
        return runs
    }

    /// Evaluates duration mismatch between a fixed source video and localized narration audio,
    /// offering strictly opt-in strategies (`independentTrack`, bounded `0.85x-1.15x` rate, or `reviseScript`)
    /// without ever silently trimming or over-stretching audio (`#103`).
    static func evaluateDurationReconciliation(
        sourceVideoDurationSeconds: Double,
        localizedAudioDurationSeconds: Double
    ) -> DurationReconciliationPlan {
        let videoDur = max(0.5, sourceVideoDurationSeconds)
        let audioDur = max(0.5, localizedAudioDurationSeconds)
        let delta = audioDur - videoDur
        let requiredRate = audioDur / videoDur
        let withinBounds = requiredRate >= minSafeRateMultiplier && requiredRate <= maxSafeRateMultiplier

        let recommended: DurationReconciliationStrategy
        let summary: String
        if abs(delta) < 0.25 {
            recommended = .independentTrack
            summary = "Localized narration matches video duration within 0.25s; export at 1.0x natural pace."
        } else if withinBounds {
            let clamped = max(minSafeRateMultiplier, min(maxSafeRateMultiplier, requiredRate))
            recommended = .boundedRateAdjustment(rate: clamped)
            summary = String(
                format: "Localized audio differs by %+.1fs; a bounded %.2fx pace adjustment fits safely without distortion, or keep an independent 1.0x track.",
                delta,
                clamped
            )
        } else {
            recommended = .reviseScript
            summary = String(
                format: "Localized audio differs by %+.1fs (%.2fx exceeds safe 0.85x–1.15x bounds). Revise the translated script or export as an independent track.",
                delta,
                requiredRate
            )
        }

        return DurationReconciliationPlan(
            sourceVideoDurationSeconds: videoDur,
            localizedAudioDurationSeconds: audioDur,
            deltaSeconds: delta,
            requiredRateMultiplier: requiredRate,
            isWithinSafeRateBounds: withinBounds,
            recommendedStrategy: recommended,
            userFacingSummary: summary
        )
    }
}

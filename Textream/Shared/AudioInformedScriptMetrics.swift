//
//  AudioInformedScriptMetrics.swift
//  Dante for Creators
//
//  Layered audio-informed runtime budgeting (`#99`, `#41`, `#67`):
//  keeps baseline WPM estimation instant (`< 5 ms`), surfaces distinct labeled layers
//  (`estimatedWPMSeconds`, `synthesizedAudioSeconds` + `isStale`, `explicitCueSilenceSeconds`
//  excluding `.overlaySpan`, and `personalForecast`), plus revision runtime comparison
//  and non-destructive pacing suggestions.
//

import Foundation

struct AudioInformedScriptMetrics: Equatable, Sendable {
    let spokenWordCount: Int
    let effectiveWordEquivalents: Double
    let targetWPM: Int
    /// Baseline WPM speaking duration (excluding explicit silence cues).
    let estimatedWPMSeconds: Double
    /// Exact rendered sample-clock audio duration (`sampleCount / sampleRateHz`), if available.
    let synthesizedAudioSeconds: Double?
    /// True when the script text changed after `synthesizedAudioSeconds` was rendered.
    let synthesizedIsStale: Bool
    /// Explicit `.insertSilence` cue hold seconds ONLY (never `.overlaySpan`, never double-counted).
    let explicitCueSilenceSeconds: Double
    /// Personal 80% delivery prediction interval (nil if no profile supplied).
    let personalForecast: DeliveryDurationForecast?

    var bestTotalRuntimeSeconds: Double {
        if let synth = synthesizedAudioSeconds, !synthesizedIsStale, synth > 0 {
            return synth + explicitCueSilenceSeconds
        }
        if let forecast = personalForecast, forecast.isReliable {
            return forecast.pointEstimateSeconds
        }
        return estimatedWPMSeconds + explicitCueSilenceSeconds
    }

    var formattedBestDuration: String {
        ScriptMetrics.formattedDuration(seconds: Int(bestTotalRuntimeSeconds.rounded()))
    }

    var activeDurationSourceLabel: String {
        if let synth = synthesizedAudioSeconds, !synthesizedIsStale, synth > 0 {
            return "Synthesized Audio"
        }
        if let forecast = personalForecast, forecast.isReliable {
            return forecast.intervalMethod.displayLabel
        }
        return "\(targetWPM) WPM Estimate"
    }

    /// Computes instant `< 5 ms` layered metrics without running any neural inference.
    static func measure(
        pages: [String],
        wordsPerMinute: Int = ScriptMetrics.defaultWPM,
        presetID: CreatorPresetID? = nil,
        synthesizedAudioSeconds: Double? = nil,
        synthesizedIsStale: Bool = false,
        deliveryProfile: DeliveryProfile? = nil
    ) -> AudioInformedScriptMetrics {
        let joined = pages.joined(separator: "\n\n")
        return measure(
            rawText: joined,
            wordsPerMinute: wordsPerMinute,
            presetID: presetID,
            synthesizedAudioSeconds: synthesizedAudioSeconds,
            synthesizedIsStale: synthesizedIsStale,
            deliveryProfile: deliveryProfile
        )
    }

    static func measure(
        rawText: String,
        wordsPerMinute: Int = ScriptMetrics.defaultWPM,
        presetID: CreatorPresetID? = nil,
        synthesizedAudioSeconds: Double? = nil,
        synthesizedIsStale: Bool = false,
        deliveryProfile: DeliveryProfile? = nil
    ) -> AudioInformedScriptMetrics {
        let safeWPM = ScriptMetrics.clampedWPM(wordsPerMinute)
        let prompt = PromptScript(rawText)
        var spokenCount = 0
        var wordEquiv = 0.0
        for word in prompt.words where !word.isAnnotation {
            spokenCount += 1
            // CJK characters speak at ~300 CPM (~0.5 word-equivalents at 150 WPM) (#99)
            if word.text.count == 1, word.text.unicodeScalars.first?.isPromptCJK == true {
                wordEquiv += 0.5
            } else {
                wordEquiv += 1.0
            }
        }
        let estimatedWPM = wordEquiv > 0 ? (wordEquiv / Double(safeWPM)) * 60.0 : 0
        let explicitSilence = StageCueParser.totalExplicitSilenceSeconds(in: rawText)
        let freshSynth = synthesizedIsStale ? nil : synthesizedAudioSeconds
        let forecast = deliveryProfile?.forecastDuration(
            spokenWordCount: Int(wordEquiv.rounded(.up)),
            presetID: presetID,
            fallbackWPM: safeWPM,
            synthesizedAudioSeconds: freshSynth,
            explicitCueSilenceSeconds: explicitSilence
        )

        return AudioInformedScriptMetrics(
            spokenWordCount: spokenCount,
            effectiveWordEquivalents: wordEquiv,
            targetWPM: safeWPM,
            estimatedWPMSeconds: estimatedWPM,
            synthesizedAudioSeconds: synthesizedAudioSeconds,
            synthesizedIsStale: synthesizedIsStale,
            explicitCueSilenceSeconds: explicitSilence,
            personalForecast: forecast
        )
    }

    /// Non-destructive bounded pace/trim guidance when targeting a fixed runtime budget (e.g. 60 s Short).
    /// Never rewrites script text automatically.
    func budgetGuidance(forTargetSeconds targetSeconds: Double) -> String? {
        guard targetSeconds > 0, bestTotalRuntimeSeconds > 0 else { return nil }
        let delta = bestTotalRuntimeSeconds - targetSeconds
        if abs(delta) <= 2.0 {
            return "On target for \(ScriptMetrics.formattedDuration(seconds: Int(targetSeconds.rounded())))."
        }
        if delta > 0 {
            let speakingBudget = max(1.0, targetSeconds - explicitCueSilenceSeconds)
            let neededWPM = Int(((effectiveWordEquivalents / speakingBudget) * 60.0).rounded())
            let wordsToTrim = max(1, Int((delta * Double(targetWPM) / 60.0).rounded()))
            if neededWPM <= ScriptMetrics.maxWPM && neededWPM <= Int(Double(targetWPM) * 1.15) {
                return "Over by \(Int(delta.rounded()))s — try trimming ~\(wordsToTrim) words or pacing near \(neededWPM) WPM."
            }
            return "Over by \(Int(delta.rounded()))s — consider trimming ~\(wordsToTrim) words rather than rushing delivery."
        } else {
            let under = abs(delta)
            let roomWords = max(1, Int((under * Double(targetWPM) / 60.0).rounded()))
            return "Under by \(Int(under.rounded()))s — room for ~\(roomWords) more words or natural pauses."
        }
    }
}

/// Side-by-side comparison between two script revisions or hook A/B/C variants (`#99`, `#32`).
struct RevisionRuntimeComparison: Equatable, Sendable {
    let baselineLabel: String
    let candidateLabel: String
    let baseline: AudioInformedScriptMetrics
    let candidate: AudioInformedScriptMetrics

    var deltaSeconds: Double {
        candidate.bestTotalRuntimeSeconds - baseline.bestTotalRuntimeSeconds
    }

    var deltaWords: Int {
        candidate.spokenWordCount - baseline.spokenWordCount
    }

    var summaryLabel: String {
        let sign = deltaSeconds >= 0 ? "+" : ""
        let secStr = String(format: "%@%.1fs", sign, deltaSeconds)
        let wSign = deltaWords >= 0 ? "+" : ""
        return "\(candidateLabel) vs \(baselineLabel): \(secStr) (\(wSign)\(deltaWords) words)"
    }
}

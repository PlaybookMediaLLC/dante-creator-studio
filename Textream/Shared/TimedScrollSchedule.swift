//
//  TimedScrollSchedule.swift
//  Dante for Creators
//
//  Shared piecewise-linear timed scroll schedule for macOS (`NotchOverlayController`)
//  and iOS (`PromptSessionController`) (`#99`, `#78`).
//  Enforces strict duration source hierarchy:
//    userExplicitDuration > synthesizedAudio + insertSilence > reliablePersonalForecast > estimatedWPM
//  Holds cursor still during `.insertSilence` cues, excludes `isAnnotation` tokens from rate math,
//  and cleanly exits timed mode on manual scroll-speed drag without mutating global `scrollSpeed`.
//

import Foundation

nonisolated enum TimedScrollDurationSource: String, Equatable, Sendable {
    case userExplicitDuration
    case synthesizedAudioPlusSilence
    case reliablePersonalForecast
    case estimatedWPM

    var displayLabel: String {
        switch self {
        case .userExplicitDuration:        return "Target Duration"
        case .synthesizedAudioPlusSilence: return "Synthesized Timeline"
        case .reliablePersonalForecast:    return "Personal Forecast"
        case .estimatedWPM:                return "WPM Estimate"
        }
    }
}

nonisolated struct TimedScrollKeyframe: Equatable, Sendable {
    let elapsedSeconds: Double
    /// Collapsed `PromptScript.text` character offset.
    let characterOffset: Int
    /// True while holding position inside an explicit `.insertSilence` stage cue.
    let isSilenceHold: Bool
}

struct TimedScrollSchedule: Equatable, Sendable {
    let source: TimedScrollDurationSource
    let totalDurationSeconds: Double
    let keyframes: [TimedScrollKeyframe]
    let totalCharacterCount: Int

    /// Builds a piecewise-linear timed scroll schedule from raw script text and layered duration sources.
    static func build(
        rawText: String,
        targetWPM: Int = ScriptMetrics.defaultWPM,
        userExplicitDurationSeconds: Double? = nil,
        synthesizedAudioSeconds: Double? = nil,
        synthesizedIsStale: Bool = false,
        personalForecast: DeliveryDurationForecast? = nil
    ) -> TimedScrollSchedule {
        let prompt = PromptScript(rawText)
        let spokenWords = prompt.words.filter { !$0.isAnnotation }
        let cues = StageCueParser.parse(rawText)
        let explicitSilenceTotal = cues.reduce(0.0) { $0 + $1.timingSemantics.silenceSeconds }

        let chosenSource: TimedScrollDurationSource
        let chosenTotalSeconds: Double
        if let explicit = userExplicitDurationSeconds, explicit > 0 {
            chosenSource = .userExplicitDuration
            chosenTotalSeconds = explicit
        } else if let synth = synthesizedAudioSeconds, !synthesizedIsStale, synth > 0 {
            chosenSource = .synthesizedAudioPlusSilence
            chosenTotalSeconds = synth + explicitSilenceTotal
        } else if let forecast = personalForecast, forecast.isReliable, forecast.pointEstimateSeconds > 0 {
            chosenSource = .reliablePersonalForecast
            chosenTotalSeconds = forecast.pointEstimateSeconds
        } else {
            chosenSource = .estimatedWPM
            let metrics = AudioInformedScriptMetrics.measure(rawText: rawText, wordsPerMinute: targetWPM)
            chosenTotalSeconds = max(1.0, metrics.estimatedWPMSeconds + explicitSilenceTotal)
        }

        guard !spokenWords.isEmpty else {
            return TimedScrollSchedule(
                source: chosenSource,
                totalDurationSeconds: max(0, chosenTotalSeconds),
                keyframes: [
                    TimedScrollKeyframe(elapsedSeconds: 0, characterOffset: 0, isSilenceHold: explicitSilenceTotal > 0),
                    TimedScrollKeyframe(elapsedSeconds: max(0, chosenTotalSeconds), characterOffset: prompt.characterCount, isSilenceHold: explicitSilenceTotal > 0),
                ],
                totalCharacterCount: prompt.characterCount
            )
        }

        // Partition total duration into speaking budget + explicit `.insertSilence` holds
        let effectiveSilenceScale: Double
        let speakingBudget: Double
        if explicitSilenceTotal > 0 && chosenTotalSeconds > explicitSilenceTotal + 0.5 {
            effectiveSilenceScale = 1.0
            speakingBudget = chosenTotalSeconds - explicitSilenceTotal
        } else if explicitSilenceTotal > 0 {
            // If user explicitly set a target shorter than total silences, scale proportionally
            effectiveSilenceScale = (chosenTotalSeconds * 0.4) / explicitSilenceTotal
            speakingBudget = chosenTotalSeconds * 0.6
        } else {
            effectiveSilenceScale = 1.0
            speakingBudget = chosenTotalSeconds
        }

        // Weight each spoken word by effective length (CJK = 0.5 word-equiv; Latin >= 1.0)
        let wordWeights: [Double] = spokenWords.map { word in
            if word.text.count == 1, word.text.unicodeScalars.first?.isPromptCJK == true {
                return 0.5
            }
            return max(0.6, min(2.2, Double(word.text.count) / 5.0))
        }
        let totalWeight = max(0.001, wordWeights.reduce(0, +))

        // Map `.insertSilence` cues to the first spoken word appearing at or after the cue's raw UTF-16 offset
        var silenceBeforeWordIndex: [Int: Double] = [:]
        var trailingSilence: Double = 0
        for cue in cues {
            let hold = cue.timingSemantics.silenceSeconds * effectiveSilenceScale
            guard hold > 0 else { continue }
            if let nextWordIdx = spokenWords.firstIndex(where: { $0.rawUTF16Location >= cue.rawUTF16Location }) {
                silenceBeforeWordIndex[nextWordIdx, default: 0] += hold
            } else {
                trailingSilence += hold
            }
        }

        var keyframes: [TimedScrollKeyframe] = [
            TimedScrollKeyframe(elapsedSeconds: 0, characterOffset: 0, isSilenceHold: false)
        ]
        var cursorTime = 0.0
        var lastOffset = 0

        for (idx, word) in spokenWords.enumerated() {
            if let hold = silenceBeforeWordIndex[idx], hold > 0 {
                // Hold cursor still during explicit silence cue
                keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: lastOffset, isSilenceHold: true))
                cursorTime += hold
                keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: lastOffset, isSilenceHold: false))
            }
            let wordDur = speakingBudget * (wordWeights[idx] / totalWeight)
            cursorTime += wordDur
            lastOffset = word.characterRange.upperBound
            keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: lastOffset, isSilenceHold: false))
        }

        if trailingSilence > 0 {
            keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: lastOffset, isSilenceHold: true))
            cursorTime += trailingSilence
            keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: lastOffset, isSilenceHold: false))
            if lastOffset < prompt.characterCount {
                keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: prompt.characterCount, isSilenceHold: false))
            }
        } else if lastOffset < prompt.characterCount {
            keyframes.append(TimedScrollKeyframe(elapsedSeconds: cursorTime, characterOffset: prompt.characterCount, isSilenceHold: false))
        }

        return TimedScrollSchedule(
            source: chosenSource,
            totalDurationSeconds: cursorTime,
            keyframes: keyframes,
            totalCharacterCount: prompt.characterCount
        )
    }

    /// Evaluates the character offset at `elapsedSeconds` via piecewise-linear interpolation.
    func characterOffset(at elapsedSeconds: Double) -> Int {
        guard let first = keyframes.first, let last = keyframes.last else { return 0 }
        if elapsedSeconds <= first.elapsedSeconds { return first.characterOffset }
        if elapsedSeconds >= last.elapsedSeconds { return last.characterOffset }

        var lo = 0
        var hi = keyframes.count - 1
        while lo + 1 < hi {
            let mid = (lo + hi) / 2
            if keyframes[mid].elapsedSeconds <= elapsedSeconds {
                lo = mid
            } else {
                hi = mid
            }
        }
        let a = keyframes[lo]
        let b = keyframes[hi]
        let span = b.elapsedSeconds - a.elapsedSeconds
        guard span > 1e-6 else { return b.characterOffset }
        let frac = max(0.0, min(1.0, (elapsedSeconds - a.elapsedSeconds) / span))
        let interpolated = Double(a.characterOffset) + Double(b.characterOffset - a.characterOffset) * frac
        return max(0, min(totalCharacterCount, Int(interpolated.rounded())))
    }

    /// Returns true if `elapsedSeconds` sits inside an explicit `.insertSilence` hold interval.
    func isInSilenceHold(at elapsedSeconds: Double) -> Bool {
        guard keyframes.count >= 2 else { return false }
        for i in 0..<(keyframes.count - 1) {
            let a = keyframes[i]
            let b = keyframes[i + 1]
            if elapsedSeconds >= a.elapsedSeconds && elapsedSeconds < b.elapsedSeconds {
                return a.isSilenceHold && a.characterOffset == b.characterOffset
            }
        }
        return false
    }
}

/// Manages active timed-scroll playback state so manual speed drags exit timed mode
/// cleanly without mutating the user's global `scrollSpeed` preference (`#78`, `#99`).
struct TimedScrollSessionState: Equatable, Sendable {
    private(set) var schedule: TimedScrollSchedule?
    private(set) var isTimedModeActive: Bool = false
    private(set) var manualExitReason: String?

    mutating func activate(schedule: TimedScrollSchedule) {
        self.schedule = schedule
        self.isTimedModeActive = true
        self.manualExitReason = nil
    }

    /// Invoked whenever the user drags the speed control manually.
    /// Exits timed scroll without altering the user's persisted global `scrollSpeed`.
    mutating func handleManualSpeedDrag() {
        guard isTimedModeActive else { return }
        isTimedModeActive = false
        manualExitReason = "Switched to manual scroll speed"
    }

    mutating func clear() {
        schedule = nil
        isTimedModeActive = false
        manualExitReason = nil
    }
}

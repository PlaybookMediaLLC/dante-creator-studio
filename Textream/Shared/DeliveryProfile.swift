//
//  DeliveryProfile.swift
//  Dante for Creators
//
//  Statistically sound on-device personal delivery profile (`#99`, `#38`).
//  Computes clean-pass speaking pace directly from `TakeTranscriptRecord` word spans
//  (excluding PacingCoachEngine's targetWPM-biased seedInterval, excluding pauses > 2s,
//  and excluding `.insertSilence` holds).
//
//  Prediction intervals (asymmetric 80% coverage on log-pace scale):
//  - n < 5:    `.insufficientData` (`isReliable = false`), observed min-max + shrunk prior
//  - 5 <= n < 15: Log-scale Student-t prediction interval (df = n-1, sqrt(1 + 1/n)) with
//                 empirical-Bayes shrinkage across presets
//  - n >= 15:  Distribution-free split/leave-one-out conformal prediction on log residuals
//

import Foundation

nonisolated enum DeliveryIntervalMethod: String, Codable, Equatable, Sendable {
    case insufficientData
    case studentTLogScale
    case splitConformal

    var displayLabel: String {
        switch self {
        case .insufficientData: return "Insufficient Data"
        case .studentTLogScale: return "Student-t (80% PI)"
        case .splitConformal:   return "Conformal (80% PI)"
        }
    }
}

struct DeliveryObservation: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let recordedAt: Date
    let presetID: CreatorPresetID?
    let spokenWordCount: Int
    /// Active clean-pass speaking seconds (excluding pauses > 2.0 s and `.insertSilence` holds).
    let activeSpeakingSeconds: Double
    /// Optional synthesized reference duration for the same passage (enables log(T_actual / T_synth)).
    let synthesizedReferenceSeconds: Double?

    var secondsPerWord: Double {
        guard spokenWordCount > 0 else { return 0.4 }
        return max(0.08, min(2.5, activeSpeakingSeconds / Double(spokenWordCount)))
    }

    var effectiveWPM: Double {
        60.0 / secondsPerWord
    }

    var logSecondsPerWord: Double {
        log(secondsPerWord)
    }

    var logSyntheticRatio: Double? {
        guard let synth = synthesizedReferenceSeconds, synth > 0.2, activeSpeakingSeconds > 0.2 else {
            return nil
        }
        return log(activeSpeakingSeconds / synth)
    }
}

struct DeliveryDurationForecast: Equatable, Sendable {
    let pointEstimateSeconds: Double
    let lowerSeconds: Double
    let upperSeconds: Double
    let coverageLevel: Double
    let intervalMethod: DeliveryIntervalMethod
    let effectiveSampleSize: Int
    let isReliable: Bool
    let explanation: String

    var formattedRange: String {
        let lo = ScriptMetrics.formattedDuration(seconds: Int(lowerSeconds.rounded()))
        let hi = ScriptMetrics.formattedDuration(seconds: Int(upperSeconds.rounded()))
        return "\(lo)–\(hi)"
    }
}

struct DeliveryProfile: Codable, Equatable, Sendable {
    static let maxRetainedObservations = 120
    static let pauseExclusionThresholdSeconds: Double = 2.0
    static let targetCoverageLevel: Double = 0.80

    var observations: [DeliveryObservation]

    init(observations: [DeliveryObservation] = []) {
        self.observations = observations
    }

    /// Extracts a clean-pass `DeliveryObservation` directly from `TakeTranscriptRecord` word spans,
    /// avoiding `PacingCoachEngine`'s `targetWPM`-biased `seedInterval` and excluding pauses `> 2.0 s`
    /// plus any explicit `.insertSilence` hold duration.
    static func extractObservation(
        from record: TakeTranscriptRecord,
        presetID: CreatorPresetID? = nil,
        explicitCueSilenceSeconds: Double = 0,
        synthesizedReferenceSeconds: Double? = nil
    ) -> DeliveryObservation? {
        let cleanWords = record.resolvedWordTimings(cleanPassOnly: true)
        guard cleanWords.count >= 5 else { return nil }

        var activeSeconds = 0.0
        var includedGapSeconds = 0.0
        for idx in 0..<cleanWords.count {
            let w = cleanWords[idx]
            let wordDur = max(0.02, min(pauseExclusionThresholdSeconds, w.endSeconds - w.startSeconds))
            activeSeconds += wordDur
            if idx + 1 < cleanWords.count {
                let gap = cleanWords[idx + 1].startSeconds - w.endSeconds
                if gap > 0 && gap <= pauseExclusionThresholdSeconds {
                    activeSeconds += gap
                    includedGapSeconds += gap
                }
            }
        }

        // Gaps > 2.0 s (e.g. `[pause 3s]`, `[demo 15s]`) were already excluded above; only subtract
        // explicit silence up to the short-gap budget so long silence cues are never double-subtracted!
        let shortCueDeduction = min(max(0, explicitCueSilenceSeconds), includedGapSeconds)
        let netSpeaking = max(Double(cleanWords.count) * 0.12, activeSeconds - shortCueDeduction)
        guard netSpeaking.isFinite, netSpeaking > 0.5 else { return nil }

        return DeliveryObservation(
            id: record.id,
            recordedAt: record.createdAt,
            presetID: presetID,
            spokenWordCount: cleanWords.count,
            activeSpeakingSeconds: netSpeaking,
            synthesizedReferenceSeconds: synthesizedReferenceSeconds
        )
    }

    mutating func append(_ observation: DeliveryObservation) {
        observations.removeAll { $0.id == observation.id }
        observations.append(observation)
        if observations.count > Self.maxRetainedObservations {
            observations.removeFirst(observations.count - Self.maxRetainedObservations)
        }
    }

    mutating func reset() {
        observations.removeAll()
    }

    /// Produces an asymmetric 80% prediction interval for a script of `spokenWordCount` words
    /// (plus `explicitCueSilenceSeconds` added linearly outside speaking-pace variance).
    func forecastDuration(
        spokenWordCount: Int,
        presetID: CreatorPresetID? = nil,
        fallbackWPM: Int = ScriptMetrics.defaultWPM,
        synthesizedAudioSeconds: Double? = nil,
        explicitCueSilenceSeconds: Double = 0
    ) -> DeliveryDurationForecast {
        let silence = max(0, explicitCueSilenceSeconds)
        guard spokenWordCount > 0 else {
            return DeliveryDurationForecast(
                pointEstimateSeconds: silence,
                lowerSeconds: silence,
                upperSeconds: silence,
                coverageLevel: Self.targetCoverageLevel,
                intervalMethod: .insufficientData,
                effectiveSampleSize: 0,
                isReliable: false,
                explanation: "No spoken words in script."
            )
        }

        let priorSecPerWord = 60.0 / Double(ScriptMetrics.clampedWPM(fallbackWPM))
        let priorLogRate = log(priorSecPerWord)

        // Prefer preset-matched observations when enough exist, otherwise pool with empirical-Bayes shrinkage
        let presetMatched = presetID == nil
            ? observations
            : observations.filter { $0.presetID == presetID }
        let sample = presetMatched.count >= 5 ? presetMatched : observations
        let n = sample.count

        // Tier 1: n < 5 -> insufficient data (show observed min-max & fall back to shrunk prior/synthesized)
        if n < 5 {
            let baseSpeaking: Double
            if let synth = synthesizedAudioSeconds, synth > 0 {
                baseSpeaking = synth
            } else if n > 0 {
                let meanLog = sample.map(\.logSecondsPerWord).reduce(0, +) / Double(n)
                let shrinkWeight = Double(n) / Double(n + 5)
                let shrunkLog = shrinkWeight * meanLog + (1.0 - shrinkWeight) * priorLogRate
                baseSpeaking = Double(spokenWordCount) * exp(shrunkLog)
            } else {
                baseSpeaking = Double(spokenWordCount) * priorSecPerWord
            }

            let lowerSpeaking: Double
            let upperSpeaking: Double
            if n > 0 {
                let rates = sample.map(\.secondsPerWord)
                let obsMin = (rates.min() ?? priorSecPerWord) * Double(spokenWordCount)
                let obsMax = (rates.max() ?? priorSecPerWord) * Double(spokenWordCount)
                lowerSpeaking = min(baseSpeaking * 0.90, obsMin)
                upperSpeaking = max(baseSpeaking * 1.12, obsMax)
            } else {
                lowerSpeaking = baseSpeaking * 0.88
                upperSpeaking = baseSpeaking * 1.14
            }

            let label = n == 0
                ? "Need 5+ takes for personal forecast (using baseline estimate)."
                : "Observed across \(n) \(n == 1 ? "take" : "takes") (need 5+ for personal forecast)."

            return DeliveryDurationForecast(
                pointEstimateSeconds: baseSpeaking + silence,
                lowerSeconds: max(0, lowerSpeaking) + silence,
                upperSeconds: max(lowerSpeaking, upperSpeaking) + silence,
                coverageLevel: Self.targetCoverageLevel,
                intervalMethod: .insufficientData,
                effectiveSampleSize: n,
                isReliable: false,
                explanation: label
            )
        }

        // Choose modeling target: log(T_actual / T_synth) if synthesized duration & paired ratios exist, else log(sec/word)
        let logRatios: [Double] = sample.compactMap(\.logSyntheticRatio)
        let useSynthRatio = (synthesizedAudioSeconds ?? 0) > 0.5 && logRatios.count >= 5
        let values = useSynthRatio ? logRatios : sample.map(\.logSecondsPerWord)
        let count = values.count
        let scaleAnchor: Double = useSynthRatio ? (synthesizedAudioSeconds ?? 1.0) : Double(spokenWordCount)
        let priorCenter: Double = useSynthRatio ? 0.0 : priorLogRate

        let sampleMean = values.reduce(0, +) / Double(count)

        // Tier 2: 5 <= n < 15 -> Log-scale Student-t 80% prediction interval with empirical-Bayes shrinkage
        if count < 15 {
            let shrinkagePriorStrength = 2.0
            let shrunkMean = (Double(count) * sampleMean + shrinkagePriorStrength * priorCenter)
                / (Double(count) + shrinkagePriorStrength)
            let df = count - 1
            let sumSq = values.reduce(0.0) { acc, v in
                let d = v - sampleMean
                return acc + d * d
            }
            let sampleSD = max(0.03, sqrt(sumSq / Double(df)))
            let tCrit = Self.studentTCritical80(df: df)
            let halfWidthLog = tCrit * sampleSD * sqrt(1.0 + 1.0 / Double(count))

            let pointSpeaking = scaleAnchor * exp(shrunkMean)
            let lowerSpeaking = scaleAnchor * exp(shrunkMean - halfWidthLog)
            let upperSpeaking = scaleAnchor * exp(shrunkMean + halfWidthLog)

            return DeliveryDurationForecast(
                pointEstimateSeconds: pointSpeaking + silence,
                lowerSeconds: max(0, lowerSpeaking) + silence,
                upperSeconds: max(lowerSpeaking, upperSpeaking) + silence,
                coverageLevel: Self.targetCoverageLevel,
                intervalMethod: .studentTLogScale,
                effectiveSampleSize: count,
                isReliable: true,
                explanation: "Personal 80% Student-t forecast from \(count) clean-pass takes."
            )
        }

        // Tier 3: n >= 15 -> Leave-one-out conformal prediction on log residuals centered at sampleMean
        // (matching the exact LOO predictor used to form residuals for finite-sample 80% coverage).
        var looResiduals: [Double] = []
        looResiduals.reserveCapacity(count)
        let totalSum = values.reduce(0, +)
        for v in values {
            let looMean = (totalSum - v) / Double(count - 1)
            looResiduals.append(abs(v - looMean))
        }
        looResiduals.sort()
        let alpha = 1.0 - Self.targetCoverageLevel
        let rank = Int(ceil((1.0 - alpha) * Double(count + 1)))
        let qIndex = max(0, min(count - 1, rank - 1))
        let conformalRadius = max(0.02, looResiduals[qIndex])

        let pointSpeaking = scaleAnchor * exp(sampleMean)
        let lowerSpeaking = scaleAnchor * exp(sampleMean - conformalRadius)
        let upperSpeaking = scaleAnchor * exp(sampleMean + conformalRadius)

        return DeliveryDurationForecast(
            pointEstimateSeconds: pointSpeaking + silence,
            lowerSeconds: max(0, lowerSpeaking) + silence,
            upperSeconds: max(lowerSpeaking, upperSpeaking) + silence,
            coverageLevel: Self.targetCoverageLevel,
            intervalMethod: .splitConformal,
            effectiveSampleSize: count,
            isReliable: true,
            explanation: "Personal 80% conformal forecast from \(count) clean-pass takes."
        )
    }

    /// Exact two-sided 80% (one-sided 90% quantile) Student-t critical values for df = 1...30.
    static func studentTCritical80(df: Int) -> Double {
        let table: [Int: Double] = [
            1: 3.0777, 2: 1.8856, 3: 1.6377, 4: 1.5332, 5: 1.4759,
            6: 1.4398, 7: 1.4149, 8: 1.3968, 9: 1.3830, 10: 1.3722,
            11: 1.3634, 12: 1.3562, 13: 1.3502, 14: 1.3450, 15: 1.3406,
            20: 1.3253, 30: 1.3104,
        ]
        if let exact = table[df] { return exact }
        if df < 1 { return 3.0777 }
        if df < 20 { return 1.333 }
        if df < 30 { return 1.318 }
        return 1.2816 // Normal z_0.90 asymptote
    }
}

struct DeliveryProfileStore: Sendable {
    let fileURL: URL

    init(fileURL: URL? = nil) {
        if let fileURL {
            self.fileURL = fileURL
        } else {
            let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.fileURL = base
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("DeliveryProfile", isDirectory: true)
                .appendingPathComponent("profile.json")
        }
    }

    func load() -> DeliveryProfile {
        guard let data = try? Data(contentsOf: fileURL) else {
            return DeliveryProfile()
        }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode(DeliveryProfile.self, from: data)) ?? DeliveryProfile()
    }

    @discardableResult
    func save(_ profile: DeliveryProfile) -> Bool {
        let dir = fileURL.deletingLastPathComponent()
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            let data = try encoder.encode(profile)
            try data.write(to: fileURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    func resetProfile() {
        try? FileManager.default.removeItem(at: fileURL)
    }
}

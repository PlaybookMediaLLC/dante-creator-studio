//
//  PaceCalibrationEngine.swift
//  Dante for Creators
//
//  Guided 30-second personal WPM calibration engine and shared baseline
//  propagation policy across macOS and iOS (`#38`).
//

import CoreFoundation
import Foundation

nonisolated struct PaceCalibrationPresetPreview: Identifiable, Equatable, Sendable {
    let presetID: CreatorPresetID
    let shortName: String
    let name: String
    let systemImage: String
    let targetWPM: Int
    let offset: Int
    let wasClamped: Bool

    var id: CreatorPresetID { presetID }

    var offsetLabel: String {
        if offset == 0 { return "Baseline" }
        return offset > 0 ? "+\(offset)" : "\(offset)"
    }
}

nonisolated struct PaceCalibrationSnapshot: Equatable, Sendable {
    let recognizedCharacterCount: Int
    let spokenWordsCompleted: Int
    let totalSpokenWords: Int
    let metrics: PaceCalibrationMetrics
    let isPassageComplete: Bool

    var progress: Double {
        guard totalSpokenWords > 0 else { return 0 }
        return min(1.0, max(0.0, Double(spokenWordsCompleted) / Double(totalSpokenWords)))
    }

    var canSave: Bool {
        metrics.isReadyToSave
    }

    /// Clamped WPM ready to display and save once minimum speech evidence is met.
    var displayWPM: Int? {
        canSave ? metrics.clampedWPM : nil
    }

    var presetPreviews: [PaceCalibrationPresetPreview] {
        guard let wpm = displayWPM else { return [] }
        return PaceCalibrationPolicy.presetPreviews(forBaseline: wpm)
    }

    var remainingWordsForMinimum: Int {
        max(0, PacingCoachEngine.minimumCalibrationWords - metrics.measuredWords)
    }

    var remainingSecondsForMinimum: TimeInterval {
        max(0, PacingCoachEngine.minimumCalibrationActiveSeconds - metrics.activeSpeakingSeconds)
    }

    var readinessHint: String {
        if canSave {
            if isPassageComplete {
                return "Passage complete — ready to save your personal baseline."
            }
            return "Ready to save — finish anytime or keep reading for best accuracy."
        }
        let needWords = remainingWordsForMinimum
        let needSeconds = Int(remainingSecondsForMinimum.rounded(.up))
        if needWords > 0 && needSeconds > 0 {
            return "Read at least \(needWords) more \(needWords == 1 ? "word" : "words") and ~\(needSeconds)s of steady speech to calculate your pace."
        } else if needWords > 0 {
            return "Read at least \(needWords) more \(needWords == 1 ? "word" : "words") to calculate your pace."
        } else {
            return "Keep reading for ~\(max(1, needSeconds))s more steady speech to lock in your pace."
        }
    }
}

nonisolated struct PaceCalibrationLibraryUpdate: Equatable, Sendable {
    let scripts: [DanteScript]
    let changedIDs: Set<UUID>
    let activeScriptChanged: Bool
    let shouldTriggerSync: Bool

    var hasChanges: Bool {
        !changedIDs.isEmpty
    }
}

nonisolated struct PaceCalibrationPassageSelection: Equatable, Sendable {
    let languageCode: String
    let passage: String
    let recognitionLocaleIdentifier: String
    let usedEnglishFallback: Bool
}

/// Shared, platform-independent baseline WPM policy used identically by macOS
/// (`NotchSettings` + `ScriptLibraryStore`) and iOS (`AppModel`).
nonisolated enum PaceCalibrationPolicy {
    static let targetDurationSeconds: Int = 30
    static let maxTrailingTranscriptWords: Int = 24

    static func effectiveBaselineWPM(calibrated: Int?) -> Int {
        if let calibrated {
            return ScriptMetrics.clampedWPM(calibrated)
        }
        return ScriptMetrics.defaultWPM
    }

    /// Strict UserDefaults sanitizer: rejects missing, boolean-bridged, non-integer,
    /// or out-of-range (`90...240`) values as `nil` instead of silently clamping `0 -> 90`.
    static func decodeStoredBaselineWPM(from defaults: UserDefaults, key: String) -> Int? {
        guard let rawObject = defaults.object(forKey: key) else { return nil }
        if let number = rawObject as? NSNumber {
            // Reject CFBoolean (bridged Bool stored in plist) which NSNumber converts to 0/1.
            if CFGetTypeID(number) == CFBooleanGetTypeID() {
                return nil
            }
            let doubleVal = number.doubleValue
            guard doubleVal.isFinite,
                  doubleVal == floor(doubleVal),
                  (Double(ScriptMetrics.minWPM)...Double(ScriptMetrics.maxWPM)).contains(doubleVal) else {
                return nil
            }
            return Int(doubleVal)
        }
        return nil
    }

    static func storeBaselineWPM(_ value: Int?, in defaults: UserDefaults, key: String) {
        if let value {
            defaults.set(ScriptMetrics.clampedWPM(value), forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
    }

    /// Supported BCP-47 primary language codes with built-in balanced 80-word calibration passages.
    static let supportedPassageLanguageCodes: [String] = ["en", "es", "fr", "de", "pt", "it"]

    /// Built-in balanced 80-word plain creator passages (no digits, contractions, hyphens,
    /// or markup) so `PromptScript`, `ScriptMetrics`, and `PromptMatcher` agree on exact 80-word counts.
    static func passage(forLanguageCode languageCode: String) -> String? {
        switch languageCode.lowercased() {
        case "en":
            return PaceCalibrationEngine.defaultPassage
        case "es":
            return "Bienvenido a tu prueba de ritmo en estudio. Habla con la cadencia tranquila que usas normalmente cuando conversas frente a la cámara con una amistad cercana. Mantén los hombros relajados, respira entre frases y deja que cada idea llegue con energía clara. Cada persona aporta un tempo distinto al lente, desde explicaciones profundas hasta resúmenes breves dinámicos. Medir la velocidad real de tu voz permite estimar tiempos de guion con precisión y ajustar tu guía en vivo desde el comienzo."
        case "fr":
            return "Bienvenue dans votre test de rythme en studio. Parlez avec la cadence détendue que vous utilisez naturellement devant une caméra face à une personne proche. Gardez les épaules souples, respirez entre les phrases et laissez chaque idée arriver avec une énergie claire. Chaque voix apporte un tempo unique à votre écran, des explications calmes aux formats courts dynamiques. Mesurer votre vitesse réelle aide Dante à estimer vos durées avec précision et à régler votre guide en direct dès le début."
        case "de":
            return "Willkommen bei deinem persönlichen Sprechtempo im Studio. Sprich in dem entspannten Rhythmus den du normalerweise verwendest wenn du frei vor der Kamera mit guten Freunden redest. Halte deine Schultern locker, atme ruhig zwischen den Sätzen und lass jeden Gedanken klar und lebendig wirken. Jede Stimme bringt ein eigenes Tempo vor das Objektiv, von ruhigen Analysen bis zu schnellen kurzen Beiträgen. Deine echte Sprechgeschwindigkeit hilft Dante dabei deine Laufzeiten genau zu berechnen und deinen Tempo Begleiter vom ersten Wort an abzustimmen."
        case "pt":
            return "Bem vindo ao seu teste de ritmo no estúdio. Fale com a cadência tranquila que você usa naturalmente ao conversar diante da câmera com uma pessoa próxima. Mantenha os ombros soltos, respire entre frases e deixe cada ideia soar com energia clara. Cada criador traz um tempo próprio à lente, desde análises calmas até vídeos curtos dinâmicos. Medir a velocidade real da sua voz ajuda Dante a estimar durações com precisão e alinhar seu guia ao vivo desde o início."
        case "it":
            return "Benvenuto nel tuo test di ritmo in studio. Parla con la cadenza rilassata che usi naturalmente quando racconti qualcosa davanti alla camera a una persona amica. Tieni le spalle morbide, respira tra le frasi e lascia arrivare ogni concetto con energia chiara. Ogni voce porta davanti alla lente un tempo personale, dalle spiegazioni calme ai brevi aggiornamenti vivaci. Misurare la velocità reale del tuo parlato aiuta Dante a stimare durate precise e a guidare il tuo ritmo dal primo istante."
        default:
            return nil
        }
    }

    private static let canonicalRegionalLocales: [String: String] = [
        "en": "en-US",
        "es": "es-ES",
        "fr": "fr-FR",
        "de": "de-DE",
        "pt": "pt-BR",
        "it": "it-IT",
    ]

    /// Resolves the best built-in 80-word calibration passage and recognition locale for the user's
    /// preferred `speechLocale`, falling back to English (`en-US`) only for languages without a
    /// built-in space-delimited calibration passage (e.g., CJK scripts) without mutating `speechLocale`.
    /// Strips ICU `@keyword` suffixes and maps bare supported language codes (`"es"`, `"fr"`, etc.)
    /// to canonical regional locales (`"es-ES"`, `"fr-FR"`, etc.) for `SFSpeechRecognizer`.
    static func resolvedPassage(forPreferredLocale preferredLocaleIdentifier: String) -> PaceCalibrationPassageSelection {
        let trimmed = preferredLocaleIdentifier.trimmingCharacters(in: .whitespacesAndNewlines)
        let withoutKeywords = trimmed
            .split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map(String.init) ?? ""
        let normalized = withoutKeywords.replacingOccurrences(of: "_", with: "-")
        let subtags = normalized.split(separator: "-").map(String.init)
        let primaryCode = subtags.first?.lowercased() ?? ""

        if !primaryCode.isEmpty, let localizedPassage = passage(forLanguageCode: primaryCode) {
            let recognitionLocale: String
            if subtags.count >= 2 {
                recognitionLocale = subtags.joined(separator: "-")
            } else {
                recognitionLocale = canonicalRegionalLocales[primaryCode] ?? "en-US"
            }
            return PaceCalibrationPassageSelection(
                languageCode: primaryCode,
                passage: localizedPassage,
                recognitionLocaleIdentifier: recognitionLocale,
                usedEnglishFallback: false
            )
        }

        return PaceCalibrationPassageSelection(
            languageCode: "en",
            passage: PaceCalibrationEngine.defaultPassage,
            recognitionLocaleIdentifier: "en-US",
            usedEnglishFallback: true
        )
    }

    /// Resolves the speech-recognition locale for calibration without mutating global `speechLocale`.
    static func calibrationLocaleIdentifier(preferredLocaleIdentifier: String) -> String {
        resolvedPassage(forPreferredLocale: preferredLocaleIdentifier).recognitionLocaleIdentifier
    }

    /// Returns `true` when the user's preferred speech locale falls back to the English passage.
    static func usesEnglishFallback(forPreferredLocale localeIdentifier: String) -> Bool {
        resolvedPassage(forPreferredLocale: localeIdentifier).usedEnglishFallback
    }

    static func isNonEnglishPreferredLocale(_ localeIdentifier: String) -> Bool {
        let normalized = localeIdentifier
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "@", maxSplits: 1, omittingEmptySubsequences: false)
            .first
            .map { String($0).replacingOccurrences(of: "_", with: "-").lowercased() } ?? ""
        return !(normalized == "en" || normalized.hasPrefix("en-"))
    }

    /// Updates Classic auto-scroll speed only if the user's current speed still matches the
    /// previous baseline's effective speed (or untouched factory `3.0` prior to first calibration),
    /// preserving manual slider overrides including an intentional manual `3.0` wps edit.
    static func updatedScrollSpeed(
        current: Double,
        activePresetID: CreatorPresetID?,
        previousBaselineWPM: Int?,
        newBaselineWPM: Int?,
        factoryDefaultSpeed: Double = 3.0
    ) -> Double {
        let previousEffective = CreatorPreset.effectiveScrollWordsPerSecond(
            for: activePresetID,
            baseline: previousBaselineWPM,
            defaultScrollSpeed: factoryDefaultSpeed
        )
        let matchesFactoryDefault = previousBaselineWPM == nil
            && abs(current - factoryDefaultSpeed) < 0.001
        let matchesPrevious = abs(current - previousEffective) < 0.001
        guard matchesFactoryDefault || matchesPrevious else { return current }
        return CreatorPreset.effectiveScrollWordsPerSecond(
            for: activePresetID,
            baseline: newBaselineWPM,
            defaultScrollSpeed: factoryDefaultSpeed
        )
    }

    static func presetPreviews(forBaseline baselineWPM: Int) -> [PaceCalibrationPresetPreview] {
        let safeBaseline = ScriptMetrics.clampedWPM(baselineWPM)
        return CreatorPreset.all.map { preset in
            let unclamped = safeBaseline + preset.baselineWPMOffset
            let target = preset.targetWPM(forBaseline: safeBaseline)
            return PaceCalibrationPresetPreview(
                presetID: preset.id,
                shortName: preset.shortName,
                name: preset.name,
                systemImage: preset.systemImage,
                targetWPM: target,
                offset: preset.baselineWPMOffset,
                wasClamped: target != unclamped
            )
        }
    }

    /// Single-pass O(N) propagation when a creator saves or resets their personal baseline WPM.
    ///
    /// Rules:
    /// 1. Skips soft-deleted tombstones (`isDeleted == true`).
    /// 2. Updates the active script and any non-active script whose `targetWPM` still matched the
    ///    previous baseline's default for its preset to
    ///    `effectiveTargetWPM(for: script.presetID, baseline: newBaselineWPM)`.
    /// 3. Bumps `updatedAt` monotonically on every mutated non-Welcome script (preserving their
    ///    existing relative recency order, with the active script newest if mutated) and sets
    ///    `shouldTriggerSync = true`, ensuring CloudKit/LAN LWW merges remain deterministic on both
    ///    calibrate-up and calibrate-down without stale-timestamp tie-breaker reversions (`RC-1`).
    /// 4. Keeps untouched built-in Welcome seeds (`welcomeSeedEpoch`) at `welcomeSeedEpoch` so
    ///    `ScriptSyncCoordinator.scriptsNeedingPush` never pushes a fresh-install seed over a real
    ///    synced Welcome script, while updating its local `targetWPM` immediately for AC-2.
    /// 5. Leaves non-active manually customized scripts untouched.
    static func applyingBaselineChange(
        to scripts: [DanteScript],
        activeScriptID: UUID?,
        previousBaselineWPM: Int?,
        newBaselineWPM: Int?
    ) -> PaceCalibrationLibraryUpdate {
        let sanitizedPrevious = previousBaselineWPM.map(ScriptMetrics.clampedWPM)
        let sanitizedNew = newBaselineWPM.map(ScriptMetrics.clampedWPM)

        var updatedScripts = scripts
        var changedIDs = Set<UUID>()
        var activeScriptChanged = false
        var shouldTriggerSync = false
        var syncableMutatedIndices: [(index: Int, priorTimestamp: Date, isActive: Bool)] = []

        for idx in updatedScripts.indices {
            let item = updatedScripts[idx]
            guard !item.isDeleted else { continue }

            let isActive = (activeScriptID != nil && item.id == activeScriptID)
            let previousDefault = CreatorPreset.effectiveTargetWPM(
                for: item.presetID,
                baseline: sanitizedPrevious
            )
            let nextTarget = CreatorPreset.effectiveTargetWPM(
                for: item.presetID,
                baseline: sanitizedNew
            )

            guard isActive || item.targetWPM == previousDefault else {
                continue
            }
            guard item.targetWPM != nextTarget else {
                continue
            }

            updatedScripts[idx].targetWPM = nextTarget
            changedIDs.insert(item.id)
            if isActive {
                activeScriptChanged = true
            }

            let isUntouchedWelcomeSeed = (item.id == DanteScript.welcomeScriptID)
                && (item.syncTimestamp == DanteScript.welcomeSeedEpoch)
            if !isUntouchedWelcomeSeed {
                syncableMutatedIndices.append((idx, item.syncTimestamp, isActive))
            }
        }

        if !syncableMutatedIndices.isEmpty {
            // Preserve relative recency order across mutated non-active scripts, keeping the active
            // script strictly newest if it was mutated, while guaranteeing every bumped timestamp
            // advances monotonically beyond both `now` and its previous `syncTimestamp`.
            syncableMutatedIndices.sort { lhs, rhs in
                if lhs.isActive != rhs.isActive {
                    return !lhs.isActive // non-active first, active last (newest)
                }
                if lhs.priorTimestamp != rhs.priorTimestamp {
                    return lhs.priorTimestamp < rhs.priorTimestamp
                }
                return lhs.index < rhs.index
            }
            var runningTimestamp = Date()
            for entry in syncableMutatedIndices {
                let candidate = DanteScript.nextMonotonicTimestamp(
                    after: max(entry.priorTimestamp, runningTimestamp)
                )
                updatedScripts[entry.index].updatedAt = candidate
                runningTimestamp = candidate
            }
            shouldTriggerSync = true
        }

        return PaceCalibrationLibraryUpdate(
            scripts: updatedScripts,
            changedIDs: changedIDs,
            activeScriptChanged: activeScriptChanged,
            shouldTriggerSync: shouldTriggerSync
        )
    }
}

/// Guided 30-second personal WPM calibration coordinator combining `PromptMatcher`
/// (live word-by-word progress highlighting) with `PacingCoachEngine` (unbiased
/// `> 2.0s` outlier-pause-filtered WPM calculation).
///
/// MainActor-isolated to match `PromptMatcher` under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`
/// (Swift 6 strict concurrency), while all DTOs and `PaceCalibrationPolicy` remain `nonisolated Sendable`.
@MainActor
struct PaceCalibrationEngine {
    /// Balanced 80-word creator calibration script (~30s at 160 WPM, ~38s at 125 WPM, ~26s at 185 WPM).
    /// Plain space-separated English words with basic punctuation only (no brackets, emphasis,
    /// digits, em-dashes, or contractions) so `PromptScript`, `ScriptMetrics`, and `PromptMatcher`
    /// agree on the exact 80-word count.
    nonisolated static let defaultPassage: String =
        "Welcome to your studio pace check. Speak at the relaxed rhythm you naturally use when talking directly to a friend on camera. Keep your shoulders loose, breathe between sentences, and let every phrase land with clear energy. Every creator brings a distinct cadence to the lens, from calm deep dives to lively short updates. Measuring your true voice speed helps Dante estimate script runtimes accurately and keep your live pacing coach aligned with your natural delivery from the first word."

    let script: PromptScript
    let pauseExclusionThresholdSeconds: TimeInterval

    private var matcher: PromptMatcher
    private var pacingEngine: PacingCoachEngine
    private var lastProcessedTranscript: String = ""
    private var frozenStopTimestamp: TimeInterval?

    init(
        passage: String = PaceCalibrationEngine.defaultPassage,
        pauseExclusionThresholdSeconds: TimeInterval = PacingCoachEngine.defaultCalibrationPauseThresholdSeconds
    ) {
        let prompt = PromptScript(passage)
        self.script = prompt
        self.pauseExclusionThresholdSeconds = pauseExclusionThresholdSeconds
        // Disable smart-retake second DP pass during calibration for O(1) predictable forward tracking.
        self.matcher = PromptMatcher(source: prompt, smartRetakeEnabled: false)
        self.pacingEngine = PacingCoachEngine(
            script: prompt,
            targetWPM: ScriptMetrics.defaultWPM,
            calibrationPauseThresholdSeconds: pauseExclusionThresholdSeconds
        )
    }

    init(
        preferredLocaleIdentifier: String,
        pauseExclusionThresholdSeconds: TimeInterval = PacingCoachEngine.defaultCalibrationPauseThresholdSeconds
    ) {
        let selection = PaceCalibrationPolicy.resolvedPassage(forPreferredLocale: preferredLocaleIdentifier)
        self.init(
            passage: selection.passage,
            pauseExclusionThresholdSeconds: pauseExclusionThresholdSeconds
        )
    }

    var totalSpokenWords: Int {
        pacingEngine.totalSpokenWords
    }

    var recognizedCharacterCount: Int {
        matcher.recognizedCharacterCount
    }

    mutating func reset() {
        matcher = PromptMatcher(source: script, smartRetakeEnabled: false)
        pacingEngine.reset(script: script, targetWPM: ScriptMetrics.defaultWPM)
        lastProcessedTranscript = ""
        frozenStopTimestamp = nil
    }

    /// Re-anchors both `PromptMatcher` and `PacingCoachEngine` across audio route changes
    /// or system interruptions so rebuild gaps never distort active speaking time.
    mutating func pauseInterval() {
        _ = matcher.restartFromCurrentProgress()
        pacingEngine.pauseCalibrationInterval()
        lastProcessedTranscript = ""
    }

    /// Re-syncs `PromptMatcher` when an underlying speech recognition task rolls over to a
    /// fresh transcript (e.g., after an iOS silence timeout) WITHOUT clearing `PacingCoachEngine`'s
    /// anchor timestamp, so genuine user pauses > 2s remain measured and excluded accurately.
    mutating func resetTranscriptCursorForSpeechRollover() {
        _ = matcher.restartFromCurrentProgress()
        lastProcessedTranscript = ""
    }

    /// Freezes the maximum timestamp accepted for any trailing flushed ASR words once
    /// the 30-second capture window ends so post-stop flush latency never lowers WPM.
    mutating func freezeCaptureTimestamp(at timestamp: TimeInterval) {
        guard timestamp.isFinite else { return }
        if let existing = frozenStopTimestamp {
            frozenStopTimestamp = min(existing, timestamp)
        } else {
            frozenStopTimestamp = timestamp
        }
    }

    /// Processes a live cumulative ASR transcript update and returns the latest calibration snapshot.
    @discardableResult
    mutating func processTranscript(_ transcript: String, at timestamp: TimeInterval) -> PaceCalibrationSnapshot {
        let trimmed = transcript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != lastProcessedTranscript else {
            return currentSnapshot()
        }
        lastProcessedTranscript = trimmed

        let boundedTail = Self.boundedTrailingWords(trimmed, maxWords: PaceCalibrationPolicy.maxTrailingTranscriptWords)
        let event = matcher.matchWithEvent(transcript: boundedTail)
        let effectiveTimestamp: TimeInterval
        if let frozen = frozenStopTimestamp, timestamp.isFinite {
            effectiveTimestamp = min(timestamp, frozen)
        } else {
            effectiveTimestamp = timestamp
        }

        switch event {
        case .advanced(_, let to), .jumped(_, let to):
            _ = pacingEngine.recordProgress(characterOffset: to, at: effectiveTimestamp, isRetake: false)
        case .retake(_, let to):
            _ = pacingEngine.recordProgress(characterOffset: to, at: effectiveTimestamp, isRetake: true)
        case .unchanged:
            break
        }

        return currentSnapshot()
    }

    /// Direct offset feed (useful for deterministic unit tests and non-ASR progress drivers).
    @discardableResult
    mutating func recordOffset(_ characterOffset: Int, at timestamp: TimeInterval, isRetake: Bool = false) -> PaceCalibrationSnapshot {
        let effectiveTimestamp: TimeInterval
        if let frozen = frozenStopTimestamp, timestamp.isFinite {
            effectiveTimestamp = min(timestamp, frozen)
        } else {
            effectiveTimestamp = timestamp
        }
        let targetOffset = matcher.jump(to: characterOffset)
        _ = pacingEngine.recordProgress(characterOffset: targetOffset, at: effectiveTimestamp, isRetake: isRetake)
        return currentSnapshot()
    }

    func currentSnapshot() -> PaceCalibrationSnapshot {
        let metrics = pacingEngine.calibrationMetrics()
        let paceSnap = pacingEngine.snapshot(at: 0)
        let completed = paceSnap.spokenWordsCompleted
        let total = pacingEngine.totalSpokenWords
        let isComplete = total > 0 && completed >= total
        return PaceCalibrationSnapshot(
            recognizedCharacterCount: matcher.recognizedCharacterCount,
            spokenWordsCompleted: completed,
            totalSpokenWords: total,
            metrics: metrics,
            isPassageComplete: isComplete
        )
    }

    /// Slices the trailing `maxWords` whitespace-delimited words from a cumulative transcript
    /// so `PromptMatcher.canonicalTokens` stays O(1) regardless of transcript length.
    nonisolated static func boundedTrailingWords(_ transcript: String, maxWords: Int) -> String {
        guard maxWords > 0 else { return "" }
        let parts = transcript.split(whereSeparator: \.isWhitespace)
        guard parts.count > maxWords else { return transcript }
        return parts.suffix(maxWords).joined(separator: " ")
    }
}

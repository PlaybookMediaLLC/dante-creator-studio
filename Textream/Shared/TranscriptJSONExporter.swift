//
//  TranscriptJSONExporter.swift
//  Dante for Creators
//
//  Exact-spelling word-aligned JSON transcript exporters (`#59`):
//  - WhisperX-compatible word-aligned JSON (`WordAlignedTranscriptDocument`) with
//    `{ word, start, end, confidence, passIndex }`, integer millisecond fields,
//    structured speakers, clean-pass & full-take modes, and sanitized markers.
//  - Strict Adobe Premiere Pro Audio Transcript Format v1.0.0 (`PremiereTranscriptDocument`,
//    `https://schemas.adobe.com/transcript/v1.0.0`, `additionalProperties: false`) ready
//    for direct `Import → Import Static Transcript` in Premiere Pro.
//  - Bounded token-trie `PronunciationDictionary` canonical spelling pass (O(W) worst case,
//    zero regex) preserving exact script casing, punctuation, and possessives.
//
//  All types and helpers are explicitly `nonisolated` + `Sendable` for Swift 6 strict
//  concurrency under `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor` on iOS/test targets.
//

import Foundation
#if canImport(CryptoKit)
import CryptoKit
#endif

// MARK: - Export Mode & Configuration

nonisolated enum TranscriptExportMode: String, Codable, Equatable, Hashable, Sendable {
    case cleanPass = "clean_pass"
    case fullTake = "full_take"

    var cleanPassOnly: Bool {
        self == .cleanPass
    }
}

nonisolated struct TranscriptExportOptions: Equatable, Sendable {
    static let defaultPauseBreakSeconds: Double = 0.9
    static let defaultMaxSegmentDurationSeconds: Double = 15.0
    static let defaultMaxWordsPerSegment: Int = 40
    static let defaultSpeakerName: String = "Speaker 1"
    static let defaultAudioProvenance: String = "human_recording"
    static let defaultTimingProvenance: String = "smart_follow_word_aligned"
    static let pauseBreakRange: ClosedRange<Double> = 0.1...30.0
    static let maxSegmentDurationRange: ClosedRange<Double> = 1.0...300.0
    static let maxWordsPerSegmentRange: ClosedRange<Int> = 1...500

    static let `default` = TranscriptExportOptions()

    let mode: TranscriptExportMode
    /// Fallback BCP-47 locale used ONLY when `record.localeIdentifier` is `nil`.
    let fallbackLocaleIdentifier: String?
    /// Explicit BCP-47 locale override taking precedence over `record.localeIdentifier`.
    let localeIdentifierOverride: String?
    let defaultSpeaker: String
    let pauseBreakSeconds: Double
    let maxSegmentDurationSeconds: Double
    let maxWordsPerSegment: Int
    let pronunciationDictionary: PronunciationDictionary?
    let prettyPrinted: Bool
    let audioProvenance: String
    let timingProvenance: String

    init(
        mode: TranscriptExportMode = .cleanPass,
        fallbackLocaleIdentifier: String? = nil,
        localeIdentifierOverride: String? = nil,
        defaultSpeaker: String = Self.defaultSpeakerName,
        pauseBreakSeconds: Double = Self.defaultPauseBreakSeconds,
        maxSegmentDurationSeconds: Double = Self.defaultMaxSegmentDurationSeconds,
        maxWordsPerSegment: Int = Self.defaultMaxWordsPerSegment,
        pronunciationDictionary: PronunciationDictionary? = nil,
        prettyPrinted: Bool = true,
        audioProvenance: String = Self.defaultAudioProvenance,
        timingProvenance: String = Self.defaultTimingProvenance
    ) {
        self.mode = mode
        self.fallbackLocaleIdentifier = ScriptLanguageVariants.normalizeLocaleIdentifier(fallbackLocaleIdentifier)
        self.localeIdentifierOverride = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifierOverride)
        let cleanSpeaker = TranscriptJSONExporter.sanitizeMetadataText(defaultSpeaker, maxLength: 80)
        self.defaultSpeaker = cleanSpeaker.isEmpty ? Self.defaultSpeakerName : cleanSpeaker
        self.pauseBreakSeconds = pauseBreakSeconds.isFinite
            ? min(max(pauseBreakSeconds, Self.pauseBreakRange.lowerBound), Self.pauseBreakRange.upperBound)
            : Self.defaultPauseBreakSeconds
        self.maxSegmentDurationSeconds = maxSegmentDurationSeconds.isFinite
            ? min(max(maxSegmentDurationSeconds, Self.maxSegmentDurationRange.lowerBound), Self.maxSegmentDurationRange.upperBound)
            : Self.defaultMaxSegmentDurationSeconds
        self.maxWordsPerSegment = min(max(maxWordsPerSegment, Self.maxWordsPerSegmentRange.lowerBound), Self.maxWordsPerSegmentRange.upperBound)
        self.pronunciationDictionary = pronunciationDictionary
        self.prettyPrinted = prettyPrinted
        let cleanAudioProv = TranscriptJSONExporter.sanitizeMetadataText(audioProvenance, maxLength: 120)
        self.audioProvenance = cleanAudioProv.isEmpty ? Self.defaultAudioProvenance : cleanAudioProv
        let cleanTimingProv = TranscriptJSONExporter.sanitizeMetadataText(timingProvenance, maxLength: 120)
        self.timingProvenance = cleanTimingProv.isEmpty ? Self.defaultTimingProvenance : cleanTimingProv
    }

    /// Returns a copy with `mode` replaced while preserving all other caller options.
    func withMode(_ newMode: TranscriptExportMode) -> TranscriptExportOptions {
        TranscriptExportOptions(
            mode: newMode,
            fallbackLocaleIdentifier: fallbackLocaleIdentifier,
            localeIdentifierOverride: localeIdentifierOverride,
            defaultSpeaker: defaultSpeaker,
            pauseBreakSeconds: pauseBreakSeconds,
            maxSegmentDurationSeconds: maxSegmentDurationSeconds,
            maxWordsPerSegment: maxWordsPerSegment,
            pronunciationDictionary: pronunciationDictionary,
            prettyPrinted: prettyPrinted,
            audioProvenance: audioProvenance,
            timingProvenance: timingProvenance
        )
    }
}

// MARK: - WhisperX-Compatible Word-Aligned Transcript Document (#59)

nonisolated struct WordAlignedTranscriptDocument: Codable, Equatable, Sendable {
    static let currentSchemaVersion = "1.0"
    static let formatIdentifier = "dante-word-transcript"

    nonisolated struct Speaker: Codable, Equatable, Hashable, Sendable {
        let id: String
        let name: String
    }

    nonisolated struct Word: Codable, Equatable, Hashable, Sendable {
        let word: String
        let start: Double
        let end: Double
        let startMs: Int
        let endMs: Int
        let confidence: Double
        let score: Double
        let passIndex: Int
        let wordIndex: Int
        let eos: Bool
    }

    nonisolated struct Segment: Codable, Equatable, Sendable {
        let id: Int
        let speaker: String
        let speakerId: String
        let start: Double
        let end: Double
        let startMs: Int
        let endMs: Int
        let durationMs: Int
        let passIndex: Int
        let text: String
        let words: [Word]
    }

    let schemaVersion: String
    let format: String
    let mode: TranscriptExportMode
    let scriptTitle: String
    let language: String
    let createdAt: Date
    let duration: Double
    let durationMs: Int
    let wordCount: Int
    let audioProvenance: String
    let timingProvenance: String
    let speakers: [Speaker]
    let segments: [Segment]
    let markers: [TakeMarker]
}

// MARK: - Strict Adobe Premiere Pro Static Transcript Document (v1.0.0)

/// Strictly conforms to Adobe's official Premiere Pro Audio Transcript Format Specification v1.0.0
/// (`https://schemas.adobe.com/transcript/v1.0.0`, `"additionalProperties": false` on every object).
nonisolated struct PremiereTranscriptDocument: Codable, Equatable, Sendable {
    nonisolated struct Speaker: Codable, Equatable, Hashable, Sendable {
        let id: String
        let name: String
    }

    nonisolated struct Word: Codable, Equatable, Hashable, Sendable {
        let confidence: Double
        let duration: Double
        let eos: Bool
        let start: Double
        let tags: [String]
        let text: String
        let type: String
    }

    nonisolated struct Segment: Codable, Equatable, Sendable {
        let duration: Double
        let language: String
        let speaker: String
        let start: Double
        let words: [Word]
    }

    let language: String
    let segments: [Segment]
    let speakers: [Speaker]
}

// MARK: - Adobe Premiere Pro v1.0.0 LanguageCode Mapper

nonisolated enum PremiereLanguageCodeMapper {
    static let unknownCode = "??-??"

    /// Exact 30-code allowlist verified against `AdobeDocs/uxp-premiere-pro-samples` `transcript_format_spec.json` v1.0.0.
    static let supportedCodes: Set<String> = [
        "en-us", "en-gb", "zh-hk", "cmn-hans", "cmn-hant", "es-es", "de-de",
        "fr-fr", "ja-jp", "pt-pt", "pt-br", "ko-kr", "it-it", "ru-ru", "hi-in",
        "nb-no", "sv-se", "nl-nl", "da-dk", "id-id", "th-th", "vi-vn", "ms-my",
        "tr-tr", "pl-pl", "fil-ph", "te-in", "ml-in", "pa-in", "??-??"
    ]

    private static let primaryFallbackMap: [String: String] = [
        "en": "en-us",
        "es": "es-es",
        "de": "de-de",
        "fr": "fr-fr",
        "ja": "ja-jp",
        "pt": "pt-br",
        "ko": "ko-kr",
        "it": "it-it",
        "ru": "ru-ru",
        "hi": "hi-in",
        "nb": "nb-no",
        "no": "nb-no",
        "sv": "sv-se",
        "nl": "nl-nl",
        "da": "da-dk",
        "id": "id-id",
        "th": "th-th",
        "vi": "vi-vn",
        "ms": "ms-my",
        "tr": "tr-tr",
        "pl": "pl-pl",
        "fil": "fil-ph",
        "tl": "fil-ph",
        "te": "te-in",
        "ml": "ml-in",
        "pa": "pa-in",
    ]

    /// Maps any BCP-47 locale string onto Adobe's strict 30-code lowercase `LanguageCode` enum.
    static func map(_ rawLocale: String?) -> String {
        guard let normalized = ScriptLanguageVariants.normalizeLocaleIdentifier(rawLocale) else {
            return unknownCode
        }
        let lower = normalized.lowercased()
        if supportedCodes.contains(lower) {
            return lower
        }

        let subtags = lower.split(separator: "-").map(String.init)
        guard let primary = subtags.first else {
            return unknownCode
        }
        // Only inspect script/region subtags before any 1-character BCP-47 extension/private-use singleton (e.g. `u`, `t`, `x`).
        let coreSubtags = Array(subtags.dropFirst().prefix { $0.count > 1 })

        // Exact primary-region shortcut (e.g. `en-GB` -> `en-gb`, `pt-PT` -> `pt-pt`)
        if let second = coreSubtags.first {
            let twoPart = "\(primary)-\(second)"
            if supportedCodes.contains(twoPart) {
                return twoPart
            }
        }

        // Chinese & Cantonese script/region mapping
        if primary == "zh" || primary == "cmn" || primary == "yue" {
            if coreSubtags.contains("hk") || primary == "yue" {
                return "zh-hk"
            }
            if coreSubtags.contains("hant") || coreSubtags.contains("tw") || coreSubtags.contains("mo") {
                return "cmn-hant"
            }
            return "cmn-hans"
        }

        // English UK vs US
        if primary == "en" {
            return coreSubtags.contains("gb") ? "en-gb" : "en-us"
        }

        // Portuguese Portugal vs Brazil
        if primary == "pt" {
            return coreSubtags.contains("pt") ? "pt-pt" : "pt-br"
        }

        return primaryFallbackMap[primary] ?? unknownCode
    }
}

// MARK: - Word-Aligned Transcript JSON Exporter

nonisolated enum TranscriptJSONExporter {
    static let maxExportSeconds: Double = 86_400.0 * 365.0
    private static let minSafeEpochSeconds: Double = -62_135_596_800.0 // 0001-01-01T00:00:00Z
    private static let maxSafeEpochSeconds: Double = 253_402_300_799.0 // 9999-12-31T23:59:59Z
    private static let maxCombiningMarksPerBase: Int = 4

    // MARK: - Internal Pipeline Models

    private nonisolated struct PreparedWord: Sendable {
        var text: String
        let startSeconds: Double
        let startMs: Int
        let endMs: Int
        let confidence: Double
        let passIndex: Int
        let wordIndex: Int
        let speaker: String
        let originalIndex: Int
    }

    private nonisolated struct ResolvedSpeaker: Sendable {
        let id: String
        let name: String
    }

    private nonisolated struct BuiltSegment: Sendable {
        let id: Int
        let speaker: ResolvedSpeaker
        let startMs: Int
        let endMs: Int
        let passIndex: Int
        let text: String
        let words: [PreparedWord]
    }

    private nonisolated struct BuiltTranscript: Sendable {
        let languageBCP47: String
        let scriptTitle: String
        let createdAt: Date
        let durationMs: Int
        let wordCount: Int
        let speakers: [ResolvedSpeaker]
        let segments: [BuiltSegment]
        let markers: [TakeMarker]
    }

    // MARK: - Public Builders & Serializers

    static func buildWordAlignedDocument(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) -> WordAlignedTranscriptDocument {
        let built = buildTranscript(from: record, options: options)
        let speakers = built.speakers.map {
            WordAlignedTranscriptDocument.Speaker(id: $0.id, name: $0.name)
        }
        let segments = built.segments.map { seg in
            let words = seg.words.map { w in
                WordAlignedTranscriptDocument.Word(
                    word: w.text,
                    start: secondsFromMs(w.startMs),
                    end: secondsFromMs(w.endMs),
                    startMs: w.startMs,
                    endMs: w.endMs,
                    confidence: w.confidence,
                    score: w.confidence,
                    passIndex: w.passIndex,
                    wordIndex: w.wordIndex,
                    eos: isEndOfSentence(w.text)
                )
            }
            return WordAlignedTranscriptDocument.Segment(
                id: seg.id,
                speaker: seg.speaker.name,
                speakerId: seg.speaker.id,
                start: secondsFromMs(seg.startMs),
                end: secondsFromMs(seg.endMs),
                startMs: seg.startMs,
                endMs: seg.endMs,
                durationMs: max(0, seg.endMs - seg.startMs),
                passIndex: seg.passIndex,
                text: seg.text,
                words: words
            )
        }

        return WordAlignedTranscriptDocument(
            schemaVersion: WordAlignedTranscriptDocument.currentSchemaVersion,
            format: WordAlignedTranscriptDocument.formatIdentifier,
            mode: options.mode,
            scriptTitle: built.scriptTitle,
            language: built.languageBCP47,
            createdAt: built.createdAt,
            duration: secondsFromMs(built.durationMs),
            durationMs: built.durationMs,
            wordCount: built.wordCount,
            audioProvenance: options.audioProvenance,
            timingProvenance: options.timingProvenance,
            speakers: speakers,
            segments: segments,
            markers: built.markers
        )
    }

    static func buildPremiereDocument(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) -> PremiereTranscriptDocument {
        let built = buildTranscript(from: record, options: options)
        let premiereLang = PremiereLanguageCodeMapper.map(built.languageBCP47)

        let speakers: [PremiereTranscriptDocument.Speaker]
        if built.speakers.isEmpty {
            let fallbackName = options.defaultSpeaker
            speakers = [
                PremiereTranscriptDocument.Speaker(
                    id: deterministicSpeakerUUID(forNormalizedKey: fallbackName.lowercased()),
                    name: fallbackName
                )
            ]
        } else {
            speakers = built.speakers.map {
                PremiereTranscriptDocument.Speaker(id: $0.id, name: $0.name)
            }
        }

        // Clamp overlapping spans unconditionally so Premiere Pro never ingests overlapping segments/words.
        var premiereSegments: [PremiereTranscriptDocument.Segment] = []
        premiereSegments.reserveCapacity(built.segments.count)

        for segIdx in built.segments.indices {
            let seg = built.segments[segIdx]
            let nextSegStartMs: Int? = (segIdx + 1 < built.segments.count)
                ? built.segments[segIdx + 1].startMs
                : nil

            var premiereWords: [PremiereTranscriptDocument.Word] = []
            premiereWords.reserveCapacity(seg.words.count)
            var clampedSegEndMs = seg.startMs

            for wordIdx in seg.words.indices {
                let w = seg.words[wordIdx]
                var effectiveEndMs = w.endMs
                if wordIdx + 1 < seg.words.count {
                    let nextWordStartMs = seg.words[wordIdx + 1].startMs
                    if effectiveEndMs > nextWordStartMs {
                        effectiveEndMs = max(w.startMs, nextWordStartMs)
                    }
                } else if let nextSegStartMs, effectiveEndMs > nextSegStartMs {
                    effectiveEndMs = max(w.startMs, nextSegStartMs)
                }
                clampedSegEndMs = max(clampedSegEndMs, effectiveEndMs)
                premiereWords.append(
                    PremiereTranscriptDocument.Word(
                        confidence: w.confidence,
                        duration: durationSeconds(startMs: w.startMs, endMs: effectiveEndMs),
                        eos: isEndOfSentence(w.text),
                        start: secondsFromMs(w.startMs),
                        tags: [],
                        text: w.text,
                        type: isSpokenWordToken(w.text) ? "word" : "punctuation"
                    )
                )
            }

            if let nextSegStartMs, clampedSegEndMs > nextSegStartMs {
                clampedSegEndMs = max(seg.startMs, nextSegStartMs)
            }

            premiereSegments.append(
                PremiereTranscriptDocument.Segment(
                    duration: durationSeconds(startMs: seg.startMs, endMs: clampedSegEndMs),
                    language: premiereLang,
                    speaker: seg.speaker.id,
                    start: secondsFromMs(seg.startMs),
                    words: premiereWords
                )
            )
        }

        return PremiereTranscriptDocument(
            language: premiereLang,
            segments: premiereSegments,
            speakers: speakers
        )
    }

    static func exportWordAlignedJSONData(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) throws -> Data {
        let doc = buildWordAlignedDocument(from: record, options: options)
        return try makeEncoder(prettyPrinted: options.prettyPrinted).encode(doc)
    }

    static func exportWordAlignedJSON(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) -> String {
        String(decoding: renderWordAlignedUTF8Data(from: record, options: options), as: UTF8.self)
    }

    static func exportPremiereProJSONData(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) throws -> Data {
        let doc = buildPremiereDocument(from: record, options: options)
        return try makeEncoder(prettyPrinted: options.prettyPrinted).encode(doc)
    }

    static func exportPremiereProJSON(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) -> String {
        String(decoding: renderPremiereProUTF8Data(from: record, options: options), as: UTF8.self)
    }

    /// Direct UTF-8 `Data` serializer used by `TakeExportFormat.renderData` to avoid `Data -> String -> Data` copies.
    static func renderWordAlignedUTF8Data(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) -> Data {
        if var data = try? exportWordAlignedJSONData(from: record, options: options) {
            data.append(0x0A)
            return data
        }
        return Data(minimalWordAlignedFallbackJSON(mode: options.mode).utf8)
    }

    /// Direct UTF-8 `Data` serializer for Premiere Pro v1.0.0 Static Transcript JSON.
    static func renderPremiereProUTF8Data(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions = .default
    ) -> Data {
        if var data = try? exportPremiereProJSONData(from: record, options: options) {
            data.append(0x0A)
            return data
        }
        return Data(minimalPremiereFallbackJSON(defaultSpeaker: options.defaultSpeaker).utf8)
    }

    static func makeEncoder(prettyPrinted: Bool = true) -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if prettyPrinted {
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        } else {
            encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        }
        return encoder
    }

    static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }

    // MARK: - Core Pipeline

    private static func buildTranscript(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions
    ) -> BuiltTranscript {
        let languageBCP47 = resolveLocaleIdentifier(record: record, options: options)
        let cleanTitle = sanitizeMetadataText(record.scriptTitle, maxLength: 200)
        let scriptTitle = cleanTitle.isEmpty ? "Untitled Take" : cleanTitle
        let createdAt = quantizeCreatedAt(record.createdAt)
        let markers = sanitizeMarkers(record.markers)

        var resolvedWords = prepareAndResolveWords(from: record, options: options)

        if let dictionary = options.pronunciationDictionary, !resolvedWords.isEmpty {
            let entries = dictionary.resolvedEntries(for: record.scriptID, localeIdentifier: languageBCP47)
            if !entries.isEmpty {
                applyCanonicalDictionarySpelling(
                    to: &resolvedWords,
                    entries: entries,
                    cleanPassOnly: options.mode.cleanPassOnly,
                    pauseBreakMs: quantizeMs(options.pauseBreakSeconds)
                )
            }
        }

        // Unified speaker deduplication + deterministic UUID v4 assignment (same lowercased key).
        var speakerIndexByKey: [String: Int] = [:]
        var speakers: [ResolvedSpeaker] = []
        func resolvedSpeaker(for rawName: String) -> ResolvedSpeaker {
            let key = rawName.lowercased()
            if let existingIdx = speakerIndexByKey[key] {
                return speakers[existingIdx]
            }
            let speaker = ResolvedSpeaker(
                id: deterministicSpeakerUUID(forNormalizedKey: key),
                name: rawName
            )
            speakerIndexByKey[key] = speakers.count
            speakers.append(speaker)
            return speaker
        }

        // Segment grouping: speaker change, full-take pass change, pause gap, sentence boundary, or length cap.
        let pauseBreakMs = quantizeMs(options.pauseBreakSeconds)
        let maxSegDurationMs = quantizeMs(options.maxSegmentDurationSeconds)
        let maxWordsPerSeg = options.maxWordsPerSegment

        var segments: [BuiltSegment] = []
        var bucket: [PreparedWord] = []
        var bucketSpeaker: ResolvedSpeaker? = nil
        var bucketMaxEndMs = 0

        func flushBucket() {
            guard let first = bucket.first, let last = bucket.last, let speaker = bucketSpeaker else {
                bucket.removeAll(keepingCapacity: true)
                bucketSpeaker = nil
                bucketMaxEndMs = 0
                return
            }
            let segStartMs = first.startMs
            let segEndMs = max(segStartMs, bucketMaxEndMs)
            let joined = CaptionWrapPolicy.joinTokens(bucket.map(\.text))
            segments.append(
                BuiltSegment(
                    id: segments.count,
                    speaker: speaker,
                    startMs: segStartMs,
                    endMs: segEndMs,
                    passIndex: last.passIndex,
                    text: joined,
                    words: bucket
                )
            )
            bucket.removeAll(keepingCapacity: true)
            bucketSpeaker = nil
            bucketMaxEndMs = 0
        }

        var maxWordEndMs = 0
        for word in resolvedWords {
            maxWordEndMs = max(maxWordEndMs, word.endMs)
            let wordSpeaker = resolvedSpeaker(for: word.speaker)

            if let first = bucket.first, let previous = bucket.last, let activeSpeaker = bucketSpeaker {
                let speakerChanged = activeSpeaker.id != wordSpeaker.id
                let passChangedInFullTake = !options.mode.cleanPassOnly && word.passIndex != previous.passIndex
                let pauseExceeded = (word.startMs - bucketMaxEndMs) >= pauseBreakMs
                let previousEndedSentence = isEndOfSentence(previous.text)
                let wordCountExceeded = bucket.count >= maxWordsPerSeg
                let projectedDurationMs = max(bucketMaxEndMs, word.endMs) - first.startMs
                let durationExceeded = projectedDurationMs > maxSegDurationMs

                if speakerChanged
                    || passChangedInFullTake
                    || pauseExceeded
                    || previousEndedSentence
                    || wordCountExceeded
                    || durationExceeded {
                    flushBucket()
                }
            }

            if bucketSpeaker == nil {
                bucketSpeaker = wordSpeaker
                bucketMaxEndMs = word.endMs
            } else {
                bucketMaxEndMs = max(bucketMaxEndMs, word.endMs)
            }
            bucket.append(word)
        }
        flushBucket()

        let safeRecordDurationMs = record.durationSeconds.isFinite ? quantizeMs(record.durationSeconds) : 0
        let durationMs = max(safeRecordDurationMs, maxWordEndMs)

        return BuiltTranscript(
            languageBCP47: languageBCP47,
            scriptTitle: scriptTitle,
            createdAt: createdAt,
            durationMs: durationMs,
            wordCount: resolvedWords.count,
            speakers: speakers,
            segments: segments,
            markers: markers
        )
    }

    private static func resolveLocaleIdentifier(
        record: TakeTranscriptRecord,
        options: TranscriptExportOptions
    ) -> String {
        if let override = options.localeIdentifierOverride {
            return override
        }
        if let recorded = ScriptLanguageVariants.normalizeLocaleIdentifier(record.localeIdentifier) {
            return recorded
        }
        if let fallback = options.fallbackLocaleIdentifier {
            return fallback
        }
        return "en-US"
    }

    private static func prepareAndResolveWords(
        from record: TakeTranscriptRecord,
        options: TranscriptExportOptions
    ) -> [PreparedWord] {
        guard !record.wordTimings.isEmpty else { return [] }

        var sanitized: [PreparedWord] = []
        sanitized.reserveCapacity(record.wordTimings.count)

        for (idx, sample) in record.wordTimings.enumerated() {
            // Drop corrupt non-finite start timestamps so invalid passes never clobber valid earlier passes.
            guard sample.startSeconds.isFinite else { continue }
            let safeStart = min(max(0.0, sample.startSeconds), maxExportSeconds)
            let safeEnd: Double
            if sample.endSeconds.isFinite {
                safeEnd = min(max(safeStart, sample.endSeconds), maxExportSeconds)
            } else {
                safeEnd = safeStart
            }
            let wordText = sanitizeWordText(sample.text)
            guard !wordText.isEmpty else { continue }

            let startMs = quantizeMs(safeStart)
            let endMs = max(startMs, quantizeMs(safeEnd))
            let rawSpeaker = sample.speaker.map { sanitizeMetadataText($0, maxLength: 80) } ?? ""
            let effectiveSpeaker = rawSpeaker.isEmpty ? options.defaultSpeaker : rawSpeaker

            sanitized.append(
                PreparedWord(
                    text: wordText,
                    startSeconds: safeStart,
                    startMs: startMs,
                    endMs: endMs,
                    confidence: quantizeConfidence(sample.confidence),
                    passIndex: max(0, sample.passIndex),
                    wordIndex: max(0, sample.wordIndex),
                    speaker: effectiveSpeaker,
                    originalIndex: idx
                )
            )
        }

        guard !sanitized.isEmpty else { return [] }

        if options.mode.cleanPassOnly {
            var latestByWordIndex: [Int: PreparedWord] = [:]
            latestByWordIndex.reserveCapacity(sanitized.count)
            for item in sanitized {
                if let existing = latestByWordIndex[item.wordIndex] {
                    let winsPass = item.passIndex > existing.passIndex
                    let winsStart = item.passIndex == existing.passIndex && item.startSeconds > existing.startSeconds
                    let winsOrder = item.passIndex == existing.passIndex
                        && item.startSeconds == existing.startSeconds
                        && item.originalIndex >= existing.originalIndex
                    if winsPass || winsStart || winsOrder {
                        latestByWordIndex[item.wordIndex] = item
                    }
                } else {
                    latestByWordIndex[item.wordIndex] = item
                }
            }
            return latestByWordIndex.values.sorted { lhs, rhs in
                if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
                if lhs.wordIndex != rhs.wordIndex { return lhs.wordIndex < rhs.wordIndex }
                if lhs.passIndex != rhs.passIndex { return lhs.passIndex < rhs.passIndex }
                return lhs.originalIndex < rhs.originalIndex
            }
        } else {
            return sanitized.sorted { lhs, rhs in
                if lhs.startMs != rhs.startMs { return lhs.startMs < rhs.startMs }
                if lhs.passIndex != rhs.passIndex { return lhs.passIndex < rhs.passIndex }
                if lhs.wordIndex != rhs.wordIndex { return lhs.wordIndex < rhs.wordIndex }
                return lhs.originalIndex < rhs.originalIndex
            }
        }
    }

    // MARK: - Bounded Token-Trie Custom PronunciationDictionary Canonicalizer (O(W) Worst Case)

    private static let leadingWrapperChars: Set<Character> = Set("([{\"'“‘«（「『")
    private static let trailingWrapperChars: Set<Character> = Set(")]}\"'”’»,.!?;:—–…。，、！？）」』،؛؟")
    private static let clausePunctuationChars: Set<Character> = Set(",.;:!?。，、！？；：،؛؟")
    private static let maxActiveTrieBranches: Int = 8

    private nonisolated struct CanonicalTrieNode: Sendable {
        var children: [String: Int] = [:]
        var terminalTokens: [String]? = nil
        var terminalTermLength: Int = 0
    }

    private nonisolated struct DecomposedToken: Sendable {
        let lead: String
        let core: String
        let possessive: String
        let trail: String
    }

    private nonisolated struct ActiveTrieBranch: Sendable {
        let nodeIdx: Int
        let matched: [DecomposedToken]
    }

    private static func appendRightPeels(
        token: String,
        start: String.Index,
        into results: inout [(key: String, decomposed: DecomposedToken)]
    ) {
        let lead = String(token[..<start])
        var end = token.endIndex

        // Step through progressive right-edge wrapper peeling (e.g. `inc.),` -> `inc.)` -> `inc.` -> `inc`)
        while true {
            let core = String(token[start..<end])
            let trail = String(token[end..<token.endIndex])
            let lowerCore = core.lowercased()
            results.append((
                key: lowerCore,
                decomposed: DecomposedToken(lead: lead, core: core, possessive: "", trail: trail)
            ))

            // Case-insensitive possessive `'s` / `’s` fallback (requires >= 1 char before the 2-char suffix)
            if core.count >= 3, (lowerCore.hasSuffix("'s") || lowerCore.hasSuffix("’s")) {
                let baseEnd = core.index(core.endIndex, offsetBy: -2)
                let base = String(core[..<baseEnd])
                let poss = String(core[baseEnd...])
                results.append((
                    key: base.lowercased(),
                    decomposed: DecomposedToken(lead: lead, core: base, possessive: poss, trail: trail)
                ))
            }

            if end > start {
                let prev = token.index(before: end)
                if trailingWrapperChars.contains(token[prev]) {
                    end = prev
                    continue
                }
            }
            break
        }
    }

    /// Generates progressive outer-wrapper-peeled candidates (raw-first) so `.NET`, `Inc.`, `Yahoo!`,
    /// `Dante's`, `(G)I-DLE`, and `(NVIDIA's),` match cleanly without double-punctuation or false prose rewrites.
    private static func peelCandidates(for token: String) -> [(key: String, decomposed: DecomposedToken)] {
        guard !token.isEmpty else { return [] }
        var start = token.startIndex
        while start < token.endIndex, leadingWrapperChars.contains(token[start]) {
            start = token.index(after: start)
        }

        var results: [(key: String, decomposed: DecomposedToken)] = []
        // Raw-start peels first so canonical terms starting with wrapper chars (e.g. `(G)I-DLE`, `'N Sync`) match verbatim.
        if start > token.startIndex {
            appendRightPeels(token: token, start: token.startIndex, into: &results)
        }
        // Leading-wrapper-peeled candidates for ordinary wrapped tokens (e.g. `(NVIDIA's),`).
        if start < token.endIndex {
            appendRightPeels(token: token, start: start, into: &results)
        }
        return results
    }

    private static func hasUnownedClausePunctuation(_ trail: String) -> Bool {
        trail.contains(where: { clausePunctuationChars.contains($0) })
    }

    private nonisolated struct CanonicalCandidateSpan: Sendable {
        let startIdx: Int
        let tokenCount: Int
        let termLength: Int
        let replacements: [String]
    }

    private static func applyCanonicalDictionarySpelling(
        to words: inout [PreparedWord],
        entries: [PronunciationEntry],
        cleanPassOnly: Bool,
        pauseBreakMs: Int
    ) {
        // Build bounded token trie indexed by exact lowercased canonical term tokens (O(D) build, O(W) query).
        var nodes: [CanonicalTrieNode] = [CanonicalTrieNode()]
        nodes.reserveCapacity(min(entries.count * 2 + 1, 16_384))
        var maxDepth = 0

        for entry in entries {
            let splitTokens = PromptMarkupParser.splitWordsWithRanges(entry.term).map(\.word)
            guard !splitTokens.isEmpty,
                  splitTokens.count <= PronunciationEntryLimits.maxSplitTermTokens else {
                continue
            }
            // Re-sanitize every dictionary token so decoded/mutated entries can never bypass word sanitization.
            let rawTokens = splitTokens.map { sanitizeWordText($0) }
            guard rawTokens.allSatisfy({ !$0.isEmpty }) else {
                continue
            }
            var nodeIndex = 0
            for tok in rawTokens {
                let key = tok.lowercased()
                if let next = nodes[nodeIndex].children[key] {
                    nodeIndex = next
                } else {
                    let newIdx = nodes.count
                    nodes.append(CanonicalTrieNode())
                    nodes[nodeIndex].children[key] = newIdx
                    nodeIndex = newIdx
                }
            }
            // Entries arrive sorted longest-term-first with project-over-personal already resolved;
            // keep the first winning entry at any terminal node.
            if nodes[nodeIndex].terminalTokens == nil {
                nodes[nodeIndex].terminalTokens = rawTokens
                nodes[nodeIndex].terminalTermLength = rawTokens.reduce(0) { $0 + $1.count } + max(0, rawTokens.count - 1)
                maxDepth = max(maxDepth, rawTokens.count)
            }
        }

        guard maxDepth > 0 else { return }

        var candidates: [CanonicalCandidateSpan] = []
        let count = words.count

        for startIdx in 0..<count {
            let firstWord = words[startIdx]
            let firstPeels = peelCandidates(for: firstWord.text)
            guard !firstPeels.isEmpty else { continue }

            // Retain the best valid terminal per tokenCount starting at `startIdx` so global
            // longest-term-first selection can still fall back to shorter non-overlapping matches.
            var bestByTokenCount: [Int: CanonicalCandidateSpan] = [:]
            var branches: [ActiveTrieBranch] = []

            for firstPeel in firstPeels {
                guard let firstChild = nodes[0].children[firstPeel.key] else { continue }
                if let termTokens = nodes[firstChild].terminalTokens, termTokens.count == 1 {
                    let replacement = firstPeel.decomposed.lead + termTokens[0] + firstPeel.decomposed.possessive + firstPeel.decomposed.trail
                    let span = CanonicalCandidateSpan(
                        startIdx: startIdx,
                        tokenCount: 1,
                        termLength: nodes[firstChild].terminalTermLength,
                        replacements: [replacement]
                    )
                    if let existing = bestByTokenCount[1] {
                        if span.termLength > existing.termLength {
                            bestByTokenCount[1] = span
                        }
                    } else {
                        bestByTokenCount[1] = span
                    }
                }

                // Multi-word extension: block if first token carried unowned clause/sentence punctuation or possessive.
                if !nodes[firstChild].children.isEmpty,
                   firstPeel.decomposed.possessive.isEmpty,
                   !hasUnownedClausePunctuation(firstPeel.decomposed.trail),
                   branches.count < maxActiveTrieBranches {
                    branches.append(ActiveTrieBranch(nodeIdx: firstChild, matched: [firstPeel.decomposed]))
                }
            }

            var offset = 1
            while !branches.isEmpty && offset < maxDepth && (startIdx + offset) < count {
                let prevWord = words[startIdx + offset - 1]
                let nextWord = words[startIdx + offset]

                // Speaker barrier always applies; passIndex barrier applies in full-take mode;
                // pause barrier applies in clean-pass mode to prevent matching across distinct utterances.
                if nextWord.speaker.lowercased() != firstWord.speaker.lowercased() { break }
                if !cleanPassOnly && nextWord.passIndex != firstWord.passIndex { break }
                if cleanPassOnly && (nextWord.startMs - prevWord.endMs) >= pauseBreakMs { break }

                let nextPeels = peelCandidates(for: nextWord.text)
                var nextBranches: [ActiveTrieBranch] = []

                for branch in branches {
                    for peel in nextPeels where peel.decomposed.lead.isEmpty {
                        guard let childIdx = nodes[branch.nodeIdx].children[peel.key] else { continue }
                        var updated = branch.matched
                        updated.append(peel.decomposed)

                        if let termTokens = nodes[childIdx].terminalTokens,
                           termTokens.count == updated.count {
                            var replacements: [String] = []
                            replacements.reserveCapacity(termTokens.count)
                            for j in 0..<termTokens.count {
                                let d = updated[j]
                                replacements.append(d.lead + termTokens[j] + d.possessive + d.trail)
                            }
                            let span = CanonicalCandidateSpan(
                                startIdx: startIdx,
                                tokenCount: termTokens.count,
                                termLength: nodes[childIdx].terminalTermLength,
                                replacements: replacements
                            )
                            if let existing = bestByTokenCount[span.tokenCount] {
                                if span.termLength > existing.termLength {
                                    bestByTokenCount[span.tokenCount] = span
                                }
                            } else {
                                bestByTokenCount[span.tokenCount] = span
                            }
                        }

                        // Stop extending this branch if the interior token carried unowned clause punctuation or possessive.
                        if !nodes[childIdx].children.isEmpty,
                           peel.decomposed.possessive.isEmpty,
                           !hasUnownedClausePunctuation(peel.decomposed.trail),
                           nextBranches.count < maxActiveTrieBranches {
                            nextBranches.append(ActiveTrieBranch(nodeIdx: childIdx, matched: updated))
                        }
                    }
                }

                branches = nextBranches
                offset += 1
            }

            for span in bestByTokenCount.values {
                candidates.append(span)
            }
        }

        guard !candidates.isEmpty else { return }

        // Global longest-term-first non-overlapping selection (matches PronunciationDictionary.swift:791-817).
        candidates.sort { lhs, rhs in
            if lhs.tokenCount != rhs.tokenCount { return lhs.tokenCount > rhs.tokenCount }
            if lhs.termLength != rhs.termLength { return lhs.termLength > rhs.termLength }
            return lhs.startIdx < rhs.startIdx
        }

        var occupied = Array(repeating: false, count: count)
        for span in candidates {
            let endIdx = span.startIdx + span.tokenCount
            guard endIdx <= count else { continue }
            var overlaps = false
            for i in span.startIdx..<endIdx where occupied[i] {
                overlaps = true
                break
            }
            guard !overlaps else { continue }
            for j in 0..<span.tokenCount {
                occupied[span.startIdx + j] = true
                words[span.startIdx + j].text = span.replacements[j]
            }
        }
    }

    // MARK: - Regex-Free Sentence End & Token Classification

    private static let eosClosingWrappers: Set<Character> = Set("\"'”’)]}」』】）》»")
    private static let eosTerminators: Set<Character> = Set(".!?。！？．؟।…")
    private static let nonTerminalAbbreviations: Set<String> = [
        "dr.", "mr.", "mrs.", "ms.", "prof.", "sr.", "jr.", "st.",
        "vs.", "etc.", "e.g.", "i.e.", "fig.", "no.", "vol.",
        "inc.", "ltd.", "corp.", "co."
    ]

    /// Pure-Swift regex-free end-of-sentence detector exempting common titles & dotted acronyms (`Dr.`, `U.S.`).
    static func isEndOfSentence(_ token: String) -> Bool {
        guard !token.isEmpty else { return false }
        var end = token.endIndex
        while end > token.startIndex {
            let prev = token.index(before: end)
            if eosClosingWrappers.contains(token[prev]) {
                end = prev
            } else {
                break
            }
        }
        guard end > token.startIndex else { return false }
        let lastChar = token[token.index(before: end)]
        guard eosTerminators.contains(lastChar) else { return false }

        if lastChar == "." {
            var start = token.startIndex
            while start < end, leadingWrapperChars.contains(token[start]) {
                start = token.index(after: start)
            }
            let core = String(token[start..<end]).lowercased()
            if nonTerminalAbbreviations.contains(core) {
                return false
            }
            // Single-letter initial like "J."
            if core.count == 2, let first = core.first, first.isLetter {
                return false
            }
            // Multi-dot acronym like "u.s.", "ph.d.", "a.m."
            let parts = core.split(separator: ".", omittingEmptySubsequences: false)
            if parts.count >= 3, parts.last?.isEmpty == true {
                let inner = parts.dropLast()
                if inner.allSatisfy({ !$0.isEmpty && $0.count <= 3 && $0.allSatisfy(\.isLetter) }) {
                    return false
                }
            }
        }
        return true
    }

    private static func isSpokenWordToken(_ text: String) -> Bool {
        text.contains { $0.isLetter || $0.isNumber }
    }

    // MARK: - Text, Marker, Timestamp & Speaker Helpers

    private static func isStrippedControlOrSpoofingScalar(_ value: UInt32) -> Bool {
        if value < 0x20 || value == 0x7F || (0x80...0x9F).contains(value) { return true }
        if value == 0xFEFF || value == 0xFFFE || value == 0xFFFF { return true }
        if value == 0x061C || value == 0x200E || value == 0x200F { return true }
        if (0x202A...0x202E).contains(value) || (0x2066...0x2069).contains(value) { return true }
        return false
    }

    private static func isCombiningMark(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.properties.generalCategory {
        case .nonspacingMark, .spacingMark, .enclosingMark:
            return true
        default:
            return false
        }
    }

    /// Sanitizes word text preserving exact casing, punctuation, accents, CJK, RTL, and ZWNJ/ZWJ (`U+200C`/`U+200D`),
    /// while stripping C0/C1 controls, bidi spoofing overrides, and excessive combining-mark amplification.
    static func sanitizeWordText(_ raw: String, maxLength: Int = 256) -> String {
        guard !raw.isEmpty, maxLength > 0 else { return "" }
        let maxScalars = maxLength * 4
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength * 2))
        var combiningRun = 0

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D || v == 0x85 || v == 0x2028 || v == 0x2029 {
                continue
            }
            if isStrippedControlOrSpoofingScalar(v) {
                continue
            }
            if isCombiningMark(scalar) {
                if combiningRun >= maxCombiningMarksPerBase { continue }
                combiningRun += 1
            } else {
                combiningRun = 0
            }
            guard scalars.count < maxScalars else { break }
            scalars.append(scalar)
        }
        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxLength else { return cleaned }
        return String(cleaned.prefix(maxLength))
    }

    /// Sanitizes titles, speaker labels, and marker labels: flattens line breaks to single spaces,
    /// strips C0/C1 controls and bidi spoofing scalars, preserves ZWNJ/ZWJ, and bounds length.
    static func sanitizeMetadataText(_ raw: String, maxLength: Int = 200) -> String {
        guard !raw.isEmpty, maxLength > 0 else { return "" }
        let maxScalars = maxLength * 4
        var scalars = String.UnicodeScalarView()
        scalars.reserveCapacity(min(raw.unicodeScalars.count, maxLength * 2))
        var pendingSpace = false
        var combiningRun = 0

        for scalar in raw.unicodeScalars {
            let v = scalar.value
            if v == 0x09 || v == 0x0A || v == 0x0D || v == 0x85 || v == 0x2028 || v == 0x2029 {
                pendingSpace = !scalars.isEmpty
                combiningRun = 0
                continue
            }
            if isStrippedControlOrSpoofingScalar(v) {
                continue
            }
            if scalar.properties.isWhitespace {
                pendingSpace = !scalars.isEmpty
                combiningRun = 0
                continue
            }
            if pendingSpace {
                guard scalars.count < maxScalars else { break }
                scalars.append(" ")
                pendingSpace = false
            }
            if isCombiningMark(scalar) {
                if combiningRun >= maxCombiningMarksPerBase { continue }
                combiningRun += 1
            } else {
                combiningRun = 0
            }
            guard scalars.count < maxScalars else { break }
            scalars.append(scalar)
        }

        let cleaned = String(scalars).trimmingCharacters(in: .whitespacesAndNewlines)
        guard cleaned.count > maxLength else { return cleaned }
        return String(cleaned.prefix(maxLength)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func sanitizeMarkers(_ markers: [TakeMarker]) -> [TakeMarker] {
        guard !markers.isEmpty else { return [] }
        var cleaned: [(ms: Int, marker: TakeMarker)] = []
        cleaned.reserveCapacity(markers.count)

        for marker in markers {
            guard marker.timestampSeconds.isFinite else { continue }
            let ms = quantizeMs(marker.timestampSeconds)
            let safeLabel = sanitizeMetadataText(marker.label, maxLength: 200)
            let finalLabel = safeLabel.isEmpty ? marker.kind.displayLabel : safeLabel
            cleaned.append((
                ms: ms,
                marker: TakeMarker(
                    id: marker.id,
                    kind: marker.kind,
                    timestampSeconds: secondsFromMs(ms),
                    label: finalLabel,
                    wordIndex: max(0, marker.wordIndex)
                )
            ))
        }

        cleaned.sort { lhs, rhs in
            if lhs.ms != rhs.ms { return lhs.ms < rhs.ms }
            if lhs.marker.wordIndex != rhs.marker.wordIndex { return lhs.marker.wordIndex < rhs.marker.wordIndex }
            return lhs.marker.id.uuidString < rhs.marker.id.uuidString
        }
        return cleaned.map(\.marker)
    }

    private static func quantizeMs(_ seconds: Double) -> Int {
        guard seconds.isFinite else { return 0 }
        let clamped = min(max(0.0, seconds), maxExportSeconds)
        return max(0, Int((clamped * 1000.0).rounded()))
    }

    private static func secondsFromMs(_ ms: Int) -> Double {
        Double(max(0, ms)) / 1000.0
    }

    private static func durationSeconds(startMs: Int, endMs: Int) -> Double {
        Double(max(0, endMs - startMs)) / 1000.0
    }

    private static func quantizeConfidence(_ raw: Double?) -> Double {
        guard let raw, raw.isFinite else { return 1.0 }
        let clamped = min(1.0, max(0.0, raw))
        return Double(Int((clamped * 1000.0).rounded())) / 1000.0
    }

    private static func quantizeCreatedAt(_ date: Date) -> Date {
        let epoch = date.timeIntervalSince1970
        guard epoch.isFinite else { return Date(timeIntervalSince1970: 0) }
        let clamped = min(max(minSafeEpochSeconds, epoch), maxSafeEpochSeconds)
        return Date(timeIntervalSince1970: floor(clamped))
    }

    /// Generates a deterministic lowercase RFC 4122 UUID v4 string from a canonical lowercased speaker key.
    static func deterministicSpeakerUUID(forNormalizedKey key: String) -> String {
        var bytes: [UInt8]
        #if canImport(CryptoKit)
        let digest = SHA256.hash(data: Data("dante.speaker.v1:\(key)".utf8))
        bytes = Array(digest.prefix(16))
        #else
        var h1: UInt64 = 14_695_981_039_346_656_037
        var h2: UInt64 = 10_995_116_282_110_000_003
        for b in Data("dante.speaker.v1:\(key)".utf8) {
            h1 ^= UInt64(b)
            h1 = h1 &* 1_099_511_628_211
            h2 ^= UInt64(b ^ 0x5A)
            h2 = h2 &* 1_099_511_628_211
        }
        bytes = Array(repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8(truncatingIfNeeded: h1 >> ((7 - i) * 8))
            bytes[8 + i] = UInt8(truncatingIfNeeded: h2 >> ((7 - i) * 8))
        }
        #endif

        // Set RFC 4122 version 4 (`0100xxxx`) and variant 1 (`10xxxxxx`)
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80

        return String(
            format: "%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x",
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5],
            bytes[6], bytes[7],
            bytes[8], bytes[9],
            bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        )
    }

    private static func minimalWordAlignedFallbackJSON(mode: TranscriptExportMode) -> String {
        """
        {"audioProvenance":"human_recording","createdAt":"1970-01-01T00:00:00Z","duration":0,"durationMs":0,"format":"dante-word-transcript","language":"en-US","markers":[],"mode":"\(mode.rawValue)","schemaVersion":"1.0","scriptTitle":"Untitled Take","segments":[],"speakers":[],"timingProvenance":"smart_follow_word_aligned","wordCount":0}
        """ + "\n"
    }

    private static func minimalPremiereFallbackJSON(defaultSpeaker: String) -> String {
        let id = deterministicSpeakerUUID(forNormalizedKey: defaultSpeaker.lowercased())
        let escapedName = defaultSpeaker
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return """
        {"language":"??-??","segments":[],"speakers":[{"id":"\(id)","name":"\(escapedName)"}]}
        """ + "\n"
    }
}

//
//  SpeakerScriptParser.swift
//  Dante for Creators
//
//  Multi-speaker script role parser, voice assignment models, and prepared-question
//  list importer (`#102`, extends `#46`):
//  - Parses speaker role labels (`HOST:`, `GUEST:`, `CO-HOST:`, `INTERVIEWER:`, etc.)
//    strictly at RAW line starts prior to whitespace collapse.
//  - Gated by opt-in multi-speaker mode / `speakerVoiceAssignments` so single-speaker scripts
//    and `benchmarks/speech-tracking` fixtures remain 100% untouched.
//  - Imports prepared interview/podcast Q&A question lists from plain text, Markdown, or JSON.
//

import Foundation

nonisolated enum SpeakerVoiceAssignment: Codable, Equatable, Sendable {
    case humanRole
    case syntheticStockVoice(voiceID: String, displayName: String)

    var isHuman: Bool {
        if case .humanRole = self { return true }
        return false
    }

    /// Honest UI pill label ("Stock Voice · <Name> (Synthetic)" vs "Human Speaker").
    var accessibleBadgeLabel: String {
        switch self {
        case .humanRole:
            return "Human Speaker"
        case .syntheticStockVoice(_, let displayName):
            return "Stock Voice · \(displayName) (Synthetic)"
        }
    }
}

nonisolated struct SpeakerScriptTurn: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let pageIndex: Int
    let speakerRole: String
    let spokenText: String
    let rawLineUTF16Location: Int
    let rawLineUTF16Length: Int
    let isAudioDescription: Bool

    var rawLineUTF16Range: NSRange {
        NSRange(location: rawLineUTF16Location, length: rawLineUTF16Length)
    }
}

nonisolated struct PreparedQuestionItem: Identifiable, Equatable, Codable, Sendable {
    let id: UUID
    let speakerRole: String
    let questionText: String
    let notes: String?

    init(
        id: UUID = UUID(),
        speakerRole: String = "INTERVIEWER",
        questionText: String,
        notes: String? = nil
    ) {
        self.id = id
        self.speakerRole = speakerRole.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        self.questionText = questionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanedNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.notes = (cleanedNotes?.isEmpty == false) ? cleanedNotes : nil
    }
}

nonisolated enum SpeakerScriptParser {
    /// Standard uppercase speaker role prefix at raw line start (`HOST:`, `GUEST:`, `CO-HOST:`, `INTERVIEWER:`, etc.).
    private static let lineStartRoleRegex = try? NSRegularExpression(
        pattern: "^[ \\t]*([A-Z][A-Z0-9 _-]{1,23})[ \\t]*:[ \\t]*(.*)$",
        options: []
    )

    /// User-authored Audio Description bracket cue (`[AD: ...]` for `#105`).
    private static let audioDescriptionRegex = try? NSRegularExpression(
        pattern: "\\[\\s*AD\\s*:\\s*([^\\]]+)\\]",
        options: [.caseInsensitive]
    )

    /// Matches a line whose ENTIRE trimmed content is a single `[AD: ...]` cue.
    private static let standaloneADLineRegex = try? NSRegularExpression(
        pattern: "^\\[\\s*AD\\s*:\\s*([^\\]]+)\\]$",
        options: [.caseInsensitive]
    )

    /// Parses multi-speaker turns strictly from raw line starts when multi-speaker mode is active
    /// (either `forceMultiSpeaker == true` or `configuredRoles` is non-empty).
    static func parseTurns(
        pages: [String],
        configuredRoles: Set<String> = [],
        forceMultiSpeaker: Bool = false
    ) -> [SpeakerScriptTurn] {
        let normalizedConfigured = Set(configuredRoles.map { normalizeRoleName($0) }.filter { !$0.isEmpty })
        let defaultRoles: Set<String> = ["HOST", "GUEST", "CO-HOST", "INTERVIEWER", "NARRATOR", "PRODUCER"]
        let allowedRoles = normalizedConfigured.isEmpty ? defaultRoles : normalizedConfigured.union(defaultRoles)

        guard forceMultiSpeaker || !normalizedConfigured.isEmpty else {
            return []
        }

        var turns: [SpeakerScriptTurn] = []
        var activeRole = "HOST"

        for (pageIdx, rawPage) in pages.enumerated() {
            var lineOffset = 0
            let lines = rawPage.components(separatedBy: "\n")

            for (lineIdx, rawLine) in lines.enumerated() {
                let lineLengthUTF16 = (rawLine as NSString).length
                defer { lineOffset += lineLengthUTF16 + 1 }

                let trimmedLine = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmedLine.isEmpty else { continue }

                // Standalone `[AD: ...]` line ONLY (never dropping spoken text on mixed lines)
                let nsTrimmed = trimmedLine as NSString
                if let adMatch = standaloneADLineRegex?.firstMatch(
                    in: trimmedLine,
                    options: [],
                    range: NSRange(location: 0, length: nsTrimmed.length)
                ), adMatch.numberOfRanges >= 2 {
                    let adText = nsTrimmed.substring(with: adMatch.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !adText.isEmpty {
                        turns.append(SpeakerScriptTurn(
                            id: "p\(pageIdx)-l\(lineIdx)-ad0",
                            pageIndex: pageIdx,
                            speakerRole: "AD",
                            spokenText: adText,
                            rawLineUTF16Location: lineOffset,
                            rawLineUTF16Length: lineLengthUTF16,
                            isAudioDescription: true
                        ))
                        continue
                    }
                }

                let nsLine = rawLine as NSString
                let fullRange = NSRange(location: 0, length: nsLine.length)
                if let match = lineStartRoleRegex?.firstMatch(in: rawLine, options: [], range: fullRange),
                   match.numberOfRanges >= 3 {
                    let candidateRole = normalizeRoleName(nsLine.substring(with: match.range(at: 1)))
                    let bodyText = nsLine.substring(with: match.range(at: 2)).trimmingCharacters(in: .whitespacesAndNewlines)
                    // When configuredRoles are explicitly provided, only match configured + default roles
                    // so notes like `NOTE:` or `STEP 1:` never spawn phantom speaker stems!
                    if allowedRoles.contains(candidateRole) {
                        activeRole = candidateRole
                        if !bodyText.isEmpty {
                            turns.append(SpeakerScriptTurn(
                                id: "p\(pageIdx)-l\(lineIdx)",
                                pageIndex: pageIdx,
                                speakerRole: activeRole,
                                spokenText: bodyText,
                                rawLineUTF16Location: lineOffset,
                                rawLineUTF16Length: lineLengthUTF16,
                                isAudioDescription: false
                            ))
                        }
                        continue
                    }
                }

                // Continuation line belongs to active speaker role
                turns.append(SpeakerScriptTurn(
                    id: "p\(pageIdx)-l\(lineIdx)",
                    pageIndex: pageIdx,
                    speakerRole: activeRole,
                    spokenText: trimmedLine,
                    rawLineUTF16Location: lineOffset,
                    rawLineUTF16Length: lineLengthUTF16,
                    isAudioDescription: false
                ))
            }
        }
        return turns
    }

    /// Extracts all distinct speaker roles discovered in the parsed turns (in first-appearance order).
    static func discoveredRoles(in turns: [SpeakerScriptTurn]) -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        for turn in turns where !turn.isAudioDescription {
            if seen.insert(turn.speakerRole).inserted {
                ordered.append(turn.speakerRole)
            }
        }
        return ordered
    }

    /// Extracts user-authored `[AD: ...]` Audio Description strings (`#105`).
    static func extractAudioDescriptionSegments(from rawText: String) -> [String] {
        let ns = rawText as NSString
        let matches = audioDescriptionRegex?.matches(
            in: rawText,
            options: [],
            range: NSRange(location: 0, length: ns.length)
        ) ?? []
        return matches.compactMap { m -> String? in
            guard m.numberOfRanges >= 2 else { return nil }
            let text = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespacesAndNewlines)
            return text.isEmpty ? nil : text
        }
    }

    static func normalizeRoleName(_ raw: String) -> String {
        raw.split(whereSeparator: \.isWhitespace)
            .joined(separator: " ")
            .uppercased()
    }
}

nonisolated enum PreparedQuestionImporter {
    private static let markdownPrefixRegex = try? NSRegularExpression(
        pattern: "^[ \\t]*(?:[-*+]\\s+|\\d+[.)]\\s+|#{1,6}\\s+|Q\\d*[:.)]\\s*)",
        options: [.caseInsensitive]
    )

    /// Imports prepared interview/podcast Q&A questions from JSON, Markdown, or plain text.
    static func importQuestions(
        from rawText: String,
        defaultRole: String = "INTERVIEWER"
    ) -> [PreparedQuestionItem] {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }

        // 1. JSON array of PreparedQuestionItem or strings or `{question, role, notes}` objects
        if trimmed.hasPrefix("["), let data = trimmed.data(using: .utf8) {
            if let decoded = try? JSONDecoder().decode([PreparedQuestionItem].self, from: data) {
                return decoded.filter { !$0.questionText.isEmpty }
            }
            if let strings = try? JSONDecoder().decode([String].self, from: data) {
                return strings
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
                    .map { PreparedQuestionItem(speakerRole: defaultRole, questionText: $0) }
            }
            if let jsonObjects = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] {
                let mapped: [PreparedQuestionItem] = jsonObjects.compactMap { obj in
                    guard let q = (obj["question"] as? String) ?? (obj["questionText"] as? String) ?? (obj["text"] as? String) else {
                        return nil
                    }
                    let cleanQ = q.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !cleanQ.isEmpty else { return nil }
                    let role = (obj["role"] as? String) ?? (obj["speakerRole"] as? String) ?? defaultRole
                    let notes = obj["notes"] as? String
                    return PreparedQuestionItem(speakerRole: role, questionText: cleanQ, notes: notes)
                }
                if !mapped.isEmpty { return mapped }
            }
        }

        // 2. Markdown / plain-text lines
        var items: [PreparedQuestionItem] = []
        for rawLine in trimmed.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            let nsLine = line as NSString
            if let m = markdownPrefixRegex?.firstMatch(in: line, options: [], range: NSRange(location: 0, length: nsLine.length)) {
                line = nsLine.substring(from: NSMaxRange(m.range)).trimmingCharacters(in: .whitespacesAndNewlines)
            }
            guard !line.isEmpty else { continue }

            // Optional `ROLE: question` override
            if let colonIdx = line.firstIndex(of: ":") {
                let prefix = String(line[..<colonIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
                let rest = String(line[line.index(after: colonIdx)...]).trimmingCharacters(in: .whitespacesAndNewlines)
                if !prefix.isEmpty && prefix.count <= 20 && prefix == prefix.uppercased() && !rest.isEmpty {
                    items.append(PreparedQuestionItem(speakerRole: prefix, questionText: rest))
                    continue
                }
            }
            items.append(PreparedQuestionItem(speakerRole: defaultRole, questionText: line))
        }
        return items
    }
}

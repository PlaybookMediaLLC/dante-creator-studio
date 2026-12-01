//
//  RambleTranscriptAccumulator.swift
//  Dante for Creators
//
//  Cumulative multi-segment voice transcript accumulator shared across macOS
//  Pause/Resume and iOS 60-second rollover + Pause/Resume sessions.
//

import Foundation

nonisolated struct RambleTranscriptAccumulator: Equatable, Sendable {
    private(set) var completed = ""
    private(set) var current = ""
    private var trimsOverlap = false
    private var audioRange: ClosedRange<TimeInterval>?
    private var timedHypothesis = ""

    var text: String {
        Self.joined(completed, current)
    }

    var isEmpty: Bool {
        text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    init(initialCompleted: String = "") {
        self.completed = initialCompleted.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    mutating func reset(initialCompleted: String = "") {
        completed = initialCompleted.trimmingCharacters(in: .whitespacesAndNewlines)
        current = ""
        trimsOverlap = false
        audioRange = nil
        timedHypothesis = ""
    }

    mutating func beginSegment(overlapping: Bool = false) {
        completed = text
        current = ""
        audioRange = nil
        timedHypothesis = ""
        trimsOverlap = overlapping
    }

    mutating func updateApple(_ hypothesis: String, audioRange incomingRange: ClosedRange<TimeInterval>?) {
        let trimmed = hypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if let incomingRange {
            if let audioRange,
               incomingRange.lowerBound >= audioRange.upperBound,
               incomingRange.lowerBound > audioRange.lowerBound {
                // Commit the last overlap-trimmed timed utterance rather than an untimed transitional partial.
                if !timedHypothesis.isEmpty {
                    current = timedHypothesis
                }
                beginSegment()
            }
            update(trimmed)
            audioRange = incomingRange
            timedHypothesis = current
        } else {
            update(trimmed)
        }
    }

    mutating func update(_ hypothesis: String, overlapPrefix: String? = nil) {
        let trimmed = hypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        let piece = trimsOverlap ? removingOverlap(from: trimmed, expected: overlapPrefix) : trimmed
        guard !piece.isEmpty else { return }
        current = piece
    }

    private func removingOverlap(from incoming: String, expected: String?) -> String {
        if let expected {
            let expectedWords = Self.normalizedWords(expected)
            guard !expectedWords.isEmpty else { return incoming }
            let incomingParts = incoming.split(whereSeparator: \.isWhitespace)
            guard incomingParts.count >= expectedWords.count else { return incoming }
            let prefix = incomingParts.prefix(expectedWords.count).map { Self.normalizedWord($0) }
            guard prefix == expectedWords else { return incoming }
            return incomingParts.dropFirst(expectedWords.count).joined(separator: " ")
        }

        let previousWords = Self.normalizedWords(completed)
        let incomingParts = incoming.split(whereSeparator: \.isWhitespace)
        let incomingWords = incomingParts.map { Self.normalizedWord($0) }
        let limit = min(previousWords.count, incomingWords.count, 12)
        guard limit > 0 else { return incoming }

        // Longest-match-first so overlapping repeated phrases like "... to go to" +
        // "to go to the studio" trim the full 3-word overlap instead of only 1 word.
        for count in (1...limit).reversed() {
            if Array(previousWords.suffix(count)) == Array(incomingWords.prefix(count)) {
                return incomingParts.dropFirst(count).joined(separator: " ")
            }
        }
        return incoming
    }

    private static func normalizedWords(_ text: String) -> [String] {
        text.split(whereSeparator: \.isWhitespace).map { normalizedWord($0) }.filter { !$0.isEmpty }
    }

    private static func normalizedWord(_ raw: Substring) -> String {
        String(raw.unicodeScalars.filter { CharacterSet.alphanumerics.contains($0) }).lowercased()
    }

    static func joined(_ left: String, _ right: String) -> String {
        let lhs = left.trimmingCharacters(in: .whitespacesAndNewlines)
        let rhs = right.trimmingCharacters(in: .whitespacesAndNewlines)
        if lhs.isEmpty { return rhs }
        if rhs.isEmpty { return lhs }
        return needsSpace(lhs, rhs) ? "\(lhs) \(rhs)" : "\(lhs)\(rhs)"
    }

    static func needsSpace(_ left: String, _ right: String) -> Bool {
        guard let last = left.unicodeScalars.last, let first = right.unicodeScalars.first else {
            return false
        }
        if CharacterSet.whitespacesAndNewlines.contains(last)
            || CharacterSet.whitespacesAndNewlines.contains(first) {
            return false
        }
        if isNoSpaceClosingPunctuation(first) || isNoSpaceOpeningPunctuation(last) {
            return false
        }
        if isNoSpaceScript(last) && isNoSpaceScript(first) {
            return false
        }
        return true
    }

    private static func isNoSpaceClosingPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x002E, 0x002C, 0x0021, 0x003F, 0x003B, 0x003A, 0x0029, 0x005D, 0x007D, // . , ! ? ; : ) ] }
             0x3001, 0x3002, 0xFF0C, 0xFF0E, 0xFF01, 0xFF1F, 0xFF1B, 0xFF1A,         // 、 。 ， ． ！ ？ ； ：
             0x300D, 0x300F, 0x3011, 0x300B, 0xFF09,                                 // 」 』 】 》 ）
             0x060C, 0x061B, 0x061F:                                                 // Arabic ، ؛ ؟
            return true
        default:
            return false
        }
    }

    private static func isNoSpaceOpeningPunctuation(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x0028, 0x005B, 0x007B,                                                 // ( [ {
             0x300C, 0x300E, 0x3010, 0x300A, 0xFF08:                                 // 「 『 【 《 （
            return true
        default:
            return false
        }
    }

    private static func isNoSpaceScript(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
        case 0x3040...0x30FF, 0x3400...0x4DBF, 0x4E00...0x9FFF,
             0xF900...0xFAFF, 0x0E00...0x0E7F, 0x20000...0x2A6DF:
            return true
        default:
            return false
        }
    }
}

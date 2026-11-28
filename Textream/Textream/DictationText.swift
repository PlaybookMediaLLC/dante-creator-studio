import Foundation

/// Both dictation surfaces render this cumulative transcript, including local window overlap.
struct DictationTranscript {
    private(set) var completed = ""
    private(set) var current = ""
    private var trimsOverlap = false
    private var audioRange: ClosedRange<TimeInterval>?
    private var timedHypothesis = ""

    var text: String { Self.joined(completed, current) }

    mutating func beginSegment(overlapping: Bool = false) {
        completed = text
        current = ""
        trimsOverlap = overlapping
        audioRange = nil
        timedHypothesis = ""
    }

    mutating func updateApple(_ hypothesis: String, audioRange incomingRange: ClosedRange<TimeInterval>? = nil) {
        guard !hypothesis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        if let incomingRange, let audioRange, audioRange.upperBound > audioRange.lowerBound {
            if incomingRange.lowerBound >= audioRange.upperBound,
               incomingRange.lowerBound > audioRange.lowerBound {
                // Untimed partials may already belong to the next utterance. Commit only timed text.
                current = timedHypothesis
                beginSegment()
            }
        }
        if let incomingRange {
            audioRange = incomingRange
            timedHypothesis = hypothesis
        }
        update(hypothesis)
    }

    mutating func update(_ hypothesis: String, overlapPrefix: String? = nil) {
        guard !hypothesis.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        // Partial hypotheses can revise any word. Only a finished segment is immutable.
        let next = trimsOverlap ? removingOverlap(from: hypothesis, expected: overlapPrefix) : hypothesis
        guard !next.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        current = next
    }

    private func removingOverlap(from text: String, expected: String?) -> String {
        if let expected {
            guard !expected.isEmpty else { return text }
            let prefix = expected.trimmingCharacters(in: .whitespacesAndNewlines)
            let incoming = Self.words(text)
            let overlap = Self.words(prefix)
            if !overlap.isEmpty, incoming.count >= overlap.count,
               incoming.prefix(overlap.count).map(\.word) == overlap.map(\.word) {
                return Self.afterOverlap(text[incoming[overlap.count - 1].end...])
            }
            // Timestamps are authoritative; a mismatch must not erase new speech.
            return text
        }
        let existing = Self.words(completed)
        let incoming = Self.words(text)
        let limit = min(existing.count, incoming.count, 12)
        guard limit > 0 else { return text }
        for count in 1...limit {
            if existing.suffix(count).map(\.word) == incoming.prefix(count).map(\.word) {
                return Self.afterOverlap(text[incoming[count - 1].end...])
            }
        }
        return text
    }

    private static func afterOverlap(_ tail: Substring) -> String {
        String(tail.drop(while: { $0.isWhitespace || ".,!?;:…、。！？；：".contains($0) }))
    }

    private static func words(_ text: String) -> [(word: String, end: String.Index)] {
        var result: [(String, String.Index)] = []
        text.enumerateSubstrings(in: text.startIndex..<text.endIndex, options: .byWords) { word, range, _, _ in
            if let word { result.append((word.lowercased(), range.upperBound)) }
        }
        return result
    }

    static func joined(_ lhs: String, _ rhs: String) -> String {
        let left = lhs.trimmingCharacters(in: .whitespacesAndNewlines)
        let right = rhs.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let last = left.last else { return right }
        guard let first = right.first else { return left }
        return left + (needsSpace(last, first) ? " " : "") + right
    }

    static func needsSpace(_ left: Character, _ right: Character) -> Bool {
        !left.isWhitespace && !right.isWhitespace
            && !".,!?;:%…)]}»”’、。！？；：）」』】》％".contains(right)
            && !"([{“‘".contains(left)
            && !isNoSpaceScript(left) && !isNoSpaceScript(right)
    }

    private static func isNoSpaceScript(_ character: Character) -> Bool {
        character.unicodeScalars.contains {
            switch $0.value {
            case 0x0E00...0x0E7F, 0x3040...0x30FF, 0x3400...0x4DBF,
                 0x4E00...0x9FFF, 0xF900...0xFAFF, 0x20000...0x2FA1F: return true
            default: return false
            }
        }
    }
}

/// Pins a dictated phrase to its original document and uses AppKit's UTF-16 coordinates.
struct DictationInsertion {
    private(set) var expectedText: String
    private(set) var range: NSRange
    private let prefix: String
    private let suffix: String

    init?(text: String, caret: Int) {
        let range = NSRange(location: caret, length: 0)
        guard let swiftRange = Range(range, in: text),
              swiftRange.lowerBound == text.endIndex || text.indices.contains(swiftRange.lowerBound) else { return nil }
        expectedText = text
        self.range = range
        prefix = String(text[..<swiftRange.lowerBound])
        suffix = String(text[swiftRange.upperBound...])
    }

    mutating func update(_ transcript: String, in text: String) -> String? {
        guard text == expectedText else { return nil }
        var addition = transcript
        if let last = prefix.last, let first = addition.first,
           DictationTranscript.needsSpace(last, first) { addition = " " + addition }
        let dictatedLength = addition.utf16.count
        if let last = addition.last, let first = suffix.first,
           DictationTranscript.needsSpace(last, first) { addition += " " }
        expectedText = prefix + addition + suffix
        range.length = dictatedLength
        return expectedText
    }
}

import Foundation

/// Follows a reader through a script from streaming speech-recognition partials.
///
/// Every partial, only the *tail* of the transcript (the last few spoken words) is
/// aligned against the whole script with a word-level local alignment
/// (Smith–Waterman). The best alignment that ends on one of the newest spoken
/// words gives the candidate reading position, biased toward the current one:
///
/// * small forward steps commit as soon as the evidence clears a threshold that
///   grows with distance, so normal reading stays responsive;
/// * large jumps (a skipped paragraph, re-reading an earlier line) need a strong,
///   multi-word match that two consecutive partials agree on.
///
/// Nothing depends on aligning the whole transcript from a fixed start, so one
/// misheard word cannot derail tracking for the rest of a recognition session,
/// and off-script speech (ad-libs, fillers, a TV in the room) rarely clears the
/// commit threshold because common function words carry little weight.
/// Measured by `benchmarks/speech-tracking` (see its PLAN.md).
enum PromptMatchEvent: Equatable, Sendable {
    case unchanged
    case advanced(from: Int, to: Int)
    case retake(from: Int, to: Int)
    case jumped(from: Int, to: Int)

    var isRetake: Bool {
        if case .retake = self { return true }
        return false
    }
}

struct PromptMatcher {
    private(set) var source: PromptScript
    private(set) var recognizedCharacterCount: Int
    private(set) var matchStartOffset: Int
    var smartRetakeEnabled: Bool

    /// Readable script tokens in reading order. A contraction in the script
    /// ("don't") becomes two tokens that point at the same word.
    private let tokens: [Token]
    private let tokenVocabIDs: [Int]
    private let tokenWeights: [Double]
    private let vocabulary: [String]
    private let vocabularyWeights: [Double]
    /// Deduplicated adjacent-token pair vocabulary (`tokens[c-1] + tokens[c]`), so one
    /// spoken word can match two script words ("topic" / "to pick", "backlog" / "back log")
    /// with O(1) cached similarity lookups instead of recomputing edit distance per column.
    private let pairVocabulary: [(text: String, count: Int, first: Character?)]
    /// `pairVocabIDs[c]` indexes `pairVocabulary` for column `c` (`-1` at `c == 0`).
    private let pairVocabIDs: [Int]
    /// Combined weight `weight(tokens[c-1]) + weight(tokens[c])` for column `c` (`0` at `c == 0`).
    private let pairWeights: [Double]
    /// Tokens read so far; the highlight sits at the start of `tokens[position]`.
    private var position: Int
    /// A far jump target waiting for a second agreeing partial.
    private var pendingJump: Int?
    private var similarityCache: [String: [Double]] = [:]
    private var pairSimilarityCache: [String: [Double]] = [:]
    /// Newest spoken words from before the current transcript began. Recognizers restart
    /// sessions, and on-device recognition also drops its transcript mid-session after a
    /// pause; prepending these keeps alignment context instead of re-acquiring from nothing.
    private var carriedTail: [String] = []
    private var lastTail: [String] = []
    private var lastHeard: [String] = []

    private struct Token { let vocabularyID: Int; let word: Int }
    /// `gain` sums the matches past the current position: the evidence that the reader
    /// actually moved, as opposed to re-confirming what was already read.
    /// `runnerUp` is the best score ending somewhere else in the script; a far jump
    /// needs a clear margin over it, so a repeated sentence can't teleport the reader.
    private struct Candidate { let position: Int; let score: Double; let gain: Double; let matches: Int; var runnerUp = 0.0 }

    // Tuning. Change these only with a benchmark run before and after.
    private static let tailLength = 12
    private static let recentLength = 6
    private static let nearWindow = 25          // tokens ahead treated as "keep reading"
    private static let backwardSlack = 3        // ignore tiny backward corrections (jitter)
    private static let farScore = 2.5
    private static let farMatches = 3
    private static let farUniqueness = 1.0 // score margin over any other location
    private static let nearUniqueness = 0.5
    private static let mismatchPenalty = 0.5
    private static let spokenGapPenalty = 0.35  // filler / inserted / misheard extra word
    private static let scriptGapPenalty = 0.45  // script word skipped or not recognised

    // Smart retake tuning (opt-in; only active when `smartRetakeEnabled == true`)
    private static let retakeNearWindow = 24
    private static let retakeScore = 1.75
    private static let retakeImmediateScore = 2.6
    private static let retakeMatches = 2
    private static let retakeUniqueness = 0.75

    init(source: PromptScript, startingAt offset: Int = 0, smartRetakeEnabled: Bool = false) {
        self.source = source
        self.smartRetakeEnabled = smartRetakeEnabled
        var vocabularyIDs: [String: Int] = [:]
        var vocabulary: [String] = []
        var tokens: [Token] = []
        for word in source.words where !word.isAnnotation {
            for text in Self.canonicalTokens(word.text) {
                let id = vocabularyIDs[text] ?? {
                    vocabulary.append(text)
                    vocabularyIDs[text] = vocabulary.count - 1
                    return vocabulary.count - 1
                }()
                tokens.append(Token(vocabularyID: id, word: word.id))
            }
        }
        self.tokens = tokens
        let tokenVocabIDs = tokens.map(\.vocabularyID)
        self.tokenVocabIDs = tokenVocabIDs
        self.vocabulary = vocabulary
        let weights = vocabulary.map(Self.weight)
        vocabularyWeights = weights
        self.tokenWeights = tokenVocabIDs.map { weights[$0] }

        var pairIDsByText: [String: Int] = [:]
        var pairVocabulary: [(text: String, count: Int, first: Character?)] = []
        var pairVocabIDs = [Int](repeating: -1, count: tokens.count)
        var pairWeights = [Double](repeating: 0, count: tokens.count)
        if tokens.count > 1 {
            pairIDsByText.reserveCapacity(min(tokens.count, 4096))
            pairVocabulary.reserveCapacity(min(tokens.count, 4096))
            for index in 1..<tokens.count {
                let prevID = tokenVocabIDs[index - 1]
                let currID = tokenVocabIDs[index]
                let text = vocabulary[prevID] + vocabulary[currID]
                let pairID: Int
                if let existing = pairIDsByText[text] {
                    pairID = existing
                } else {
                    pairID = pairVocabulary.count
                    pairVocabulary.append((text, text.count, text.first))
                    pairIDsByText[text] = pairID
                }
                pairVocabIDs[index] = pairID
                pairWeights[index] = weights[prevID] + weights[currID]
            }
        }
        self.pairVocabulary = pairVocabulary
        self.pairVocabIDs = pairVocabIDs
        self.pairWeights = pairWeights

        let start = SpeechTextAlignment.advancePastAnnotations(
            in: source.text,
            ranges: source.annotationRanges,
            from: offset
        )
        recognizedCharacterCount = start
        matchStartOffset = start
        position = Self.tokenPosition(forCharacterOffset: start, tokens: tokens, script: source)
    }

    mutating func reset(source: PromptScript, startingAt offset: Int = 0) {
        let keepRetakeSetting = smartRetakeEnabled
        self = PromptMatcher(source: source, startingAt: offset, smartRetakeEnabled: keepRetakeSetting)
    }

    /// Call when the recognizer starts a new session (fresh, empty transcript).
    /// A far jump still waiting for a second partial is committed: a session's last
    /// partial is its final result, so no revision is coming to contradict it.
    @discardableResult
    mutating func restartFromCurrentProgress() -> Int {
        if let pending = pendingJump { commit(pending) }
        matchStartOffset = recognizedCharacterCount
        carriedTail = lastTail
        lastHeard = []
        return recognizedCharacterCount
    }

    @discardableResult
    mutating func jump(to offset: Int) -> Int {
        let clamped = max(0, min(offset, source.characterCount))
        let target = SpeechTextAlignment.advancePastAnnotations(
            in: source.text,
            ranges: source.annotationRanges,
            from: clamped
        )
        recognizedCharacterCount = target
        matchStartOffset = target
        position = Self.tokenPosition(forCharacterOffset: target, tokens: tokens, script: source)
        pendingJump = nil
        carriedTail = []
        lastTail = []
        lastHeard = []
        return target
    }

    /// Rewinds to the start of the current sentence (or previous sentence if already at the start).
    @discardableResult
    mutating func rewindSentence() -> Int {
        let target = source.previousSentenceStartOffset(before: recognizedCharacterCount)
        return jump(to: target)
    }

    @discardableResult
    mutating func match(transcript: String) -> Int {
        _ = matchWithEvent(transcript: transcript)
        return recognizedCharacterCount
    }

    @discardableResult
    mutating func matchWithEvent(transcript: String) -> PromptMatchEvent {
        let heard = Self.canonicalTokens(transcript)
        guard !heard.isEmpty else { return .unchanged }
        let previousOffset = recognizedCharacterCount
        // A partial that starts over is a new utterance: carry the words heard just
        // before it, not the context from when the session began.
        if Self.startsOver(heard, after: lastHeard) {
            carriedTail = lastTail
        }
        lastHeard = heard
        let spoken = Array((carriedTail + heard).suffix(Self.tailLength))
        lastTail = spoken
        guard !tokens.isEmpty,
              let best = bestCandidate(for: Array(spoken.suffix(Self.tailLength))) else {
            return .unchanged
        }

        let distance = best.position - position
        if distance > 0 && distance <= Self.nearWindow {
            guard best.gain >= Self.requiredGain(forStep: distance),
                  // Beyond a few words, the same phrase elsewhere (a refrain) must not tie.
                  distance <= 4 || best.score - best.runnerUp >= Self.nearUniqueness else {
                return .unchanged
            }
            commit(best.position)
            return recognizedCharacterCount != previousOffset
                ? .advanced(from: previousOffset, to: recognizedCharacterCount)
                : .unchanged
        }

        if smartRetakeEnabled,
           let retakeEvent = detectSmartRetake(heard: heard, previousOffset: previousOffset) {
            return retakeEvent
        }

        if distance <= 0 && distance >= -Self.backwardSlack {
            return .unchanged   // nothing new; a pending far jump stays pending
        }

        let evidence = distance > 0 ? best.gain : best.score
        guard evidence >= Self.farScore, best.matches >= Self.farMatches,
              best.score - best.runnerUp >= Self.farUniqueness,
              recentSpeechAgrees(with: best.position, heard: heard) else {
            pendingJump = nil
            return .unchanged
        }
        if let pending = pendingJump, abs(pending - best.position) <= 4 {
            commit(best.position)
            if distance < 0 { carriedTail = [] }
            return distance < 0
                ? .retake(from: previousOffset, to: recognizedCharacterCount)
                : .jumped(from: previousOffset, to: recognizedCharacterCount)
        } else if evidence >= Self.farScore + 1 {   // overwhelming: don't wait a partial
            commit(best.position)
            if distance < 0 { carriedTail = [] }
            return distance < 0
                ? .retake(from: previousOffset, to: recognizedCharacterCount)
                : .jumped(from: previousOffset, to: recognizedCharacterCount)
        } else {
            pendingJump = best.position
            return .unchanged
        }
    }

    /// Evaluates the freshest spoken words on their own (without old pre-stumble `carriedTail`)
    /// so restarting the current or previous sentence triggers a responsive rewind.
    private mutating func detectSmartRetake(
        heard: [String],
        previousOffset: Int
    ) -> PromptMatchEvent? {
        guard heard.count >= Self.retakeMatches,
              let recent = bestCandidate(for: Array(heard.suffix(Self.recentLength))) else {
            return nil
        }
        let recentDistance = recent.position - position
        let restartOrigin = recent.position - recent.matches
        guard recentDistance <= -2,
              recentDistance >= -Self.retakeNearWindow,
              restartOrigin <= position - 4,
              recent.matches >= Self.retakeMatches,
              recent.score >= Self.retakeScore,
              recent.score - recent.runnerUp >= Self.retakeUniqueness else {
            return nil
        }

        if let pending = pendingJump, abs(pending - recent.position) <= 4 {
            commit(recent.position)
            carriedTail = []
            return .retake(from: previousOffset, to: recognizedCharacterCount)
        } else if recent.score >= Self.retakeImmediateScore {
            commit(recent.position)
            carriedTail = []
            return .retake(from: previousOffset, to: recognizedCharacterCount)
        } else {
            pendingJump = recent.position
            return .unchanged
        }
    }

    /// A long tail can stitch together words from several similar sentences (a re-read
    /// in a script with refrains), and carried context is old by definition. Before
    /// jumping far, the newest words of the current transcript alone must point at the
    /// same place, and nowhere else.
    private mutating func recentSpeechAgrees(
        with target: Int,
        heard: [String],
        minMatches: Int = farMatches,
        minUniqueness: Double = farUniqueness
    ) -> Bool {
        guard heard.count >= minMatches,
              let recent = bestCandidate(for: Array(heard.suffix(Self.recentLength))) else { return false }
        return abs(recent.position - target) <= 2 && recent.score - recent.runnerUp >= minUniqueness
    }

    // MARK: - Alignment

    private mutating func bestCandidate(for tail: [String]) -> Candidate? {
        let n = tokens.count
        guard n > 0, !tail.isEmpty else { return nil }
        let rows = tail.enumerated().map { index, word in
            similarities(for: word, allowPrefix: index == tail.count - 1)
        }
        let pairRows = tail.map { pairSimilarities(for: $0) }
        let stride = n + 1
        var doubleBuf = [Double](repeating: 0, count: 4 * stride)
        // Bits for the path's last 3 script steps, 1 = matched (newest in bit 0). Skipping
        // script words clears it; an extra spoken word leaves it unchanged.
        var intBuf = [Int](repeating: 0, count: 4 * stride)
        var best: Candidate?
        var bestAdjusted = -Double.infinity
        var ends: [(position: Int, score: Double)] = []
        // Only alignments ending on one of the newest words describe where the
        // reader is now; older ends describe where they were.
        let firstEndRow = max(1, tail.count - 2)
        let currentPosition = position
        let mismatchPenalty = Self.mismatchPenalty
        let spokenGapPenalty = Self.spokenGapPenalty
        let scriptGapPenalty = Self.scriptGapPenalty

        doubleBuf.withUnsafeMutableBufferPointer { dBuf in
            intBuf.withUnsafeMutableBufferPointer { iBuf in
                tokenVocabIDs.withUnsafeBufferPointer { tokVocab in
                    tokenWeights.withUnsafeBufferPointer { tokWeights in
                        pairVocabIDs.withUnsafeBufferPointer { pairIDs in
                            pairWeights.withUnsafeBufferPointer { pairWts in
                                guard let dBase = dBuf.baseAddress,
                                      let iBase = iBuf.baseAddress,
                                      let tokVocabPtr = tokVocab.baseAddress,
                                      let tokWeightsPtr = tokWeights.baseAddress,
                                      let pairIDsPtr = pairIDs.baseAddress,
                                      let pairWtsPtr = pairWts.baseAddress else { return }

                                var prevScores = dBase
                                var curScores = dBase + stride
                                var prevGains = dBase + 2 * stride
                                var curGains = dBase + 3 * stride

                                var prevMatches = iBase
                                var curMatches = iBase + stride
                                var prevRuns = iBase + 2 * stride
                                var curRuns = iBase + 3 * stride

                                for row in 1...tail.count {
                                    let isEndRow = row >= firstEndRow
                                    rows[row - 1].withUnsafeBufferPointer { simBuf in
                                        pairRows[row - 1].withUnsafeBufferPointer { pairSimBuf in
                                            guard let simPtr = simBuf.baseAddress else { return }
                                            let pairSimPtr = pairSimBuf.baseAddress
                                            let hasPairSim = pairSimPtr != nil && !pairSimBuf.isEmpty

                                            curScores[0] = 0
                                            curMatches[0] = 0
                                            curGains[0] = 0
                                            curRuns[0] = 0

                                            for column in 1...n {
                                                let colIdx = column - 1
                                                let s = simPtr[tokVocabPtr[colIdx]]
                                                let isAhead = column > currentPosition
                                                let step = s > 0 ? s : -mismatchPenalty
                                                let diagonal = prevScores[colIdx] + step
                                                var score = 0.0
                                                var matched = 0
                                                var gain = 0.0
                                                var run = 0
                                                if diagonal > score {
                                                    score = diagonal
                                                    matched = prevMatches[colIdx] + (s > 0 ? 1 : 0)
                                                    gain = prevGains[colIdx] + (isAhead && s > 0 ? s : 0)
                                                    run = ((prevRuns[colIdx] << 1) | (s > 0 ? 1 : 0)) & 0b111
                                                }
                                                // One spoken word for two script words ("topic" for "to pick").
                                                var viaMerge = -Double.infinity
                                                if column >= 2, hasPairSim, let pairSimPtr {
                                                    let rawMerged = pairSimPtr[pairIDsPtr[colIdx]]
                                                    if rawMerged > 0 {
                                                        let merged = rawMerged * pairWtsPtr[colIdx]
                                                        viaMerge = prevScores[column - 2] + merged
                                                        if viaMerge > score {
                                                            score = viaMerge
                                                            matched = prevMatches[column - 2] + 2
                                                            gain = prevGains[column - 2] + (isAhead ? merged : 0)
                                                            run = ((prevRuns[column - 2] << 2) | 0b11) & 0b111
                                                        }
                                                    }
                                                }
                                                let skipSpoken = prevScores[column] - spokenGapPenalty
                                                if skipSpoken > score {
                                                    score = skipSpoken
                                                    matched = prevMatches[column]
                                                    gain = prevGains[column]
                                                    run = prevRuns[column]
                                                }
                                                let skipScript = curScores[colIdx] - scriptGapPenalty
                                                if skipScript > score {
                                                    score = skipScript
                                                    matched = curMatches[colIdx]
                                                    gain = curGains[colIdx]
                                                    run = 0
                                                }
                                                curScores[column] = score
                                                curMatches[column] = matched
                                                curGains[column] = gain
                                                curRuns[column] = run

                                                // A function word only says where the reader is when it continues real
                                                // matches: 2 of the last 3 script steps. Otherwise an ad-lib's stray "the"
                                                // could pull the highlight ahead ("…surprised [how quickly] the").
                                                if isEndRow, (s > 0 && score == diagonal) || score == viaMerge {
                                                    let endWeight = tokWeightsPtr[colIdx]
                                                    if endWeight >= 1 || run.nonzeroBitCount >= 2 || colIdx == currentPosition {
                                                        ends.append((column, score))
                                                        let adjusted = score - Self.locationPenalty(forStep: column - currentPosition)
                                                        if adjusted > bestAdjusted {
                                                            bestAdjusted = adjusted
                                                            best = Candidate(position: column, score: score, gain: gain, matches: matched)
                                                        }
                                                    }
                                                }
                                            }
                                        }
                                    }
                                    swap(&prevScores, &curScores)
                                    swap(&prevMatches, &curMatches)
                                    swap(&prevGains, &curGains)
                                    swap(&prevRuns, &curRuns)
                                }
                            }
                        }
                    }
                }
            }
        }
        if let position = best?.position {
            best?.runnerUp = ends.lazy.filter { abs($0.position - position) > 8 }.map(\.score).max() ?? 0
        }
        return best
    }

    /// Raw similarity (`0`, `0.7`, or `1`) of one spoken word to every unique adjacent-token pair.
    private mutating func pairSimilarities(for word: String) -> [Double] {
        if let cached = pairSimilarityCache[word] {
            return cached
        }
        let wordCount = word.count
        let wordFirst = word.first
        let row: [Double]
        if wordCount < 4 || pairVocabulary.isEmpty {
            row = []
        } else {
            row = pairVocabulary.map { pair in
                if pair.first == wordFirst, abs(pair.count - wordCount) <= max(1, pair.count / 4) {
                    return Self.similarity(word, pair.text)
                }
                return 0
            }
        }
        if pairSimilarityCache.count > 4096 { pairSimilarityCache.removeAll(keepingCapacity: true) }
        pairSimilarityCache[word] = row
        return row
    }

    /// Similarity of one spoken word to every script vocabulary entry (0 = no match).
    private mutating func similarities(for word: String, allowPrefix: Bool) -> [Double] {
        var row: [Double]
        if let cached = similarityCache[word] {
            row = cached
        } else {
            row = vocabulary.indices.map { Self.similarity(word, vocabulary[$0]) * vocabularyWeights[$0] }
            if similarityCache.count > 4096 { similarityCache.removeAll(keepingCapacity: true) }
            similarityCache[word] = row
        }
        // The newest word may still be in progress ("presen…").
        if allowPrefix, word.count >= 3 {
            for index in vocabulary.indices where row[index] == 0 && vocabulary[index].hasPrefix(word) {
                row[index] = 0.5 * vocabularyWeights[index]
            }
        }
        return row
    }

    private static func similarity(_ spoken: String, _ script: String) -> Double {
        if spoken == script { return 1 }
        let shorter = min(spoken.count, script.count)
        let longer = max(spoken.count, script.count)
        guard shorter >= 4, longer - shorter <= max(1, longer / 4) else { return 0 }
        return editDistance(spoken, script) <= max(1, longer / 4) ? 0.7 : 0
    }

    /// One more word (even "the") is enough to move one or two tokens; longer
    /// steps need proportionally more new, in-order matches.
    /// Whether a recognizer's new transcript starts over instead of revising the last one.
    /// Revisions keep (or grow) their length; a new utterance is shorter and starts
    /// differently, or collapses to under half the length even when its first word happens
    /// to match ("he had never been…" (61 words) → "he").
    static func startsOver(_ new: [String], after old: [String]) -> Bool {
        guard !new.isEmpty, new.count < old.count else { return false }
        let k = min(3, new.count)
        return new.count * 2 < old.count || new.prefix(k) != old.prefix(k)
    }

    private static func requiredGain(forStep step: Int) -> Double {
        step <= 2 ? 0.35 : 0.8 + 0.06 * Double(step)
    }

    private static func locationPenalty(forStep step: Int) -> Double {
        if step >= -backwardSlack && step <= nearWindow { return 0 }
        return 1 + min(2, 0.02 * Double(abs(step)))
    }

    private mutating func commit(_ newPosition: Int) {
        position = newPosition
        pendingJump = nil
        let offset = newPosition < tokens.count
            ? source.words[tokens[newPosition].word].characterRange.lowerBound
            : source.characterCount
        recognizedCharacterCount = SpeechTextAlignment.advancePastAnnotations(
            in: source.text,
            ranges: source.annotationRanges,
            from: offset
        )
    }

    private static func tokenPosition(forCharacterOffset offset: Int, tokens: [Token], script: PromptScript) -> Int {
        tokens.firstIndex { script.words[$0.word].characterRange.upperBound > offset } ?? tokens.count
    }

    // MARK: - Normalisation

    private static let stopWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "of", "to", "in", "on", "at", "for", "with", "by", "from",
        "as", "is", "are", "was", "were", "be", "been", "am", "it", "this", "that", "these", "those",
        "we", "you", "i", "he", "she", "they", "me", "us", "them", "my", "our", "your", "their", "his",
        "her", "its", "so", "if", "not", "no", "do", "does", "did", "will", "would", "can", "could",
        "have", "has", "had", "then", "than", "there", "here", "what", "when", "how", "just", "about",
        "all", "up", "out", "into", "over", "let", "like", "um", "uh",
    ]

    private static func weight(_ token: String) -> Double {
        if stopWords.contains(token) { return 0.35 }
        if token.count == 1, token.unicodeScalars.first?.isPromptCJK == true { return 0.5 }
        return 1 + min(0.5, Double(max(0, token.count - 4)) * 0.1)
    }

    private static let pronounIs: Set<String> = ["it", "that", "there", "here", "what", "who", "he", "she", "where"]

    /// Lowercased tokens with punctuation removed and English contractions expanded,
    /// so "don't" in the script matches "do not" spoken (and vice versa).
    static func canonicalTokens(_ text: String) -> [String] {
        var result: [String] = []
        for raw in splitPromptTextIntoWords(text.lowercased().replacingOccurrences(of: "’", with: "'")) {
            for piece in expandContraction(raw) {
                for part in piece.split(separator: "-") {   // "forty-two" → "forty two"
                    let cleaned = part.filter { $0.isLetter || $0.isNumber }
                    guard !cleaned.isEmpty else { continue }
                    for token in expandScale(cleaned) { result += spelledNumber(token) ?? [token] }
                }
            }
        }
        return result
    }

    private static let ones = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten",
                               "eleven", "twelve", "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen",
                               "nineteen"]
    private static let tens = ["", "", "twenty", "thirty", "forty", "fifty", "sixty", "seventy", "eighty", "ninety"]

    /// "50" → ["fifty"], "42000" → ["forty", "two", "thousand"]: recognizers write numbers as
    /// digits or words unpredictably, so both sides meet as words. Integers below a million.
    private static func spelledNumber(_ token: String) -> [String]? {
        guard token.allSatisfy(\.isNumber), token.count <= 6, let n = Int(token) else { return nil }
        func words(_ n: Int) -> [String] {
            switch n {
            case ..<20: return [ones[n]]
            case ..<100: return [tens[n / 10]] + (n % 10 > 0 ? [ones[n % 10]] : [])
            case ..<1000: return [ones[n / 100], "hundred"] + (n % 100 > 0 ? words(n % 100) : [])
            default: return words(n / 1000) + ["thousand"] + (n % 1000 > 0 ? words(n % 1000) : [])
            }
        }
        return words(n)
    }

    private static let scales = ["k": "thousand", "m": "million", "bn": "billion", "b": "billion"]

    /// "45m" (from "$4.5M") → ["45", "million"], matching how recognizers write it out.
    private static func expandScale(_ token: String) -> [String] {
        guard let digitsEnd = token.firstIndex(where: { !$0.isNumber }), digitsEnd != token.startIndex,
              let scale = scales[String(token[digitsEnd...])] else { return [token] }
        return [String(token[..<digitsEnd]), scale]
    }

    private static func expandContraction(_ word: String) -> [String] {
        let bare = word.filter { $0.isLetter || $0.isNumber || $0 == "'" }
        switch bare {
        case "can't", "cannot": return ["can", "not"]
        case "won't": return ["will", "not"]
        case "let's": return ["let", "us"]
        default: break
        }
        guard bare.contains("'") else { return [word] }
        for (suffix, expansion) in [("n't", "not"), ("'re", "are"), ("'ll", "will"), ("'ve", "have"), ("'m", "am"), ("'d", "would")]
            where bare.hasSuffix(suffix) {
            return [String(bare.dropLast(suffix.count)), expansion]
        }
        if bare.hasSuffix("'s"), pronounIs.contains(String(bare.dropLast(2))) {
            return [String(bare.dropLast(2)), "is"]
        }
        return [word]
    }

    static func editDistance(_ first: String, _ second: String) -> Int {
        let firstCharacters = Array(first)
        let secondCharacters = Array(second)
        guard !firstCharacters.isEmpty else { return secondCharacters.count }
        guard !secondCharacters.isEmpty else { return firstCharacters.count }
        var row = Array(0...secondCharacters.count)
        for firstIndex in 1...firstCharacters.count {
            var previous = row[0]
            row[0] = firstIndex
            for secondIndex in 1...secondCharacters.count {
                let temporary = row[secondIndex]
                row[secondIndex] = firstCharacters[firstIndex - 1] == secondCharacters[secondIndex - 1]
                    ? previous
                    : min(previous, row[secondIndex], row[secondIndex - 1]) + 1
                previous = temporary
            }
        }
        return row[secondCharacters.count]
    }
}

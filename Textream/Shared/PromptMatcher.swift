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
    private let vocabulary: [String]
    private let vocabularyCounts: [Int]
    private let vocabularyWeights: [Double]
    /// Deduplicated two-token joins ("to"+"pick" → "topic"), indexed by leading character so
    /// one spoken word can match two script words without rescanning all `n` columns per row.
    private let pairVocabulary: [String]
    private let pairVocabCounts: [Int]
    private let pairVocabIndicesByFirst: [Character: [Int]]
    /// Maps each unique pair vocabulary ID to the 1-based DP columns (`2...tokens.count`)
    /// where that concatenated pair occurs.
    private let pairColumnsByTextID: [[Int]]
    private let pairWeights: [Double]
    /// Tokens read so far; the highlight sits at the start of `tokens[position]`.
    private var position: Int
    /// A far jump target waiting for a second agreeing partial.
    private var pendingJump: Int?
    private var similarityCache: [String: [Double]] = [:]
    private var pairMatchCache: [String: [(column: Int, merged: Double)]] = [:]
    /// Reusable Smith–Waterman DP rows sized `tokens.count + 1` to avoid per-partial allocations.
    private var dpPrevScores: [Double]
    private var dpPrevMatches: [Int]
    private var dpPrevGains: [Double]
    private var dpPrevRuns: [Int]
    private var dpScores: [Double]
    private var dpMatches: [Int]
    private var dpGains: [Double]
    private var dpRuns: [Int]
    private var dpMerged: [Double]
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
        var tokenVocabIDs: [Int] = []
        for word in source.words where !word.isAnnotation {
            for text in Self.canonicalTokens(word.text) {
                let id = vocabularyIDs[text] ?? {
                    vocabulary.append(text)
                    vocabularyIDs[text] = vocabulary.count - 1
                    return vocabulary.count - 1
                }()
                tokens.append(Token(vocabularyID: id, word: word.id))
                tokenVocabIDs.append(id)
            }
        }
        self.tokens = tokens
        self.tokenVocabIDs = tokenVocabIDs
        self.vocabulary = vocabulary
        self.vocabularyCounts = vocabulary.map(\.count)
        let weights = vocabulary.map { Self.weight($0) }
        self.vocabularyWeights = weights

        var pairTextIDs: [String: Int] = [:]
        var pairVocabulary: [String] = []
        var pairVocabCounts: [Int] = []
        var pairVocabIndicesByFirst: [Character: [Int]] = [:]
        var pairColumnsByTextID: [[Int]] = []
        var pairWeights = [Double](repeating: 0, count: tokens.count)
        if tokens.count > 1 {
            for index in 1..<tokens.count {
                let prevID = tokenVocabIDs[index - 1]
                let curID = tokenVocabIDs[index]
                let text = vocabulary[prevID] + vocabulary[curID]
                pairWeights[index] = weights[prevID] + weights[curID]
                let pid: Int
                if let existing = pairTextIDs[text] {
                    pid = existing
                } else {
                    pid = pairVocabulary.count
                    pairTextIDs[text] = pid
                    pairVocabulary.append(text)
                    pairVocabCounts.append(text.count)
                    pairColumnsByTextID.append([])
                    if let first = text.first {
                        pairVocabIndicesByFirst[first, default: []].append(pid)
                    }
                }
                pairColumnsByTextID[pid].append(index + 1)
            }
        }
        self.pairVocabulary = pairVocabulary
        self.pairVocabCounts = pairVocabCounts
        self.pairVocabIndicesByFirst = pairVocabIndicesByFirst
        self.pairColumnsByTextID = pairColumnsByTextID
        self.pairWeights = pairWeights

        let dpSize = tokens.count + 1
        let zeroDoubles = [Double](repeating: 0, count: dpSize)
        let zeroInts = [Int](repeating: 0, count: dpSize)
        self.dpPrevScores = zeroDoubles
        self.dpPrevMatches = zeroInts
        self.dpPrevGains = zeroDoubles
        self.dpPrevRuns = zeroInts
        self.dpScores = zeroDoubles
        self.dpMatches = zeroInts
        self.dpGains = zeroDoubles
        self.dpRuns = zeroInts
        self.dpMerged = zeroDoubles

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
        let rowPairMatches = tail.map { pairMatches(for: $0) }

        let currentPosition = position
        let tokenVocabIDs = self.tokenVocabIDs
        let vocabWeights = self.vocabularyWeights
        let mismatchPenalty = Self.mismatchPenalty
        let spokenGapPenalty = Self.spokenGapPenalty
        let scriptGapPenalty = Self.scriptGapPenalty
        let dpCount = n + 1
        // Only alignments ending on one of the newest words describe where the
        // reader is now; older ends describe where they were.
        let firstEndRow = max(1, tail.count - 2)

        var best: Candidate?
        var bestAdjusted = -Double.infinity
        var ends: [(position: Int, score: Double)] = []

        dpPrevScores.withUnsafeMutableBufferPointer { prevScoresBuf in
            dpPrevMatches.withUnsafeMutableBufferPointer { prevMatchesBuf in
                dpPrevGains.withUnsafeMutableBufferPointer { prevGainsBuf in
                    dpPrevRuns.withUnsafeMutableBufferPointer { prevRunsBuf in
                        dpScores.withUnsafeMutableBufferPointer { scoresBuf in
                            dpMatches.withUnsafeMutableBufferPointer { matchesBuf in
                                dpGains.withUnsafeMutableBufferPointer { gainsBuf in
                                    dpRuns.withUnsafeMutableBufferPointer { runsBuf in
                                        dpMerged.withUnsafeMutableBufferPointer { mergedBuf in
                                            tokenVocabIDs.withUnsafeBufferPointer { vidBuf in
                                                vocabWeights.withUnsafeBufferPointer { weightBuf in
                                                    var prevS = prevScoresBuf.baseAddress!
                                                    var prevM = prevMatchesBuf.baseAddress!
                                                    var prevG = prevGainsBuf.baseAddress!
                                                    var prevR = prevRunsBuf.baseAddress!
                                                    var curS = scoresBuf.baseAddress!
                                                    var curM = matchesBuf.baseAddress!
                                                    var curG = gainsBuf.baseAddress!
                                                    var curR = runsBuf.baseAddress!
                                                    let mergedPtr = mergedBuf.baseAddress!
                                                    let vidPtr = vidBuf.baseAddress!
                                                    let wPtr = weightBuf.baseAddress!

                                                    prevS.assign(repeating: 0, count: dpCount)
                                                    prevM.assign(repeating: 0, count: dpCount)
                                                    prevG.assign(repeating: 0, count: dpCount)
                                                    prevR.assign(repeating: 0, count: dpCount)

                                                    for row in 1...tail.count {
                                                        let pairHits = rowPairMatches[row - 1]
                                                        let hasPairMatches = !pairHits.isEmpty
                                                        if hasPairMatches {
                                                            for hit in pairHits {
                                                                mergedPtr[hit.column] = hit.merged
                                                            }
                                                        }

                                                        rows[row - 1].withUnsafeBufferPointer { simBuf in
                                                            let simPtr = simBuf.baseAddress!
                                                            curS[0] = 0
                                                            curM[0] = 0
                                                            curG[0] = 0
                                                            curR[0] = 0
                                                            var prevDiagScore = 0.0
                                                            var leftScore = 0.0

                                                            for column in 1...n {
                                                                let prevUpScore = prevS[column]
                                                                let vid = vidPtr[column - 1]
                                                                let s = simPtr[vid]
                                                                let merged = hasPairMatches ? mergedPtr[column] : 0.0

                                                                if s == 0 && merged == 0 && prevDiagScore == 0 && prevUpScore == 0 && leftScore == 0 {
                                                                    curS[column] = 0
                                                                    curM[column] = 0
                                                                    curG[column] = 0
                                                                    curR[column] = 0
                                                                    prevDiagScore = 0
                                                                    continue
                                                                }

                                                                let isAhead = column > currentPosition
                                                                let step = s > 0 ? s : -mismatchPenalty
                                                                let diagonal = prevDiagScore + step
                                                                var score = 0.0
                                                                var matched = 0
                                                                var gain = 0.0
                                                                var run = 0
                                                                if diagonal > score {
                                                                    score = diagonal
                                                                    matched = prevM[column - 1] + (s > 0 ? 1 : 0)
                                                                    gain = prevG[column - 1] + (isAhead && s > 0 ? s : 0)
                                                                    run = ((prevR[column - 1] << 1) | (s > 0 ? 1 : 0)) & 0b111
                                                                }
                                                                // One spoken word for two script words ("topic" for "to pick").
                                                                let viaMerge = (merged > 0 && column >= 2) ? prevS[column - 2] + merged : -Double.infinity
                                                                if viaMerge > score {
                                                                    score = viaMerge
                                                                    matched = prevM[column - 2] + 2
                                                                    gain = prevG[column - 2] + (isAhead ? merged : 0)
                                                                    run = ((prevR[column - 2] << 2) | 0b11) & 0b111
                                                                }
                                                                let skipSpoken = prevUpScore - spokenGapPenalty
                                                                if skipSpoken > score {
                                                                    score = skipSpoken
                                                                    matched = prevM[column]
                                                                    gain = prevG[column]
                                                                    run = prevR[column]
                                                                }
                                                                let skipScript = leftScore - scriptGapPenalty
                                                                if skipScript > score {
                                                                    score = skipScript
                                                                    matched = curM[column - 1]
                                                                    gain = curG[column - 1]
                                                                    run = 0
                                                                }
                                                                curS[column] = score
                                                                curM[column] = matched
                                                                curG[column] = gain
                                                                curR[column] = run
                                                                prevDiagScore = prevUpScore
                                                                leftScore = score

                                                                // A function word only says where the reader is when it continues real
                                                                // matches: 2 of the last 3 script steps. Otherwise an ad-lib's stray "the"
                                                                // could pull the highlight ahead ("…surprised [how quickly] the").
                                                                if row >= firstEndRow, (s > 0 && score == diagonal) || score == viaMerge {
                                                                    let endWeight = wPtr[vid]
                                                                    if endWeight >= 1 || run.nonzeroBitCount >= 2 || column - 1 == currentPosition {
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

                                                        if hasPairMatches {
                                                            for hit in pairHits {
                                                                mergedPtr[hit.column] = 0
                                                            }
                                                        }

                                                        swap(&curS, &prevS)
                                                        swap(&curM, &prevM)
                                                        swap(&curG, &prevG)
                                                        swap(&curR, &prevR)
                                                    }
                                                }
                                            }
                                        }
                                    }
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

    /// Cached 1-based DP columns where a spoken word matches two concatenated script tokens.
    private mutating func pairMatches(for word: String) -> [(column: Int, merged: Double)] {
        let wordCount = word.count
        guard wordCount >= 4, let wordFirst = word.first else { return [] }
        if let cached = pairMatchCache[word] {
            return cached
        }
        var matches: [(column: Int, merged: Double)] = []
        if let candidateIDs = pairVocabIndicesByFirst[wordFirst] {
            for pid in candidateIDs {
                let pairCount = pairVocabCounts[pid]
                guard abs(pairCount - wordCount) <= max(1, pairCount / 4) else { continue }
                let sim = Self.similarity(word, pairVocabulary[pid], spokenCount: wordCount, scriptCount: pairCount)
                guard sim > 0 else { continue }
                for column in pairColumnsByTextID[pid] {
                    matches.append((column, sim * pairWeights[column - 1]))
                }
            }
        }
        if pairMatchCache.count > 4096 { pairMatchCache.removeAll(keepingCapacity: true) }
        pairMatchCache[word] = matches
        return matches
    }

    /// Similarity of one spoken word to every script vocabulary entry (0 = no match).
    private mutating func similarities(for word: String, allowPrefix: Bool) -> [Double] {
        let wordCount = word.count
        var row: [Double]
        if let cached = similarityCache[word] {
            guard allowPrefix, wordCount >= 3 else { return cached }
            row = cached
        } else {
            row = [Double](repeating: 0, count: vocabulary.count)
            for index in vocabulary.indices {
                let sim = Self.similarity(
                    word,
                    vocabulary[index],
                    spokenCount: wordCount,
                    scriptCount: vocabularyCounts[index]
                )
                if sim > 0 {
                    row[index] = sim * vocabularyWeights[index]
                }
            }
            if similarityCache.count > 4096 { similarityCache.removeAll(keepingCapacity: true) }
            similarityCache[word] = row
        }
        // The newest word may still be in progress ("presen…").
        if allowPrefix, wordCount >= 3 {
            for index in vocabulary.indices where row[index] == 0 && vocabularyCounts[index] >= wordCount && vocabulary[index].hasPrefix(word) {
                row[index] = 0.5 * vocabularyWeights[index]
            }
        }
        return row
    }

    private static func similarity(_ spoken: String, _ script: String) -> Double {
        similarity(spoken, script, spokenCount: spoken.count, scriptCount: script.count)
    }

    private static func similarity(_ spoken: String, _ script: String, spokenCount: Int, scriptCount: Int) -> Double {
        if spoken == script { return 1 }
        let shorter = min(spokenCount, scriptCount)
        let longer = max(spokenCount, scriptCount)
        let threshold = max(1, longer / 4)
        guard shorter >= 4, longer - shorter <= threshold else { return 0 }
        return boundedEditDistance(spoken, script, maxDistance: threshold) <= threshold ? 0.7 : 0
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

    private static func isSimpleASCII(_ string: String) -> Bool {
        for byte in string.utf8 where byte >= 128 || byte == 13 {
            return false
        }
        return true
    }

    private static func boundedEditDistance(_ first: String, _ second: String, maxDistance: Int) -> Int {
        if isSimpleASCII(first), isSimpleASCII(second) {
            return boundedEditDistanceElements(Array(first.utf8), Array(second.utf8), maxDistance: maxDistance)
        }
        return boundedEditDistanceElements(Array(first), Array(second), maxDistance: maxDistance)
    }

    private static func boundedEditDistanceElements<Element: Equatable>(
        _ first: [Element],
        _ second: [Element],
        maxDistance: Int
    ) -> Int {
        let firstCount = first.count
        let secondCount = second.count
        guard firstCount > 0 else { return secondCount }
        guard secondCount > 0 else { return firstCount }
        if abs(firstCount - secondCount) > maxDistance { return maxDistance + 1 }
        var row = Array(0...secondCount)
        return first.withUnsafeBufferPointer { aBuf in
            second.withUnsafeBufferPointer { bBuf in
                row.withUnsafeMutableBufferPointer { rBuf in
                    let a = aBuf.baseAddress!
                    let b = bBuf.baseAddress!
                    let r = rBuf.baseAddress!
                    for firstIndex in 1...firstCount {
                        let aElem = a[firstIndex - 1]
                        var previous = r[0]
                        r[0] = firstIndex
                        var rowMin = firstIndex
                        for secondIndex in 1...secondCount {
                            let temporary = r[secondIndex]
                            let cell: Int
                            if aElem == b[secondIndex - 1] {
                                cell = previous
                            } else {
                                let m = previous < temporary ? previous : temporary
                                let left = r[secondIndex - 1]
                                cell = (m < left ? m : left) + 1
                            }
                            r[secondIndex] = cell
                            if cell < rowMin { rowMin = cell }
                            previous = temporary
                        }
                        if rowMin > maxDistance { return maxDistance + 1 }
                    }
                    return r[secondCount]
                }
            }
        }
    }

    static func editDistance(_ first: String, _ second: String) -> Int {
        let maxPossible = max(first.utf8.count, second.utf8.count)
        if isSimpleASCII(first), isSimpleASCII(second) {
            return boundedEditDistanceElements(Array(first.utf8), Array(second.utf8), maxDistance: maxPossible)
        }
        return boundedEditDistanceElements(Array(first), Array(second), maxDistance: maxPossible)
    }
}

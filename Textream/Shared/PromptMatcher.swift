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
nonisolated enum PromptMatchEvent: Equatable, Sendable {
    case unchanged
    case advanced(from: Int, to: Int)
    case retake(from: Int, to: Int)
    case jumped(from: Int, to: Int)

    var isRetake: Bool {
        if case .retake = self { return true }
        return false
    }
}

nonisolated struct PromptMatcher: Sendable {
    private(set) var source: PromptScript
    private(set) var recognizedCharacterCount: Int
    private(set) var matchStartOffset: Int
    var smartRetakeEnabled: Bool
    private let speechAliases: [String: [String]]
    private let compiledAliases: CompiledSpeechAliases

    /// Readable script tokens in reading order. A contraction in the script
    /// ("don't") becomes two tokens that point at the same word.
    private let tokens: [Token]
    private let tokenVocabularyIDs: [Int]
    private let vocabulary: [String]
    private let vocabularyWeights: [Double]
    /// Deduplicated adjacent script token pairs ("to"+"pick") so one spoken word can
    /// match two script words ("topic" / "to pick", "backlog" / "back log"). Index 0 is
    /// an empty sentinel used for token column 0 (which has no preceding token).
    private let pairVocabulary: [MergedPair]
    private let pairVocabularyIDs: [Int]
    /// Tokens read so far; the highlight sits at the start of `tokens[position]`.
    private var position: Int
    /// A far jump target waiting for a second agreeing partial.
    private var pendingJump: Int?
    private var similarityCache: [String: [Double]] = [:]
    private var pairSimilarityCache: [String: CachedMergedRow] = [:]
    /// Reusable Smith–Waterman DP rows to avoid per-partial heap churn on large scripts.
    private var dpPrevious: [DPCell]
    private var dpCurrent: [DPCell]
    /// Newest spoken words from before the current transcript began. Recognizers restart
    /// sessions, and on-device recognition also drops its transcript mid-session after a
    /// pause; prepending these keeps alignment context instead of re-acquiring from nothing.
    /// Stored in raw canonical tokens so `startsOver` and cross-restart multi-token aliases stay exact.
    private var carriedTail: [String] = []
    private var lastTail: [String] = []
    private var lastHeard: [String] = []

    private struct Token: Sendable { let word: Int }
    private struct MergedPair: Sendable { let text: String; let count: Int; let first: Character?; let weight: Double }
    private struct PairKey: Hashable, Sendable { let prevID: Int; let currID: Int }
    private enum CachedMergedRow: Sendable {
        case noMatch
        case scores([Double])
    }
    private struct DPCell: Sendable {
        var score: Double = 0
        var matches: Int = 0
        var gain: Double = 0
        var run: Int = 0
    }
    /// `gain` sums the matches past the current position: the evidence that the reader
    /// actually moved, as opposed to re-confirming what was already read.
    /// `runnerUp` is the best score ending somewhere else in the script; a far jump
    /// needs a clear margin over it, so a repeated sentence can't teleport the reader.
    private struct Candidate: Sendable { let position: Int; let score: Double; let gain: Double; let matches: Int; var runnerUp = 0.0 }

    private struct AliasSequenceRule: Sendable {
        let aliasTokens: [String]
        let targetTokens: [String]
    }

    private struct CompiledSpeechAliases: Sendable {
        static let empty = CompiledSpeechAliases(
            singleTokenToVocabIDs: [:],
            singleTokenAliasList: [],
            singleTokenToPairIDs: [:],
            sequenceRulesByFirstToken: [:],
            maxAliasLength: 1
        )

        let singleTokenToVocabIDs: [String: [Int]]
        let singleTokenAliasList: [(alias: String, vocabIDs: [Int])]
        let singleTokenToPairIDs: [String: [Int]]
        let sequenceRulesByFirstToken: [String: [AliasSequenceRule]]
        let maxAliasLength: Int

        var hasSequenceRules: Bool { !sequenceRulesByFirstToken.isEmpty }

        /// Single-pass greedy longest-match rewrite over a bounded tail slice of raw canonical tokens.
        /// Never re-scans emitted tokens, eliminating any possibility of cyclic or cascading expansion.
        func normalize(_ rawTokens: [String], suffixLimit: Int) -> [String] {
            guard !sequenceRulesByFirstToken.isEmpty, !rawTokens.isEmpty else {
                return Array(rawTokens.suffix(suffixLimit))
            }
            let rawWindowCount = suffixLimit + maxAliasLength * 2
            let window = Array(rawTokens.suffix(rawWindowCount))
            var rewritten: [String] = []
            rewritten.reserveCapacity(window.count)
            var index = 0
            while index < window.count {
                if let rules = sequenceRulesByFirstToken[window[index]] {
                    var matchedRule: AliasSequenceRule?
                    for rule in rules {
                        let len = rule.aliasTokens.count
                        guard index + len <= window.count else { continue }
                        var equals = true
                        for offset in 1..<len {
                            if window[index + offset] != rule.aliasTokens[offset] {
                                equals = false
                                break
                            }
                        }
                        if equals {
                            matchedRule = rule
                            break
                        }
                    }
                    if let matchedRule {
                        rewritten.append(contentsOf: matchedRule.targetTokens)
                        index += matchedRule.aliasTokens.count
                        continue
                    }
                }
                rewritten.append(window[index])
                index += 1
            }
            return Array(rewritten.suffix(suffixLimit))
        }

        private static let possessiveTrimSet = CharacterSet.alphanumerics
            .union(CharacterSet(charactersIn: "'"))
            .inverted

        /// Compiles script-filtered alias rules in $O(A + N)$ using existing vocabulary & pair maps
        /// plus at most one linear pass over `tokenVocabularyIDs` for 3+-token terms & literal alias collision checks.
        static func compile(
            speechAliases: [String: [String]],
            vocabulary: [String],
            vocabularyIDs: [String: Int],
            tokenVocabularyIDs: [Int],
            pairIDsByKey: [PairKey: Int],
            sourceWords: [PromptWord]
        ) -> CompiledSpeechAliases {
            guard !speechAliases.isEmpty, !tokenVocabularyIDs.isEmpty else { return .empty }

            // Map base singular stem -> possessive vocabulary IDs present in script (e.g. "NVIDIA's" -> "nvidias").
            // Fast-skip non-apostrophe words (~99.5% of script) to avoid main-thread allocations on 10k-word scripts.
            let possessiveTrimSet = Self.possessiveTrimSet
            var possessiveVocabIDsByStem: [String: [Int]] = [:]
            for word in sourceWords where !word.isAnnotation {
                guard word.text.contains("'") || word.text.contains("’") else { continue }
                let lowered = word.text.lowercased().replacingOccurrences(of: "’", with: "'")
                let trimmed = lowered.trimmingCharacters(in: possessiveTrimSet)
                guard trimmed.hasSuffix("'s"), trimmed.count > 2 else { continue }
                let stemTokens = PromptMatcher.canonicalTokens(String(trimmed.dropLast(2)))
                let fullTokens = PromptMatcher.canonicalTokens(trimmed)
                if stemTokens.count == 1, fullTokens.count == 1,
                   let fullID = vocabularyIDs[fullTokens[0]],
                   fullTokens[0] != stemTokens[0] {
                    if !(possessiveVocabIDsByStem[stemTokens[0]]?.contains(fullID) ?? false) {
                        possessiveVocabIDsByStem[stemTokens[0], default: []].append(fullID)
                    }
                }
            }

            struct ParsedTermEntry {
                let termTokens: [String]
                let termVocabIDs: [Int]
                let singleWordTargetVocabIDs: [Int]
                let pairIDs: [Int]
                let aliases: [[String]]
            }

            var parsedEntries: [ParsedTermEntry] = []
            var sequencesToVerifyInScript: Set<[Int]> = []

            for term in speechAliases.keys.sorted() {
                guard let rawAliases = speechAliases[term], !rawAliases.isEmpty else { continue }
                let termTokens = PromptMatcher.canonicalTokens(term)
                guard !termTokens.isEmpty, termTokens.count <= PronunciationEntryLimits.maxSplitTermTokens else { continue }

                var parsedAliases: [[String]] = []
                for rawAlias in rawAliases.prefix(PronunciationEntryLimits.maxAliasesPerEntry) {
                    let aliasTokens = PromptMatcher.canonicalTokens(rawAlias)
                    guard !aliasTokens.isEmpty,
                          aliasTokens.count <= PronunciationEntryLimits.maxAliasTokens,
                          aliasTokens != termTokens else { continue }
                    parsedAliases.append(aliasTokens)
                }
                guard !parsedAliases.isEmpty else { continue }

                if termTokens.count == 1 {
                    var targetIDs: [Int] = []
                    if let exactID = vocabularyIDs[termTokens[0]] {
                        targetIDs.append(exactID)
                    }
                    if let possessiveIDs = possessiveVocabIDsByStem[termTokens[0]] {
                        for pid in possessiveIDs where !targetIDs.contains(pid) {
                            targetIDs.append(pid)
                        }
                    }
                    guard !targetIDs.isEmpty else { continue }
                    for aliasTokens in parsedAliases where aliasTokens.count >= 2 {
                        let ids = aliasTokens.compactMap { vocabularyIDs[$0] }
                        if ids.count == aliasTokens.count {
                            sequencesToVerifyInScript.insert(ids)
                        }
                    }
                    parsedEntries.append(
                        ParsedTermEntry(
                            termTokens: termTokens,
                            termVocabIDs: targetIDs.prefix(1).map { $0 },
                            singleWordTargetVocabIDs: targetIDs,
                            pairIDs: [],
                            aliases: parsedAliases
                        )
                    )
                } else if termTokens.count == 2 {
                    guard let id0 = vocabularyIDs[termTokens[0]] else { continue }
                    var matchedPairIDs: [Int] = []
                    if let id1 = vocabularyIDs[termTokens[1]],
                       let exactPairID = pairIDsByKey[PairKey(prevID: id0, currID: id1)] {
                        matchedPairIDs.append(exactPairID)
                    }
                    if let poss1IDs = possessiveVocabIDsByStem[termTokens[1]] {
                        for pid1 in poss1IDs {
                            if let possPairID = pairIDsByKey[PairKey(prevID: id0, currID: pid1)],
                               !matchedPairIDs.contains(possPairID) {
                                matchedPairIDs.append(possPairID)
                            }
                        }
                    }
                    guard !matchedPairIDs.isEmpty else { continue }
                    for aliasTokens in parsedAliases where aliasTokens.count >= 2 {
                        let ids = aliasTokens.compactMap { vocabularyIDs[$0] }
                        if ids.count == aliasTokens.count {
                            sequencesToVerifyInScript.insert(ids)
                        }
                    }
                    let id1Rep = vocabularyIDs[termTokens[1]] ?? possessiveVocabIDsByStem[termTokens[1]]?.first ?? id0
                    parsedEntries.append(
                        ParsedTermEntry(
                            termTokens: termTokens,
                            termVocabIDs: [id0, id1Rep],
                            singleWordTargetVocabIDs: [],
                            pairIDs: matchedPairIDs,
                            aliases: parsedAliases
                        )
                    )
                } else {
                    let ids = termTokens.compactMap { vocabularyIDs[$0] }
                    guard ids.count == termTokens.count else { continue }
                    sequencesToVerifyInScript.insert(ids)
                    for aliasTokens in parsedAliases where aliasTokens.count >= 2 {
                        let aliasIDs = aliasTokens.compactMap { vocabularyIDs[$0] }
                        if aliasIDs.count == aliasTokens.count {
                            sequencesToVerifyInScript.insert(aliasIDs)
                        }
                    }
                    parsedEntries.append(
                        ParsedTermEntry(
                            termTokens: termTokens,
                            termVocabIDs: ids,
                            singleWordTargetVocabIDs: [],
                            pairIDs: [],
                            aliases: parsedAliases
                        )
                    )
                }
            }

            guard !parsedEntries.isEmpty else { return .empty }

            // Single O(N) pass to verify 3+-token term presence & literal multi-token alias collisions.
            var presentSequences: Set<[Int]> = []
            if !sequencesToVerifyInScript.isEmpty {
                var byFirstID: [Int: [[Int]]] = [:]
                for seq in sequencesToVerifyInScript {
                    guard let first = seq.first else { continue }
                    byFirstID[first, default: []].append(seq)
                }
                let n = tokenVocabularyIDs.count
                for i in 0..<n {
                    guard let candidates = byFirstID[tokenVocabularyIDs[i]] else { continue }
                    for seq in candidates where !presentSequences.contains(seq) {
                        let len = seq.count
                        guard i + len <= n else { continue }
                        var match = true
                        for k in 1..<len {
                            if tokenVocabularyIDs[i + k] != seq[k] {
                                match = false
                                break
                            }
                        }
                        if match {
                            presentSequences.insert(seq)
                        }
                    }
                }
            }

            var singleToVocab: [String: [Int]] = [:]
            var singleToPair: [String: [Int]] = [:]
            var sequenceByFirst: [String: [AliasSequenceRule]] = [:]
            var seenSequenceAliasTarget: [[String]: [String]] = [:]
            var syntheticTokenCounter = 0
            var maxAliasLen = 1

            func appendUnique(_ id: Int, into map: inout [String: [Int]], key: String) {
                if var list = map[key] {
                    if !list.contains(id) {
                        list.append(id)
                        map[key] = list
                    }
                } else {
                    map[key] = [id]
                }
            }

            for entry in parsedEntries {
                if entry.termTokens.count >= 3 && !presentSequences.contains(entry.termVocabIDs) {
                    continue
                }
                for aliasTokens in entry.aliases {
                    if aliasTokens.count == 1 {
                        let aliasWord = aliasTokens[0]
                        if entry.termTokens.count == 1 {
                            for id in entry.singleWordTargetVocabIDs {
                                appendUnique(id, into: &singleToVocab, key: aliasWord)
                            }
                        } else if entry.termTokens.count == 2 {
                            for pairID in entry.pairIDs {
                                appendUnique(pairID, into: &singleToPair, key: aliasWord)
                            }
                        } else if entry.termTokens.count >= 3, vocabularyIDs[aliasWord] == nil {
                            if seenSequenceAliasTarget[aliasTokens] == nil {
                                seenSequenceAliasTarget[aliasTokens] = entry.termTokens
                                sequenceByFirst[aliasWord, default: []].append(
                                    AliasSequenceRule(aliasTokens: aliasTokens, targetTokens: entry.termTokens)
                                )
                            }
                        }
                    } else {
                        // Multi-token alias: skip destructive rewrite if alias sequence literally occurs in script.
                        let aliasIDs = aliasTokens.compactMap { vocabularyIDs[$0] }
                        if aliasIDs.count == aliasTokens.count && presentSequences.contains(aliasIDs) {
                            continue
                        }
                        if entry.termTokens.count <= 2 {
                            // Map multi-token aliases for 1- and 2-token script terms to a synthetic non-vocabulary
                            // token (`\u{1F}a:<id>`). This avoids literal-word bleed when two active terms share an
                            // alias AND links both base & possessive script forms (e.g. "API" + "API's") in O(1).
                            let syntheticKey: String
                            if let existingTarget = seenSequenceAliasTarget[aliasTokens],
                               existingTarget.count == 1,
                               existingTarget[0].first == "\u{1F}" {
                                syntheticKey = existingTarget[0]
                            } else if seenSequenceAliasTarget[aliasTokens] == nil {
                                syntheticKey = "\u{1F}a:\(syntheticTokenCounter)"
                                syntheticTokenCounter += 1
                                seenSequenceAliasTarget[aliasTokens] = [syntheticKey]
                                sequenceByFirst[aliasTokens[0], default: []].append(
                                    AliasSequenceRule(aliasTokens: aliasTokens, targetTokens: [syntheticKey])
                                )
                                maxAliasLen = max(maxAliasLen, aliasTokens.count)
                            } else {
                                continue
                            }
                            if entry.termTokens.count == 1 {
                                for id in entry.singleWordTargetVocabIDs {
                                    appendUnique(id, into: &singleToVocab, key: syntheticKey)
                                }
                            } else {
                                for pairID in entry.pairIDs {
                                    appendUnique(pairID, into: &singleToPair, key: syntheticKey)
                                }
                            }
                        } else if seenSequenceAliasTarget[aliasTokens] == nil {
                            seenSequenceAliasTarget[aliasTokens] = entry.termTokens
                            sequenceByFirst[aliasTokens[0], default: []].append(
                                AliasSequenceRule(aliasTokens: aliasTokens, targetTokens: entry.termTokens)
                            )
                            maxAliasLen = max(maxAliasLen, aliasTokens.count)
                        }
                    }
                }
            }

            for key in sequenceByFirst.keys {
                sequenceByFirst[key]?.sort { lhs, rhs in
                    if lhs.aliasTokens.count != rhs.aliasTokens.count {
                        return lhs.aliasTokens.count > rhs.aliasTokens.count
                    }
                    return lhs.targetTokens.count > rhs.targetTokens.count
                }
            }

            let aliasList = singleToVocab
                .keys
                .filter { $0.first != "\u{1F}" }
                .sorted()
                .compactMap { alias -> (alias: String, vocabIDs: [Int])? in
                    guard let ids = singleToVocab[alias], !ids.isEmpty else { return nil }
                    return (alias, ids)
                }

            return CompiledSpeechAliases(
                singleTokenToVocabIDs: singleToVocab,
                singleTokenAliasList: aliasList,
                singleTokenToPairIDs: singleToPair,
                sequenceRulesByFirstToken: sequenceByFirst,
                maxAliasLength: maxAliasLen
            )
        }
    }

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

    init(
        source: PromptScript,
        startingAt offset: Int = 0,
        smartRetakeEnabled: Bool = false,
        speechAliases: [String: [String]] = [:]
    ) {
        self.source = source
        self.smartRetakeEnabled = smartRetakeEnabled
        self.speechAliases = speechAliases
        var vocabularyIDs: [String: Int] = [:]
        var vocabulary: [String] = []
        var tokens: [Token] = []
        var tokenVocabularyIDs: [Int] = []
        for word in source.words where !word.isAnnotation {
            for text in Self.canonicalTokens(word.text) {
                let id = vocabularyIDs[text] ?? {
                    vocabulary.append(text)
                    vocabularyIDs[text] = vocabulary.count - 1
                    return vocabulary.count - 1
                }()
                tokens.append(Token(word: word.id))
                tokenVocabularyIDs.append(id)
            }
        }
        self.tokens = tokens
        self.tokenVocabularyIDs = tokenVocabularyIDs
        self.vocabulary = vocabulary
        vocabularyWeights = vocabulary.map(Self.weight)
        let weights = vocabularyWeights
        var pairIDsByKey: [PairKey: Int] = [:]
        var builtPairVocabulary: [MergedPair] = [MergedPair(text: "", count: 0, first: nil, weight: 0)]
        var builtPairVocabularyIDs: [Int] = []
        builtPairVocabularyIDs.reserveCapacity(tokens.count)
        for index in tokens.indices {
            if index == 0 {
                builtPairVocabularyIDs.append(0)
            } else {
                let prevID = tokenVocabularyIDs[index - 1]
                let currID = tokenVocabularyIDs[index]
                let key = PairKey(prevID: prevID, currID: currID)
                if let existingID = pairIDsByKey[key] {
                    builtPairVocabularyIDs.append(existingID)
                } else {
                    let text = vocabulary[prevID] + vocabulary[currID]
                    let newID = builtPairVocabulary.count
                    builtPairVocabulary.append(
                        MergedPair(
                            text: text,
                            count: text.count,
                            first: text.first,
                            weight: weights[prevID] + weights[currID]
                        )
                    )
                    pairIDsByKey[key] = newID
                    builtPairVocabularyIDs.append(newID)
                }
            }
        }
        pairVocabulary = builtPairVocabulary
        pairVocabularyIDs = builtPairVocabularyIDs
        compiledAliases = speechAliases.isEmpty
            ? .empty
            : CompiledSpeechAliases.compile(
                speechAliases: speechAliases,
                vocabulary: vocabulary,
                vocabularyIDs: vocabularyIDs,
                tokenVocabularyIDs: tokenVocabularyIDs,
                pairIDsByKey: pairIDsByKey,
                sourceWords: source.words
            )
        dpPrevious = [DPCell](repeating: DPCell(), count: tokens.count + 1)
        dpCurrent = [DPCell](repeating: DPCell(), count: tokens.count + 1)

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
        let keepAliases = speechAliases
        self = PromptMatcher(
            source: source,
            startingAt: offset,
            smartRetakeEnabled: keepRetakeSetting,
            speechAliases: keepAliases
        )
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
        let rawHeard = Self.canonicalTokens(transcript)
        guard !rawHeard.isEmpty else { return .unchanged }
        let previousOffset = recognizedCharacterCount
        // A partial that starts over is a new utterance: carry the words heard just
        // before it, not the context from when the session began.
        // Always evaluate `startsOver` on raw canonical tokens so completing a
        // multi-token alias never shrinks `heard.count` and triggers a false reset.
        if Self.startsOver(rawHeard, after: lastHeard) {
            carriedTail = lastTail
        }
        lastHeard = rawHeard
        let rawTailCap = compiledAliases.hasSequenceRules
            ? (Self.tailLength + compiledAliases.maxAliasLength * 2)
            : Self.tailLength
        let rawSpokenWindow = Array((carriedTail + rawHeard).suffix(rawTailCap))
        lastTail = rawSpokenWindow
        let spoken = compiledAliases.normalize(rawSpokenWindow, suffixLimit: Self.tailLength)
        guard !tokens.isEmpty,
              let best = bestCandidate(for: spoken) else {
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
           let retakeEvent = detectSmartRetake(rawHeard: rawHeard, previousOffset: previousOffset) {
            return retakeEvent
        }

        if distance <= 0 && distance >= -Self.backwardSlack {
            return .unchanged   // nothing new; a pending far jump stays pending
        }

        let evidence = distance > 0 ? best.gain : best.score
        guard evidence >= Self.farScore, best.matches >= Self.farMatches,
              best.score - best.runnerUp >= Self.farUniqueness,
              recentSpeechAgrees(with: best.position, rawHeard: rawHeard) else {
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
        rawHeard: [String],
        previousOffset: Int
    ) -> PromptMatchEvent? {
        let recentTokens = compiledAliases.normalize(rawHeard, suffixLimit: Self.recentLength)
        guard recentTokens.count >= Self.retakeMatches,
              let recent = bestCandidate(for: recentTokens) else {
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
        rawHeard: [String],
        minMatches: Int = farMatches,
        minUniqueness: Double = farUniqueness
    ) -> Bool {
        let recentTokens = compiledAliases.normalize(rawHeard, suffixLimit: Self.recentLength)
        guard recentTokens.count >= minMatches || rawHeard.count >= minMatches,
              let recent = bestCandidate(for: recentTokens) else { return false }
        return abs(recent.position - target) <= 2 && recent.score - recent.runnerUp >= minUniqueness
    }

    // MARK: - Alignment

    private mutating func bestCandidate(for tail: [String]) -> Candidate? {
        let n = tokens.count
        guard !tail.isEmpty, n > 0 else { return nil }
        let rows = tail.enumerated().map { index, word in
            similarities(for: word, allowPrefix: index == tail.count - 1)
        }
        let mergedRows = tail.map { mergedSimilarities(for: $0) }
        let currentPosition = position
        let mismatchPenalty = Self.mismatchPenalty
        let spokenGapPenalty = Self.spokenGapPenalty
        let scriptGapPenalty = Self.scriptGapPenalty
        let vocabIDs = tokenVocabularyIDs
        let pairVocabIDs = pairVocabularyIDs
        let weights = vocabularyWeights
        let zeroCell = DPCell()

        var prevCells: [DPCell] = []
        var curCells: [DPCell] = []
        swap(&prevCells, &dpPrevious)
        swap(&curCells, &dpCurrent)
        defer {
            swap(&prevCells, &dpPrevious)
            swap(&curCells, &dpCurrent)
        }
        if prevCells.count != n + 1 {
            prevCells = [DPCell](repeating: zeroCell, count: n + 1)
        } else {
            prevCells.withUnsafeMutableBufferPointer { buf in
                for i in 0...n { buf[i] = zeroCell }
            }
        }
        if curCells.count != n + 1 {
            curCells = [DPCell](repeating: zeroCell, count: n + 1)
        } else {
            curCells.withUnsafeMutableBufferPointer { buf in
                for i in 0...n { buf[i] = zeroCell }
            }
        }

        var best: Candidate?
        var bestAdjusted = -Double.infinity
        var ends: [(position: Int, score: Double)] = []
        // Only alignments ending on one of the newest words describe where the
        // reader is now; older ends describe where they were.
        let firstEndRow = max(1, tail.count - 2)

        vocabIDs.withUnsafeBufferPointer { vocabIDsBuf in
            pairVocabIDs.withUnsafeBufferPointer { pairVocabIDsBuf in
                weights.withUnsafeBufferPointer { weightsBuf in
                    for row in 1...tail.count {
                        let similarity = rows[row - 1]
                        let mergedRow = mergedRows[row - 1]
                        let trackEndRow = row >= firstEndRow

                        similarity.withUnsafeBufferPointer { simBuf in
                            prevCells.withUnsafeBufferPointer { prevBuf in
                                curCells.withUnsafeMutableBufferPointer { curBuf in
                                    if let mergedRow {
                                        mergedRow.withUnsafeBufferPointer { mergedBuf in
                                            Self.stepRow(
                                                n: n,
                                                currentPosition: currentPosition,
                                                mismatchPenalty: mismatchPenalty,
                                                spokenGapPenalty: spokenGapPenalty,
                                                scriptGapPenalty: scriptGapPenalty,
                                                trackEndRow: trackEndRow,
                                                vocabIDsBuf: vocabIDsBuf,
                                                pairVocabIDsBuf: pairVocabIDsBuf,
                                                weightsBuf: weightsBuf,
                                                simBuf: simBuf,
                                                mergedBuf: mergedBuf,
                                                prevBuf: prevBuf,
                                                curBuf: &curBuf,
                                                ends: &ends,
                                                bestAdjusted: &bestAdjusted,
                                                best: &best
                                            )
                                        }
                                    } else {
                                        Self.stepRow(
                                            n: n,
                                            currentPosition: currentPosition,
                                            mismatchPenalty: mismatchPenalty,
                                            spokenGapPenalty: spokenGapPenalty,
                                            scriptGapPenalty: scriptGapPenalty,
                                            trackEndRow: trackEndRow,
                                            vocabIDsBuf: vocabIDsBuf,
                                            pairVocabIDsBuf: pairVocabIDsBuf,
                                            weightsBuf: weightsBuf,
                                            simBuf: simBuf,
                                            mergedBuf: nil,
                                            prevBuf: prevBuf,
                                            curBuf: &curBuf,
                                            ends: &ends,
                                            bestAdjusted: &bestAdjusted,
                                            best: &best
                                        )
                                    }
                                }
                            }
                        }
                        swap(&curCells, &prevCells)
                    }
                }
            }
        }
        if let position = best?.position {
            best?.runnerUp = ends.lazy.filter { abs($0.position - position) > 8 }.map(\.score).max() ?? 0
        }
        return best
    }

    private static func stepRow(
        n: Int,
        currentPosition: Int,
        mismatchPenalty: Double,
        spokenGapPenalty: Double,
        scriptGapPenalty: Double,
        trackEndRow: Bool,
        vocabIDsBuf: UnsafeBufferPointer<Int>,
        pairVocabIDsBuf: UnsafeBufferPointer<Int>,
        weightsBuf: UnsafeBufferPointer<Double>,
        simBuf: UnsafeBufferPointer<Double>,
        mergedBuf: UnsafeBufferPointer<Double>?,
        prevBuf: UnsafeBufferPointer<DPCell>,
        curBuf: inout UnsafeMutableBufferPointer<DPCell>,
        ends: inout [(position: Int, score: Double)],
        bestAdjusted: inout Double,
        best: inout Candidate?
    ) {
        let zeroCell = DPCell()
        curBuf[0] = zeroCell
        var leftCell = zeroCell
        var prevDiagCell = zeroCell

        for column in 1...n {
            let colIdx = column - 1
            let vocabID = vocabIDsBuf[colIdx]
            let s = simBuf[vocabID]
            let prevUpCell = prevBuf[column]

            // One spoken word for two script words ("topic" for "to pick").
            var merged = 0.0
            if let mergedBuf, column >= 2 {
                merged = mergedBuf[pairVocabIDsBuf[colIdx]]
            }

            // Exact zero-cell fast path: when no transition can produce a
            // positive score, the cell evaluates to zeroCell and cannot
            // record an alignment end.
            if s == 0 && merged == 0
                && prevDiagCell.score <= mismatchPenalty
                && prevUpCell.score <= spokenGapPenalty
                && leftCell.score <= scriptGapPenalty {
                if curBuf[column].score != 0 {
                    curBuf[column] = zeroCell
                }
                leftCell = zeroCell
                prevDiagCell = prevUpCell
                continue
            }

            let isAhead = column > currentPosition
            let step = s > 0 ? s : -mismatchPenalty
            let diagonal = prevDiagCell.score + step
            var score = 0.0
            var matched = 0
            var gain = 0.0
            var run = 0
            if diagonal > score {
                score = diagonal
                matched = prevDiagCell.matches + (s > 0 ? 1 : 0)
                gain = prevDiagCell.gain + (isAhead && s > 0 ? s : 0)
                run = ((prevDiagCell.run << 1) | (s > 0 ? 1 : 0)) & 0b111
            }
            let viaMerge = merged > 0 ? prevBuf[column - 2].score + merged : -Double.infinity
            if viaMerge > score {
                let prevTwo = prevBuf[column - 2]
                score = viaMerge
                matched = prevTwo.matches + 2
                gain = prevTwo.gain + (isAhead ? merged : 0)
                run = ((prevTwo.run << 2) | 0b11) & 0b111
            }
            let skipSpoken = prevUpCell.score - spokenGapPenalty
            if skipSpoken > score {
                score = skipSpoken
                matched = prevUpCell.matches
                gain = prevUpCell.gain
                run = prevUpCell.run
            }
            let skipScript = leftCell.score - scriptGapPenalty
            if skipScript > score {
                score = skipScript
                matched = leftCell.matches
                gain = leftCell.gain
                run = 0
            }
            let updated = DPCell(score: score, matches: matched, gain: gain, run: run)
            curBuf[column] = updated
            leftCell = updated
            prevDiagCell = prevUpCell

            // A function word only says where the reader is when it continues real
            // matches: 2 of the last 3 script steps. Otherwise an ad-lib's stray "the"
            // could pull the highlight ahead ("…surprised [how quickly] the").
            if trackEndRow, (s > 0 && score == diagonal) || score == viaMerge {
                let endWeight = weightsBuf[vocabID]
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

    /// Cached similarity of one spoken word against every deduplicated adjacent token pair.
    /// Returns `nil` when `word.count < 4` (and no configured 1→2 alias matches) or no pair
    /// matches, allowing the DP loop to skip merged-pair lookups completely.
    private mutating func mergedSimilarities(for word: String) -> [Double]? {
        let wordCount = word.count
        let aliasPairIDs = compiledAliases.singleTokenToPairIDs[word]
        guard (wordCount >= 4 || aliasPairIDs != nil), pairVocabulary.count > 1 else { return nil }
        if let cached = pairSimilarityCache[word] {
            switch cached {
            case .noMatch:
                return nil
            case .scores(let row):
                return row
            }
        }
        var row: [Double] = []
        if wordCount >= 4 {
            let wordFirst = word.first
            for pairID in 1..<pairVocabulary.count {
                let pair = pairVocabulary[pairID]
                if abs(pair.count - wordCount) <= max(1, pair.count / 4), pair.first == wordFirst {
                    let sim = Self.similarity(word, pair.text)
                    if sim > 0 {
                        if row.isEmpty {
                            row = [Double](repeating: 0, count: pairVocabulary.count)
                        }
                        row[pairID] = sim * pair.weight
                    }
                }
            }
        }
        if let aliasPairIDs {
            if row.isEmpty {
                row = [Double](repeating: 0, count: pairVocabulary.count)
            }
            for pairID in aliasPairIDs where pairID > 0 && pairID < pairVocabulary.count {
                row[pairID] = max(row[pairID], pairVocabulary[pairID].weight)
            }
        }
        if pairSimilarityCache.count > 1024 { pairSimilarityCache.removeAll(keepingCapacity: true) }
        if row.isEmpty {
            pairSimilarityCache[word] = .noMatch
            return nil
        } else {
            pairSimilarityCache[word] = .scores(row)
            return row
        }
    }

    /// Similarity of one spoken word to every script vocabulary entry (0 = no match).
    private mutating func similarities(for word: String, allowPrefix: Bool) -> [Double] {
        let isSyntheticAlias = word.first == "\u{1F}"
        var row: [Double]
        if let cached = similarityCache[word] {
            row = cached
        } else {
            if isSyntheticAlias {
                row = [Double](repeating: 0, count: vocabulary.count)
            } else {
                row = vocabulary.indices.map { Self.similarity(word, vocabulary[$0]) * vocabularyWeights[$0] }
            }
            if let aliasVocabIDs = compiledAliases.singleTokenToVocabIDs[word] {
                for id in aliasVocabIDs where id >= 0 && id < row.count {
                    row[id] = max(row[id], vocabularyWeights[id])
                }
            }
            if similarityCache.count > 4096 { similarityCache.removeAll(keepingCapacity: true) }
            similarityCache[word] = row
        }
        // The newest word may still be in progress ("presen…").
        if allowPrefix, !isSyntheticAlias, word.count >= 3 {
            for index in vocabulary.indices where row[index] == 0 && vocabulary[index].hasPrefix(word) {
                row[index] = 0.5 * vocabularyWeights[index]
            }
            if !compiledAliases.singleTokenAliasList.isEmpty {
                for entry in compiledAliases.singleTokenAliasList where entry.alias.hasPrefix(word) {
                    for id in entry.vocabIDs where id >= 0 && id < row.count && row[id] == 0 {
                        row[id] = 0.5 * vocabularyWeights[id]
                    }
                }
            }
        }
        return row
    }

    private static func similarity(_ spoken: String, _ script: String) -> Double {
        if spoken == script { return 1 }
        let shorter = min(spoken.count, script.count)
        let longer = max(spoken.count, script.count)
        guard shorter >= 4, longer <= 64, longer - shorter <= max(1, longer / 4) else { return 0 }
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

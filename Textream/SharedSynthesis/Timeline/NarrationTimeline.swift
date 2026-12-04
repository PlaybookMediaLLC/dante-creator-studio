//
//  NarrationTimeline.swift
//  Dante for Creators
//
//  Sample-clock narration timeline, exact Kokoro `predictedDurations` alignment math
//  (accumulating BOS/EOS `id == 0` durations into `frameCursor`, honoring leading-silence
//  trims, and monotonic token alignment for currency/number expansions like `$1,200`),
//  plus atomic pair-evicting canonical LRU segment cache (`#96`).
//

import CryptoKit
import DanteSynthesisKit
import Foundation

nonisolated struct AlignedWordSpan: Equatable, Hashable, Codable, Sendable {
    let wordText: String
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    let startSample: Int64
    let endSample: Int64

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }
}

nonisolated struct NarrationSegment: Identifiable, Equatable, Codable, Sendable {
    let id: String
    let pageIndex: Int
    let rawUTF16Location: Int
    let rawUTF16Length: Int
    let spokenText: String
    let explicitLeadingSilenceSamples: Int64
    let explicitTrailingSilenceSamples: Int64
    let leadingSilenceTrimSamples: Int64
    let audioStartSample: Int64
    let audioSampleCount: Int64
    let contentKey: String
    let wordAlignments: [AlignedWordSpan]?
    let speakerRole: String?
    let timingProvenance: DanteTimingProvenance

    var rawUTF16Range: NSRange {
        NSRange(location: rawUTF16Location, length: rawUTF16Length)
    }

    var totalTimelineSampleCount: Int64 {
        explicitLeadingSilenceSamples + audioSampleCount + explicitTrailingSilenceSamples
    }

    var audioEndSample: Int64 {
        audioStartSample + audioSampleCount
    }
}

nonisolated struct NarrationTimeline: Equatable, Codable, Sendable {
    let scriptID: UUID
    let sourceRevisionHash: String
    let sampleRateHz: Int
    let segments: [NarrationSegment]
    let totalSamples: Int64
    let timingProvenance: DanteTimingProvenance
    var isStale: Bool

    /// Total timeline duration including explicit `.insertSilence` holds.
    var durationSeconds: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(totalSamples) / Double(sampleRateHz)
    }

    /// Spoken audio duration EXCLUDING explicit `.insertSilence` cues so callers passing this
    /// into `AudioInformedScriptMetrics` / `TimedScrollSchedule` never double-count silence.
    var spokenAudioDurationSeconds: Double {
        guard sampleRateHz > 0 else { return 0 }
        let spokenSamples = segments.reduce(Int64(0)) { $0 + $1.audioSampleCount }
        return Double(spokenSamples) / Double(sampleRateHz)
    }

    /// Resolves the active raw UTF-16 range (word-level if aligned, otherwise sentence-level)
    /// at the given playback sample offset in O(log S + log W) time.
    /// - Returns `nil` during explicit `[pause Ns]` silent holds (`sampleOffset < audioStartSample`
    ///   or `sampleOffset >= audioEndSample`) so full sentences never flash during pauses (`COR-5`).
    /// - Anchors on `words[0]` during utterance-initial leading silence before word 0 starts.
    func activeHighlightRange(atSample sampleOffset: Int64) -> (pageIndex: Int, rawUTF16Range: NSRange)? {
        guard !isStale, !segments.isEmpty, sampleOffset >= 0 else { return nil }
        guard let segIdx = segmentIndex(atSample: sampleOffset) else { return nil }
        let seg = segments[segIdx]

        // Explicit `[pause Ns]` hold before or after spoken audio -> clear highlight (`COR-5`)
        guard sampleOffset >= seg.audioStartSample && sampleOffset < seg.audioEndSample else {
            return nil
        }

        if let words = seg.wordAlignments, !words.isEmpty {
            if sampleOffset < words[0].startSample {
                return (seg.pageIndex, words[0].rawUTF16Range)
            }
            var lo = 0
            var hi = words.count - 1
            var candidate = 0
            while lo <= hi {
                let mid = (lo + hi) >> 1
                let w = words[mid]
                if sampleOffset < w.startSample {
                    hi = mid - 1
                } else if sampleOffset >= w.endSample {
                    candidate = mid
                    lo = mid + 1
                } else {
                    return (seg.pageIndex, w.rawUTF16Range)
                }
            }
            return (seg.pageIndex, words[candidate].rawUTF16Range)
        }
        return (seg.pageIndex, seg.rawUTF16Range)
    }

    /// Binary-searches `segments` in O(log S) for the segment covering `sampleOffset`.
    func segmentIndex(atSample sampleOffset: Int64) -> Int? {
        guard !segments.isEmpty, sampleOffset >= 0 else { return nil }
        var lo = 0
        var hi = segments.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let seg = segments[mid]
            let segStart = seg.audioStartSample - seg.explicitLeadingSilenceSamples
            let segEnd = seg.audioEndSample + seg.explicitTrailingSilenceSamples
            if sampleOffset < segStart {
                hi = mid - 1
            } else if sampleOffset >= segEnd {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }
}

// MARK: - Exact Kokoro BOS/EOS Token Duration Alignment

nonisolated enum KokoroAlignmentBuilder {
    /// Aligns a synthesized chunk's `tokenIDs` + `predictedDurations` to exact sample offsets and
    /// maps them back to `PlannedWordMapping` raw UTF-16 ranges.
    ///
    /// Critical invariants (`#96`):
    /// - Accumulates **every** token's `predictedDurations[i]` — including `id == 0` (BOS/EOS) —
    ///   into `frameCursor` so word timestamps never shift early by 325-400 ms.
    /// - Accounts for `droppedLeadingSilenceSamples` if the chunk had utterance-initial silence trimmed.
    /// - Uses monotonic token-anchor alignment against `normalizedText` so written-form expansions
    ///   (e.g. `"Costs $1,200"` -> `"Costs one thousand two hundred dollars"`) bind `"Costs"`
    ///   strictly to group `0` and `"$1,200"` strictly to groups `1...5`!
    /// - Degrades transparently to `nil` (`.segmentEstimated`) when `normalizedText == nil`.
    static func alignChunk(
        tokenIDs: [Int32]?,
        predictedDurations: [Int32]?,
        normalizedText: String?,
        pcmSampleCount: Int,
        chunkStartSample: Int64,
        wordMappings: [PlannedWordMapping],
        vocabularyMap: [Character: Int32],
        isMandarin: Bool = false,
        droppedLeadingSilenceSamples: Int = 0
    ) -> [AlignedWordSpan]? {
        guard let tokenIDs,
              let predictedDurations,
              tokenIDs.count == predictedDurations.count,
              !tokenIDs.isEmpty,
              pcmSampleCount > 0,
              !wordMappings.isEmpty,
              let normalizedText, !normalizedText.isEmpty else {
            return nil
        }

        let totalFrames = predictedDurations.reduce(Int64(0)) { $0 + Int64(max(0, $1)) }
        guard totalFrames > 0 else { return nil }

        var delimiterIDs = Set<Int32>()
        if let spaceID = vocabularyMap[" "] {
            delimiterIDs.insert(spaceID)
        }
        if isMandarin, let slashID = vocabularyMap["/"] {
            delimiterIDs.insert(slashID)
        }
        if delimiterIDs.isEmpty {
            delimiterIDs.insert(16)
        }

        struct FrameWordGroup {
            let startFrame: Int64
            let endFrame: Int64
        }

        var groups: [FrameWordGroup] = []
        var frameCursor: Int64 = 0
        var activeWordStartFrame: Int64?
        var activeWordEndFrame: Int64 = 0

        for idx in 0..<tokenIDs.count {
            let tokID = tokenIDs[idx]
            let dur = Int64(max(0, predictedDurations[idx]))
            let tokStart = frameCursor
            let tokEnd = frameCursor + dur
            frameCursor = tokEnd

            if tokID == 0 || delimiterIDs.contains(tokID) {
                if let startF = activeWordStartFrame {
                    groups.append(FrameWordGroup(startFrame: startF, endFrame: activeWordEndFrame))
                    activeWordStartFrame = nil
                }
                continue
            }

            if activeWordStartFrame == nil {
                activeWordStartFrame = tokStart
            }
            activeWordEndFrame = tokEnd
        }
        if let startF = activeWordStartFrame {
            groups.append(FrameWordGroup(startFrame: startF, endFrame: activeWordEndFrame))
        }

        guard !groups.isEmpty else { return nil }

        // Map frame ranges proportionally to untrimmed PCM, then subtract any dropped leading silence
        let untrimmedSampleCount = pcmSampleCount + max(0, droppedLeadingSilenceSamples)
        let trimOffset = Int64(max(0, droppedLeadingSilenceSamples))
        func frameToSample(_ frame: Int64) -> Int64 {
            let frac = Double(frame) / Double(totalFrames)
            let untrimmedRel = Int64((frac * Double(untrimmedSampleCount)).rounded())
            let trimmedRel = max(0, min(Int64(pcmSampleCount), untrimmedRel - trimOffset))
            return chunkStartSample + trimmedRel
        }

        let normWords = normalizedText
            .split(whereSeparator: \.isWhitespace)
            .map { normalizeTokenForAlignment(String($0)) }
            .filter { !$0.isEmpty }

        guard !normWords.isEmpty else { return nil }

        let gCount = groups.count
        let mCount = wordMappings.count
        if gCount == mCount {
            return (0..<mCount).map { i in
                let m = wordMappings[i]
                let g = groups[i]
                let s0 = frameToSample(g.startFrame)
                let s1 = max(s0 + 1, frameToSample(g.endFrame))
                return AlignedWordSpan(
                    wordText: m.originalText,
                    rawUTF16Location: m.rawUTF16Location,
                    rawUTF16Length: m.rawUTF16Length,
                    startSample: s0,
                    endSample: s1
                )
            }
        }

        // Monotonic anchor alignment between `wordMappings` and `normWords` (projected to `groups`)
        // so unchanged lexical anchors lock 1-to-1 while expanded tokens (e.g. "$1,200" -> 5 words)
        // absorb the exact contiguous span between anchors!
        let anchorPairs = computeMonotonicAnchors(wordMappings: wordMappings, normWords: normWords)
        let groupSpanPerWord = projectAnchorsToGroupRanges(
            mCount: mCount,
            normCount: normWords.count,
            groupCount: gCount,
            anchors: anchorPairs
        )

        var spans: [AlignedWordSpan] = []
        spans.reserveCapacity(mCount)
        for i in 0..<mCount {
            let m = wordMappings[i]
            let gRange = groupSpanPerWord[i]
            let s0 = frameToSample(groups[gRange.lowerBound].startFrame)
            let s1 = max(s0 + 1, frameToSample(groups[gRange.upperBound].endFrame))
            spans.append(AlignedWordSpan(
                wordText: m.originalText,
                rawUTF16Location: m.rawUTF16Location,
                rawUTF16Length: m.rawUTF16Length,
                startSample: s0,
                endSample: s1
            ))
        }
        return spans
    }

    private static func normalizeTokenForAlignment(_ token: String) -> String {
        token.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    /// Computes longest common subsequence (LCS) monotonic anchors between `wordMappings` and `normWords`.
    private static func computeMonotonicAnchors(
        wordMappings: [PlannedWordMapping],
        normWords: [String]
    ) -> [(wordIdx: Int, normIdx: Int)] {
        let m = wordMappings.count
        let n = normWords.count
        let mTokens = wordMappings.map { normalizeTokenForAlignment($0.rewrittenText) }

        var dp = Array(repeating: Array(repeating: 0, count: n + 1), count: m + 1)
        for i in 1...m {
            for j in 1...n {
                if !mTokens[i - 1].isEmpty && mTokens[i - 1] == normWords[j - 1] {
                    dp[i][j] = dp[i - 1][j - 1] + 1
                } else {
                    dp[i][j] = max(dp[i - 1][j], dp[i][j - 1])
                }
            }
        }

        var anchors: [(Int, Int)] = []
        var i = m
        var j = n
        while i > 0 && j > 0 {
            if !mTokens[i - 1].isEmpty && mTokens[i - 1] == normWords[j - 1] {
                anchors.append((i - 1, j - 1))
                i -= 1
                j -= 1
            } else if dp[i - 1][j] >= dp[i][j - 1] {
                i -= 1
            } else {
                j -= 1
            }
        }
        return anchors.reversed()
    }

    private static func projectAnchorsToGroupRanges(
        mCount: Int,
        normCount: Int,
        groupCount: Int,
        anchors: [(wordIdx: Int, normIdx: Int)]
    ) -> [ClosedRange<Int>] {
        func normToGroup(_ normIdx: Int) -> Int {
            guard normCount > 0 else { return 0 }
            let scaled = (normIdx * groupCount) / normCount
            return max(0, min(groupCount - 1, scaled))
        }

        // Assign each word a norm-index range [nStart...nEnd] bounded by anchors
        var normRanges = Array(repeating: 0...max(0, normCount - 1), count: mCount)
        var boundedAnchors: [(wordIdx: Int, normIdx: Int)] = [(-1, -1)]
        boundedAnchors.append(contentsOf: anchors)
        boundedAnchors.append((mCount, normCount))

        for seg in 0..<(boundedAnchors.count - 1) {
            let left = boundedAnchors[seg]
            let right = boundedAnchors[seg + 1]

            if left.wordIdx >= 0 && left.wordIdx < mCount {
                normRanges[left.wordIdx] = left.normIdx...left.normIdx
            }

            let unanchoredWordStart = left.wordIdx + 1
            let unanchoredWordEnd = right.wordIdx // exclusive
            let unanchoredWordCount = unanchoredWordEnd - unanchoredWordStart
            guard unanchoredWordCount > 0 else { continue }

            let nStart = min(normCount - 1, left.normIdx + 1)
            let nEndExcl = max(nStart + 1, right.normIdx)
            let nSpan = max(1, nEndExcl - nStart)

            for offset in 0..<unanchoredWordCount {
                let wIdx = unanchoredWordStart + offset
                let lo = min(normCount - 1, nStart + (offset * nSpan) / unanchoredWordCount)
                let hi = min(normCount - 1, max(lo, nStart + (((offset + 1) * nSpan) / unanchoredWordCount) - 1))
                normRanges[wIdx] = lo...hi
            }
        }

        return normRanges.map { nr in
            let g0 = normToGroup(nr.lowerBound)
            let g1 = max(g0, normToGroup(nr.upperBound))
            return g0...g1
        }
    }
}

// MARK: - Canonical Content-Addressed Segment LRU Cache (Atomic Pair Eviction)

nonisolated struct SegmentCacheKeyInput: Codable, Sendable {
    let providerID: String
    let modelRevision: String
    let routeProfile: String
    let vocoderPrecision: String
    let foldedGenerator: Bool
    let localeVariant: String
    let voiceID: String
    let speakingRateMilli: Int
    let chunkPolicy: String
    let punctuationPausesMilli: [String: Int]
    let normalizedSpokenText: String
    let phonemeOverride: String
    let boundaryContextHint: String
    let matchedSegmentLexiconHash: String

    func canonicalSHA256Key() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(self)) ?? Data(normalizedSpokenText.utf8)
        let digest = SHA256.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}

nonisolated struct CachedSegmentAudio: Codable, Sendable {
    let contentKey: String
    let sampleRateHz: Int
    let pcmSampleCount: Int
    let tokenIDs: [Int32]?
    let predictedDurations: [Int32]?
    let normalizedText: String?
    let timingProvenance: DanteTimingProvenance
    let droppedLeadingSilenceSamples: Int
    let wordMarkers: [SpeechWordMarker]

    init(
        contentKey: String,
        sampleRateHz: Int,
        pcmSampleCount: Int,
        tokenIDs: [Int32]?,
        predictedDurations: [Int32]?,
        normalizedText: String?,
        timingProvenance: DanteTimingProvenance,
        droppedLeadingSilenceSamples: Int = 0,
        wordMarkers: [SpeechWordMarker] = []
    ) {
        self.contentKey = contentKey
        self.sampleRateHz = sampleRateHz
        self.pcmSampleCount = pcmSampleCount
        self.tokenIDs = tokenIDs
        self.predictedDurations = predictedDurations
        self.normalizedText = normalizedText
        self.timingProvenance = timingProvenance
        self.droppedLeadingSilenceSamples = droppedLeadingSilenceSamples
        self.wordMarkers = wordMarkers
    }

    private enum CodingKeys: String, CodingKey {
        case contentKey
        case sampleRateHz
        case pcmSampleCount
        case tokenIDs
        case predictedDurations
        case normalizedText
        case timingProvenance
        case droppedLeadingSilenceSamples
        case wordMarkers
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        contentKey = try container.decode(String.self, forKey: .contentKey)
        sampleRateHz = try container.decode(Int.self, forKey: .sampleRateHz)
        pcmSampleCount = try container.decode(Int.self, forKey: .pcmSampleCount)
        tokenIDs = try container.decodeIfPresent([Int32].self, forKey: .tokenIDs)
        predictedDurations = try container.decodeIfPresent([Int32].self, forKey: .predictedDurations)
        normalizedText = try container.decodeIfPresent(String.self, forKey: .normalizedText)
        timingProvenance = try container.decode(DanteTimingProvenance.self, forKey: .timingProvenance)
        droppedLeadingSilenceSamples = try container.decodeIfPresent(Int.self, forKey: .droppedLeadingSilenceSamples) ?? 0
        wordMarkers = try container.decodeIfPresent([SpeechWordMarker].self, forKey: .wordMarkers) ?? []
    }
}

/// Content-addressed LRU disk cache under `Caches/Dante for Creators/NarrationCache/`.
/// Evicts atomic `(key.f32, key.meta.json)` pairs together so no orphaned half-entries remain on disk.
actor NarrationSegmentCache {
    static let maxSegmentPCMBytes: Int = 16 * 1024 * 1024
    static let maxMarkersPerSegment: Int = 8_192

    let rootDirectory: URL
    let maxBytes: UInt64

    init(
        rootDirectory: URL? = nil,
        maxBytes: UInt64 = 250 * 1024 * 1024
    ) {
        if let rootDirectory {
            self.rootDirectory = rootDirectory
        } else {
            let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.rootDirectory = caches
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("NarrationCache", isDirectory: true)
        }
        self.maxBytes = maxBytes
    }

    static func isValidContentKey(_ key: String) -> Bool {
        guard !key.isEmpty, key.utf8.count <= 128 else { return false }
        return key.utf8.allSatisfy { b in
            (48...57).contains(b) || (65...90).contains(b) || (97...122).contains(b) || b == 95 || b == 45
        }
    }

    static let maxMetadataBytes: Int = 2 * 1024 * 1024

    func load(contentKey: String) -> (metadata: CachedSegmentAudio, pcmSamples: [Float])? {
        guard Self.isValidContentKey(contentKey) else { return nil }
        let metaURL = metadataURL(for: contentKey)
        let pcmURL = pcmFileURL(for: contentKey)
        guard let metaSize = (try? metaURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              metaSize > 0, metaSize <= Self.maxMetadataBytes,
              let pcmSize = (try? pcmURL.resourceValues(forKeys: [.fileSizeKey]))?.fileSize,
              pcmSize >= 0, pcmSize <= Self.maxSegmentPCMBytes,
              pcmSize % MemoryLayout<Float>.size == 0 else {
            return nil
        }
        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(CachedSegmentAudio.self, from: metaData),
              meta.contentKey == contentKey,
              meta.sampleRateHz >= 8_000,
              meta.sampleRateHz <= 192_000,
              meta.wordMarkers.count <= Self.maxMarkersPerSegment,
              let pcmData = try? Data(contentsOf: pcmURL),
              pcmData.count <= Self.maxSegmentPCMBytes,
              pcmData.count % MemoryLayout<Float>.size == 0 else {
            return nil
        }
        let sampleCount = pcmData.count / MemoryLayout<Float>.size
        guard sampleCount == meta.pcmSampleCount,
              meta.wordMarkers.allSatisfy({
                  $0.canonicalSampleOffset >= 0
                      && $0.canonicalSampleOffset <= sampleCount
                      && $0.utf16Location >= 0
                      && $0.utf16Length > 0
              }) else {
            return nil
        }
        var samples = [Float](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { pcmData.copyBytes(to: $0) }
        guard samples.allSatisfy(\.isFinite) else { return nil }

        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: pcmURL.path)
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: metaURL.path)
        return (meta, samples)
    }

    func store(metadata: CachedSegmentAudio, pcmSamples: [Float]) {
        guard Self.isValidContentKey(metadata.contentKey),
              metadata.wordMarkers.count <= Self.maxMarkersPerSegment,
              metadata.wordMarkers.allSatisfy({
                  $0.canonicalSampleOffset >= 0
                      && $0.canonicalSampleOffset <= pcmSamples.count
                      && $0.utf16Location >= 0
                      && $0.utf16Length > 0
              }) else {
            return
        }
        let pcmByteCount = pcmSamples.count * MemoryLayout<Float>.size
        guard pcmByteCount <= Self.maxSegmentPCMBytes, pcmSamples.allSatisfy(\.isFinite) else {
            return
        }

        let fm = FileManager.default
        try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)
        #if os(iOS)
        var dirValues = URLResourceValues()
        dirValues.isExcludedFromBackup = true
        var protectedRootURL = rootDirectory
        try? protectedRootURL.setResourceValues(dirValues)
        #endif

        let pcmURL = pcmFileURL(for: metadata.contentKey)
        let metaURL = metadataURL(for: metadata.contentKey)

        let pcmData = pcmSamples.withUnsafeBytes { Data($0) }
        if let metaData = try? JSONEncoder().encode(metadata), metaData.count <= Self.maxMetadataBytes {
            #if os(iOS)
            let writeOpts: Data.WritingOptions = [.atomic, .completeFileProtectionUntilFirstUserAuthentication]
            #else
            let writeOpts: Data.WritingOptions = [.atomic]
            #endif
            try? pcmData.write(to: pcmURL, options: writeOpts)
            try? metaData.write(to: metaURL, options: writeOpts)
            #if os(iOS)
            var values = URLResourceValues()
            values.isExcludedFromBackup = true
            var protectedPCMURL = pcmURL
            var protectedMetaURL = metaURL
            try? protectedPCMURL.setResourceValues(values)
            try? protectedMetaURL.setResourceValues(values)
            #endif
            enforceLRULimit()
        }
    }

    func clearAll() {
        try? FileManager.default.removeItem(at: rootDirectory)
    }

    private func metadataURL(for key: String) -> URL {
        rootDirectory.appendingPathComponent("\(key).meta.json")
    }

    private func pcmFileURL(for key: String) -> URL {
        rootDirectory.appendingPathComponent("\(key).f32")
    }

    private func enforceLRULimit() {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        struct PairBucket {
            var urls: [URL] = []
            var totalSize: UInt64 = 0
            var latestMtime: Date = .distantPast
        }

        var buckets: [String: PairBucket] = [:]
        var grandTotal: UInt64 = 0

        for url in urls {
            let name = url.lastPathComponent
            let stem: String
            if name.hasSuffix(".meta.json") {
                stem = String(name.dropLast(".meta.json".count))
            } else if name.hasSuffix(".f32") {
                stem = String(name.dropLast(".f32".count))
            } else {
                stem = name
            }
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = UInt64(max(0, vals?.fileSize ?? 0))
            let dt = vals?.contentModificationDate ?? .distantPast
            var b = buckets[stem] ?? PairBucket()
            b.urls.append(url)
            b.totalSize += sz
            if dt > b.latestMtime { b.latestMtime = dt }
            buckets[stem] = b
            grandTotal += sz
        }

        guard grandTotal > maxBytes else { return }
        let sortedPairs = buckets.values.sorted { $0.latestMtime < $1.latestMtime }
        for pair in sortedPairs {
            guard grandTotal > maxBytes else { break }
            for fileURL in pair.urls {
                try? fm.removeItem(at: fileURL)
            }
            grandTotal = grandTotal >= pair.totalSize ? grandTotal - pair.totalSize : 0
        }
    }
}

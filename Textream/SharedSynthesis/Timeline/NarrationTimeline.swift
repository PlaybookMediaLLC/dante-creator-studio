//
//  NarrationTimeline.swift
//  Dante for Creators
//
//  Sample-clock narration timeline, exact Kokoro `predictedDurations` alignment math
//  (accumulating BOS/EOS `id == 0` durations into `frameCursor` so timestamps never shift
//  early by 325-400 ms!), and canonical content-addressed LRU segment cache (`#96`).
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

    var durationSeconds: Double {
        guard sampleRateHz > 0 else { return 0 }
        return Double(totalSamples) / Double(sampleRateHz)
    }

    /// Resolves the active raw UTF-16 range (word-level if aligned, otherwise sentence-level)
    /// at the given playback sample offset.
    func activeHighlightRange(atSample sampleOffset: Int64) -> (pageIndex: Int, rawUTF16Range: NSRange)? {
        guard !segments.isEmpty else { return nil }
        for seg in segments {
            let segStart = seg.audioStartSample - seg.explicitLeadingSilenceSamples
            let segEnd = seg.audioEndSample + seg.explicitTrailingSilenceSamples
            if sampleOffset >= segStart && sampleOffset < segEnd {
                if let words = seg.wordAlignments, !words.isEmpty {
                    if let activeWord = words.first(where: { sampleOffset >= $0.startSample && sampleOffset < $0.endSample }) {
                        return (seg.pageIndex, activeWord.rawUTF16Range)
                    }
                    // If inside trailing punctuation pause of segment, highlight last word or full segment
                    if sampleOffset >= seg.audioStartSample && sampleOffset < seg.audioEndSample,
                       let nearest = words.last(where: { $0.startSample <= sampleOffset }) {
                        return (seg.pageIndex, nearest.rawUTF16Range)
                    }
                }
                return (seg.pageIndex, seg.rawUTF16Range)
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
    /// - Excludes `id == 0` only from emitted word spans.
    /// - Maps frame index `f` proportionally: `chunkStartSample + Int64((Double(f) / Double(totalFrames)) * Double(pcmSampleCount))`.
    /// - Uses per-variant word-delimiter token IDs from `vocabularyMap` (`" "` for EN/ES/FR/JA; `"/"` + `" "` for Mandarin).
    /// - Transparently returns `nil` (falling back to `.segmentEstimated` sentence highlight) whenever
    ///   `normalizedText == nil`, durations are missing, or alignment word count diverges too sharply.
    static func alignChunk(
        tokenIDs: [Int32]?,
        predictedDurations: [Int32]?,
        normalizedText: String?,
        pcmSampleCount: Int,
        chunkStartSample: Int64,
        wordMappings: [PlannedWordMapping],
        vocabularyMap: [Character: Int32],
        isMandarin: Bool = false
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
        // Fallback default space token ID if vocabulary map omitted it in unit fixtures
        if delimiterIDs.isEmpty {
            delimiterIDs.insert(16)
        }

        // Accumulate EVERY token duration into frameCursor (including BOS/EOS id == 0!)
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

        // Map frame ranges proportionally to exact PCM samples
        func frameToSample(_ frame: Int64) -> Int64 {
            let frac = Double(frame) / Double(totalFrames)
            let rel = Int64((frac * Double(pcmSampleCount)).rounded())
            return chunkStartSample + max(0, min(Int64(pcmSampleCount), rel))
        }

        // Align phoneme word groups -> planned raw UTF-16 word mappings.
        // Handles currency/number expansion (e.g. "$1,200" -> "one thousand two hundred dollars")
        // by distributing proportional group spans across `wordMappings`.
        let normWords = normalizedText.split(whereSeparator: \.isWhitespace).map(String.init)
        let ratioDivergence = abs(Double(groups.count) - Double(wordMappings.count)) / Double(max(1, wordMappings.count))
        if normWords.isEmpty || (ratioDivergence > 2.5 && wordMappings.count > 3) {
            return nil
        }

        var spans: [AlignedWordSpan] = []
        spans.reserveCapacity(wordMappings.count)

        if groups.count == wordMappings.count {
            for i in 0..<wordMappings.count {
                let m = wordMappings[i]
                let g = groups[i]
                let s0 = frameToSample(g.startFrame)
                let s1 = max(s0 + 1, frameToSample(g.endFrame))
                spans.append(AlignedWordSpan(
                    wordText: m.originalText,
                    rawUTF16Location: m.rawUTF16Location,
                    rawUTF16Length: m.rawUTF16Length,
                    startSample: s0,
                    endSample: s1
                ))
            }
        } else {
            // Proportional monotonic mapping when written-form normalization expanded or contracted tokens
            // (e.g. "$1,200" -> 5 spoken words) so the highlight still covers the exact raw token span.
            let gCount = groups.count
            let mCount = wordMappings.count
            for i in 0..<mCount {
                let m = wordMappings[i]
                let gStartIdx = min(gCount - 1, (i * gCount) / mCount)
                let gEndIdx = min(gCount - 1, max(gStartIdx, (((i + 1) * gCount) / mCount) - 1))
                let s0 = frameToSample(groups[gStartIdx].startFrame)
                let s1 = max(s0 + 1, frameToSample(groups[gEndIdx].endFrame))
                spans.append(AlignedWordSpan(
                    wordText: m.originalText,
                    rawUTF16Location: m.rawUTF16Location,
                    rawUTF16Length: m.rawUTF16Length,
                    startSample: s0,
                    endSample: s1
                ))
            }
        }

        return spans
    }
}

// MARK: - Canonical Content-Addressed Segment LRU Cache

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

    /// Computes canonical sorted-JSON SHA-256 key guaranteeing zero cross-locale collisions
    /// and per-term selective invalidation (`#96`, `#97`).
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
}

/// Content-addressed LRU disk cache under `Caches/Dante for Creators/NarrationCache/`.
actor NarrationSegmentCache {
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

    func load(contentKey: String) -> (metadata: CachedSegmentAudio, pcmSamples: [Float])? {
        let metaURL = metadataURL(for: contentKey)
        let pcmURL = pcmFileURL(for: contentKey)
        guard let metaData = try? Data(contentsOf: metaURL),
              let meta = try? JSONDecoder().decode(CachedSegmentAudio.self, from: metaData),
              let pcmData = try? Data(contentsOf: pcmURL) else {
            return nil
        }
        let sampleCount = pcmData.count / MemoryLayout<Float>.size
        guard sampleCount == meta.pcmSampleCount else { return nil }
        var samples = [Float](repeating: 0, count: sampleCount)
        _ = samples.withUnsafeMutableBytes { pcmData.copyBytes(to: $0) }

        // Touch mtime for LRU tracking
        let now = Date()
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: pcmURL.path)
        try? FileManager.default.setAttributes([.modificationDate: now], ofItemAtPath: metaURL.path)
        return (meta, samples)
    }

    func store(metadata: CachedSegmentAudio, pcmSamples: [Float]) {
        let fm = FileManager.default
        try? fm.createDirectory(at: rootDirectory, withIntermediateDirectories: true)

        let pcmURL = pcmFileURL(for: metadata.contentKey)
        let metaURL = metadataURL(for: metadata.contentKey)

        let pcmData = pcmSamples.withUnsafeBytes { Data($0) }
        if let metaData = try? JSONEncoder().encode(metadata) {
            try? pcmData.write(to: pcmURL, options: .atomic)
            try? metaData.write(to: metaURL, options: .atomic)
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

        struct Entry {
            let url: URL
            let size: UInt64
            let mtime: Date
        }
        var total: UInt64 = 0
        var entries: [Entry] = []
        for url in urls {
            let vals = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = UInt64(max(0, vals?.fileSize ?? 0))
            let dt = vals?.contentModificationDate ?? .distantPast
            total += sz
            entries.append(Entry(url: url, size: sz, mtime: dt))
        }
        guard total > maxBytes else { return }
        entries.sort { $0.mtime < $1.mtime }
        for entry in entries {
            guard total > maxBytes else { break }
            try? fm.removeItem(at: entry.url)
            total = total >= entry.size ? total - entry.size : 0
        }
    }
}

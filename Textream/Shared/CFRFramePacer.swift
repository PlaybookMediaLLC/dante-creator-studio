//
//  CFRFramePacer.swift
//  Dante for Creators
//
//  Deterministic Constant Frame Rate (CFR) frame-index pacer for macOS hardware-accelerated
//  clean-feed capture (`MacCleanFeedRecorder`). Eliminates Variable Frame Rate (VFR) A/V
//  drift in DaVinci Resolve, Final Cut Pro, and Premiere Pro by quantizing incoming webcam
//  sample timestamps onto exact rational `VideoTimebase` boundaries.
//
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AVFoundation/AppKit/UIKit).
//

import Foundation

nonisolated struct CFRFrameDecision: Equatable, Sendable {
    /// Ordered rational frame indices to emit for this incoming camera buffer.
    /// Empty means the incoming frame arrived earlier than the next CFR slot and should be skipped.
    /// More than 1 entry means the camera stalled and the previous/current frame should be repeated
    /// to preserve strict Constant Frame Rate cadence.
    let emitFrameIndices: [Int64]
    let wasDroppedEarly: Bool
    let repeatedFrameCount: Int

    nonisolated static let skipEarly = CFRFrameDecision(
        emitFrameIndices: [],
        wasDroppedEarly: true,
        repeatedFrameCount: 0
    )
}

nonisolated struct CFRPacerStats: Equatable, Sendable {
    let timebase: VideoTimebase
    let writtenFrames: Int64
    let droppedEarlyFrames: Int64
    let repeatedFillFrames: Int64

    nonisolated var durationSeconds: Double {
        timebase.exactSeconds(forFrameCount: writtenFrames)
    }
}

/// Stateful, thread-confined CFR frame pacer used on the video sample-buffer writer queue.
nonisolated struct CFRFramePacer: Sendable {
    /// Maximum synthetic repeat frames emitted for a single stalled gap (prevents runaway RAM/disk
    /// if a USB webcam disconnects for several seconds).
    static let defaultMaxConsecutiveRepeats: Int = 15

    let timebase: VideoTimebase
    let maxConsecutiveRepeats: Int

    private(set) var firstSampleTimeSeconds: Double?
    private(set) var nextExpectedFrameIndex: Int64 = 0
    private(set) var writtenFrames: Int64 = 0
    private(set) var droppedEarlyFrames: Int64 = 0
    private(set) var repeatedFillFrames: Int64 = 0

    nonisolated init(
        timebase: VideoTimebase = .fps30,
        maxConsecutiveRepeats: Int = Self.defaultMaxConsecutiveRepeats
    ) {
        self.timebase = timebase
        self.maxConsecutiveRepeats = max(1, maxConsecutiveRepeats)
    }

    nonisolated var stats: CFRPacerStats {
        CFRPacerStats(
            timebase: timebase,
            writtenFrames: writtenFrames,
            droppedEarlyFrames: droppedEarlyFrames,
            repeatedFillFrames: repeatedFillFrames
        )
    }

    /// Maximum frame index such that `frameIndex * timebase.frameDurationNumerator` never overflows `Int64`
    /// and `Double -> Int64` conversion never traps.
    nonisolated static func maxSafeFrameIndex(for timebase: VideoTimebase) -> Int64 {
        let num = max(1, timebase.frameDurationNumerator)
        let byNumerator = Int64.max / num
        let doubleSafeCap: Int64 = 1 << 52
        return min(byNumerator, doubleSafeCap)
    }

    /// Evaluates which CFR frame indices should be emitted for `presentationSeconds` WITHOUT mutating
    /// pacer state. Pair with `commitSample(presentationSeconds:emittedCount:)` after `AVAssetWriter`
    /// confirms how many frames actually appended.
    nonisolated func planSample(presentationSeconds: Double) -> CFRFrameDecision {
        guard presentationSeconds.isFinite else {
            return .skipEarly
        }

        let maxSafe = Self.maxSafeFrameIndex(for: timebase)
        if writtenFrames == 0 {
            return CFRFrameDecision(
                emitFrameIndices: [0],
                wasDroppedEarly: false,
                repeatedFrameCount: 0
            )
        }

        guard nextExpectedFrameIndex < maxSafe else {
            return .skipEarly
        }

        let origin = firstSampleTimeSeconds ?? presentationSeconds
        let rawElapsed = presentationSeconds - origin
        let targetFrameIndex: Int64
        if !rawElapsed.isFinite {
            targetFrameIndex = rawElapsed > 0 ? maxSafe : 0
        } else if rawElapsed <= 0.0 {
            targetFrameIndex = 0
        } else {
            let scaled = rawElapsed * timebase.exactFPS
            if !scaled.isFinite || scaled >= Double(maxSafe) {
                targetFrameIndex = maxSafe
            } else {
                targetFrameIndex = min(maxSafe, max(0, Int64(scaled.rounded())))
            }
        }

        // Camera delivered a true early burst ahead of the ±0.5-frame CFR tick window — drop early.
        if targetFrameIndex < nextExpectedFrameIndex {
            return .skipEarly
        }

        let delta = targetFrameIndex - nextExpectedFrameIndex
        let maxSpan = Int64(maxConsecutiveRepeats) + 1
        let unclippedSpan: Int64 = delta >= maxSpan ? maxSpan : (delta + 1)
        let remainingCapacity = max(0, maxSafe - nextExpectedFrameIndex)
        let count = Int(min(remainingCapacity, max(1, min(maxSpan, unclippedSpan))))
        guard count > 0 else {
            return .skipEarly
        }

        var indices: [Int64] = []
        indices.reserveCapacity(count)
        for offset in 0..<count {
            indices.append(nextExpectedFrameIndex + Int64(offset))
        }

        return CFRFrameDecision(
            emitFrameIndices: indices,
            wasDroppedEarly: false,
            repeatedFrameCount: max(0, count - 1)
        )
    }

    /// Advances pacer state strictly for the `emittedCount` frames that actually appended to `AVAssetWriter`.
    nonisolated mutating func commitSample(presentationSeconds: Double, emittedCount: Int) {
        guard presentationSeconds.isFinite else { return }

        if writtenFrames == 0 {
            guard emittedCount > 0 else { return }
            firstSampleTimeSeconds = presentationSeconds
            writtenFrames = 1
            nextExpectedFrameIndex = 1
            return
        }

        let planned = planSample(presentationSeconds: presentationSeconds)
        if planned.emitFrameIndices.isEmpty {
            if planned.wasDroppedEarly {
                droppedEarlyFrames += 1
            }
            return
        }

        let actualCount = min(max(0, emittedCount), planned.emitFrameIndices.count)
        guard actualCount > 0 else { return }

        let maxSafe = Self.maxSafeFrameIndex(for: timebase)
        let origin = firstSampleTimeSeconds ?? presentationSeconds
        let rawElapsed = presentationSeconds - origin
        let targetFrameIndex: Int64
        if !rawElapsed.isFinite {
            targetFrameIndex = rawElapsed > 0 ? maxSafe : 0
        } else if rawElapsed <= 0.0 {
            targetFrameIndex = 0
        } else {
            let scaled = rawElapsed * timebase.exactFPS
            if !scaled.isFinite || scaled >= Double(maxSafe) {
                targetFrameIndex = maxSafe
            } else {
                targetFrameIndex = min(maxSafe, max(0, Int64(scaled.rounded())))
            }
        }

        let maxSpan = Int64(maxConsecutiveRepeats) + 1
        let delta = max(0, targetFrameIndex - nextExpectedFrameIndex)
        let exceededMaxSpan = delta >= maxSpan

        // If a multi-second USB webcam stall exceeded `maxConsecutiveRepeats` and the full planned
        // burst appended, rebase `firstSampleTimeSeconds` directly onto the recovery frame's exact
        // rational boundary so subsequent healthy frames resume smooth 1:1 CFR cadence with no bursts.
        if exceededMaxSpan, actualCount == planned.emitFrameIndices.count, let lastEmitted = planned.emitFrameIndices.last {
            firstSampleTimeSeconds = presentationSeconds - timebase.exactSeconds(forFrameCount: lastEmitted)
        }

        let repeats = (actualCount == planned.emitFrameIndices.count)
            ? max(0, actualCount - 1)
            : actualCount
        writtenFrames += Int64(actualCount)
        repeatedFillFrames += Int64(repeats)
        nextExpectedFrameIndex += Int64(actualCount)
    }

    /// Consumes a raw camera sample presentation timestamp (in seconds) and returns the exact
    /// monotonic rational CFR frame indices to write to `AVAssetWriter`.
    nonisolated mutating func ingestSample(presentationSeconds: Double) -> CFRFrameDecision {
        let decision = planSample(presentationSeconds: presentationSeconds)
        commitSample(
            presentationSeconds: presentationSeconds,
            emittedCount: decision.emitFrameIndices.count
        )
        return decision
    }

    /// Exact rational presentation time numerator/denominator pair for a given emitted frame index,
    /// suitable for constructing `CMTime(value: frameIndex * num, timescale: Int32(den))`.
    nonisolated func rationalTimestamp(forFrameIndex frameIndex: Int64) -> (value: Int64, timescale: Int32) {
        let clamped = max(0, frameIndex)
        let (product, overflow) = clamped.multipliedReportingOverflow(by: timebase.frameDurationNumerator)
        return (
            value: overflow ? Int64.max : product,
            timescale: Int32(timebase.frameDurationDenominator)
        )
    }
}

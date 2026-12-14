//
//  StagedScriptEditBuffer.swift
//  Dante for Creators
//
//  Non-jumpy staged live-edit buffer for local and remote Director sessions.
//  Prevents producer edits from shifting text under talent's eyes mid-sentence:
//  incoming edits queue in a pending buffer and apply cleanly on pause/quiet gap
//  or explicit talent confirmation while anchoring the reader's exact word offset.
//
//  Strictly `nonisolated` + `Sendable`, Foundation-only (zero AppKit/UIKit/SwiftUI).
//

import Foundation

nonisolated struct StagedScriptEdit: Codable, Equatable, Hashable, Identifiable, Sendable {
    let id: UUID
    let proposedText: String
    let authorLabel: String?
    let stagedAt: Date
    let requestedReadCharCount: Int?

    nonisolated init(
        id: UUID = UUID(),
        proposedText: String,
        authorLabel: String? = nil,
        stagedAt: Date = Date(),
        requestedReadCharCount: Int? = nil
    ) {
        self.id = id
        self.proposedText = proposedText
        self.authorLabel = authorLabel
        self.stagedAt = stagedAt
        self.requestedReadCharCount = requestedReadCharCount
    }
}

nonisolated struct AppliedStagedEditResult: Equatable, Sendable {
    let edit: StagedScriptEdit
    let committedText: String
    /// Character offset in `committedText` preserving the talent's reading anchor so the
    /// active line never teleports after a producer edits ahead of or behind the cursor.
    let anchoredReadCharCount: Int
}

nonisolated enum StagedEditRejectionReason: Error, Equatable, Sendable {
    case exceedsByteLimit
    case emptyText
}

nonisolated struct StagedScriptEditBuffer: Equatable, Sendable {
    private(set) var pendingEdit: StagedScriptEdit?
    private(set) var appliedCount: Int = 0
    private(set) var discardedCount: Int = 0

    nonisolated init(pendingEdit: StagedScriptEdit? = nil) {
        self.pendingEdit = pendingEdit
    }

    nonisolated var hasPendingEdit: Bool {
        pendingEdit != nil
    }

    /// Queues a producer text edit without mutating the active teleprompter view.
    /// Newer producer revisions coalesce into the single latest pending edit.
    @discardableResult
    nonisolated mutating func stage(
        text: String,
        authorLabel: String? = nil,
        requestedReadCharCount: Int? = nil,
        now: Date = Date()
    ) -> Result<StagedScriptEdit, StagedEditRejectionReason> {
        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return .failure(.emptyText)
        }
        guard text.utf8.count <= StudioBonjour.maxSingleScriptBytes else {
            return .failure(.exceedsByteLimit)
        }

        let safeAuthor: String?
        if let raw = authorLabel?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty {
            safeAuthor = String(raw.prefix(48))
        } else {
            safeAuthor = nil
        }

        let clampedRequested: Int?
        if let req = requestedReadCharCount {
            clampedRequested = min(max(0, req), text.count)
        } else {
            clampedRequested = nil
        }

        let edit = StagedScriptEdit(
            proposedText: text,
            authorLabel: safeAuthor,
            stagedAt: now,
            requestedReadCharCount: clampedRequested
        )
        pendingEdit = edit
        return .success(edit)
    }

    /// Commits the pending edit ONLY if `force == true` or `isSafeBoundary == true`
    /// (for example during a quiet-gap pause or paragraph boundary), returning the
    /// realigned reading character offset so text stays anchored under talent's eye-line.
    nonisolated mutating func commitIfSafe(
        currentText: String,
        currentReadCharCount: Int,
        isSafeBoundary: Bool,
        force: Bool = false
    ) -> AppliedStagedEditResult? {
        guard force || isSafeBoundary, let edit = pendingEdit else {
            return nil
        }
        pendingEdit = nil
        appliedCount += 1

        let anchoredOffset: Int
        if let explicit = edit.requestedReadCharCount {
            anchoredOffset = min(max(0, explicit), edit.proposedText.count)
        } else {
            anchoredOffset = Self.realignReadOffset(
                from: currentText,
                readCharCount: currentReadCharCount,
                to: edit.proposedText
            )
        }

        return AppliedStagedEditResult(
            edit: edit,
            committedText: edit.proposedText,
            anchoredReadCharCount: anchoredOffset
        )
    }

    @discardableResult
    nonisolated mutating func discard() -> Bool {
        guard pendingEdit != nil else { return false }
        pendingEdit = nil
        discardedCount += 1
        return true
    }

    /// Preserves the talent's reading position when a producer edits either ahead of or behind
    /// the current line:
    /// 1. If the prefix up to `readCharCount` is unchanged (the common case: producer edited upcoming lines),
    ///    the exact `readCharCount` is preserved with zero jump.
    /// 2. If earlier text changed, searches for the local 3-word window immediately around `readCharCount`
    ///    in `newText` and anchors onto it; falls back to proportional clamping if rewritten completely.
    nonisolated static func realignReadOffset(
        from oldText: String,
        readCharCount: Int,
        to newText: String
    ) -> Int {
        let safeOldOffset = min(max(0, readCharCount), oldText.count)
        guard !newText.isEmpty, safeOldOffset > 0 else { return 0 }

        let oldIdx = oldText.index(oldText.startIndex, offsetBy: safeOldOffset)
        let oldPrefix = oldText[..<oldIdx]

        // Fast path: producer edited upcoming lines ahead of the talent — 0-char shift.
        if newText.count >= safeOldOffset {
            let newPrefixEnd = newText.index(newText.startIndex, offsetBy: safeOldOffset)
            if newText[..<newPrefixEnd] == oldPrefix {
                return safeOldOffset
            }
        }

        // Anchor search: match the upcoming or trailing context occurrence NEAREST `safeOldOffset`
        // so repeated phrases in long scripts never jump to an earlier paragraph.
        let upcomingSlice = String(oldText[oldIdx...].prefix(32))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if upcomingSlice.count >= 6,
           let nearest = nearestOffset(of: upcomingSlice, in: newText, near: safeOldOffset, useUpperBound: false) {
            return nearest
        }

        let trailingSlice = String(oldPrefix.suffix(32))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if trailingSlice.count >= 6,
           let nearest = nearestOffset(of: trailingSlice, in: newText, near: safeOldOffset, useUpperBound: true) {
            return nearest
        }

        // Last resort: preserve relative progress without exceeding newText bounds.
        guard oldText.count > 0 else { return 0 }
        let ratio = Double(safeOldOffset) / Double(oldText.count)
        return min(newText.count, max(0, Int((ratio * Double(newText.count)).rounded())))
    }

    private nonisolated static func nearestOffset(
        of needle: String,
        in haystack: String,
        near targetOffset: Int,
        useUpperBound: Bool
    ) -> Int? {
        var searchStart = haystack.startIndex
        var bestOffset: Int?
        var bestDistance = Int.max
        while searchStart < haystack.endIndex,
              let range = haystack.range(of: needle, range: searchStart..<haystack.endIndex) {
            let anchorIdx = useUpperBound ? range.upperBound : range.lowerBound
            let candidate = haystack.distance(from: haystack.startIndex, to: anchorIdx)
            let dist = abs(candidate - targetOffset)
            if dist < bestDistance {
                bestDistance = dist
                bestOffset = candidate
            }
            searchStart = haystack.index(after: range.lowerBound)
        }
        return bestOffset
    }
}

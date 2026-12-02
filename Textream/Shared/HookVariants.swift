//
//  HookVariants.swift
//  Dante for Creators
//
//  Foundation-only A/B Hook Variants stage planner (`Hook A` .. `Hook E` -> `Main Body`)
//  shared across macOS, iOS/iPadOS, and SwiftPM targets under Swift 6 strict concurrency.
//

import Foundation

nonisolated enum HookVariantLabels {
    static let maxCount: Int = 5
    static let letters: [String] = ["A", "B", "C", "D", "E"]

    static func letter(for index: Int) -> String {
        guard index >= 0 && index < letters.count else {
            return "\(max(1, index + 1))"
        }
        return letters[index]
    }

    static func tabTitle(for index: Int) -> String {
        "Hook \(letter(for: index))"
    }
}

nonisolated enum HookShootStageSource: Equatable, Hashable, Sendable {
    case hookVariant(variantIndex: Int)
    case bodyPage(pageIndex: Int)
}

nonisolated struct HookShootStage: Equatable, Hashable, Sendable {
    /// Disjoint monotonic key for `TakeTimelineRecorder.baseOffsetByPage` so hook word ranges
    /// never collide with body page word ranges (even when jumping via the Page Picker).
    let timelineSlot: Int
    let source: HookShootStageSource
    /// 1-based ordinal among filmed hooks (`1...totalHooks`), or `nil` for body stages.
    let hookOrdinal: Int?
    /// Total number of filmed non-empty hooks in the owning session plan.
    let totalHooks: Int
    /// True for the first body stage in the session plan.
    let isFirstBodyStage: Bool
    /// Optional trimmed chapter title for a body page.
    let bodyPageTitle: String?
    /// Inter-hook reset cue countdown seconds (`2` between hooks, `0` from final hook into Main Body).
    let resetCueSecondsAfter: Int

    var isHook: Bool {
        if case .hookVariant = source { return true }
        return false
    }

    var hookVariantIndex: Int? {
        if case .hookVariant(let index) = source { return index }
        return nil
    }

    var bodyPageIndex: Int? {
        if case .bodyPage(let index) = source { return index }
        return nil
    }

    var hookLetter: String? {
        hookVariantIndex.map { HookVariantLabels.letter(for: $0) }
    }

    /// Concise visual HUD badge (`HOOK 2 OF 3` for multi-hook shoots, `HOOK A` for single-hook, `MAIN BODY` on body entry).
    var badgeLabel: String? {
        switch source {
        case .hookVariant(let variantIndex):
            if totalHooks >= 2, let ordinal = hookOrdinal {
                return "HOOK \(ordinal) OF \(totalHooks)"
            }
            return "HOOK \(HookVariantLabels.letter(for: variantIndex))"
        case .bodyPage:
            return (totalHooks > 0 && isFirstBodyStage) ? "MAIN BODY" : nil
        }
    }

    /// Compact ear badge for narrow macOS notch widths (`< 360pt`).
    var compactBadgeLabel: String? {
        switch source {
        case .hookVariant(let variantIndex):
            if totalHooks >= 2, let ordinal = hookOrdinal {
                return "H\(ordinal)/\(totalHooks)"
            }
            return "H\(HookVariantLabels.letter(for: variantIndex))"
        case .bodyPage:
            return (totalHooks > 0 && isFirstBodyStage) ? "BODY" : nil
        }
    }

    /// VoiceOver-friendly label avoiding all-caps acronym readout.
    var accessibilityBadgeLabel: String? {
        switch source {
        case .hookVariant(let variantIndex):
            let name = HookVariantLabels.tabTitle(for: variantIndex)
            if totalHooks >= 2, let ordinal = hookOrdinal {
                return "Hook \(ordinal) of \(totalHooks), \(name)"
            }
            return name
        case .bodyPage:
            return (totalHooks > 0 && isFirstBodyStage) ? "Main Body" : nil
        }
    }

    /// Strictly static marker kind for `TakeTimelineRecorder` and NLE exports.
    var markerKind: TakeMarkerKind {
        switch source {
        case .hookVariant:
            return .hookVariant
        case .bodyPage:
            if totalHooks > 0 && isFirstBodyStage {
                return .mainBodyStart
            }
            return bodyPageTitle != nil ? .chapter : .pageBreak
        }
    }

    /// Strictly static NLE marker label for hooks (`Hook A`..`Hook E`) and body start (`Main Body`).
    var markerLabel: String {
        switch source {
        case .hookVariant(let variantIndex):
            return HookVariantLabels.tabTitle(for: variantIndex)
        case .bodyPage(let pageIndex):
            if totalHooks > 0 && isFirstBodyStage {
                return "Main Body"
            }
            if let bodyPageTitle {
                return bodyPageTitle
            }
            return "Page \(pageIndex + 1)"
        }
    }

    /// Resolves live stage text directly from the current `hookVariants` and `pages` arrays
    /// so mid-take inline edits never read stale snapshotted copy.
    func resolveText(hookVariants: [String], pages: [String]) -> String {
        switch source {
        case .hookVariant(let variantIndex):
            guard variantIndex >= 0 && variantIndex < hookVariants.count else { return "" }
            return hookVariants[variantIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        case .bodyPage(let pageIndex):
            guard pageIndex >= 0 && pageIndex < pages.count else { return "" }
            return pages[pageIndex].trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

nonisolated struct HookVariantSessionPlan: Equatable, Sendable {
    static let interHookResetCueSeconds: Int = 2

    let stages: [HookShootStage]
    let isFilmingAllHooks: Bool
    let totalHooks: Int

    var hasHooks: Bool { totalHooks > 0 }
    var isEmpty: Bool { stages.isEmpty }

    /// Lightweight O(n) check avoiding `PromptScript` tokenization.
    static func hasPlayableContent(hookVariants: [String], pages: [String]) -> Bool {
        if pages.contains(where: { $0.contains(where: { !$0.isWhitespace }) }) {
            return true
        }
        return hookVariants.prefix(HookVariantLabels.maxCount).contains {
            $0.contains(where: { !$0.isWhitespace })
        }
    }

    /// Builds a deterministic ordered stage plan from the script's hooks and body pages.
    /// - When `filmAllHookVariants` is true: runs all non-empty hooks (`Hook A` -> 2s reset -> `Hook B` -> ... -> `Hook N`)
    ///   then transitions seamlessly (`0s`) into the non-empty main body pages.
    /// - When `filmAllHookVariants` is false: if starting at body page 0 and the active hook is non-empty,
    ///   runs `[Active Hook]` -> seamless (`0s`) -> main body pages; if starting at a later page (`initialBodyPageIndex > 0`),
    ///   starts directly at that body page without replaying the hook.
    static func build(
        hookVariants: [String],
        activeHookVariantIndex: Int,
        pages: [String],
        pageTitles: [String] = [],
        filmAllHookVariants: Bool,
        initialBodyPageIndex: Int = 0
    ) -> HookVariantSessionPlan {
        let cappedHookCount = min(hookVariants.count, HookVariantLabels.maxCount)
        let nonEmptyBodyIndices: [Int] = pages.indices.filter { idx in
            pages[idx].contains(where: { !$0.isWhitespace })
        }

        let selectedHookIndices: [Int]
        if filmAllHookVariants {
            selectedHookIndices = (0..<cappedHookCount).filter { idx in
                hookVariants[idx].contains(where: { !$0.isWhitespace })
            }
        } else if initialBodyPageIndex == 0 || nonEmptyBodyIndices.isEmpty {
            if cappedHookCount > 0 {
                let clamped = min(max(0, activeHookVariantIndex), cappedHookCount - 1)
                if hookVariants[clamped].contains(where: { !$0.isWhitespace }) {
                    selectedHookIndices = [clamped]
                } else {
                    selectedHookIndices = []
                }
            } else {
                selectedHookIndices = []
            }
        } else {
            selectedHookIndices = []
        }

        let bodyIndicesToInclude: [Int]
        if !selectedHookIndices.isEmpty {
            bodyIndicesToInclude = nonEmptyBodyIndices
        } else if nonEmptyBodyIndices.isEmpty {
            bodyIndicesToInclude = []
        } else {
            // Preserve all non-empty body pages so forward/backward page navigation and Page Picker work seamlessly.
            bodyIndicesToInclude = nonEmptyBodyIndices
        }

        var stages: [HookShootStage] = []
        stages.reserveCapacity(selectedHookIndices.count + bodyIndicesToInclude.count)
        let totalHooks = selectedHookIndices.count

        for (ordinalOffset, variantIndex) in selectedHookIndices.enumerated() {
            let hasAnotherHook = (ordinalOffset + 1) < totalHooks
            stages.append(
                HookShootStage(
                    timelineSlot: stages.count,
                    source: .hookVariant(variantIndex: variantIndex),
                    hookOrdinal: ordinalOffset + 1,
                    totalHooks: totalHooks,
                    isFirstBodyStage: false,
                    bodyPageTitle: nil,
                    resetCueSecondsAfter: hasAnotherHook ? interHookResetCueSeconds : 0
                )
            )
        }

        for (bodyOffset, pageIndex) in bodyIndicesToInclude.enumerated() {
            let title: String?
            if pageIndex >= 0 && pageIndex < pageTitles.count {
                let trimmed = pageTitles[pageIndex].trimmingCharacters(in: .whitespacesAndNewlines)
                title = trimmed.isEmpty ? nil : trimmed
            } else {
                title = nil
            }
            stages.append(
                HookShootStage(
                    timelineSlot: stages.count,
                    source: .bodyPage(pageIndex: pageIndex),
                    hookOrdinal: nil,
                    totalHooks: totalHooks,
                    isFirstBodyStage: bodyOffset == 0,
                    bodyPageTitle: title,
                    resetCueSecondsAfter: 0
                )
            )
        }

        return HookVariantSessionPlan(
            stages: stages,
            isFilmingAllHooks: filmAllHookVariants && totalHooks >= 2,
            totalHooks: totalHooks
        )
    }

    func stage(at index: Int) -> HookShootStage? {
        guard index >= 0 && index < stages.count else { return nil }
        return stages[index]
    }

    func initialStageIndex(preferredBodyPageIndex: Int = 0) -> Int {
        guard !stages.isEmpty else { return 0 }
        if totalHooks > 0 {
            return 0
        }
        if let exact = stageIndex(forBodyPageIndex: preferredBodyPageIndex) {
            return exact
        }
        return 0
    }

    func hasNextStage(after index: Int) -> Bool {
        index >= 0 && (index + 1) < stages.count
    }

    func hasPreviousStage(before index: Int) -> Bool {
        index > 0 && index < stages.count
    }

    func nextStageIndex(after index: Int) -> Int? {
        hasNextStage(after: index) ? index + 1 : nil
    }

    func previousStageIndex(before index: Int) -> Int? {
        hasPreviousStage(before: index) ? index - 1 : nil
    }

    func stageIndex(forBodyPageIndex bodyPageIndex: Int) -> Int? {
        stages.firstIndex { stage in
            stage.bodyPageIndex == bodyPageIndex
        }
    }

    func firstBodyStageIndex() -> Int? {
        stages.firstIndex { !$0.isHook }
    }

    func inlineEditTarget(at stageIndex: Int) -> HookShootStageSource? {
        stage(at: stageIndex)?.source
    }

    /// True when finishing `stageIndex` should automatically advance into the next stage
    /// even if the user's global `autoNextPage` preference is disabled.
    func shouldAutoAdvanceAfterHook(at stageIndex: Int) -> Bool {
        guard let current = stage(at: stageIndex) else { return false }
        return current.isHook && hasNextStage(after: stageIndex)
    }

    /// Descriptive headline for the 2-second inter-hook reset overlay (e.g., `"HOOK 2 OF 3 · Hook B"`).
    func nextStageResetCueLabel(after stageIndex: Int) -> String? {
        guard let nextIndex = nextStageIndex(after: stageIndex),
              let nextStage = stage(at: nextIndex) else { return nil }
        if let badge = nextStage.badgeLabel, nextStage.isHook {
            return "\(badge) · \(nextStage.markerLabel)"
        }
        return nextStage.markerLabel
    }
}

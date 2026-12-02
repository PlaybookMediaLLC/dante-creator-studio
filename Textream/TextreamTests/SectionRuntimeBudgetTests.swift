//
//  SectionRuntimeBudgetTests.swift
//  TextreamTests
//
//  Comprehensive unit tests for Issue #41 (Visual Section Runtime Budget Bar):
//  - AC-1: Live section breakdown, CommonMark ATX rules, CJK/cue parity with PromptScript,
//    WPM reactivity, incremental SectionBreakdownCache, and shouldDisplayBar truth table.
//  - AC-2: Exact UTF-16 jump offsets (ASCII, emoji, ZWJ, CRLF), SectionFocusTargetResolver,
//    and hosted NSWindow HighlightingTextEditor.Coordinator.performFocus (selectRange false & true).
//  - AC-3: Preset cap overrun flagging (60s Shorts boundary at 60.4s vs 60.5s, 0-word stubs,
//    nil/<=0 targets, parity with ScriptMetrics.measure), SectionBarLayoutSolver geometry & cap X.
//  - Security & Performance: Bidi/Zalgo title sanitization, segment capping, off-MainActor
//    concurrency, and Release/Debug-calibrated 50k-word + adversarial #/** scaling guardrails.
//

import AppKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Textream

final class SectionRuntimeBudgetTests: XCTestCase {

    // MARK: - Helpers

    private static func repeatWords(_ count: Int, prefix: String = "word") -> String {
        (0..<count).map { "\(prefix)\($0)" }.joined(separator: " ")
    }

    private static func threadCPUTimeNanos() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    private static func medianCPUMilliseconds(iterations: Int = 9, warmups: Int = 2, _ body: () -> Void) -> Double {
        for _ in 0..<warmups {
            body()
        }
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = threadCPUTimeNanos()
            body()
            let elapsedNs = threadCPUTimeNanos() &- start
            samples.append(Double(elapsedNs) / 1_000_000.0)
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    @MainActor
    private static func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    @MainActor
    private final class MacFocusHarness {
        var text: String
        var caretPosition: Int? = nil
        var editorCaretPosition: Int = 0
        var selectionReports: [Bool] = []
        var consumedFocusIDs: [UUID] = []

        init(text: String) {
            self.text = text
        }

        func makeEditor(documentIdentity: String = "script-41:0") -> HighlightingTextEditor {
            HighlightingTextEditor(
                text: Binding(
                    get: { [weak self] in self?.text ?? "" },
                    set: { [weak self] in self?.text = $0 }
                ),
                caretPosition: Binding(
                    get: { [weak self] in self?.caretPosition },
                    set: { [weak self] in self?.caretPosition = $0 }
                ),
                editorCaretPosition: Binding(
                    get: { [weak self] in self?.editorCaretPosition ?? 0 },
                    set: { [weak self] in self?.editorCaretPosition = $0 }
                ),
                documentIdentity: documentIdentity,
                onSelectionHasTextChanged: { [weak self] hasSelection in
                    self?.selectionReports.append(hasSelection)
                },
                onConsumeFocusRequest: { [weak self] id in
                    self?.consumedFocusIDs.append(id)
                }
            )
        }
    }

    @MainActor
    private func makeHostedMacEditor(
        initialText: String,
        documentIdentity: String = "script-41:0"
    ) -> (MacFocusHarness, HighlightingTextEditor.Coordinator, SpeakabilityTextView, NSWindow) {
        let harness = MacFocusHarness(text: initialText)
        let editor = harness.makeEditor(documentIdentity: documentIdentity)

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let textContainer = NSTextContainer(containerSize: NSSize(width: 500, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let textView = SpeakabilityTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 240), textContainer: textContainer)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 240))
        scrollView.documentView = textView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 260),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView

        let coordinator = editor.makeCoordinator()
        coordinator.textView = textView
        coordinator.scrollView = scrollView
        coordinator.lastDocumentIdentity = documentIdentity
        textView.delegate = coordinator
        textView.speakabilityCoordinator = coordinator
        textView.isEditable = true
        textView.string = initialText

        return (harness, coordinator, textView, window)
    }

    // MARK: - AC-1: Per-Section Breakdown, WPM Reactivity, CommonMark & PromptScript Parity

    func testMultiSectionBreakdownMatchesExpectedDurationsAndUpdatesWithWPM() {
        // At 150 WPM (2.5 words/sec):
        // Hook: 35 words -> 14s (0:14)
        // Setup: 112 words -> 44.8s -> 45s (0:45)
        // Core: 475 words -> 190s (3:10)
        // CTA: 50 words -> 20s (0:20)
        let script = """
        # Hook
        [lock eyes with lens] \(Self.repeatWords(35, prefix: "hook"))

        # Setup
        \(Self.repeatWords(112, prefix: "setup"))

        ## Core
        \(Self.repeatWords(475, prefix: "core"))

        # CTA
        \(Self.repeatWords(50, prefix: "cta")) [smile]
        """

        let at150 = ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 150)
        XCTAssertEqual(at150.segments.map(\.title), ["Hook", "Setup", "Core", "CTA"])
        XCTAssertEqual(at150.segments.map(\.formattedDuration), ["0:14", "0:45", "3:10", "0:20"])
        XCTAssertEqual(at150.totalSpokenWordCount, 35 + 112 + 475 + 50)
        XCTAssertTrue(at150.shouldDisplayBar)
        XCTAssertEqual(at150.aggregateMetrics, ScriptMetrics.measure(text: script, wordsPerMinute: 150))

        // Adjusting WPM updates every section duration proportionally without altering spoken counts.
        let at120 = ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 120)
        let at240 = ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 240)
        XCTAssertEqual(at120.totalSpokenWordCount, at150.totalSpokenWordCount)
        XCTAssertEqual(at240.totalSpokenWordCount, at150.totalSpokenWordCount)
        XCTAssertGreaterThan(at120.totalEstimatedSeconds, at150.totalEstimatedSeconds)
        XCTAssertLessThan(at240.totalEstimatedSeconds, at150.totalEstimatedSeconds)

        // WPM clamping on out-of-range inputs
        XCTAssertEqual(ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 0).targetWPM, ScriptMetrics.minWPM)
        XCTAssertEqual(ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: -25).targetWPM, ScriptMetrics.minWPM)
        XCTAssertEqual(ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 999).targetWPM, ScriptMetrics.maxWPM)
    }

    func testScannerMatchesPromptScriptSpokenWordCountsAcrossComplexMarkup() {
        let samples: [String] = [
            "Welcome **everyone** to un**be**lievable **live video** today!",
            "# Opening Hook\nWelcome back [smile] **creators**.",
            "Hello [pause 2s] world[nod]next — 🎬 **123** ***triple***",
            "你好**世界** today [smile] こんにちは カタカナ",
            "Word before [unclosed cue without bracket\n# Next Heading\nstill spoken] after",
            "Just ** ** asterisks and [only cue] and 🎬🔥",
            "## Intro to C#\nBody with #hashtag and     # four-space-indent and ####### seven-hashes",
            "### Closing Hashes ###\nOne two three"
        ]

        for sample in samples {
            let prompt = PromptScript(sample)
            var expectedWords = 0
            var expectedEquiv = 0.0
            for word in prompt.words where !word.isAnnotation {
                expectedWords += 1
                if word.text.count == 1, word.text.unicodeScalars.first?.isPromptCJK == true {
                    expectedEquiv += 0.5
                } else {
                    expectedEquiv += 1.0
                }
            }

            let scanned = SectionRuntimeScanner.measureSpokenWords(in: sample)
            XCTAssertEqual(scanned.spokenWordCount, expectedWords, "Word count mismatch for: \(sample)")
            XCTAssertEqual(scanned.effectiveWordEquivalents, expectedEquiv, accuracy: 0.0001, "Equiv mismatch for: \(sample)")

            let breakdown = ScriptMetrics.sectionBreakdown(text: sample, wordsPerMinute: 150)
            let metrics = ScriptMetrics.measure(text: sample, wordsPerMinute: 150)
            XCTAssertEqual(breakdown.totalSpokenWordCount, expectedWords)
            XCTAssertEqual(breakdown.totalEstimatedSeconds, metrics.estimatedSeconds)
        }
    }

    func testCommonMarkATXEdgeCasesAndPreambleAndMultiPageHandling() {
        let page0 = """
        Opening preamble spoken words before any heading.

        # Intro to C#
        \(Self.repeatWords(10))

        ## Setup ##
        \(Self.repeatWords(15))

        # ###
        #hashtag is not a heading
            # four spaces is not a heading
        ####### seven hashes is not a heading

        # EOF Heading With No Body
        """
        let page1 = "Second page has no headings but twenty spoken words: \(Self.repeatWords(10))"
        let page2 = ""

        let breakdown = ScriptMetrics.sectionBreakdown(
            pages: [page0, page1, page2],
            pageTitles: ["   ", "Main Demo"],
            wordsPerMinute: 150
        )

        // Page 0: preamble ("Page 1"), "Intro to C#", "Setup", "EOF Heading With No Body"
        // Page 1: "Main Demo"
        // Page 2: "Page 3" (empty)
        XCTAssertEqual(
            breakdown.segments.map(\.title),
            ["Page 1", "Intro to C#", "Setup", "EOF Heading With No Body", "Main Demo", "Page 3"]
        )
        XCTAssertEqual(breakdown.segments.map(\.pageIndex), [0, 0, 0, 0, 1, 2])
        XCTAssertFalse(breakdown.segments[0].isExplicitHeading)
        XCTAssertTrue(breakdown.segments[1].isExplicitHeading)
        XCTAssertEqual(breakdown.segments[3].spokenWordCount, 0)
        XCTAssertEqual(breakdown.segments[3].estimatedSeconds, 0)
        XCTAssertEqual(breakdown.segments[5].spokenWordCount, 0)
        XCTAssertEqual(breakdown.segments[5].utf16Range, NSRange(location: 0, length: 0))

        // Duplicate heading titles across same/different pages still have unique stable IDs
        let dup = ScriptMetrics.sectionBreakdown(
            pages: ["# Hook\nHello\n# Hook\nWorld", "# Hook\nAgain"],
            wordsPerMinute: 150
        )
        let ids = dup.segments.map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
        XCTAssertEqual(ids, ["0-0", "0-1", "1-0"])
    }

    func testSegmentIDsRemainStableWhileTypingInEarlierSection() {
        let before = "# Hook\nHello\n\n# Body\nMain content\n\n# CTA\nSubscribe"
        let after = "# Hook\nHello creators adding lots of new words here\n\n# Body\nMain content\n\n# CTA\nSubscribe"

        let b1 = ScriptMetrics.sectionBreakdown(text: before)
        let b2 = ScriptMetrics.sectionBreakdown(text: after)

        XCTAssertEqual(b1.segments.map(\.id), b2.segments.map(\.id))
        XCTAssertGreaterThan(b2.segments[1].utf16Range.location, b1.segments[1].utf16Range.location)
    }

    func testIncrementalCacheReusesUnchangedPagesAndReprojectsOnWPMChange() {
        var cache = SectionBreakdownCache()
        let pages = [
            "# Hook\n\(Self.repeatWords(25))",
            "# Core\n\(Self.repeatWords(150))",
            "# CTA\n\(Self.repeatWords(25))"
        ]

        let first = cache.breakdown(pages: pages, wordsPerMinute: 150, targetDurationSeconds: 60)
        XCTAssertEqual(first.totalSpokenWordCount, 200)
        XCTAssertEqual(first.totalEstimatedSeconds, 80)
        XCTAssertTrue(first.isOverBudget)

        // Changing WPM re-projects cleanly without changing word counts
        let faster = cache.breakdown(pages: pages, wordsPerMinute: 200, targetDurationSeconds: 60)
        XCTAssertEqual(faster.totalSpokenWordCount, 200)
        XCTAssertEqual(faster.totalEstimatedSeconds, 60)
        XCTAssertFalse(faster.isOverBudget)

        // Editing only page 0 updates page 0 and preserves pages 1 & 2
        var edited = pages
        edited[0] = "# Hook\n\(Self.repeatWords(50))"
        let updated = cache.breakdown(pages: edited, wordsPerMinute: 200, targetDurationSeconds: 60)
        XCTAssertEqual(updated.totalSpokenWordCount, 225)
        XCTAssertTrue(updated.isOverBudget)
        XCTAssertEqual(updated.segments[0].spokenWordCount, 50)
        XCTAssertEqual(updated.segments[1].spokenWordCount, 150)

        // Empty pages array returns empty breakdown safely
        let empty = cache.breakdown(pages: [], wordsPerMinute: 150, targetDurationSeconds: 60)
        XCTAssertTrue(empty.segments.isEmpty)
        XCTAssertFalse(empty.shouldDisplayBar)
    }

    func testShouldDisplayBarTruthTable() {
        // Empty script -> hidden
        XCTAssertFalse(ScriptMetrics.sectionBreakdown(text: "", targetDurationSeconds: nil).shouldDisplayBar)
        // Cue-only script under 60s Shorts cap (0 spoken words) -> hidden
        XCTAssertFalse(ScriptMetrics.sectionBreakdown(text: "[pause 2s] [smile]", targetDurationSeconds: 60).shouldDisplayBar)
        // Single untitled page without headings & no preset cap -> hidden
        XCTAssertFalse(ScriptMetrics.sectionBreakdown(text: "Hello world from Dante.", targetDurationSeconds: nil).shouldDisplayBar)
        // Single page WITH preset cap & spoken words -> visible
        XCTAssertTrue(ScriptMetrics.sectionBreakdown(text: "Hello world from Dante.", targetDurationSeconds: 60).shouldDisplayBar)
        // Single page WITH explicit `# Heading` (even 0 spoken words) -> visible
        XCTAssertTrue(ScriptMetrics.sectionBreakdown(text: "# Hook", targetDurationSeconds: nil).shouldDisplayBar)
        // Multi-page script (even untitled/no headings) -> visible
        XCTAssertTrue(ScriptMetrics.sectionBreakdown(pages: ["Page one", "Page two"], targetDurationSeconds: nil).shouldDisplayBar)
    }

    // MARK: - AC-3: Preset Budget Overrun Flagging, Boundaries & Parity

    func testPresetBudgetBoundaryAndRoundingParityWithScriptMetrics() {
        // At 150 WPM (2.5 words/sec):
        // 150 words = 60.0s -> Fits 60s (NOT flagged)
        // 151 words = 60.4s -> rounds to 60s -> Fits 60s (NOT flagged, budgetCapFraction == nil)
        // 152 words = 60.8s -> rounds to 61s -> Over 60s (flagged, +1s over)
        let exact150 = "# Hook\n\(Self.repeatWords(75))\n\n# Body\n\(Self.repeatWords(75))"
        let b150 = ScriptMetrics.sectionBreakdown(text: exact150, wordsPerMinute: 150, targetDurationSeconds: 60)
        XCTAssertEqual(b150.totalEstimatedSeconds, 60)
        XCTAssertFalse(b150.isOverBudget)
        XCTAssertNil(b150.budgetCapFraction)
        XCTAssertTrue(b150.segments.allSatisfy { !$0.exceedsBudget })

        let exact151 = "# Hook\n\(Self.repeatWords(150))\n\n# CTA\none"
        let b151 = ScriptMetrics.sectionBreakdown(text: exact151, wordsPerMinute: 150, targetDurationSeconds: 60)
        let m151 = ScriptMetrics.measure(text: exact151, wordsPerMinute: 150)
        XCTAssertEqual(m151.estimatedSeconds, 60)
        XCTAssertEqual(b151.totalEstimatedSeconds, 60)
        XCTAssertFalse(b151.isOverBudget)
        XCTAssertNil(b151.budgetCapFraction)
        XCTAssertFalse(b151.segments[1].exceedsBudget)

        let exact152 = "# Hook\n\(Self.repeatWords(150))\n\n# CTA\none two"
        let b152 = ScriptMetrics.sectionBreakdown(text: exact152, wordsPerMinute: 150, targetDurationSeconds: 60)
        let m152 = ScriptMetrics.measure(text: exact152, wordsPerMinute: 150)
        XCTAssertEqual(m152.estimatedSeconds, 61)
        XCTAssertEqual(b152.totalEstimatedSeconds, 61)
        XCTAssertTrue(b152.isOverBudget)
        XCTAssertEqual(b152.overBudgetSeconds, 1)
        XCTAssertNotNil(b152.budgetCapFraction)
        XCTAssertFalse(b152.segments[0].exceedsBudget)
        XCTAssertTrue(b152.segments[1].exceedsBudget)
        XCTAssertEqual(b152.segments[1].overBudgetSeconds, 1)

        // 75s script with trailing 0-word `# Outro` stub: crossing & non-empty overrun sections flagged,
        // empty `# Outro` stub is NOT falsely flagged.
        let over75 = """
        # Hook
        \(Self.repeatWords(50))

        # Setup
        \(Self.repeatWords(75))

        # Core
        \(Self.repeatWords(63))

        # Outro
        [fade out]
        """
        let b75 = ScriptMetrics.sectionBreakdown(text: over75, wordsPerMinute: 150, targetDurationSeconds: 60)
        XCTAssertTrue(b75.isOverBudget)
        XCTAssertEqual(b75.segments.map(\.exceedsBudget), [false, false, true, false])

        // Oversized 90s single `# Hook` is flagged
        let hook90 = "# Hook\n\(Self.repeatWords(225))"
        let b90 = ScriptMetrics.sectionBreakdown(text: hook90, wordsPerMinute: 150, targetDurationSeconds: 60)
        XCTAssertTrue(b90.isOverBudget)
        XCTAssertEqual(b90.overBudgetSeconds, 30)
        XCTAssertEqual(b90.segments.map(\.exceedsBudget), [true])

        // Many tiny 1-word sections: total matches ScriptMetrics.measure (4s), NOT sum of max(1, ...) (10s)
        let tenOnes = (1...10).map { "# S\($0)\nword\($0)" }.joined(separator: "\n")
        let bTiny = ScriptMetrics.sectionBreakdown(text: tenOnes, wordsPerMinute: 150, targetDurationSeconds: 60)
        XCTAssertEqual(bTiny.totalEstimatedSeconds, ScriptMetrics.measure(text: tenOnes, wordsPerMinute: 150).estimatedSeconds)
        XCTAssertEqual(bTiny.totalEstimatedSeconds, 4)

        // Non-positive or nil targets disable budget flagging safely (no Int.min overflow / div-by-zero)
        for badTarget in [nil, 0, -60, Int.min] as [Int?] {
            let safe = ScriptMetrics.sectionBreakdown(text: hook90, wordsPerMinute: 150, targetDurationSeconds: badTarget)
            XCTAssertNil(safe.targetDurationSeconds)
            XCTAssertFalse(safe.isOverBudget)
            XCTAssertEqual(safe.overBudgetSeconds, 0)
            XCTAssertNil(safe.budgetCapFraction)
        }
    }

    // MARK: - AC-2: UTF-16 Offsets, Focus Resolver & Hosted NSWindow performFocus

    func testUTF16OffsetsMatchNSStringWithEmojiZWJCombiningAndCRLF() {
        let raw = "🎬 Intro line\r\n# Hook 👨‍👩‍👧‍👦 café\r\nSpoken body e\u{0301}\r\n# CTA 🎯\r\nFinal line"
        let breakdown = ScriptMetrics.sectionBreakdown(text: raw, wordsPerMinute: 150)
        let ns = raw as NSString

        XCTAssertEqual(breakdown.segments.count, 3)
        XCTAssertEqual(ns.substring(with: breakdown.segments[0].utf16Range), "🎬 Intro line")
        XCTAssertEqual(ns.substring(with: breakdown.segments[1].utf16Range), "# Hook 👨‍👩‍👧‍👦 café")
        XCTAssertEqual(ns.substring(with: breakdown.segments[2].utf16Range), "# CTA 🎯")
    }

    func testSectionFocusTargetResolverHandlesSelectionCaretEmptyAndInvalidRanges() {
        // selectRange == true (Speakability diagnostic)
        let diag = SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: 5, length: 10), textLength: 20, selectRange: true)
        XCTAssertEqual(diag?.selectionRange, NSRange(location: 5, length: 10))
        XCTAssertEqual(diag?.hasSelection, true)
        XCTAssertNil(SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: 0, length: 0), textLength: 20, selectRange: true))
        XCTAssertNil(SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: 0, length: 5), textLength: 0, selectRange: true))

        // selectRange == false (section jump caret)
        let caret = SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: 5, length: 10), textLength: 20, selectRange: false)
        XCTAssertEqual(caret?.selectionRange, NSRange(location: 5, length: 0))
        XCTAssertEqual(caret?.scrollRange, NSRange(location: 5, length: 10))
        XCTAssertEqual(caret?.indicatorRange, NSRange(location: 5, length: 10))
        XCTAssertEqual(caret?.hasSelection, false)

        // Empty page & zero-length range succeed cleanly when selectRange == false
        let emptyPage = SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: 0, length: 0), textLength: 0, selectRange: false)
        XCTAssertEqual(emptyPage?.selectionRange, NSRange(location: 0, length: 0))
        XCTAssertNil(emptyPage?.indicatorRange)
        XCTAssertEqual(emptyPage?.hasSelection, false)

        // Reject NSNotFound & negative locations
        XCTAssertNil(SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: NSNotFound, length: 0), textLength: 20, selectRange: false))
        XCTAssertNil(SectionFocusTargetResolver.resolve(utf16Range: NSRange(location: -1, length: 4), textLength: 20, selectRange: false))

        // Surrogate-pair snapping: "🎬 Hello" -> UTF-16 index 1 is low surrogate of 🎬, must snap back to 0
        let emojiNS = "🎬 Hello" as NSString
        XCTAssertEqual(SectionFocusTargetResolver.snappedCaretLocation(1, in: emojiNS), 0)
        XCTAssertEqual(SectionFocusTargetResolver.snappedCaretLocation(2, in: emojiNS), 2)
        XCTAssertEqual(SectionFocusTargetResolver.snappedCaretLocation(999, in: emojiNS), emojiNS.length)
        XCTAssertEqual(
            SectionFocusTargetResolver.snappedRange(NSRange(location: 1, length: 1), in: emojiNS),
            NSRange(location: 0, length: 2)
        )
    }

    @MainActor
    func testHostedMacEditorPerformFocusSupportsCaretJumpAndDiagnosticSelection() async {
        let script = "# Hook\n\(Self.repeatWords(20))\n\n# Setup 🎬\n\(Self.repeatWords(20))\n\n# CTA\nSubscribe now."
        let breakdown = ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 150)
        let cta = breakdown.segments[2]

        let (harness, coordinator, textView, window) = makeHostedMacEditor(
            initialText: script,
            documentIdentity: "script-41:0"
        )
        defer { _ = window }

        // 1. selectRange == true (existing Speakability behavior): selects full range and reports hasSelection == true
        let diagReq = SpeakabilityFocusRequest(
            utf16Range: cta.utf16Range,
            diagnosticHeadline: "Diag",
            selectRange: true,
            documentIdentity: "script-41:0"
        )
        coordinator.performFocus(diagReq, on: textView, showFindIndicator: false)
        await Self.drainMainQueue()
        XCTAssertEqual(textView.selectedRange(), cta.utf16Range)
        XCTAssertEqual(harness.selectionReports.last, true)
        XCTAssertEqual(harness.consumedFocusIDs.last, diagReq.id)

        // 2. selectRange == false (section bar jump): places zero-length caret & clears hasSelection
        let jumpReq = SpeakabilityFocusRequest(
            utf16Range: cta.utf16Range,
            diagnosticHeadline: cta.title,
            selectRange: false,
            targetPageIndex: 0,
            documentIdentity: "script-41:0"
        )
        coordinator.performFocus(jumpReq, on: textView, showFindIndicator: false)
        await Self.drainMainQueue()
        XCTAssertEqual(textView.selectedRange(), NSRange(location: cta.utf16Range.location, length: 0))
        XCTAssertEqual(harness.selectionReports.last, false)
        XCTAssertEqual(harness.consumedFocusIDs.last, jumpReq.id)

        // 3. Stale documentIdentity is rejected cleanly (selection unchanged, still consumed)
        let staleReq = SpeakabilityFocusRequest(
            utf16Range: NSRange(location: 0, length: 6),
            diagnosticHeadline: "Hook",
            selectRange: false,
            documentIdentity: "other-script:0"
        )
        coordinator.performFocus(staleReq, on: textView, showFindIndicator: false)
        await Self.drainMainQueue()
        XCTAssertEqual(textView.selectedRange(), NSRange(location: cta.utf16Range.location, length: 0))
        XCTAssertEqual(harness.consumedFocusIDs.last, staleReq.id)

        // 4. Mid-surrogate offset snaps safely without crashing (including showFindIndicator path)
        let setupSeg = breakdown.segments[1]
        let emojiLoc = (script as NSString).range(of: "🎬").location
        let midSurrogateReq = SpeakabilityFocusRequest(
            utf16Range: NSRange(location: emojiLoc + 1, length: 1),
            diagnosticHeadline: setupSeg.title,
            selectRange: false,
            documentIdentity: "script-41:0"
        )
        coordinator.performFocus(midSurrogateReq, on: textView, showFindIndicator: true)
        await Self.drainMainQueue()
        XCTAssertEqual(textView.selectedRange(), NSRange(location: emojiLoc, length: 0))

        // 5. Active IME marked text blocks same-page performFocus without corrupting composition
        textView.setMarkedText(
            "かん",
            selectedRange: NSRange(location: 2, length: 0),
            replacementRange: NSRange(location: NSNotFound, length: 0)
        )
        if textView.hasMarkedText() {
            let imeSelectedBefore = textView.selectedRange()
            let imeReq = SpeakabilityFocusRequest(
                utf16Range: NSRange(location: 0, length: 6),
                diagnosticHeadline: "Hook",
                selectRange: false,
                documentIdentity: "script-41:0"
            )
            coordinator.performFocus(imeReq, on: textView, showFindIndicator: false)
            await Self.drainMainQueue()
            XCTAssertEqual(textView.selectedRange(), imeSelectedBefore)
            XCTAssertEqual(harness.consumedFocusIDs.last, imeReq.id)
            textView.unmarkText()
        }

        // 6. Empty text buffer handles selectRange == false gracefully
        textView.string = ""
        let emptyReq = SpeakabilityFocusRequest(
            utf16Range: NSRange(location: 0, length: 0),
            diagnosticHeadline: "Page 2",
            selectRange: false,
            documentIdentity: "script-41:0"
        )
        coordinator.performFocus(emptyReq, on: textView, showFindIndicator: false)
        await Self.drainMainQueue()
        XCTAssertEqual(textView.selectedRange(), NSRange(location: 0, length: 0))
    }

    // MARK: - Bar Layout Solver, Hit-Testing, Active Segment & Security Sanitization

    func testBarLayoutSolverInvariantsCapLineInterpolationHitTestingAndCapping() {
        // 1. Outline-only script (0 words, 2 headings): no NaN / Infinity, equal placeholders
        let outline = ScriptMetrics.sectionBreakdown(text: "# Hook\n\n# Setup", targetDurationSeconds: 60)
        let outlineLayout = SectionBarLayoutSolver.solve(breakdown: outline, availableWidth: 300)
        XCTAssertTrue(outlineLayout.isOutlineOnlyPlaceholder)
        XCTAssertEqual(outlineLayout.rects.count, 2)
        XCTAssertNil(outlineLayout.capLineX)
        XCTAssertTrue(outlineLayout.rects.allSatisfy { $0.width.isFinite && $0.width > 0 })

        // 2. Zero / negative / NaN availableWidth returns empty safely
        XCTAssertTrue(SectionBarLayoutSolver.solve(breakdown: outline, availableWidth: 0).rects.isEmpty)
        XCTAssertTrue(SectionBarLayoutSolver.solve(breakdown: outline, availableWidth: -50).rects.isEmpty)
        XCTAssertTrue(SectionBarLayoutSolver.solve(breakdown: outline, availableWidth: .nan).rects.isEmpty)

        // 3. Under-budget headroom returns nil on segment(atX:) instead of falsely matching last segment
        // 25 words at 150 WPM = 10s out of 60s cap -> filledWidth ~ 50pt out of 300pt
        let shortScript = "# Hook\n\(Self.repeatWords(15))\n\n# CTA\n\(Self.repeatWords(10))"
        let bShort = ScriptMetrics.sectionBreakdown(text: shortScript, wordsPerMinute: 150, targetDurationSeconds: 60)
        let shortLayout = SectionBarLayoutSolver.solve(breakdown: bShort, availableWidth: 300, gap: 2, minSegmentWidth: 6)
        XCTAssertLessThan(shortLayout.filledWidth, 100.0)
        XCTAssertEqual(shortLayout.segment(atX: shortLayout.rects[0].x + 2.0), bShort.segments[0])
        XCTAssertEqual(shortLayout.segment(atX: shortLayout.rects[1].x + 2.0), bShort.segments[1])
        XCTAssertNil(shortLayout.segment(atX: shortLayout.filledWidth + 50.0, tolerance: 0.0))
        XCTAssertNil(shortLayout.segment(atX: -10.0, tolerance: 0.0))
        XCTAssertNil(shortLayout.segment(atX: .nan))

        // activeSegmentID resolves preamble, heading boundaries, and EOF cleanly
        let activeScript = "Preamble text\n# Hook\nHello world\n# CTA\nBye"
        let bActive = ScriptMetrics.sectionBreakdown(pages: [activeScript, "# PageTwo\nMore words"])
        XCTAssertEqual(bActive.activeSegmentID(pageIndex: 0, caretUTF16Offset: 0), "0-0")
        XCTAssertEqual(bActive.activeSegmentID(pageIndex: 0, caretUTF16Offset: bActive.segments[1].utf16Range.location), "0-1")
        XCTAssertEqual(bActive.activeSegmentID(pageIndex: 0, caretUTF16Offset: 999), "0-2")
        XCTAssertEqual(bActive.activeSegmentID(pageIndex: 1, caretUTF16Offset: nil), "1-0")
        XCTAssertNil(bActive.activeSegmentID(pageIndex: 5, caretUTF16Offset: 0))

        // 4. Visual capLineX lands strictly inside the exact crossing segment even under extreme ratios
        // Hook: 5 words (2s), Core: 225 words (90s), CTA: 5 words (2s) -> 60s cap crosses inside Core!
        let extreme = "# Hook\n\(Self.repeatWords(5))\n\n# Core\n\(Self.repeatWords(225))\n\n# CTA\n\(Self.repeatWords(5))"
        let bExtreme = ScriptMetrics.sectionBreakdown(text: extreme, wordsPerMinute: 150, targetDurationSeconds: 60)
        let layout = SectionBarLayoutSolver.solve(breakdown: bExtreme, availableWidth: 300, gap: 2, minSegmentWidth: 10)
        XCTAssertEqual(layout.rects.count, 3)
        let coreRect = layout.rects[1]
        guard let capX = layout.capLineX else {
            return XCTFail("Expected capLineX for over-budget script")
        }
        XCTAssertGreaterThanOrEqual(capX, coreRect.x)
        XCTAssertLessThanOrEqual(capX, coreRect.x + coreRect.width)
        XCTAssertLessThanOrEqual(layout.filledWidth, 300.01)

        // 5. Adversarial 200 headings coalesce to maxRenderedSegments (48) without overflow
        let manyHeadings = (1...200).map { "# S\($0)\nhello world" }.joined(separator: "\n")
        let bMany = ScriptMetrics.sectionBreakdown(text: manyHeadings, wordsPerMinute: 150, targetDurationSeconds: 60)
        let cappedLayout = SectionBarLayoutSolver.solve(breakdown: bMany, availableWidth: 250)
        XCTAssertEqual(cappedLayout.rects.count, SectionBarLayoutSolver.maxRenderedSegments)
        XCTAssertTrue(cappedLayout.rects.last?.isCoalescedTail == true)
        XCTAssertLessThanOrEqual(cappedLayout.filledWidth, 250.01)
        XCTAssertTrue(cappedLayout.rects.allSatisfy { $0.width.isFinite && $0.width > 0 })

        // 6. Palette cycling wraps safely for 20+ sections
        for idx in 0..<25 {
            _ = SectionSegmentPalette.color(forIndex: idx, isDark: true, increasedContrast: false)
            _ = SectionSegmentPalette.color(forIndex: idx, isDark: false, increasedContrast: true)
        }
    }

    func testTitleSanitizationStripsBidiControlsAndBoundsZalgo() {
        // Bidi RLO spoofing attempt
        let bidi = "# Intro\u{202E}41:0\u{2066}Test\u{2069}\nHello world"
        let bBidi = ScriptMetrics.sectionBreakdown(text: bidi)
        XCTAssertEqual(bBidi.segments.first?.title, "Intro41:0Test")
        XCTAssertFalse(bBidi.segments.first?.title.unicodeScalars.contains { $0.value == 0x202E } ?? true)

        // Zalgo combining diacritics + huge 10KB heading
        let zalgo = "# " + "a" + String(repeating: "\u{0301}", count: 5_000) + " " + String(repeating: "x", count: 5_000) + "\nHello"
        let bZalgo = ScriptMetrics.sectionBreakdown(text: zalgo)
        let title = bZalgo.segments.first?.title ?? ""
        XCTAssertFalse(title.isEmpty)
        XCTAssertLessThanOrEqual(title.count, SectionRuntimeFormatting.maxTitleCharacters)
        XCTAssertLessThanOrEqual(title.utf16.count, SectionRuntimeFormatting.maxTitleUTF16Units)

        // Natural spoken VoiceOver durations
        XCTAssertEqual(SectionRuntimeFormatting.spokenDuration(seconds: 0), "0 seconds")
        XCTAssertEqual(SectionRuntimeFormatting.spokenDuration(seconds: 1), "1 second")
        XCTAssertEqual(SectionRuntimeFormatting.spokenDuration(seconds: 14), "14 seconds")
        XCTAssertEqual(SectionRuntimeFormatting.spokenDuration(seconds: 65), "1 minute 5 seconds")
        XCTAssertEqual(SectionRuntimeFormatting.spokenDuration(seconds: 3661), "1 hour 1 minute 1 second")
    }

    // MARK: - Concurrency & Performance Regression Guardrails

    func testBreakdownExecutesOffMainActorUnderStrictConcurrency() async {
        let pages = ["# Hook\n\(Self.repeatWords(40))", "# Core\n\(Self.repeatWords(160))"]
        let breakdown = await Task.detached(priority: .userInitiated) {
            ScriptMetrics.sectionBreakdown(pages: pages, wordsPerMinute: 165, targetDurationSeconds: 60)
        }.value
        XCTAssertEqual(breakdown.totalSpokenWordCount, 200)
        XCTAssertTrue(breakdown.isOverBudget)
    }

    func testLargeScriptPerformanceIncrementalCacheAndAdversarialLinearScaling() {
        // 50 pages × 1,000 words = 50,000 words with 200 `#` headings (4 per page)
        let pageBody: String = (0..<4).map { sec in
            "# Section \(sec + 1)\n" + Self.repeatWords(250, prefix: "studio")
        }.joined(separator: "\n\n")
        let fiftyPages = Array(repeating: pageBody, count: 50)
        let fivePages = Array(repeating: pageBody, count: 5)

        // Cold full 50k-word parse
        var sink = 0
        let cold50kMs = Self.medianCPUMilliseconds(iterations: 5, warmups: 1) {
            let b = ScriptMetrics.sectionBreakdown(pages: fiftyPages, wordsPerMinute: 150, targetDurationSeconds: 60)
            sink &+= b.totalSpokenWordCount
        }
        let cold5kMs = Self.medianCPUMilliseconds(iterations: 5, warmups: 1) {
            let b = ScriptMetrics.sectionBreakdown(pages: fivePages, wordsPerMinute: 150, targetDurationSeconds: 60)
            sink &+= b.totalSpokenWordCount
        }

        // Incremental single-page edit + WPM slider re-projection via SectionBreakdownCache
        var cache = SectionBreakdownCache()
        _ = cache.breakdown(pages: fiftyPages, wordsPerMinute: 150, targetDurationSeconds: 60)

        var toggle = false
        let editPageA = pageBody + " extra"
        let editPageB = pageBody + " edited"
        var editedPages = fiftyPages
        let incrementalMs = Self.medianCPUMilliseconds(iterations: 9, warmups: 2) {
            toggle.toggle()
            editedPages[0] = toggle ? editPageA : editPageB
            let b = cache.breakdown(pages: editedPages, wordsPerMinute: 150, targetDurationSeconds: 60)
            sink &+= b.totalSpokenWordCount
        }

        var wpmToggle = false
        let wpmProjectionMs = Self.medianCPUMilliseconds(iterations: 11, warmups: 2) {
            wpmToggle.toggle()
            let b = cache.breakdown(pages: editedPages, wordsPerMinute: wpmToggle ? 150 : 175, targetDurationSeconds: 60)
            sink &+= b.totalEstimatedSeconds
        }

        // Adversarial unclosed `**` + 5,000 `#` lines + Cocoa-bridged NSString must stay strictly O(N)
        let adversarial = String(repeating: "**a ", count: 4_000) + "\n" + (0..<2_000).map { "# H\($0)\nhello" }.joined(separator: "\n")
        let bridged = (NSString(string: adversarial)) as String
        let adversarialMs = Self.medianCPUMilliseconds(iterations: 5, warmups: 1) {
            let b = ScriptMetrics.sectionBreakdown(text: bridged, wordsPerMinute: 150)
            sink &+= b.segments.count
        }
        XCTAssertGreaterThan(sink, 0)

        #if !DEBUG
        XCTAssertLessThan(cold50kMs, 60.0, "Release cold 50k-word breakdown too slow: \(cold50kMs)ms")
        XCTAssertLessThan(incrementalMs, 4.0, "Release incremental single-page edit too slow: \(incrementalMs)ms")
        XCTAssertLessThan(wpmProjectionMs, 1.0, "Release WPM projection too slow: \(wpmProjectionMs)ms")
        XCTAssertLessThan(adversarialMs, 40.0, "Release adversarial input too slow: \(adversarialMs)ms")
        #else
        // Debug (-Onone + LLVM coverage) runs ~15-30x slower; assert bounded execution + linear scaling.
        XCTAssertLessThan(cold50kMs, 2_500.0, "Debug cold 50k-word breakdown unexpectedly slow: \(cold50kMs)ms")
        XCTAssertLessThan(incrementalMs, 120.0, "Debug incremental single-page edit unexpectedly slow: \(incrementalMs)ms")
        XCTAssertLessThan(wpmProjectionMs, 25.0, "Debug WPM projection unexpectedly slow: \(wpmProjectionMs)ms")
        XCTAssertLessThan(adversarialMs, 1_500.0, "Debug adversarial input unexpectedly slow: \(adversarialMs)ms")
        #endif

        // Linear O(N) scaling check: 10x pages must stay well below 18x CPU time.
        let denom = max(cold5kMs, 0.25)
        XCTAssertLessThan(
            cold50kMs / denom,
            18.0,
            "Section breakdown scaled super-linearly: 50k=\(cold50kMs)ms vs 5k=\(cold5kMs)ms"
        )
    }
}

//
//  SectionRuntimeBudgetIOSTests.swift
//  TextreamiOSTests
//
//  Swift Testing suite for Issue #41 (Visual Section Runtime Budget Bar) on iOS:
//  - Swift 6 off-MainActor `nonisolated` concurrency proof
//  - Live AppModel reactivity on script edits, preset switches, and WPM adjustments
//  - Hosted UIWindow BracketHighlightingTextEditor.Coordinator.performFocus tests
//    for both `selectRange: false` (section caret jump) and `selectRange: true`
//    (Speakability diagnostics), verifying keyboard focus policy, async selection
//    callbacks, empty pages, surrogate boundaries, IME marked-text refusal, and
//    documentIdentity guards.
//

import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TextreamiOS

@Suite("Visual Section Runtime Budget Bar (iOS)")
struct SectionRuntimeBudgetIOSTests {

    @MainActor
    private static func drainMainQueue() async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            DispatchQueue.main.async {
                continuation.resume()
            }
        }
    }

    @MainActor
    private final class IOSFocusHarness {
        var text: String
        var isFocused: Bool = false
        var selectionCallbacks: [(Bool, NSRange?)] = []
        var consumedFocusIDs: [UUID] = []

        init(text: String) {
            self.text = text
        }

        func makeEditor(documentIdentity: String = "ios-script-41#0") -> BracketHighlightingTextEditor {
            BracketHighlightingTextEditor(
                text: Binding(
                    get: { [weak self] in self?.text ?? "" },
                    set: { [weak self] in self?.text = $0 }
                ),
                isFocused: Binding(
                    get: { [weak self] in self?.isFocused ?? false },
                    set: { [weak self] in self?.isFocused = $0 }
                ),
                accessibilityLabel: "Script",
                accessibilityIdentifier: "scriptEditor",
                documentIdentity: documentIdentity,
                onSelectionHasTextChanged: { [weak self] hasSelection, range in
                    self?.selectionCallbacks.append((hasSelection, range))
                },
                onConsumeFocusRequest: { [weak self] id in
                    self?.consumedFocusIDs.append(id)
                }
            )
        }
    }

    // MARK: - Swift 6 Off-Main-Actor Concurrency Proof

    @Test nonisolated
    func breakdownScannerLayoutAndResolverExecuteOffMainActor() {
        let script = """
        # Hook
        \(Array(repeating: "hook", count: 40).joined(separator: " "))

        # Core
        \(Array(repeating: "core", count: 140).joined(separator: " "))
        """
        let breakdown = ScriptMetrics.sectionBreakdown(
            text: script,
            wordsPerMinute: 165,
            targetDurationSeconds: 60
        )
        #expect(breakdown.segments.count == 2)
        #expect(breakdown.totalSpokenWordCount == 180)
        #expect(breakdown.isOverBudget)
        #expect(breakdown.segments[0].exceedsBudget == false)
        #expect(breakdown.segments[1].exceedsBudget == true)
        #expect(breakdown.activeSegmentID(pageIndex: 0, caretUTF16Offset: 0) == "0-0")
        #expect(breakdown.activeSegmentID(pageIndex: 0, caretUTF16Offset: breakdown.segments[1].utf16Range.location) == "0-1")

        let layout = SectionBarLayoutSolver.solve(breakdown: breakdown, availableWidth: 320)
        #expect(layout.rects.count == 2)
        #expect(layout.capLineX != nil)
        #expect(layout.segment(atX: 5.0) == breakdown.segments[0])

        let resolved = SectionFocusTargetResolver.resolve(
            utf16Range: breakdown.segments[1].utf16Range,
            textLength: (script as NSString).length,
            selectRange: false
        )
        #expect(resolved?.selectionRange.length == 0)
        #expect(resolved?.hasSelection == false)
    }

    // MARK: - AC-1 & AC-3: AppModel Live Reactivity

    @MainActor
    @Test
    func appModelScriptEditPresetAndWPMUpdatesDriveBreakdownLive() throws {
        let suiteName = "SectionRuntimeBudgetIOSTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        var cache = SectionBreakdownCache()

        // Start on YouTube Studio (no hard target duration)
        model.apply(preset: CreatorPreset.preset(for: .youtubeStudio))
        let seventyWords = Array(repeating: "creator", count: 70).joined(separator: " ")
        let hundredTwentyWords = Array(repeating: "studio", count: 120).joined(separator: " ")
        model.script = "# Hook\n\(seventyWords)\n\n# Body\n\(hundredTwentyWords)"

        let ytBreakdown = cache.breakdown(
            pages: model.activePages,
            pageTitles: model.activePageTitles,
            wordsPerMinute: model.activeTargetWPM,
            targetDurationSeconds: model.activePreset?.targetDurationSeconds
        )
        #expect(ytBreakdown.segments.map(\.title) == ["Hook", "Body"])
        #expect(ytBreakdown.totalSpokenWordCount == 190)
        #expect(!ytBreakdown.isOverBudget)
        #expect(ytBreakdown.aggregateMetrics == model.scriptMetrics)

        // Switching to Shorts / Reels (60s cap, 165 WPM) flags Body as exceeding 60s
        model.apply(preset: CreatorPreset.preset(for: .shortsReels))
        let shortsBreakdown = cache.breakdown(
            pages: model.activePages,
            pageTitles: model.activePageTitles,
            wordsPerMinute: model.activeTargetWPM,
            targetDurationSeconds: model.activePreset?.targetDurationSeconds
        )
        #expect(shortsBreakdown.targetWPM == 165)
        #expect(shortsBreakdown.targetDurationSeconds == 60)
        #expect(shortsBreakdown.isOverBudget)
        #expect(shortsBreakdown.segments[0].exceedsBudget == false)
        #expect(shortsBreakdown.segments[1].exceedsBudget == true)

        // Increasing WPM to 210 brings 190 words (~54s) back under the 60s cap live
        model.setActiveTargetWPM(210)
        let fastBreakdown = cache.breakdown(
            pages: model.activePages,
            pageTitles: model.activePageTitles,
            wordsPerMinute: model.activeTargetWPM,
            targetDurationSeconds: model.activePreset?.targetDurationSeconds
        )
        #expect(fastBreakdown.targetWPM == 210)
        #expect(!fastBreakdown.isOverBudget)
        #expect(fastBreakdown.segments.allSatisfy { !$0.exceedsBudget })
    }

    // MARK: - AC-2: Hosted UIWindow Caret Jump vs Selection, IME Refusal & Keyboard Policy

    @MainActor
    @Test
    func bracketHighlightingEditorPerformFocusSupportsCaretJumpWithoutPoppingKeyboard() async {
        let script = "# Hook\nWelcome back creators.\n\n# Setup 🎬\nHere is the workflow.\n\n# CTA\nSubscribe today."
        let breakdown = ScriptMetrics.sectionBreakdown(text: script, wordsPerMinute: 150)
        let cta = breakdown.segments[2]

        let harness = IOSFocusHarness(text: script)
        let editor = harness.makeEditor(documentIdentity: "ios-script-41#0")

        let textView = UITextView(usingTextLayoutManager: false)
        textView.frame = CGRect(x: 0, y: 0, width: 340, height: 260)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.addSubview(textView)
        window.makeKeyAndVisible()

        let coordinator = BracketHighlightingTextEditor.Coordinator(parent: editor)
        coordinator.textView = textView
        coordinator.lastDocumentIdentity = "ios-script-41#0"
        textView.delegate = coordinator
        coordinator.update(textView, force: true)
        await Self.drainMainQueue()

        // 1. selectRange == true (Speakability diagnostic): selects range & reports hasSelection == true
        let diagReq = SpeakabilityFocusRequest(
            utf16Range: cta.utf16Range,
            diagnosticHeadline: "Breath trap",
            selectRange: true,
            documentIdentity: "ios-script-41#0"
        )
        coordinator.performFocus(diagReq, on: textView)
        await Self.drainMainQueue()
        #expect(!textView.isFirstResponder)
        #expect(textView.selectedRange == cta.utf16Range)
        #expect(harness.selectionCallbacks.last?.0 == true)
        #expect(harness.selectionCallbacks.last?.1 == cta.utf16Range)
        #expect(harness.consumedFocusIDs.last == diagReq.id)

        // 2. selectRange == false (section bar tap): places zero-length caret, never pops keyboard,
        // and clears selection state so Format Selection does not remain stuck on.
        let jumpReq = SpeakabilityFocusRequest(
            utf16Range: cta.utf16Range,
            diagnosticHeadline: cta.title,
            selectRange: false,
            targetPageIndex: 0,
            documentIdentity: "ios-script-41#0"
        )
        coordinator.performFocus(jumpReq, on: textView)
        await Self.drainMainQueue()
        #expect(!textView.isFirstResponder)
        #expect(textView.selectedRange == NSRange(location: cta.utf16Range.location, length: 0))
        #expect(harness.selectionCallbacks.last?.0 == false)
        #expect(harness.selectionCallbacks.last?.1 == nil)
        #expect(harness.consumedFocusIDs.last == jumpReq.id)

        // 3. Stale documentIdentity is rejected cleanly
        let staleReq = SpeakabilityFocusRequest(
            utf16Range: NSRange(location: 0, length: 6),
            diagnosticHeadline: "Hook",
            selectRange: false,
            documentIdentity: "other-script#0"
        )
        coordinator.performFocus(staleReq, on: textView)
        await Self.drainMainQueue()
        #expect(textView.selectedRange == NSRange(location: cta.utf16Range.location, length: 0))
        #expect(harness.consumedFocusIDs.last == staleReq.id)

        // 4. Mid-surrogate emoji offset snaps cleanly to composed character boundary
        let emojiLoc = (script as NSString).range(of: "🎬").location
        let surrogateReq = SpeakabilityFocusRequest(
            utf16Range: NSRange(location: emojiLoc + 1, length: 1),
            diagnosticHeadline: "Setup",
            selectRange: false,
            documentIdentity: "ios-script-41#0"
        )
        coordinator.performFocus(surrogateReq, on: textView)
        await Self.drainMainQueue()
        #expect(textView.selectedRange == NSRange(location: emojiLoc, length: 0))

        // 5. Active IME marked text blocks same-page performFocus without corrupting composition
        textView.setMarkedText("かん", selectedRange: NSRange(location: 2, length: 0))
        if textView.markedTextRange != nil {
            let imeSelectedBefore = textView.selectedRange
            let imeReq = SpeakabilityFocusRequest(
                utf16Range: NSRange(location: 0, length: 6),
                diagnosticHeadline: "Hook",
                selectRange: false,
                documentIdentity: "ios-script-41#0"
            )
            coordinator.performFocus(imeReq, on: textView)
            await Self.drainMainQueue()
            #expect(textView.selectedRange == imeSelectedBefore)
            #expect(harness.consumedFocusIDs.last == imeReq.id)
            textView.unmarkText()
        }

        // 6. Empty page buffer handles zero-length caret jump safely
        harness.text = ""
        coordinator.update(textView, force: true)
        await Self.drainMainQueue()
        let emptyReq = SpeakabilityFocusRequest(
            utf16Range: NSRange(location: 0, length: 0),
            diagnosticHeadline: "Page 2",
            selectRange: false,
            documentIdentity: "ios-script-41#0"
        )
        coordinator.performFocus(emptyReq, on: textView)
        await Self.drainMainQueue()
        #expect(!textView.isFirstResponder)
        #expect(textView.selectedRange == NSRange(location: 0, length: 0))
        #expect(harness.consumedFocusIDs.last == emptyReq.id)
    }
}

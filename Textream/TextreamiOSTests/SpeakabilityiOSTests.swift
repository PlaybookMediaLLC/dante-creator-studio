import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TextreamiOS

@Suite("Speakability Linter & Formatter (iOS)")
struct SpeakabilityiOSTests {

    @MainActor
    private final class EditorBindingHarness {
        var text: String
        var isFocused: Bool = false
        var completed: [(SpokenLineFormatResult, Bool, Bool)] = []

        init(text: String) {
            self.text = text
        }

        func makeEditor(
            documentIdentity: String,
            report: SpeakabilityReport
        ) -> BracketHighlightingTextEditor {
            BracketHighlightingTextEditor(
                text: Binding(get: { [unowned self] in self.text }, set: { [unowned self] in self.text = $0 }),
                isFocused: Binding(get: { [unowned self] in self.isFocused }, set: { [unowned self] in self.isFocused = $0 }),
                accessibilityLabel: "Script",
                accessibilityIdentifier: "scriptEditor",
                documentIdentity: documentIdentity,
                speakabilityDiagnostics: report.diagnostics,
                speakabilitySourceUTF16Length: report.sourceUTF16Length,
                speakabilityHighlightsEnabled: true,
                onFormatCompleted: { [unowned self] result, isSelection, canUndo in
                    self.completed.append((result, isSelection, canUndo))
                }
            )
        }
    }

    // MARK: - Swift 6 Off-Main-Actor Sendable Concurrency Proof

    @Test nonisolated
    func analyzerAndFormatterExecuteCleanlyOffMainActor() async {
        let script = "[smile] Welcome back creators, today we are walking through a very long unbroken sentence that keeps going well past twenty-two words because nobody paused for a breath."
        let report = SpeakabilityAnalyzer.analyze(script)
        #expect(report.diagnostics.contains(where: { $0.kind == .breathTrap }))

        let formatted = SpokenLineFormatter.format(script)
        #expect(formatted.didChange)
        #expect(formatted.replacementText.contains("[smile]"))

        let post = SpeakabilityAnalyzer.analyze(formatted.replacementText)
        #expect(post.diagnostics.filter { $0.kind == .breathTrap }.isEmpty)
    }

    // MARK: - AppModel Settings Persistence & Clamping

    @MainActor
    @Test
    func appModelPersistsAndClampsSpeakabilityPreferences() throws {
        let suiteName = "com.dante.ios.tests.speakability.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Fresh defaults: absent key defaults to 22 (never 0 clamped to 12) and linter enabled.
        let model = AppModel(defaults: defaults)
        #expect(model.speakabilityLinterEnabled == true)
        #expect(model.speakabilityMaxWordsPerSentence == SpeakabilityConfiguration.defaultMaxWordsPerSentence)
        #expect(model.speakabilityIncludePronunciationHints == false)

        // Clamping bounds (12...40)
        model.speakabilityMaxWordsPerSentence = 4
        #expect(model.speakabilityMaxWordsPerSentence == SpeakabilityConfiguration.minWordsPerSentence)

        model.speakabilityMaxWordsPerSentence = 99
        #expect(model.speakabilityMaxWordsPerSentence == SpeakabilityConfiguration.maxWordsPerSentenceLimit)

        model.speakabilityLinterEnabled = false
        model.speakabilityMaxWordsPerSentence = 18
        model.speakabilityIncludePronunciationHints = true

        // Reload in fresh AppModel verifies persistence.
        let reloaded = AppModel(defaults: defaults)
        #expect(reloaded.speakabilityLinterEnabled == false)
        #expect(reloaded.speakabilityMaxWordsPerSentence == 18)
        #expect(reloaded.speakabilityIncludePronunciationHints == true)
    }

    // MARK: - BracketCueTextStyling Underlines & Stage Cue Isolation

    @MainActor
    @Test
    func underlinesUseValidRawIntPatternsAndNeverBleedIntoStageCues() {
        let text = "[intro] Welcome back creators, today we are walking through a very long unbroken sentence that runs far past twenty two spoken words without any natural breath pause at all."
        let report = SpeakabilityAnalyzer.analyze(text)
        #expect(!report.diagnostics.isEmpty)

        let attributed = NSMutableAttributedString(string: text)
        let font = UIFont.preferredFont(forTextStyle: .body)
        BracketCueTextStyling.apply(
            to: attributed,
            font: font,
            diagnostics: report.diagnostics,
            sourceUTF16Length: report.sourceUTF16Length,
            highlightsEnabled: true,
            increaseContrast: false
        )

        // Stage cue [intro] must never inherit underlines.
        let cueUnderline = attributed.attribute(.underlineStyle, at: 1, effectiveRange: nil)
        #expect(cueUnderline == nil)

        // Spoken breath-trap text carries Int rawValue underline.
        let spokenUnderline = attributed.attribute(.underlineStyle, at: 12, effectiveRange: nil)
        #expect(spokenUnderline as? Int == NSUnderlineStyle.single.rawValue)

        // Distinct WCAG 1.4.1 patterns for all 3 diagnostic kinds + exact .thick bitmask on Increase Contrast.
        let breathStyle = BracketCueTextStyling.underlineStyleRawValue(for: .breathTrap, increaseContrast: false)
        let twisterStyle = BracketCueTextStyling.underlineStyleRawValue(for: .tongueTwister, increaseContrast: false)
        let wallStyle = BracketCueTextStyling.underlineStyleRawValue(for: .wallOfText, increaseContrast: false)
        #expect(breathStyle == NSUnderlineStyle.single.rawValue)
        #expect(twisterStyle == NSUnderlineStyle([.single, .patternDot]).rawValue)
        #expect(wallStyle == NSUnderlineStyle([.single, .patternDash]).rawValue)

        #expect(
            BracketCueTextStyling.underlineStyleRawValue(for: .breathTrap, increaseContrast: true)
                == NSUnderlineStyle.thick.rawValue
        )
        #expect(
            BracketCueTextStyling.underlineStyleRawValue(for: .tongueTwister, increaseContrast: true)
                == NSUnderlineStyle([.thick, .patternDot]).rawValue
        )
        #expect(
            BracketCueTextStyling.underlineStyleRawValue(for: .wallOfText, increaseContrast: true)
                == NSUnderlineStyle([.thick, .patternDash]).rawValue
        )

        // Truncated (>200k) script keeps underlines via sourceUTF16Length.
        let huge = String(
            repeating: "Keep one calm beat after another while we walk through a long unbroken camera draft that keeps going past twenty two words with no break at all. ",
            count: 1_500
        )
        let hugeReport = SpeakabilityAnalyzer.analyze(huge)
        #expect(hugeReport.isTruncated)
        let hugeAttributed = NSMutableAttributedString(string: huge)
        BracketCueTextStyling.apply(
            to: hugeAttributed,
            font: font,
            diagnostics: hugeReport.diagnostics,
            sourceUTF16Length: hugeReport.sourceUTF16Length,
            highlightsEnabled: true,
            increaseContrast: false
        )
        let firstDiag = hugeReport.diagnostics[0]
        let expectedStyle = BracketCueTextStyling.underlineStyleRawValue(for: firstDiag.kind, increaseContrast: false)
        #expect(hugeAttributed.attribute(.underlineStyle, at: firstDiag.utf16Range.location, effectiveRange: nil) as? Int == expectedStyle)
    }

    // MARK: - Hosted UIWindow Format, Unconditional Undo, Selection & Strict Tap Hit-Testing

    @MainActor
    @Test
    func bracketHighlightingEditorFormatsAndUndoesCleanlyInHostedWindow() {
        let original = "[smile] Welcome back creators, today we are walking through a very long unbroken sentence that runs far past twenty-two words because nobody added a breath break on camera."
        let report = SpeakabilityAnalyzer.analyze(original)
        let harness = EditorBindingHarness(text: original)
        let editor = harness.makeEditor(documentIdentity: "script-ios-1", report: report)

        let textView = UITextView(usingTextLayoutManager: false)
        textView.frame = CGRect(x: 0, y: 0, width: 340, height: 260)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.addSubview(textView)
        window.makeKeyAndVisible()

        let coordinator = BracketHighlightingTextEditor.Coordinator(parent: editor)
        coordinator.textView = textView
        coordinator.lastDocumentIdentity = "script-ios-1"
        textView.delegate = coordinator
        coordinator.update(textView, force: true)

        // Tap well below all text (blank whitespace) must return nil (no false diagnostic hit).
        let emptySpaceHit = coordinator.hitTestDiagnostic(at: CGPoint(x: 300, y: 240), in: textView)
        #expect(emptySpaceHit == nil)

        // Focus request must NOT force keyboard focus.
        if let firstDiag = report.diagnostics.first {
            let focusReq = SpeakabilityFocusRequest(utf16Range: firstDiag.utf16Range)
            coordinator.performFocus(focusReq, on: textView)
            #expect(!textView.isFirstResponder)
        }

        // Stale documentIdentity must be rejected cleanly.
        let staleCmd = SpeakabilityFormatCommand(configuration: .default, documentIdentity: "wrong-script")
        coordinator.performFormat(staleCmd, on: textView)
        #expect(harness.completed.isEmpty)
        #expect(harness.text == original)

        // Format for Teleprompter mutates text, preserves [smile], and guarantees Undo even when unfocused.
        let formatCmd = SpeakabilityFormatCommand(
            configuration: .default,
            documentIdentity: "script-ios-1"
        )
        coordinator.performFormat(formatCmd, on: textView)

        #expect(harness.completed.count == 1)
        #expect(harness.completed[0].0.didChange)
        #expect(harness.completed[0].2 == true)
        #expect(harness.text != original)
        #expect(harness.text.contains("[smile]"))
        #expect(textView.text == harness.text)

        // Unconditional Undo restores exact original text even when unfocused.
        coordinator.performUndo(UUID(), on: textView)
        #expect(harness.text == original)
        #expect(textView.text == original)
    }

    @MainActor
    @Test
    func bracketHighlightingEditorSupportsSelectionFormatAndRefusesDuringIMEMarkedText() {
        let intro = "Short intro.\n"
        let middle = "Here is a selected middle sentence that runs far past twenty-two words because nobody placed any natural pause or breath break inside it.\n"
        let outro = "Short outro."
        let fullText = intro + middle + outro

        let report = SpeakabilityAnalyzer.analyze(fullText)
        let harness = EditorBindingHarness(text: fullText)
        let editor = harness.makeEditor(documentIdentity: "script-ios-2", report: report)

        let textView = UITextView(usingTextLayoutManager: false)
        textView.frame = CGRect(x: 0, y: 0, width: 340, height: 260)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.addSubview(textView)
        window.makeKeyAndVisible()

        let coordinator = BracketHighlightingTextEditor.Coordinator(parent: editor)
        coordinator.textView = textView
        coordinator.lastDocumentIdentity = "script-ios-2"
        textView.delegate = coordinator
        coordinator.update(textView, force: true)

        let middleRange = (fullText as NSString).range(of: middle)
        let selCmd = SpeakabilityFormatCommand(
            configuration: .default,
            explicitSelectionUTF16Range: middleRange,
            documentIdentity: "script-ios-2"
        )
        coordinator.performFormat(selCmd, on: textView)

        #expect(harness.completed.count == 1)
        #expect(harness.completed[0].1 == true)
        #expect(harness.completed[0].2 == true)
        #expect(harness.text.hasPrefix(intro))
        #expect(harness.text.hasSuffix(outro))
        #expect(harness.text != fullText)

        coordinator.performUndo(UUID(), on: textView)
        #expect(harness.text == fullText)

        // IME marked text must refuse performFormat cleanly.
        textView.setMarkedText("かんじ", selectedRange: NSRange(location: 0, length: 3))
        if textView.markedTextRange != nil {
            let beforeIME = textView.text ?? ""
            coordinator.performFormat(
                SpeakabilityFormatCommand(configuration: .default, documentIdentity: "script-ios-2"),
                on: textView
            )
            #expect((textView.text ?? "") == beforeIME)
            textView.unmarkText()
        }
    }

    // MARK: - ExpandedScriptEditor Sync-Safe Draft Commit Policy

    @MainActor
    @Test
    func expandedScriptEditorDraftPolicyPreventsSyncClobberAfterFormatUndo() {
        let initial = "Initial remote v1"
        let remoteSync = "Newer remote v2 from Mac"

        // User formatted and then undid back to initial snapshot while remote v2 arrived: MUST NOT clobber v2!
        #expect(
            ExpandedScriptEditorDraftPolicy.shouldCommitDraft(
                hasLocalEdits: true,
                draft: initial,
                initialSnapshot: initial,
                currentModelScript: remoteSync
            ) == false
        )

        // Genuine local change commits cleanly.
        #expect(
            ExpandedScriptEditorDraftPolicy.shouldCommitDraft(
                hasLocalEdits: true,
                draft: "Local formatted text",
                initialSnapshot: initial,
                currentModelScript: remoteSync
            ) == true
        )
    }

    @MainActor
    @Test
    func bracketCueStylingCoexistsWithScaledHeadingsBoldAndParagraphScoping() throws {
        let bodyFont = UIFont.systemFont(ofSize: 17)
        let script = """
        # Chapter One

        [smile] Welcome **creators**, today we are walking through a very long unbroken studio setup sentence that runs past twenty two spoken words on camera without any natural pause break at all.

        Final calm closing line.
        """
        let report = SpeakabilityAnalyzer.analyze(script)
        #expect(!report.diagnostics.isEmpty)

        let attributed = NSMutableAttributedString(string: script)
        let applied = BracketCueTextStyling.apply(
            to: attributed,
            font: bodyFont,
            diagnostics: report.diagnostics,
            sourceUTF16Length: report.sourceUTF16Length,
            highlightsEnabled: true,
            increaseContrast: false
        )
        #expect(applied)

        let nsText = script as NSString
        let headingLoc = nsText.range(of: "Chapter One").location
        let cueLoc = nsText.range(of: "[smile]").location
        let boldLoc = nsText.range(of: "creators").location
        let spokenLoc = nsText.range(of: "walking").location

        let headingFont = try #require(attributed.attribute(.font, at: headingLoc, effectiveRange: nil) as? UIFont)
        #expect(headingFont.pointSize > bodyFont.pointSize)

        let boldFont = try #require(attributed.attribute(.font, at: boldLoc, effectiveRange: nil) as? UIFont)
        #expect(boldFont.fontDescriptor.symbolicTraits.contains(.traitBold))

        #expect(attributed.attribute(.underlineStyle, at: cueLoc, effectiveRange: nil) == nil)
        #expect(attributed.attribute(.underlineStyle, at: spokenLoc, effectiveRange: nil) as? Int == NSUnderlineStyle.single.rawValue)

        // Paragraph-scoped targetRange restyling must leave attributes outside the target block untouched.
        let tailRange = nsText.range(of: "Final calm closing line.")
        let scopedApplied = BracketCueTextStyling.apply(
            to: attributed,
            font: bodyFont,
            diagnostics: [],
            sourceUTF16Length: nil,
            highlightsEnabled: false,
            increaseContrast: false,
            targetRange: tailRange
        )
        #expect(scopedApplied == false)
        let headingAfterScoped = try #require(attributed.attribute(.font, at: headingLoc, effectiveRange: nil) as? UIFont)
        #expect(headingAfterScoped.pointSize > bodyFont.pointSize)
    }

    @MainActor
    @Test
    func iosBracketCueStylingMatchesStageCueParserAndClearsPlaybackOverlaysOnEdit() {
        // Adversarial unclosed brackets must stay strictly O(N).
        let adversarial = String(repeating: "[", count: 20_000) + "spoken"
        #expect(BracketCueTextStyling.ranges(in: adversarial).isEmpty)

        // Nested and escaped cues must match StageCueParser exactly.
        let nested = #"Intro \[literal\] [B-ROLL: show [chart] 5s] spoken line."#
        let cueRanges = BracketCueTextStyling.ranges(in: nested)
        #expect(cueRanges == StageCueParser.cueUTF16Ranges(in: nested))
        #expect(cueRanges.count == 1)

        // Table Read playback overlays must be removed cleanly on user edit (zero leaked UIViews).
        let text = "Welcome back creators, today we rehearse this script aloud."
        let harness = EditorBindingHarness(text: text)
        var editor = harness.makeEditor(documentIdentity: "script-ios-playback", report: .empty())
        let highlightRange = (text as NSString).range(of: "rehearse")
        editor.playbackHighlightRange = highlightRange

        let textView = UITextView(usingTextLayoutManager: false)
        textView.frame = CGRect(x: 0, y: 0, width: 340, height: 220)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 375, height: 667))
        window.addSubview(textView)
        window.makeKeyAndVisible()

        let coordinator = BracketHighlightingTextEditor.Coordinator(parent: editor)
        coordinator.textView = textView
        coordinator.lastDocumentIdentity = "script-ios-playback"
        textView.delegate = coordinator
        coordinator.update(textView, force: true)
        #expect(!coordinator.playbackOverlayViews.isEmpty)

        // Simulate user edit -> overlays must be cleared immediately with zero leaked subviews.
        textView.text = "Edited " + text
        coordinator.textViewDidChange(textView)
        #expect(coordinator.playbackOverlayViews.isEmpty)
    }
}

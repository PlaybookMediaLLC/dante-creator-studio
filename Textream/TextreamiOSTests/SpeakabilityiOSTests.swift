import Foundation
import SwiftUI
import Testing
import UIKit
@testable import TextreamiOS

@Suite("Speakability Linter & Formatter (iOS)")
struct SpeakabilityiOSTests {

    // MARK: - Swift 6 Off-Main-Actor Sendable Concurrency Proof

    nonisolated @Test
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
    func underlinesUseRawIntPatternsAndNeverBleedIntoStageCues() {
        let text = "[intro] Welcome back creators, today we are walking through a very long unbroken sentence that runs far past twenty-two words without any pause."
        let report = SpeakabilityAnalyzer.analyze(text)
        #expect(!report.diagnostics.isEmpty)

        let attributed = NSMutableAttributedString(string: text)
        let font = UIFont.preferredFont(forTextStyle: .body)
        BracketCueTextStyling.apply(
            to: attributed,
            font: font,
            diagnostics: report.diagnostics,
            analyzedUTF16Length: report.analyzedUTF16Length,
            highlightsEnabled: true,
            increaseContrast: false
        )

        // Stage cue [intro] must never inherit underlines.
        let cueUnderline = attributed.attribute(.underlineStyle, at: 1, effectiveRange: nil)
        #expect(cueUnderline == nil)

        // Spoken breath-trap text carries Int rawValue underline.
        let spokenUnderline = attributed.attribute(.underlineStyle, at: 12, effectiveRange: nil)
        #expect(spokenUnderline as? Int == NSUnderlineStyle.single.rawValue)

        // Distinct WCAG 1.4.1 patterns for all 3 diagnostic kinds + thick on Increase Contrast.
        let breathStyle = BracketCueTextStyling.underlineStyleRawValue(for: .breathTrap, increaseContrast: false)
        let twisterStyle = BracketCueTextStyling.underlineStyleRawValue(for: .tongueTwister, increaseContrast: false)
        let wallStyle = BracketCueTextStyling.underlineStyleRawValue(for: .wallOfText, increaseContrast: false)
        #expect(Set([breathStyle, twisterStyle, wallStyle]).count == 3)

        let highContrastBreath = BracketCueTextStyling.underlineStyleRawValue(for: .breathTrap, increaseContrast: true)
        #expect((highContrastBreath & NSUnderlineStyle.thick.rawValue) != 0)
    }

    // MARK: - Hosted UIWindow Format, Native Undo & Strict Tap Hit-Testing

    @MainActor
    @Test
    func bracketHighlightingEditorFormatsAndUndoesCleanlyInHostedWindow() {
        var boundText = "[smile] Welcome back creators, today we are walking through a very long unbroken sentence that runs far past twenty-two words because nobody added a breath break on camera."
        var isFocused = false
        var completed: [(SpokenLineFormatResult, Bool)] = []

        let report = SpeakabilityAnalyzer.analyze(boundText)
        let editor = BracketHighlightingTextEditor(
            text: Binding(get: { boundText }, set: { boundText = $0 }),
            isFocused: Binding(get: { isFocused }, set: { isFocused = $0 }),
            accessibilityLabel: "Script",
            accessibilityIdentifier: "scriptEditor",
            documentIdentity: "script-ios-1",
            speakabilityDiagnostics: report.diagnostics,
            speakabilityAnalyzedUTF16Length: report.analyzedUTF16Length,
            speakabilityHighlightsEnabled: true,
            onFormatCompleted: { result, isSelection in
                completed.append((result, isSelection))
            }
        )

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

        // Format for Teleprompter mutates text, preserves [smile], and records native Undo.
        let original = boundText
        let formatCmd = SpeakabilityFormatCommand(
            configuration: .default,
            documentIdentity: "script-ios-1"
        )
        coordinator.performFormat(formatCmd, on: textView)

        #expect(completed.count == 1)
        #expect(completed[0].0.didChange)
        #expect(boundText != original)
        #expect(boundText.contains("[smile]"))
        #expect(textView.text == boundText)

        // Undo request restores exact original text even when unfocused.
        if textView.undoManager?.canUndo == true {
            coordinator.performUndo(UUID(), on: textView)
            #expect(boundText == original)
            #expect(textView.text == original)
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
}

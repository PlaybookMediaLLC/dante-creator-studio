import Foundation
import SwiftUI
import UIKit

private final class SnippetAwareTextView: UITextView {
    var isSlashMenuActive: Bool = false
    var onSlashKeyCommand: ((SlashCommandKeyEvent) -> Bool)?

    private lazy var slashKeyCommands: [UIKeyCommand] = {
        let specs: [(String, Selector)] = [
            (UIKeyCommand.inputUpArrow, #selector(handleSlashMoveUp)),
            (UIKeyCommand.inputDownArrow, #selector(handleSlashMoveDown)),
            ("\r", #selector(handleSlashConfirm)),
            ("\t", #selector(handleSlashConfirm)),
            (UIKeyCommand.inputEscape, #selector(handleSlashDismiss))
        ]
        return specs.map { input, action in
            let cmd = UIKeyCommand(input: input, modifierFlags: [], action: action)
            cmd.wantsPriorityOverSystemBehavior = true
            return cmd
        }
    }()

    override var keyCommands: [UIKeyCommand]? {
        guard isSlashMenuActive, markedTextRange == nil else {
            return super.keyCommands
        }
        return slashKeyCommands + (super.keyCommands ?? [])
    }

    @objc private func handleSlashMoveUp() {
        _ = onSlashKeyCommand?(.moveUp)
    }

    @objc private func handleSlashMoveDown() {
        _ = onSlashKeyCommand?(.moveDown)
    }

    @objc private func handleSlashConfirm() {
        _ = onSlashKeyCommand?(.confirm)
    }

    @objc private func handleSlashDismiss() {
        _ = onSlashKeyCommand?(.dismiss)
    }

    static func makeTextKit1() -> SnippetAwareTextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return SnippetAwareTextView(frame: .zero, textContainer: container)
    }
}

/// A plain-text script editor that presents balanced bracket cues with the
/// same visual treatment as the macOS editor, plus optional live Speakability
/// underlines, tap-to-inspect hit-testing, and undoable spoken-line formatting.
/// Styling lives only in the text view; the bound value remains an ordinary `String`.
struct BracketHighlightingTextEditor: UIViewRepresentable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @Binding var text: String
    @Binding var isFocused: Bool
    var playbackHighlightRange: NSRange? = nil
    let accessibilityLabel: String
    let accessibilityIdentifier: String

    // Appended strictly after `accessibilityIdentifier` with defaults to preserve
    // 100% source compatibility with existing call sites and PromptCoreTests.
    var documentIdentity: String = ""
    var speakabilityDiagnostics: [SpeakabilityDiagnostic] = []
    var speakabilitySourceUTF16Length: Int? = nil
    var speakabilityHighlightsEnabled: Bool = true
    var formatRequest: SpeakabilityFormatCommand? = nil
    var undoRequestID: UUID? = nil
    var focusRequest: SpeakabilityFocusRequest? = nil
    var onSelectionHasTextChanged: ((Bool, NSRange?) -> Void)? = nil
    var onTapDiagnostic: ((SpeakabilityDiagnostic?) -> Void)? = nil
    var onConsumeFormatRequest: ((UUID) -> Void)? = nil
    var onFormatCompleted: ((SpokenLineFormatResult, Bool, Bool) -> Void)? = nil
    var onConsumeUndoRequest: ((UUID) -> Void)? = nil
    var onConsumeFocusRequest: ((UUID) -> Void)? = nil
    var onAccessibilityFormat: (() -> Void)? = nil
    var onAccessibilityInspect: (() -> Void)? = nil
    var onMarkedTextStateChanged: ((Bool) -> Void)? = nil

    // Slash-command reusable snippets integration (appended strictly at end with defaults)
    var isSlashMenuOpen: Bool = false
    var slashInsertRequest: SlashSnippetInsertCommand? = nil
    var onSlashMatchChanged: ((SlashCommandMatch?) -> Void)? = nil
    var onSlashKeyCommand: ((SlashCommandKeyEvent) -> Bool)? = nil
    var onConsumeSlashInsertRequest: ((UUID) -> Void)? = nil
    var onAccessibilityInsertSnippet: (() -> Void)? = nil
    var onCaretLocationChanged: ((Int) -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        // Opt in to TextKit 1 at creation time. The editor updates attributes
        // in place, and this avoids a runtime compatibility-mode transition.
        let textView = SnippetAwareTextView.makeTextKit1()
        textView.delegate = context.coordinator
        textView.backgroundColor = .clear
        textView.isEditable = true
        textView.isSelectable = true
        textView.isScrollEnabled = true
        textView.alwaysBounceVertical = true
        textView.showsVerticalScrollIndicator = true
        textView.showsHorizontalScrollIndicator = false
        textView.adjustsFontForContentSizeCategory = true
        textView.textContainer.lineFragmentPadding = 0
        textView.textContainerInset = .zero
        textView.accessibilityLabel = accessibilityLabel
        textView.accessibilityIdentifier = accessibilityIdentifier

        let tapGesture = UITapGestureRecognizer(
            target: context.coordinator,
            action: #selector(Coordinator.handleDiagnosticTap(_:))
        )
        tapGesture.cancelsTouchesInView = false
        tapGesture.delaysTouchesBegan = false
        tapGesture.delaysTouchesEnded = false
        tapGesture.delegate = context.coordinator
        textView.addGestureRecognizer(tapGesture)

        context.coordinator.textView = textView
        context.coordinator.lastDocumentIdentity = documentIdentity
        context.coordinator.updateAccessibilityCustomActions(on: textView)
        context.coordinator.update(textView, force: true)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.textView = textView
        textView.accessibilityLabel = accessibilityLabel
        textView.accessibilityIdentifier = accessibilityIdentifier
        context.coordinator.updateAccessibilityCustomActions(on: textView)
        context.coordinator.update(textView, force: false)
    }

    static func dismantleUIView(_ textView: UITextView, coordinator: Coordinator) {
        coordinator.clearPlaybackOverlays()
        textView.resignFirstResponder()
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        private struct FallbackUndoSnapshot {
            let previousText: String
            let previousSelection: NSRange
            let previousOffset: CGPoint
        }

        var parent: BracketHighlightingTextEditor
        weak var textView: UITextView?

        var lastDocumentIdentity: String = ""
        private var isApplyingHighlighting = false
        private var isUpdatingFromSwiftUI = false
        private var lastStyleSignature = ""
        private var lastAppliedDiagnostics: [SpeakabilityDiagnostic] = []
        private var lastAppliedSourceLength: Int?
        private var lastHighlightsEnabled: Bool = true
        private static let paragraphScopeThreshold = 4_000
        private var lastIncreaseContrast: Bool = false
        private var lastSwiftUIIncreaseContrast: Bool = false
        private var lastStyledLength: Int = 0
        private var hasActiveDiagnosticUnderlines: Bool = false
        private var lastHandledFormatRequestID: UUID?
        private var lastHandledUndoRequestID: UUID?
        private var lastHandledFocusRequestID: UUID?
        private var lastHandledSlashInsertRequestID: UUID?
        private var lastReportedHasSelection: Bool?
        private var lastReportedSelectionRange: NSRange?
        private var lastReportedCaretLocation: Int?
        private var fallbackUndoSnapshot: FallbackUndoSnapshot?
        private var appliedPlaybackRange: NSRange?
        private var lastPlaybackLayoutSignature: String?
        private(set) var playbackOverlayViews: [UIView] = []

        init(parent: BracketHighlightingTextEditor) {
            self.parent = parent
        }

        func clearPlaybackOverlays() {
            for overlay in playbackOverlayViews {
                overlay.removeFromSuperview()
            }
            playbackOverlayViews.removeAll()
            appliedPlaybackRange = nil
            lastPlaybackLayoutSignature = nil
        }

        func updateAccessibilityCustomActions(on textView: UITextView) {
            let hasContent = parent.text.contains(where: { !$0.isWhitespace && !$0.isNewline })
            var actions: [UIAccessibilityCustomAction] = []
            if parent.onAccessibilityInsertSnippet != nil {
                actions.append(
                    UIAccessibilityCustomAction(name: "Insert Snippet") { [weak self] _ in
                        self?.parent.onAccessibilityInsertSnippet?()
                        return true
                    }
                )
            }
            if hasContent, parent.onAccessibilityFormat != nil {
                actions.append(
                    UIAccessibilityCustomAction(name: "Format for Teleprompter") { [weak self] _ in
                        self?.parent.onAccessibilityFormat?()
                        return true
                    }
                )
            }
            if hasContent, parent.onAccessibilityInspect != nil, parent.speakabilityHighlightsEnabled {
                actions.append(
                    UIAccessibilityCustomAction(name: "Inspect Speakability Issues") { [weak self] _ in
                        self?.parent.onAccessibilityInspect?()
                        return true
                    }
                )
            }
            textView.accessibilityCustomActions = actions.isEmpty ? nil : actions
        }

        func update(_ textView: UITextView, force: Bool) {
            isUpdatingFromSwiftUI = true
            defer { isUpdatingFromSwiftUI = false }

            if let snippetView = textView as? SnippetAwareTextView {
                snippetView.isSlashMenuActive = parent.isSlashMenuOpen
                snippetView.onSlashKeyCommand = parent.onSlashKeyCommand
            }

            let font = UIFont.preferredFont(
                forTextStyle: .body,
                compatibleWith: textView.traitCollection
            )
            let styleSignature = [
                font.fontName,
                String(describing: font.pointSize),
                textView.traitCollection.preferredContentSizeCategory.rawValue,
                String(describing: parent.dynamicTypeSize),
                String(textView.traitCollection.userInterfaceStyle.rawValue),
                String(textView.traitCollection.legibilityWeight.rawValue)
            ].joined(separator: "|")

            let documentChanged = lastDocumentIdentity != parent.documentIdentity
            if documentChanged {
                if textView.markedTextRange != nil {
                    textView.unmarkText()
                }
                reportMarkedTextStateIfNeeded(false)
                lastDocumentIdentity = parent.documentIdentity
                textView.undoManager?.removeAllActions()
                fallbackUndoSnapshot = nil
                clearPlaybackOverlays()
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onSlashMatchChanged?(nil)
                }
            }

            // Cache SwiftUI @Environment(\.colorSchemeContrast) strictly inside updateUIView.
            lastSwiftUIIncreaseContrast = (parent.colorSchemeContrast == .increased)
            let increaseContrast =
                textView.traitCollection.accessibilityContrast == .high
                || lastSwiftUIIncreaseContrast
            let diagnosticsChanged =
                lastAppliedDiagnostics != parent.speakabilityDiagnostics
                || lastAppliedSourceLength != parent.speakabilitySourceUTF16Length
                || lastHighlightsEnabled != parent.speakabilityHighlightsEnabled
                || lastIncreaseContrast != increaseContrast

            // Never replace or restyle the storage while an input method owns
            // marked text. Doing so can discard an unfinished composition.
            if textView.markedTextRange == nil {
                if force || textView.text != parent.text {
                    replaceText(
                        in: textView,
                        with: parent.text,
                        font: font,
                        resetSelection: documentChanged
                    )
                } else {
                    if documentChanged {
                        textView.selectedRange = NSRange(location: 0, length: 0)
                        textView.setContentOffset(.zero, animated: false)
                        reportSelectionState(hasSelection: false, selectionRange: nil, caretLocation: 0)
                    }
                    if lastStyleSignature != styleSignature || diagnosticsChanged {
                        applyHighlighting(to: textView, font: font, fullDocument: true)
                    }
                }
                lastStyleSignature = styleSignature
            }

            applyPlaybackTemporaryHighlight(
                to: textView,
                range: parent.playbackHighlightRange,
                increaseContrast: increaseContrast
            )
            updateFocus(of: textView)

            // Handle one-shot Format for Teleprompter asynchronously outside updateUIView.
            if let req = parent.formatRequest, lastHandledFormatRequestID != req.id {
                lastHandledFormatRequestID = req.id
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.performFormat(req, on: textView)
                }
            }

            // Handle one-shot Undo request asynchronously outside updateUIView.
            if let undoID = parent.undoRequestID, lastHandledUndoRequestID != undoID {
                lastHandledUndoRequestID = undoID
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.performUndo(undoID, on: textView)
                }
            }

            // Handle one-shot Jump-to-Diagnostic request asynchronously without forcing keyboard focus.
            if let req = parent.focusRequest, lastHandledFocusRequestID != req.id {
                lastHandledFocusRequestID = req.id
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.performFocus(req, on: textView)
                }
            }

            // Handle one-shot Slash-Command Snippet insertion asynchronously outside updateUIView.
            if let req = parent.slashInsertRequest, lastHandledSlashInsertRequestID != req.id {
                lastHandledSlashInsertRequestID = req.id
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.performSlashInsert(req, on: textView)
                }
            }
        }

        private var lastReportedHasMarkedText = false

        func reportMarkedTextStateIfNeeded(_ hasMarkedText: Bool) {
            guard lastReportedHasMarkedText != hasMarkedText else { return }
            lastReportedHasMarkedText = hasMarkedText
            DispatchQueue.main.async { [weak self] in
                self?.parent.onMarkedTextStateChanged?(hasMarkedText)
            }
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingHighlighting, !isUpdatingFromSwiftUI else { return }
            fallbackUndoSnapshot = nil
            clearPlaybackOverlays()
            let newText = textView.text ?? ""
            if parent.text != newText {
                parent.text = newText
            }

            // Attribute mutations during a marked-text composition can break
            // multilingual keyboards. The final delegate callback after the
            // composition is committed applies the cue treatment instead.
            guard textView.markedTextRange == nil else {
                reportMarkedTextStateIfNeeded(true)
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onSlashMatchChanged?(nil)
                }
                return
            }
            reportMarkedTextStateIfNeeded(false)
            let newLength = textView.textStorage.length
            let isLarge = newLength > Self.paragraphScopeThreshold
            let isMultiParagraphPaste = abs(newLength - lastStyledLength) > 80
            let isUndoOrRedo = textView.undoManager?.isUndoing == true || textView.undoManager?.isRedoing == true
            let shouldStyleFull = !isLarge || isMultiParagraphPaste || isUndoOrRedo
            if !shouldStyleFull && hasActiveDiagnosticUnderlines && newLength > 0 {
                // Strip only stale Speakability underlines without forcing full-document Layer-1 re-parsing.
                let fullRange = NSRange(location: 0, length: newLength)
                isApplyingHighlighting = true
                textView.textStorage.beginEditing()
                textView.textStorage.removeAttribute(.underlineStyle, range: fullRange)
                textView.textStorage.removeAttribute(.underlineColor, range: fullRange)
                textView.textStorage.endEditing()
                isApplyingHighlighting = false
                hasActiveDiagnosticUnderlines = false
                lastAppliedDiagnostics = []
                lastAppliedSourceLength = nil
            }
            applyHighlighting(
                to: textView,
                font: UIFont.preferredFont(
                    forTextStyle: .body,
                    compatibleWith: textView.traitCollection
                ),
                fullDocument: shouldStyleFull
            )
            reportSlashMatch(for: textView)
        }

        func textViewDidChangeSelection(_ textView: UITextView) {
            guard !isApplyingHighlighting, !isUpdatingFromSwiftUI else { return }
            reportMarkedTextStateIfNeeded(textView.markedTextRange != nil)
            if textView.markedTextRange == nil {
                let font = UIFont.preferredFont(
                    forTextStyle: .body,
                    compatibleWith: textView.traitCollection
                )
                let direction = PromptTextDirection.inferred(from: textView.text ?? "")
                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.baseWritingDirection = (direction == .rightToLeft) ? .rightToLeft : .leftToRight
                textView.typingAttributes = [
                    .font: font,
                    .foregroundColor: UIColor.label,
                    .paragraphStyle: paragraphStyle
                ]
            }

            let selected = textView.selectedRange
            let hasSelection = selected.length > 0
            let selectionToReport: NSRange? = hasSelection ? selected : nil
            if hasSelection {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onTapDiagnostic?(nil)
                }
            }
            reportSelectionState(hasSelection: hasSelection, selectionRange: selectionToReport, caretLocation: selected.location)
            reportSlashMatch(for: textView)
        }

        private func reportSlashMatch(for textView: UITextView) {
            guard parent.onSlashMatchChanged != nil else { return }
            guard textView.markedTextRange == nil else {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onSlashMatchChanged?(nil)
                }
                return
            }
            let match = SlashCommandDetector.activeMatch(
                in: (textView.text ?? "") as NSString,
                selectionUTF16: textView.selectedRange
            )
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSlashMatchChanged?(match)
            }
        }

        private func reportSelectionState(hasSelection: Bool, selectionRange: NSRange?, caretLocation: Int) {
            if lastReportedCaretLocation != caretLocation {
                lastReportedCaretLocation = caretLocation
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onCaretLocationChanged?(caretLocation)
                }
            }
            guard lastReportedHasSelection != hasSelection || lastReportedSelectionRange != selectionRange else {
                return
            }
            lastReportedHasSelection = hasSelection
            lastReportedSelectionRange = selectionRange
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSelectionHasTextChanged?(hasSelection, selectionRange)
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            reportMarkedTextStateIfNeeded(false)
            if parent.isFocused {
                parent.isFocused = false
            }
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSlashMatchChanged?(nil)
            }
            guard textView.markedTextRange == nil else { return }
            applyHighlighting(
                to: textView,
                font: UIFont.preferredFont(
                    forTextStyle: .body,
                    compatibleWith: textView.traitCollection
                )
            )
        }

        // MARK: - UIGestureRecognizerDelegate & Strict Tap Hit-Testing

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        @objc func handleDiagnosticTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let textView = recognizer.view as? UITextView,
                  textView.markedTextRange == nil,
                  textView.selectedRange.length == 0 else {
                return
            }
            let point = recognizer.location(in: textView)
            let hit = hitTestDiagnostic(at: point, in: textView)
            parent.onTapDiagnostic?(hit)
        }

        /// Glyph-accurate diagnostic hit test. Subtracts ONLY `textContainerInset`
        /// (never `contentOffset`, because `recognizer.location(in: textView)` is
        /// already in the scrolled `UITextView` content coordinate space).
        func hitTestDiagnostic(at point: CGPoint, in textView: UITextView) -> SpeakabilityDiagnostic? {
            guard parent.speakabilityHighlightsEnabled,
                  !parent.speakabilityDiagnostics.isEmpty,
                  textView.textStorage.length > 0 else {
                return nil
            }
            if let expectedLength = parent.speakabilitySourceUTF16Length,
               expectedLength != textView.textStorage.length {
                return nil
            }

            let containerPoint = CGPoint(
                x: point.x - textView.textContainerInset.left,
                y: point.y - textView.textContainerInset.top
            )
            guard containerPoint.x >= 0, containerPoint.y >= 0 else { return nil }

            let layoutManager = textView.layoutManager
            let textContainer = textView.textContainer
            let visibleContainerRect = CGRect(
                x: max(0, textView.bounds.origin.x - textView.textContainerInset.left),
                y: max(0, textView.bounds.origin.y - textView.textContainerInset.top),
                width: max(1, textView.bounds.width),
                height: max(1, textView.bounds.height)
            )
            layoutManager.ensureLayout(forBoundingRect: visibleContainerRect, in: textContainer)
            let glyphCount = layoutManager.numberOfGlyphs
            guard glyphCount > 0 else { return nil }

            var fraction: CGFloat = 0
            let glyphIndex = layoutManager.glyphIndex(
                for: containerPoint,
                in: textContainer,
                fractionOfDistanceThroughGlyph: &fraction
            )
            guard glyphIndex < glyphCount else { return nil }

            let lineUsedRect = layoutManager.lineFragmentUsedRect(
                forGlyphAt: glyphIndex,
                effectiveRange: nil
            )
            guard lineUsedRect.insetBy(dx: -4, dy: -4).contains(containerPoint) else {
                return nil
            }

            let glyphRect = layoutManager.boundingRect(
                forGlyphRange: NSRange(location: glyphIndex, length: 1),
                in: textContainer
            )
            guard glyphRect.insetBy(dx: -6, dy: -6).contains(containerPoint) else {
                return nil
            }

            let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
            guard charIndex < textView.textStorage.length else { return nil }

            let matches = parent.speakabilityDiagnostics.filter { diag in
                NSLocationInRange(charIndex, diag.utf16Range)
            }
            return matches.min { lhs, rhs in
                if lhs.utf16Range.length != rhs.utf16Range.length {
                    return lhs.utf16Range.length < rhs.utf16Range.length
                }
                return lhs.severity > rhs.severity
            }
        }

        // MARK: - Format, Undo & Focus Operations

        func performFormat(_ command: SpeakabilityFormatCommand, on textView: UITextView) {
            defer { parent.onConsumeFormatRequest?(command.id) }
            guard textView.isEditable,
                  textView.markedTextRange == nil,
                  command.documentIdentity == parent.documentIdentity else {
                return
            }

            let currentText = textView.text ?? ""
            let currentLength = textView.textStorage.length
            let selected: NSRange
            if let explicit = command.explicitSelectionUTF16Range,
               explicit.length > 0,
               SpeakabilityUTF16Range.isValid(explicit, withinUTF16Length: currentLength) {
                selected = explicit
            } else {
                selected = textView.selectedRange
            }
            let wasSelection = selected.length > 0
            let result = SpokenLineFormatter.format(
                currentText,
                selectedUTF16Range: wasSelection ? selected : nil,
                configuration: command.configuration
            )

            guard result.didChange,
                  SpeakabilityUTF16Range.isValid(result.targetUTF16Range, withinUTF16Length: currentLength),
                  let startPos = textView.position(from: textView.beginningOfDocument, offset: result.targetUTF16Range.location),
                  let endPos = textView.position(from: startPos, offset: result.targetUTF16Range.length),
                  let uiTextRange = textView.textRange(from: startPos, to: endPos) else {
                parent.onFormatCompleted?(result, wasSelection, false)
                return
            }

            let previousSelection = selected
            let previousOffset = textView.contentOffset

            let formatActionName = "Format for Teleprompter"
            clearPlaybackOverlays()
            textView.undoManager?.beginUndoGrouping()
            textView.replace(uiTextRange, withText: result.replacementText)
            textView.undoManager?.setActionName(formatActionName)
            textView.undoManager?.endUndoGrouping()

            // When UITextView is unfocused (e.g. triggered from SpeakabilitySheetView), UIKit may
            // skip registering an UndoManager entry during `replace(_:withText:)`. Preserve a
            // single-step fallback snapshot so the Undo pill always restores the exact pre-format text.
            let nativeRecordedUndo =
                (textView.undoManager?.canUndo == true)
                && (textView.undoManager?.undoActionName == formatActionName)
            if nativeRecordedUndo {
                fallbackUndoSnapshot = nil
            } else {
                fallbackUndoSnapshot = FallbackUndoSnapshot(
                    previousText: currentText,
                    previousSelection: previousSelection,
                    previousOffset: previousOffset
                )
            }

            // Explicitly sync SwiftUI binding in case UITextView was unfocused during replace().
            let updatedText = textView.text ?? ""
            if parent.text != updatedText {
                parent.text = updatedText
            }

            let font = UIFont.preferredFont(
                forTextStyle: .body,
                compatibleWith: textView.traitCollection
            )
            applyHighlighting(to: textView, font: font, fullDocument: true)

            let newLength = textView.textStorage.length
            if wasSelection {
                let replacementLength = (result.replacementText as NSString).length
                let loc = min(result.targetUTF16Range.location, newLength)
                let len = min(replacementLength, max(0, newLength - loc))
                let newRange = NSRange(location: loc, length: len)
                textView.selectedRange = newRange
                textView.scrollRangeToVisible(newRange)
                reportSelectionState(hasSelection: newRange.length > 0, selectionRange: newRange.length > 0 ? newRange : nil, caretLocation: newRange.location)
            } else {
                let clampedLoc = min(previousSelection.location, newLength)
                textView.selectedRange = NSRange(location: clampedLoc, length: 0)
                textView.setContentOffset(clampedContentOffset(previousOffset, in: textView), animated: false)
                reportSelectionState(hasSelection: false, selectionRange: nil, caretLocation: clampedLoc)
            }

            let canUndo = nativeRecordedUndo || fallbackUndoSnapshot != nil
            parent.onFormatCompleted?(result, wasSelection, canUndo)
        }

        func performUndo(_ undoID: UUID, on textView: UITextView) {
            defer { parent.onConsumeUndoRequest?(undoID) }
            guard textView.markedTextRange == nil else { return }

            if let snapshot = fallbackUndoSnapshot {
                fallbackUndoSnapshot = nil
                clearPlaybackOverlays()
                isApplyingHighlighting = true
                textView.attributedText = NSAttributedString(string: snapshot.previousText)
                isApplyingHighlighting = false
                if parent.text != snapshot.previousText {
                    parent.text = snapshot.previousText
                }
                let font = UIFont.preferredFont(
                    forTextStyle: .body,
                    compatibleWith: textView.traitCollection
                )
                applyHighlighting(to: textView, font: font, fullDocument: true)
                let restoredLength = textView.textStorage.length
                let loc = min(snapshot.previousSelection.location, restoredLength)
                let len = min(snapshot.previousSelection.length, max(0, restoredLength - loc))
                let restoredRange = NSRange(location: loc, length: len)
                textView.selectedRange = restoredRange
                textView.setContentOffset(clampedContentOffset(snapshot.previousOffset, in: textView), animated: false)
                reportSelectionState(hasSelection: restoredRange.length > 0, selectionRange: restoredRange.length > 0 ? restoredRange : nil, caretLocation: restoredRange.location)
                return
            }

            guard let undoManager = textView.undoManager, undoManager.canUndo else {
                return
            }

            clearPlaybackOverlays()
            undoManager.undo()
            let updatedText = textView.text ?? ""
            if parent.text != updatedText {
                parent.text = updatedText
            }
            let font = UIFont.preferredFont(
                forTextStyle: .body,
                compatibleWith: textView.traitCollection
            )
            applyHighlighting(to: textView, font: font, fullDocument: true)
            let selected = textView.selectedRange
            reportSelectionState(hasSelection: selected.length > 0, selectionRange: selected.length > 0 ? selected : nil, caretLocation: selected.location)
        }

        func performFocus(_ request: SpeakabilityFocusRequest, on textView: UITextView) {
            defer { parent.onConsumeFocusRequest?(request.id) }
            if let expectedDoc = request.documentIdentity, expectedDoc != parent.documentIdentity {
                return
            }
            guard textView.markedTextRange == nil else { return }
            let storageLength = textView.textStorage.length
            guard let resolved = SectionFocusTargetResolver.resolve(
                utf16Range: request.utf16Range,
                textLength: storageLength,
                selectRange: request.selectRange
            ) else {
                return
            }

            let nsText = textView.textStorage.string as NSString
            let finalSelection: NSRange
            if request.selectRange {
                finalSelection = resolved.selectionRange
            } else {
                let snappedLoc = SectionFocusTargetResolver.snappedCaretLocation(
                    resolved.selectionRange.location,
                    in: nsText
                )
                finalSelection = NSRange(location: snappedLoc, length: 0)
            }

            // Never call becomeFirstResponder() here so keyboard focus policy stays intact.
            isUpdatingFromSwiftUI = true
            textView.layoutIfNeeded()
            textView.selectedRange = finalSelection
            if storageLength > 0 {
                let scrollRange = SectionFocusTargetResolver.snappedRange(resolved.scrollRange, in: nsText)
                textView.scrollRangeToVisible(scrollRange)
            } else {
                textView.setContentOffset(.zero, animated: false)
            }
            isUpdatingFromSwiftUI = false
            reportSelectionState(
                hasSelection: resolved.hasSelection,
                selectionRange: resolved.hasSelection ? finalSelection : nil,
                caretLocation: finalSelection.location
            )
        }

        func performSlashInsert(_ command: SlashSnippetInsertCommand, on textView: UITextView) {
            defer { parent.onConsumeSlashInsertRequest?(command.id) }
            guard textView.isEditable,
                  textView.markedTextRange == nil,
                  command.documentIdentity == parent.documentIdentity else {
                return
            }

            let previousText = textView.text ?? ""
            let previousSelection = textView.selectedRange
            let previousOffset = textView.contentOffset
            let liveNS = previousText as NSString
            guard let plan = SlashCommandDetector.planInsertion(
                for: command,
                in: liveNS,
                liveSelectionUTF16: previousSelection
            ) else {
                return
            }
            let storageLen = textView.textStorage.length
            guard plan.targetUTF16Range.location >= 0,
                  plan.targetUTF16Range.location <= storageLen,
                  plan.targetUTF16Range.length <= storageLen - plan.targetUTF16Range.location else {
                return
            }

            clearPlaybackOverlays()
            fallbackUndoSnapshot = FallbackUndoSnapshot(
                previousText: previousText,
                previousSelection: previousSelection,
                previousOffset: previousOffset
            )

            let startPos = textView.position(from: textView.beginningOfDocument, offset: plan.targetUTF16Range.location)
            let endPos = startPos.flatMap { textView.position(from: $0, offset: plan.targetUTF16Range.length) }
            if let startPos, let endPos, let uiRange = textView.textRange(from: startPos, to: endPos) {
                textView.undoManager?.beginUndoGrouping()
                textView.replace(uiRange, withText: plan.replacementText)
                textView.undoManager?.setActionName("Insert Snippet")
                textView.undoManager?.endUndoGrouping()
            } else {
                isApplyingHighlighting = true
                textView.textStorage.beginEditing()
                textView.textStorage.replaceCharacters(in: plan.targetUTF16Range, with: plan.replacementText)
                textView.textStorage.endEditing()
                isApplyingHighlighting = false
            }

            let updatedText = textView.text ?? ""
            if parent.text != updatedText {
                parent.text = updatedText
            }
            let font = UIFont.preferredFont(
                forTextStyle: .body,
                compatibleWith: textView.traitCollection
            )
            applyHighlighting(to: textView, font: font, fullDocument: true)

            let newLen = textView.textStorage.length
            let clampedCaret = max(0, min(plan.newCaretUTF16Location, newLen))
            let newSelection = NSRange(location: clampedCaret, length: 0)
            textView.selectedRange = newSelection
            textView.scrollRangeToVisible(newSelection)
            reportSelectionState(hasSelection: false, selectionRange: nil, caretLocation: clampedCaret)
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSlashMatchChanged?(nil)
            }
        }

        // MARK: - Focus & Highlighting Internals

        private func clampedContentOffset(_ offset: CGPoint, in textView: UITextView) -> CGPoint {
            textView.layoutIfNeeded()
            let minY = -textView.adjustedContentInset.top
            let maxY = max(
                minY,
                textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom
            )
            let clampedY = min(max(offset.y, minY), maxY)
            return CGPoint(x: offset.x, y: clampedY)
        }

        /// Renders non-mutating Table-Read playback highlight overlays on UIKit using `selectionRects(for:)`
        /// without touching `textStorage` or `selectedRange` (IME- and VoiceOver-safe, `#96`, `#45`).
        /// Reuses pooled `UIView` overlays and scrolls only when the active word exits the comfortable
        /// visible margin band (`PERF-6`, `UX-6`).
        func applyPlaybackTemporaryHighlight(
            to textView: UITextView,
            range: NSRange?,
            increaseContrast: Bool
        ) {
            let storageLen = textView.textStorage.length

            let sanitizedRange: NSRange?
            if let range, range.length > 0, SpeakabilityUTF16Range.isValid(range, withinUTF16Length: storageLen) {
                let nsText = textView.textStorage.string as NSString
                let composed = nsText.rangeOfComposedCharacterSequences(for: range)
                sanitizedRange = composed.length > 0 ? composed : nil
            } else {
                sanitizedRange = nil
            }

            let styleRaw = textView.traitCollection.userInterfaceStyle.rawValue
            let layoutSignature = "\(Int(textView.bounds.width.rounded()))|\(lastStyleSignature)|\(increaseContrast)|\(styleRaw)"
            if sanitizedRange == appliedPlaybackRange && layoutSignature == lastPlaybackLayoutSignature {
                return
            }

            guard let activeRange = sanitizedRange else {
                for overlay in playbackOverlayViews {
                    overlay.isHidden = true
                }
                appliedPlaybackRange = nil
                lastPlaybackLayoutSignature = layoutSignature
                return
            }

            if lastPlaybackLayoutSignature != layoutSignature || textView.bounds.width <= 0 {
                textView.layoutIfNeeded()
            }
            guard let startPos = textView.position(from: textView.beginningOfDocument, offset: activeRange.location),
                  let endPos = textView.position(from: startPos, offset: activeRange.length),
                  let textRange = textView.textRange(from: startPos, to: endPos) else {
                for overlay in playbackOverlayViews {
                    overlay.isHidden = true
                }
                appliedPlaybackRange = nil
                return
            }

            let rects = textView.selectionRects(for: textRange)
                .map(\.rect)
                .filter { $0.width > 0 && $0.height > 0 }

            let playbackAccent = UIColor { traits in
                let isDark = traits.userInterfaceStyle == .dark
                let highContrast = increaseContrast || traits.accessibilityContrast == .high
                if isDark {
                    return highContrast
                        ? UIColor(red: 153.0 / 255.0, green: 179.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                        : UIColor(red: 123.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                } else {
                    return highContrast
                        ? UIColor(red: 29.0 / 255.0, green: 58.0 / 255.0, blue: 184.0 / 255.0, alpha: 1.0)
                        : UIColor(red: 45.0 / 255.0, green: 79.0 / 255.0, blue: 214.0 / 255.0, alpha: 1.0)
                }
            }

            let resolvedAccent = playbackAccent.resolvedColor(with: textView.traitCollection)
            let resolvedBorderColor = resolvedAccent
                .withAlphaComponent(increaseContrast ? 0.90 : 0.60)
                .cgColor

            // Reuse pooled UIViews rather than tearing down & allocating subviews on every word tick (`PERF-6`)
            for (idx, rect) in rects.enumerated() {
                let highlight: UIView
                if idx < playbackOverlayViews.count {
                    highlight = playbackOverlayViews[idx]
                    if highlight.superview !== textView {
                        textView.insertSubview(highlight, at: 0)
                    }
                } else {
                    highlight = UIView()
                    highlight.isUserInteractionEnabled = false
                    highlight.isAccessibilityElement = false
                    let underline = UIView()
                    underline.tag = 9001
                    underline.isUserInteractionEnabled = false
                    underline.isAccessibilityElement = false
                    highlight.addSubview(underline)
                    textView.insertSubview(highlight, at: 0)
                    playbackOverlayViews.append(highlight)
                }
                let frame = rect.insetBy(dx: -2, dy: -1)
                highlight.frame = frame
                highlight.isHidden = false
                highlight.backgroundColor = resolvedAccent.withAlphaComponent(increaseContrast ? 0.32 : 0.20)
                highlight.layer.cornerRadius = 5
                highlight.layer.borderWidth = increaseContrast ? 1.5 : 1.0
                highlight.layer.borderColor = resolvedBorderColor
                if let underline = highlight.viewWithTag(9001) {
                    let barH: CGFloat = increaseContrast ? 3.0 : 2.0
                    underline.frame = CGRect(x: 2, y: max(0, frame.height - barH), width: max(0, frame.width - 4), height: barH)
                    underline.backgroundColor = resolvedAccent
                }
            }
            if rects.count < playbackOverlayViews.count {
                for idx in rects.count..<playbackOverlayViews.count {
                    playbackOverlayViews[idx].isHidden = true
                }
            }

            appliedPlaybackRange = activeRange
            lastPlaybackLayoutSignature = layoutSignature

            // Scroll only when the highlighted word exits the comfortable visible margin band (`PERF-6`)
            if let firstRect = rects.first {
                let visible = CGRect(origin: textView.contentOffset, size: textView.bounds.size)
                let marginY = min(56.0, max(16.0, visible.height * 0.18))
                let comfortableBand = visible.insetBy(dx: 0, dy: marginY)
                if !comfortableBand.contains(firstRect) {
                    if UIAccessibility.isReduceMotionEnabled {
                        UIView.performWithoutAnimation {
                            textView.scrollRangeToVisible(activeRange)
                        }
                    } else {
                        textView.scrollRangeToVisible(activeRange)
                    }
                }
            }
        }

        private func updateFocus(of textView: UITextView) {
            if parent.isFocused {
                guard !textView.isFirstResponder else { return }
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self, let textView,
                          self.parent.isFocused,
                          !textView.isFirstResponder,
                          textView.window != nil else { return }
                    textView.becomeFirstResponder()
                }
            } else if textView.isFirstResponder {
                textView.resignFirstResponder()
            }
        }

        private func replaceText(
            in textView: UITextView,
            with text: String,
            font: UIFont,
            resetSelection: Bool
        ) {
            let previousSelection = textView.selectedRange
            let previousOffset = textView.contentOffset

            clearPlaybackOverlays()
            textView.undoManager?.removeAllActions()
            fallbackUndoSnapshot = nil
            isApplyingHighlighting = true
            textView.attributedText = NSAttributedString(string: text)
            isApplyingHighlighting = false
            applyHighlighting(to: textView, font: font, fullDocument: true)

            let utf16Length = textView.textStorage.length
            if resetSelection {
                textView.selectedRange = NSRange(location: 0, length: 0)
                textView.setContentOffset(.zero, animated: false)
                reportSelectionState(hasSelection: false, selectionRange: nil, caretLocation: 0)
            } else {
                let loc = min(previousSelection.location, utf16Length)
                let len = min(previousSelection.length, max(0, utf16Length - loc))
                let clamped = NSRange(location: loc, length: len)
                textView.selectedRange = clamped
                textView.setContentOffset(clampedContentOffset(previousOffset, in: textView), animated: false)
                reportSelectionState(hasSelection: clamped.length > 0, selectionRange: clamped.length > 0 ? clamped : nil, caretLocation: clamped.location)
            }
        }

        private func enclosingParagraphBlockRange(in text: NSString, around selection: NSRange) -> NSRange {
            let len = text.length
            guard len > 0 else { return NSRange(location: 0, length: 0) }
            let clampedLoc = max(0, min(selection.location, len))
            let clampedEnd = max(clampedLoc, min(selection.location + selection.length, len))

            let searchBefore = NSRange(location: 0, length: clampedLoc)
            let prevBlank = text.range(of: "\n\n", options: .backwards, range: searchBefore)
            var blockStart = prevBlank.location == NSNotFound ? 0 : prevBlank.location + prevBlank.length

            let searchAfter = NSRange(location: clampedEnd, length: len - clampedEnd)
            let nextBlank = text.range(of: "\n\n", options: [], range: searchAfter)
            var blockEnd = nextBlank.location == NSNotFound ? len : nextBlank.location

            let windowStart = max(0, blockStart - 16_384)
            let windowEnd = min(len, blockEnd + 16_384)
            let windowRange = NSRange(location: windowStart, length: max(0, windowEnd - windowStart))
            let windowText = text.substring(with: windowRange)
            if StageCueParser.containsLockedPrefix(in: windowText) {
                let scan = StageCueParser.scanBracketStructure(in: windowText)
                for block in scan.lockedBlocks {
                    let fullStart = windowStart + block.fullUTF16Range.location
                    let fullEnd = fullStart + block.fullUTF16Range.length
                    if fullStart <= blockEnd && fullEnd >= blockStart {
                        blockStart = min(blockStart, fullStart)
                        blockEnd = max(blockEnd, fullEnd)
                    }
                }
                if let unclosed = scan.firstUnclosedOpenUTF16 {
                    let absOpen = windowStart + unclosed
                    if absOpen <= blockEnd {
                        blockStart = min(blockStart, absOpen)
                        blockEnd = max(blockEnd, windowEnd)
                    }
                }
            }

            return NSRange(location: blockStart, length: max(0, blockEnd - blockStart))
        }

        private func applyHighlighting(to textView: UITextView, font: UIFont, fullDocument: Bool = true) {
            guard textView.markedTextRange == nil else { return }
            let textStorage = textView.textStorage
            let selectedRange = textView.selectedRange
            let contentOffset = textView.contentOffset
            let increaseContrast =
                textView.traitCollection.accessibilityContrast == .high
                || lastSwiftUIIncreaseContrast

            let direction = PromptTextDirection.inferred(from: textStorage.string)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.baseWritingDirection = (direction == .rightToLeft) ? .rightToLeft : .leftToRight
            let defaultAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.label,
                .paragraphStyle: paragraphStyle
            ]

            let totalLength = textStorage.length
            let targetRange: NSRange?
            if fullDocument || totalLength == 0 {
                targetRange = nil
            } else {
                targetRange = enclosingParagraphBlockRange(in: textStorage.string as NSString, around: selectedRange)
            }

            isApplyingHighlighting = true
            let appliedUnderlines = BracketCueTextStyling.apply(
                to: textStorage,
                font: font,
                paragraphStyle: paragraphStyle,
                diagnostics: fullDocument ? parent.speakabilityDiagnostics : [],
                sourceUTF16Length: fullDocument ? parent.speakabilitySourceUTF16Length : nil,
                highlightsEnabled: fullDocument && parent.speakabilityHighlightsEnabled,
                increaseContrast: increaseContrast,
                targetRange: targetRange
            )
            textView.typingAttributes = defaultAttributes
            textView.selectedRange = selectedRange
            textView.setContentOffset(contentOffset, animated: false)
            isApplyingHighlighting = false

            lastStyledLength = totalLength
            hasActiveDiagnosticUnderlines = appliedUnderlines
            if fullDocument {
                lastAppliedDiagnostics = parent.speakabilityDiagnostics
                lastAppliedSourceLength = parent.speakabilitySourceUTF16Length
                lastHighlightsEnabled = parent.speakabilityHighlightsEnabled
                lastIncreaseContrast = increaseContrast
            }
        }
    }
}

enum BracketCueTextStyling {
    static func ranges(in text: String) -> [NSRange] {
        StageCueParser.cueUTF16Ranges(in: text)
    }

    static func apply(
        to text: NSMutableAttributedString,
        font: UIFont,
        paragraphStyle: NSParagraphStyle? = nil
    ) {
        _ = apply(
            to: text,
            font: font,
            paragraphStyle: paragraphStyle,
            diagnostics: [],
            sourceUTF16Length: nil,
            highlightsEnabled: false,
            increaseContrast: false
        )
    }

    @discardableResult
    static func apply(
        to text: NSMutableAttributedString,
        font: UIFont,
        paragraphStyle: NSParagraphStyle? = nil,
        diagnostics: [SpeakabilityDiagnostic],
        sourceUTF16Length: Int?,
        highlightsEnabled: Bool,
        increaseContrast: Bool,
        targetRange: NSRange? = nil
    ) -> Bool {
        var defaultAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.label
        ]
        if let paragraphStyle {
            defaultAttributes[.paragraphStyle] = paragraphStyle
        }
        let baseAlreadyBold = font.fontDescriptor.symbolicTraits.contains(.traitBold)
        let boldFont: UIFont
        if baseAlreadyBold {
            boldFont = UIFont.systemFont(ofSize: font.pointSize, weight: .heavy)
        } else if let boldDescriptor = font.fontDescriptor.withSymbolicTraits(.traitBold) {
            boldFont = UIFont(descriptor: boldDescriptor, size: font.pointSize)
        } else {
            boldFont = UIFont.systemFont(ofSize: font.pointSize, weight: .bold)
        }
        let headingFont = UIFont.systemFont(
            ofSize: font.pointSize + 2,
            weight: baseAlreadyBold ? .heavy : .semibold
        )
        // Non-italic high-contrast pill tint compatible with OpenDyslexic3-Regular.ttf (#97)
        // Darkened light-mode cue ink achieves >= 4.5:1 WCAG AA contrast over 0.12 tint.
        let cueForeground = UIColor { traits in
            let highContrast = increaseContrast || traits.accessibilityContrast == .high
            if highContrast {
                return UIColor.label.withAlphaComponent(0.86)
            }
            if traits.userInterfaceStyle == .dark {
                return UIColor.secondaryLabel
            }
            return UIColor.label.withAlphaComponent(0.72)
        }
        let cueBackground: UIColor = increaseContrast
            ? UIColor.secondaryLabel.withAlphaComponent(0.16)
            : UIColor.secondaryLabel.withAlphaComponent(0.12)
        var cueAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: cueForeground,
            .backgroundColor: cueBackground
        ]
        if let paragraphStyle {
            cueAttributes[.paragraphStyle] = paragraphStyle
        }
        let delimiterColor: UIColor = increaseContrast ? UIColor.secondaryLabel : UIColor.tertiaryLabel
        let delimiterAttributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: delimiterColor
        ]
        let headingPrefixAttributes: [NSAttributedString.Key: Any] = [
            .font: headingFont,
            .foregroundColor: delimiterColor
        ]
        // Matching WCAG AA/AAA vocal-emphasis violet (distinct from cobalt headings & amber/coral underlines).
        let emphasisColor = UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let highContrast = increaseContrast || traits.accessibilityContrast == .high
            if isDark {
                return highContrast
                    ? UIColor(red: 221.0 / 255.0, green: 214.0 / 255.0, blue: 254.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 196.0 / 255.0, green: 181.0 / 255.0, blue: 253.0 / 255.0, alpha: 1.0)
            } else {
                return highContrast
                    ? UIColor(red: 91.0 / 255.0, green: 33.0 / 255.0, blue: 182.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 109.0 / 255.0, green: 40.0 / 255.0, blue: 217.0 / 255.0, alpha: 1.0)
            }
        }
        let emphasisAttributes: [NSAttributedString.Key: Any] = [
            .font: boldFont,
            .foregroundColor: emphasisColor
        ]
        // Adaptive WCAG AA/AAA cobalt matching DantePalette.accentText (>6.3:1 on light & dark surfaces).
        let headingColor = UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let highContrast = increaseContrast || traits.accessibilityContrast == .high
            if isDark {
                return highContrast
                    ? UIColor(red: 153.0 / 255.0, green: 179.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 123.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
            } else {
                return highContrast
                    ? UIColor(red: 29.0 / 255.0, green: 58.0 / 255.0, blue: 184.0 / 255.0, alpha: 1.0)
                    : UIColor(red: 45.0 / 255.0, green: 79.0 / 255.0, blue: 214.0 / 255.0, alpha: 1.0)
            }
        }
        let headingContentAttributes: [NSAttributedString.Key: Any] = [
            .font: headingFont,
            .foregroundColor: headingColor
        ]
        let lockedDelimiterColor = UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let highContrast = increaseContrast || traits.accessibilityContrast == .high
            return DanteLockedBlockStyle.editor(isDark: isDark, increaseContrast: highContrast).delimiterColor.uiColor
        }
        let lockedContentWash = UIColor { traits in
            let isDark = traits.userInterfaceStyle == .dark
            let highContrast = increaseContrast || traits.accessibilityContrast == .high
            return DanteLockedBlockStyle.editor(isDark: isDark, increaseContrast: highContrast).contentBackground.uiColor
        }
        let lockedDelimiterAttributes: [NSAttributedString.Key: Any] = [
            .font: boldFont,
            .foregroundColor: lockedDelimiterColor,
            .backgroundColor: lockedContentWash
        ]
        let lockedContentAttributes: [NSAttributedString.Key: Any] = [
            .backgroundColor: lockedContentWash
        ]

        let totalLength = text.length
        let fullRange = NSRange(location: 0, length: totalLength)
        let effectiveRange: NSRange
        if let targetRange, SpeakabilityUTF16Range.isValid(targetRange, withinUTF16Length: totalLength) {
            effectiveRange = targetRange
        } else {
            effectiveRange = fullRange
        }
        let nsText = text.mutableString
        let sliceText = effectiveRange == fullRange ? text.string : nsText.substring(with: effectiveRange)
        var appliedUnderlines = false

        text.beginEditing()
        text.setAttributes(defaultAttributes, range: effectiveRange)
        for token in PromptMarkupParser.editorHighlightTokens(in: sliceText) {
            let globalRange = NSRange(
                location: effectiveRange.location + token.nsRange.location,
                length: token.nsRange.length
            )
            guard globalRange.location >= 0,
                  NSMaxRange(globalRange) <= totalLength else { continue }
            switch token.kind {
            case .emphasisDelimiter:
                text.addAttributes(delimiterAttributes, range: globalRange)
            case .headingPrefix:
                text.addAttributes(headingPrefixAttributes, range: globalRange)
            case .emphasisContent:
                text.addAttributes(emphasisAttributes, range: globalRange)
            case .headingContent:
                text.addAttributes(headingContentAttributes, range: globalRange)
            case .lockedDelimiter:
                text.addAttributes(lockedDelimiterAttributes, range: globalRange)
            case .lockedContent:
                text.addAttributes(lockedContentAttributes, range: globalRange)
            }
        }

        if effectiveRange == fullRange && highlightsEnabled && !diagnostics.isEmpty && totalLength > 0 {
            let lengthMatches = sourceUTF16Length == nil || sourceUTF16Length == totalLength
            if lengthMatches {
                let ordered = diagnostics.sorted { lhs, rhs in
                    let lp = paintOrder(for: lhs.kind)
                    let rp = paintOrder(for: rhs.kind)
                    if lp != rp { return lp < rp }
                    return lhs.utf16Range.location < rhs.utf16Range.location
                }
                for diag in ordered {
                    guard diag.utf16Range.length > 0,
                          SpeakabilityUTF16Range.isValid(diag.utf16Range, withinUTF16Length: totalLength),
                          !splitsUTF16SurrogatePair(diag.utf16Range, in: nsText) else {
                        continue
                    }
                    let styleRaw = underlineStyleRawValue(for: diag.kind, increaseContrast: increaseContrast)
                    let color = underlineColor(for: diag.severity, increaseContrast: increaseContrast)
                    text.addAttributes(
                        [
                            .underlineStyle: styleRaw,
                            .underlineColor: color
                        ],
                        range: diag.utf16Range
                    )
                    appliedUnderlines = true
                }
            }
        }

        // Paint [stage cues] via setAttributes so cues NEVER inherit underlines.
        for localRange in ranges(in: sliceText) {
            let globalRange = NSRange(
                location: effectiveRange.location + localRange.location,
                length: localRange.length
            )
            if SpeakabilityUTF16Range.isValid(globalRange, withinUTF16Length: totalLength) {
                text.setAttributes(cueAttributes, range: globalRange)
            }
        }
        text.endEditing()
        return appliedUnderlines
    }

    /// O(1) UTF-16 surrogate boundary check using direct `NSString.character(at:)`.
    private static func splitsUTF16SurrogatePair(_ range: NSRange, in text: NSString) -> Bool {
        let len = text.length
        let start = range.location
        let end = range.location + range.length
        if start > 0 && start < len {
            let cur = text.character(at: start)
            let prev = text.character(at: start - 1)
            if (0xDC00...0xDFFF).contains(cur) && (0xD800...0xDBFF).contains(prev) {
                return true
            }
        }
        if end > 0 && end < len {
            let cur = text.character(at: end)
            let prev = text.character(at: end - 1)
            if (0xDC00...0xDFFF).contains(cur) && (0xD800...0xDBFF).contains(prev) {
                return true
            }
        }
        return false
    }

    private static func paintOrder(for kind: SpeakabilityDiagnosticKind) -> Int {
        switch kind {
        case .wallOfText:    return 0
        case .breathTrap:    return 1
        case .tongueTwister: return 2
        }
    }

    /// Distinct WCAG 1.4.1 underline patterns passed as raw `Int` (never raw OptionSet).
    /// Uses mutually exclusive `.single` (0x01) or `.thick` (0x02) weight — never ORs them to 0x03.
    static func underlineStyleRawValue(for kind: SpeakabilityDiagnosticKind, increaseContrast: Bool) -> Int {
        let weight: NSUnderlineStyle = increaseContrast ? .thick : .single
        let style: NSUnderlineStyle
        switch kind {
        case .breathTrap:
            style = weight
        case .tongueTwister:
            style = [weight, .patternDot]
        case .wallOfText:
            style = [weight, .patternDash]
        }
        return style.rawValue
    }

    static func underlineColor(for severity: SpeakabilitySeverity, increaseContrast: Bool) -> UIColor {
        UIColor { traits in
            let highContrast = increaseContrast || traits.accessibilityContrast == .high
            switch traits.userInterfaceStyle {
            case .light:
                switch severity {
                case .warning:
                    return UIColor(red: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0, alpha: 1.0)
                case .advisory:
                    let alpha: CGFloat = highContrast ? 1.0 : 0.85
                    return UIColor(red: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0, alpha: alpha)
                }
            default:
                switch severity {
                case .warning:
                    let alpha: CGFloat = highContrast ? 1.0 : 0.80
                    return UIColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: alpha)
                case .advisory:
                    let alpha: CGFloat = highContrast ? 0.88 : 0.60
                    return UIColor(red: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: alpha)
                }
            }
        }
    }
}

//
//  HighlightingTextEditor.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 26.02.2026.
//

import SwiftUI
import AppKit

extension NSFont {
    var rounded: NSFont {
        guard let descriptor = fontDescriptor.withDesign(.rounded) else { return self }
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}

struct HighlightingTextEditor: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Binding var text: String
    var font: NSFont = .systemFont(ofSize: 15, weight: .regular)
    var isFocused: FocusState<Bool>.Binding?
    /// Range of newly dictated text to highlight with a bump effect
    var highlightRange: NSRange? = nil
    /// Persistent non-mutating Table-Read playback highlight rendered via `NSLayoutManager.addTemporaryAttributes` (`#96`).
    var playbackHighlightRange: NSRange? = nil
    /// One-shot: set caret to this position, then nilled out
    @Binding var caretPosition: Int?
    /// Continuously reported current caret position in the editor
    @Binding var editorCaretPosition: Int
    var onUserSelectionChange: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator {
        Coordinator(self)
    }

    func makeNSView(context: Context) -> NSScrollView {
        context.coordinator.isUpdating = true
        defer { context.coordinator.isUpdating = false }
        let scrollView = NSScrollView()
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = true
        scrollView.borderType = .noBorder
        scrollView.drawsBackground = false

        let textView = NSTextView()
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 12)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = font
        textView.delegate = context.coordinator
        textView.textContainer?.widthTracksTextView = true
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.lastColorScheme = colorScheme
        context.coordinator.lastFont = font

        // Set initial text and apply highlighting
        textView.string = text
        context.coordinator.applyHighlighting(textView)
        context.coordinator.applyPlaybackTemporaryHighlight(textView, range: playbackHighlightRange)

        updateWritingDirection(textView, text: text)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        context.coordinator.isUpdating = true
        defer { context.coordinator.isUpdating = false }
        textView.insertionPointColor = .labelColor

        let appearanceChanged = context.coordinator.lastColorScheme != colorScheme
        let fontChanged = context.coordinator.lastFont != font
        // Never mutate textStorage, writing direction, or selection while IME owns marked text (#96)
        if !textView.hasMarkedText() {
            if textView.string != text {
                let selectedRanges = textView.selectedRanges
                textView.string = text
                textView.selectedRanges = selectedRanges
                textView.font = font
                context.coordinator.applyHighlighting(textView)
            } else if appearanceChanged || fontChanged || context.coordinator.needsHighlightingAfterMarkedText {
                textView.font = font
                context.coordinator.applyHighlighting(textView)
            }
            context.coordinator.lastColorScheme = colorScheme
            context.coordinator.lastFont = font
            updateWritingDirection(textView, text: text)

            // Apply bump highlight on newly dictated range
            if let range = highlightRange, Range(range, in: textView.string) != nil {
                context.coordinator.applyBumpHighlight(textView, range: range)
            }

            // Move caret to requested position (one-shot)
            if let pos = caretPosition, Range(NSRange(location: pos, length: 0), in: textView.string) != nil {
                let caretRange = NSRange(location: pos, length: 0)
                textView.setSelectedRange(caretRange)
                textView.scrollRangeToVisible(caretRange)
                DispatchQueue.main.async {
                    if self.caretPosition == pos {
                        self.editorCaretPosition = pos
                        self.caretPosition = nil
                    }
                }
            }
        } else if appearanceChanged || fontChanged {
            context.coordinator.needsHighlightingAfterMarkedText = true
        }

        // Apply non-mutating temporary playback highlight (never touches textStorage or selectedRanges)
        context.coordinator.applyPlaybackTemporaryHighlight(textView, range: playbackHighlightRange)

        // AppKit clamps a restored selection when a different document is shorter.
        let nativePosition = textView.selectedRange().location
        if editorCaretPosition != nativePosition {
            DispatchQueue.main.async {
                guard textView.selectedRange().location == nativePosition else { return }
                self.editorCaretPosition = nativePosition
            }
        }
    }

    /// Set the text view's base writing direction based on the content's script.
    private func updateWritingDirection(_ textView: NSTextView, text: String) {
        switch PromptTextDirection.inferred(from: text) {
        case .rightToLeft:
            textView.baseWritingDirection = .rightToLeft
        case .leftToRight:
            textView.baseWritingDirection = .leftToRight
        }
    }

    class Coordinator: NSObject, NSTextViewDelegate {
        var parent: HighlightingTextEditor
        weak var textView: NSTextView?
        var lastColorScheme: ColorScheme?
        var lastFont: NSFont?
        var isUpdating = false
        var needsHighlightingAfterMarkedText = false
        private var appliedPlaybackRange: NSRange?

        init(_ parent: HighlightingTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            appliedPlaybackRange = nil
            parent.text = textView.string
            guard !textView.hasMarkedText() else {
                needsHighlightingAfterMarkedText = true
                return
            }
            parent.updateWritingDirection(textView, text: textView.string)
            applyHighlighting(textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdating else { return }
            guard let textView = notification.object as? NSTextView else { return }
            let pos = textView.selectedRange().location
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.editorCaretPosition = pos
                self.parent.onUserSelectionChange?()
            }
        }

        private var bumpTimer: Timer?

        /// Renders Table-Read playback highlight strictly via `NSLayoutManager` temporary attributes:
        /// zero `textStorage` mutation, zero `selectedRanges` mutation, IME/VoiceOver-safe, and
        /// immune to `bumpTimer` redraws (`#96`).
        func applyPlaybackTemporaryHighlight(_ textView: NSTextView, range: NSRange?) {
            guard let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else { return }
            let storageLen = textStorage.length

            let sanitizedRange: NSRange?
            if let range, range.location >= 0, range.length > 0, range.location + range.length <= storageLen {
                sanitizedRange = range
            } else {
                sanitizedRange = nil
            }

            if sanitizedRange == appliedPlaybackRange {
                return
            }

            if storageLen > 0 {
                let fullRange = NSRange(location: 0, length: storageLen)
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
                layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: fullRange)
                layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: fullRange)
            }
            appliedPlaybackRange = nil

            guard let activeRange = sanitizedRange else { return }

            let attrs: [NSAttributedString.Key: Any] = [
                .backgroundColor: NSColor.controlAccentColor.withAlphaComponent(0.24),
                .underlineStyle: NSUnderlineStyle.thick.rawValue,
                .underlineColor: NSColor.controlAccentColor,
            ]
            layoutManager.addTemporaryAttributes(attrs, forCharacterRange: activeRange)
            appliedPlaybackRange = activeRange

            // Non-animated scroll keeps the active phrase visible even under Reduce Motion.
            textView.scrollRangeToVisible(activeRange)
        }

        func applyBumpHighlight(_ textView: NSTextView, range: NSRange) {
            guard let textStorage = textView.textStorage else { return }
            guard !textView.hasMarkedText() else { return }
            guard range.length > 0, range.location + range.length <= textStorage.length else { return }

            let bumpColor = NSColor.controlAccentColor.withAlphaComponent(0.15)
            textStorage.beginEditing()
            textStorage.addAttribute(.backgroundColor, value: bumpColor, range: range)
            textStorage.endEditing()

            // Fade out after a short delay while preserving playback temporary highlight
            bumpTimer?.invalidate()
            bumpTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self, weak textView] _ in
                guard let self, let textView else { return }
                self.applyHighlighting(textView)
                self.appliedPlaybackRange = nil
                self.applyPlaybackTemporaryHighlight(textView, range: self.parent.playbackHighlightRange)
            }
        }

        func applyHighlighting(_ textView: NSTextView) {
            guard !textView.hasMarkedText() else {
                needsHighlightingAfterMarkedText = true
                return
            }
            needsHighlightingAfterMarkedText = false
            let wasUpdating = isUpdating
            isUpdating = true
            defer { isUpdating = wasUpdating }
            guard let textStorage = textView.textStorage else { return }
            let fullRange = NSRange(location: 0, length: textStorage.length)
            let text = textStorage.string

            // Preserve selection
            let selectedRanges = textView.selectedRanges

            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = 5
            paragraphStyle.baseWritingDirection = (PromptTextDirection.inferred(from: text) == .rightToLeft)
                ? .rightToLeft
                : .leftToRight

            textStorage.beginEditing()

            // Reset to default style
            let defaultAttributes: [NSAttributedString.Key: Any] = [
                .font: parent.font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle
            ]
            textStorage.setAttributes(defaultAttributes, range: fullRange)
            textView.typingAttributes = defaultAttributes

            // Highlight [bracket] stage cues (respecting \[escaped\] brackets & nested cues)
            // with non-italic high-contrast tint compatible with OpenDyslexic3-Regular.ttf (#97)
            let cueRanges = StageCueParser.parse(text).map(\.rawUTF16Range)
            for cueRange in cueRanges where cueRange.location >= 0 && NSMaxRange(cueRange) <= fullRange.length {
                let annotationAttributes: [NSAttributedString.Key: Any] = [
                    .font: parent.font,
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .backgroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.12),
                    .paragraphStyle: paragraphStyle
                ]
                textStorage.addAttributes(annotationAttributes, range: cueRange)
            }

            textStorage.endEditing()

            // Restore selection
            textView.selectedRanges = selectedRanges
        }
    }
}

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

/// Custom `NSTextView` subclass that forwards dropped script/presentation files
/// (`.md`, `.docx`, `.rtf`, `.txt`, `.pptx`, `.key`, `.dante`) to SwiftUI instead
/// of pasting raw file paths into the script body.
private final class ScriptEditorTextView: NSTextView {
    private static let importExtensions: Set<String> = [
        "dante", "md", "markdown", "txt", "docx", "rtf", "pptx", "key"
    ]

    var onDropImportURLs: (([URL]) -> Void)?

    private func extractSupportedFileURLs(from draggingInfo: NSDraggingInfo) -> [URL] {
        guard let urls = draggingInfo.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls.filter { Self.importExtensions.contains($0.pathExtension.lowercased()) }
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onDropImportURLs != nil && !extractSupportedFileURLs(from: sender).isEmpty {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onDropImportURLs != nil && !extractSupportedFileURLs(from: sender).isEmpty {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let supported = extractSupportedFileURLs(from: sender)
        if let handler = onDropImportURLs, !supported.isEmpty {
            DispatchQueue.main.async {
                handler(supported)
            }
            return true
        }
        return super.performDragOperation(sender)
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
    var onDropImportURLs: (([URL]) -> Void)? = nil
    var accessibilityLabel: String? = nil
    var accessibilityIdentifier: String? = nil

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

        let textView = ScriptEditorTextView()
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
        textView.onDropImportURLs = onDropImportURLs
        if let accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }
        if let accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.lastColorScheme = colorScheme
        context.coordinator.lastFont = font

        // Set initial text and apply highlighting
        textView.string = text
        context.coordinator.applyHighlighting(textView, fullDocument: true)
        context.coordinator.lastStyledLength = text.utf16.count
        context.coordinator.applyPlaybackTemporaryHighlight(textView, range: playbackHighlightRange)

        updateWritingDirection(textView, text: text)

        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? NSTextView else { return }
        context.coordinator.parent = self
        if let scriptTextView = textView as? ScriptEditorTextView {
            scriptTextView.onDropImportURLs = onDropImportURLs
        }
        context.coordinator.isUpdating = true
        defer { context.coordinator.isUpdating = false }
        textView.insertionPointColor = .labelColor
        if let accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }
        if let accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }

        let appearanceChanged = context.coordinator.lastColorScheme != colorScheme
        let fontChanged = context.coordinator.lastFont != font
        // Never mutate textStorage, writing direction, or selection while IME owns marked text (#96)
        if !textView.hasMarkedText() {
            if textView.string != text {
                let previousRanges = textView.selectedRanges
                textView.string = text
                let maxLength = (text as NSString).length
                let clampedRanges: [NSValue] = previousRanges.map { value in
                    let raw = value.rangeValue
                    let location = min(max(0, raw.location), maxLength)
                    let length = min(max(0, raw.length), maxLength - location)
                    return NSValue(range: NSRange(location: location, length: length))
                }
                textView.selectedRanges = clampedRanges.isEmpty
                    ? [NSValue(range: NSRange(location: maxLength, length: 0))]
                    : clampedRanges
                textView.font = font
                context.coordinator.applyHighlighting(textView, fullDocument: true)
                context.coordinator.lastStyledLength = text.utf16.count
            } else if appearanceChanged || fontChanged || context.coordinator.needsHighlightingAfterMarkedText {
                textView.font = font
                context.coordinator.applyHighlighting(textView, fullDocument: true)
                context.coordinator.lastStyledLength = textView.string.utf16.count
            }
            context.coordinator.lastColorScheme = colorScheme
            context.coordinator.lastFont = font
            updateWritingDirection(textView, text: text)

            // Apply temporary bump highlight on newly dictated range (non-destructive to undo/storage)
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
        var lastStyledLength: Int = 0
        var isUpdating = false
        var needsHighlightingAfterMarkedText = false
        private var appliedPlaybackRange: NSRange?

        private var cachedBaseFont: NSFont?
        private var cachedBoldFont: NSFont?
        private var cachedHeadingFont: NSFont?
        private var bumpTimer: Timer?
        private var lastBumpRange: NSRange?

        private static let paragraphScopeThreshold = 4_000

        init(_ parent: HighlightingTextEditor) {
            self.parent = parent
        }

        func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? NSTextView else { return }
            appliedPlaybackRange = nil
            guard !textView.hasMarkedText() else {
                needsHighlightingAfterMarkedText = true
                return
            }
            parent.text = textView.string
            parent.updateWritingDirection(textView, text: textView.string)
            let newLength = textView.string.utf16.count
            let isLarge = newLength > Self.paragraphScopeThreshold
            let isMultiParagraphPaste = abs(newLength - lastStyledLength) > 80
            applyHighlighting(textView, fullDocument: !isLarge || isMultiParagraphPaste)
            lastStyledLength = newLength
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
            guard let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else { return }
            guard !textView.hasMarkedText() else { return }
            guard range.length > 0, range.location + range.length <= textStorage.length else { return }

            if let previous = lastBumpRange,
               previous.location + previous.length <= textStorage.length {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: previous)
            }

            let bumpColor = NSColor.controlAccentColor.withAlphaComponent(0.16)
            layoutManager.addTemporaryAttribute(.backgroundColor, value: bumpColor, forCharacterRange: range)
            lastBumpRange = range

            bumpTimer?.invalidate()
            bumpTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self, weak textView] _ in
                guard let self, let textView, let layoutManager = textView.layoutManager,
                      let storage = textView.textStorage else { return }
                if let prev = self.lastBumpRange {
                    let clamped = NSIntersectionRange(prev, NSRange(location: 0, length: storage.length))
                    if clamped.length > 0 {
                        layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clamped)
                    }
                    self.lastBumpRange = nil
                }
                self.appliedPlaybackRange = nil
                self.applyPlaybackTemporaryHighlight(textView, range: self.parent.playbackHighlightRange)
            }
        }

        private func ensureDerivedFonts(for base: NSFont) -> (bold: NSFont, heading: NSFont) {
            if let cachedBaseFont, cachedBaseFont == base,
               let bold = cachedBoldFont, let heading = cachedHeadingFont {
                return (bold, heading)
            }
            let bold = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
            let heading = NSFont.systemFont(ofSize: base.pointSize + 2, weight: .semibold)
            cachedBaseFont = base
            cachedBoldFont = bold
            cachedHeadingFont = heading
            return (bold, heading)
        }

        func applyHighlighting(_ textView: NSTextView, fullDocument: Bool = true) {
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

            let targetRange: NSRange
            if fullDocument || fullRange.length == 0 {
                targetRange = fullRange
            } else {
                targetRange = enclosingParagraphBlockRange(in: text as NSString, around: textView.selectedRange())
            }

            let selectedRanges = textView.selectedRanges
            let undoManager = textView.undoManager
            undoManager?.disableUndoRegistration()
            defer { undoManager?.enableUndoRegistration() }

            let derived = ensureDerivedFonts(for: parent.font)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.lineSpacing = 5
            paragraphStyle.baseWritingDirection = (PromptTextDirection.inferred(from: text) == .rightToLeft)
                ? .rightToLeft
                : .leftToRight

            let defaultAttributes: [NSAttributedString.Key: Any] = [
                .font: parent.font,
                .foregroundColor: NSColor.labelColor,
                .paragraphStyle: paragraphStyle
            ]

            textStorage.beginEditing()
            textStorage.setAttributes(defaultAttributes, range: targetRange)
            textView.typingAttributes = defaultAttributes

            // 1. Highlight **bold** vocal emphasis & # Heading chapter lines via shared PromptMarkupParser
            let sliceText = (text as NSString).substring(with: targetRange)
            let markupTokens = PromptMarkupParser.editorHighlightTokens(in: sliceText)
            let isDark = (parent.colorScheme == .dark)
            let emphasisTint: NSColor = isDark
                ? NSColor(srgbRed: 1.0, green: 0.84, blue: 0.04, alpha: 1.0)
                : NSColor(srgbRed: 0.71, green: 0.33, blue: 0.04, alpha: 1.0)
            let headingTint: NSColor = NSColor.controlAccentColor

            for token in markupTokens {
                let globalRange = NSRange(
                    location: targetRange.location + token.nsRange.location,
                    length: token.nsRange.length
                )
                guard globalRange.location + globalRange.length <= textStorage.length else { continue }
                switch token.kind {
                case .emphasisDelimiter:
                    textStorage.addAttributes([
                        .font: parent.font,
                        .foregroundColor: NSColor.tertiaryLabelColor,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                case .emphasisContent:
                    textStorage.addAttributes([
                        .font: derived.bold,
                        .foregroundColor: emphasisTint,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                case .headingPrefix:
                    textStorage.addAttributes([
                        .font: derived.heading,
                        .foregroundColor: NSColor.tertiaryLabelColor,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                case .headingContent:
                    textStorage.addAttributes([
                        .font: derived.heading,
                        .foregroundColor: headingTint,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                }
            }

            // 2. Highlight [bracket] stage cues (respecting \[escaped\] brackets & nested cues)
            // with non-italic high-contrast tint compatible with OpenDyslexic3-Regular.ttf (#97)
            let annotationAttributes: [NSAttributedString.Key: Any] = [
                .font: parent.font,
                .foregroundColor: NSColor.secondaryLabelColor,
                .backgroundColor: NSColor.secondaryLabelColor.withAlphaComponent(0.12),
                .paragraphStyle: paragraphStyle
            ]
            for cue in StageCueParser.parse(sliceText) {
                let globalRange = NSRange(
                    location: targetRange.location + cue.rawUTF16Range.location,
                    length: cue.rawUTF16Range.length
                )
                guard globalRange.length > 0, NSMaxRange(globalRange) <= textStorage.length else { continue }
                textStorage.addAttributes(annotationAttributes, range: globalRange)
            }

            textStorage.endEditing()
            textView.selectedRanges = selectedRanges
        }

        private func enclosingParagraphBlockRange(in nsString: NSString, around selection: NSRange) -> NSRange {
            let length = nsString.length
            guard length > 0 else { return NSRange(location: 0, length: 0) }
            let clampedLoc = max(0, min(selection.location, length))
            let searchBefore = NSRange(location: 0, length: clampedLoc)
            let prevBreak = nsString.range(of: "\n\n", options: .backwards, range: searchBefore)
            let blockStart = prevBreak.location == NSNotFound ? 0 : prevBreak.location + prevBreak.length

            let selEnd = min(length, clampedLoc + selection.length)
            let searchAfter = NSRange(location: selEnd, length: max(0, length - selEnd))
            let nextBreak = nsString.range(of: "\n\n", options: [], range: searchAfter)
            let blockEnd = nextBreak.location == NSNotFound ? length : nextBreak.location
            return NSRange(location: blockStart, length: max(0, blockEnd - blockStart))
        }
    }
}

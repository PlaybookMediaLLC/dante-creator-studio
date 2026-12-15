//
//  HighlightingTextEditor.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 26.02.2026.
//

import Foundation
import SwiftUI
import AppKit

extension NSFont {
    var rounded: NSFont {
        guard let descriptor = fontDescriptor.withDesign(.rounded) else { return self }
        return NSFont(descriptor: descriptor, size: pointSize) ?? self
    }
}

extension NSAttributedString.Key {
    /// Custom attribute rendered by `StageCueLayoutManager` as a rounded translucent pill behind `[stage cues]`.
    static let danteStageCuePillBackground = NSAttributedString.Key("danteStageCuePillBackground")
    /// Optional subtle pill border drawn by `StageCueLayoutManager` in Increased Contrast mode.
    static let danteStageCuePillBorder = NSAttributedString.Key("danteStageCuePillBorder")
}

/// Custom TextKit 1 `NSLayoutManager` that draws crisp rounded pill highlights for `[stage cues]`
/// behind native AppKit selection and caret rendering without embedding controls or altering text storage.
final class StageCueLayoutManager: NSLayoutManager {
    override func drawBackground(forGlyphRange glyphsToShow: NSRange, at origin: NSPoint) {
        if glyphsToShow.length > 0,
           let textStorage,
           textStorage.length > 0,
           let container = textContainers.first,
           let context = NSGraphicsContext.current {
            let rawCharRange = characterRange(forGlyphRange: glyphsToShow, actualGlyphRange: nil)
            let storageBounds = NSRange(location: 0, length: textStorage.length)
            let clampedCharRange = rawCharRange.location == NSNotFound
                ? NSRange(location: 0, length: 0)
                : NSIntersectionRange(rawCharRange, storageBounds)

            if clampedCharRange.length > 0 {
                context.saveGraphicsState()
                defer { context.restoreGraphicsState() }

                let containerMinX = origin.x + container.lineFragmentPadding
                let containerMaxX = origin.x + max(container.lineFragmentPadding, container.size.width - container.lineFragmentPadding)

                textStorage.enumerateAttribute(.danteStageCuePillBackground, in: clampedCharRange, options: []) { value, range, _ in
                    guard let fillColor = value as? NSColor,
                          range.length > 0,
                          range.location != NSNotFound,
                          NSMaxRange(range) <= textStorage.length else { return }

                    let borderColor = textStorage.attribute(.danteStageCuePillBorder, at: range.location, effectiveRange: nil) as? NSColor
                    let cueFont = textStorage.attribute(.font, at: range.location, effectiveRange: nil) as? NSFont
                    let typographicLineHeight: CGFloat? = cueFont.map { self.defaultLineHeight(for: $0) }
                    let fullCueGlyphRange = self.glyphRange(forCharacterRange: range, actualCharacterRange: nil)
                    guard fullCueGlyphRange.length > 0, fullCueGlyphRange.location != NSNotFound else { return }

                    self.enumerateLineFragments(forGlyphRange: fullCueGlyphRange) { lineRect, usedRect, lineContainer, lineGlyphRange, _ in
                        guard lineContainer === container else { return }
                        let segmentGlyphRange = NSIntersectionRange(fullCueGlyphRange, lineGlyphRange)
                        guard segmentGlyphRange.length > 0 else { return }

                        var segRect = self.boundingRect(forGlyphRange: segmentGlyphRange, in: container)
                        guard !segRect.isEmpty else { return }

                        // Clamp horizontally to used line glyphs so wrapped LTR/RTL cues never paint blank margin bars.
                        let clampedMinX = max(segRect.minX, usedRect.minX)
                        let clampedMaxX = min(segRect.maxX, usedRect.maxX)
                        guard clampedMaxX > clampedMinX else { return }
                        segRect.origin.x = clampedMinX
                        segRect.size.width = clampedMaxX - clampedMinX

                        // Keep pill height hugging typographic glyphs (excluding trailing lineSpacing / paragraphSpacing)
                        // and strictly within lineRect vertically so adjacent/wrapped lines never overlap or clip dirty rects.
                        let targetHeight: CGFloat
                        if let typographicLineHeight {
                            targetHeight = min(lineRect.height, max(typographicLineHeight + 2, usedRect.height))
                        } else {
                            targetHeight = min(lineRect.height, usedRect.height)
                        }
                        segRect.origin.y = lineRect.minY
                        segRect.size.height = targetHeight

                        var shifted = segRect.offsetBy(dx: origin.x, dy: origin.y)
                        let paddedMinX = max(containerMinX - 2, shifted.minX - 2.5)
                        let paddedMaxX = min(containerMaxX + 2, shifted.maxX + 2.5)
                        shifted.origin.x = paddedMinX
                        shifted.size.width = max(0, paddedMaxX - paddedMinX)

                        let fillPath = NSBezierPath(roundedRect: shifted, xRadius: 5, yRadius: 5)
                        fillColor.setFill()
                        fillPath.fill()

                        if let borderColor {
                            let strokeRect = shifted.insetBy(dx: 0.5, dy: 0.5)
                            if strokeRect.width > 1, strokeRect.height > 1 {
                                let strokePath = NSBezierPath(roundedRect: strokeRect, xRadius: 4.5, yRadius: 4.5)
                                borderColor.setStroke()
                                strokePath.lineWidth = 1
                                strokePath.stroke()
                            }
                        }
                    }
                }
            }
        }
        super.drawBackground(forGlyphRange: glyphsToShow, at: origin)
    }
}

/// Explicit TextKit 1 `NSTextView` subclass providing IME `unmarkText()` refresh,
/// hover tracking for Speakability diagnostics, glyph-accurate hit-testing, appearance-change restyling,
/// and drag-and-drop script/presentation file imports (`.md`, `.docx`, `.rtf`, `.txt`, `.pptx`, `.key`, `.dante`).
final class SpeakabilityTextView: NSTextView {
    private static let importExtensions: Set<String> = [
        "dante", "md", "markdown", "txt", "docx", "rtf", "pptx", "key"
    ]

    weak var speakabilityCoordinator: HighlightingTextEditor.Coordinator?
    var onDropImportURLs: (([URL]) -> Void)?
    var onDropThumbnailURLs: (([URL]) -> Void)?
    private var hoverTrackingArea: NSTrackingArea?

    private func extractFileURLs(from draggingInfo: NSDraggingInfo) -> [URL] {
        guard let urls = draggingInfo.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls
    }

    private func extractSupportedFileURLs(from draggingInfo: NSDraggingInfo) -> [URL] {
        extractFileURLs(from: draggingInfo).filter { Self.importExtensions.contains($0.pathExtension.lowercased()) }
    }

    private func extractDroppedImageURLs(from draggingInfo: NSDraggingInfo) -> [URL] {
        let urls = extractFileURLs(from: draggingInfo)
        guard !urls.isEmpty, urls.allSatisfy({ ScriptThumbnailStore.isSupportedImageFileURL($0) }) else {
            return []
        }
        return urls
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.speakabilityCoordinator?.fulfillPendingEditorFocusIfPossible(on: self)
        }
    }

    override func viewDidChangeEffectiveAppearance() {
        super.viewDidChangeEffectiveAppearance()
        speakabilityCoordinator?.handleEffectiveAppearanceChanged(self)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onDropImportURLs != nil && !extractSupportedFileURLs(from: sender).isEmpty {
            return .copy
        }
        if onDropThumbnailURLs != nil && !extractDroppedImageURLs(from: sender).isEmpty {
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        if onDropImportURLs != nil && !extractSupportedFileURLs(from: sender).isEmpty {
            return .copy
        }
        if onDropThumbnailURLs != nil && !extractDroppedImageURLs(from: sender).isEmpty {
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
        let imageURLs = extractDroppedImageURLs(from: sender)
        if let thumbHandler = onDropThumbnailURLs, !imageURLs.isEmpty {
            DispatchQueue.main.async {
                thumbHandler(imageURLs)
            }
            return true
        }
        return super.performDragOperation(sender)
    }

    override func unmarkText() {
        super.unmarkText()
        speakabilityCoordinator?.handleIMEUnmarkText(self)
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let existing = hoverTrackingArea {
            removeTrackingArea(existing)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseMoved, .mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        hoverTrackingArea = area
        speakabilityCoordinator?.refreshScrollViewToolTip(for: self)
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let localPoint = convert(event.locationInWindow, from: nil)
        let charIndex = characterIndexAtTextPoint(localPoint)
        speakabilityCoordinator?.updateHoveredDiagnostic(atCharacterIndex: charIndex, in: self)
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        speakabilityCoordinator?.updateHoveredDiagnostic(atCharacterIndex: nil, in: self)
    }

    /// Returns the UTF-16 character index strictly inside a laid-out glyph bounding rect,
    /// or `nil` if the point lies in blank margin or past the end of a line.
    func characterIndexAtTextPoint(_ point: NSPoint) -> Int? {
        guard let layoutManager, let textContainer, let textStorage, textStorage.length > 0 else {
            return nil
        }
        let origin = textContainerOrigin
        let containerPoint = NSPoint(x: point.x - origin.x, y: point.y - origin.y)
        guard containerPoint.x >= 0, containerPoint.y >= 0 else { return nil }

        let visibleRect = enclosingScrollView?.documentVisibleRect ?? bounds
        let visibleContainerRect = NSRect(
            x: max(0, visibleRect.origin.x - origin.x),
            y: max(0, visibleRect.origin.y - origin.y),
            width: max(1, visibleRect.size.width),
            height: max(1, visibleRect.size.height)
        )
        layoutManager.ensureLayout(forBoundingRect: visibleContainerRect, in: textContainer)
        var fraction: CGFloat = 0
        let glyphIndex = layoutManager.glyphIndex(
            for: containerPoint,
            in: textContainer,
            fractionOfDistanceThroughGlyph: &fraction
        )
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphIndex < glyphCount else { return nil }

        let lineRect = layoutManager.lineFragmentUsedRect(forGlyphAt: glyphIndex, effectiveRange: nil)
        guard lineRect.insetBy(dx: -3, dy: -2).contains(containerPoint) else { return nil }

        let glyphRect = layoutManager.boundingRect(
            forGlyphRange: NSRange(location: glyphIndex, length: 1),
            in: textContainer
        )
        guard glyphRect.insetBy(dx: -4, dy: -3).contains(containerPoint) else { return nil }

        let charIndex = layoutManager.characterIndexForGlyph(at: glyphIndex)
        guard charIndex < textStorage.length else { return nil }
        return charIndex
    }
}

/// Dynamic tooltip owner attached to `enclosingScrollView` so macOS reliably displays
/// Speakability explanations on hover across both macOS 15 and macOS 26.
final class SpeakabilityScrollViewToolTipOwner: NSObject, NSViewToolTipOwner {
    weak var coordinator: HighlightingTextEditor.Coordinator?
    weak var textView: SpeakabilityTextView?

    init(coordinator: HighlightingTextEditor.Coordinator, textView: SpeakabilityTextView) {
        self.coordinator = coordinator
        self.textView = textView
    }

    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?
    ) -> String {
        guard let coordinator, let textView else { return "" }
        let pointInTextView = textView.convert(point, from: view)
        guard let charIndex = textView.characterIndexAtTextPoint(pointInTextView) else {
            return ""
        }
        return coordinator.tooltipText(atCharacterIndex: charIndex, in: textView)
    }
}

struct HighlightingTextEditor: NSViewRepresentable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Binding var text: String
    var font: NSFont = .systemFont(ofSize: 16, weight: .regular)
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
    var onDropThumbnailURLs: (([URL]) -> Void)? = nil
    var accessibilityLabel: String? = nil
    var accessibilityIdentifier: String? = nil

    // Speakability Linter & Formatter integration (defaulted for full backward compatibility)
    var documentIdentity: String = ""
    var speakabilityDiagnostics: [SpeakabilityDiagnostic] = []
    var speakabilitySourceUTF16Length: Int? = nil
    var speakabilityHighlightsEnabled: Bool = true
    var isDictating: Bool = false
    var formatRequest: SpeakabilityFormatCommand? = nil
    var focusRequest: SpeakabilityFocusRequest? = nil
    var onSelectionHasTextChanged: ((Bool) -> Void)? = nil
    var onConsumeFormatRequest: ((UUID) -> Void)? = nil
    var onFormatCompleted: ((SpokenLineFormatResult, Bool) -> Void)? = nil
    var onConsumeFocusRequest: ((UUID) -> Void)? = nil
    var onMarkedTextStateChanged: ((Bool) -> Void)? = nil

    // Slash-command reusable snippets integration (appended with defaults)
    var isSlashMenuOpen: Bool = false
    var slashInsertRequest: SlashSnippetInsertCommand? = nil
    var onSlashMatchChanged: ((SlashCommandMatch?, CGRect?) -> Void)? = nil
    var onSlashKeyCommand: ((SlashCommandKeyEvent) -> Bool)? = nil
    var onConsumeSlashInsertRequest: ((UUID) -> Void)? = nil

    // Structural page-delete undo fallthrough (D2) & imperative editor focus request (UX-5)
    var hasPendingStructuralUndo: Bool = false
    var editorFocusRequestID: UUID? = nil
    var onConsumeEditorFocusRequest: ((UUID) -> Void)? = nil
    /// Optional contrast override used in tests and previews; defaults to nil (follows system/SwiftUI contrast).
    var increasedContrastOverride: Bool? = nil

    var prefersIncreasedContrast: Bool {
        if let increasedContrastOverride { return increasedContrastOverride }
        return colorSchemeContrast == .increased || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
    }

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

        // Explicit TextKit 1 stack (NSTextStorage + StageCueLayoutManager + NSTextContainer)
        // for deterministic glyph geometry, rounded stage-cue pills, and Layer-2 temporary attributes on macOS 15 & 26.
        let textStorage = NSTextStorage()
        let layoutManager = StageCueLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let textContainer = NSTextContainer(
            containerSize: NSSize(width: 0, height: CGFloat.greatestFiniteMagnitude)
        )
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let textView = SpeakabilityTextView(frame: .zero, textContainer: textContainer)
        textView.speakabilityCoordinator = context.coordinator
        textView.onDropImportURLs = onDropImportURLs
        textView.onDropThumbnailURLs = onDropThumbnailURLs
        textView.isEditable = true
        textView.isSelectable = true
        textView.allowsUndo = true
        textView.isRichText = false
        textView.drawsBackground = false
        textView.insertionPointColor = .labelColor
        textView.textContainerInset = NSSize(width: 0, height: 24)
        textView.isAutomaticQuoteSubstitutionEnabled = false
        textView.isAutomaticDashSubstitutionEnabled = false
        textView.isAutomaticTextReplacementEnabled = false
        textView.font = font
        textView.delegate = context.coordinator
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        let helpText = onFormatCompleted != nil
            ? "Use square brackets for stage directions. Type / to insert reusable studio snippets. Press Shift Command F to format for teleprompter."
            : "Use square brackets for stage directions. Type / to insert reusable studio snippets."
        textView.setAccessibilityHelp(helpText)
        if let accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }
        if let accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }

        scrollView.documentView = textView
        context.coordinator.textView = textView
        context.coordinator.scrollView = scrollView
        let initialAppKitTraits = Coordinator.appearanceTraits(for: textView.effectiveAppearance)
        let initialIncreaseContrast = increasedContrastOverride ?? (prefersIncreasedContrast || initialAppKitTraits.isHighContrast)
        context.coordinator.lastColorScheme = colorScheme
        context.coordinator.lastIncreaseContrast = initialIncreaseContrast
        context.coordinator.lastFont = font
        context.coordinator.lastDocumentIdentity = documentIdentity
        context.coordinator.installToolTipOwner(on: scrollView, textView: textView)
        context.coordinator.installScrollObserver(on: scrollView)

        // Set initial text and apply Layer 1 + Layer 2 highlighting
        textView.string = text
        context.coordinator.applyHighlighting(textView, fullDocument: true)
        context.coordinator.lastStyledLength = text.utf16.count
        context.coordinator.applyDiagnosticUnderlines(
            on: textView,
            colorScheme: colorScheme,
            increaseContrast: initialIncreaseContrast
        )
        context.coordinator.applyPlaybackTemporaryHighlight(textView, range: playbackHighlightRange)

        updateWritingDirection(textView, text: text)

        if let req = focusRequest, context.coordinator.lastHandledFocusRequestID != req.id {
            context.coordinator.lastHandledFocusRequestID = req.id
            let shouldAnimateFindIndicator = !reduceMotion
            DispatchQueue.main.async { [weak coordinator = context.coordinator, weak textView] in
                guard let coordinator, let textView else { return }
                coordinator.performFocus(req, on: textView, showFindIndicator: shouldAnimateFindIndicator)
            }
        }

        if let reqID = editorFocusRequestID {
            context.coordinator.pendingEditorFocusRequestID = reqID
            DispatchQueue.main.async { [weak coordinator = context.coordinator, weak textView] in
                guard let coordinator, let textView else { return }
                coordinator.fulfillPendingEditorFocusIfPossible(on: textView)
            }
        }

        return scrollView
    }

    static func dismantleNSView(_ nsView: NSScrollView, coordinator: Coordinator) {
        coordinator.teardown()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let textView = scrollView.documentView as? SpeakabilityTextView else { return }
        let coordinator = context.coordinator
        coordinator.parent = self
        textView.onDropImportURLs = onDropImportURLs
        textView.onDropThumbnailURLs = onDropThumbnailURLs
        coordinator.isUpdating = true
        defer { coordinator.isUpdating = false }
        textView.insertionPointColor = .labelColor
        if let accessibilityLabel {
            textView.setAccessibilityLabel(accessibilityLabel)
        }
        if let accessibilityIdentifier {
            textView.setAccessibilityIdentifier(accessibilityIdentifier)
        }

        let appKitTraits = Coordinator.appearanceTraits(for: textView.effectiveAppearance)
        let increaseContrast = increasedContrastOverride ?? (prefersIncreasedContrast || appKitTraits.isHighContrast)
        let appearanceChanged = coordinator.lastColorScheme != colorScheme
        let contrastChanged = coordinator.lastIncreaseContrast != increaseContrast
        let fontChanged = coordinator.lastFont != font
        let documentChanged = coordinator.lastDocumentIdentity != documentIdentity

        // Cache SwiftUI environment values BEFORE calling applyHighlighting so
        // Coordinator never reads @Environment outside makeNSView/updateNSView.
        coordinator.lastColorScheme = colorScheme
        coordinator.lastIncreaseContrast = increaseContrast
        coordinator.lastFont = font

        if documentChanged {
            if textView.hasMarkedText() {
                textView.unmarkText()
            }
            coordinator.reportMarkedTextStateIfNeeded(false)
            coordinator.lastDocumentIdentity = documentIdentity
            coordinator.editorUndoManager.removeAllActions()
            coordinator.clearHoverAndBump(on: textView)
            coordinator.clearPlaybackTemporaryHighlight(on: textView)
        }

        // Never mutate textStorage, writing direction, or selection while IME owns marked text (#96)
        if !textView.hasMarkedText() {
            if textView.string != text {
                // External text replacement (script switch, remote sync, Quick Composer, page switch).
                coordinator.editorUndoManager.removeAllActions()
                coordinator.clearHoverAndBump(on: textView)
                coordinator.clearPlaybackTemporaryHighlight(on: textView)
                let previousSelection = textView.selectedRange()
                textView.string = text
                let newLength = (text as NSString).length
                let restoredRange: NSRange
                if documentChanged {
                    restoredRange = NSRange(location: 0, length: 0)
                } else {
                    let clampedLoc = min(previousSelection.location, newLength)
                    let clampedLen = min(previousSelection.length, max(0, newLength - clampedLoc))
                    restoredRange = NSRange(location: clampedLoc, length: clampedLen)
                }
                textView.setSelectedRange(restoredRange)
                textView.font = font
                coordinator.applyHighlighting(textView, fullDocument: true)
                coordinator.lastStyledLength = newLength
                coordinator.reportSelectionHasTextIfNeeded(restoredRange.length > 0)
            } else {
                if documentChanged {
                    textView.setSelectedRange(NSRange(location: 0, length: 0))
                    coordinator.reportSelectionHasTextIfNeeded(false)
                }
                if appearanceChanged || contrastChanged || fontChanged || coordinator.needsHighlightingAfterMarkedText {
                    textView.font = font
                    coordinator.applyHighlighting(textView, fullDocument: true)
                    coordinator.lastStyledLength = textView.string.utf16.count
                }
            }

            updateWritingDirection(textView, text: text)

            // Apply Layer 2 diagnostic underlines (diffed by signature; zero layout invalidation)
            coordinator.applyDiagnosticUnderlines(
                on: textView,
                colorScheme: colorScheme,
                increaseContrast: increaseContrast
            )
            coordinator.refreshScrollViewToolTip(for: textView)

            // Apply Layer 2 dictation bump highlight only when the range changes
            if let range = highlightRange, Range(range, in: textView.string) != nil {
                coordinator.applyBumpHighlightIfNeeded(textView, range: range)
            } else {
                coordinator.lastRequestedBumpRange = nil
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
        } else if appearanceChanged || contrastChanged || fontChanged {
            coordinator.needsHighlightingAfterMarkedText = true
        }

        // Apply non-mutating temporary playback highlight (never touches textStorage or selectedRanges)
        coordinator.applyPlaybackTemporaryHighlight(textView, range: playbackHighlightRange)
        // AppKit clamps a restored selection when a different document is shorter.
        let nativePosition = textView.selectedRange().location
        if editorCaretPosition != nativePosition {
            DispatchQueue.main.async {
                guard textView.selectedRange().location == nativePosition else { return }
                self.editorCaretPosition = nativePosition
            }
        }

        // Handle one-shot Format for Teleprompter command asynchronously outside updateNSView
        if let req = formatRequest, coordinator.lastHandledFormatRequestID != req.id {
            coordinator.lastHandledFormatRequestID = req.id
            DispatchQueue.main.async { [weak coordinator, weak textView] in
                guard let coordinator, let textView else { return }
                coordinator.performFormat(req, on: textView)
            }
        }

        // Handle one-shot Jump-to-Diagnostic request asynchronously outside updateNSView
        if let req = focusRequest, coordinator.lastHandledFocusRequestID != req.id {
            coordinator.lastHandledFocusRequestID = req.id
            let shouldAnimateFindIndicator = !reduceMotion
            DispatchQueue.main.async { [weak coordinator, weak textView] in
                guard let coordinator, let textView else { return }
                coordinator.performFocus(req, on: textView, showFindIndicator: shouldAnimateFindIndicator)
            }
        }

        // Handle one-shot Slash-Command Snippet insertion asynchronously outside updateNSView
        if let req = slashInsertRequest, coordinator.lastHandledSlashInsertRequestID != req.id {
            coordinator.lastHandledSlashInsertRequestID = req.id
            DispatchQueue.main.async { [weak coordinator, weak textView] in
                guard let coordinator, let textView else { return }
                coordinator.performSlashInsert(req, on: textView)
            }
        }

        // Imperative first-responder restoration (`#146` UX-5)
        if let reqID = editorFocusRequestID, coordinator.lastHandledEditorFocusRequestID != reqID {
            coordinator.pendingEditorFocusRequestID = reqID
            DispatchQueue.main.async { [weak coordinator, weak textView] in
                guard let coordinator, let textView else { return }
                coordinator.fulfillPendingEditorFocusIfPossible(on: textView)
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

    final class Coordinator: NSObject, NSTextViewDelegate {
        private struct DiagnosticsSignature: Equatable {
            let enabled: Bool
            let colorScheme: ColorScheme
            let increaseContrast: Bool
            let isDictating: Bool
            let hasMarkedText: Bool
            let storageLength: Int
            let sourceUTF16Length: Int?
            let diagnostics: [SpeakabilityDiagnostic]
        }

        var parent: HighlightingTextEditor
        weak var textView: SpeakabilityTextView?
        weak var scrollView: NSScrollView?
        var lastColorScheme: ColorScheme?
        var lastIncreaseContrast: Bool = false
        var lastHandledEditorFocusRequestID: UUID? = nil
        var pendingEditorFocusRequestID: UUID? = nil

        func fulfillPendingEditorFocusIfPossible(on textView: SpeakabilityTextView) {
            guard let reqID = pendingEditorFocusRequestID,
                  lastHandledEditorFocusRequestID != reqID,
                  let window = textView.window else {
                return
            }
            if window.firstResponder === textView || window.makeFirstResponder(textView) {
                lastHandledEditorFocusRequestID = reqID
                pendingEditorFocusRequestID = nil
                parent.onConsumeEditorFocusRequest?(reqID)
            }
        }
        var lastFont: NSFont?
        var lastDocumentIdentity: String = ""
        var lastStyledLength: Int = 0
        var isUpdating = false
        var needsHighlightingAfterMarkedText = false
        private var appliedPlaybackRange: NSRange?
        private var lastPlaybackAppearanceSignature: String?

        /// Dedicated per-editor undo manager isolated from Rename/Search/Quick Composer fields
        /// and guaranteed non-nil in headless XCTest runs.
        let editorUndoManager = UndoManager()

        var lastHandledFormatRequestID: UUID?
        var lastHandledFocusRequestID: UUID?
        var lastHandledSlashInsertRequestID: UUID?
        var lastRequestedBumpRange: NSRange?

        private var cachedBaseFont: NSFont?
        private var cachedBoldFont: NSFont?
        private var cachedHeadingFont: NSFont?
        private var cachedCueFont: NSFont?
        private var lastDiagnosticsSignature: DiagnosticsSignature?
        private var hoveredDiagnosticRange: NSRange?
        private var lastAppliedBumpRange: NSRange?
        nonisolated(unsafe) private var bumpTimer: Timer?
        nonisolated(unsafe) private var scrollBoundsObserver: NSObjectProtocol?
        private var lastReportedSelectionHasText: Bool?
        private var toolTipOwner: SpeakabilityScrollViewToolTipOwner?
        private var lastToolTipBounds: NSRect = .zero

        private static let paragraphScopeThreshold = 4_000

        init(_ parent: HighlightingTextEditor) {
            self.parent = parent
        }

        deinit {
            bumpTimer?.invalidate()
            if let observer = scrollBoundsObserver {
                NotificationCenter.default.removeObserver(observer)
            }
        }

        func teardown() {
            bumpTimer?.invalidate()
            bumpTimer = nil
            reportMarkedTextStateIfNeeded(false)
            if let observer = scrollBoundsObserver {
                NotificationCenter.default.removeObserver(observer)
                scrollBoundsObserver = nil
            }
            if let scrollView {
                scrollView.removeAllToolTips()
            }
            toolTipOwner = nil
        }

        func installScrollObserver(on scrollView: NSScrollView) {
            let clipView = scrollView.contentView
            clipView.postsBoundsChangedNotifications = true
            scrollBoundsObserver = NotificationCenter.default.addObserver(
                forName: NSView.boundsDidChangeNotification,
                object: clipView,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.parent.isSlashMenuOpen, let tv = self.textView else { return }
                    self.reportSlashMatch(for: tv)
                }
            }
        }

        func installToolTipOwner(on scrollView: NSScrollView, textView: SpeakabilityTextView) {
            let owner = SpeakabilityScrollViewToolTipOwner(coordinator: self, textView: textView)
            toolTipOwner = owner
            refreshScrollViewToolTip(for: textView)
        }

        func refreshScrollViewToolTip(for textView: SpeakabilityTextView) {
            guard let scrollView, let owner = toolTipOwner else { return }
            let bounds = scrollView.bounds
            guard bounds.width > 0, bounds.height > 0 else { return }
            if bounds != lastToolTipBounds {
                scrollView.removeAllToolTips()
                scrollView.addToolTip(bounds, owner: owner, userData: nil)
                lastToolTipBounds = bounds
            }
        }

        // MARK: - NSTextViewDelegate

        func undoManager(for view: NSTextView) -> UndoManager? {
            if !editorUndoManager.canUndo && parent.hasPendingStructuralUndo {
                return nil
            }
            return editorUndoManager
        }

        func textView(_ textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
            guard parent.isSlashMenuOpen, !textView.hasMarkedText() else {
                return false
            }
            switch commandSelector {
            case #selector(NSResponder.moveUp(_:)):
                return parent.onSlashKeyCommand?(.moveUp) ?? false
            case #selector(NSResponder.moveDown(_:)):
                return parent.onSlashKeyCommand?(.moveDown) ?? false
            case #selector(NSResponder.insertNewline(_:)),
                 #selector(NSResponder.insertTab(_:)):
                return parent.onSlashKeyCommand?(.confirm) ?? false
            case #selector(NSResponder.cancelOperation(_:)):
                return parent.onSlashKeyCommand?(.dismiss) ?? false
            default:
                return false
            }
        }

        func textDidEndEditing(_ notification: Notification) {
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSlashMatchChanged?(nil, nil)
            }
        }

        func textDidChange(_ notification: Notification) {
            guard !isUpdating else { return }
            guard let textView = notification.object as? NSTextView else { return }
            clearPlaybackTemporaryHighlight(on: textView, fullStorage: true)
            guard !textView.hasMarkedText() else {
                needsHighlightingAfterMarkedText = true
                reportMarkedTextStateIfNeeded(true)
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onSlashMatchChanged?(nil, nil)
                }
                return
            }
            reportMarkedTextStateIfNeeded(false)
            parent.text = textView.string
            parent.updateWritingDirection(textView, text: textView.string)
            let newLength = textView.string.utf16.count
            let isLarge = newLength > Self.paragraphScopeThreshold
            let isMultiParagraphPaste = abs(newLength - lastStyledLength) > 80
            let isUndoOrRedo = editorUndoManager.isUndoing || editorUndoManager.isRedoing
            applyHighlighting(textView, fullDocument: !isLarge || isMultiParagraphPaste || isUndoOrRedo)
            lastStyledLength = newLength
            if let speakabilityTextView = textView as? SpeakabilityTextView {
                clearHoveredRange(on: speakabilityTextView)
            }
            reportSlashMatch(for: textView)
        }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !isUpdating else { return }
            guard let textView = notification.object as? NSTextView else { return }
            let selected = textView.selectedRange()
            let pos = selected.location
            let hasSelection = selected.length > 0
            reportSelectionHasTextIfNeeded(hasSelection)
            reportSlashMatch(for: textView)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.editorCaretPosition = pos
                self.parent.onUserSelectionChange?()
            }
        }

        func reportSlashMatch(for textView: NSTextView) {
            guard parent.onSlashMatchChanged != nil else { return }
            guard !textView.hasMarkedText(), !parent.isDictating else {
                DispatchQueue.main.async { [weak self] in
                    self?.parent.onSlashMatchChanged?(nil, nil)
                }
                return
            }
            let match = SlashCommandDetector.activeMatch(
                in: textView.string as NSString,
                selectionUTF16: textView.selectedRange()
            )
            let rect = match != nil ? caretRectInScrollView(on: textView) : nil
            let effectiveMatch = rect != nil ? match : nil
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSlashMatchChanged?(effectiveMatch, rect)
            }
        }

        private func caretRectInScrollView(on textView: NSTextView) -> CGRect? {
            guard let layoutManager = textView.layoutManager,
                  let textContainer = textView.textContainer,
                  let scrollView else { return nil }
            let sel = textView.selectedRange()
            let storageLen = textView.textStorage?.length ?? 0
            guard sel.location <= storageLen else { return nil }

            let ensureRange = NSRange(location: max(0, sel.location - 1), length: min(storageLen - max(0, sel.location - 1), 2))
            if ensureRange.length > 0 {
                layoutManager.ensureLayout(forCharacterRange: ensureRange)
            } else {
                layoutManager.ensureLayout(for: textContainer)
            }

            // Prefer AppKit's authoritative firstRect(forCharacterRange:) when attached to a window
            if let window = textView.window {
                let screenRect = textView.firstRect(
                    forCharacterRange: NSRange(location: sel.location, length: 0),
                    actualRange: nil
                )
                if screenRect.height > 1 {
                    let windowRect = window.convertFromScreen(screenRect)
                    let inScrollView = scrollView.convert(windowRect, from: nil)
                    guard scrollView.bounds.intersects(inScrollView) else { return nil }
                    let topY = scrollView.isFlipped ? inScrollView.minY : (scrollView.bounds.height - inScrollView.maxY)
                    return CGRect(x: inScrollView.minX, y: topY, width: max(2, inScrollView.width), height: max(18, inScrollView.height))
                }
            }

            let origin = textView.textContainerOrigin
            let glyphRange = layoutManager.glyphRange(
                forCharacterRange: NSRange(location: sel.location, length: 0),
                actualCharacterRange: nil
            )
            var rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            if rect.height <= 1, sel.location > 0 {
                let nsText = textView.string as NSString
                let prevUnit = nsText.character(at: sel.location - 1)
                if prevUnit == 0x0A || prevUnit == 0x0D {
                    rect = layoutManager.extraLineFragmentRect
                } else {
                    let prevGlyphRange = layoutManager.glyphRange(
                        forCharacterRange: NSRange(location: sel.location - 1, length: 1),
                        actualCharacterRange: nil
                    )
                    let prevRect = layoutManager.boundingRect(forGlyphRange: prevGlyphRange, in: textContainer)
                    if prevRect.height > 1 {
                        rect = NSRect(x: prevRect.maxX, y: prevRect.minY, width: 2, height: prevRect.height)
                    }
                }
            }
            if rect.height <= 1 {
                rect = layoutManager.extraLineFragmentRect
                if rect.height <= 1 {
                    rect = NSRect(x: 0, y: 0, width: 2, height: max(18, parent.font.pointSize * 1.4))
                }
            }
            let inTextView = NSRect(
                x: rect.origin.x + origin.x,
                y: rect.origin.y + origin.y,
                width: max(2, rect.width),
                height: max(18, rect.height)
            )
            let inScrollView = scrollView.convert(inTextView, from: textView)
            guard scrollView.bounds.intersects(inScrollView) else { return nil }
            let topY = scrollView.isFlipped ? inScrollView.minY : (scrollView.bounds.height - inScrollView.maxY)
            return CGRect(x: inScrollView.minX, y: topY, width: inScrollView.width, height: inScrollView.height)
        }

        func reportSelectionHasTextIfNeeded(_ hasSelection: Bool) {
            guard lastReportedSelectionHasText != hasSelection else { return }
            lastReportedSelectionHasText = hasSelection
            DispatchQueue.main.async { [weak self] in
                self?.parent.onSelectionHasTextChanged?(hasSelection)
            }
        }

        private var lastReportedHasMarkedText: Bool = false

        func reportMarkedTextStateIfNeeded(_ hasMarkedText: Bool) {
            guard lastReportedHasMarkedText != hasMarkedText else { return }
            lastReportedHasMarkedText = hasMarkedText
            DispatchQueue.main.async { [weak self] in
                self?.parent.onMarkedTextStateChanged?(hasMarkedText)
            }
        }

        private func playbackAccentColor(for textView: NSTextView) -> NSColor {
            let isDark: Bool
            if let cachedScheme = lastColorScheme {
                isDark = (cachedScheme == .dark)
            } else {
                isDark = textView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
            let increaseContrast = parent.increasedContrastOverride ?? (lastIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            if isDark {
                return increaseContrast
                    ? NSColor(srgbRed: 153.0 / 255.0, green: 179.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 123.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
            } else {
                return increaseContrast
                    ? NSColor(srgbRed: 29.0 / 255.0, green: 58.0 / 255.0, blue: 184.0 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 45.0 / 255.0, green: 79.0 / 255.0, blue: 214.0 / 255.0, alpha: 1.0)
            }
        }

        private var cachedCueUTF16Snapshot: (textHash: Int, utf16Length: Int, ranges: [NSRange])?

        private func cachedCueUTF16Ranges(for text: String, length: Int) -> [NSRange] {
            let hash = text.hashValue
            if let snap = cachedCueUTF16Snapshot, snap.textHash == hash, snap.utf16Length == length {
                return snap.ranges
            }
            let ranges = StageCueParser.cueUTF16Ranges(in: text)
            cachedCueUTF16Snapshot = (hash, length, ranges)
            return ranges
        }

        private func paintPlaybackTemporaryAttributes(
            on layoutManager: NSLayoutManager,
            range: NSRange,
            textView: NSTextView
        ) {
            guard let textStorage = textView.textStorage,
                  Self.isValidRange(range, length: textStorage.length) else { return }
            let accent = playbackAccentColor(for: textView)
            let increaseContrast = parent.increasedContrastOverride ?? (lastIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            let attrs: [NSAttributedString.Key: Any] = [
                .backgroundColor: accent.withAlphaComponent(increaseContrast ? 0.34 : 0.22),
                .underlineStyle: NSUnderlineStyle.thick.rawValue,
                .underlineColor: accent,
            ]
            layoutManager.addTemporaryAttributes(attrs, forCharacterRange: range)
        }

        func clearPlaybackTemporaryHighlight(on textView: NSTextView, fullStorage: Bool = false) {
            guard let prev = appliedPlaybackRange else { return }
            appliedPlaybackRange = nil
            lastPlaybackAppearanceSignature = nil
            guard let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else { return }
            let storageLen = textStorage.length
            guard storageLen > 0 else { return }
            if fullStorage {
                // AppKit's NSLayoutManager.processEditing shifts existing temporary attribute runs
                // BEFORE textDidChange fires, so pre-edit `appliedPlaybackRange` may no longer overlap
                // the shifted temporary highlight run. Clear the full storage range cleanly.
                let fullRange = NSRange(location: 0, length: storageLen)
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: fullRange)
                if !textView.hasMarkedText() {
                    layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: fullRange)
                    layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: fullRange)
                    lastDiagnosticsSignature = nil
                }
                bumpTimer?.invalidate()
                bumpTimer = nil
                lastAppliedBumpRange = nil
                return
            }
            guard let clamped = Self.clampedRange(prev, length: storageLen) else { return }
            layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clamped)
            if !textView.hasMarkedText() {
                layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: clamped)
                layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: clamped)
                if let speakabilityTextView = textView as? SpeakabilityTextView {
                    restoreDiagnosticUnderlines(intersecting: clamped, on: speakabilityTextView)
                }
            }
        }

        /// Incrementally restores Speakability underlines intersecting a cleared playback span
        /// without wiping and repainting the entire document on every Table-Read word tick.
        private func restoreDiagnosticUnderlines(intersecting dirtyRange: NSRange, on textView: SpeakabilityTextView) {
            guard parent.speakabilityHighlightsEnabled,
                  !parent.isDictating,
                  !textView.hasMarkedText(),
                  !parent.speakabilityDiagnostics.isEmpty,
                  let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage,
                  let colorScheme = lastColorScheme else { return }
            let storageLength = textStorage.length
            guard storageLength > 0 else { return }
            if let expectedLength = parent.speakabilitySourceUTF16Length, expectedLength != storageLength {
                return
            }
            let overlapping = parent.speakabilityDiagnostics.filter { diag in
                Self.isValidRange(diag.utf16Range, length: storageLength)
                    && NSIntersectionRange(diag.utf16Range, dirtyRange).length > 0
            }
            guard !overlapping.isEmpty else { return }
            let increaseContrast = parent.increasedContrastOverride ?? (lastIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            let ordered = overlapping.sorted { lhs, rhs in
                let lp = Self.paintOrder(for: lhs.kind)
                let rp = Self.paintOrder(for: rhs.kind)
                if lp != rp { return lp < rp }
                return lhs.utf16Range.location < rhs.utf16Range.location
            }
            for diag in ordered {
                let clipped = NSIntersectionRange(diag.utf16Range, dirtyRange)
                guard clipped.length > 0 else { continue }
                let styleRaw = Self.underlineStyleRawValue(for: diag.kind, increaseContrast: increaseContrast)
                let color = Self.underlineColor(
                    for: diag.severity,
                    colorScheme: colorScheme,
                    increaseContrast: increaseContrast
                )
                layoutManager.addTemporaryAttributes(
                    [.underlineStyle: styleRaw, .underlineColor: color],
                    forCharacterRange: clipped
                )
            }
            let cueRanges = cachedCueUTF16Ranges(for: textStorage.string, length: storageLength)
            for cueRange in cueRanges {
                let clipped = NSIntersectionRange(cueRange, dirtyRange)
                if clipped.length > 0 {
                    layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: clipped)
                    layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: clipped)
                }
            }
        }

        /// Renders Table-Read playback highlight strictly via `NSLayoutManager` temporary attributes:
        /// zero `textStorage` mutation, zero `selectedRanges` mutation, IME/VoiceOver-safe, and
        /// preserves Speakability Layer-2 underlines when playback clears or advances (`#96`).
        func applyPlaybackTemporaryHighlight(_ textView: NSTextView, range: NSRange?) {
            guard !textView.hasMarkedText(),
                  let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else { return }
            let storageLen = textStorage.length

            let sanitizedRange: NSRange?
            if let range, Self.isValidRange(range, length: storageLen) {
                sanitizedRange = range
            } else {
                sanitizedRange = nil
            }

            let effectiveIncreaseContrast = lastIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            let appearanceSignature = "\(String(describing: lastColorScheme))|\(effectiveIncreaseContrast)"
            let rangeChanged = sanitizedRange != appliedPlaybackRange
            let appearanceChanged = sanitizedRange != nil && lastPlaybackAppearanceSignature != appearanceSignature

            if !rangeChanged && !appearanceChanged {
                return
            }

            clearPlaybackTemporaryHighlight(on: textView)

            guard let activeRange = sanitizedRange else { return }

            paintPlaybackTemporaryAttributes(on: layoutManager, range: activeRange, textView: textView)
            appliedPlaybackRange = activeRange
            lastPlaybackAppearanceSignature = appearanceSignature

            guard rangeChanged else { return }

            // Scroll only when the active word exits the comfortable visible margin band (`PERF-6`)
            if let textContainer = textView.textContainer {
                let glyphRange = layoutManager.glyphRange(forCharacterRange: activeRange, actualCharacterRange: nil)
                var wordRect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
                wordRect.origin.x += textView.textContainerOrigin.x
                wordRect.origin.y += textView.textContainerOrigin.y
                let visible = textView.visibleRect
                let marginY = min(44.0, max(12.0, visible.height * 0.18))
                let comfortableBand = visible.insetBy(dx: 0, dy: marginY)
                if !comfortableBand.contains(wordRect) {
                    textView.scrollRangeToVisible(activeRange)
                }
            } else {
                textView.scrollRangeToVisible(activeRange)
            }
        }

        func handleIMEUnmarkText(_ textView: SpeakabilityTextView) {
            guard !isUpdating else { return }
            reportMarkedTextStateIfNeeded(false)
            applyHighlighting(textView, fullDocument: true)
            lastStyledLength = textView.string.utf16.count
            if let colorScheme = lastColorScheme {
                lastDiagnosticsSignature = nil
                let increaseContrast = parent.increasedContrastOverride ?? (lastIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
                applyDiagnosticUnderlines(
                    on: textView,
                    colorScheme: colorScheme,
                    increaseContrast: increaseContrast
                )
            }
            if let activePlayback = appliedPlaybackRange {
                appliedPlaybackRange = nil
                applyPlaybackTemporaryHighlight(textView, range: activePlayback)
            }
        }

        static func appearanceTraits(for appearance: NSAppearance) -> (isDark: Bool, isHighContrast: Bool) {
            let name = appearance.name
            let isExplicitHC = (
                name == .accessibilityHighContrastAqua ||
                name == .accessibilityHighContrastDarkAqua ||
                name == .accessibilityHighContrastVibrantLight ||
                name == .accessibilityHighContrastVibrantDark
            )
            let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            return (isDark, isExplicitHC)
        }

        func handleEffectiveAppearanceChanged(_ textView: SpeakabilityTextView) {
            guard !isUpdating else { return }
            let traits = Self.appearanceTraits(for: textView.effectiveAppearance)
            let nextScheme: ColorScheme = traits.isDark ? .dark : .light
            let nextContrast = parent.increasedContrastOverride ?? (traits.isHighContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)
            guard lastColorScheme != nextScheme || lastIncreaseContrast != nextContrast else { return }
            lastColorScheme = nextScheme
            lastIncreaseContrast = nextContrast
            guard !textView.hasMarkedText() else {
                needsHighlightingAfterMarkedText = true
                return
            }
            if let oldHover = hoveredDiagnosticRange, let layoutManager = textView.layoutManager {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: oldHover)
                hoveredDiagnosticRange = nil
            }
            applyHighlighting(textView, fullDocument: true)
            applyDiagnosticUnderlines(
                on: textView,
                colorScheme: nextScheme,
                increaseContrast: nextContrast
            )
        }

        // MARK: - Layer 1: Base Text + Vocal Emphasis + Headings + [Stage Cues] (O(N))

        func defaultTypingAttributes() -> [NSAttributedString.Key: Any] {
            defaultTypingAttributesWithParagraphStyle(for: textView?.string ?? "").attributes
        }

        private func defaultTypingAttributesWithParagraphStyle(for text: String) -> (attributes: [NSAttributedString.Key: Any], paragraphStyle: NSParagraphStyle) {
            let paragraphStyle = NSMutableParagraphStyle()
            // ~1.55x target line height (e.g. ~24.8pt at 16pt SF Pro) and 12pt paragraph spacing
            paragraphStyle.lineSpacing = max(5, (parent.font.pointSize * 0.36).rounded())
            paragraphStyle.paragraphSpacing = 12
            paragraphStyle.baseWritingDirection = (PromptTextDirection.inferred(from: text) == .rightToLeft)
                ? .rightToLeft
                : .leftToRight
            let isDark: Bool
            if let cachedScheme = lastColorScheme {
                isDark = (cachedScheme == .dark)
            } else if let textView {
                isDark = textView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            } else {
                isDark = false
            }
            let primaryInk = isDark
                ? NSColor(srgbRed: 244.0 / 255.0, green: 244.0 / 255.0, blue: 245.0 / 255.0, alpha: 1.0)
                : NSColor(srgbRed: 17.0 / 255.0, green: 17.0 / 255.0, blue: 19.0 / 255.0, alpha: 1.0)
            let attributes: [NSAttributedString.Key: Any] = [
                .font: parent.font,
                .foregroundColor: primaryInk,
                .paragraphStyle: paragraphStyle
            ]
            return (attributes, paragraphStyle)
        }

        private func ensureDerivedFonts(for base: NSFont) -> (bold: NSFont, heading: NSFont, cue: NSFont) {
            if let cachedBaseFont, cachedBaseFont == base,
               let bold = cachedBoldFont, let heading = cachedHeadingFont, let cue = cachedCueFont {
                return (bold, heading, cue)
            }
            let bold = NSFontManager.shared.convert(base, toHaveTrait: .boldFontMask)
            let isPlainSystem = base.familyName == NSFont.systemFont(ofSize: base.pointSize).familyName
            let heading: NSFont = isPlainSystem
                ? NSFont.systemFont(ofSize: base.pointSize + 2, weight: .semibold)
                : NSFontManager.shared.convert(
                    NSFontManager.shared.convert(base, toSize: base.pointSize + 2),
                    toHaveTrait: .boldFontMask
                )
            let cue: NSFont = isPlainSystem
                ? NSFont.systemFont(ofSize: base.pointSize, weight: .medium)
                : base
            cachedBaseFont = base
            cachedBoldFont = bold
            cachedHeadingFont = heading
            cachedCueFont = cue
            return (bold, heading, cue)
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
            let (defaultAttributes, paragraphStyle) = defaultTypingAttributesWithParagraphStyle(for: text)

            textStorage.beginEditing()
            textStorage.setAttributes(defaultAttributes, range: targetRange)
            textView.typingAttributes = defaultAttributes

            // 1. Highlight **bold** vocal emphasis & # Heading chapter lines via shared PromptMarkupParser.
            // Use cached lastColorScheme / effectiveAppearance (never read @Environment off parent here).
            let sliceText = (text as NSString).substring(with: targetRange)
            let markupTokens = PromptMarkupParser.editorHighlightTokens(in: sliceText)
            let isDark: Bool
            if let cachedScheme = lastColorScheme {
                isDark = (cachedScheme == .dark)
            } else {
                isDark = textView.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
            }
            let increaseContrast = parent.increasedContrastOverride ?? (lastIncreaseContrast || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast)

            // Distinct WCAG AA/AAA vocal-emphasis violet so **bold** never collides with amber/coral Speakability underlines.
            let emphasisTint: NSColor
            if isDark {
                emphasisTint = increaseContrast
                    ? NSColor(srgbRed: 221.0 / 255.0, green: 214.0 / 255.0, blue: 254.0 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 196.0 / 255.0, green: 181.0 / 255.0, blue: 253.0 / 255.0, alpha: 1.0)
            } else {
                emphasisTint = increaseContrast
                    ? NSColor(srgbRed: 91.0 / 255.0, green: 33.0 / 255.0, blue: 182.0 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 109.0 / 255.0, green: 40.0 / 255.0, blue: 217.0 / 255.0, alpha: 1.0)
            }

            // Adaptive WCAG AA cobalt matching DantePalette.accentText (immune to Yellow/Graphite macOS accent colors).
            let headingTint: NSColor
            if isDark {
                headingTint = increaseContrast
                    ? NSColor(srgbRed: 153.0 / 255.0, green: 179.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 123.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0, alpha: 1.0)
            } else {
                headingTint = increaseContrast
                    ? NSColor(srgbRed: 29.0 / 255.0, green: 58.0 / 255.0, blue: 184.0 / 255.0, alpha: 1.0)
                    : NSColor(srgbRed: 45.0 / 255.0, green: 79.0 / 255.0, blue: 214.0 / 255.0, alpha: 1.0)
            }

            let delimiterColor: NSColor = increaseContrast ? .secondaryLabelColor : .tertiaryLabelColor
            let lockedStyle = DanteLockedBlockStyle.editor(isDark: isDark, increaseContrast: increaseContrast)
            let lockedDelimiterColor = lockedStyle.delimiterColor.nsColor
            let lockedContentWash = lockedStyle.contentBackground.nsColor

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
                        .foregroundColor: delimiterColor,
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
                        .foregroundColor: delimiterColor,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                case .headingContent:
                    textStorage.addAttributes([
                        .font: derived.heading,
                        .foregroundColor: headingTint,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                case .lockedDelimiter:
                    textStorage.addAttributes([
                        .font: derived.bold,
                        .foregroundColor: lockedDelimiterColor,
                        .backgroundColor: lockedContentWash,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                case .lockedContent:
                    // Keep body text in primary labelColor for >= 12:1 contrast & no collision with amber Speakability underlines.
                    textStorage.addAttributes([
                        .backgroundColor: lockedContentWash,
                        .paragraphStyle: paragraphStyle
                    ], range: globalRange)
                }
            }

            // 2. Highlight [bracket] stage cues (O(N), respecting \[escaped\] brackets & nested cues)
            // using explicit appearance-resolved WCAG AA (>= 5.7:1) tokens from `DantePalette`
            // with rounded pill backgrounds drawn by `StageCueLayoutManager` behind native selection.
            let cueTokens = DantePalette.stageCueTokens(isDark: isDark, increasedContrast: increaseContrast)
            let cueForeground = cueTokens.foreground.nsColor
            let cueBackground = cueTokens.background.nsColor
            var annotationAttributes: [NSAttributedString.Key: Any] = [
                .font: derived.cue,
                .foregroundColor: cueForeground,
                .danteStageCuePillBackground: cueBackground,
                .paragraphStyle: paragraphStyle
            ]
            if increaseContrast {
                annotationAttributes[.danteStageCuePillBorder] = cueTokens.border.nsColor
            }
            for localRange in StageCueParser.cueUTF16Ranges(in: sliceText) {
                let globalRange = NSRange(
                    location: targetRange.location + localRange.location,
                    length: localRange.length
                )
                if Self.isValidRange(globalRange, length: textStorage.length) {
                    textStorage.addAttributes(annotationAttributes, range: globalRange)
                }
            }
            textStorage.endEditing()

            // Restore selection, then explicitly reset typingAttributes so formatting never leaks.
            textView.selectedRanges = selectedRanges
            textView.typingAttributes = defaultAttributes
        }

        // MARK: - Layer 2: Temporary Speakability Underlines, Hover Tint & Dictation Bump

        func applyDiagnosticUnderlines(
            on textView: SpeakabilityTextView,
            colorScheme: ColorScheme,
            increaseContrast: Bool = NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        ) {
            guard let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else { return }

            let storageLength = textStorage.length
            let hasMarkedText = textView.hasMarkedText()
            // Never strip AppKit's IME composition underline while marked text is active.
            guard !hasMarkedText else { return }

            let signature = DiagnosticsSignature(
                enabled: parent.speakabilityHighlightsEnabled,
                colorScheme: colorScheme,
                increaseContrast: increaseContrast,
                isDictating: parent.isDictating,
                hasMarkedText: hasMarkedText,
                storageLength: storageLength,
                sourceUTF16Length: parent.speakabilitySourceUTF16Length,
                diagnostics: parent.speakabilityDiagnostics
            )
            guard signature != lastDiagnosticsSignature else { return }
            lastDiagnosticsSignature = signature

            // Clear Layer-2 diagnostic underlines across the full storage range so earlier
            // insertions/deletions that shift temporary attributes can never leave ghost spans.
            if storageLength > 0 {
                let fullRange = NSRange(location: 0, length: storageLength)
                layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: fullRange)
                layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: fullRange)
            }

            defer {
                if let activePlayback = appliedPlaybackRange {
                    paintPlaybackTemporaryAttributes(on: layoutManager, range: activePlayback, textView: textView)
                }
            }

            guard parent.speakabilityHighlightsEnabled,
                  !parent.isDictating,
                  storageLength > 0,
                  !parent.speakabilityDiagnostics.isEmpty else {
                clearHoveredRange(on: textView)
                return
            }

            // Skip stale diagnostic ranges when the buffer has diverged from the analyzed source length.
            if let expectedLength = parent.speakabilitySourceUTF16Length, expectedLength != storageLength {
                clearHoveredRange(on: textView)
                return
            }

            // Apply in specificity order: wallOfText -> breathTrap -> tongueTwister.
            let ordered = parent.speakabilityDiagnostics.sorted { lhs, rhs in
                let lp = Self.paintOrder(for: lhs.kind)
                let rp = Self.paintOrder(for: rhs.kind)
                if lp != rp { return lp < rp }
                return lhs.utf16Range.location < rhs.utf16Range.location
            }

            for diag in ordered {
                guard Self.isValidRange(diag.utf16Range, length: storageLength) else { continue }
                let styleRaw = Self.underlineStyleRawValue(for: diag.kind, increaseContrast: increaseContrast)
                let color = Self.underlineColor(
                    for: diag.severity,
                    colorScheme: colorScheme,
                    increaseContrast: increaseContrast
                )
                layoutManager.addTemporaryAttributes(
                    [
                        .underlineStyle: styleRaw,
                        .underlineColor: color
                    ],
                    forCharacterRange: diag.utf16Range
                )
            }

            // Strip underlines from [stage cues] using the exact same O(N) escape/nesting-aware scanner as Layer 1.
            for cueRange in StageCueParser.cueUTF16Ranges(in: textStorage.string) {
                if Self.isValidRange(cueRange, length: storageLength) {
                    layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: cueRange)
                    layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: cueRange)
                }
            }
        }

        func applyBumpHighlightIfNeeded(_ textView: SpeakabilityTextView, range: NSRange) {
            guard lastRequestedBumpRange != range else { return }
            lastRequestedBumpRange = range
            guard let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else { return }
            guard Self.isValidRange(range, length: textStorage.length) else { return }

            clearBumpRange(on: textView)
            let bumpColor = NSColor.controlAccentColor.withAlphaComponent(0.15)
            layoutManager.addTemporaryAttribute(.backgroundColor, value: bumpColor, forCharacterRange: range)
            lastAppliedBumpRange = range

            bumpTimer?.invalidate()
            bumpTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: false) { [weak self, weak textView] _ in
                Task { @MainActor [weak self, weak textView] in
                    guard let self, let textView else { return }
                    self.clearBumpRange(on: textView)
                    if let activePlayback = self.appliedPlaybackRange,
                       let lm = textView.layoutManager {
                        self.paintPlaybackTemporaryAttributes(on: lm, range: activePlayback, textView: textView)
                    }
                }
            }
        }

        func clearHoverAndBump(on textView: SpeakabilityTextView) {
            clearHoveredRange(on: textView)
            clearBumpRange(on: textView)
            lastRequestedBumpRange = nil
            lastDiagnosticsSignature = nil
        }

        private func clearBumpRange(on textView: SpeakabilityTextView) {
            bumpTimer?.invalidate()
            bumpTimer = nil
            guard let prior = lastAppliedBumpRange,
                  let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else {
                lastAppliedBumpRange = nil
                return
            }
            if let clamped = Self.clampedRange(prior, length: textStorage.length) {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clamped)
            }
            lastAppliedBumpRange = nil
        }

        private func clearHoveredRange(on textView: SpeakabilityTextView) {
            guard let prior = hoveredDiagnosticRange,
                  let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage else {
                hoveredDiagnosticRange = nil
                return
            }
            if let clamped = Self.clampedRange(prior, length: textStorage.length) {
                layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clamped)
            }
            hoveredDiagnosticRange = nil
            if let activePlayback = appliedPlaybackRange {
                paintPlaybackTemporaryAttributes(on: layoutManager, range: activePlayback, textView: textView)
            }
        }

        // MARK: - Hover Hit-Testing & Native Tooltip Resolution

        func matchingDiagnostics(atCharacterIndex charIndex: Int, in textView: SpeakabilityTextView) -> [SpeakabilityDiagnostic] {
            guard parent.speakabilityHighlightsEnabled,
                  !parent.isDictating,
                  let textStorage = textView.textStorage else { return [] }
            if let expectedLength = parent.speakabilitySourceUTF16Length, expectedLength != textStorage.length {
                return []
            }
            let matches = parent.speakabilityDiagnostics.filter { diag in
                NSLocationInRange(charIndex, diag.utf16Range)
            }
            // Smallest range wins primary focus; tie-break by highest severity.
            return matches.sorted { lhs, rhs in
                if lhs.utf16Range.length != rhs.utf16Range.length {
                    return lhs.utf16Range.length < rhs.utf16Range.length
                }
                return lhs.severity > rhs.severity
            }
        }

        func updateHoveredDiagnostic(atCharacterIndex charIndex: Int?, in textView: SpeakabilityTextView) {
            guard let charIndex,
                  let primary = matchingDiagnostics(atCharacterIndex: charIndex, in: textView).first,
                  let layoutManager = textView.layoutManager,
                  let textStorage = textView.textStorage,
                  Self.isValidRange(primary.utf16Range, length: textStorage.length) else {
                clearHoveredRange(on: textView)
                return
            }

            if hoveredDiagnosticRange == primary.utf16Range { return }
            clearHoveredRange(on: textView)
            let tint = Self.hoverBackgroundColor(colorScheme: lastColorScheme ?? .dark)
            layoutManager.addTemporaryAttribute(.backgroundColor, value: tint, forCharacterRange: primary.utf16Range)
            hoveredDiagnosticRange = primary.utf16Range
            if let playbackRange = appliedPlaybackRange {
                paintPlaybackTemporaryAttributes(on: layoutManager, range: playbackRange, textView: textView)
            }
        }

        func tooltipText(atCharacterIndex charIndex: Int, in textView: SpeakabilityTextView) -> String {
            let matches = matchingDiagnostics(atCharacterIndex: charIndex, in: textView)
            guard !matches.isEmpty else { return "" }
            return matches
                .map { diag in
                    let detail = diag.explanation.isEmpty ? diag.headline : diag.explanation
                    return "\(diag.kind.label): \(detail)"
                }
                .joined(separator: "\n")
        }

        // MARK: - One-Click Format for Teleprompter & Jump-to-Diagnostic

        func performFormat(_ command: SpeakabilityFormatCommand, on textView: SpeakabilityTextView) {
            defer { parent.onConsumeFormatRequest?(command.id) }
            guard textView.isEditable,
                  !textView.hasMarkedText(),
                  command.documentIdentity == parent.documentIdentity,
                  let textStorage = textView.textStorage else {
                return
            }

            let selected = command.explicitSelectionUTF16Range ?? textView.selectedRange()
            let wasSelection = selected.length > 0
            let currentString = textView.string
            let result = SpokenLineFormatter.format(
                currentString,
                selectedUTF16Range: wasSelection ? selected : nil,
                configuration: command.configuration
            )

            guard result.didChange,
                  Self.isValidRangeOrEmpty(result.targetUTF16Range, length: textStorage.length) else {
                parent.onFormatCompleted?(result, wasSelection)
                return
            }

            clearPlaybackTemporaryHighlight(on: textView)
            textView.window?.makeFirstResponder(textView)
            textView.breakUndoCoalescing()
            editorUndoManager.beginUndoGrouping()

            let didReplace: Bool
            if textView.shouldChangeText(in: result.targetUTF16Range, replacementString: result.replacementText) {
                textStorage.beginEditing()
                textStorage.replaceCharacters(in: result.targetUTF16Range, with: result.replacementText)
                textStorage.endEditing()
                textView.didChangeText()
                didReplace = true
            } else {
                didReplace = false
            }

            if didReplace {
                editorUndoManager.setActionName("Format for Teleprompter")
            }
            editorUndoManager.endUndoGrouping()
            textView.breakUndoCoalescing()

            guard didReplace else { return }

            let newLength = textStorage.length
            // Full-document Layer-1 restyle prevents inherited attributes from targetUTF16Range.location
            // (e.g., `# Heading` or `[cue]`) leaking across paragraphs on >4,000-unit scripts.
            applyHighlighting(textView, fullDocument: true)
            lastStyledLength = newLength

            let restoredRange: NSRange
            if wasSelection {
                let replacementLength = (result.replacementText as NSString).length
                let loc = min(result.targetUTF16Range.location, newLength)
                let len = min(replacementLength, max(0, newLength - loc))
                restoredRange = NSRange(location: loc, length: len)
            } else {
                let clampedCaret = min(selected.location, newLength)
                restoredRange = NSRange(location: clampedCaret, length: 0)
            }
            textView.setSelectedRange(restoredRange)
            textView.scrollRangeToVisible(restoredRange)
            reportSelectionHasTextIfNeeded(restoredRange.length > 0)
            parent.onFormatCompleted?(result, wasSelection)
        }

        func performFocus(
            _ request: SpeakabilityFocusRequest,
            on textView: SpeakabilityTextView,
            showFindIndicator: Bool
        ) {
            defer { parent.onConsumeFocusRequest?(request.id) }
            if let expectedDoc = request.documentIdentity, expectedDoc != parent.documentIdentity {
                return
            }
            guard !textView.hasMarkedText() else { return }
            guard let textStorage = textView.textStorage else { return }
            guard let resolved = SectionFocusTargetResolver.resolve(
                utf16Range: request.utf16Range,
                textLength: textStorage.length,
                selectRange: request.selectRange
            ) else {
                return
            }

            let nsText = textStorage.string as NSString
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

            textView.window?.makeFirstResponder(textView)
            if textStorage.length > 0 {
                let scrollRange = SectionFocusTargetResolver.snappedRange(resolved.scrollRange, in: nsText)
                textView.layoutManager?.ensureLayout(forCharacterRange: scrollRange)
                textView.setSelectedRange(finalSelection)
                textView.scrollRangeToVisible(scrollRange)
                if showFindIndicator,
                   let rawIndicator = resolved.indicatorRange,
                   rawIndicator.length > 0 {
                    let indicator = SectionFocusTargetResolver.snappedRange(rawIndicator, in: nsText)
                    if indicator.length > 0,
                       SpeakabilityUTF16Range.isValid(indicator, withinUTF16Length: textStorage.length) {
                        textView.showFindIndicator(for: indicator)
                    }
                }
            } else {
                textView.setSelectedRange(NSRange(location: 0, length: 0))
                textView.scrollToBeginningOfDocument(nil)
            }

            let caretLoc = finalSelection.location
            if parent.editorCaretPosition != caretLoc {
                DispatchQueue.main.async { [weak self, weak textView] in
                    guard let self else { return }
                    guard textView == nil || textView?.selectedRange().location == caretLoc else { return }
                    self.parent.editorCaretPosition = caretLoc
                }
            }
            reportSelectionHasTextIfNeeded(resolved.hasSelection)
        }

        func performSlashInsert(
            _ command: SlashSnippetInsertCommand,
            on textView: SpeakabilityTextView
        ) {
            defer { parent.onConsumeSlashInsertRequest?(command.id) }
            guard textView.isEditable,
                  !textView.hasMarkedText(),
                  command.documentIdentity == parent.documentIdentity,
                  let textStorage = textView.textStorage else {
                return
            }

            let liveNS = textStorage.string as NSString
            guard let plan = SlashCommandDetector.planInsertion(
                for: command,
                in: liveNS,
                liveSelectionUTF16: textView.selectedRange()
            ), Self.isValidRangeOrEmpty(plan.targetUTF16Range, length: textStorage.length) else {
                return
            }

            clearPlaybackTemporaryHighlight(on: textView)
            textView.window?.makeFirstResponder(textView)
            textView.breakUndoCoalescing()
            editorUndoManager.beginUndoGrouping()

            let didReplace: Bool
            if textView.shouldChangeText(in: plan.targetUTF16Range, replacementString: plan.replacementText) {
                textStorage.beginEditing()
                textStorage.replaceCharacters(in: plan.targetUTF16Range, with: plan.replacementText)
                textStorage.endEditing()
                textView.didChangeText()
                didReplace = true
            } else {
                didReplace = false
            }

            if didReplace {
                editorUndoManager.setActionName("Insert Snippet")
            }
            editorUndoManager.endUndoGrouping()
            textView.breakUndoCoalescing()

            guard didReplace else { return }

            let newLength = textStorage.length
            applyHighlighting(textView, fullDocument: true)
            lastStyledLength = newLength

            let clampedCaret = max(0, min(plan.newCaretUTF16Location, newLength))
            let newRange = NSRange(location: clampedCaret, length: 0)
            textView.setSelectedRange(newRange)
            textView.scrollRangeToVisible(newRange)
            reportSelectionHasTextIfNeeded(false)
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.parent.editorCaretPosition = clampedCaret
                self.parent.onSlashMatchChanged?(nil, nil)
            }
        }

        // MARK: - Styling & Range Helpers

        static func paintOrder(for kind: SpeakabilityDiagnosticKind) -> Int {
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

        static func underlineColor(
            for severity: SpeakabilitySeverity,
            colorScheme: ColorScheme,
            increaseContrast: Bool
        ) -> NSColor {
            switch colorScheme {
            case .light:
                switch severity {
                case .warning:
                    return NSColor(srgbRed: 146.0 / 255.0, green: 64.0 / 255.0, blue: 14.0 / 255.0, alpha: 1.0)
                case .advisory:
                    let alpha: CGFloat = increaseContrast ? 1.0 : 0.85
                    return NSColor(srgbRed: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0, alpha: alpha)
                }
            default:
                switch severity {
                case .warning:
                    let alpha: CGFloat = increaseContrast ? 1.0 : 0.80
                    return NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: alpha)
                case .advisory:
                    let alpha: CGFloat = increaseContrast ? 0.88 : 0.60
                    return NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: alpha)
                }
            }
        }

        private static func hoverBackgroundColor(colorScheme: ColorScheme) -> NSColor {
            switch colorScheme {
            case .light:
                return NSColor(srgbRed: 180.0 / 255.0, green: 83.0 / 255.0, blue: 9.0 / 255.0, alpha: 0.08)
            default:
                return NSColor(srgbRed: 251.0 / 255.0, green: 191.0 / 255.0, blue: 36.0 / 255.0, alpha: 0.06)
            }
        }

        private static func isValidRange(_ range: NSRange, length: Int) -> Bool {
            range.location != NSNotFound
                && range.location >= 0
                && range.length > 0
                && range.location <= length
                && range.length <= length - range.location
        }

        private static func isValidRangeOrEmpty(_ range: NSRange, length: Int) -> Bool {
            range.location != NSNotFound
                && range.location >= 0
                && range.length >= 0
                && range.location <= length
                && range.length <= length - range.location
        }

        private static func clampedRange(_ range: NSRange, length: Int) -> NSRange? {
            guard length > 0, range.location != NSNotFound, range.location >= 0, range.length > 0 else {
                return nil
            }
            guard range.location < length else { return nil }
            let clampedLength = min(range.length, length - range.location)
            guard clampedLength > 0 else { return nil }
            return NSRange(location: range.location, length: clampedLength)
        }

        private func enclosingParagraphBlockRange(in nsString: NSString, around selection: NSRange) -> NSRange {
            let length = nsString.length
            guard length > 0 else { return NSRange(location: 0, length: 0) }
            let clampedLoc = max(0, min(selection.location, length))
            let searchBefore = NSRange(location: 0, length: clampedLoc)
            let prevBreak = nsString.range(of: "\n\n", options: .backwards, range: searchBefore)
            var blockStart = prevBreak.location == NSNotFound ? 0 : prevBreak.location + prevBreak.length

            let selEnd = min(length, clampedLoc + selection.length)
            let searchAfter = NSRange(location: selEnd, length: max(0, length - selEnd))
            let nextBreak = nsString.range(of: "\n\n", options: [], range: searchAfter)
            var blockEnd = nextBreak.location == NSNotFound ? length : nextBreak.location

            let windowStart = max(0, blockStart - 16_384)
            let windowEnd = min(length, blockEnd + 16_384)
            let windowRange = NSRange(location: windowStart, length: max(0, windowEnd - windowStart))
            let windowText = nsString.substring(with: windowRange)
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
    }
}

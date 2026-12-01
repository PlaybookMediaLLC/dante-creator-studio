import SwiftUI
import UIKit

/// A plain-text script editor that presents balanced bracket cues with the
/// same visual treatment as the macOS editor. Styling lives only in the text
/// view; the bound value remains an ordinary `String`.
struct BracketHighlightingTextEditor: UIViewRepresentable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @Binding var text: String
    @Binding var isFocused: Bool
    var playbackHighlightRange: NSRange? = nil
    let accessibilityLabel: String
    let accessibilityIdentifier: String

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        // Opt in to TextKit 1 at creation time. The editor updates attributes
        // in place, and this avoids a runtime compatibility-mode transition.
        let textView = UITextView(usingTextLayoutManager: false)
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
        context.coordinator.update(textView, force: true)
        return textView
    }

    func updateUIView(_ textView: UITextView, context: Context) {
        context.coordinator.parent = self
        textView.accessibilityLabel = accessibilityLabel
        textView.accessibilityIdentifier = accessibilityIdentifier
        context.coordinator.update(textView, force: false)
    }

    static func dismantleUIView(_ textView: UITextView, coordinator: Coordinator) {
        textView.resignFirstResponder()
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: BracketHighlightingTextEditor

        private var isApplyingHighlighting = false
        private var lastStyleSignature = ""
        private var appliedPlaybackRange: NSRange?
        private var playbackOverlayViews: [UIView] = []

        init(parent: BracketHighlightingTextEditor) {
            self.parent = parent
        }

        func update(_ textView: UITextView, force: Bool) {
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

            // Never replace or restyle the storage while an input method owns
            // marked text. Doing so can discard an unfinished composition.
            if textView.markedTextRange == nil {
                if force || textView.text != parent.text {
                    replaceText(
                        in: textView,
                        with: parent.text,
                        font: font
                    )
                } else if lastStyleSignature != styleSignature {
                    applyHighlighting(to: textView, font: font)
                }
                lastStyleSignature = styleSignature
            }

            applyPlaybackTemporaryHighlight(to: textView, range: parent.playbackHighlightRange)
            updateFocus(of: textView)
        }

        func textViewDidChange(_ textView: UITextView) {
            guard !isApplyingHighlighting else { return }
            appliedPlaybackRange = nil
            let newText = textView.text ?? ""
            if parent.text != newText {
                parent.text = newText
            }

            // Attribute mutations during a marked-text composition can break
            // multilingual keyboards. The final delegate callback after the
            // composition is committed applies the cue treatment instead.
            guard textView.markedTextRange == nil else { return }
            applyHighlighting(
                to: textView,
                font: UIFont.preferredFont(
                    forTextStyle: .body,
                    compatibleWith: textView.traitCollection
                )
            )
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if !parent.isFocused {
                parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if parent.isFocused {
                parent.isFocused = false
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

        /// Renders non-mutating Table-Read playback highlight overlays on UIKit using `selectionRects(for:)`
        /// without touching `textStorage` or `selectedRange` (IME- and VoiceOver-safe, `#96`).
        private func applyPlaybackTemporaryHighlight(to textView: UITextView, range: NSRange?) {
            let storageLen = textView.textStorage.length

            let sanitizedRange: NSRange?
            if let range, range.location >= 0, range.length > 0, range.location + range.length <= storageLen {
                sanitizedRange = range
            } else {
                sanitizedRange = nil
            }

            if sanitizedRange == appliedPlaybackRange {
                return
            }

            for overlay in playbackOverlayViews {
                overlay.removeFromSuperview()
            }
            playbackOverlayViews.removeAll()
            appliedPlaybackRange = nil

            guard let activeRange = sanitizedRange,
                  let startPos = textView.position(from: textView.beginningOfDocument, offset: activeRange.location),
                  let endPos = textView.position(from: startPos, offset: activeRange.length),
                  let textRange = textView.textRange(from: startPos, to: endPos) else {
                return
            }

            let rects = textView.selectionRects(for: textRange)
                .map(\.rect)
                .filter { $0.width > 0 && $0.height > 0 }

            for rect in rects {
                let highlight = UIView(frame: rect.insetBy(dx: -2, dy: -1))
                highlight.backgroundColor = UIColor.tintColor.withAlphaComponent(0.22)
                highlight.layer.cornerRadius = 4
                highlight.isUserInteractionEnabled = false
                highlight.isAccessibilityElement = false

                let underline = UIView(frame: CGRect(x: 0, y: highlight.bounds.height - 2, width: highlight.bounds.width, height: 2))
                underline.backgroundColor = UIColor.tintColor
                underline.autoresizingMask = [.flexibleWidth, .flexibleTopMargin]
                highlight.addSubview(underline)

                textView.insertSubview(highlight, at: 0)
                playbackOverlayViews.append(highlight)
            }
            appliedPlaybackRange = activeRange

            if UIAccessibility.isReduceMotionEnabled {
                UIView.performWithoutAnimation {
                    textView.scrollRangeToVisible(activeRange)
                }
            } else {
                textView.scrollRangeToVisible(activeRange)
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
            font: UIFont
        ) {
            let previousSelection = textView.selectedRange
            let previousOffset = textView.contentOffset

            isApplyingHighlighting = true
            textView.attributedText = NSAttributedString(string: text)
            isApplyingHighlighting = false
            applyHighlighting(to: textView, font: font)

            let utf16Length = textView.textStorage.length
            textView.selectedRange = NSRange(
                location: min(previousSelection.location, utf16Length),
                length: min(
                    previousSelection.length,
                    max(0, utf16Length - min(previousSelection.location, utf16Length))
                )
            )
            textView.layoutIfNeeded()
            let maxOffsetY = max(
                -textView.adjustedContentInset.top,
                textView.contentSize.height - textView.bounds.height + textView.adjustedContentInset.bottom
            )
            let clampedY = min(max(previousOffset.y, -textView.adjustedContentInset.top), maxOffsetY)
            textView.setContentOffset(CGPoint(x: previousOffset.x, y: clampedY), animated: false)
        }

        private func applyHighlighting(to textView: UITextView, font: UIFont) {
            guard textView.markedTextRange == nil else { return }
            let textStorage = textView.textStorage
            let selectedRange = textView.selectedRange
            let contentOffset = textView.contentOffset

            let direction = PromptTextDirection.inferred(from: textStorage.string)
            let paragraphStyle = NSMutableParagraphStyle()
            paragraphStyle.baseWritingDirection = (direction == .rightToLeft) ? .rightToLeft : .leftToRight
            let defaultAttributes: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: UIColor.label,
                .paragraphStyle: paragraphStyle
            ]

            isApplyingHighlighting = true
            BracketCueTextStyling.apply(to: textStorage, font: font, paragraphStyle: paragraphStyle)
            textView.typingAttributes = defaultAttributes
            textView.selectedRange = selectedRange
            textView.setContentOffset(contentOffset, animated: false)
            isApplyingHighlighting = false
        }
    }
}

enum BracketCueTextStyling {
    static func ranges(in text: String) -> [NSRange] {
        StageCueParser.parse(text).map(\.rawUTF16Range)
    }

    static func apply(
        to text: NSMutableAttributedString,
        font: UIFont,
        paragraphStyle: NSParagraphStyle? = nil
    ) {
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
        // Non-italic high-contrast pill tint compatible with OpenDyslexic3-Regular.ttf (#97)
        var cueAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.secondaryLabel,
            .backgroundColor: UIColor.secondaryLabel.withAlphaComponent(0.12)
        ]
        if let paragraphStyle {
            cueAttributes[.paragraphStyle] = paragraphStyle
        }
        let delimiterAttributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: UIColor.tertiaryLabel
        ]
        let emphasisAttributes: [NSAttributedString.Key: Any] = [
            .font: boldFont
        ]
        let headingContentAttributes: [NSAttributedString.Key: Any] = [
            .font: boldFont,
            .foregroundColor: UIColor.systemBlue
        ]

        let rawString = text.string
        let totalLength = text.length

        text.beginEditing()
        text.setAttributes(
            defaultAttributes,
            range: NSRange(location: 0, length: totalLength)
        )
        for token in PromptMarkupParser.editorHighlightTokens(in: rawString) {
            guard token.nsRange.location >= 0,
                  NSMaxRange(token.nsRange) <= totalLength else { continue }
            switch token.kind {
            case .emphasisDelimiter, .headingPrefix:
                text.addAttributes(delimiterAttributes, range: token.nsRange)
            case .emphasisContent:
                text.addAttributes(emphasisAttributes, range: token.nsRange)
            case .headingContent:
                text.addAttributes(headingContentAttributes, range: token.nsRange)
            }
        }
        for range in ranges(in: rawString) {
            guard range.location >= 0, NSMaxRange(range) <= totalLength else { continue }
            text.addAttributes(cueAttributes, range: range)
        }
        text.endEditing()
    }
}

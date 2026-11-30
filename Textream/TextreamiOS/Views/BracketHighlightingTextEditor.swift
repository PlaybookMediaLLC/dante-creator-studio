import SwiftUI
import UIKit

/// A plain-text script editor that presents balanced bracket cues with the
/// same visual treatment as the macOS editor. Styling lives only in the text
/// view; the bound value remains an ordinary `String`.
struct BracketHighlightingTextEditor: UIViewRepresentable {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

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
                String(textView.traitCollection.userInterfaceStyle.rawValue)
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

        private func applyPlaybackTemporaryHighlight(to textView: UITextView, range: NSRange?) {
            let layoutManager = textView.layoutManager
            let storageLen = textView.textStorage.length

            if let prev = appliedPlaybackRange, prev.location < storageLen {
                let clampedPrev = NSRange(
                    location: prev.location,
                    length: min(prev.length, storageLen - prev.location)
                )
                if clampedPrev.length > 0 {
                    layoutManager.removeTemporaryAttribute(.backgroundColor, forCharacterRange: clampedPrev)
                    layoutManager.removeTemporaryAttribute(.underlineStyle, forCharacterRange: clampedPrev)
                    layoutManager.removeTemporaryAttribute(.underlineColor, forCharacterRange: clampedPrev)
                }
            }
            appliedPlaybackRange = nil

            guard let range,
                  range.location >= 0,
                  range.length > 0,
                  range.location + range.length <= storageLen else {
                return
            }

            let attrs: [NSAttributedString.Key: Any] = [
                .backgroundColor: UIColor.tintColor.withAlphaComponent(0.24),
                .underlineStyle: NSUnderlineStyle.thick.rawValue,
                .underlineColor: UIColor.tintColor,
            ]
            layoutManager.addTemporaryAttributes(attrs, forCharacterRange: range)
            appliedPlaybackRange = range

            if !parent.reduceMotion {
                textView.scrollRangeToVisible(range)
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
            textView.setContentOffset(previousOffset, animated: false)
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
    private static let pattern = try! NSRegularExpression(
        pattern: "\\[[^\\]]+\\]",
        options: []
    )

    static func ranges(in text: String) -> [NSRange] {
        // NSRegularExpression ranges are UTF-16 based. NSString length keeps
        // cues aligned even when emoji or composed characters precede them.
        pattern.matches(
            in: text,
            options: [],
            range: NSRange(location: 0, length: (text as NSString).length)
        ).map(\.range)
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
        // Non-italic high-contrast pill tint compatible with OpenDyslexic3-Regular.ttf (#97)
        var cueAttributes: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: UIColor.secondaryLabel,
            .backgroundColor: UIColor.secondaryLabel.withAlphaComponent(0.12)
        ]
        if let paragraphStyle {
            cueAttributes[.paragraphStyle] = paragraphStyle
        }

        text.beginEditing()
        text.setAttributes(
            defaultAttributes,
            range: NSRange(location: 0, length: text.length)
        )
        for range in ranges(in: text.string) {
            text.addAttributes(cueAttributes, range: range)
        }
        text.endEditing()
    }
}

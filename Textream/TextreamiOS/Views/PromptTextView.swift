import Foundation
import SwiftUI
import UIKit

struct PromptScrollAnimation: Equatable {
    let startOffset: CGFloat
    let targetOffset: CGFloat
    let startTime: CFTimeInterval
    let duration: CFTimeInterval

    func offset(at timestamp: CFTimeInterval) -> CGFloat {
        guard duration > 0 else { return targetOffset }
        let linearProgress = max(0, min(1, (timestamp - startTime) / duration))
        // Cubic ease-out keeps recognition updates responsive while removing
        // the visible line-to-line snap.
        let easedProgress = 1 - pow(1 - linearProgress, 3)
        return startOffset + (targetOffset - startOffset) * CGFloat(easedProgress)
    }

    func isComplete(at timestamp: CFTimeInterval) -> Bool {
        timestamp >= startTime + duration
    }

    func retargeted(
        to newTarget: CGFloat,
        at timestamp: CFTimeInterval,
        duration newDuration: CFTimeInterval
    ) -> PromptScrollAnimation {
        PromptScrollAnimation(
            startOffset: offset(at: timestamp),
            targetOffset: newTarget,
            startTime: timestamp,
            duration: newDuration
        )
    }

    static func shouldAnimate(requested: Bool, reduceMotion: Bool) -> Bool {
        requested && !reduceMotion
    }

    static func duration(forDistance distance: CGFloat) -> CFTimeInterval {
        min(0.45, max(0.24, CFTimeInterval(abs(distance) / 900)))
    }
}

struct PromptScrollRequest: Equatable {
    let wordProgress: Double
    let animated: Bool

    static func resolve(
        prompt: PromptScript,
        highlightedCharacterCount: Int,
        continuousWordProgress: Double?,
        force: Bool
    ) -> PromptScrollRequest {
        if let continuousWordProgress {
            return PromptScrollRequest(
                wordProgress: continuousWordProgress,
                animated: false
            )
        }
        return PromptScrollRequest(
            wordProgress: prompt.wordProgress(
                forCharacterOffset: highlightedCharacterCount
            ),
            animated: !force
        )
    }
}

struct PromptReadingAnchorLayout {
    static let overlayGap: CGFloat = 12

    static func effectiveAnchorY(
        viewportHeight: CGFloat,
        lineHeight: CGFloat,
        position: PromptReadingPosition,
        topOverlayClearance: CGFloat,
        bottomOverlayClearance: CGFloat,
        rubyTopClearance: CGFloat = 0
    ) -> CGFloat {
        let safeViewportHeight = max(0, viewportHeight)
        let halfLineHeight = max(0, lineHeight * 0.5)
        let minimumLineCenter = min(halfLineHeight, safeViewportHeight * 0.5)
        let maximumLineCenter = max(minimumLineCenter, safeViewportHeight - minimumLineCenter)
        let lowerBound = max(
            minimumLineCenter,
            max(0, topOverlayClearance) + max(0, rubyTopClearance) + overlayGap + halfLineHeight
        )
        let upperBound = min(
            maximumLineCenter,
            safeViewportHeight
                - max(0, bottomOverlayClearance)
                - overlayGap
                - halfLineHeight
        )

        guard lowerBound <= upperBound else {
            // Very short landscape windows or large accessibility controls can
            // consume the usable stage. Keep the anchor finite and centered
            // between the remaining physical edges until the layout expands.
            return min(
                maximumLineCenter,
                max(minimumLineCenter, (lowerBound + upperBound) * 0.5)
            )
        }

        let desiredAnchor: CGFloat = switch position {
        case .nearCamera: lowerBound
        case .center: safeViewportHeight * 0.5
        }
        return min(upperBound, max(lowerBound, desiredAnchor))
    }
}

nonisolated enum PromptStageTapDecision: Equatable, Sendable {
    case jumpToWord(Int)
    case cameraTapToFocus
    case none
}

nonisolated enum PromptStageTapRouter {
    static let horizontalLineHitPadding: CGFloat = 16
    static let verticalLineHitPadding: CGFloat = 10

    static func routeTap(
        containerPoint: CGPoint,
        lineUsedRect: CGRect?,
        hasVisibleText: Bool,
        resolvedWordOffset: Int?,
        isDecelerating: Bool,
        allowsCameraFocusGestures: Bool
    ) -> PromptStageTapDecision {
        guard !isDecelerating else { return .none }
        if allowsCameraFocusGestures {
            if hasVisibleText,
               let lineUsedRect,
               let resolvedWordOffset,
               lineUsedRect.insetBy(
                   dx: -horizontalLineHitPadding,
                   dy: -verticalLineHitPadding
               ).contains(containerPoint) {
                return .jumpToWord(resolvedWordOffset)
            }
            return .cameraTapToFocus
        }
        if let resolvedWordOffset {
            return .jumpToWord(resolvedWordOffset)
        }
        return .none
    }
}

struct PromptTextView: UIViewRepresentable {
    let prompt: PromptScript
    let highlightedCharacterCount: Int
    let font: UIFont
    let textColor: UIColor
    let cueColor: UIColor
    let cueUnreadOpacity: Double
    let cueReadOpacity: Double
    let wordTracking: Bool
    let continuousWordProgress: Double?
    let allowsHorizontalSpeedAdjustment: Bool
    let readingPosition: PromptReadingPosition
    let topOverlayClearance: CGFloat
    let bottomOverlayClearance: CGFloat
    let horizontalTextInsets: UIEdgeInsets
    var lineSpacingOverride: CGFloat? = nil
    var paragraphSpacingOverride: CGFloat? = nil
    var centerText: Bool = false
    let onWordTap: (Int) -> Void
    let onManualScrollBegan: () -> Void
    let onManualScrollEnded: (Int) -> Void
    let onSpeedAdjustmentBegan: () -> Void
    let onSpeedAdjustmentChanged: (CGFloat, CGFloat) -> Void
    let onSpeedAdjustmentEnded: () -> Void
    var emphasizedFont: UIFont? = nil
    var emphasisColor: UIColor? = nil
    var isDyslexiaFont: Bool = false
    var lineSpacingMultiplier: Double = ReadingErgonomicsBounds.defaultLineSpacing
    var allowsCameraFocusGestures: Bool = false
    var onCameraFocusWindowTap: ((CGPoint) -> Void)? = nil
    var onCameraFocusLockWindowLongPress: ((CGPoint) -> Void)? = nil
    var phoneticHints: [Int: String] = [:]
    var phoneticHintsRevision: Int = 0
    var isCameraBackdrop: Bool = false

    static func resolvedLineSpacing(
        lineSpacingOverride: CGFloat?,
        lineSpacingMultiplier: Double,
        fontPointSize: CGFloat,
        hasPhoneticHints: Bool
    ) -> CGFloat {
        let resolvedBase = lineSpacingOverride.flatMap { $0.isFinite ? max(0, $0) : nil }
            ?? ReadingErgonomicsLayout.iOSLineSpacing(
                fontPointSize: fontPointSize,
                multiplier: lineSpacingMultiplier
            )
        let rubyFloor: CGFloat = hasPhoneticHints
            ? PhoneticHintTypography.headroom(forBodyPointSize: fontPointSize)
            : 0
        return max(resolvedBase, rubyFloor)
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeUIView(context: Context) -> PromptUITextView {
        // This view intentionally uses NSLayoutManager APIs for exact glyph
        // positions. Opt in to TextKit 1 at creation time instead of making a
        // TextKit 2 text view fall back to compatibility mode at runtime.
        let textView = PromptUITextView.makeTextKit1()
        textView.delegate = context.coordinator
        textView.isEditable = false
        textView.isSelectable = false
        textView.isScrollEnabled = true
        textView.showsVerticalScrollIndicator = false
        textView.showsHorizontalScrollIndicator = false
        textView.backgroundColor = .clear
        textView.textContainer.lineFragmentPadding = 0
        textView.contentInsetAdjustmentBehavior = .never
        textView.alwaysBounceVertical = true
        textView.decelerationRate = .fast
        textView.isDirectionalLockEnabled = true
        textView.baseLineHeight = font.lineHeight
        textView.readingPosition = readingPosition
        textView.topOverlayClearance = topOverlayClearance
        textView.bottomOverlayClearance = bottomOverlayClearance
        textView.horizontalTextInsets = horizontalTextInsets
        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.didTap(_:)))
        tap.cancelsTouchesInView = false
        textView.addGestureRecognizer(tap)
        context.coordinator.installCameraFocusLongPress(on: textView, tapGesture: tap)
        context.coordinator.installSpeedAdjustmentGesture(on: textView)
        context.coordinator.update(textView: textView, force: true)
        return textView
    }

    func updateUIView(_ textView: PromptUITextView, context: Context) {
        context.coordinator.parent = self
        textView.baseLineHeight = font.lineHeight
        textView.readingPosition = readingPosition
        textView.topOverlayClearance = topOverlayClearance
        textView.bottomOverlayClearance = bottomOverlayClearance
        textView.horizontalTextInsets = horizontalTextInsets
        context.coordinator.update(textView: textView, force: false)
    }

    final class Coordinator: NSObject, UITextViewDelegate, UIGestureRecognizerDelegate {
        var parent: PromptTextView
        private var lastPrompt: PromptScript?
        private var lastProgress = -1
        private var lastContinuousProgress: Double?
        private var lastStyleSignature = ""
        private var lastReadingPosition: PromptReadingPosition?
        private var lastTopOverlayClearance: CGFloat = -1
        private var lastBottomOverlayClearance: CGFloat = -1
        private var lastHorizontalTextInsets: UIEdgeInsets?
        private var lastViewportSize: CGSize?
        private var isDragging = false
        private weak var speedAdjustmentGesture: UIPanGestureRecognizer?
        private weak var focusLockLongPress: UILongPressGestureRecognizer?

        init(parent: PromptTextView) {
            self.parent = parent
        }

        func update(textView: PromptUITextView, force: Bool) {
            let resolvedEmphasisColor = parent.emphasisColor ?? parent.textColor
            let resolvedEmphasizedFont = parent.emphasizedFont ?? parent.font
            let signature = [
                parent.font.fontName,
                String(describing: parent.font.pointSize),
                resolvedEmphasizedFont.fontName,
                parent.textColor.description,
                resolvedEmphasisColor.description,
                parent.cueColor.description,
                String(parent.cueUnreadOpacity),
                String(parent.cueReadOpacity),
                String(parent.wordTracking),
                String(parent.isDyslexiaFont),
                String(format: "%.3f", parent.lineSpacingMultiplier),
                parent.lineSpacingOverride.map { String(format: "%.2f", $0) } ?? "d",
                parent.paragraphSpacingOverride.map { String(format: "%.2f", $0) } ?? "d",
                String(parent.centerText),
                String(!parent.phoneticHints.isEmpty),
                String(UIAccessibility.isDarkerSystemColorsEnabled)
            ].joined(separator: "|")
            let promptChanged = lastPrompt != parent.prompt
            let textChanged = lastPrompt?.text != parent.prompt.text
            let progressChanged = lastProgress != parent.highlightedCharacterCount
                || lastContinuousProgress != parent.continuousWordProgress
            let viewportGeometryChanged = lastReadingPosition != parent.readingPosition
                || abs(lastTopOverlayClearance - parent.topOverlayClearance) > 0.5
                || abs(lastBottomOverlayClearance - parent.bottomOverlayClearance) > 0.5
                || Self.insetsDiffer(lastHorizontalTextInsets, parent.horizontalTextInsets)
                || Self.sizesDiffer(lastViewportSize, textView.bounds.size)
            let needsTextUpdate = force
                || promptChanged
                || lastStyleSignature != signature

            if needsTextUpdate {
                let previousOffset = textView.contentOffset
                textView.lockedBlockNSRanges = parent.prompt.lockedBlockNSRanges
                textView.lockedStyleFontSize = parent.font.pointSize
                textView.lockedStyleIsRTL = (parent.prompt.direction == .rightToLeft)
                textView.attributedText = makeAttributedString(availableWidth: max(240, textView.bounds.width))
                textView.invalidateScrollGeometry()
                if (!force && !textChanged) || isDragging {
                    textView.contentOffset = previousOffset
                }
                lastPrompt = parent.prompt
                lastStyleSignature = signature
            } else if parent.wordTracking, progressChanged {
                // Speech recognition can publish several partial results per
                // second. Updating the existing text storage preserves the
                // viewport and any in-flight scroll animation; assigning a new
                // attributedText here resets UITextView's scroll position.
                textView.textStorage.beginEditing()
                applyProgressColors(to: textView.textStorage)
                textView.textStorage.endEditing()
            }

            textView.syncPhoneticHints(
                prompt: parent.prompt,
                hints: parent.phoneticHints,
                revision: parent.phoneticHintsRevision,
                bodyFontPointSize: parent.font.pointSize,
                isCameraBackdrop: parent.isCameraBackdrop
            )
            let activeWordID: Int? = parent.wordTracking && parent.highlightedCharacterCount > 0
                ? parent.prompt.activeWord(atCharacterOffset: parent.highlightedCharacterCount)?.id
                : nil
            textView.updatePhoneticHintProgress(
                highlightedCharacterCount: parent.highlightedCharacterCount,
                wordTracking: parent.wordTracking,
                activeWordID: activeWordID
            )

            lastProgress = parent.highlightedCharacterCount
            lastContinuousProgress = parent.continuousWordProgress
            lastReadingPosition = parent.readingPosition
            lastTopOverlayClearance = parent.topOverlayClearance
            lastBottomOverlayClearance = parent.bottomOverlayClearance
            lastHorizontalTextInsets = parent.horizontalTextInsets
            lastViewportSize = textView.bounds.size

            guard !isDragging,
                  force || progressChanged || needsTextUpdate || viewportGeometryChanged else { return }
            let forceJump = force || viewportGeometryChanged || needsTextUpdate
            DispatchQueue.main.async { [weak textView, weak self] in
                guard let textView, let self, !self.isDragging else { return }
                textView.layoutIfNeeded()
                let request = PromptScrollRequest.resolve(
                    prompt: self.parent.prompt,
                    highlightedCharacterCount: self.parent.highlightedCharacterCount,
                    continuousWordProgress: self.parent.continuousWordProgress,
                    force: forceJump
                )
                if self.parent.wordTracking,
                   self.parent.readingPosition == .nearCamera {
                    textView.scrollLastSpokenLine(
                        toCharacterOffset: self.parent.highlightedCharacterCount,
                        in: self.parent.prompt,
                        animated: request.animated
                    )
                } else {
                    textView.scroll(
                        toWordProgress: request.wordProgress,
                        in: self.parent.prompt,
                        // On creation, place restored progress immediately.
                        // Subsequent Follow updates glide from the current
                        // presentation position to the newest recognized word.
                        animated: request.animated
                    )
                }
            }
        }

        @objc func didTap(_ recognizer: UITapGestureRecognizer) {
            guard let textView = recognizer.view as? PromptUITextView else { return }
            let location = recognizer.location(in: textView)
            let decision = textView.tapTarget(
                at: location,
                in: parent.prompt,
                allowsCameraFocusGestures: parent.allowsCameraFocusGestures
            )
            switch decision {
            case .jumpToWord(let offset):
                parent.onWordTap(offset)
            case .cameraTapToFocus:
                guard let window = textView.window else { return }
                let windowPoint = recognizer.location(in: window)
                let generator = UIImpactFeedbackGenerator(style: .light)
                generator.impactOccurred()
                parent.onCameraFocusWindowTap?(windowPoint)
            case .none:
                break
            }
        }

        func installCameraFocusLongPress(
            on textView: PromptUITextView,
            tapGesture: UITapGestureRecognizer
        ) {
            guard focusLockLongPress == nil else { return }
            let longPress = UILongPressGestureRecognizer(
                target: self,
                action: #selector(didLongPressForCameraFocusLock(_:))
            )
            longPress.minimumPressDuration = 0.5
            longPress.allowableMovement = 12
            longPress.cancelsTouchesInView = true
            longPress.delegate = self
            textView.addGestureRecognizer(longPress)
            // Long press fails immediately on short taps (0 ms tap latency)
            // and guarantees lifting a finger after AE/AF lock never fires a trailing tap.
            tapGesture.require(toFail: longPress)
            focusLockLongPress = longPress
        }

        @objc private func didLongPressForCameraFocusLock(_ recognizer: UILongPressGestureRecognizer) {
            guard recognizer.state == .began,
                  parent.allowsCameraFocusGestures,
                  let textView = recognizer.view as? PromptUITextView,
                  let window = textView.window else { return }
            let windowPoint = recognizer.location(in: window)
            let generator = UIImpactFeedbackGenerator(style: .medium)
            generator.impactOccurred()
            parent.onCameraFocusLockWindowLongPress?(windowPoint)
        }

        func installSpeedAdjustmentGesture(on textView: PromptUITextView) {
            guard speedAdjustmentGesture == nil else { return }
            let gesture = UIPanGestureRecognizer(
                target: self,
                action: #selector(didSwipeToAdjustSpeed(_:))
            )
            gesture.maximumNumberOfTouches = 1
            gesture.cancelsTouchesInView = false
            gesture.delegate = self
            textView.addGestureRecognizer(gesture)

            // Give the horizontal recognizer first refusal. It fails
            // immediately for vertical movement, allowing UITextView's normal
            // vertical pan to proceed without both gestures changing state.
            textView.panGestureRecognizer.require(toFail: gesture)
            speedAdjustmentGesture = gesture
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldReceive touch: UITouch
        ) -> Bool {
            if gestureRecognizer === focusLockLongPress {
                guard parent.allowsCameraFocusGestures,
                      let textView = gestureRecognizer.view as? PromptUITextView,
                      !isDragging,
                      !textView.isDragging,
                      !textView.isDecelerating else { return false }
                let decision = textView.tapTarget(
                    at: touch.location(in: textView),
                    in: parent.prompt,
                    allowsCameraFocusGestures: true
                )
                return decision == .cameraTapToFocus
            }
            return true
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            if gestureRecognizer === focusLockLongPress {
                guard parent.allowsCameraFocusGestures,
                      let textView = gestureRecognizer.view as? PromptUITextView,
                      !isDragging,
                      !textView.isDragging,
                      !textView.isDecelerating else { return false }
                return true
            }
            guard gestureRecognizer === speedAdjustmentGesture,
                  let pan = gestureRecognizer as? UIPanGestureRecognizer,
                  parent.allowsHorizontalSpeedAdjustment else { return false }
            let velocity = pan.velocity(in: pan.view)
            let translation = pan.translation(in: pan.view)
            let accepted = PromptScrollSpeedAdjustment.isHorizontalSwipe(
                velocity: velocity,
                translation: translation
            )
            return accepted
        }

        @objc private func didSwipeToAdjustSpeed(_ gesture: UIPanGestureRecognizer) {
            guard let view = gesture.view else { return }
            switch gesture.state {
            case .began:
                parent.onSpeedAdjustmentBegan()
            case .changed:
                parent.onSpeedAdjustmentChanged(
                    gesture.translation(in: view).x,
                    view.bounds.width
                )
            case .ended, .cancelled, .failed:
                parent.onSpeedAdjustmentEnded()
            case .possible:
                break
            @unknown default:
                parent.onSpeedAdjustmentEnded()
            }
        }

        func scrollViewWillBeginDragging(_ scrollView: UIScrollView) {
            (scrollView as? PromptUITextView)?.cancelProgrammaticScrollAnimation()
            isDragging = true
            parent.onManualScrollBegan()
        }

        func scrollViewDidEndDragging(_ scrollView: UIScrollView, willDecelerate decelerate: Bool) {
            if !decelerate { finishDragging(scrollView) }
        }

        func scrollViewDidEndDecelerating(_ scrollView: UIScrollView) {
            finishDragging(scrollView)
        }

        private func finishDragging(_ scrollView: UIScrollView) {
            guard let textView = scrollView as? PromptUITextView else { return }
            isDragging = false
            parent.onManualScrollEnded(textView.characterOffsetAtAnchor(in: parent.prompt))
        }

        private static func insetsDiffer(
            _ previous: UIEdgeInsets?,
            _ current: UIEdgeInsets
        ) -> Bool {
            guard let previous else { return true }
            return abs(previous.left - current.left) > 0.5
                || abs(previous.right - current.right) > 0.5
        }

        private static func sizesDiffer(_ previous: CGSize?, _ current: CGSize) -> Bool {
            guard let previous else { return true }
            return abs(previous.width - current.width) > 0.5
                || abs(previous.height - current.height) > 0.5
        }

        static func buildLockedDisplayText(for prompt: PromptScript) -> String {
            guard !prompt.lockedBlockNSRanges.isEmpty else { return prompt.text }
            let mutable = NSMutableString(string: prompt.text)
            let totalLen = mutable.length
            for nsRange in prompt.lockedBlockNSRanges {
                let start = nsRange.location
                let end = NSMaxRange(nsRange)
                if start > 0 && start <= totalLen && mutable.character(at: start - 1) == 0x20 {
                    mutable.replaceCharacters(in: NSRange(location: start - 1, length: 1), with: "\n")
                }
                if end >= 0 && end < totalLen && mutable.character(at: end) == 0x20 {
                    mutable.replaceCharacters(in: NSRange(location: end, length: 1), with: "\n")
                }
            }
            return mutable as String
        }

        private func makeAttributedString(availableWidth: CGFloat = 320) -> NSAttributedString {
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = parent.centerText ? .center : .natural
            paragraph.baseWritingDirection = parent.prompt.direction == .rightToLeft
                ? .rightToLeft
                : .leftToRight
            paragraph.lineSpacing = PromptTextView.resolvedLineSpacing(
                lineSpacingOverride: parent.lineSpacingOverride,
                lineSpacingMultiplier: parent.lineSpacingMultiplier,
                fontPointSize: parent.font.pointSize,
                hasPhoneticHints: !parent.phoneticHints.isEmpty
            )
            paragraph.paragraphSpacing = parent.paragraphSpacingOverride.flatMap { $0.isFinite ? max(0, $0) : nil }
                ?? (parent.font.pointSize * 0.22)
            paragraph.hyphenationFactor = 0

            let displayString = Self.buildLockedDisplayText(for: parent.prompt)
            let result = NSMutableAttributedString(
                string: displayString,
                attributes: [
                    .font: parent.font,
                    .foregroundColor: parent.textColor.withAlphaComponent(parent.wordTracking ? 1 : 0.94),
                    .paragraphStyle: paragraph,
                    .kern: parent.font.pointSize * 0.008
                ]
            )

            // Apply paragraph spacing and rail indentation for [LOCKED: ...] verbatim blocks
            if !parent.prompt.lockedBlockNSRanges.isEmpty {
                let lockedTokens = DanteLockedBlockStyle.overlay(
                    fontSize: parent.font.pointSize,
                    containerWidth: max(200, availableWidth),
                    isDarkSurface: true,
                    isTranslucentSurface: true,
                    increaseContrast: UIAccessibility.isDarkerSystemColorsEnabled
                )
                let lockedParagraph = (paragraph.mutableCopy() as? NSMutableParagraphStyle) ?? NSMutableParagraphStyle()
                lockedParagraph.paragraphSpacingBefore = lockedTokens.headerHeight + 6
                lockedParagraph.paragraphSpacing = max(paragraph.paragraphSpacing, 12)
                lockedParagraph.firstLineHeadIndent = lockedTokens.railWidth + 12
                lockedParagraph.headIndent = lockedTokens.railWidth + 12
                lockedParagraph.tailIndent = -10

                for lockedRange in parent.prompt.lockedBlockNSRanges {
                    guard lockedRange.location >= 0,
                          NSMaxRange(lockedRange) <= result.length else { continue }
                    result.addAttribute(.paragraphStyle, value: lockedParagraph, range: lockedRange)
                }
            }

            // Apply **bold** vocal emphasis fonts
            let boldFont = parent.emphasizedFont ?? parent.font
            for emphasisRange in parent.prompt.emphasisNSRanges {
                guard emphasisRange.location >= 0,
                      NSMaxRange(emphasisRange) <= result.length else { continue }
                var attrs: [NSAttributedString.Key: Any] = [.font: boldFont]
                if parent.isDyslexiaFont {
                    attrs[.strokeWidth] = -3.0
                }
                result.addAttributes(attrs, range: emphasisRange)
            }

            // Apply italic styling to non-heading bracket cues
            let italicDescriptor = parent.font.fontDescriptor.withSymbolicTraits(.traitItalic)
            let italicFont = italicDescriptor.map {
                UIFont(descriptor: $0, size: parent.font.pointSize)
            } ?? parent.font
            for cueRange in parent.prompt.annotationStyleNSRanges {
                guard cueRange.location >= 0,
                      NSMaxRange(cueRange) <= result.length else { continue }
                var attributes: [NSAttributedString.Key: Any] = [.font: italicFont]
                if italicDescriptor == nil {
                    // Some bundled faces do not publish a dedicated italic
                    // trait. Match SwiftUI/macOS's synthetic italic fallback
                    // without shrinking the cue text.
                    attributes[.obliqueness] = 0.12
                }
                result.addAttributes(attributes, range: cueRange)
            }

            // Apply subtle structural styling to inline # Chapter Headings using precomputed UTF-16 NSRanges
            let headingFont = UIFont.systemFont(
                ofSize: max(18, parent.font.pointSize * 0.78),
                weight: .bold
            )
            for nsRange in parent.prompt.chapterHeadingNSRanges {
                guard nsRange.location >= 0,
                      NSMaxRange(nsRange) <= result.length else { continue }
                result.addAttributes(
                    [
                        .font: headingFont,
                        .kern: parent.font.pointSize * 0.04
                    ],
                    range: nsRange
                )
            }

            applyProgressColors(to: result)
            return result
        }

        private func applyProgressColors(to result: NSMutableAttributedString) {
            let fullRange = NSRange(location: 0, length: result.length)
            result.addAttribute(
                .foregroundColor,
                value: parent.textColor.withAlphaComponent(parent.wordTracking ? 1 : 0.94),
                range: fullRange
            )
            result.removeAttribute(.underlineStyle, range: fullRange)
            result.removeAttribute(.underlineColor, range: fullRange)

            let readNSRange = parent.wordTracking && parent.highlightedCharacterCount > 0
                ? parent.prompt.nsRange(upToCharacterOffset: parent.highlightedCharacterCount)
                : NSRange(location: 0, length: 0)
            let activeWord = parent.wordTracking && parent.highlightedCharacterCount > 0
                ? parent.prompt.activeWord(atCharacterOffset: parent.highlightedCharacterCount)
                : nil
            let activeNSRange: NSRange? = activeWord.flatMap { word in
                word.isAnnotation ? nil : parent.prompt.nsRange(forCharacterRange: word.characterRange)
            }

            if readNSRange.length > 0 {
                let readAlpha: CGFloat = UIAccessibility.isDarkerSystemColorsEnabled ? 0.60 : 0.45
                result.addAttribute(
                    .foregroundColor,
                    value: parent.textColor.withAlphaComponent(readAlpha),
                    range: readNSRange
                )
                if let activeNSRange {
                    result.addAttributes(
                        [
                            .foregroundColor: parent.textColor.withAlphaComponent(0.7),
                            .underlineStyle: NSUnderlineStyle.single.rawValue,
                            .underlineColor: parent.textColor.withAlphaComponent(0.6)
                        ],
                        range: activeNSRange
                    )
                }
            }

            // Apply vocal emphasis color split cleanly across read / active / unread boundaries
            let resolvedEmphasis = parent.emphasisColor ?? parent.textColor
            let readEnd = NSMaxRange(readNSRange)
            for emphasisRange in parent.prompt.emphasisNSRanges {
                guard emphasisRange.location >= 0,
                      NSMaxRange(emphasisRange) <= result.length else { continue }
                let emStart = emphasisRange.location
                let emEnd = NSMaxRange(emphasisRange)

                // Unread portion
                let unreadStart = max(emStart, readEnd)
                if unreadStart < emEnd {
                    result.addAttribute(
                        .foregroundColor,
                        value: resolvedEmphasis.withAlphaComponent(1.0),
                        range: NSRange(location: unreadStart, length: emEnd - unreadStart)
                    )
                }

                // Read portion
                let readOverlapEnd = min(emEnd, readEnd)
                if emStart < readOverlapEnd {
                    let readAlpha: CGFloat = UIAccessibility.isDarkerSystemColorsEnabled ? 0.60 : 0.45
                    result.addAttribute(
                        .foregroundColor,
                        value: resolvedEmphasis.withAlphaComponent(readAlpha),
                        range: NSRange(location: emStart, length: readOverlapEnd - emStart)
                    )
                }

                // Active word portion
                if let activeNSRange {
                    let actOverlap = NSIntersectionRange(emphasisRange, activeNSRange)
                    if actOverlap.length > 0 {
                        result.addAttribute(
                            .foregroundColor,
                            value: resolvedEmphasis.withAlphaComponent(0.85),
                            range: actOverlap
                        )
                    }
                }
            }

            // Apply bracket cue colors
            for (index, cueRange) in parent.prompt.annotationStyleNSRanges.enumerated() {
                guard cueRange.location >= 0,
                      NSMaxRange(cueRange) <= result.length else { continue }
                let charRange = parent.prompt.annotationStyleRanges[index]
                let wasRead = charRange.upperBound <= parent.highlightedCharacterCount
                let opacity = parent.wordTracking && wasRead
                    ? parent.cueReadOpacity
                    : parent.cueUnreadOpacity
                result.addAttributes(
                    [
                        .foregroundColor: parent.cueColor.withAlphaComponent(opacity),
                        .underlineStyle: 0
                    ],
                    range: cueRange
                )
                result.removeAttribute(.underlineColor, range: cueRange)
            }

            // Apply distinct legible tint to inline # Chapter Headings using precomputed UTF-16 NSRanges
            let headingCount = min(parent.prompt.chapterHeadings.count, parent.prompt.chapterHeadingNSRanges.count)
            for index in 0..<headingCount {
                let heading = parent.prompt.chapterHeadings[index]
                let headingNSRange = parent.prompt.chapterHeadingNSRanges[index]
                guard headingNSRange.location >= 0,
                      NSMaxRange(headingNSRange) <= result.length else { continue }
                let wasRead = heading.characterRange.upperBound <= parent.highlightedCharacterCount
                let opacity = parent.wordTracking && wasRead ? 0.52 : 0.85
                result.addAttributes(
                    [
                        .foregroundColor: parent.cueColor.withAlphaComponent(opacity),
                        .underlineStyle: 0
                    ],
                    range: headingNSRange
                )
                result.removeAttribute(.underlineColor, range: headingNSRange)
            }
        }
    }
}

final class PromptUITextView: UITextView {
    var baseLineHeight: CGFloat = 0 {
        didSet {
            guard abs(oldValue - baseLineHeight) > 0.5 else { return }
            invalidateScrollGeometry()
            setNeedsLayout()
        }
    }
    var readingPosition: PromptReadingPosition = .nearCamera {
        didSet {
            guard oldValue != readingPosition else { return }
            invalidateScrollGeometry()
            setNeedsLayout()
        }
    }
    var topOverlayClearance: CGFloat = 0 {
        didSet {
            guard abs(oldValue - topOverlayClearance) > 0.5 else { return }
            invalidateScrollGeometry()
            setNeedsLayout()
        }
    }
    var bottomOverlayClearance: CGFloat = 0 {
        didSet {
            guard abs(oldValue - bottomOverlayClearance) > 0.5 else { return }
            invalidateScrollGeometry()
            setNeedsLayout()
        }
    }
    var horizontalTextInsets: UIEdgeInsets = .zero {
        didSet {
            guard abs(oldValue.left - horizontalTextInsets.left) > 0.5
                    || abs(oldValue.right - horizontalTextInsets.right) > 0.5 else { return }
            invalidateScrollGeometry()
            setNeedsLayout()
        }
    }
    var lockedBlockNSRanges: [NSRange] = [] {
        didSet {
            guard oldValue != lockedBlockNSRanges else { return }
            lastLockedCardSignature = nil
            setNeedsLayout()
        }
    }
    var lockedStyleFontSize: CGFloat = 28 {
        didSet {
            guard abs(oldValue - lockedStyleFontSize) > 0.5 else { return }
            lastLockedCardSignature = nil
            setNeedsLayout()
        }
    }
    var lockedStyleIsRTL: Bool = false {
        didSet {
            guard oldValue != lockedStyleIsRTL else { return }
            lastLockedCardSignature = nil
            setNeedsLayout()
        }
    }

    private struct LockedCardLayoutSignature: Equatable {
        let textLength: Int
        let widthBucket: Int
        let topInsetBucket: Int
        let fontSizeBucket: Int
        let isRTL: Bool
        let increaseContrast: Bool
        let ranges: [NSRange]
    }

    private final class LockedBlockCardView: UIView {
        let railView = UIView()
        let badgePill = UIView()
        let lockIconView = UIImageView()
        let badgeLabel = UILabel()

        override init(frame: CGRect) {
            super.init(frame: frame)
            isUserInteractionEnabled = false
            isAccessibilityElement = false
            layer.cornerRadius = 8
            layer.masksToBounds = true

            railView.isUserInteractionEnabled = false
            addSubview(railView)

            badgePill.isUserInteractionEnabled = false
            badgePill.layer.borderWidth = 1
            badgePill.isAccessibilityElement = true
            badgePill.accessibilityLabel = "Locked sponsor block. Read verbatim."
            badgePill.accessibilityTraits = .staticText
            addSubview(badgePill)

            lockIconView.image = UIImage(systemName: "lock.fill")
            lockIconView.contentMode = .scaleAspectFit
            lockIconView.isAccessibilityElement = false
            badgePill.addSubview(lockIconView)

            badgeLabel.numberOfLines = 1
            badgeLabel.isAccessibilityElement = false
            badgePill.addSubview(badgeLabel)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) {
            return nil
        }

        func configure(
            frame: CGRect,
            tokens: DanteLockedBlockStyle.OverlayTokens,
            isRTL: Bool
        ) {
            self.frame = frame
            backgroundColor = tokens.cardBackground.uiColor

            railView.backgroundColor = tokens.railColor.uiColor
            let railX: CGFloat = isRTL ? max(0, frame.width - tokens.railWidth) : 0
            railView.frame = CGRect(x: railX, y: 0, width: tokens.railWidth, height: frame.height)

            badgePill.backgroundColor = tokens.badgeBackground.uiColor
            badgePill.layer.borderColor = tokens.badgeBorder.uiColor.cgColor

            let badgeFont = UIFont.systemFont(ofSize: tokens.badgeFontSize, weight: .bold)
            badgeLabel.font = badgeFont
            badgeLabel.text = tokens.badgeLabel
            badgeLabel.textColor = tokens.badgeForeground.uiColor
            lockIconView.tintColor = tokens.badgeForeground.uiColor

            let iconSide = max(9, tokens.badgeFontSize - 0.5)
            let labelSize = badgeLabel.sizeThatFits(CGSize(width: max(60, frame.width - 36), height: 24))
            let pillH = max(18, ceil(labelSize.height) + 6)
            let pillW = min(max(60, frame.width - tokens.railWidth - 16), 8 + iconSide + 4 + ceil(labelSize.width) + 8)
            let pillX: CGFloat = isRTL
                ? max(8, frame.width - tokens.railWidth - 10 - pillW)
                : (tokens.railWidth + 10)
            badgePill.frame = CGRect(x: pillX, y: 4, width: pillW, height: pillH)
            badgePill.layer.cornerRadius = pillH * 0.5

            lockIconView.frame = CGRect(x: 8, y: (pillH - iconSide) * 0.5, width: iconSide, height: iconSide)
            badgeLabel.frame = CGRect(
                x: 8 + iconSide + 4,
                y: (pillH - ceil(labelSize.height)) * 0.5,
                width: max(0, pillW - (8 + iconSide + 4 + 8)),
                height: ceil(labelSize.height)
            )
        }
    }

    private var lockedCardViews: [LockedBlockCardView] = []
    private var lastLockedCardSignature: LockedCardLayoutSignature?

    var lockedCardOverlayViewsCount: Int {
        lockedCardViews.filter { !$0.isHidden }.count
    }

    private(set) var effectiveAnchorY: CGFloat = 0
    /// Lazily initialized so Obj-C `UITextView(usingTextLayoutManager: false)` factory calls never
    /// leave a non-optional reference ivar zero-initialized (NULL) on iOS 26.
    internal lazy var phoneticHintOverlay = PromptPhoneticHintOverlayManager()
    private var lineAnchors: [LineAnchor] = []
    private var lineAnchorTextLength = -1
    private var lineAnchorWidth: CGFloat = -1
    private var scrollAnimation: PromptScrollAnimation?
    private var scrollDisplayLink: CADisplayLink?
    private lazy var scrollDisplayLinkTarget = PromptScrollDisplayLinkTarget(textView: self)

    /// Creates a TextKit 1 `PromptUITextView` through Swift's designated `init(frame:textContainer:)`
    /// so every stored property is initialized deterministically without relying on Obj-C's
    /// `+[UITextView textViewUsingTextLayoutManager:]` factory bypass.
    static func makeTextKit1() -> PromptUITextView {
        let storage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.heightTracksTextView = false
        layoutManager.addTextContainer(container)
        storage.addLayoutManager(layoutManager)
        return PromptUITextView(frame: .zero, textContainer: container)
    }

    func syncPhoneticHints(
        prompt: PromptScript,
        hints: [Int: String],
        revision: Int,
        bodyFontPointSize: CGFloat,
        isCameraBackdrop: Bool
    ) {
        let hadHints = phoneticHintOverlay.hasHints
        phoneticHintOverlay.configure(
            prompt: prompt,
            hints: hints,
            revision: revision,
            bodyFontPointSize: bodyFontPointSize,
            isCameraBackdrop: isCameraBackdrop,
            in: self
        )
        if hadHints != phoneticHintOverlay.hasHints {
            setNeedsLayout()
        }
    }

    func updatePhoneticHintProgress(
        highlightedCharacterCount: Int,
        wordTracking: Bool,
        activeWordID: Int?
    ) {
        phoneticHintOverlay.updateReadProgress(
            highlightedCharacterCount: highlightedCharacterCount,
            wordTracking: wordTracking,
            activeWordID: activeWordID
        )
    }

    private struct LineAnchor {
        let wordProgress: Double
        let centerY: CGFloat
    }

    private var resolvedBaseLineHeight: CGFloat {
        if baseLineHeight > 0 { return baseLineHeight }
        let attributedFont = attributedText.length > 0
            ? attributedText.attribute(.font, at: 0, effectiveRange: nil) as? UIFont
            : nil
        return attributedFont?.lineHeight ?? font?.lineHeight ?? 24
    }

    /// Computes the visual vertical center of a TextKit 1 line fragment's glyphs, excluding
    /// trailing `paragraphStyle.lineSpacing` appended below non-final paragraph lines so the
    /// active line stays dead-center on the Eye-Line Focal Guide at every spacing multiplier.
    private func visualGlyphCenterY(for usedRect: CGRect) -> CGFloat {
        let glyphBandHeight = min(usedRect.height, resolvedBaseLineHeight)
        return usedRect.minY + glyphBandHeight * 0.5
    }

    override func layoutSubviews() {
        let previousInsets = textContainerInset
        let lineHeight = resolvedBaseLineHeight
        // Keep the viewport full-bleed under the controls. Empty text-container
        // space, rather than SwiftUI view padding, lets the first and final
        // lines reach a readable anchor without clipping the scrolling canvas.
        let halfLineHeight = lineHeight * 0.5
        let increaseContrast = traitCollection.accessibilityContrast == .high
            || UIAccessibility.isDarkerSystemColorsEnabled
        let lockedParagraphZeroHeadroom: CGFloat
        if lockedBlockNSRanges.first?.location == 0 {
            let tokens = DanteLockedBlockStyle.overlay(
                fontSize: lockedStyleFontSize,
                containerWidth: max(200, bounds.width),
                isDarkSurface: true,
                isTranslucentSurface: true,
                increaseContrast: increaseContrast
            )
            lockedParagraphZeroHeadroom = tokens.headerHeight + 6
        } else {
            lockedParagraphZeroHeadroom = 0
        }
        effectiveAnchorY = PromptReadingAnchorLayout.effectiveAnchorY(
            viewportHeight: bounds.height,
            lineHeight: lineHeight,
            position: readingPosition,
            topOverlayClearance: max(topOverlayClearance, lockedParagraphZeroHeadroom),
            bottomOverlayClearance: bottomOverlayClearance,
            rubyTopClearance: phoneticHintOverlay.topClearanceForRuby
        )
        let topPadding = max(lockedParagraphZeroHeadroom, effectiveAnchorY - halfLineHeight)
        let bottomPadding = max(0, bounds.height - effectiveAnchorY + halfLineHeight)
        let leftPadding = max(0, horizontalTextInsets.left)
        let rightPadding = max(0, horizontalTextInsets.right)
        textContainerInset = UIEdgeInsets(
            top: topPadding,
            left: leftPadding,
            bottom: bottomPadding,
            right: rightPadding
        )
        super.layoutSubviews()
        if abs(previousInsets.top - topPadding) > 1
            || abs(previousInsets.bottom - bottomPadding) > 1
            || abs(previousInsets.left - leftPadding) > 1
            || abs(previousInsets.right - rightPadding) > 1 {
            invalidateScrollGeometry()
            layoutManager.ensureLayout(for: textContainer)
        }
        if abs(lineAnchorWidth - availableTextWidth) > 0.5 { invalidateScrollGeometry() }
        phoneticHintOverlay.updateVisibleHints(in: self)
        syncLockedBlockCardViewsIfNeeded()
    }

    /// Updates pooled GPU-scrolled amber card subviews ONLY when text layout geometry changes
    /// (zero CPU cost during 120Hz scrolling and 10Hz ASR partial foreground-color updates).
    private func syncLockedBlockCardViewsIfNeeded() {
        guard !lockedBlockNSRanges.isEmpty, textStorage.length > 0, availableTextWidth > 20 else {
            if !lockedCardViews.isEmpty {
                for card in lockedCardViews { card.isHidden = true }
            }
            lastLockedCardSignature = nil
            return
        }

        let increaseContrast = traitCollection.accessibilityContrast == .high
            || UIAccessibility.isDarkerSystemColorsEnabled
        let sig = LockedCardLayoutSignature(
            textLength: textStorage.length,
            widthBucket: Int(availableTextWidth.rounded()),
            topInsetBucket: Int(textContainerInset.top.rounded()),
            fontSizeBucket: Int(lockedStyleFontSize.rounded()),
            isRTL: lockedStyleIsRTL,
            increaseContrast: increaseContrast,
            ranges: lockedBlockNSRanges
        )
        guard sig != lastLockedCardSignature else { return }
        lastLockedCardSignature = sig

        layoutManager.ensureLayout(for: textContainer)
        let tokens = DanteLockedBlockStyle.overlay(
            fontSize: lockedStyleFontSize,
            containerWidth: availableTextWidth,
            isDarkSurface: true,
            isTranslucentSurface: true,
            increaseContrast: increaseContrast
        )
        let headerBand = tokens.headerHeight + 4
        var visibleIndex = 0

        for nsRange in lockedBlockNSRanges {
            guard nsRange.location >= 0,
                  NSMaxRange(nsRange) <= textStorage.length,
                  nsRange.length > 0 else { continue }
            let glyphRange = layoutManager.glyphRange(forCharacterRange: nsRange, actualCharacterRange: nil)
            guard glyphRange.length > 0, glyphRange.location < layoutManager.numberOfGlyphs else { continue }
            let bounding = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
            guard bounding.height > 1 else { continue }

            let cardFrame = CGRect(
                x: textContainerInset.left,
                y: textContainerInset.top + bounding.minY - headerBand,
                width: availableTextWidth,
                height: bounding.height + headerBand + 6
            )

            let cardView: LockedBlockCardView
            if visibleIndex < lockedCardViews.count {
                cardView = lockedCardViews[visibleIndex]
            } else {
                cardView = LockedBlockCardView(frame: cardFrame)
                addSubview(cardView)
                lockedCardViews.append(cardView)
            }
            cardView.isHidden = false
            cardView.configure(frame: cardFrame, tokens: tokens, isRTL: lockedStyleIsRTL)
            sendSubviewToBack(cardView)
            visibleIndex += 1
        }

        while visibleIndex < lockedCardViews.count {
            lockedCardViews[visibleIndex].isHidden = true
            visibleIndex += 1
        }
    }

    func invalidateScrollGeometry() {
        lineAnchors = []
        lineAnchorTextLength = -1
        lineAnchorWidth = -1
        phoneticHintOverlay.invalidateLayout()
        lastLockedCardSignature = nil
    }

    func cancelProgrammaticScrollAnimation() {
        guard let animation = scrollAnimation else { return }
        let currentOffset = animation.offset(at: CACurrentMediaTime())
        stopScrollDisplayLink()
        setContentOffset(CGPoint(x: 0, y: currentOffset), animated: false)
    }

    /// Smoothly advances between wrapped text lines from a fractional word
    /// position. Interpolating line anchors prevents the long stationary
    /// periods caused by scrolling only when an integer character enters a new
    /// line.
    func scroll(toWordProgress progress: Double, in prompt: PromptScript, animated: Bool) {
        guard !prompt.text.isEmpty, bounds.height > 0 else { return }
        let anchors = scrollLineAnchors(in: prompt)
        guard let first = anchors.first else { return }

        let clampedProgress = max(0, min(progress, Double(prompt.words.count)))
        var targetY = first.centerY
        if clampedProgress >= first.wordProgress {
            targetY = anchors.last?.centerY ?? first.centerY
            for index in 0..<(anchors.count - 1) {
                let current = anchors[index]
                let next = anchors[index + 1]
                guard clampedProgress < next.wordProgress else { continue }
                let span = max(0.000_1, next.wordProgress - current.wordProgress)
                let fraction = CGFloat(max(0, min(1, (clampedProgress - current.wordProgress) / span)))
                targetY = current.centerY + (next.centerY - current.centerY) * fraction
                break
            }
        }
        scroll(toTextContainerY: targetY, animated: animated)
    }

    func scroll(toCharacterOffset offset: Int, in prompt: PromptScript, animated: Bool) {
        guard !prompt.text.isEmpty, bounds.height > 0 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let clampedOffset = max(0, min(offset, prompt.characterCount))
        let rangeEnd = min(prompt.characterCount, clampedOffset + 1)
        let characterRange = prompt.nsRange(
            forCharacterRange: clampedOffset..<rangeEnd
        )
        let safeLocation = min(characterRange.location, max(0, textStorage.length - 1))
        let safeLength = max(
            1,
            min(characterRange.length, max(0, textStorage.length - safeLocation))
        )
        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: safeLocation, length: safeLength),
            actualCharacterRange: nil
        )
        guard glyphRange.location < layoutManager.numberOfGlyphs else { return }
        let rect = layoutManager.boundingRect(forGlyphRange: glyphRange, in: textContainer)
        scroll(toTextContainerY: visualGlyphCenterY(for: rect), animated: animated)
    }

    /// Keeps the visual line containing the last spoken readable character at
    /// the Near Camera anchor. Word-progress interpolation is ideal for timer
    /// modes, but in Follow it moves the spoken line above the camera anchor
    /// while recognition is still advancing within that wrapped line.
    func scrollLastSpokenLine(
        toCharacterOffset offset: Int,
        in prompt: PromptScript,
        animated: Bool
    ) {
        guard !prompt.text.isEmpty, bounds.height > 0 else { return }
        layoutManager.ensureLayout(for: textContainer)
        let characterOffset = Self.lastSpokenReadableCharacterOffset(
            recognizedCharacterCount: offset,
            in: prompt
        )
        let characterRange = prompt.nsRange(
            forCharacterRange: characterOffset..<min(prompt.characterCount, characterOffset + 1)
        )
        guard textStorage.length > 0 else { return }
        let safeLocation = min(characterRange.location, max(0, textStorage.length - 1))
        let safeLength = max(
            1,
            min(characterRange.length, textStorage.length - safeLocation)
        )
        let glyphRange = layoutManager.glyphRange(
            forCharacterRange: NSRange(location: safeLocation, length: safeLength),
            actualCharacterRange: nil
        )
        guard glyphRange.location < layoutManager.numberOfGlyphs else { return }
        let lineRect = layoutManager.lineFragmentUsedRect(
            forGlyphAt: glyphRange.location,
            effectiveRange: nil
        )
        scroll(
            toTextContainerY: visualGlyphCenterY(for: lineRect),
            animated: animated,
            preservesExistingTarget: true
        )
    }

    static func lastSpokenReadableCharacterOffset(
        recognizedCharacterCount: Int,
        in prompt: PromptScript
    ) -> Int {
        let recognized = max(0, min(recognizedCharacterCount, prompt.characterCount))
        guard recognized > 0 else { return 0 }
        for word in prompt.words.reversed()
            where !word.isAnnotation && word.characterRange.lowerBound < recognized {
            let upperBound = min(recognized, word.characterRange.upperBound)
            guard upperBound > word.characterRange.lowerBound else { continue }
            let recognizedPrefix = String(
                word.text.prefix(upperBound - word.characterRange.lowerBound)
            )
            var characterOffset = upperBound
            for character in recognizedPrefix.reversed() {
                characterOffset -= 1
                if character.isLetter || character.isNumber {
                    return max(word.characterRange.lowerBound, characterOffset)
                }
            }
        }
        return 0
    }

    private func scroll(
        toTextContainerY textY: CGFloat,
        animated: Bool,
        preservesExistingTarget: Bool = false
    ) {
        let target = textY + textContainerInset.top - effectiveAnchorY
        let maximum = max(0, contentSize.height - bounds.height)
        setProgrammaticContentOffset(
            min(maximum, max(0, target)),
            animated: animated,
            preservesExistingTarget: preservesExistingTarget
        )
    }

    private func setProgrammaticContentOffset(
        _ targetOffset: CGFloat,
        animated: Bool,
        preservesExistingTarget: Bool
    ) {
        let shouldAnimate = PromptScrollAnimation.shouldAnimate(
            requested: animated,
            reduceMotion: UIAccessibility.isReduceMotionEnabled
        )
        guard shouldAnimate else {
            stopScrollDisplayLink()
            setContentOffset(CGPoint(x: 0, y: targetOffset), animated: false)
            return
        }

        let now = CACurrentMediaTime()
        let currentOffset = scrollAnimation?.offset(at: now) ?? contentOffset.y
        if preservesExistingTarget,
           let scrollAnimation,
           abs(scrollAnimation.targetOffset - targetOffset) <= 0.5 {
            return
        }
        let distance = targetOffset - currentOffset
        guard abs(distance) > 0.5 else {
            stopScrollDisplayLink()
            setContentOffset(CGPoint(x: 0, y: targetOffset), animated: false)
            return
        }

        let duration = PromptScrollAnimation.duration(forDistance: distance)
        if let scrollAnimation {
            self.scrollAnimation = scrollAnimation.retargeted(
                to: targetOffset,
                at: now,
                duration: duration
            )
        } else {
            scrollAnimation = PromptScrollAnimation(
                startOffset: currentOffset,
                targetOffset: targetOffset,
                startTime: now,
                duration: duration
            )
        }
        setContentOffset(CGPoint(x: 0, y: currentOffset), animated: false)
        startScrollDisplayLinkIfNeeded()
    }

    private func startScrollDisplayLinkIfNeeded() {
        guard scrollDisplayLink == nil else { return }
        let displayLink = CADisplayLink(
            target: scrollDisplayLinkTarget,
            selector: #selector(PromptScrollDisplayLinkTarget.advance(_:))
        )
        displayLink.add(to: .main, forMode: .common)
        scrollDisplayLink = displayLink
    }

    fileprivate func advanceScrollAnimation(at timestamp: CFTimeInterval) {
        guard let animation = scrollAnimation else {
            stopScrollDisplayLink()
            return
        }
        let offset = animation.offset(at: timestamp)
        setContentOffset(CGPoint(x: 0, y: offset), animated: false)
        if animation.isComplete(at: timestamp) {
            setContentOffset(CGPoint(x: 0, y: animation.targetOffset), animated: false)
            stopScrollDisplayLink()
        }
    }

    private func stopScrollDisplayLink() {
        scrollDisplayLink?.invalidate()
        scrollDisplayLink = nil
        scrollAnimation = nil
    }

    private func scrollLineAnchors(in prompt: PromptScript) -> [LineAnchor] {
        layoutManager.ensureLayout(for: textContainer)
        if !lineAnchors.isEmpty,
           lineAnchorTextLength == textStorage.length,
           abs(lineAnchorWidth - availableTextWidth) <= 0.5 {
            return lineAnchors
        }

        var anchors: [LineAnchor] = []
        let glyphRange = layoutManager.glyphRange(for: textContainer)
        layoutManager.enumerateLineFragments(forGlyphRange: glyphRange) {
            [weak self] _, usedRect, _, lineGlyphRange, _ in
            guard let self else { return }
            let characterRange = self.layoutManager.characterRange(
                forGlyphRange: lineGlyphRange,
                actualGlyphRange: nil
            )
            let characterOffset = Self.characterOffset(
                fromUTF16Offset: characterRange.location,
                in: prompt.text
            )
            anchors.append(
                LineAnchor(
                    wordProgress: prompt.wordProgress(forCharacterOffset: characterOffset),
                    centerY: self.visualGlyphCenterY(for: usedRect)
                )
            )
        }
        lineAnchors = anchors
        lineAnchorTextLength = textStorage.length
        lineAnchorWidth = availableTextWidth
        return anchors
    }

    func characterOffset(at location: CGPoint, in prompt: PromptScript) -> Int? {
        guard !prompt.text.isEmpty else { return nil }
        // A recognizer attached to UIScrollView reports its location in the
        // scroll view's bounds coordinate system. That coordinate already
        // includes bounds.origin/contentOffset, so adding contentOffset again
        // selects progressively later words after the user scrolls.
        let point = CGPoint(
            x: location.x - textContainerInset.left,
            y: location.y - textContainerInset.top
        )
        let glyphIndex = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return prompt.characterCount }
        let utf16Offset = layoutManager.characterIndexForGlyph(at: glyphIndex)
        return Self.characterOffset(fromUTF16Offset: utf16Offset, in: prompt.text)
    }

    func tapTarget(
        at location: CGPoint,
        in prompt: PromptScript,
        allowsCameraFocusGestures: Bool
    ) -> PromptStageTapDecision {
        guard !prompt.text.isEmpty else {
            return allowsCameraFocusGestures && !isDecelerating ? .cameraTapToFocus : .none
        }
        layoutManager.ensureLayout(for: textContainer)
        let point = CGPoint(
            x: location.x - textContainerInset.left,
            y: location.y - textContainerInset.top
        )
        let glyphCount = layoutManager.numberOfGlyphs
        guard glyphCount > 0 else {
            return PromptStageTapRouter.routeTap(
                containerPoint: point,
                lineUsedRect: nil,
                hasVisibleText: false,
                resolvedWordOffset: nil,
                isDecelerating: isDecelerating,
                allowsCameraFocusGestures: allowsCameraFocusGestures
            )
        }
        let glyphIndex = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyphIndex < glyphCount else {
            return PromptStageTapRouter.routeTap(
                containerPoint: point,
                lineUsedRect: nil,
                hasVisibleText: false,
                resolvedWordOffset: prompt.characterCount,
                isDecelerating: isDecelerating,
                allowsCameraFocusGestures: allowsCameraFocusGestures
            )
        }
        var lineGlyphRange = NSRange(location: 0, length: 0)
        let lineUsedRect = layoutManager.lineFragmentUsedRect(
            forGlyphAt: glyphIndex,
            effectiveRange: &lineGlyphRange
        )
        let lineCharRange = layoutManager.characterRange(
            forGlyphRange: lineGlyphRange,
            actualGlyphRange: nil
        )
        let storageString = textStorage.string as NSString
        let hasVisibleText: Bool
        if lineCharRange.location != NSNotFound,
           lineCharRange.location + lineCharRange.length <= storageString.length {
            let lineText = storageString.substring(with: lineCharRange)
            hasVisibleText = !lineText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } else {
            hasVisibleText = false
        }
        let utf16Offset = layoutManager.characterIndexForGlyph(at: glyphIndex)
        let wordOffset = Self.characterOffset(fromUTF16Offset: utf16Offset, in: prompt.text)
        return PromptStageTapRouter.routeTap(
            containerPoint: point,
            lineUsedRect: lineUsedRect,
            hasVisibleText: hasVisibleText,
            resolvedWordOffset: wordOffset,
            isDecelerating: isDecelerating,
            allowsCameraFocusGestures: allowsCameraFocusGestures
        )
    }

    func characterOffsetAtAnchor(in prompt: PromptScript) -> Int {
        let point = CGPoint(
            x: availableTextWidth * 0.5,
            y: contentOffset.y + effectiveAnchorY - textContainerInset.top
        )
        let glyphIndex = layoutManager.glyphIndex(for: point, in: textContainer)
        guard glyphIndex < layoutManager.numberOfGlyphs else { return prompt.characterCount }
        return Self.characterOffset(
            fromUTF16Offset: layoutManager.characterIndexForGlyph(at: glyphIndex),
            in: prompt.text
        )
    }

    private static func characterOffset(fromUTF16Offset offset: Int, in text: String) -> Int {
        let index = String.Index(utf16Offset: min(offset, text.utf16.count), in: text)
        return text.distance(from: text.startIndex, to: index)
    }

    private var availableTextWidth: CGFloat {
        max(0, bounds.width - textContainerInset.left - textContainerInset.right)
    }
}

private final class PromptScrollDisplayLinkTarget: NSObject {
    weak var textView: PromptUITextView?

    init(textView: PromptUITextView) {
        self.textView = textView
    }

    @objc func advance(_ displayLink: CADisplayLink) {
        guard let textView else {
            displayLink.invalidate()
            return
        }
        textView.advanceScrollAnimation(at: displayLink.timestamp)
    }
}

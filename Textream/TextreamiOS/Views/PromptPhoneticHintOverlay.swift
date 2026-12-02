import CoreGraphics
import Foundation
import UIKit

@MainActor
final class PromptPhoneticHintOverlayManager {
    private struct HintEntry {
        let wordID: Int
        let hint: String
        let characterRange: Range<Int>
        let utf16Range: NSRange
    }

    private struct PlacedHint {
        let entry: HintEntry
        var frame: CGRect
        let lineBucket: Int
    }

    private var entries: [HintEntry] = []
    private var lastPromptRawText: String?
    private var lastHintsRevision: Int = -1
    private var lastHintsCount: Int = 0
    private var bodyFontPointSize: CGFloat = 34
    private var isCameraBackdrop: Bool = false
    private var isRightToLeft: Bool = false

    private var labelPool: [UILabel] = []
    private var activeLabels: [(entry: HintEntry, label: UILabel)] = []

    private var needsRelayout = true
    private var lastCullOffsetY: CGFloat = -.greatestFiniteMagnitude
    private var lastLayoutWidth: CGFloat = -1
    private var lastLayoutHeight: CGFloat = -1

    private var lastHighlightedCharacterCount: Int = 0
    private var lastWordTracking: Bool = false
    private var lastActiveWordID: Int? = nil

    internal var visibleHintLabelCount: Int {
        activeLabels.count
    }

    internal var pooledLabelCount: Int {
        labelPool.count
    }

    internal var visibleHintFrames: [CGRect] {
        activeLabels.map(\.label.frame)
    }

    internal var visibleHintAlphas: [CGFloat] {
        activeLabels.map(\.label.alpha)
    }

    internal var hasHints: Bool {
        !entries.isEmpty
    }

    /// O(1) top headroom shared with `PromptReadingAnchorLayout` and `EyeLineGuideOverlay`
    /// so Line 0 ruby guides never collide with the top HUD or Smart Text Fit safe-zone mask.
    internal var topClearanceForRuby: CGFloat {
        entries.isEmpty ? 0 : PhoneticHintTypography.headroom(forBodyPointSize: bodyFontPointSize)
    }

    func configure(
        prompt: PromptScript,
        hints: [Int: String],
        revision: Int,
        bodyFontPointSize: CGFloat,
        isCameraBackdrop: Bool,
        in textView: UITextView
    ) {
        let fontChanged = abs(self.bodyFontPointSize - bodyFontPointSize) > 0.25
        let backdropChanged = self.isCameraBackdrop != isCameraBackdrop
        let rtl = prompt.direction == .rightToLeft
        let directionChanged = self.isRightToLeft != rtl
        let hintsChanged = lastPromptRawText != prompt.rawText
            || lastHintsRevision != revision
            || lastHintsCount != hints.count

        self.bodyFontPointSize = bodyFontPointSize
        self.isCameraBackdrop = isCameraBackdrop
        self.isRightToLeft = rtl

        if hintsChanged {
            self.lastPromptRawText = prompt.rawText
            self.lastHintsRevision = revision
            self.lastHintsCount = hints.count
            self.entries = Self.buildSortedEntries(prompt: prompt, hints: hints)
            self.needsRelayout = true
        } else if fontChanged || backdropChanged || directionChanged {
            self.needsRelayout = true
        }

        if entries.isEmpty {
            hideAllLabels()
            return
        }

        if fontChanged || backdropChanged {
            applyStyleToPool()
        }
        if needsRelayout {
            updateVisibleHints(in: textView, force: true)
        }
    }

    func invalidateLayout() {
        needsRelayout = true
        lastCullOffsetY = -.greatestFiniteMagnitude
    }

    func updateVisibleHints(in textView: UITextView, force: Bool = false) {
        guard !entries.isEmpty,
              textView.textStorage.length > 0,
              textView.bounds.width > 1,
              textView.bounds.height > 1 else {
            hideAllLabels()
            return
        }

        let offsetY = textView.contentOffset.y
        let sizeChanged = abs(textView.bounds.width - lastLayoutWidth) > 0.5
            || abs(textView.bounds.height - lastLayoutHeight) > 0.5
        if !force && !needsRelayout && !sizeChanged && abs(offsetY - lastCullOffsetY) < 100 {
            return
        }

        needsRelayout = false
        lastCullOffsetY = offsetY
        lastLayoutWidth = textView.bounds.width
        lastLayoutHeight = textView.bounds.height

        let containerOriginX = textView.textContainerInset.left
        let containerOriginY = textView.textContainerInset.top
        let availableWidth = max(1, textView.bounds.width - containerOriginX - textView.textContainerInset.right)

        let overscan: CGFloat = 200
        let visibleMinY = max(0, offsetY - overscan - containerOriginY)
        let visibleRect = CGRect(
            x: 0,
            y: visibleMinY,
            width: availableWidth,
            height: max(1, textView.bounds.height + overscan * 2)
        )

        let layoutManager = textView.layoutManager
        let textContainer = textView.textContainer
        layoutManager.ensureLayout(forBoundingRect: visibleRect, in: textContainer)
        let totalGlyphs = layoutManager.numberOfGlyphs
        guard totalGlyphs > 0 else {
            hideAllLabels()
            return
        }

        let visibleGlyphRange = layoutManager.glyphRange(forBoundingRect: visibleRect, in: textContainer)
        guard visibleGlyphRange.length > 0 else {
            hideAllLabels()
            return
        }
        let visibleCharRange = layoutManager.characterRange(
            forGlyphRange: visibleGlyphRange,
            actualGlyphRange: nil
        )
        let visibleStartUTF16 = visibleCharRange.location
        let visibleEndUTF16 = NSMaxRange(visibleCharRange)

        let startIndex = lowerBoundEntryIndex(forVisibleUTF16Start: visibleStartUTF16)
        guard startIndex < entries.count else {
            hideAllLabels()
            return
        }

        let hintFont = resolvedHintFont()
        let verticalPadding: CGFloat = isCameraBackdrop ? 2 : 0
        let horizontalPadding: CGFloat = isCameraBackdrop ? 10 : 4
        let labelHeight = ceil(hintFont.lineHeight) + verticalPadding
        let verticalGap: CGFloat = 2
        let storageLength = textView.textStorage.length

        var candidatesByLine: [Int: [PlacedHint]] = [:]
        var orderedLineBuckets: [Int] = []

        for idx in startIndex..<entries.count {
            let entry = entries[idx]
            if entry.utf16Range.location >= visibleEndUTF16 {
                break
            }
            guard entry.utf16Range.location >= 0,
                  NSMaxRange(entry.utf16Range) <= storageLength else {
                continue
            }

            let wordGlyphRange = layoutManager.glyphRange(
                forCharacterRange: entry.utf16Range,
                actualCharacterRange: nil
            )
            guard wordGlyphRange.length > 0,
                  wordGlyphRange.location < totalGlyphs else {
                continue
            }

            var lineGlyphRange = NSRange(location: 0, length: 0)
            let lineUsedRect = layoutManager.lineFragmentUsedRect(
                forGlyphAt: wordGlyphRange.location,
                effectiveRange: &lineGlyphRange
            )
            let firstFragmentGlyphRange = NSIntersectionRange(wordGlyphRange, lineGlyphRange)
            guard firstFragmentGlyphRange.length > 0 else { continue }

            let wordRect = layoutManager.boundingRect(
                forGlyphRange: firstFragmentGlyphRange,
                in: textContainer
            )

            let measuredSize = (entry.hint as NSString).size(withAttributes: [.font: hintFont])
            let maxAllowedWidth = min(
                availableWidth,
                min(availableWidth * 0.65, max(wordRect.width * 1.8, 120))
            )
            let labelWidth = min(max(16, ceil(measuredSize.width) + horizontalPadding), maxAllowedWidth)

            let minAllowedX = containerOriginX
            let maxAllowedX = containerOriginX + max(0, availableWidth - labelWidth)
            let rawX = containerOriginX + wordRect.midX - labelWidth * 0.5
            let clampedX = min(maxAllowedX, max(minAllowedX, rawX))
            let minY = containerOriginY + lineUsedRect.minY - labelHeight - verticalGap

            let lineBucket = Int(round(lineUsedRect.minY))
            if candidatesByLine[lineBucket] == nil {
                orderedLineBuckets.append(lineBucket)
            }
            candidatesByLine[lineBucket, default: []].append(
                PlacedHint(
                    entry: entry,
                    frame: CGRect(x: clampedX, y: minY, width: labelWidth, height: labelHeight),
                    lineBucket: lineBucket
                )
            )
        }

        let minHorizontalSpacing: CGFloat = 6
        let minReadableHintWidth: CGFloat = 28
        let minLeftEdge = containerOriginX
        let maxRightEdge = containerOriginX + availableWidth
        var resolvedPlacements: [PlacedHint] = []
        resolvedPlacements.reserveCapacity(16)

        for bucket in orderedLineBuckets {
            guard var row = candidatesByLine[bucket] else { continue }
            if isRightToLeft {
                row.sort { $0.frame.maxX > $1.frame.maxX }
                var previousMinX: CGFloat = .greatestFiniteMagnitude
                for var item in row {
                    if item.frame.maxX > previousMinX - minHorizontalSpacing {
                        let shiftedMaxX = previousMinX - minHorizontalSpacing
                        let remainingWidth = shiftedMaxX - minLeftEdge
                        guard remainingWidth >= minReadableHintWidth else {
                            continue
                        }
                        if item.frame.width > remainingWidth {
                            item.frame.size.width = remainingWidth
                        }
                        item.frame.origin.x = shiftedMaxX - item.frame.width
                    }
                    previousMinX = item.frame.minX
                    resolvedPlacements.append(item)
                }
            } else {
                row.sort { $0.frame.minX < $1.frame.minX }
                var previousMaxX: CGFloat = -.greatestFiniteMagnitude
                for var item in row {
                    if item.frame.minX < previousMaxX + minHorizontalSpacing {
                        let shiftedMinX = previousMaxX + minHorizontalSpacing
                        let remainingWidth = maxRightEdge - shiftedMinX
                        guard remainingWidth >= minReadableHintWidth else {
                            continue
                        }
                        item.frame.origin.x = shiftedMinX
                        if item.frame.width > remainingWidth {
                            item.frame.size.width = remainingWidth
                        }
                    }
                    previousMaxX = item.frame.maxX
                    resolvedPlacements.append(item)
                }
            }
        }

        let baseColor = resolvedHintUIColor()
        activeLabels.removeAll(keepingCapacity: true)

        for (index, placement) in resolvedPlacements.enumerated() {
            let label = dequeueLabel(
                at: index,
                in: textView,
                font: hintFont,
                textColor: baseColor,
                labelHeight: placement.frame.height
            )
            if label.text != placement.entry.hint {
                label.text = placement.entry.hint
            }
            if label.frame != placement.frame {
                label.frame = placement.frame
            }
            if isCameraBackdrop {
                let targetRadius = placement.frame.height * 0.5
                if abs(label.layer.cornerRadius - targetRadius) > 0.25 {
                    label.layer.cornerRadius = targetRadius
                }
            } else if label.layer.cornerRadius != 0 {
                label.layer.cornerRadius = 0
            }
            label.alpha = alphaForEntry(
                placement.entry,
                highlightedCharacterCount: lastHighlightedCharacterCount,
                wordTracking: lastWordTracking,
                activeWordID: lastActiveWordID
            )
            label.isHidden = false
            activeLabels.append((entry: placement.entry, label: label))
        }

        if resolvedPlacements.count < labelPool.count {
            for idx in resolvedPlacements.count..<labelPool.count {
                labelPool[idx].isHidden = true
            }
        }
    }

    func updateReadProgress(
        highlightedCharacterCount: Int,
        wordTracking: Bool,
        activeWordID: Int?
    ) {
        lastHighlightedCharacterCount = highlightedCharacterCount
        lastWordTracking = wordTracking
        lastActiveWordID = activeWordID

        for item in activeLabels {
            let targetAlpha = alphaForEntry(
                item.entry,
                highlightedCharacterCount: highlightedCharacterCount,
                wordTracking: wordTracking,
                activeWordID: activeWordID
            )
            if abs(item.label.alpha - targetAlpha) > 0.01 {
                item.label.alpha = targetAlpha
            }
        }
    }

    private func alphaForEntry(
        _ entry: HintEntry,
        highlightedCharacterCount: Int,
        wordTracking: Bool,
        activeWordID: Int?
    ) -> CGFloat {
        let isActive = wordTracking && activeWordID == entry.wordID
        let isRead = wordTracking && !isActive && entry.characterRange.upperBound <= highlightedCharacterCount
        return CGFloat(
            PhoneticHintTypography.opacity(
                isRead: isRead,
                isCurrentWord: isActive,
                isTracking: wordTracking
            )
        )
    }

    private func hideAllLabels() {
        activeLabels.removeAll(keepingCapacity: true)
        for label in labelPool where !label.isHidden {
            label.isHidden = true
        }
    }

    private func dequeueLabel(
        at index: Int,
        in textView: UITextView,
        font: UIFont,
        textColor: UIColor,
        labelHeight: CGFloat
    ) -> UILabel {
        if index < labelPool.count {
            let label = labelPool[index]
            if label.superview !== textView {
                textView.addSubview(label)
            }
            if label.font != font {
                label.font = font
            }
            if label.textColor != textColor {
                label.textColor = textColor
            }
            return label
        }

        let label = UILabel(frame: .zero)
        label.isUserInteractionEnabled = false
        label.isAccessibilityElement = false
        label.numberOfLines = 1
        label.lineBreakMode = .byTruncatingTail
        label.textAlignment = .center
        label.adjustsFontSizeToFitWidth = false
        applyStyle(to: label, font: font, textColor: textColor, labelHeight: labelHeight)
        textView.addSubview(label)
        labelPool.append(label)
        return label
    }

    private func applyStyleToPool() {
        let font = resolvedHintFont()
        let color = resolvedHintUIColor()
        let labelHeight = ceil(font.lineHeight) + (isCameraBackdrop ? 2 : 0)
        for label in labelPool {
            applyStyle(to: label, font: font, textColor: color, labelHeight: labelHeight)
        }
    }

    private func applyStyle(to label: UILabel, font: UIFont, textColor: UIColor, labelHeight: CGFloat) {
        label.font = font
        label.textColor = textColor
        if isCameraBackdrop {
            // Translucent dark capsule backing preserves contrast over bright live camera video
            // without triggering offscreen CALayer shadow passes or UILabel clipsToBounds clipping.
            label.backgroundColor = UIColor.black.withAlphaComponent(0.45)
            label.layer.cornerRadius = labelHeight * 0.5
            label.clipsToBounds = true
        } else {
            label.backgroundColor = .clear
            label.layer.cornerRadius = 0
            label.clipsToBounds = true
        }
    }

    private func resolvedHintFont() -> UIFont {
        let size = PhoneticHintTypography.fontSize(forBodyPointSize: bodyFontPointSize)
        let base = UIFont.systemFont(ofSize: size, weight: .semibold)
        if let rounded = base.fontDescriptor.withDesign(.rounded) {
            return UIFont(descriptor: rounded, size: size)
        }
        return base
    }

    private func resolvedHintUIColor() -> UIColor {
        let rgb = PhoneticHintTypography.resolvedRGB(
            isDarkSurface: true,
            isTranslucentSurface: isCameraBackdrop
        )
        return UIColor(red: rgb.red, green: rgb.green, blue: rgb.blue, alpha: 1.0)
    }

    private func lowerBoundEntryIndex(forVisibleUTF16Start visibleStart: Int) -> Int {
        var low = 0
        var high = entries.count
        while low < high {
            let mid = (low + high) / 2
            if NSMaxRange(entries[mid].utf16Range) <= visibleStart {
                low = mid + 1
            } else {
                high = mid
            }
        }
        return low
    }

    /// Single-pass $O(N)$ character-to-UTF-16 range conversion preserving ascending UTF-16 order.
    private static func buildSortedEntries(
        prompt: PromptScript,
        hints: [Int: String]
    ) -> [HintEntry] {
        guard !hints.isEmpty, !prompt.words.isEmpty, !prompt.text.isEmpty else {
            return []
        }

        let text = prompt.text
        var result: [HintEntry] = []
        result.reserveCapacity(min(hints.count, prompt.words.count))

        var cursorIndex = text.startIndex
        var cursorCharOffset = 0
        var cursorUTF16Offset = 0

        func advanceCursor(to targetCharOffset: Int) -> Int {
            while cursorCharOffset < targetCharOffset && cursorIndex < text.endIndex {
                cursorUTF16Offset += text[cursorIndex].utf16.count
                cursorIndex = text.index(after: cursorIndex)
                cursorCharOffset += 1
            }
            return cursorUTF16Offset
        }

        for word in prompt.words {
            guard let hint = hints[word.id], !hint.isEmpty else { continue }
            guard word.characterRange.lowerBound >= cursorCharOffset,
                  word.characterRange.upperBound > word.characterRange.lowerBound else {
                continue
            }
            let startUTF16 = advanceCursor(to: word.characterRange.lowerBound)
            let endUTF16 = advanceCursor(to: word.characterRange.upperBound)
            guard endUTF16 > startUTF16 else { continue }
            result.append(
                HintEntry(
                    wordID: word.id,
                    hint: hint,
                    characterRange: word.characterRange,
                    utf16Range: NSRange(location: startUTF16, length: endUTF16 - startUTF16)
                )
            )
        }
        return result
    }
}

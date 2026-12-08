//
//  MarqueeTextView.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import SwiftUI

private let paragraphDividerExtraSpacing: CGFloat = 14
private let paragraphDividerDotSize: CGFloat = 3
private let paragraphDividerDotSpacing: CGFloat = 5
private let paragraphDividerDotOpacity: Double = 0.16

// MARK: - Unified Word Splitting (Single Source of Truth via PromptScript)

/// Splits text into display-ready words aligned 1-to-1 with `PromptScript` / `PromptMatcher`.
func splitTextIntoWords(_ text: String) -> [String] {
    PromptScript(text).words.map(\.text)
}

/// Returns the word indices (in `PromptScript.words` coordinates) that begin a new visual
/// paragraph or chapter heading. When a script uses blank lines (`\n\n`) to separate paragraphs
/// (including scripts formatted with spoken-line `\n` breaks), only blank-line boundaries and
/// chapter headings emit `• • •` paragraph dividers; legacy scripts with only single `\n` breaks
/// retain per-line dividers.
func paragraphBreakWordIndices(in text: String, script prebuiltScript: PromptScript? = nil) -> Set<Int> {
    let parsed = PromptMarkupParser.parse(text)
    let normalized = parsed.plainText
        .replacingOccurrences(of: "\r\n", with: "\n")
        .replacingOccurrences(of: "\r", with: "\n")
    let lines = normalized.split(separator: "\n", omittingEmptySubsequences: false)
    let script = prebuiltScript ?? PromptScript(text)

    let hasExplicitBlankLine: Bool = {
        var sawContentBeforeBlank = false
        var sawBlankAfterContent = false
        for line in lines {
            let trimmedEmpty = line.trimmingCharacters(in: .whitespaces).isEmpty
            if !trimmedEmpty {
                if sawBlankAfterContent { return true }
                sawContentBeforeBlank = true
            } else if sawContentBeforeBlank {
                sawBlankAfterContent = true
            }
        }
        return false
    }()

    var result = script.paragraphBreakWordIndices
    var rawWordCount = 0
    var hasContent = false
    var hasPendingBreak = false

    // Map raw word indices (between whitespace) to first PromptWord index
    var firstPromptWordForRawIndex: [Int] = []
    for (idx, word) in script.words.enumerated() {
        if idx == 0 {
            firstPromptWordForRawIndex.append(0)
        } else if word.characterRange.lowerBound > script.words[idx - 1].characterRange.upperBound {
            firstPromptWordForRawIndex.append(idx)
        }
    }

    for (lineIdx, line) in lines.enumerated() {
        let lineRawCount = PromptMarkupParser.splitWordsWithRanges(String(line)).count
        if lineRawCount > 0 {
            if hasContent && hasPendingBreak, rawWordCount < firstPromptWordForRawIndex.count {
                result.insert(firstPromptWordForRawIndex[rawWordCount])
            }
            rawWordCount += lineRawCount
            hasContent = true
            hasPendingBreak = false
        } else if hasExplicitBlankLine && hasContent {
            hasPendingBreak = true
        }

        if !hasExplicitBlankLine, lineIdx < lines.count - 1, hasContent {
            hasPendingBreak = true
        }
    }

    return result
}

// MARK: - Data

struct WordItem: Identifiable {
    let id: Int
    let word: String
    let charOffset: Int // char offset of this word in PromptScript.text
    let isAnnotation: Bool // true for [bracket] cues, chapter headings, and emoji-only words
    let letterCount: Int // letters and digits, at least 1: the word is read once this many are lit
    let hasTrailingSpace: Bool
    let emphasisSubranges: [Range<Int>]
    let isChapterHeading: Bool
    let lockedBlockIndex: Int32

    init(
        id: Int,
        word: String,
        charOffset: Int,
        isAnnotation: Bool,
        letterCount: Int,
        hasTrailingSpace: Bool = true,
        emphasisSubranges: [Range<Int>] = [],
        isChapterHeading: Bool = false,
        lockedBlockIndex: Int32 = -1
    ) {
        self.id = id
        self.word = word
        self.charOffset = charOffset
        self.isAnnotation = isAnnotation
        self.letterCount = letterCount
        self.hasTrailingSpace = hasTrailingSpace
        self.emphasisSubranges = emphasisSubranges
        self.isChapterHeading = isChapterHeading
        self.lockedBlockIndex = lockedBlockIndex
    }

    var isLocked: Bool {
        lockedBlockIndex >= 0
    }

    var isWholeWordEmphasized: Bool {
        !emphasisSubranges.isEmpty
            && emphasisSubranges.count == 1
            && emphasisSubranges[0].lowerBound == 0
            && emphasisSubranges[0].upperBound >= word.count
    }

    var displayString: String {
        hasTrailingSpace ? word + " " : word
    }
}

// MARK: - Preference key to report word Y positions

struct WordYPreferenceKey: PreferenceKey {
    static var defaultValue: [Int: CGFloat] = [:]
    static func reduce(value: inout [Int: CGFloat], nextValue: () -> [Int: CGFloat]) {
        value.merge(nextValue(), uniquingKeysWith: { $1 })
    }
}

// MARK: - Teleprompter

struct SpeechScrollView: View {
    let words: [String]
    let highlightedCharCount: Int
    var font: NSFont = .systemFont(ofSize: 18, weight: .semibold)
    var highlightColor: Color = .white
    var cueColor: Color = .white
    var cueUnreadOpacity: Double = 0.2
    var cueReadOpacity: Double = 0.5
    var onWordTap: ((Int) -> Void)? = nil
    /// Called when user starts/stops manual scrolling in smooth mode.
    /// Bool: true = scrolling started (pause timer), false = scrolling ended (resume timer).
    /// Double: new word progress to resume from (only meaningful when false).
    var onManualScroll: ((Bool, Double) -> Void)? = nil
    var smoothScroll: Bool = false
    /// Continuous word progress (e.g. 3.7 = 70% through 4th word). Drives scroll in smooth mode.
    var smoothWordProgress: Double = 0

    var isListening: Bool = true
    var readingPosition: ReadingPosition = .centered
    /// Optional preview-only transition. Live overlays keep their existing behavior.
    var readingPositionTransitionDuration: Double? = nil
    var paragraphBreakBeforeWordIndices: Set<Int> = []
    /// Incremented on mid-take inline edits so `words` mutations preserve scroll offset and line metrics.
    var scrollPreservationRevision: Int = 0
    /// Disabled while an inline editor is open on top so editor scroll-wheel events never scroll the prompter.
    var isScrollWheelEnabled: Bool = true

    // Reading ergonomics & unified PromptScript support (all defaulted for backward compatibility)
    var promptScript: PromptScript? = nil
    var contentRevision: Int = 0
    var lineSpacingMultiplier: Double = ReadingErgonomicsBounds.defaultLineSpacing
    var horizontalMarginPercent: Double = ReadingErgonomicsBounds.defaultMargin
    var baseHorizontalInset: CGFloat = 0
    var minTextColumnWidth: CGFloat = 180
    var eyeLineIndicatorStyle: EyeLineIndicatorStyle = .off
    var emphasizedFont: NSFont? = nil
    var emphasisColor: Color = Color(red: 1.0, green: 0.84, blue: 0.04)
    var isDarkSurface: Bool = true

    // Smart Text Fit overrides (all defaulted for backward compatibility)
    var showParagraphDividerDots: Bool = true
    var lineSpacingOverride: CGFloat? = nil
    var paragraphSpacingOverride: CGFloat? = nil
    var centeredLines: Bool = false

    // Custom pronunciation phonetic hints (`#39`, defaulted for backward compatibility)
    var phoneticHints: [Int: String] = [:]
    var phoneticHintsRevision: Int = 0
    var isTranslucentSurface: Bool = false

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var scrollOffset: CGFloat = 0
    @State private var manualOffset: CGFloat = 0
    @State private var wordYPositions: [Int: CGFloat] = [:]
    @State private var containerHeight: CGFloat = 0
    @State private var isUserScrolling: Bool = false
    @State private var stableTopLineCenter: CGFloat?
    @State private var stableLineZeroRubyOffset: CGFloat = 0
    @State private var stableLineAdvance: CGFloat?
    @State private var allowsNextBackwardTrackingUpdate = false
    @State private var hasAppliedTrackingTarget = false
    @State private var anchoredLayoutWidth: CGFloat = 0
    @State private var anchoredLineSpacing: CGFloat = 0
    @State private var anchoredParagraphBreakBeforeWordIndices: Set<Int> = []
    @State private var anchoredPhoneticHintsRevision: Int = 0
    @State private var anchoredPhoneticHintsCount: Int = 0
    @State private var isAnimatingReadingPositionChange = false
    @State private var readingPositionAnimationGeneration = 0
    @State private var lastScrollPreservationRevision: Int = 0
    @State private var lastWordsPreservationRevision: Int = 0
    @State private var pendingInlineEditReanchor: Bool = false
    @State private var inlineEditReanchorGeneration: Int = 0

    private var effectiveEmphasizedFont: NSFont {
        emphasizedFont ?? font
    }

    private var uniformRowHeight: CGFloat {
        let baseH = ceil(font.ascender - font.descender + font.leading)
        let empH = ceil(effectiveEmphasizedFont.ascender - effectiveEmphasizedFont.descender + effectiveEmphasizedFont.leading)
        return max(1, max(baseH, empH))
    }

    private var effectiveLineSpacing: CGFloat {
        if let override = lineSpacingOverride, override.isFinite {
            return max(0, override)
        }
        let intrinsicHeight = font.ascender - font.descender + font.leading
        return ReadingErgonomicsLayout.macOSLineSpacing(
            fontPointSize: font.pointSize,
            intrinsicLineHeight: intrinsicHeight,
            multiplier: lineSpacingMultiplier
        )
    }

    private var readingPositionTransitionAnimation: Animation? {
        guard let duration = readingPositionTransitionDuration, duration > 0 else {
            return nil
        }
        return .smooth(duration: duration, extraBounce: 0)
    }

    private var scrollOffsetAnimation: Animation? {
        if isAnimatingReadingPositionChange {
            return readingPositionTransitionAnimation
        }
        return smoothScroll ? .linear(duration: 0.06) : .easeOut(duration: 0.5)
    }

    var body: some View {
        GeometryReader { geo in
            applyLayoutResetModifiers(
                to: applyTrackingModifiers(
                    to: marqueeStage(for: geo),
                    geoHeight: geo.size.height
                )
            )
            .onAppear {
                containerHeight = geo.size.height
                lastScrollPreservationRevision = scrollPreservationRevision
                lastWordsPreservationRevision = scrollPreservationRevision
                scrollOffset = initialScrollOffset(containerHeight: containerHeight)
            }
            .overlay(
                ScrollWheelView(
                    onScroll: { delta in
                        handleScrollWheelDelta(delta, containerHeight: geo.size.height)
                    },
                    onScrollEnd: {
                        handleScrollWheelEnd(containerHeight: geo.size.height)
                    }
                )
            )
        }
    }

    @ViewBuilder
    private func marqueeStage(for geo: GeometryProxy) -> some View {
        let resolvedInset = ReadingErgonomicsLayout.horizontalInset(
            containerWidth: geo.size.width,
            baseInset: baseHorizontalInset,
            marginPercent: horizontalMarginPercent,
            minTextWidth: minTextColumnWidth
        )
        let effectiveTextWidth = max(40, geo.size.width - resolvedInset * 2)
        let rowHeight = uniformRowHeight
        let guideAnchorY = activeAnchorY(containerHeight: geo.size.height, rowHeight: rowHeight)

        ZStack(alignment: .topLeading) {
            // Focus band renders behind the text and outside the fade mask
            if eyeLineIndicatorStyle.showsBand {
                EyeLineGuideOverlay(
                    style: .bar,
                    anchorY: guideAnchorY,
                    lineHeight: rowHeight,
                    leadingInset: resolvedInset,
                    trailingInset: resolvedInset,
                    accentColor: emphasisColor,
                    isDarkSurface: isDarkSurface
                )
            }
            // Scrolling teleprompter text column with vertical edge fade
            WordFlowLayout(
                words: words,
                highlightedCharCount: highlightedCharCount,
                font: font,
                highlightColor: highlightColor,
                cueColor: cueColor,
                cueUnreadOpacity: cueUnreadOpacity,
                cueReadOpacity: cueReadOpacity,
                highlightWords: !smoothScroll,
                paragraphBreakBeforeWordIndices: paragraphBreakBeforeWordIndices,
                showParagraphDividerDots: showParagraphDividerDots,
                lineSpacingOverride: lineSpacingOverride,
                paragraphSpacingOverride: paragraphSpacingOverride,
                centeredLines: centeredLines,
                containerWidth: effectiveTextWidth,
                onWordTap: { charOffset in
                    handleWordTap(charOffset)
                },
                scrollOffset: scrollOffset + manualOffset,
                viewportHeight: geo.size.height,
                promptScript: promptScript,
                contentRevision: contentRevision,
                lineSpacingMultiplier: lineSpacingMultiplier,
                emphasizedFont: effectiveEmphasizedFont,
                emphasisColor: emphasisColor,
                phoneticHints: phoneticHints,
                phoneticHintsRevision: phoneticHintsRevision,
                isDarkSurface: isDarkSurface,
                isTranslucentSurface: isTranslucentSurface,
                increaseContrast: colorSchemeContrast == .increased
                    || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
            )
            .padding(.horizontal, resolvedInset)
            .onPreferenceChange(WordYPreferenceKey.self) { positions in
                handleWordYPreferenceChange(positions, effectiveTextWidth: effectiveTextWidth)
            }
            .offset(y: scrollOffset + manualOffset)
            .animation(scrollOffsetAnimation, value: scrollOffset)
            .animation(.easeOut(duration: 0.15), value: manualOffset)
            .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            .clipped()
            .mask(edgeFadeMask)

            // Side focal arrows render crisp and unmasked above the text margins
            if eyeLineIndicatorStyle.showsArrows {
                EyeLineGuideOverlay(
                    style: .arrows,
                    anchorY: guideAnchorY,
                    lineHeight: rowHeight,
                    leadingInset: resolvedInset,
                    trailingInset: resolvedInset,
                    accentColor: emphasisColor,
                    isDarkSurface: isDarkSurface
                )
            }
        }
    }

    private var edgeFadeMask: some View {
        LinearGradient(
            stops: readingPosition == .nearTop
                ? [
                    .init(color: .white, location: 0),
                    .init(color: .white, location: 0.05),
                    .init(color: .white, location: 0.95),
                    .init(color: .clear, location: 1.0)
                ]
                : [
                    .init(color: .clear, location: 0),
                    .init(color: .white, location: 0.05),
                    .init(color: .white, location: 0.95),
                    .init(color: .clear, location: 1.0)
                ],
            startPoint: .top,
            endPoint: .bottom
        )
        .animation(readingPositionTransitionAnimation, value: readingPosition)
    }

    private func applyTrackingModifiers<Content: View>(to content: Content, geoHeight: CGFloat) -> some View {
        content
            .onChange(of: geoHeight) { _, newHeight in
                containerHeight = newHeight
                hasAppliedTrackingTarget = false
                if highlightedCharCount == 0 && smoothWordProgress == 0 {
                    scrollOffset = initialScrollOffset(containerHeight: newHeight)
                } else {
                    recalculateTracking(containerHeight: newHeight, force: !isListening)
                }
            }
            .onChange(of: highlightedCharCount) { _, _ in
                if isListening && !smoothScroll {
                    manualOffset = 0
                    recalculateTracking(containerHeight: containerHeight)
                }
            }
            .onChange(of: smoothWordProgress) { _, _ in
                if isListening && smoothScroll {
                    manualOffset = 0
                    recalculateTracking(containerHeight: containerHeight)
                }
            }
            .onChange(of: isListening) { _, listening in
                if listening {
                    manualOffset = 0
                    recalculateTracking(containerHeight: containerHeight)
                }
            }
            .onChange(of: words) { _, _ in
                handleWordsChanged()
            }
            .onChange(of: scrollPreservationRevision) { _, newRevision in
                handleScrollPreservationRevisionChanged(newRevision)
            }
    }

    private func applyLayoutResetModifiers<Content: View>(to content: Content) -> some View {
        content
            .onChange(of: font) { _, _ in
                resetAnchorMetricsAndRecalculate()
            }
            .onChange(of: lineSpacingMultiplier) { _, _ in
                resetAnchorMetricsAndRecalculate()
            }
            .onChange(of: horizontalMarginPercent) { _, _ in
                resetAnchorMetricsAndRecalculate()
            }
            .onChange(of: phoneticHintsRevision) { _, _ in
                manualOffset = 0
                stableTopLineCenter = nil
                stableLineAdvance = nil
                allowsNextBackwardTrackingUpdate = true
                hasAppliedTrackingTarget = false
                anchoredPhoneticHintsRevision = -1
            }
            .onChange(of: phoneticHints.count) { _, _ in
                manualOffset = 0
                stableTopLineCenter = nil
                stableLineAdvance = nil
                allowsNextBackwardTrackingUpdate = true
                hasAppliedTrackingTarget = false
                anchoredPhoneticHintsCount = -1
            }
            .onChange(of: lineSpacingOverride) { _, _ in
                manualOffset = 0
                stableTopLineCenter = nil
                stableLineAdvance = nil
                allowsNextBackwardTrackingUpdate = true
                hasAppliedTrackingTarget = false
                anchoredLayoutWidth = 0
                if highlightedCharCount == 0 && smoothWordProgress == 0 {
                    scrollOffset = initialScrollOffset(containerHeight: containerHeight)
                }
            }
            .onChange(of: paragraphSpacingOverride) { _, _ in
                manualOffset = 0
                stableTopLineCenter = nil
                stableLineAdvance = nil
                allowsNextBackwardTrackingUpdate = true
                hasAppliedTrackingTarget = false
                anchoredLayoutWidth = 0
            }
            .onChange(of: readingPosition) { _, _ in
                handleReadingPositionChanged()
            }
    }

    private func handleWordTap(_ charOffset: Int) {
        let tappedWordIndex = wordIndex(at: charOffset)
        manualOffset = 0
        if charOffset < highlightedCharCount {
            allowsNextBackwardTrackingUpdate = true
        }
        onWordTap?(charOffset)
        repositionTracking(toWordIndex: tappedWordIndex)
    }

    private func handleWordYPreferenceChange(_ positions: [Int: CGFloat], effectiveTextWidth: CGFloat) {
        let wasEmpty = wordYPositions.isEmpty
        let widthChanged = abs(anchoredLayoutWidth - effectiveTextWidth) > 0.5
        let spacingChanged = abs(anchoredLineSpacing - effectiveLineSpacing) > 0.5
        let paragraphLayoutChanged = anchoredParagraphBreakBeforeWordIndices
            != paragraphBreakBeforeWordIndices
        let hintsLayoutChanged = anchoredPhoneticHintsRevision != phoneticHintsRevision
            || anchoredPhoneticHintsCount != phoneticHints.count
        if widthChanged || spacingChanged || paragraphLayoutChanged || hintsLayoutChanged {
            hasAppliedTrackingTarget = false
        }
        captureStableLineMetrics(from: positions)
        wordYPositions = positions
        if pendingInlineEditReanchor, !positions.isEmpty {
            pendingInlineEditReanchor = false
            anchoredLayoutWidth = effectiveTextWidth
            anchoredLineSpacing = effectiveLineSpacing
            anchoredParagraphBreakBeforeWordIndices = paragraphBreakBeforeWordIndices
            anchoredPhoneticHintsRevision = phoneticHintsRevision
            anchoredPhoneticHintsCount = phoneticHints.count
            recalculateTracking(containerHeight: containerHeight, force: true)
            return
        }
        if (wasEmpty || widthChanged || spacingChanged || paragraphLayoutChanged || hintsLayoutChanged),
           !positions.isEmpty {
            anchoredLayoutWidth = effectiveTextWidth
            anchoredLineSpacing = effectiveLineSpacing
            anchoredParagraphBreakBeforeWordIndices = paragraphBreakBeforeWordIndices
            anchoredPhoneticHintsRevision = phoneticHintsRevision
            anchoredPhoneticHintsCount = phoneticHints.count
            recalculateTracking(containerHeight: containerHeight)
        }
    }

    private func handleWordsChanged() {
        if scrollPreservationRevision != lastWordsPreservationRevision {
            // Mid-take inline edit: keep scrollOffset, wordYPositions, and stable line
            // metrics intact so SwiftUI equal-PreferenceKey deduplication never leaves
            // wordYPositions empty or corrupts .nearTop anchor metrics.
            lastWordsPreservationRevision = scrollPreservationRevision
            manualOffset = 0
            pendingInlineEditReanchor = true
            return
        }
        scrollOffset = initialScrollOffset(containerHeight: containerHeight)
        manualOffset = 0
        wordYPositions = [:]
        stableTopLineCenter = nil
        stableLineAdvance = nil
        allowsNextBackwardTrackingUpdate = false
        hasAppliedTrackingTarget = false
        anchoredLayoutWidth = 0
        anchoredLineSpacing = 0
        anchoredParagraphBreakBeforeWordIndices = []
        anchoredPhoneticHintsRevision = 0
        anchoredPhoneticHintsCount = 0
    }

    private func handleScrollPreservationRevisionChanged(_ newRevision: Int) {
        guard newRevision != lastScrollPreservationRevision else { return }
        lastScrollPreservationRevision = newRevision
        manualOffset = 0
        pendingInlineEditReanchor = true
        inlineEditReanchorGeneration &+= 1
        let expectedGen = inlineEditReanchorGeneration

        // One-shot estimated jump if active word was manually scrolled out of the culling window.
        let targetWordIdx = smoothScroll
            ? max(0, min(Int(smoothWordProgress), max(0, words.count - 1)))
            : activeWordIndex()
        if wordYPositions[targetWordIdx] == nil, !words.isEmpty {
            let approxLineH = stableLineAdvance ?? ceil(font.ascender - font.descender + font.leading + 8)
            if let nearest = wordYPositions.min(by: { abs($0.key - targetWordIdx) < abs($1.key - targetWordIdx) }) {
                let estimatedY = nearest.value + CGFloat(targetWordIdx - nearest.key) * (approxLineH * 0.18)
                let anchor = readingPosition == .nearTop ? topReadingAnchor : containerHeight * 0.5
                scrollOffset = min(initialScrollOffset(containerHeight: containerHeight), anchor - max(0, estimatedY))
            }
        }

        // 50ms fallback handles identical-length edits that don't emit a new WordYPreferenceKey,
        // without prematurely cancelling the real post-layout preference re-anchor.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) {
            guard inlineEditReanchorGeneration == expectedGen, pendingInlineEditReanchor else { return }
            pendingInlineEditReanchor = false
            recalculateTracking(containerHeight: containerHeight, force: true)
        }
    }

    private func handleReadingPositionChanged() {
        manualOffset = 0
        stableTopLineCenter = nil
        stableLineAdvance = nil
        allowsNextBackwardTrackingUpdate = false
        hasAppliedTrackingTarget = false

        if let transitionDuration = readingPositionTransitionDuration {
            captureStableLineMetrics(from: wordYPositions)
            readingPositionAnimationGeneration &+= 1
            let generation = readingPositionAnimationGeneration
            isAnimatingReadingPositionChange = transitionDuration > 0

            if let animation = readingPositionTransitionAnimation {
                withAnimation(animation) {
                    recalculateTracking(containerHeight: containerHeight)
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + transitionDuration) {
                    guard generation == readingPositionAnimationGeneration else { return }
                    isAnimatingReadingPositionChange = false
                }
            } else {
                recalculateTracking(containerHeight: containerHeight)
            }
        } else {
            scrollOffset = initialScrollOffset(containerHeight: containerHeight)
            DispatchQueue.main.async {
                recalculateTracking(containerHeight: containerHeight)
            }
        }
    }

    private func handleScrollWheelDelta(_ delta: CGFloat, containerHeight height: CGFloat) {
        guard isScrollWheelEnabled else { return }
        let canScroll = smoothScroll ? isListening : !isListening
        guard canScroll else { return }

        if smoothScroll && !isUserScrolling {
            isUserScrolling = true
            onManualScroll?(true, 0)
        }

        let maxY = wordYPositions.values.max() ?? 0
        let maxUp = height * 0.5
        let maxDown = max(0, maxY - height * 0.5)

        let newOffset = manualOffset + delta
        let upperBound = maxUp
        let lowerBound = -maxDown

        if newOffset > upperBound {
            let over = newOffset - upperBound
            manualOffset = upperBound + over * 0.2
        } else if newOffset < lowerBound {
            let over = lowerBound - newOffset
            manualOffset = lowerBound - over * 0.2
        } else {
            manualOffset = newOffset
        }
    }

    private func handleScrollWheelEnd(containerHeight height: CGFloat) {
        if smoothScroll && isUserScrolling {
            let newProgress = wordProgressAtCurrentOffset()
            withAnimation(.easeOut(duration: 0.15)) {
                manualOffset = 0
            }
            isUserScrolling = false
            allowsNextBackwardTrackingUpdate = true
            onManualScroll?(false, newProgress)
        } else {
            let maxY = wordYPositions.values.max() ?? 0
            let upperBound = height * 0.5
            let lowerBound = -max(0, maxY - height * 0.5)

            if manualOffset > upperBound || manualOffset < lowerBound {
                withAnimation(.spring(response: 0.3, dampingFraction: 0.7)) {
                    manualOffset = min(upperBound, max(lowerBound, manualOffset))
                }
            }
        }
    }

    private func resetAnchorMetricsAndRecalculate() {
        manualOffset = 0
        stableTopLineCenter = nil
        stableLineAdvance = nil
        allowsNextBackwardTrackingUpdate = false
        hasAppliedTrackingTarget = false
        anchoredLayoutWidth = 0
        anchoredLineSpacing = 0
        if highlightedCharCount == 0 && smoothWordProgress == 0 {
            scrollOffset = initialScrollOffset(containerHeight: containerHeight)
        } else {
            recalculateTracking(containerHeight: containerHeight)
        }
    }

    /// Unified focal reading anchor Y shared across tracking, taps, manual-scroll resume,
    /// initial offset, and `EyeLineGuideOverlay` across all modes and display sizes.
    private func activeAnchorY(containerHeight: CGFloat, rowHeight: CGFloat) -> CGFloat {
        switch readingPosition {
        case .nearTop:
            if scrollOffset >= -0.5 && manualOffset >= -0.5 {
                return stableTopLineCenter ?? (rowHeight * 0.5)
            }
            return topReadingAnchor
        case .centered:
            if smoothScroll {
                // Keep bottom anchor safely inside viewport even at 96pt External Display font
                let bottomPad = max(20, rowHeight * 0.5 + 8)
                return max(rowHeight * 0.5 + 8, containerHeight - bottomPad)
            }
            return containerHeight * 0.5
        }
    }

    private func initialScrollOffset(containerHeight: CGFloat) -> CGFloat {
        switch readingPosition {
        case .centered:
            let anchor = activeAnchorY(containerHeight: containerHeight, rowHeight: uniformRowHeight)
            return anchor - uniformRowHeight * 0.5
        case .nearTop:
            return 0
        }
    }

    private func recalculateTracking(containerHeight: CGFloat, force: Bool = false) {
        if readingPosition == .nearTop {
            recalcTopWithPreviousLine(force: force)
            return
        }

        let anchor = activeAnchorY(containerHeight: containerHeight, rowHeight: uniformRowHeight)

        if smoothScroll {
            let wordIdx = Int(smoothWordProgress)
            let fraction = smoothWordProgress - Double(wordIdx)
            let clampedIdx = max(0, min(wordIdx, words.count - 1))
            guard let wordY = wordYPositions[clampedIdx] else { return }
            let nextY = wordYPositions[clampedIdx + 1] ?? wordY
            let interpolatedY = wordY + (nextY - wordY) * CGFloat(fraction)
            applyTrackingTarget(anchor - interpolatedY, force: force)
        } else {
            let wordIdx = activeWordIndex()
            if let wordY = wordYPositions[wordIdx] {
                applyTrackingTarget(anchor - wordY, force: force)
            }
        }
    }

    private func recalcTopWithPreviousLine(force: Bool = false) {
        if smoothScroll {
            let wordIdx = Int(smoothWordProgress)
            let fraction = smoothWordProgress - Double(wordIdx)
            let clampedIdx = max(0, min(wordIdx, words.count - 1))
            guard let wordY = wordYPositions[clampedIdx] else { return }
            let nextY = wordYPositions[clampedIdx + 1] ?? wordY
            let interpolatedY = wordY + (nextY - wordY) * CGFloat(fraction)
            let target = min(interpolatedY, topReadingAnchor) - interpolatedY
            applyTrackingTarget(target, force: force)
        } else {
            let wordIdx = activeWordIndex()
            guard let wordY = wordYPositions[wordIdx] else { return }
            let target = min(wordY, topReadingAnchor) - wordY
            applyTrackingTarget(target, force: force)
        }
    }

    private func repositionTracking(toWordIndex wordIndex: Int) {
        guard let wordY = wordYPositions[wordIndex] else { return }

        let target: CGFloat
        switch readingPosition {
        case .centered:
            let anchor = activeAnchorY(containerHeight: containerHeight, rowHeight: uniformRowHeight)
            target = anchor - wordY
        case .nearTop:
            target = min(wordY, topReadingAnchor) - wordY
        }

        applyTrackingTarget(target, force: true)
    }

    private var topReadingAnchor: CGFloat {
        let rowHeight = uniformRowHeight
        let fallbackAdvance = rowHeight + effectiveLineSpacing

        if readingPositionTransitionDuration != nil {
            return rowHeight * 0.5 + fallbackAdvance
        }

        let baseTop = (stableTopLineCenter ?? rowHeight * 0.5)
            - (stableTopLineCenter != nil ? stableLineZeroRubyOffset : 0)
        return baseTop + (stableLineAdvance ?? fallbackAdvance)
    }

    /// Capture actual row geometry only when word 0 is visible so mid-script culled lines
    /// never pollute `stableTopLineCenter`.
    private func captureStableLineMetrics(from positions: [Int: CGFloat]) {
        guard readingPosition == .nearTop,
              stableTopLineCenter == nil || stableLineAdvance == nil else { return }

        let positionedWords = positions.sorted { $0.value < $1.value }
        let measuredLines = positionedWords.reduce(into: [(y: CGFloat, wordIDs: [Int])]()) { result, entry in
            if let lastIndex = result.indices.last,
               abs(result[lastIndex].y - entry.value) <= 0.5 {
                result[lastIndex].wordIDs.append(entry.key)
            } else {
                result.append((y: entry.value, wordIDs: [entry.key]))
            }
        }
        guard let firstLine = measuredLines.first else { return }
        let rubyHeadroom: CGFloat = phoneticHints.isEmpty
            ? 0
            : PhoneticHintTypography.headroom(forBodyPointSize: font.pointSize)
        if stableTopLineCenter == nil, firstLine.wordIDs.contains(0) {
            let firstHasRuby = !phoneticHints.isEmpty && firstLine.wordIDs.contains { phoneticHints[$0] != nil }
            let word0LockedHeader: CGFloat
            if promptScript?.words.first?.isLocked == true {
                word0LockedHeader = DanteLockedBlockStyle.headerHeight(forPromptFontSize: font.pointSize)
            } else {
                word0LockedHeader = 0
            }
            stableTopLineCenter = max(uniformRowHeight * 0.5, firstLine.y - word0LockedHeader)
            stableLineZeroRubyOffset = firstHasRuby ? rubyHeadroom : 0
        }
        if stableLineAdvance == nil, measuredLines.count > 1 {
            let lockedLookup = promptScript?.words
            for index in 1..<measuredLines.count {
                let firstWordID = measuredLines[index].wordIDs.min() ?? -1
                guard !paragraphBreakBeforeWordIndices.contains(firstWordID) else { continue }
                if !phoneticHints.isEmpty,
                   measuredLines[index].wordIDs.contains(where: { phoneticHints[$0] != nil }) {
                    continue
                }
                if let words = lockedLookup,
                   firstWordID > 0,
                   firstWordID < words.count,
                   words[firstWordID].lockedBlockIndex != words[firstWordID - 1].lockedBlockIndex {
                    continue
                }
                stableLineAdvance = measuredLines[index].y - measuredLines[index - 1].y
                break
            }
        }
    }

    private func applyTrackingTarget(_ target: CGFloat, force: Bool = false) {
        if !hasAppliedTrackingTarget
            || target < scrollOffset - 1
            || allowsNextBackwardTrackingUpdate
            || force {
            scrollOffset = target
        }
        hasAppliedTrackingTarget = true
        allowsNextBackwardTrackingUpdate = false
    }

    private func wordIndex(at charOffset: Int) -> Int {
        if let script = promptScript, !script.words.isEmpty {
            for (idx, word) in script.words.enumerated() {
                if charOffset <= word.characterRange.upperBound { return idx }
            }
            return script.words.count - 1
        }
        var offset = 0
        for (index, word) in words.enumerated() {
            let end = offset + word.count
            if charOffset <= end { return index }
            offset = end + 1
        }
        return max(0, words.count - 1)
    }

    private func wordProgressAtCurrentOffset() -> Double {
        let trackingY = activeAnchorY(containerHeight: containerHeight, rowHeight: uniformRowHeight)
        let targetY = trackingY - (scrollOffset + manualOffset)

        let sorted = wordYPositions.sorted { $0.key < $1.key }
        guard !sorted.isEmpty else { return smoothWordProgress }

        for i in 0..<sorted.count {
            let (wordIdx, wordY) = sorted[i]
            if i + 1 < sorted.count {
                let (_, nextY) = sorted[i + 1]
                if targetY >= wordY && targetY <= nextY {
                    let frac = (nextY - wordY) > 0 ? Double(targetY - wordY) / Double(nextY - wordY) : 0
                    return Double(wordIdx) + frac
                }
            } else if targetY >= wordY {
                return Double(wordIdx)
            }
        }
        if targetY < (sorted.first?.value ?? 0) {
            return 0
        }
        return Double(words.count)
    }

    private func activeWordIndex() -> Int {
        if let script = promptScript, !script.words.isEmpty {
            for (i, word) in script.words.enumerated() {
                if highlightedCharCount <= word.characterRange.upperBound { return i }
            }
            return script.words.count - 1
        }
        var offset = 0
        for (i, word) in words.enumerated() {
            let end = offset + word.count
            if highlightedCharCount <= end { return i }
            offset = end + 1
        }
        return max(0, words.count - 1)
    }
}

// MARK: - Word Flow Layout

struct WordFlowLayoutSnapshot {
    let items: [WordItem]
    let lines: [[WordItem]]
    let paragraphPrefixCounts: [Int]
    let rubyPrefixCounts: [Int]
    let reservedHintWidths: [Int: CGFloat]
    let lineLockedBlockIndices: [Int32]
    let lineStartsLockedBlock: [Bool]
    let lineEndsLockedBlock: [Bool]
    let lockedHeaderPrefixCounts: [Int]
    let lockedFooterPrefixCounts: [Int]
}

struct WordFlowLayout: View {
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    let words: [String]
    let highlightedCharCount: Int
    let font: NSFont
    var highlightColor: Color = .white
    var cueColor: Color = .white
    var cueUnreadOpacity: Double = 0.2
    var cueReadOpacity: Double = 0.5
    var highlightWords: Bool = true

    static func resolvedReadWordOpacity(increasedContrast: Bool) -> Double {
        increasedContrast ? 0.60 : 0.45
    }

    private var readWordOpacity: Double {
        Self.resolvedReadWordOpacity(increasedContrast: increaseContrast || colorSchemeContrast == .increased)
    }
    var paragraphBreakBeforeWordIndices: Set<Int> = []
    var showParagraphDividerDots: Bool = true
    var lineSpacingOverride: CGFloat? = nil
    var paragraphSpacingOverride: CGFloat? = nil
    var centeredLines: Bool = false
    let containerWidth: CGFloat
    var onWordTap: ((Int) -> Void)? = nil
    var scrollOffset: CGFloat = 0
    var viewportHeight: CGFloat = 0

    // Appended ergonomics properties (all defaulted so existing tests & #if BENCHMARK compile unchanged)
    var promptScript: PromptScript? = nil
    var contentRevision: Int = 0
    var lineSpacingMultiplier: Double = ReadingErgonomicsBounds.defaultLineSpacing
    var emphasizedFont: NSFont? = nil
    var emphasisColor: Color = Color(red: 1.0, green: 0.84, blue: 0.04)

    // Custom pronunciation phonetic hints (`#39`, appended with defaults for backward compatibility)
    var phoneticHints: [Int: String] = [:]
    var phoneticHintsRevision: Int = 0
    var isDarkSurface: Bool = true
    var isTranslucentSurface: Bool = false
    var increaseContrast: Bool = false

    private var effectiveEmphasizedFont: NSFont {
        emphasizedFont ?? font
    }

    private var rubyFontSize: CGFloat {
        PhoneticHintTypography.fontSize(forBodyPointSize: font.pointSize)
    }

    private var rubyHeadroom: CGFloat {
        phoneticHints.isEmpty ? 0 : PhoneticHintTypography.headroom(forBodyPointSize: font.pointSize)
    }

    private var lineSpacing: CGFloat {
        if let override = lineSpacingOverride, override.isFinite {
            return max(0, override)
        }
        let intrinsicHeight = font.ascender - font.descender + font.leading
        return ReadingErgonomicsLayout.macOSLineSpacing(
            fontPointSize: font.pointSize,
            intrinsicLineHeight: intrinsicHeight,
            multiplier: lineSpacingMultiplier
        )
    }

    private var effectiveParagraphExtraSpacing: CGFloat {
        if let override = paragraphSpacingOverride, override.isFinite {
            return max(0, override)
        }
        return paragraphDividerExtraSpacing
    }

    private var lockedOverlayTokens: DanteLockedBlockStyle.OverlayTokens {
        DanteLockedBlockStyle.overlay(
            fontSize: font.pointSize,
            containerWidth: containerWidth,
            isDarkSurface: isDarkSurface,
            isTranslucentSurface: isTranslucentSurface,
            increaseContrast: increaseContrast
        )
    }

    private var lockedHorizontalLeadingInset: CGFloat {
        lockedOverlayTokens.railWidth + 10
    }

    private var lockedHorizontalTrailingInset: CGFloat {
        8
    }

    private var lockedHorizontalTotalInset: CGFloat {
        lockedHorizontalLeadingInset + lockedHorizontalTrailingInset
    }

    // Value-type 4-entry LRU cache: avoids per-redraw String allocations & sorted() calls,
    // omits lineSpacingMultiplier / lineSpacingOverride / paragraphSpacingOverride / centeredLines
    // (so live spacing & Smart Text Fit slider drags are 0ms), and prevents simultaneous
    // Notch + External Display overlays from thrashing a single slot.
    private struct LayoutCacheKey: Equatable {
        let fontName: String
        let fontSize: CGFloat
        let emphasizedFontName: String
        let emphasizedFontSize: CGFloat
        let containerWidthInt: Int
        let contentRevision: Int
        let wordCount: Int
        let paragraphBreakCount: Int
        let paragraphBreakHash: Int
        let emphasisCount: Int
        let headingCount: Int
        let phoneticHintsCount: Int
        let phoneticHintsRevision: Int
        let isTranslucentSurface: Bool
        let lockedBlockCount: Int
    }

    private final class LayoutCacheEntry {
        let key: LayoutCacheKey
        let words: [String]
        let paragraphBreaks: Set<Int>
        let emphasisRanges: [Range<Int>]
        let chapterHeadings: [PromptChapterHeading]
        let phoneticHints: [Int: String]
        let lockedBlocks: [PromptLockedBlock]
        let snapshot: WordFlowLayoutSnapshot

        init(
            key: LayoutCacheKey,
            words: [String],
            paragraphBreaks: Set<Int>,
            emphasisRanges: [Range<Int>],
            chapterHeadings: [PromptChapterHeading],
            phoneticHints: [Int: String],
            lockedBlocks: [PromptLockedBlock],
            snapshot: WordFlowLayoutSnapshot
        ) {
            self.key = key
            self.words = words
            self.paragraphBreaks = paragraphBreaks
            self.emphasisRanges = emphasisRanges
            self.chapterHeadings = chapterHeadings
            self.phoneticHints = phoneticHints
            self.lockedBlocks = lockedBlocks
            self.snapshot = snapshot
        }
    }

    private static var _cacheLRU: [LayoutCacheEntry] = []
    private static let maxCacheEntries = 4

    func computeLayoutSnapshot() -> WordFlowLayoutSnapshot {
        cachedLayout()
    }

    internal func cachedLayout() -> WordFlowLayoutSnapshot {
        let effEmpFont = effectiveEmphasizedFont
        let currentEmphasisRanges = promptScript?.emphasisRanges ?? []
        let currentChapterHeadings = promptScript?.chapterHeadings ?? []
        let currentLockedBlocks = promptScript?.lockedBlocks ?? []
        let key = LayoutCacheKey(
            fontName: font.fontName,
            fontSize: font.pointSize,
            emphasizedFontName: effEmpFont.fontName,
            emphasizedFontSize: effEmpFont.pointSize,
            containerWidthInt: Int(containerWidth),
            contentRevision: contentRevision,
            wordCount: words.count,
            paragraphBreakCount: paragraphBreakBeforeWordIndices.count,
            paragraphBreakHash: paragraphBreakBeforeWordIndices.hashValue,
            emphasisCount: currentEmphasisRanges.count,
            headingCount: currentChapterHeadings.count,
            phoneticHintsCount: phoneticHints.count,
            phoneticHintsRevision: phoneticHintsRevision,
            isTranslucentSurface: isTranslucentSurface,
            lockedBlockCount: currentLockedBlocks.count
        )

        if let hitIndex = Self._cacheLRU.firstIndex(where: { entry in
            guard entry.key == key else { return false }
            if contentRevision != 0 {
                if phoneticHints.isEmpty || phoneticHintsRevision != 0 {
                    return true
                }
                return entry.phoneticHints == phoneticHints
            }
            return entry.words == words
                && entry.paragraphBreaks == paragraphBreakBeforeWordIndices
                && entry.emphasisRanges == currentEmphasisRanges
                && entry.chapterHeadings == currentChapterHeadings
                && (phoneticHints.isEmpty || entry.phoneticHints == phoneticHints)
                && entry.lockedBlocks == currentLockedBlocks
        }) {
            let entry = Self._cacheLRU[hitIndex]
            if hitIndex != 0 {
                Self._cacheLRU.remove(at: hitIndex)
                Self._cacheLRU.insert(entry, at: 0)
            }
            return entry.snapshot
        }

        let items = buildItems()
        let (lines, reservedHintWidths) = buildLines(items: items)
        let lineCount = lines.count

        var paragraphPrefixCounts = [0]
        paragraphPrefixCounts.reserveCapacity(lineCount + 1)

        let hasHints = !phoneticHints.isEmpty
        var rubyPrefixCounts: [Int] = hasHints ? [0] : []
        if hasHints {
            rubyPrefixCounts.reserveCapacity(lineCount + 1)
        }

        var lineLockedBlockIndices: [Int32] = []
        lineLockedBlockIndices.reserveCapacity(lineCount)
        for line in lines {
            lineLockedBlockIndices.append(line.first?.lockedBlockIndex ?? -1)
        }

        var lineStartsLockedBlock = Array(repeating: false, count: lineCount)
        var lineEndsLockedBlock = Array(repeating: false, count: lineCount)
        var lockedHeaderPrefixCounts = [0]
        lockedHeaderPrefixCounts.reserveCapacity(lineCount + 1)
        var lockedFooterPrefixCounts = [0]
        lockedFooterPrefixCounts.reserveCapacity(lineCount + 1)

        for idx in 0..<lineCount {
            let blockIdx = lineLockedBlockIndices[idx]
            let prevBlockIdx: Int32 = idx > 0 ? lineLockedBlockIndices[idx - 1] : -1
            let nextBlockIdx: Int32 = (idx + 1) < lineCount ? lineLockedBlockIndices[idx + 1] : -1

            let startsLocked = blockIdx >= 0 && blockIdx != prevBlockIdx
            let endsLocked = blockIdx >= 0 && blockIdx != nextBlockIdx
            lineStartsLockedBlock[idx] = startsLocked
            lineEndsLockedBlock[idx] = endsLocked

            let beginsParagraph = lines[idx].first.map {
                paragraphBreakBeforeWordIndices.contains($0.id)
            } ?? false
            paragraphPrefixCounts.append(
                paragraphPrefixCounts[idx] + (beginsParagraph ? 1 : 0)
            )
            lockedHeaderPrefixCounts.append(
                lockedHeaderPrefixCounts[idx] + (startsLocked ? 1 : 0)
            )
            lockedFooterPrefixCounts.append(
                lockedFooterPrefixCounts[idx] + (endsLocked ? 1 : 0)
            )
            if hasHints {
                let lineHasHint = lines[idx].contains { phoneticHints[$0.id] != nil }
                rubyPrefixCounts.append(
                    rubyPrefixCounts[rubyPrefixCounts.count - 1] + (lineHasHint ? 1 : 0)
                )
            }
        }

        let snapshot = WordFlowLayoutSnapshot(
            items: items,
            lines: lines,
            paragraphPrefixCounts: paragraphPrefixCounts,
            rubyPrefixCounts: rubyPrefixCounts,
            reservedHintWidths: reservedHintWidths,
            lineLockedBlockIndices: lineLockedBlockIndices,
            lineStartsLockedBlock: lineStartsLockedBlock,
            lineEndsLockedBlock: lineEndsLockedBlock,
            lockedHeaderPrefixCounts: lockedHeaderPrefixCounts,
            lockedFooterPrefixCounts: lockedFooterPrefixCounts
        )
        let shouldRetainHintsForEquality = (contentRevision == 0 || phoneticHintsRevision == 0) && !phoneticHints.isEmpty

        let entry = LayoutCacheEntry(
            key: key,
            words: contentRevision == 0 ? words : [],
            paragraphBreaks: contentRevision == 0 ? paragraphBreakBeforeWordIndices : [],
            emphasisRanges: contentRevision == 0 ? currentEmphasisRanges : [],
            chapterHeadings: contentRevision == 0 ? currentChapterHeadings : [],
            phoneticHints: shouldRetainHintsForEquality ? phoneticHints : [:],
            lockedBlocks: contentRevision == 0 ? currentLockedBlocks : [],
            snapshot: snapshot
        )
        Self._cacheLRU.insert(entry, at: 0)
        if Self._cacheLRU.count > Self.maxCacheEntries {
            Self._cacheLRU.removeLast()
        }
        return snapshot
    }

    func nextWordIndex(items: [WordItem]) -> Int {
        var low = 0, high = items.count
        while low < high {
            let mid = (low + high) / 2
            if highlightedCharCount < items[mid].charOffset + items[mid].letterCount {
                high = mid
            } else {
                low = mid + 1
            }
        }
        while low < items.count, items[low].isAnnotation { low += 1 }
        return low < items.count ? items[low].id : -1
    }

    private func isRightToLeft(items: [WordItem]) -> Bool {
        if let script = promptScript {
            return script.direction == .rightToLeft
        }
        for item in items where !item.isAnnotation {
            switch textBaseDirection(in: item.word) {
            case .rightToLeft:
                return true
            case .leftToRight:
                return false
            case .natural:
                continue
            }
        }
        return false
    }

    var body: some View {
        let snapshot = cachedLayout()
        let items = snapshot.items
        let lines = snapshot.lines
        let paragraphPrefixCounts = snapshot.paragraphPrefixCounts
        let rubyPrefixCounts = snapshot.rubyPrefixCounts
        let reservedHintWidths = snapshot.reservedHintWidths
        let lockedHeaderPrefixCounts = snapshot.lockedHeaderPrefixCounts
        let lockedFooterPrefixCounts = snapshot.lockedFooterPrefixCounts
        let nextIdx = nextWordIndex(items: items)
        let totalLines = lines.count
        let rtl = isRightToLeft(items: items)
        let horizontalAlignment: HorizontalAlignment = centeredLines ? .center : (rtl ? .trailing : .leading)
        let frameAlignment: Alignment = centeredLines ? .center : (rtl ? .trailing : .leading)
        let paragraphGap = effectiveParagraphExtraSpacing
        let rubyGap = rubyHeadroom
        let hasRubyLines = !rubyPrefixCounts.isEmpty
        let lockedTokens = lockedOverlayTokens
        let lockedHeaderHeight = lockedTokens.headerHeight
        let lockedBottomPad: CGFloat = 6

        let baseRowHeight = ceil(font.ascender - font.descender + font.leading)
        let empRowHeight = ceil(
            effectiveEmphasizedFont.ascender
                - effectiveEmphasizedFont.descender
                + effectiveEmphasizedFont.leading
        )
        let rowHeight = max(1, max(baseRowHeight, empRowHeight))
        let lineH = max(1, rowHeight + lineSpacing)

        let lineTop: (Int) -> CGFloat = { lineIndex in
            CGFloat(lineIndex) * lineH
                + CGFloat(paragraphPrefixCounts[lineIndex]) * paragraphGap
                + (hasRubyLines ? CGFloat(rubyPrefixCounts[lineIndex]) * rubyGap : 0)
                + CGFloat(lockedHeaderPrefixCounts[lineIndex]) * lockedHeaderHeight
                + CGFloat(lockedFooterPrefixCounts[lineIndex]) * lockedBottomPad
        }
        let totalContentHeight = max(0, lineTop(totalLines) - lineSpacing)

        let canCull = viewportHeight > 0 && totalLines > 0
        let buffer: CGFloat = 400
        let startLine: Int = {
            guard canCull else { return 0 }
            let visibleMinY = -scrollOffset - buffer
            var lo = 0
            var hi = totalLines
            while lo < hi {
                let mid = (lo + hi) / 2
                if lineTop(mid + 1) < visibleMinY {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return min(lo, totalLines)
        }()
        let endLine: Int = {
            guard canCull else { return totalLines }
            let visibleMaxY = viewportHeight - scrollOffset + buffer
            var lo = startLine
            var hi = totalLines
            while lo < hi {
                let mid = (lo + hi) / 2
                if lineTop(mid) < visibleMaxY {
                    lo = mid + 1
                } else {
                    hi = mid
                }
            }
            return max(startLine, min(lo, totalLines))
        }()

        // For RTL scripts (Arabic, Hebrew, Persian, Urdu), flip the layout direction
        // so words within each line flow right-to-left instead of left-to-right.
        VStack(alignment: horizontalAlignment, spacing: lineSpacing) {
            if startLine > 0 {
                Color.clear.frame(
                    height: max(0, lineTop(startLine) - lineSpacing)
                )
            }

            ForEach(startLine..<endLine, id: \.self) { lineIdx in
                let beginsParagraph = paragraphPrefixCounts[lineIdx + 1]
                    > paragraphPrefixCounts[lineIdx]
                let lineHasRuby = hasRubyLines && (rubyPrefixCounts[lineIdx + 1] > rubyPrefixCounts[lineIdx])
                let topParagraphPad: CGFloat = beginsParagraph ? paragraphGap : 0
                let topRubyPad: CGFloat = lineHasRuby ? rubyGap : 0
                let isLockedLine = snapshot.lineLockedBlockIndices[lineIdx] >= 0
                let startsLocked = snapshot.lineStartsLockedBlock[lineIdx]
                let endsLocked = snapshot.lineEndsLockedBlock[lineIdx]
                let topExtra = topParagraphPad + topRubyPad + (startsLocked ? lockedHeaderHeight : 0)
                let bottomExtra: CGFloat = endsLocked ? lockedBottomPad : 0

                HStack(alignment: .firstTextBaseline, spacing: 0) {
                    ForEach(lines[lineIdx], id: \.id) { item in
                        wordView(
                            for: item,
                            isNextWord: item.id == nextIdx,
                            reservedWidth: reservedHintWidths[item.id],
                            isRightToLeft: rtl
                        )
                        .id(item.id)
                    }
                }
                .padding(.leading, isLockedLine ? lockedHorizontalLeadingInset : 0)
                .padding(.trailing, isLockedLine ? lockedHorizontalTrailingInset : 0)
                .frame(
                    maxWidth: .infinity,
                    minHeight: rowHeight,
                    maxHeight: rowHeight,
                    alignment: centeredLines ? .center : .leading
                )
                .padding(.top, topExtra)
                .padding(.bottom, bottomExtra)
                .background {
                    if isLockedLine {
                        let cardTopOffset: CGFloat = beginsParagraph ? paragraphGap : 0
                        let seamTopExtend: CGFloat = startsLocked ? 0 : (lineSpacing * 0.5 + 0.5)
                        let seamBottomExtend: CGFloat = endsLocked ? 0 : (lineSpacing * 0.5 + 0.5)
                        let topCardPadding: CGFloat = startsLocked ? cardTopOffset : -seamTopExtend
                        ZStack(alignment: .leading) {
                            Rectangle()
                                .fill(lockedTokens.cardBackground.swiftUIColor)
                            Rectangle()
                                .fill(lockedTokens.railColor.swiftUIColor)
                                .frame(width: lockedTokens.railWidth)
                        }
                        .padding(.top, topCardPadding)
                        .padding(.bottom, -seamBottomExtend)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if startsLocked {
                        HStack(spacing: 4) {
                            Image(systemName: "lock.fill")
                                .font(.system(size: max(8, lockedTokens.badgeFontSize - 1), weight: .bold))
                            Text(lockedTokens.badgeLabel)
                                .font(.system(size: lockedTokens.badgeFontSize, weight: .bold, design: .rounded))
                                .tracking(0.5)
                                .lineLimit(1)
                        }
                        .foregroundStyle(lockedTokens.badgeForeground.swiftUIColor)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(
                            lockedTokens.badgeBackground.swiftUIColor,
                            in: Capsule()
                        )
                        .overlay(
                            Capsule()
                                .strokeBorder(lockedTokens.badgeBorder.swiftUIColor, lineWidth: 1)
                        )
                        .padding(.leading, lockedHorizontalLeadingInset)
                        .padding(.top, (beginsParagraph ? paragraphGap : 0) + 3)
                        .allowsHitTesting(false)
                        .accessibilityLabel("Locked sponsor block. Read verbatim.")
                    }
                }
                .overlay(alignment: .top) {
                    if beginsParagraph && showParagraphDividerDots && !startsLocked {
                        HStack(spacing: paragraphDividerDotSpacing) {
                            ForEach(0..<3, id: \.self) { _ in
                                Circle()
                                    .fill(highlightColor.opacity(paragraphDividerDotOpacity))
                                    .frame(
                                        width: paragraphDividerDotSize,
                                        height: paragraphDividerDotSize
                                    )
                            }
                        }
                        .offset(
                            y: (
                                paragraphGap
                                    - lineSpacing
                                    - paragraphDividerDotSize
                            ) * 0.5
                        )
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    }
                }
                .environment(\.layoutDirection, rtl ? .rightToLeft : .leftToRight)
            }

            if endLine < totalLines {
                Color.clear.frame(
                    height: max(0, totalContentHeight - lineTop(endLine))
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: frameAlignment)
        .coordinateSpace(name: "flowLayout")
    }

    @ViewBuilder
    private func wordView(
        for item: WordItem,
        isNextWord: Bool,
        reservedWidth: CGFloat?,
        isRightToLeft: Bool
    ) -> some View {
        let wordLen = item.word.count
        let charsIntoWord = highlightedCharCount - item.charOffset
        let litCount = max(0, min(wordLen, charsIntoWord))
        let letterCount = item.letterCount
        let isFullyLit = litCount >= letterCount
        let isCurrentWord = isNextWord || (charsIntoWord >= 0 && !isFullyLit)

        let baseView = wordText(
            for: item,
            isFullyLit: isFullyLit,
            isCurrentWord: isCurrentWord
        )

        let anchoredWord = baseView
            .background(
                GeometryReader { wordGeo in
                    Color.clear.preference(
                        key: WordYPreferenceKey.self,
                        value: [item.id: wordGeo.frame(in: .named("flowLayout")).midY]
                    )
                }
            )

        if let hint = phoneticHints[item.id], !hint.isEmpty {
            let rgb = PhoneticHintTypography.resolvedRGB(
                isDarkSurface: isDarkSurface,
                isTranslucentSurface: isTranslucentSurface
            )
            let opacity = PhoneticHintTypography.opacity(
                isRead: isFullyLit,
                isCurrentWord: isCurrentWord,
                isTracking: highlightWords
            )
            let hintColor = Color(red: rgb.red, green: rgb.green, blue: rgb.blue).opacity(opacity)
            let maxHintWidth = min(containerWidth, max(reservedWidth ?? 0, min(containerWidth * 0.45, 260)))

            anchoredWord
                .frame(
                    minWidth: reservedWidth,
                    alignment: .center
                )
                .overlay(alignment: .top) {
                    Text(hint)
                        .font(.system(size: rubyFontSize, weight: .medium))
                        .tracking(rubyFontSize * 0.02)
                        .foregroundStyle(hintColor)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .padding(.horizontal, isTranslucentSurface ? 4 : 0)
                        .padding(.vertical, isTranslucentSurface ? 1 : 0)
                        .background {
                            if isTranslucentSurface {
                                let pillOpacity = (highlightWords && isFullyLit && !isCurrentWord) ? 0.14 : 0.36
                                Capsule()
                                    .fill(
                                        (isDarkSurface ? Color.black : Color.white)
                                            .opacity(pillOpacity)
                                    )
                            }
                        }
                        .frame(maxWidth: maxHintWidth)
                        .fixedSize(horizontal: false, vertical: true)
                        .offset(y: -(rubyHeadroom - 1))
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    onWordTap?(item.charOffset)
                }
        } else {
            anchoredWord
                .contentShape(Rectangle())
                .onTapGesture {
                    onWordTap?(item.charOffset)
                }
        }
    }

    private func wordText(for item: WordItem, isFullyLit: Bool, isCurrentWord: Bool) -> Text {
        let display = item.displayString

        // Chapter headings (`# Heading`): distinct accented chapter label, never spoken
        if item.isChapterHeading {
            let opacity = !highlightWords ? 0.85 : (isFullyLit ? 0.42 : 0.88)
            return Text(display)
                .font(Font(effectiveEmphasizedFont))
                .foregroundStyle(emphasisColor.opacity(opacity))
        }

        // Standard annotations (`[stage cues]` / emoji-only)
        if item.isAnnotation {
            let annotationColor: Color = !highlightWords
                ? cueColor.opacity(cueUnreadOpacity)
                : (isFullyLit ? cueColor.opacity(cueReadOpacity) : cueColor.opacity(cueUnreadOpacity))
            let annotationText = Text(item.word)
                .font(Font(font).italic())
                .foregroundStyle(annotationColor)
            if item.hasTrailingSpace {
                let trailingGap = item.word.hasSuffix("]") ? "\u{200A} " : " "
                return Text("\(annotationText)\(Text(trailingGap).font(Font(font)))")
            }
            return annotationText
        }

        // Fast path: non-emphasized spoken word
        if item.emphasisSubranges.isEmpty {
            if !highlightWords {
                return Text(display)
                    .font(Font(font))
                    .foregroundStyle(highlightColor)
            }
            let dimColor: Color = isCurrentWord ? highlightColor.opacity(0.70) : highlightColor
            let wordColor: Color = isFullyLit ? highlightColor.opacity(readWordOpacity) : dimColor
            return Text(display)
                .font(Font(font))
                .foregroundStyle(wordColor)
                .underline(isCurrentWord, color: wordColor)
        }

        // Emphasized spoken word (`**bold**`)
        let empOpacity: Double = !highlightWords
            ? 1.0
            : (isFullyLit ? readWordOpacity : (isCurrentWord ? 0.78 : 1.0))
        let empResolvedColor = emphasisColor.opacity(empOpacity)
        // WCAG 1.4.1 non-color differentiation when the active typeface has no distinct bold face (e.g. OpenDyslexic3)
        let needsNonColorCue = effectiveEmphasizedFont.fontName == font.fontName

        // Whole-word emphasis fast path (plain Text, zero AttributedString overhead)
        if item.isWholeWordEmphasized {
            let showUnderline = (highlightWords && isCurrentWord) || needsNonColorCue
            let underlineColor = (highlightWords && isCurrentWord)
                ? empResolvedColor
                : empResolvedColor.opacity(0.65)
            return Text(display)
                .font(Font(effectiveEmphasizedFont))
                .foregroundStyle(empResolvedColor)
                .underline(showUnderline, color: underlineColor)
        }

        // Partial-word emphasis (e.g. `**now**!`): AttributedString for exact subranges
        let baseOpacity: Double = !highlightWords
            ? 1.0
            : (isFullyLit ? readWordOpacity : (isCurrentWord ? 0.70 : 1.0))
        var attributed = AttributedString(display)
        attributed.font = Font(font)
        attributed.foregroundColor = highlightColor.opacity(baseOpacity)
        if highlightWords && isCurrentWord {
            attributed.underlineStyle = .single
        }
        let wordChars = item.word
        for subrange in item.emphasisSubranges {
            let lo = max(0, min(subrange.lowerBound, wordChars.count))
            let hi = max(lo, min(subrange.upperBound, wordChars.count))
            guard hi > lo else { continue }
            let startIdx = attributed.index(attributed.startIndex, offsetByCharacters: lo)
            let endIdx = attributed.index(attributed.startIndex, offsetByCharacters: hi)
            attributed[startIdx..<endIdx].font = Font(effectiveEmphasizedFont)
            attributed[startIdx..<endIdx].foregroundColor = empResolvedColor
            if needsNonColorCue {
                attributed[startIdx..<endIdx].underlineStyle = .single
            }
        }
        return Text(attributed)
    }

    func buildItems() -> [WordItem] {
        if let script = promptScript, script.words.count == words.count {
            var items: [WordItem] = []
            items.reserveCapacity(script.words.count)
            for word in script.words {
                let letters = max(1, word.text.filter { $0.isLetter || $0.isNumber }.count)
                items.append(
                    WordItem(
                        id: word.id,
                        word: word.text,
                        charOffset: word.characterRange.lowerBound,
                        isAnnotation: word.isAnnotation,
                        letterCount: letters,
                        hasTrailingSpace: word.hasTrailingSpace,
                        emphasisSubranges: word.emphasisSubranges,
                        isChapterHeading: word.isChapterHeading,
                        lockedBlockIndex: word.lockedBlockIndex.map(Int32.init) ?? -1
                    )
                )
            }
            return items
        }

        var items: [WordItem] = []
        items.reserveCapacity(words.count)
        var offset = 0
        let annotationFlags = SpeechTextAlignment.annotationFlags(for: words)
        for (i, word) in words.enumerated() {
            let isAnnotation = annotationFlags[i] || Self.isAnnotationWord(word)
            let letters = max(1, word.filter { $0.isLetter || $0.isNumber }.count)
            items.append(
                WordItem(
                    id: i,
                    word: word,
                    charOffset: offset,
                    isAnnotation: isAnnotation,
                    letterCount: letters
                )
            )
            offset += word.count + 1
        }
        return items
    }

    static func isAnnotationWord(_ word: String) -> Bool {
        if word.hasPrefix("[") && word.hasSuffix("]") { return true }
        let stripped = word.filter { $0.isLetter || $0.isNumber }
        if stripped.isEmpty { return true }
        return false
    }

    private func buildLines(items: [WordItem]) -> (lines: [[WordItem]], reservedHintWidths: [Int: CGFloat]) {
        var lines: [[WordItem]] = [[]]
        var currentLineWidth: CGFloat = 0
        let effEmpFont = effectiveEmphasizedFont
        let spaceWidth = (" " as NSString).size(withAttributes: [.font: font]).width
        let empSpaceWidth = (" " as NSString).size(withAttributes: [.font: effEmpFont]).width
        let lockedWidthLimit = max(40, containerWidth - lockedHorizontalTotalInset)
        var widths: [String: CGFloat] = [:]
        var emphasizedWidths: [String: CGFloat] = [:]
        var prevLockedBlockIndex: Int32 = -1

        let hasHints = !phoneticHints.isEmpty
        let rubyAttrs: [NSAttributedString.Key: Any] = hasHints
            ? [
                .font: NSFont.systemFont(ofSize: rubyFontSize, weight: .medium),
                .kern: rubyFontSize * 0.02
            ]
            : [:]
        let pillExtraPadding: CGFloat = isTranslucentSurface ? 10 : 0
        var rubyWidths: [String: CGFloat] = [:]
        var reservedHintWidths: [Int: CGFloat] = [:]

        for (index, item) in items.enumerated() {
            let isLockedTransition = index > 0 && item.lockedBlockIndex != prevLockedBlockIndex
            if (paragraphBreakBeforeWordIndices.contains(item.id) || isLockedTransition),
               !lines[lines.count - 1].isEmpty {
                lines.append([])
                currentLineWidth = 0
            }
            let useEmpFont = !item.emphasisSubranges.isEmpty || item.isChapterHeading
            let trailing = item.hasTrailingSpace ? (useEmpFont ? empSpaceWidth : spaceWidth) : 0
            let wordWidth: CGFloat
            if useEmpFont {
                if let cached = emphasizedWidths[item.word] {
                    wordWidth = cached + trailing
                } else {
                    let measured = (item.word as NSString).size(withAttributes: [.font: effEmpFont]).width
                    emphasizedWidths[item.word] = measured
                    wordWidth = measured + trailing
                }
            } else {
                let italicOverhang: CGFloat = (item.isAnnotation && item.word.hasSuffix("]"))
                    ? ceil(font.pointSize * 0.14)
                    : 0
                if let cached = widths[item.word] {
                    wordWidth = cached + italicOverhang + trailing
                } else {
                    let measured = (item.word as NSString).size(withAttributes: [.font: font]).width
                    widths[item.word] = measured
                    wordWidth = measured + italicOverhang + trailing
                }
            }

            let lineWidthLimit = item.isLocked ? lockedWidthLimit : containerWidth
            var layoutWidth = wordWidth
            if hasHints, let hint = phoneticHints[item.id], !hint.isEmpty {
                let measuredHint: CGFloat
                if let cached = rubyWidths[hint] {
                    measuredHint = cached
                } else {
                    let w = ceil((hint as NSString).size(withAttributes: rubyAttrs).width)
                    rubyWidths[hint] = w
                    measuredHint = w
                }
                let desired = measuredHint + pillExtraPadding + PhoneticHintTypography.horizontalGutter
                let maxReserved = min(lineWidthLimit, max(wordWidth * 1.5, lineWidthLimit * 0.45))
                let capped = min(desired, maxReserved)
                if capped > wordWidth {
                    layoutWidth = capped
                    reservedHintWidths[item.id] = capped
                }
            }

            if currentLineWidth + layoutWidth > lineWidthLimit && !lines[lines.count - 1].isEmpty {
                lines.append([])
                currentLineWidth = 0
            }
            lines[lines.count - 1].append(item)
            currentLineWidth += layoutWidth
            prevLockedBlockIndex = item.lockedBlockIndex
        }
        return (lines, reservedHintWidths)
    }
}

// MARK: - Elapsed Time

struct ElapsedTimeView: View {
    let fontSize: CGFloat
    var color: Color = .white.opacity(0.55)
    var anchorDate: Date? = nil
    var isHolding: Bool = false
    var isRunning: Bool = true

    @State private var startDate = Date()

    static func formattedElapsed(since startDate: Date, at now: Date) -> String {
        let elapsed = max(0, Int(now.timeIntervalSince(startDate)))
        let minutes = elapsed / 60
        let seconds = elapsed % 60
        return String(format: "%02d:%02d", minutes, seconds)
    }

    private static func accessibilityElapsedValue(seconds totalSeconds: Int) -> String {
        let elapsed = max(0, totalSeconds)
        let minutes = elapsed / 60
        let seconds = elapsed % 60
        let minuteUnit = minutes == 1 ? "minute" : "minutes"
        let secondUnit = seconds == 1 ? "second" : "seconds"
        return "\(minutes) \(minuteUnit) \(seconds) \(secondUnit)"
    }

    var body: some View {
        let holding = isHolding || !isRunning
        let effectiveStart = anchorDate ?? startDate
        Group {
            if holding {
                Text("00:00")
                    .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                    .monospacedDigit()
                    .foregroundStyle(color)
                    .accessibilityLabel("Elapsed time")
                    .accessibilityValue(Self.accessibilityElapsedValue(seconds: 0))
            } else {
                TimelineView(.periodic(from: effectiveStart, by: 1)) { context in
                    let elapsed = max(0, Int(context.date.timeIntervalSince(effectiveStart)))
                    Text(Self.formattedElapsed(since: effectiveStart, at: context.date))
                        .font(.system(size: fontSize, weight: .medium, design: .monospaced))
                        .monospacedDigit()
                        .foregroundStyle(color)
                        .accessibilityLabel("Elapsed time")
                        .accessibilityValue(Self.accessibilityElapsedValue(seconds: elapsed))
                }
            }
        }
        .onChange(of: holding) { oldValue, newValue in
            if oldValue && !newValue {
                startDate = Date()
            }
        }
    }
}

// MARK: - Audio Waveform + Progress

struct AudioWaveformProgressView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let levels: [CGFloat]
    let progress: Double // 0.0 to 1.0
    var activeColor: Color = DantePalette(colorScheme: .dark).accent
    var inactiveColor: Color = .white.opacity(0.16)
    var maxBars: Int? = nil

    private var sampledLevels: [CGFloat] {
        guard let maxBars, maxBars > 0, levels.count > maxBars else {
            return levels
        }
        let step = Double(levels.count - 1) / Double(max(1, maxBars - 1))
        return (0..<maxBars).map { i in
            let index = min(levels.count - 1, Int((Double(i) * step).rounded()))
            return levels[index]
        }
    }

    var body: some View {
        let displayLevels = sampledLevels
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(displayLevels.enumerated()), id: \.offset) { index, level in
                let barProgress = Double(index) / Double(max(1, displayLevels.count - 1))
                let isLit = barProgress <= progress

                RoundedRectangle(cornerRadius: 1.5)
                    .fill(isLit ? activeColor : inactiveColor)
                    .frame(width: 3, height: max(3, level * 26))
                    .animation(reduceMotion ? nil : .easeOut(duration: 0.08), value: level)
            }
        }
    }
}

// Keep the old one for backward compat
struct AudioWaveformView: View {
    let levels: [CGFloat]
    var color: Color = .white

    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(Array(levels.enumerated()), id: \.offset) { _, level in
                RoundedRectangle(cornerRadius: 1.5)
                    .fill(color.opacity(0.4 + Double(level) * 0.6))
                    .frame(width: 3, height: max(3, level * 28 + 3))
                    .animation(.easeOut(duration: 0.08), value: level)
            }
        }
    }
}

// MARK: - Scroll Wheel Handler

struct ScrollWheelView: NSViewRepresentable {
    var onScroll: (CGFloat) -> Void
    var onScrollEnd: (() -> Void)?

    init(onScroll: @escaping (CGFloat) -> Void, onScrollEnd: (() -> Void)? = nil) {
        self.onScroll = onScroll
        self.onScrollEnd = onScrollEnd
    }

    func makeNSView(context: Context) -> ScrollWheelNSView {
        let view = ScrollWheelNSView()
        view.onScroll = onScroll
        view.onScrollEnd = onScrollEnd
        return view
    }

    func updateNSView(_ nsView: ScrollWheelNSView, context: Context) {
        nsView.onScroll = onScroll
        nsView.onScrollEnd = onScrollEnd
    }
}

class ScrollWheelNSView: NSView {
    var onScroll: ((CGFloat) -> Void)?
    var onScrollEnd: (() -> Void)?
    private var scrollMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil && scrollMonitor == nil {
            scrollMonitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { [weak self] event in
                guard let self, let window = self.window else { return event }
                if event.window == window {
                    let delta = event.scrollingDeltaY
                    let scaled = event.hasPreciseScrollingDeltas ? delta : delta * 10
                    self.onScroll?(scaled)

                    if event.phase == .ended || event.momentumPhase == .ended {
                        self.onScrollEnd?()
                    }
                }
                return event
            }
        }
    }

    override func removeFromSuperview() {
        if let monitor = scrollMonitor {
            NSEvent.removeMonitor(monitor)
            scrollMonitor = nil
        }
        super.removeFromSuperview()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        return nil
    }
}

#if BENCHMARK
extension WordFlowLayout {
    /// The work `body` does on every redraw before it lays out the visible
    /// lines: the layout-cache check, the next-word scan and the RTL check
    /// (benchmarks/PLAN.md #4).
    static func benchPerRedrawCost(
        words: [String], highlightedCharCount: Int, font: NSFont,
        paragraphBreaks: Set<Int>, containerWidth: CGFloat
    ) {
        let layout = WordFlowLayout(
            words: words, highlightedCharCount: highlightedCharCount, font: font,
            paragraphBreakBeforeWordIndices: paragraphBreaks, containerWidth: containerWidth
        )
        let snapshot = layout.cachedLayout()
        _ = layout.nextWordIndex(items: snapshot.items)
        _ = layout.isRightToLeft(items: snapshot.items)
    }
}
#endif

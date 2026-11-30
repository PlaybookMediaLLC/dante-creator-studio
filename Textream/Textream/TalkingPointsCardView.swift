//
//  TalkingPointsCardView.swift
//  Dante for Creators
//
//  Three-tier height-adaptive Talking Points / Cue Cards view for macOS Notch,
//  Floating, Fullscreen, External Display, and Settings preview surfaces.
//  Renders cleanly down to 24pt (Floating 100pt min-height) with section badge,
//  card pacing timer + non-color overtime iconography, sub-bullets, and next-card peek.
//

import AppKit
import Foundation
import SwiftUI

struct TalkingPointsCardView: View {
    let deck: TalkingPointsDeck
    let activeCardIndex: Int
    let cardElapsedSeconds: Int
    let fontSize: CGFloat
    let fontFamilyPreset: FontFamilyPreset
    let textColor: Color
    let cueColor: Color
    let showNextPreview: Bool
    let isInteractive: Bool
    let onPreviousCard: (() -> Void)?
    let onNextCard: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }

    init(
        deck: TalkingPointsDeck,
        activeCardIndex: Int,
        cardElapsedSeconds: Int,
        fontSize: CGFloat = NotchSettings.shared.teleprompterFontSize,
        fontFamilyPreset: FontFamilyPreset = NotchSettings.shared.fontFamilyPreset,
        textColor: Color = NotchSettings.shared.fontColorPreset.color,
        cueColor: Color = NotchSettings.shared.cueColorPreset.color,
        showNextPreview: Bool = NotchSettings.shared.talkingPointsShowNextPreview,
        isInteractive: Bool = true,
        onPreviousCard: (() -> Void)? = nil,
        onNextCard: (() -> Void)? = nil
    ) {
        self.deck = deck
        self.activeCardIndex = activeCardIndex
        self.cardElapsedSeconds = cardElapsedSeconds
        self.fontSize = fontSize
        self.fontFamilyPreset = fontFamilyPreset
        self.textColor = textColor
        self.cueColor = cueColor
        self.showNextPreview = showNextPreview
        self.isInteractive = isInteractive
        self.onPreviousCard = onPreviousCard
        self.onNextCard = onNextCard
    }

    private var activeCard: TalkingPointCard? {
        guard deck.cards.indices.contains(activeCardIndex) else { return deck.cards.first }
        return deck.cards[activeCardIndex]
    }

    private var nextCard: TalkingPointCard? {
        let nextIdx = activeCardIndex + 1
        guard deck.cards.indices.contains(nextIdx) else { return nil }
        return deck.cards[nextIdx]
    }

    private func urgencyColor(for timer: TalkingPointsTimerState) -> Color {
        switch timer.urgency {
        case .normal:   return palette.accent
        case .warning:  return palette.statusWarning
        case .overtime: return palette.statusDanger
        }
    }

    private func urgencyIcon(for timer: TalkingPointsTimerState) -> String? {
        switch timer.urgency {
        case .normal:   return nil
        case .warning:  return "clock.badge.exclamationmark"
        case .overtime: return "exclamationmark.triangle.fill"
        }
    }

    private func cardFont(size: CGFloat, weight: NSFont.Weight) -> Font {
        Font(fontFamilyPreset.font(size: size, weight: weight))
    }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            if let card = activeCard {
                let timer = TalkingPointsTimerState(
                    targetDurationSeconds: card.targetDurationSeconds,
                    elapsedSeconds: cardElapsedSeconds
                )
                let tint = urgencyColor(for: timer)
                Group {
                    if height < 64 {
                        ultraCompactCard(card: card, timer: timer, tint: tint, height: height)
                    } else if height < 145 {
                        compactCard(card: card, timer: timer, tint: tint, height: height)
                    } else {
                        standardCard(card: card, timer: timer, tint: tint, height: height)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .contentShape(Rectangle())
                .onTapGesture {
                    if isInteractive {
                        onNextCard?()
                    }
                }
            } else {
                Text("No talking points")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(textColor.opacity(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }

    // MARK: - Tier 1: Ultra-compact (< 64pt — supports Floating 100pt min-height down to 24pt)

    private func ultraCompactCard(
        card: TalkingPointCard,
        timer: TalkingPointsTimerState,
        tint: Color,
        height: CGFloat
    ) -> some View {
        let labelSize = min(13, max(10, height * 0.45))
        return VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(spacing: 6) {
                Text("\(card.index + 1)/\(max(1, deck.cards.count))")
                    .font(.system(size: max(9, labelSize - 2), weight: .semibold, design: .monospaced))
                    .foregroundStyle(tint)

                Text(card.headline)
                    .font(cardFont(size: labelSize, weight: .semibold))
                    .foregroundStyle(textColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 4)

                HStack(spacing: 3) {
                    if let icon = urgencyIcon(for: timer) {
                        Image(systemName: icon)
                            .font(.system(size: max(9, labelSize - 2), weight: .semibold))
                    }
                    Text(timer.formattedDisplay)
                        .font(.system(size: max(9.5, labelSize - 1.5), weight: .semibold, design: .monospaced))
                }
                .foregroundStyle(tint)
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Card timer")
                .accessibilityValue(timer.accessibilityValue)
            }
            .padding(.horizontal, 8)
            .padding(.vertical, height < 36 ? 2 : 4)
            Spacer(minLength: 0)

            progressBar(progress: timer.progress, tint: tint, height: 2)
        }
    }

    // MARK: - Tier 2: Compact (64pt ..< 145pt)

    private func compactCard(
        card: TalkingPointCard,
        timer: TalkingPointsTimerState,
        tint: Color,
        height: CGFloat
    ) -> some View {
        let headlineSize = min(fontSize, max(13, (height - 32) * 0.55))
        return VStack(alignment: .leading, spacing: 5) {
            cardHeaderRow(card: card, timer: timer, tint: tint, compact: true)
            progressBar(progress: timer.progress, tint: tint, height: 3)

            Text(card.headline)
                .font(cardFont(size: headlineSize, weight: .bold))
                .foregroundStyle(textColor)
                .lineLimit(2)
                .minimumScaleFactor(0.7)
                .frame(maxWidth: .infinity, alignment: .leading)

            if !card.stageCues.isEmpty && height >= 105 {
                Text(card.stageCues.joined(separator: " "))
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(cueColor.opacity(0.75))
                    .lineLimit(1)
            }

            Spacer(minLength: 0)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }

    // MARK: - Tier 3: Standard / Fullscreen / External (>= 145pt)

    private func standardCard(
        card: TalkingPointCard,
        timer: TalkingPointsTimerState,
        tint: Color,
        height: CGFloat
    ) -> some View {
        let isLargeStage = height >= 320
        let headlineSize = isLargeStage ? max(fontSize, min(64, height * 0.085)) : min(fontSize * 1.05, 30)
        let subBulletSize = isLargeStage ? max(18, headlineSize * 0.55) : max(12.5, headlineSize * 0.62)

        return VStack(alignment: .leading, spacing: isLargeStage ? 14 : 8) {
            cardHeaderRow(card: card, timer: timer, tint: tint, compact: false)
            progressBar(progress: timer.progress, tint: tint, height: isLargeStage ? 5 : 3)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: isLargeStage ? 12 : 6) {
                    Text(card.headline)
                        .font(cardFont(size: headlineSize, weight: .bold))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if !card.stageCues.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(card.stageCues.enumerated()), id: \.offset) { _, cue in
                                    Text(cue)
                                        .font(.system(size: isLargeStage ? 16 : 11, weight: .semibold))
                                        .foregroundStyle(cueColor)
                                        .padding(.horizontal, 7)
                                        .padding(.vertical, 2)
                                        .background(
                                            Capsule()
                                                .fill(cueColor.opacity(0.16))
                                        )
                                }
                            }
                        }
                    }

                    if !card.subBullets.isEmpty {
                        VStack(alignment: .leading, spacing: isLargeStage ? 8 : 4) {
                            ForEach(card.subBullets) { bullet in
                                HStack(alignment: .top, spacing: 7) {
                                    Text(bullet.indentLevel >= 2 ? "◦" : "•")
                                        .font(.system(size: subBulletSize, weight: .bold))
                                        .foregroundStyle(tint.opacity(0.9))
                                    Text(bullet.displayText)
                                        .font(cardFont(size: subBulletSize, weight: .medium))
                                        .foregroundStyle(textColor.opacity(0.86))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.leading, CGFloat(max(0, bullet.indentLevel - 1)) * 14)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            if showNextPreview, let upcoming = nextCard {
                HStack(spacing: 6) {
                    Text("Up next")
                        .font(.system(size: isLargeStage ? 14 : 10.5, weight: .semibold))
                        .foregroundStyle(textColor.opacity(0.45))
                    Text(upcoming.headline)
                        .font(.system(size: isLargeStage ? 15 : 11, weight: .medium))
                        .foregroundStyle(textColor.opacity(0.62))
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Spacer(minLength: 4)
                }
                .padding(.top, 2)
            }

            if isInteractive && deck.cards.count > 1 && (onPreviousCard != nil || onNextCard != nil) {
                HStack(spacing: 8) {
                    if let onPreviousCard {
                        Button(action: onPreviousCard) {
                            Label("Prev", systemImage: "chevron.left")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(textColor.opacity(activeCardIndex > 0 ? 0.88 : 0.35))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .fill(textColor.opacity(0.10))
                                )
                        }
                        .buttonStyle(.plain)
                        .disabled(activeCardIndex == 0)
                    }
                    Spacer(minLength: 4)
                    if let onNextCard {
                        Button(action: onNextCard) {
                            HStack(spacing: 4) {
                                Text("Next")
                                Image(systemName: "chevron.right")
                            }
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(textColor.opacity(activeCardIndex + 1 < deck.cards.count ? 0.92 : 0.45))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(textColor.opacity(0.14))
                            )
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
        .padding(.horizontal, isLargeStage ? 28 : 12)
        .padding(.vertical, isLargeStage ? 18 : 8)
    }

    // MARK: - Shared Header & Progress Bar

    private func cardHeaderRow(
        card: TalkingPointCard,
        timer: TalkingPointsTimerState,
        tint: Color,
        compact: Bool
    ) -> some View {
        HStack(spacing: 6) {
            if let section = card.sectionTitle, !section.isEmpty {
                Text(section)
                    .font(.system(size: compact ? 10 : 11, weight: .semibold))
                    .foregroundStyle(textColor.opacity(0.84))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Capsule()
                            .fill(textColor.opacity(0.12))
                    )
            }

            Text("\(card.index + 1) / \(max(1, deck.cards.count))")
                .font(.system(size: compact ? 10 : 11, weight: .semibold, design: .monospaced))
                .foregroundStyle(textColor.opacity(0.65))

            Spacer(minLength: 4)

            HStack(spacing: 4) {
                if let icon = urgencyIcon(for: timer) {
                    Image(systemName: icon)
                        .font(.system(size: compact ? 10 : 11, weight: .semibold))
                }
                Text(timer.compactWarningBadge ?? timer.formattedDisplay)
                    .font(.system(size: compact ? 10.5 : 11.5, weight: .semibold, design: .monospaced))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                Capsule()
                    .fill(tint.opacity(timer.urgency == .normal ? 0.14 : 0.22))
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel("Card timer")
            .accessibilityValue(timer.accessibilityValue)
        }
    }

    private func progressBar(progress: Double, tint: Color, height: CGFloat) -> some View {
        GeometryReader { barGeo in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(textColor.opacity(0.16))
                Capsule()
                    .fill(tint)
                    .frame(width: barGeo.size.width * CGFloat(min(1, max(0, progress))))
                    .animation(.linear(duration: 0.25), value: progress)
            }
        }
        .frame(height: height)
    }
}

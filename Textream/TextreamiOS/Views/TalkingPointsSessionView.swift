//
//  TalkingPointsSessionView.swift
//  Dante for Creators (iOS / iPadOS)
//
//  Talking Points cue-card stage view for iOS Read, Record, Mirror, and Outer
//  Display surfaces. Applies mirroring only to visual card text while keeping
//  swipe gestures and Prev/Next touch targets unmirrored and >= 44×44pt.
//

import Foundation
import SwiftUI
import UIKit

struct TalkingPointsSessionView: View {
    let deck: TalkingPointsDeck
    let activeCardIndex: Int
    let elapsedSeconds: TimeInterval
    let fontFamily: PromptFontFamily
    let fontSize: PromptFontSize
    let textColor: Color
    let cueColor: Color
    let mirrorEnabled: Bool
    let mirrorAxis: PromptMirrorAxis
    let topOverlayClearance: CGFloat
    let bottomOverlayClearance: CGFloat
    let allowsInteractiveNavigation: Bool
    let onPreviousCard: () -> Void
    let onNextCard: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var activeCard: TalkingPointCard? {
        guard deck.cards.indices.contains(activeCardIndex) else { return nil }
        return deck.cards[activeCardIndex]
    }

    private var nextCard: TalkingPointCard? {
        let next = activeCardIndex + 1
        guard deck.cards.indices.contains(next) else { return nil }
        return deck.cards[next]
    }

    var body: some View {
        ZStack {
            if let card = activeCard {
                visualCardContent(card: card)
                    .scaleEffect(
                        x: mirrorEnabled ? mirrorAxis.scaleX : 1,
                        y: mirrorEnabled ? mirrorAxis.scaleY : 1
                    )
                    .padding(.top, max(16, topOverlayClearance + 10))
                    .padding(.bottom, max(24, bottomOverlayClearance + (allowsInteractiveNavigation ? 66 : 16)))
                    .padding(.horizontal, 20)
            } else {
                Text("Add bullets or paragraphs to use Talking Points.")
                    .font(.headline)
                    .foregroundStyle(.white.opacity(0.75))
                    .multilineTextAlignment(.center)
                    .padding(32)
            }

            if allowsInteractiveNavigation && deck.cards.count > 1 {
                VStack {
                    Spacer()
                    navigationBar
                        .padding(.horizontal, 20)
                        .padding(.bottom, max(12, bottomOverlayClearance + 10))
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .simultaneousGesture(cardSwipeGesture)
        .accessibilityIdentifier("iosTalkingPointsStage")
    }

    private var cardSwipeGesture: some Gesture {
        DragGesture(minimumDistance: 24, coordinateSpace: .local)
            .onEnded { value in
                guard allowsInteractiveNavigation, deck.cards.count > 1 else { return }
                let translation = CGPoint(x: value.translation.width, y: value.translation.height)
                let velocity = CGPoint(
                    x: value.predictedEndTranslation.width - value.translation.width,
                    y: value.predictedEndTranslation.height - value.translation.height
                )
                guard abs(value.translation.width) > 48,
                      PromptScrollSpeedAdjustment.isHorizontalSwipe(velocity: velocity, translation: translation) else {
                    return
                }
                if value.translation.width < 0 {
                    onNextCard()
                } else {
                    onPreviousCard()
                }
            }
    }

    @ViewBuilder
    private func visualCardContent(card: TalkingPointCard) -> some View {
        let timerState = TalkingPointsTimerState(
            targetDurationSeconds: card.targetDurationSeconds,
            elapsedSeconds: Int(max(0, elapsedSeconds).rounded(.down))
        )
        let timerTint = urgencyColor(for: timerState.urgency)

        VStack(alignment: .leading, spacing: 14) {
            // Header strip: section pill + card index + per-card timer
            HStack(spacing: 8) {
                if let section = card.sectionTitle, !section.isEmpty {
                    Text(section.uppercased())
                        .font(.caption.weight(.bold))
                        .tracking(0.8)
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 9)
                        .padding(.vertical, 4)
                        .background(palette.accent.opacity(0.22), in: Capsule())
                        .lineLimit(1)
                }

                Text("\(card.index + 1) / \(deck.cards.count)")
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.white.opacity(0.75))

                Spacer(minLength: 6)

                HStack(spacing: 5) {
                    if timerState.urgency == .warning {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2.weight(.bold))
                    } else if timerState.urgency == .overtime {
                        Image(systemName: "clock.badge.exclamationmark.fill")
                            .font(.caption2.weight(.bold))
                    } else {
                        Image(systemName: "timer")
                            .font(.caption2.weight(.semibold))
                    }
                    Text(timerState.formattedDisplay)
                        .font(.subheadline.weight(.bold).monospacedDigit())
                }
                .foregroundStyle(timerTint)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(timerTint.opacity(0.18), in: Capsule())
                .accessibilityElement(children: .combine)
                .accessibilityLabel("Card timer")
                .accessibilityValue(timerState.accessibilityValue)
            }

            // Card progress bar
            GeometryReader { barGeo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(.white.opacity(0.16))
                    Capsule()
                        .fill(timerTint)
                        .frame(width: barGeo.size.width * CGFloat(min(1, max(0, timerState.progress))))
                }
            }
            .frame(height: 5)

            ScrollView(.vertical, showsIndicators: false) {
                VStack(alignment: .leading, spacing: 14) {
                    // Main bullet headline
                    Text(card.headline)
                        .font(fontFamily.swiftUIFont(size: min(44, max(24, fontSize.pointSize * 0.85)), weight: .bold))
                        .foregroundStyle(textColor)
                        .fixedSize(horizontal: false, vertical: true)

                    // Stage cues (e.g., [smile], [pause] — already include brackets from parser)
                    if !card.stageCues.isEmpty {
                        ScrollView(.horizontal, showsIndicators: false) {
                            HStack(spacing: 6) {
                                ForEach(Array(card.stageCues.enumerated()), id: \.offset) { _, cue in
                                    Text(cue)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(cueColor)
                                        .padding(.horizontal, 8)
                                        .padding(.vertical, 3)
                                        .background(cueColor.opacity(0.16), in: Capsule())
                                }
                            }
                        }
                    }

                    // Sub-bullets
                    if !card.subBullets.isEmpty {
                        VStack(alignment: .leading, spacing: 10) {
                            ForEach(card.subBullets) { bullet in
                                HStack(alignment: .top, spacing: 10) {
                                    Circle()
                                        .fill(textColor.opacity(0.7))
                                        .frame(width: 7, height: 7)
                                        .padding(.top, 9)
                                    Text(bullet.displayText)
                                        .font(fontFamily.swiftUIFont(size: min(30, max(18, fontSize.pointSize * 0.58)), weight: .medium))
                                        .foregroundStyle(textColor.opacity(0.92))
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                .padding(.leading, CGFloat(max(0, bullet.indentLevel - 1)) * 16)
                            }
                        }
                        .padding(.top, 2)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }

            // Upcoming card preview
            if let next = nextCard, !dynamicTypeSize.isAccessibilitySize {
                HStack(spacing: 8) {
                    Text("UP NEXT")
                        .font(.caption2.weight(.bold))
                        .tracking(0.8)
                        .foregroundStyle(.white.opacity(0.55))
                    Text(next.headline)
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.white.opacity(0.75))
                        .lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .padding(18)
        .background(.black.opacity(0.54), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 20, style: .continuous)
                .strokeBorder(.white.opacity(0.15), lineWidth: 1)
        )
    }

    private var navigationBar: some View {
        HStack(spacing: 12) {
            Button(action: onPreviousCard) {
                Label("Prev", systemImage: "chevron.left")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .frame(minWidth: 88, minHeight: 44)
                    .background(.ultraThinMaterial, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(activeCardIndex <= 0)
            .opacity(activeCardIndex <= 0 ? 0.4 : 1)
            .accessibilityLabel("Previous card")
            .accessibilityIdentifier("talkingPointsPrevCardButton")

            Spacer()

            Button(action: onNextCard) {
                HStack(spacing: 6) {
                    Text("Next")
                    Image(systemName: "chevron.right")
                }
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(minWidth: 88, minHeight: 44)
                .background(palette.accent, in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(activeCardIndex + 1 >= deck.cards.count)
            .opacity(activeCardIndex + 1 >= deck.cards.count ? 0.4 : 1)
            .accessibilityLabel("Next card")
            .accessibilityIdentifier("talkingPointsNextCardButton")
        }
    }

    private func urgencyColor(for urgency: TalkingPointsTimerUrgency) -> Color {
        switch urgency {
        case .normal:   return palette.accent
        case .warning:  return palette.statusWarning
        case .overtime: return palette.statusDanger
        }
    }
}

/// Unmirrored, non-interactive Talking Points display for iPhone Duo's outer screen.
struct OuterDisplayTalkingPointsView: View {
    let controller: PromptSessionController
    let settings: PromptDisplaySettings

    var body: some View {
        TalkingPointsSessionView(
            deck: controller.talkingPointsDeck,
            activeCardIndex: controller.activeCardIndex,
            elapsedSeconds: controller.cardElapsedSeconds,
            fontFamily: controller.configuration.fontFamily,
            fontSize: settings.fontSize,
            textColor: controller.configuration.textColor.color,
            cueColor: controller.configuration.cueColor.color,
            mirrorEnabled: false,
            mirrorAxis: .horizontal,
            topOverlayClearance: 4,
            bottomOverlayClearance: 4,
            allowsInteractiveNavigation: false,
            onPreviousCard: {},
            onNextCard: {}
        )
        .opacity(controller.isPreRollActive ? 0.25 : 1)
        .allowsHitTesting(false)
        .accessibilityIdentifier("outerDisplayTalkingPoints")
    }
}

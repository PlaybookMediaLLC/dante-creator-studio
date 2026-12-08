//
//  SectionRuntimeBudgetBar.swift
//  Dante for Creators
//
//  Shared cross-platform SwiftUI stacked section runtime budget bar (`#41`).
//  Strictly macOS 14+ / iOS 16+ / Swift 5.9 & Swift 6 strict-concurrency compatible
//  so `benchmarks/speech-tracking` compiles cleanly alongside macOS (`Textream`)
//  and iOS (`TextreamiOS`) targets.
//

import Foundation
import SwiftUI

#if os(macOS)
import AppKit
#endif

// MARK: - Cool/Neutral Categorical Section Palette

nonisolated enum SectionSegmentPalette {
    /// Dedicated cool/neutral categorical hues for healthy sections, reserving
    /// amber/red (`palette.statusWarningText` / `palette.statusDanger`) strictly
    /// for budget overruns (WCAG 1.4.1 & 1.4.11 >= 3:1 non-text contrast).
    nonisolated static let colorCount = 5

    static func color(forIndex index: Int, isDark: Bool, increasedContrast: Bool) -> Color {
        let slot = ((index % colorCount) + colorCount) % colorCount
        if isDark {
            switch slot {
            case 0: // Cobalt Blue
                return increasedContrast
                    ? Color(red: 118.0 / 255.0, green: 152.0 / 255.0, blue: 255.0 / 255.0)
                    : Color(red: 92.0 / 255.0, green: 130.0 / 255.0, blue: 252.0 / 255.0)
            case 1: // Teal
                return increasedContrast
                    ? Color(red: 78.0 / 255.0, green: 230.0 / 255.0, blue: 210.0 / 255.0)
                    : Color(red: 45.0 / 255.0, green: 212.0 / 255.0, blue: 191.0 / 255.0)
            case 2: // Indigo Violet
                return increasedContrast
                    ? Color(red: 196.0 / 255.0, green: 165.0 / 255.0, blue: 255.0 / 255.0)
                    : Color(red: 167.0 / 255.0, green: 139.0 / 255.0, blue: 250.0 / 255.0)
            case 3: // Sky Cyan
                return increasedContrast
                    ? Color(red: 102.0 / 255.0, green: 205.0 / 255.0, blue: 255.0 / 255.0)
                    : Color(red: 56.0 / 255.0, green: 189.0 / 255.0, blue: 248.0 / 255.0)
            default: // Cool Slate
                return increasedContrast
                    ? Color(red: 180.0 / 255.0, green: 196.0 / 255.0, blue: 214.0 / 255.0)
                    : Color(red: 148.0 / 255.0, green: 163.0 / 255.0, blue: 184.0 / 255.0)
            }
        } else {
            switch slot {
            case 0: // Cobalt Blue (>= 4.5:1 on surfaceHover)
                return increasedContrast
                    ? Color(red: 29.0 / 255.0, green: 78.0 / 255.0, blue: 216.0 / 255.0)
                    : Color(red: 37.0 / 255.0, green: 99.0 / 255.0, blue: 235.0 / 255.0)
            case 1: // Deep Teal (#0F766E resting / #115E59 high-contrast — >= 4.5:1 on surfaceHover)
                return increasedContrast
                    ? Color(red: 17.0 / 255.0, green: 94.0 / 255.0, blue: 89.0 / 255.0)
                    : Color(red: 15.0 / 255.0, green: 118.0 / 255.0, blue: 110.0 / 255.0)
            case 2: // Indigo Violet
                return increasedContrast
                    ? Color(red: 91.0 / 255.0, green: 33.0 / 255.0, blue: 182.0 / 255.0)
                    : Color(red: 109.0 / 255.0, green: 40.0 / 255.0, blue: 217.0 / 255.0)
            case 3: // Deep Sky (#0369A1 resting / #075985 high-contrast — >= 4.5:1 on surfaceHover)
                return increasedContrast
                    ? Color(red: 7.0 / 255.0, green: 89.0 / 255.0, blue: 133.0 / 255.0)
                    : Color(red: 3.0 / 255.0, green: 105.0 / 255.0, blue: 161.0 / 255.0)
            default: // Cool Slate
                return increasedContrast
                    ? Color(red: 51.0 / 255.0, green: 65.0 / 255.0, blue: 85.0 / 255.0)
                    : Color(red: 71.0 / 255.0, green: 85.0 / 255.0, blue: 105.0 / 255.0)
            }
        }
    }
}

// MARK: - Section Runtime Budget Bar

struct SectionRuntimeBudgetBar: View, Equatable {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @ScaledMetric(relativeTo: .caption2) private var swatchSize: CGFloat = 6

    let breakdown: SectionDurationBreakdown
    let activeSegmentID: String?
    let showOverBudgetBadge: Bool
    let compact: Bool
    let onSelectSegment: (SectionDurationSegment) -> Void

    @State private var hoveredSegmentID: String? = nil
    @State private var hoveredBarTooltip: String? = nil

    init(
        breakdown: SectionDurationBreakdown,
        activeSegmentID: String?,
        showOverBudgetBadge: Bool = false,
        compact: Bool = false,
        onSelectSegment: @escaping (SectionDurationSegment) -> Void
    ) {
        self.breakdown = breakdown
        self.activeSegmentID = activeSegmentID
        self.showOverBudgetBadge = showOverBudgetBadge
        self.compact = compact
        self.onSelectSegment = onSelectSegment
    }

    nonisolated static func == (lhs: SectionRuntimeBudgetBar, rhs: SectionRuntimeBudgetBar) -> Bool {
        lhs.breakdown == rhs.breakdown
            && lhs.activeSegmentID == rhs.activeSegmentID
            && lhs.showOverBudgetBadge == rhs.showOverBudgetBadge
            && lhs.compact == rhs.compact
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var prefersIncreasedContrast: Bool {
        #if os(macOS)
        return colorSchemeContrast == .increased
            || NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
        #else
        return colorSchemeContrast == .increased
        #endif
    }

    private var barHeight: CGFloat {
        compact ? 8 : 8
    }

    private var isMultiPage: Bool {
        breakdown.pageCount > 1
    }

    /// Validated hovered segment ID — ignores stale IDs after edits/script switches so
    /// the bar never stays stuck dimmed if `.ended` hover wasn't delivered.
    private var validHoveredSegment: SectionDurationSegment? {
        guard let hoveredSegmentID else { return nil }
        return breakdown.segments.first { $0.id == hoveredSegmentID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 4 : 6) {
            stackedBarTrack
            legendRow
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("sectionRuntimeBudgetBar")
    }

    // MARK: - Stacked Proportional Bar (Canvas + Overlay Tap/Hover)

    private var stackedBarTrack: some View {
        // Pre-capture ALL palette & environment values strictly outside the escaping Canvas closure
        // so Dark Mode / Increased Contrast redraws never read @Environment outside View.body.
        let resolvedPalette = palette
        let trackRadius: CGFloat = barHeight / 2
        let isDark = resolvedPalette.isDark
        let increasedContrast = prefersIncreasedContrast
        let dangerColor = resolvedPalette.statusDanger
        let canvasBg = resolvedPalette.canvasBackground
        let trackBg = resolvedPalette.surfaceHover
        let textPrimaryColor = resolvedPalette.textPrimary
        let placeholderFill = resolvedPalette.textTertiary.opacity(increasedContrast ? 0.65 : 0.45)
        let borderColor = increasedContrast ? resolvedPalette.borderStrong : resolvedPalette.borderSubtle
        let hatchColor = isDark
            ? canvasBg.opacity(0.62)
            : Color.white.opacity(0.52)
        let activeID = activeSegmentID
        let hoveredID = validHoveredSegment?.id
        let currentBreakdown = breakdown

        return Canvas { context, size in
            let width = Double(size.width)
            let height = Double(size.height)
            guard width > 1, height > 0 else { return }

            let trackRect = CGRect(x: 0, y: 0, width: size.width, height: size.height)
            let trackPath = Path(roundedRect: trackRect, cornerRadius: trackRadius)
            context.fill(trackPath, with: .color(trackBg))

            let layout = SectionBarLayoutSolver.solve(
                breakdown: currentBreakdown,
                availableWidth: width,
                gap: 2.0,
                minSegmentWidth: 6.0
            )

            let segmentCorner = min(trackRadius, 3.0)
            for rect in layout.rects {
                let cgRect = CGRect(
                    x: CGFloat(rect.x),
                    y: 0,
                    width: CGFloat(rect.width),
                    height: size.height
                )
                guard cgRect.width > 0.25 else { continue }

                let isHighlighted = (rect.segment.id == hoveredID) || (rect.segment.id == activeID)
                let baseColor: Color
                if layout.isOutlineOnlyPlaceholder {
                    baseColor = placeholderFill
                } else if rect.exceedsBudget {
                    baseColor = dangerColor
                } else {
                    baseColor = SectionSegmentPalette.color(
                        forIndex: rect.colorIndex,
                        isDark: isDark,
                        increasedContrast: increasedContrast
                    )
                }

                let fillOpacity: Double
                if layout.isOutlineOnlyPlaceholder {
                    fillOpacity = 1.0
                } else if isHighlighted || increasedContrast {
                    fillOpacity = 1.0
                } else if hoveredID != nil {
                    fillOpacity = 0.78
                } else {
                    fillOpacity = 0.94
                }

                let segPath = Path(roundedRect: cgRect, cornerRadius: segmentCorner)
                context.fill(segPath, with: .color(baseColor.opacity(fillOpacity)))

                // Non-color WCAG 1.4.1 diagonal hatch cue on over-budget segments
                if rect.exceedsBudget && !layout.isOutlineOnlyPlaceholder {
                    var hatched = context
                    hatched.clip(to: segPath)
                    var hatchPath = Path()
                    let step: CGFloat = 5.0
                    let startX = cgRect.minX - cgRect.height
                    var x = startX
                    while x < cgRect.maxX + cgRect.height {
                        hatchPath.move(to: CGPoint(x: x, y: cgRect.maxY))
                        hatchPath.addLine(to: CGPoint(x: x + cgRect.height, y: cgRect.minY))
                        x += step
                    }
                    hatched.stroke(
                        hatchPath,
                        with: .color(hatchColor),
                        lineWidth: 1.25
                    )
                }

                if increasedContrast || isHighlighted {
                    let strokeWidth: CGFloat = increasedContrast ? 1.0 : 0.75
                    let insetRect = cgRect.insetBy(dx: strokeWidth * 0.5, dy: strokeWidth * 0.5)
                    if insetRect.width > 0.5 && insetRect.height > 0.5 {
                        let insetPath = Path(roundedRect: insetRect, cornerRadius: max(0, segmentCorner - strokeWidth * 0.5))
                        context.stroke(
                            insetPath,
                            with: .color(isHighlighted ? textPrimaryColor.opacity(0.75) : borderColor),
                            lineWidth: strokeWidth
                        )
                    }
                }
            }

            // Crisp haloed vertical preset cap marker line when over budget
            if let capX = layout.capLineX {
                let clampedX = CGFloat(min(max(capX, 2.0), max(2.0, width - 2.0)))
                let haloRect = CGRect(x: clampedX - 2.0, y: 0, width: 4.0, height: size.height)
                context.fill(Path(haloRect), with: .color(canvasBg.opacity(0.92)))
                let markerRect = CGRect(x: clampedX - 1.0, y: 0, width: 2.0, height: size.height)
                context.fill(Path(markerRect), with: .color(textPrimaryColor))
            }
        }
        .frame(height: barHeight)
        .frame(maxWidth: .infinity)
        #if os(iOS)
        .padding(.vertical, 8)
        #else
        .padding(.vertical, 4)
        #endif
        .contentShape(Rectangle())
        .overlay {
            GeometryReader { proxy in
                Color.clear
                    .contentShape(Rectangle())
                    .onTapGesture(count: 1, coordinateSpace: .local) { location in
                        let layout = SectionBarLayoutSolver.solve(
                            breakdown: breakdown,
                            availableWidth: Double(proxy.size.width),
                            gap: 2.0,
                            minSegmentWidth: 6.0
                        )
                        if let tapped = layout.segment(atX: Double(location.x), tolerance: 4.0) {
                            onSelectSegment(tapped)
                        }
                    }
                    #if os(macOS)
                    .onContinuousHover(coordinateSpace: .local) { phase in
                        switch phase {
                        case .active(let location):
                            let layout = SectionBarLayoutSolver.solve(
                                breakdown: breakdown,
                                availableWidth: Double(proxy.size.width),
                                gap: 2.0,
                                minSegmentWidth: 6.0
                            )
                            let hitRect = layout.rect(atX: Double(location.x), tolerance: 0.0)
                            let nextID = hitRect?.segment.id
                            if hoveredSegmentID != nextID {
                                hoveredSegmentID = nextID
                            }
                            let nextTip: String? = hitRect.map { rect in
                                if rect.isCoalescedTail && rect.coalescedCount > 1 {
                                    let extra = rect.coalescedCount - 1
                                    let tailDur = ScriptMetrics.formattedDuration(seconds: Int(rect.exactSecondsWeight.rounded()))
                                    return "\(rect.segment.title) +\(extra) more sections — \(tailDur)"
                                }
                                return rect.segment.tooltipText(
                                    isMultiPage: isMultiPage,
                                    targetDurationSeconds: breakdown.targetDurationSeconds
                                )
                            }
                            if hoveredBarTooltip != nextTip {
                                hoveredBarTooltip = nextTip
                            }
                        case .ended:
                            if hoveredSegmentID != nil {
                                hoveredSegmentID = nil
                            }
                            if hoveredBarTooltip != nil {
                                hoveredBarTooltip = nil
                            }
                        }
                    }
                    .help(hoveredBarTooltip ?? breakdown.summaryAccessibilityLabel)
                    #endif
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(breakdown.summaryAccessibilityLabel)
    }

    // MARK: - Scrollable Legend Row (`Hook 0:14 · Setup 0:45 · Core 3:10 · CTA 0:20`)

    @ViewBuilder
    private var legendRow: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 6) {
                legendScrollStrip
                if showOverBudgetBadge, let badgeText = breakdown.overBudgetBadgeText {
                    overBudgetBadge(badgeText: badgeText, isAccessibilityLayout: true)
                }
            }
        } else {
            HStack(spacing: 8) {
                legendScrollStrip
                if showOverBudgetBadge, let badgeText = breakdown.overBudgetBadgeText {
                    overBudgetBadge(badgeText: badgeText, isAccessibilityLayout: false)
                }
            }
        }
    }

    private var legendScrollStrip: some View {
        ScrollViewReader { proxy in
            ScrollView(.horizontal, showsIndicators: false) {
                LazyHStack(spacing: 4) {
                    ForEach(Array(breakdown.segments.enumerated()), id: \.element.id) { index, segment in
                        if index > 0 {
                            Text("·")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                                .accessibilityHidden(true)
                        }
                        legendChip(for: segment, colorIndex: index)
                            .id(segment.id)
                    }
                }
                .padding(.vertical, 1)
            }
            .fixedSize(horizontal: false, vertical: true)
            .onChange(of: activeSegmentID) { _, newID in
                guard let newID else { return }
                if reduceMotion {
                    proxy.scrollTo(newID, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
    }

    private func overBudgetBadge(badgeText: String, isAccessibilityLayout: Bool) -> some View {
        HStack(spacing: 4) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(badgeText)
                .font(.caption2.monospacedDigit().weight(.semibold))
                .lineLimit(isAccessibilityLayout ? 2 : 1)
        }
        .foregroundStyle(palette.statusDanger)
        .padding(.horizontal, 6)
        .padding(.vertical, 2.5)
        .background(palette.statusDanger.opacity(0.11), in: Capsule())
        .overlay(
            Capsule()
                .strokeBorder(palette.statusDanger.opacity(prefersIncreasedContrast ? 0.75 : 0.35), lineWidth: 1)
        )
        .fixedSize(horizontal: !isAccessibilityLayout, vertical: true)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(breakdown.overBudgetAccessibilityLabel ?? "Over preset cap: \(badgeText)")
    }

    private func legendChip(for segment: SectionDurationSegment, colorIndex: Int) -> some View {
        let isActive = segment.id == activeSegmentID
        let isHovered = segment.id == validHoveredSegment?.id
        let segColor = segment.exceedsBudget
            ? palette.statusDanger
            : SectionSegmentPalette.color(
                forIndex: colorIndex,
                isDark: palette.isDark,
                increasedContrast: prefersIncreasedContrast
            )
        let titleMaxWidth: CGFloat = dynamicTypeSize.isAccessibilitySize ? 260 : (compact ? 116 : 140)

        return Button {
            onSelectSegment(segment)
        } label: {
            HStack(spacing: 4) {
                if segment.exceedsBudget {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(chipIconFont)
                        .foregroundStyle(palette.statusDanger)
                        .accessibilityHidden(true)
                } else {
                    Circle()
                        .fill(segColor)
                        .frame(width: min(swatchSize, 10), height: min(swatchSize, 10))
                        .accessibilityHidden(true)
                }

                Text(segment.chipTitle(isMultiPage: isMultiPage))
                    .font(chipTitleFont(isActive: isActive))
                    .foregroundStyle(
                        segment.exceedsBudget
                            ? palette.statusDanger
                            : (isActive ? palette.textPrimary : palette.textSecondary)
                    )
                    .lineLimit(1)
                    .frame(maxWidth: titleMaxWidth, alignment: .leading)

                Text(segment.formattedDuration)
                    .font(chipDurationFont)
                    .foregroundStyle(
                        segment.exceedsBudget
                            ? palette.statusDanger
                            : (isActive ? palette.textPrimary : palette.textTertiary)
                    )
                    .fixedSize()
            }
            .padding(.horizontal, 6)
            .padding(.vertical, compact ? 4 : 2.5)
            #if os(iOS)
            .frame(minHeight: dynamicTypeSize.isAccessibilitySize ? 44 : 36)
            #else
            .frame(minHeight: 22)
            #endif
            .background(
                chipBackground(isActive: isActive, isHovered: isHovered, exceedsBudget: segment.exceedsBudget),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        chipBorder(isActive: isActive, isHovered: isHovered, exceedsBudget: segment.exceedsBudget),
                        lineWidth: (isActive || prefersIncreasedContrast) ? 1 : 0.75
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        #if os(macOS)
        .onHover { hovering in
            if hovering {
                if hoveredSegmentID != segment.id {
                    hoveredSegmentID = segment.id
                }
            } else if hoveredSegmentID == segment.id {
                hoveredSegmentID = nil
            }
        }
        .help(segment.tooltipText(isMultiPage: isMultiPage, targetDurationSeconds: breakdown.targetDurationSeconds))
        #endif
        .accessibilityLabel(
            segment.accessibilityLabel(
                isMultiPage: isMultiPage,
                targetDurationSeconds: breakdown.targetDurationSeconds
            )
        )
        .accessibilityHint("Scrolls editor to this section")
        .accessibilityAddTraits(isActive ? .isSelected : [])
        .accessibilityIdentifier("sectionRuntimeSegment_\(segment.id)")
    }

    private var chipIconFont: Font {
        #if os(iOS)
        return Font.caption2.weight(.semibold)
        #else
        return .system(size: 9.5, weight: .semibold)
        #endif
    }

    private func chipTitleFont(isActive: Bool) -> Font {
        #if os(iOS)
        return Font.caption2.weight(isActive ? .semibold : .medium)
        #else
        return .system(size: 11, weight: isActive ? .semibold : .medium)
        #endif
    }

    private var chipDurationFont: Font {
        #if os(iOS)
        return Font.caption2.monospacedDigit().weight(.medium)
        #else
        return .system(size: 10.5, weight: .medium, design: .monospaced)
        #endif
    }

    private func chipBackground(isActive: Bool, isHovered: Bool, exceedsBudget: Bool) -> Color {
        if exceedsBudget {
            // Keep Light Mode background tint <= 0.12 so statusDanger (#B91C1C) text maintains >= 4.5:1 WCAG AA
            let alpha: Double = palette.isDark
                ? ((isActive || isHovered) ? 0.18 : 0.10)
                : ((isActive || isHovered) ? 0.12 : 0.08)
            return palette.statusDanger.opacity(alpha)
        }
        if isActive {
            return palette.activeTabBackground
        }
        if isHovered {
            return palette.surfaceHover
        }
        return Color.clear
    }

    private func chipBorder(isActive: Bool, isHovered: Bool, exceedsBudget: Bool) -> Color {
        if exceedsBudget {
            return palette.statusDanger.opacity((isActive || prefersIncreasedContrast) ? 0.75 : 0.35)
        }
        if isActive {
            return prefersIncreasedContrast ? palette.accent : palette.borderStrong
        }
        if isHovered {
            return palette.borderSubtle
        }
        return Color.clear
    }
}

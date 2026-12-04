//
//  TableReadScriptPreviewView.swift
//  Dante for Creators
//
//  Shared Rehearse live script preview (`#45`, `UX-1`, `UX-4`, `UX-5`, `UX-6`, `SIMP-2`):
//  - `ScrollViewReader` + `LazyVStack` of tappable segment rows (including `HOOK` badge for
//    `pageIndex == SpeechSynthesisPlanner.activeHookPageIndex`).
//  - Renders ONE contiguous `AttributedString` on the active row with `PromptTextDirection`
//    so Arabic RTL shaping, BiDi ordering, and CJK continuity stay 100% intact.
//  - Observes ONLY `tableRead.highlight` (2-4 Hz), never `tableRead.clock` (30 Hz).
//  - Suppresses auto-scroll briefly on manual user scrolling, exposes 1 VoiceOver element per
//    row with custom actions, and provides `"Edit in Write →"` jumping to exact UTF-16 offset.
//

import DanteSynthesisKit
import SwiftUI

struct TableReadScriptPreviewView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let tableRead: TableReadController
    let pages: [String]
    let activeHook: String?
    var onEditInWrite: ((Int, Int) -> Void)? = nil

    @State private var suppressAutoScrollUntil: Date = .distantPast
    @FocusState private var isPreviewFocused: Bool

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }
    private var highlight: TableReadHighlightState { tableRead.highlight }

    var body: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if let timeline = tableRead.timeline, !timeline.segments.isEmpty {
                        ForEach(Array(timeline.segments.enumerated()), id: \.element.id) { idx, segment in
                            TableReadSegmentRow(
                                segment: segment,
                                segmentIndex: idx,
                                highlight: highlight,
                                rawSourceText: sourceText(forPageIndex: segment.pageIndex),
                                onSelectSegment: {
                                    tableRead.seekToSegment(at: idx)
                                    if !tableRead.lifecycle.isPlaying {
                                        tableRead.togglePlayPause()
                                    }
                                },
                                onEditInWrite: onEditInWrite
                            )
                            .id(segment.id)
                        }
                    } else {
                        prePlayScriptPreview
                    }
                }
                .padding(14)
            }
            .simultaneousGesture(
                DragGesture(minimumDistance: 6).onChanged { _ in
                    suppressAutoScrollUntil = Date().addingTimeInterval(3.0)
                }
            )
            .onChange(of: highlight.activeSegmentID) { _, newID in
                guard let newID, Date() >= suppressAutoScrollUntil else { return }
                if reduceMotion {
                    proxy.scrollTo(newID, anchor: .center)
                } else {
                    withAnimation(.easeInOut(duration: 0.22)) {
                        proxy.scrollTo(newID, anchor: .center)
                    }
                }
            }
        }
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    colorSchemeContrast == .increased ? palette.borderStrong : palette.borderSubtle,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        #if os(macOS)
        .focusable()
        .focused($isPreviewFocused)
        .onKeyPress(.space) {
            guard tableRead.lifecycle.isPlaying || tableRead.lifecycle.isPaused else { return .ignored }
            tableRead.togglePlayPause()
            return .handled
        }
        #endif
        .accessibilityIdentifier("tableReadScriptPreview")
    }

    @ViewBuilder
    private var prePlayScriptPreview: some View {
        if let hook = activeHook?.trimmingCharacters(in: .whitespacesAndNewlines), !hook.isEmpty {
            previewBlock(badge: "HOOK", text: hook, pageIndex: SpeechSynthesisPlanner.activeHookPageIndex)
        }
        ForEach(Array(pages.enumerated()), id: \.offset) { idx, page in
            let trimmed = page.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                previewBlock(
                    badge: pages.count > 1 ? "PAGE \(idx + 1)" : nil,
                    text: trimmed,
                    pageIndex: idx
                )
            }
        }
    }

    private func previewBlock(badge: String?, text: String, pageIndex: Int) -> some View {
        let direction = PromptTextDirection.inferred(from: text)
        return VStack(alignment: .leading, spacing: 6) {
            if let badge {
                Text(badge)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(palette.accentSubtle, in: Capsule())
            }
            Text(text)
                .font(.body)
                .foregroundStyle(palette.textPrimary)
                .multilineTextAlignment(direction == .rightToLeft ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: direction == .rightToLeft ? .trailing : .leading)
                .environment(\.layoutDirection, direction == .rightToLeft ? .rightToLeft : .leftToRight)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.canvasBackground.opacity(0.6), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .accessibilityElement(children: .combine)
        .accessibilityAction(named: "Edit in Write") {
            onEditInWrite?(max(0, pageIndex), 0)
        }
    }

    private func sourceText(forPageIndex pageIndex: Int) -> String? {
        if pageIndex == SpeechSynthesisPlanner.activeHookPageIndex {
            return activeHook
        }
        guard pageIndex >= 0 && pageIndex < pages.count else { return nil }
        return pages[pageIndex]
    }
}

// MARK: - Single-Row Segment Leaf (Observes Only `TableReadHighlightState`)

private struct TableReadSegmentRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    let segment: NarrationSegment
    let segmentIndex: Int
    let highlight: TableReadHighlightState
    let rawSourceText: String?
    let onSelectSegment: () -> Void
    let onEditInWrite: ((Int, Int) -> Void)?

    private var palette: DantePalette { DantePalette(colorScheme: colorScheme) }
    private var isActiveRow: Bool { highlight.activeSegmentID == segment.id }

    private var activeRawRangeInRow: NSRange? {
        guard isActiveRow, highlight.activePageIndex == segment.pageIndex else { return nil }
        return highlight.activeHighlightRange
    }

    var body: some View {
        let displayText = segment.spokenText.isEmpty ? "[Silent Hold]" : segment.spokenText
        let direction = PromptTextDirection.inferred(from: displayText)

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                if segment.pageIndex == SpeechSynthesisPlanner.activeHookPageIndex {
                    Text("HOOK")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(palette.accentSubtle, in: Capsule())
                }
                if segment.explicitLeadingSilenceSamples > 0 {
                    let pauseSec = Double(segment.explicitLeadingSilenceSamples) / 24_000.0
                    Text(String(format: "[pause %.1fs]", pauseSec))
                        .font(.caption2.monospaced())
                        .foregroundStyle(palette.textTertiary)
                }
                Spacer(minLength: 4)
                if isActiveRow, let onEditInWrite {
                    Button {
                        let targetPage = max(0, segment.pageIndex)
                        let targetLoc = activeRawRangeInRow?.location ?? segment.rawUTF16Location
                        onEditInWrite(targetPage, targetLoc)
                    } label: {
                        Label("Edit in Write", systemImage: "pencil")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 4)
                            .background(palette.accentSubtle, in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("tableReadEditInWriteButton")
                }
            }

            // Single contiguous `AttributedString` preserves Arabic RTL shaping and BiDi layout (`UX-5`, `COR-6`)
            Text(buildAttributedSegmentText(displayText: displayText))
                .font(.body)
                .multilineTextAlignment(direction == .rightToLeft ? .trailing : .leading)
                .frame(maxWidth: .infinity, alignment: direction == .rightToLeft ? .trailing : .leading)
                .environment(\.layoutDirection, direction == .rightToLeft ? .rightToLeft : .leftToRight)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isActiveRow ? palette.accentSubtle.opacity(colorSchemeContrast == .increased ? 1.0 : 0.55) : palette.canvasBackground.opacity(0.45),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isActiveRow ? palette.accentText.opacity(colorSchemeContrast == .increased ? 0.9 : 0.4) : Color.clear,
                    lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                )
        )
        .contentShape(Rectangle())
        .onTapGesture {
            onSelectSegment()
        }
        // Single accessible element per segment row with custom actions (`UX-1`)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(displayText)
        .accessibilityValue(isActiveRow ? "Currently reading" : "")
        .accessibilityAddTraits(isActiveRow ? [.isSelected] : [])
        .accessibilityAction(named: "Play from here") {
            onSelectSegment()
        }
        .accessibilityAction(named: "Edit in Write") {
            onEditInWrite?(max(0, segment.pageIndex), activeRawRangeInRow?.location ?? segment.rawUTF16Location)
        }
    }

    private func buildAttributedSegmentText(displayText: String) -> AttributedString {
        var attributed = AttributedString(displayText)
        attributed.swiftUI.foregroundColor = segment.spokenText.isEmpty ? palette.textTertiary : palette.textPrimary

        guard let activeRange = activeRawRangeInRow,
              let words = segment.wordAlignments,
              let matchedWord = words.first(where: {
                  $0.rawUTF16Location == activeRange.location && $0.rawUTF16Length == activeRange.length
              }) else {
            return attributed
        }

        // Locate the matched word in `displayText` by ordinal occurrence among `wordAlignments`
        if let stringRange = locateWordRange(matchedWord: matchedWord, in: displayText, allWords: words),
           let attrRange = Range(stringRange, in: attributed)
        {
            attributed[attrRange].swiftUI.foregroundColor = palette.accentText
            attributed[attrRange].swiftUI.backgroundColor = palette.accentSubtle.opacity(colorSchemeContrast == .increased ? 1.0 : 0.85)
            attributed[attrRange].swiftUI.underlineStyle = Text.LineStyle(pattern: .solid, color: palette.accentText)
            attributed[attrRange].inlinePresentationIntent = .stronglyEmphasized
        }
        return attributed
    }

    private func locateWordRange(
        matchedWord: AlignedWordSpan,
        in displayText: String,
        allWords: [AlignedWordSpan]
    ) -> Range<String.Index>? {
        let targetText = matchedWord.wordText
        guard !targetText.isEmpty else { return nil }

        // Count how many earlier words in this segment share the same `wordText`
        var priorOccurrences = 0
        for w in allWords {
            if w.rawUTF16Location == matchedWord.rawUTF16Location && w.rawUTF16Length == matchedWord.rawUTF16Length {
                break
            }
            if w.wordText == targetText {
                priorOccurrences += 1
            }
        }

        var searchStart = displayText.startIndex
        var seen = 0
        while searchStart < displayText.endIndex,
              let found = displayText.range(of: targetText, range: searchStart..<displayText.endIndex)
        {
            if seen == priorOccurrences {
                return found
            }
            seen += 1
            searchStart = found.upperBound
        }
        return displayText.range(of: targetText)
    }
}

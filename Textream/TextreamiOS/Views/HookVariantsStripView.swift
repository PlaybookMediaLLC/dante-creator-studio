//
//  HookVariantsStripView.swift
//  TextreamiOS
//
//  A/B Hook Variants segmented strip & compact inline editor for iOS / iPadOS (Issue #32).
//  Dependency-free leaf view with >=44pt touch targets, Dynamic Type adaptation, and guarded deletion.
//

import SwiftUI

struct HookVariantsStripView: View {
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let variants: [String]
    let activeIndex: Int
    let targetWPM: Int
    let palette: DantePalette
    let onSelectVariant: (Int) -> Void
    let onAddVariant: () -> Void
    let onUpdateVariant: (Int, String) -> Void
    let onRemoveVariant: (Int) -> Void
    var showEmptyPrompt: Bool = true
    var onSuggestHooksWithAI: (() -> Void)? = nil

    @State private var isEditorExpanded = true
    @State private var pendingDeleteIndex: Int?

    private var clampedIndex: Int {
        guard !variants.isEmpty else { return 0 }
        return min(max(0, activeIndex), variants.count - 1)
    }

    private var activeHookText: String {
        guard !variants.isEmpty else { return "" }
        return variants[clampedIndex]
    }

    private var activeHookBinding: Binding<String> {
        let index = clampedIndex
        return Binding(
            get: {
                guard variants.indices.contains(index) else { return "" }
                return variants[index]
            },
            set: { newValue in
                guard variants.indices.contains(index) else { return }
                onUpdateVariant(index, newValue)
            }
        )
    }

    private var isDeleteDialogPresented: Binding<Bool> {
        Binding(
            get: { pendingDeleteIndex != nil },
            set: { if !$0 { pendingDeleteIndex = nil } }
        )
    }

    var body: some View {
        if variants.isEmpty && !showEmptyPrompt {
            EmptyView()
        } else {
            Group {
                if variants.isEmpty {
                    collapsedEmptyBar
                } else {
                    activeHookCard
                }
            }
            .onChange(of: activeIndex) { _, _ in
                pendingDeleteIndex = nil
            }
            .onChange(of: variants.count) { _, _ in
                pendingDeleteIndex = nil
            }
        }
    }

    @ViewBuilder
    private var collapsedEmptyBar: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                addHookEmptyButton
                Text("Test Hook A / B / C")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        } else {
            HStack(spacing: 8) {
                addHookEmptyButton
                if let onSuggestHooksWithAI {
                    Button {
                        isEditorExpanded = true
                        onSuggestHooksWithAI()
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "sparkles")
                                .font(.caption.weight(.semibold))
                            Text("Suggest Hooks")
                                .font(.caption.weight(.semibold))
                        }
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(palette.accentSubtle, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.accent.opacity(0.32), lineWidth: 1)
                        )
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Suggest Hook Variants with Gemini AI")
                }
                Text("Test Hook A / B / C")
                    .font(.caption)
                    .foregroundStyle(palette.textTertiary)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
        }
    }

    private var addHookEmptyButton: some View {
        Button {
            isEditorExpanded = true
            onAddVariant()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "plus")
                    .font(.caption.weight(.bold))
                Text("Add Hook Variant")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(palette.accentText)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(palette.accentSubtle, in: Capsule())
            .overlay(
                Capsule()
                    .strokeBorder(palette.accent.opacity(0.32), lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Add Hook Variant")
        .accessibilityIdentifier("addHookVariantButton")
    }

    private var activeHookCard: some View {
        let metrics = ScriptMetrics.measure(text: activeHookText, wordsPerMinute: targetWPM)
        let activeTabTitle = HookVariantLabels.tabTitle(for: clampedIndex)
        let pendingTargetTitle = HookVariantLabels.tabTitle(for: pendingDeleteIndex ?? clampedIndex)

        return VStack(alignment: .leading, spacing: 6) {
            // Horizontally scrollable segmented tab strip
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(Array(variants.indices), id: \.self) { index in
                        variantTab(at: index)
                    }

                    if variants.count < DanteScript.maxHookVariantsCount {
                        Button {
                            isEditorExpanded = true
                            onAddVariant()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "plus")
                                    .font(.caption2.weight(.bold))
                                Text("Variant")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(palette.accentSubtle, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Hook Variant")
                        .accessibilityIdentifier("addHookVariantButton")
                    }

                    if let onSuggestHooksWithAI, variants.count < DanteScript.maxHookVariantsCount {
                        Button {
                            isEditorExpanded = true
                            onSuggestHooksWithAI()
                        } label: {
                            HStack(spacing: 3) {
                                Image(systemName: "sparkles")
                                    .font(.caption2.weight(.semibold))
                                Text("Suggest")
                                    .font(.caption2.weight(.semibold))
                            }
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(palette.accentSubtle, in: Capsule())
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Suggest Hook Variants with Gemini AI")
                    }
                }
            }

            // Per-hook runtime readout + collapse + guarded delete (non-overlapping >=44pt touch targets)
            Group {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 8) {
                            Text(activeTabTitle)
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(palette.accentText)
                            Text(metrics.compactDurationWordLabel)
                                .font(.caption2.monospacedDigit().weight(.medium))
                                .foregroundStyle(palette.textSecondary)
                        }
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel(
                            "\(activeTabTitle) estimated duration \(metrics.formattedDuration), \(metrics.spokenWordCount) words"
                        )

                        HStack(spacing: 4) {
                            Spacer(minLength: 0)
                            expandToggleButton
                            deleteActiveHookButton(activeTabTitle: activeTabTitle, pendingTargetTitle: pendingTargetTitle)
                        }
                    }
                } else {
                    HStack(spacing: 8) {
                        Text(activeTabTitle)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(palette.accentText)

                        Text(metrics.compactDurationWordLabel)
                            .font(.caption2.monospacedDigit().weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                            .accessibilityLabel(
                                "\(activeTabTitle) estimated duration \(metrics.formattedDuration), \(metrics.spokenWordCount) words"
                            )

                        Spacer(minLength: 4)

                        expandToggleButton
                        deleteActiveHookButton(activeTabTitle: activeTabTitle, pendingTargetTitle: pendingTargetTitle)
                    }
                }
            }
            .frame(minHeight: 44)

            if isEditorExpanded {
                TextField(
                    "Write \(activeTabTitle) — spoken before the main script body…",
                    text: activeHookBinding,
                    axis: .vertical
                )
                .id(clampedIndex)
                .font(.subheadline)
                .foregroundStyle(palette.textPrimary)
                .lineLimit(2...4)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .accessibilityLabel("\(activeTabTitle) text")
                .accessibilityIdentifier("hookVariantTextField")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(palette.surfaceHover.opacity(0.65), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private var expandToggleButton: some View {
        Button {
            isEditorExpanded.toggle()
        } label: {
            Image(systemName: isEditorExpanded ? "chevron.up" : "chevron.down")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textTertiary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isEditorExpanded ? "Collapse hook editor" : "Expand hook editor")
    }

    private func deleteActiveHookButton(activeTabTitle: String, pendingTargetTitle: String) -> some View {
        Button {
            let targetIndex = clampedIndex
            if !activeHookText.contains(where: { !$0.isWhitespace }) {
                onRemoveVariant(targetIndex)
            } else {
                pendingDeleteIndex = targetIndex
            }
        } label: {
            Image(systemName: "trash")
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textTertiary)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Remove \(activeTabTitle)")
        .confirmationDialog(
            "Remove \(pendingTargetTitle)?",
            isPresented: isDeleteDialogPresented,
            titleVisibility: .visible
        ) {
            Button("Remove \(pendingTargetTitle)", role: .destructive) {
                let confirmedIndex = pendingDeleteIndex
                pendingDeleteIndex = nil
                if let confirmedIndex, variants.indices.contains(confirmedIndex) {
                    onRemoveVariant(confirmedIndex)
                }
            }
            Button("Cancel", role: .cancel) {
                pendingDeleteIndex = nil
            }
        } message: {
            Text("This removes the text written for \(pendingTargetTitle).")
        }
    }

    private func variantTab(at index: Int) -> some View {
        let isSelected = index == clampedIndex
        let hasText = variants[index].contains(where: { !$0.isWhitespace })
        let label = HookVariantLabels.tabTitle(for: index)

        return Button {
            isEditorExpanded = true
            onSelectVariant(index)
        } label: {
            HStack(spacing: 5) {
                Circle()
                    .fill(hasText ? (isSelected ? palette.accent : palette.statusSuccess) : palette.textTertiary.opacity(0.45))
                    .frame(width: 6, height: 6)
                Text(label)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isSelected ? palette.activeTabBackground : palette.canvasBackground,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? palette.accent.opacity(0.65) : palette.borderSubtle, lineWidth: 1)
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(hasText ? (isSelected ? "Selected, has text" : "Has text") : (isSelected ? "Selected, empty" : "Empty"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("hookVariantTab_\(index)")
    }
}

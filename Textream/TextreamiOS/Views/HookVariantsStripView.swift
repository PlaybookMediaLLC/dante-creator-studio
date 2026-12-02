//
//  HookVariantsStripView.swift
//  TextreamiOS
//
//  A/B Hook Variants segmented strip & compact inline editor for iOS / iPadOS (Issue #32).
//  Dependency-free leaf view with >=44pt touch targets and guarded deletion.
//

import SwiftUI

struct HookVariantsStripView: View {
    let variants: [String]
    let activeIndex: Int
    let targetWPM: Int
    let palette: DantePalette
    let onSelectVariant: (Int) -> Void
    let onAddVariant: () -> Void
    let onUpdateVariant: (Int, String) -> Void
    let onRemoveVariant: (Int) -> Void

    @State private var isEditorExpanded = true
    @State private var isConfirmingDelete = false

    private var clampedIndex: Int {
        guard !variants.isEmpty else { return 0 }
        return min(max(0, activeIndex), variants.count - 1)
    }

    private var activeHookText: String {
        guard !variants.isEmpty else { return "" }
        return variants[clampedIndex]
    }

    private var activeHookMetrics: ScriptMetrics {
        ScriptMetrics.measure(text: activeHookText, wordsPerMinute: targetWPM)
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

    var body: some View {
        Group {
            if variants.isEmpty {
                collapsedEmptyBar
            } else {
                activeHookCard
            }
        }
    }

    private var collapsedEmptyBar: some View {
        HStack(spacing: 8) {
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

            Text("Test Hook A / B / C")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
    }

    private var activeHookCard: some View {
        VStack(alignment: .leading, spacing: 6) {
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
                }
            }

            // Per-hook runtime readout + collapse + guarded delete
            HStack(spacing: 8) {
                Text(HookVariantLabels.shortLabel(for: clampedIndex))
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.accentText)

                Text(activeHookMetrics.compactDurationWordLabel)
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(palette.textSecondary)
                    .accessibilityLabel(
                        "\(HookVariantLabels.shortLabel(for: clampedIndex)) estimated duration \(activeHookMetrics.formattedDuration), \(activeHookMetrics.spokenWordCount) words"
                    )

                Spacer(minLength: 4)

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

                Button {
                    let trimmed = activeHookText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        onRemoveVariant(clampedIndex)
                    } else {
                        isConfirmingDelete = true
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(HookVariantLabels.shortLabel(for: clampedIndex))")
                .confirmationDialog(
                    "Remove \(HookVariantLabels.shortLabel(for: clampedIndex))?",
                    isPresented: $isConfirmingDelete,
                    titleVisibility: .visible
                ) {
                    Button("Remove \(HookVariantLabels.shortLabel(for: clampedIndex))", role: .destructive) {
                        onRemoveVariant(clampedIndex)
                    }
                    Button("Cancel", role: .cancel) {}
                } message: {
                    Text("This removes the text written for \(HookVariantLabels.shortLabel(for: clampedIndex)).")
                }
            }
            .frame(height: 30)

            if isEditorExpanded {
                TextField(
                    "Write \(HookVariantLabels.shortLabel(for: clampedIndex)) — spoken before the main script body…",
                    text: activeHookBinding,
                    axis: .vertical
                )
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
                .accessibilityLabel("\(HookVariantLabels.shortLabel(for: clampedIndex)) text")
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

    private func variantTab(at index: Int) -> some View {
        let isSelected = index == clampedIndex
        let hasText = !variants[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let label = HookVariantLabels.shortLabel(for: index)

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

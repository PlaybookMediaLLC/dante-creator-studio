//
//  HookVariantsStripView.swift
//  Textream
//
//  A/B Hook Variants segmented strip & inline editor for macOS (Issue #32).
//  Kept as a lightweight, dependency-free leaf view so typing in a hook
//  does not force unrelated editor/sidebar subtrees to re-render.
//

import SwiftUI

struct HookVariantsStripView: View {
    let variants: [String]
    let activeIndex: Int
    let targetWPM: Int
    @Binding var filmAllHookVariants: Bool
    let isDisabled: Bool
    let palette: DantePalette
    let reduceMotion: Bool
    let onSelectVariant: (Int) -> Void
    let onAddVariant: () -> Void
    let onUpdateVariant: (Int, String) -> Void
    let onRemoveVariant: (Int) -> Void

    @State private var showDeleteConfirmation = false
    @State private var isEditorExpanded = true

    private var clampedIndex: Int {
        guard !variants.isEmpty else { return 0 }
        return min(max(0, activeIndex), variants.count - 1)
    }

    private var activeHookText: String {
        guard !variants.isEmpty else { return "" }
        return variants[clampedIndex]
    }

    private var nonEmptyCount: Int {
        variants.reduce(0) { count, hook in
            hook.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? count : count + 1
        }
    }

    private var canFilmAllHooks: Bool {
        nonEmptyCount >= 2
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
        HStack {
            Spacer(minLength: 0)
            Group {
                if variants.isEmpty {
                    collapsedEmptyStrip
                } else {
                    expandedVariantsCard
                }
            }
            .frame(maxWidth: 820)
            .padding(.horizontal, 28)
            Spacer(minLength: 0)
        }
        .padding(.top, 10)
        .padding(.bottom, variants.isEmpty ? 2 : 6)
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.65 : 1)
    }

    private var collapsedEmptyStrip: some View {
        HStack(spacing: 8) {
            Button {
                isEditorExpanded = true
                onAddVariant()
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: "plus")
                        .font(.system(size: 9.5, weight: .bold))
                    Text("Add Hook Variant")
                        .font(.system(size: 11, weight: .semibold))
                }
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 9)
                .padding(.vertical, 4)
                .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.accent.opacity(0.28), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Add Hook Variant")
            .help("Create Hook A / B / C opening variants for this script")

            Text("Test up to \(DanteScript.maxHookVariantsCount) opening hooks with automatic NLE markers")
                .font(.system(size: 11))
                .foregroundStyle(palette.textTertiary)
                .lineLimit(1)

            Spacer(minLength: 0)
        }
    }

    private var expandedVariantsCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Segmented tab strip + per-hook runtime readout + Film All Hook Variants toggle
            HStack(spacing: 8) {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 3) {
                        ForEach(Array(variants.indices), id: \.self) { index in
                            variantTabButton(at: index)
                        }

                        if variants.count < DanteScript.maxHookVariantsCount {
                            Button {
                                isEditorExpanded = true
                                onAddVariant()
                            } label: {
                                HStack(spacing: 3) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 9, weight: .bold))
                                    Text("Variant")
                                        .font(.system(size: 10.5, weight: .medium))
                                }
                                .foregroundStyle(palette.textSecondary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 4)
                                .background(Color.clear, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Add Hook Variant")
                            .help("Add \(HookVariantLabels.shortLabel(for: variants.count))")
                        }
                    }
                    .padding(2)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                // Active hook runtime readout (does not inflate total body runtime)
                Text(activeHookMetrics.compactDurationWordLabel)
                    .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize()
                    .accessibilityLabel(
                        "\(HookVariantLabels.shortLabel(for: clampedIndex)) estimated duration \(activeHookMetrics.formattedDuration), \(activeHookMetrics.spokenWordCount) words"
                    )

                // Film All Hook Variants toggle (shown when >= 2 hook slots exist)
                if variants.count >= 2 {
                    filmAllToggleButton
                }

                // Expand / Collapse hook text box
                Button {
                    if reduceMotion {
                        isEditorExpanded.toggle()
                    } else {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            isEditorExpanded.toggle()
                        }
                    }
                } label: {
                    Image(systemName: isEditorExpanded ? "chevron.up" : "chevron.down")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(isEditorExpanded ? "Collapse hook editor" : "Expand hook editor")
                .help(isEditorExpanded ? "Collapse hook editor" : "Expand hook editor")

                // Delete active hook variant (guarded confirmation when non-empty)
                Button {
                    let trimmed = activeHookText.trimmingCharacters(in: .whitespacesAndNewlines)
                    if trimmed.isEmpty {
                        onRemoveVariant(clampedIndex)
                    } else {
                        showDeleteConfirmation = true
                    }
                } label: {
                    Image(systemName: "trash")
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 22, height: 22)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Remove \(HookVariantLabels.shortLabel(for: clampedIndex))")
                .help("Remove \(HookVariantLabels.shortLabel(for: clampedIndex))")
                .popover(isPresented: $showDeleteConfirmation, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 10) {
                        Text("Remove \(HookVariantLabels.shortLabel(for: clampedIndex))?")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                        Text("This will delete the text inside \(HookVariantLabels.shortLabel(for: clampedIndex)).")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                        HStack(spacing: 8) {
                            Spacer()
                            Button("Cancel") {
                                showDeleteConfirmation = false
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)

                            Button("Remove") {
                                showDeleteConfirmation = false
                                onRemoveVariant(clampedIndex)
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(palette.statusDanger, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                    }
                    .padding(12)
                    .frame(width: 230)
                }
            }

            if isEditorExpanded {
                ZStack(alignment: .topLeading) {
                    if activeHookText.isEmpty {
                        Text("Write \(HookVariantLabels.shortLabel(for: clampedIndex)) — spoken right before your main script body...")
                            .font(.system(size: 13))
                            .foregroundStyle(palette.textTertiary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 7)
                            .allowsHitTesting(false)
                    }

                    TextEditor(text: activeHookBinding)
                        .font(.system(size: 13))
                        .foregroundStyle(palette.textPrimary)
                        .scrollContentBackground(.hidden)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 4)
                        .frame(minHeight: 56, maxHeight: 84)
                        .accessibilityLabel("\(HookVariantLabels.shortLabel(for: clampedIndex)) script text")
                }
                .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )

                if filmAllHookVariants && canFilmAllHooks {
                    HStack(spacing: 6) {
                        Image(systemName: "film.stack")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                        Text("Rolls through all \(nonEmptyCount) hooks with a 2s reset cue between takes, then flows straight into Main Body.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func variantTabButton(at index: Int) -> some View {
        let isSelected = index == clampedIndex
        let hasText = !variants[index].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let label = HookVariantLabels.shortLabel(for: index)

        return Button {
            isEditorExpanded = true
            onSelectVariant(index)
        } label: {
            HStack(spacing: 4) {
                Circle()
                    .fill(hasText ? (isSelected ? palette.accent : palette.statusSuccess) : palette.textTertiary.opacity(0.4))
                    .frame(width: 5, height: 5)
                Text(label)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .fixedSize()
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isSelected ? palette.activeTabBackground : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(isSelected ? palette.borderStrong : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(hasText ? (isSelected ? "Selected, has text" : "Has text") : (isSelected ? "Selected, empty" : "Empty"))
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var filmAllToggleButton: some View {
        let isOn = filmAllHookVariants && canFilmAllHooks
        return Button {
            guard canFilmAllHooks else { return }
            filmAllHookVariants.toggle()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: isOn ? "checkmark.circle.fill" : "film.stack")
                    .font(.system(size: 10, weight: .semibold))
                Text("Film All Hook Variants")
                    .font(.system(size: 10.5, weight: isOn ? .semibold : .medium))
                    .fixedSize()
            }
            .foregroundStyle(isOn ? palette.accentText : (canFilmAllHooks ? palette.textSecondary : palette.textTertiary))
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                isOn ? palette.accentSubtle : palette.canvasBackground,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(isOn ? palette.accent.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canFilmAllHooks)
        .opacity(canFilmAllHooks ? 1 : 0.55)
        .accessibilityLabel("Film All Hook Variants")
        .accessibilityValue(isOn ? "On" : (canFilmAllHooks ? "Off" : "Unavailable, add text to at least 2 hooks"))
        .help(
            canFilmAllHooks
                ? "Roll through all non-empty hooks sequentially with a 2s reset cue before the main script body"
                : "Add text to at least 2 hooks to enable Film All Hook Variants"
        )
    }
}

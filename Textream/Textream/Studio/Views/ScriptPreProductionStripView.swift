//
//  ScriptPreProductionStripView.swift
//  Dante for Creators
//
//  Thin composition wrapper combining the Write-stage `PackagingHeaderView` and
//  `HookVariantsStripView` (`#44` / `SIMP-3`). When both are empty and collapsed,
//  renders a single compact row (`[+ Add Title & Thumbnail]  [+ Add Hook Variant]`)
//  preserving 0pt vertical height regression on 840x540 compact macOS windows.
//

import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct ScriptPreProductionStripView: View {
    let scriptID: UUID
    let packaging: ScriptPackaging?
    let thumbnailStore: ScriptThumbnailStore
    let hydrationRevision: Int
    let hookVariants: [String]
    let activeHookVariantIndex: Int
    let targetWPM: Int
    @Binding var filmAllHookVariants: Bool
    @Binding var isPackagingExpanded: Bool
    let isDisabled: Bool
    let isCompactHeight: Bool
    let palette: DantePalette
    let reduceMotion: Bool
    var packagingFocusRequestID: UUID? = nil
    var onConsumePackagingFocusRequest: (() -> Void)? = nil

    let onCommitPackaging: (_ scriptID: UUID, _ packaging: ScriptPackaging?, _ immediateDiskWrite: Bool) -> Void
    let onPromoteTitle: (String) -> Void
    let onAttachThumbnailURL: (URL) -> Void
    let onAttachThumbnailData: (Data) -> Void
    let onRemoveThumbnail: () -> Void
    let onRequestHydrateThumbnail: (String) -> Void
    let onPackagingError: (String) -> Void
    var onPreviewPackagingThumbnail: (() -> Void)? = nil

    let onSelectHookVariant: (Int) -> Void
    let onAddHookVariant: () -> Void
    let onUpdateHookVariant: (Int, String) -> Void
    let onRemoveHookVariant: (Int) -> Void
    var onSuggestHooksWithAI: (() -> Void)? = nil
    var onOpenAITitleGenerator: (() -> Void)? = nil
    var onOpenThumbnailStudio: (() -> Void)? = nil
    var embeddedInDocumentSurface: Bool = false

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var isDropTargeted = false
    @State private var localFocusRequestID: UUID? = nil

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var hasPackagingContent: Bool {
        packaging?.normalizedOrNil() != nil
    }

    private var embeddedSummaryText: String {
        var parts: [String] = []
        if let titlesCount = packaging?.normalizedOrNil()?.workingTitles.count, titlesCount > 0 {
            parts.append("\(titlesCount) \(titlesCount == 1 ? "title" : "titles")")
        }
        if !hookVariants.isEmpty {
            parts.append("\(hookVariants.count) \(hookVariants.count == 1 ? "hook" : "hooks")")
        }
        if packaging?.normalizedOrNil()?.thumbnailAssetID != nil {
            parts.append("Thumbnail")
        }
        return parts.isEmpty ? "Title, thumbnail & hooks" : parts.joined(separator: " · ")
    }

    var body: some View {
        VStack(spacing: 0) {
            Button {
                withAnimation(DanteMotion.easeInOut(DanteMotion.disclosure, reduceMotion: reduceMotion)) {
                    isPackagingExpanded.toggle()
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: isPackagingExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 10)
                        .accessibilityHidden(true)
                    Text("Packaging & Hooks")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)

                    if let chosenTitle = packaging?.normalizedOrNil()?.chosenWorkingTitle, !isPackagingExpanded {
                        Text("·")
                            .foregroundStyle(palette.textTertiary)
                        Text(chosenTitle)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }

                    Spacer(minLength: 8)

                    Text(embeddedSummaryText)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(
                            (hasPackagingContent || !hookVariants.isEmpty) ? palette.accentText : palette.textTertiary
                        )
                        .lineLimit(1)
                }
                .padding(.horizontal, DanteSpacing.spaceLG)
                .padding(.vertical, 9)
                .background(isDropTargeted ? palette.accentSubtle : Color.clear)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Packaging and Hooks")
            .accessibilityValue(isPackagingExpanded ? "Expanded, \(embeddedSummaryText)" : "Collapsed, \(embeddedSummaryText)")
            .accessibilityIdentifier(hasPackagingContent ? "macPackagingCollapsedRibbon" : "macPackagingAddButton")
            .onDrop(of: [.fileURL, .image], isTargeted: isDisabled ? .constant(false) : $isDropTargeted) { providers in
                guard !isDisabled else { return false }
                return PackagingDropHelperMac.handleImageDrop(
                    providers: providers,
                    onData: { data in
                        onAttachThumbnailData(data)
                    },
                    onError: { message in
                        onPackagingError(message)
                    }
                )
            }

            if isPackagingExpanded {
                SettingsRowDivider(palette: palette)

                VStack(spacing: 0) {
                    PackagingHeaderView(
                        scriptID: scriptID,
                        packaging: packaging,
                        thumbnailStore: thumbnailStore,
                        hydrationRevision: hydrationRevision,
                        isDisabled: isDisabled,
                        isCompactHeight: isCompactHeight,
                        palette: palette,
                        reduceMotion: reduceMotion,
                        isExpanded: $isPackagingExpanded,
                        showEmptyPrompt: true,
                        focusRequestID: packagingFocusRequestID ?? localFocusRequestID,
                        onConsumeFocusRequest: {
                            localFocusRequestID = nil
                            onConsumePackagingFocusRequest?()
                        },
                        onCommitPackaging: onCommitPackaging,
                        onPromoteTitle: onPromoteTitle,
                        onAttachThumbnailURL: onAttachThumbnailURL,
                        onAttachThumbnailData: onAttachThumbnailData,
                        onRemoveThumbnail: onRemoveThumbnail,
                        onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                        onErrorMessage: onPackagingError,
                        onPreviewThumbnail: onPreviewPackagingThumbnail
                    )

                    if onOpenAITitleGenerator != nil || onOpenThumbnailStudio != nil {
                        HStack(spacing: 8) {
                            if let onOpenAITitleGenerator {
                                aiChipButton(title: "AI Titles", systemImage: "text.badge.star", action: onOpenAITitleGenerator)
                                    .accessibilityIdentifier("macOpenAITitleGeneratorButton")
                            }
                            if let onOpenThumbnailStudio {
                                aiChipButton(title: "Thumbnail Studio Pro", systemImage: "photo.stack", action: onOpenThumbnailStudio)
                                    .accessibilityIdentifier("macOpenThumbnailStudioButton")
                            }
                            Spacer(minLength: 0)
                        }
                        .padding(.horizontal, DanteSpacing.space2XL)
                        .padding(.top, 4)
                        .disabled(isDisabled)
                    }

                    HookVariantsStripView(
                        variants: hookVariants,
                        activeIndex: activeHookVariantIndex,
                        targetWPM: targetWPM,
                        filmAllHookVariants: $filmAllHookVariants,
                        isDisabled: isDisabled,
                        palette: palette,
                        reduceMotion: reduceMotion,
                        onSelectVariant: onSelectHookVariant,
                        onAddVariant: onAddHookVariant,
                        onUpdateVariant: onUpdateHookVariant,
                        onRemoveVariant: onRemoveHookVariant,
                        showEmptyPrompt: true,
                        onSuggestHooksWithAI: onSuggestHooksWithAI
                    )
                    .id(scriptID)
                }
                .padding(.bottom, DanteSpacing.spaceSM)
                .background(palette.surface.opacity(palette.isDark ? 0.45 : 0.55))
            }
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.65 : 1)
        .onChange(of: packagingFocusRequestID) { _, newID in
            if newID != nil {
                isPackagingExpanded = true
            }
        }
    }

    private func aiChipButton(title: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: systemImage)
                    .font(.system(size: 10.5, weight: .semibold))
                Text(title)
                    .font(.system(size: 11, weight: .semibold))
            }
            .foregroundStyle(palette.accentText)
            .padding(.horizontal, 9)
            .padding(.vertical, 4)
            .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(palette.accent.opacity(0.28), lineWidth: strokeWidth)
            )
        }
        .buttonStyle(.plain)
    }
}

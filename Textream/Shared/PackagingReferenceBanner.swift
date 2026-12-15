//
//  PackagingReferenceBanner.swift
//  Dante for Creators
//
//  Cross-platform, AppKit/UIKit-free packaging reference surfaces (`#44`):
//  - `.compactDraftingRibbon`: subtle ~30pt drafting bar for collapsed Write & iOS ExpandedScriptEditor
//  - `.preShootCard`: read-only pre-shoot click-promise card for Rehearse (`⌘2`) and Film (`⌘3`)
//  - `PackagingThumbnailLightboxView`: 16:9 `.preview` (`1280px`) sheet with WCAG AA dark scrim
//    and automatic `.preview` memory cache eviction on dismiss (`PERF-1`, `UX-5`).
//

import Foundation
import SwiftUI
#if canImport(CoreGraphics)
import CoreGraphics
#endif

nonisolated enum PackagingReferenceBannerStyle: Equatable, Sendable {
    /// Quiet ~30pt drafting ribbon shown when the Packaging Header is collapsed (or in iOS full-screen editor).
    case compactDraftingRibbon
    /// Subtle read-only pre-shoot review card shown in Rehearse and Film stages when packaging has content.
    case preShootCard
}

struct PackagingReferenceBanner: View {
    let snapshot: PackagingReferenceSnapshot
    let style: PackagingReferenceBannerStyle
    let thumbnailStore: ScriptThumbnailStore?
    var hydrationRevision: Int = 0
    let palette: DantePalette
    var compact: Bool = false
    var isDropTargeted: Bool = false
    var onRequestHydrateThumbnail: ((String) -> Void)? = nil
    var onAction: (() -> Void)? = nil
    var actionLabel: String = "Edit"
    var actionSystemImage: String? = nil

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #if canImport(CoreGraphics)
    @State private var loadedCGImage: CGImage?
    #endif

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var ribbonPrimaryFont: Font {
        #if os(iOS)
        .caption.weight(.semibold)
        #else
        .system(size: 11.5, weight: .semibold)
        #endif
    }

    private var ribbonSecondaryFont: Font {
        #if os(iOS)
        .caption
        #else
        .system(size: 11.5)
        #endif
    }

    private var ribbonBadgeFont: Font {
        #if os(iOS)
        .caption2.weight(.medium)
        #else
        .system(size: 11, weight: .medium)
        #endif
    }

    private var preShootEyebrowFont: Font {
        #if os(iOS)
        .caption.weight(.semibold)
        #else
        .system(size: 11, weight: .semibold)
        #endif
    }

    private var preShootMetaFont: Font {
        #if os(iOS)
        .caption
        #else
        .system(size: 11)
        #endif
    }

    private var thumbnailTaskKey: String {
        "\(snapshot.thumbnailAssetID ?? "")#\(hydrationRevision)"
    }

    var body: some View {
        Group {
            switch style {
            case .compactDraftingRibbon:
                compactRibbonBody
            case .preShootCard:
                preShootCardBody
            }
        }
        .task(id: thumbnailTaskKey) {
            await loadThumbnailIfAvailable()
        }
    }

    // MARK: - Compact Drafting Ribbon

    private var compactRibbonBody: some View {
        let content = HStack(spacing: 8) {
            thumbnailTile(width: 28, height: 16, cornerRadius: 3)

            if let chosenTitle = snapshot.chosenWorkingTitle {
                let isRTL = PromptTextDirection.inferred(from: chosenTitle) == .rightToLeft
                Text(chosenTitle)
                    .font(ribbonPrimaryFont)
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            } else if snapshot.hasThumbnail {
                Text("Thumbnail attached")
                    .font(ribbonPrimaryFont)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
            }

            if snapshot.workingTitleCount > 1 {
                Text("\(snapshot.workingTitleCount) titles")
                    .font(ribbonBadgeFont)
                    .foregroundStyle(palette.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(palette.accentSubtle, in: Capsule())
                    .fixedSize()
            }

            if !snapshot.viewerPromise.isEmpty {
                let isRTL = PromptTextDirection.inferred(from: snapshot.viewerPromise) == .rightToLeft
                Text("·")
                    .font(ribbonPrimaryFont)
                    .foregroundStyle(palette.textTertiary)
                Text(snapshot.viewerPromise)
                    .font(ribbonSecondaryFont)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            }

            Spacer(minLength: 4)

            if onAction != nil {
                Image(systemName: actionSystemImage ?? "chevron.down")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, compact ? 10 : 6)
        .frame(minHeight: compact ? 44 : 30)
        .background(
            (isDropTargeted ? palette.accentSubtle : palette.surface),
            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? palette.accentText : palette.borderSubtle,
                    lineWidth: isDropTargeted ? 1.5 : strokeWidth
                )
        )
        .contentShape(Rectangle())

        return Group {
            if let onAction {
                Button(action: onAction) {
                    content
                }
                .buttonStyle(.plain)
                .accessibilityLabel(ribbonAccessibilityLabel)
                .accessibilityHint("Expands title variants, Core Viewer Promise, and thumbnail scratchpad")
            } else {
                content
                    .accessibilityElement(children: .combine)
                    .accessibilityLabel(ribbonAccessibilityLabel)
            }
        }
    }

    // MARK: - Pre-Shoot Review Card (Rehearse & Film)

    private var preShootCardBody: some View {
        let thumbWidth: CGFloat = compact ? 64 : 72
        let thumbHeight: CGFloat = compact ? 36 : 40

        let mediaBadge = Group {
            if snapshot.hasThumbnail {
                thumbnailTile(width: thumbWidth, height: thumbHeight, cornerRadius: 6)
            } else {
                ZStack {
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(palette.elevatedSurface)
                    Image(systemName: "rectangle.stack.badge.play")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(palette.accentText)
                }
                .frame(width: thumbWidth, height: thumbHeight)
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
                )
                .accessibilityHidden(true)
            }
        }

        let detailsStack = VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text("Click Promise")
                    .font(preShootEyebrowFont)
                    .foregroundStyle(palette.accentText)
                if snapshot.workingTitleCount > 1 {
                    Text("· \(snapshot.workingTitleCount) title variants")
                        .font(preShootMetaFont)
                        .foregroundStyle(palette.textTertiary)
                }
            }

            if let chosenTitle = snapshot.chosenWorkingTitle {
                let isRTL = PromptTextDirection.inferred(from: chosenTitle) == .rightToLeft
                Text(chosenTitle)
                    .font(.callout.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            }

            if !snapshot.viewerPromise.isEmpty {
                let isRTL = PromptTextDirection.inferred(from: snapshot.viewerPromise) == .rightToLeft
                Text(snapshot.viewerPromise)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 2)
                    .multilineTextAlignment(.leading)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            }
        }

        let actionButton = Group {
            if let onAction {
                #if os(iOS)
                Button(actionLabel, action: onAction)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                    .accessibilityLabel("\(actionLabel) title and thumbnail packaging")
                #else
                Button(action: onAction) {
                    Text(actionLabel)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(
                            palette.isDark ? palette.elevatedSurface : palette.surface,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
                        )
                }
                .buttonStyle(.plain)
                .frame(minHeight: compact ? 44 : 26)
                .contentShape(Rectangle())
                .accessibilityLabel("\(actionLabel) title and thumbnail packaging")
                #endif
            }
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    HStack(alignment: .center, spacing: 10) {
                        mediaBadge
                        Spacer(minLength: 4)
                        actionButton
                    }
                    detailsStack
                }
            } else {
                HStack(alignment: .center, spacing: 12) {
                    mediaBadge
                    detailsStack
                    actionButton
                }
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.settingsCardBackground, in: RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Packaging reference: \(ribbonAccessibilityLabel)")
    }

    // MARK: - Thumbnail Tile

    @ViewBuilder
    private func thumbnailTile(width: CGFloat, height: CGFloat, cornerRadius: CGFloat) -> some View {
        ZStack {
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .fill(palette.elevatedSurface)
            #if canImport(CoreGraphics)
            if let cgImage = loadedCGImage {
                Image(decorative: cgImage, scale: 1.0)
                    .resizable()
                    .scaledToFill()
                    .frame(width: width, height: height)
                    .clipped()
            } else {
                Image(systemName: snapshot.hasThumbnail ? "photo" : "text.badge.star")
                    .font(.system(size: min(14, height * 0.62), weight: .medium))
                    .foregroundStyle(palette.textTertiary)
            }
            #else
            Image(systemName: snapshot.hasThumbnail ? "photo" : "text.badge.star")
                .font(.system(size: min(14, height * 0.62), weight: .medium))
                .foregroundStyle(palette.textTertiary)
            #endif
        }
        .frame(width: width, height: height)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
        )
        .accessibilityHidden(true)
    }

    private var ribbonAccessibilityLabel: String {
        var parts: [String] = []
        if let title = snapshot.chosenWorkingTitle {
            parts.append("Working title \(title)")
        }
        if snapshot.workingTitleCount > 1 {
            parts.append("\(snapshot.workingTitleCount) title variants")
        }
        if !snapshot.viewerPromise.isEmpty {
            parts.append("Core viewer promise \(snapshot.viewerPromise)")
        }
        if snapshot.hasThumbnail {
            parts.append("Thumbnail attached")
        }
        return parts.isEmpty ? "Packaging scratchpad" : parts.joined(separator: ", ")
    }

    private func loadThumbnailIfAvailable() async {
        #if canImport(CoreGraphics)
        guard let assetID = snapshot.thumbnailAssetID,
              let store = thumbnailStore else {
            loadedCGImage = nil
            return
        }
        let image = await store.loadCGImage(forAssetID: assetID, tier: .thumbnail)
        guard !Task.isCancelled else { return }
        if let image {
            loadedCGImage = image
        } else {
            loadedCGImage = nil
            onRequestHydrateThumbnail?(assetID)
        }
        #endif
    }
}

// MARK: - 16:9 Lightbox Preview Sheet (`PERF-1`, `UX-5`)

struct PackagingThumbnailLightboxView: View {
    let snapshot: PackagingReferenceSnapshot
    let thumbnailStore: ScriptThumbnailStore?
    var hydrationRevision: Int = 0
    let palette: DantePalette
    var onRequestHydrateThumbnail: ((String) -> Void)? = nil
    let onClose: () -> Void

    #if canImport(CoreGraphics)
    @State private var previewCGImage: CGImage?
    #endif

    private var taskKey: String {
        "\(snapshot.thumbnailAssetID ?? "")#preview#\(hydrationRevision)"
    }

    private var hasTextOverlay: Bool {
        snapshot.chosenWorkingTitle != nil || !snapshot.viewerPromise.isEmpty
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Label("Thumbnail Preview (16:9)", systemImage: "photo")
                    .font(.headline)
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                #if os(iOS)
                Button("Done") {
                    onClose()
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.regular)
                .frame(minWidth: 44, minHeight: 44)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close thumbnail preview")
                #else
                Button(action: onClose) {
                    Text("Done")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 5.5)
                        .background(palette.accent, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .keyboardShortcut(.cancelAction)
                .accessibilityLabel("Close thumbnail preview")
                #endif
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .background(palette.surface)

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            ZStack(alignment: .bottomLeading) {
                Color.black

                #if canImport(CoreGraphics)
                if let previewCGImage {
                    Image(decorative: previewCGImage, scale: 1.0)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    VStack(spacing: 8) {
                        Image(systemName: "photo")
                            .font(.system(size: 30, weight: .light))
                            .foregroundStyle(Color.white.opacity(0.75))
                        Text("Thumbnail stored on original device — enable iCloud Sync or attach locally.")
                            .font(.callout)
                            .foregroundStyle(Color.white.opacity(0.85))
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding(.bottom, hasTextOverlay ? 76 : 0)
                }
                #endif

                if hasTextOverlay {
                    VStack(alignment: .leading, spacing: 4) {
                        if let title = snapshot.chosenWorkingTitle {
                            let isRTL = PromptTextDirection.inferred(from: title) == .rightToLeft
                            Text(title)
                                .font(.headline)
                                .foregroundStyle(Color.white)
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                        }
                        if !snapshot.viewerPromise.isEmpty {
                            let isRTL = PromptTextDirection.inferred(from: snapshot.viewerPromise) == .rightToLeft
                            Text(snapshot.viewerPromise)
                                .font(.callout)
                                .foregroundStyle(Color.white.opacity(0.92))
                                .lineLimit(2)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                        }
                    }
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    // Opaque high-contrast dark scrim ensuring >= 4.5:1 WCAG AA over arbitrary creator thumbnails (`UX-5`).
                    .background(Color.black.opacity(0.78))
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(palette.canvasBackground)
        }
        .task(id: taskKey) {
            await loadPreview()
        }
        .onDisappear {
            #if canImport(CoreGraphics)
            previewCGImage = nil
            if let store = thumbnailStore {
                Task { await store.evictPreviewCache() }
            }
            #endif
        }
    }

    private func loadPreview() async {
        #if canImport(CoreGraphics)
        guard let assetID = snapshot.thumbnailAssetID,
              let store = thumbnailStore else {
            previewCGImage = nil
            return
        }
        let image = await store.loadCGImage(forAssetID: assetID, tier: .preview)
        guard !Task.isCancelled else { return }
        if let image {
            previewCGImage = image
        } else {
            previewCGImage = nil
            onRequestHydrateThumbnail?(assetID)
        }
        #endif
    }
}

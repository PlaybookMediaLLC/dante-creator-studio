//
//  PackagingInspectorCard.swift
//  Dante for Creators
//
//  Read/summary mirror of the active script's Title & Thumbnail Scratchpad inside
//  the collapsible macOS Script Inspector (`⌥⌘I`), accepting direct thumbnail drops
//  and providing a focus-safe "Edit Packaging" jump back to Write (`#44` / `UX-3`).
//

import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct PackagingInspectorCard: View {
    let snapshot: PackagingReferenceSnapshot
    let thumbnailStore: ScriptThumbnailStore?
    var hydrationRevision: Int = 0
    let palette: DantePalette
    var isDisabled: Bool = false
    var onEditPackaging: (@MainActor () -> Void)? = nil
    var onAttachThumbnailData: (@MainActor (Data) -> Void)? = nil
    var onRequestHydrateThumbnail: (@MainActor (String) -> Void)? = nil
    var onErrorMessage: (@MainActor (String) -> Void)? = nil
    var onPreviewThumbnail: (@MainActor () -> Void)? = nil

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var loadedCGImage: CGImage?
    @State private var isDropTargeted = false
    @State private var isShowingLightbox = false

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var thumbnailTaskKey: String {
        "\(snapshot.thumbnailAssetID ?? "")#inspector#\(hydrationRevision)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Title & Thumbnail")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                if snapshot.workingTitleCount > 0 {
                    Text("\(snapshot.workingTitleCount) \(snapshot.workingTitleCount == 1 ? "title" : "titles")")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.accentText)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                // 16:9 Thumbnail preview & drop zone
                Button {
                    if loadedCGImage != nil {
                        if let onPreviewThumbnail {
                            onPreviewThumbnail()
                        } else {
                            isShowingLightbox = true
                        }
                    } else if !isDisabled {
                        onEditPackaging?()
                    }
                } label: {
                    Color.clear
                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        .overlay {
                            ZStack {
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isDropTargeted ? palette.accentSubtle : palette.canvasBackground)

                                if let cgImage = loadedCGImage {
                                    Image(decorative: cgImage, scale: 1.0)
                                        .resizable()
                                        .scaledToFill()
                                        .clipped()
                                } else if snapshot.hasThumbnail {
                                    VStack(spacing: 4) {
                                        Image(systemName: "icloud.and.arrow.down")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(palette.accentText)
                                        Text("Syncing thumbnail…")
                                            .font(.system(size: 11))
                                            .foregroundStyle(palette.textSecondary)
                                    }
                                } else {
                                    VStack(spacing: 4) {
                                        Image(systemName: "photo.badge.plus")
                                            .font(.system(size: 14, weight: .medium))
                                            .foregroundStyle(isDropTargeted ? palette.accentText : palette.textTertiary)
                                        Text("Drop 16:9 thumbnail")
                                            .font(.system(size: 11))
                                            .foregroundStyle(isDropTargeted ? palette.accentText : palette.textSecondary)
                                    }
                                }
                            }
                        }
                        .frame(maxWidth: .infinity)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(
                                    isDropTargeted ? palette.accentText : palette.borderSubtle,
                                    style: StrokeStyle(
                                        lineWidth: isDropTargeted ? 1.5 : strokeWidth,
                                        dash: loadedCGImage == nil ? [4, 3] : []
                                    )
                                )
                        )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loadedCGImage != nil ? "Preview thumbnail full size" : "Open packaging to attach thumbnail")

                if let chosenTitle = snapshot.chosenWorkingTitle {
                    let isRTL = PromptTextDirection.inferred(from: chosenTitle) == .rightToLeft
                    Text(chosenTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                } else {
                    Text("No working title pinned yet.")
                        .font(.caption)
                        .foregroundStyle(palette.textTertiary)
                }

                if !snapshot.viewerPromise.isEmpty {
                    let isRTL = PromptTextDirection.inferred(from: snapshot.viewerPromise) == .rightToLeft
                    Text(snapshot.viewerPromise)
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                }

                if let onEditPackaging {
                    DanteStudioButton(
                        snapshot.hasContent ? "Edit Packaging" : "Add Packaging",
                        style: .secondary,
                        compact: true,
                        fullWidth: true,
                        isDisabled: isDisabled,
                        palette: palette,
                        action: onEditPackaging
                    )
                    .accessibilityIdentifier("macInspectorEditPackagingButton")
                }
            }
            .padding(DanteSpacing.spaceMD)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.settingsCardBackground, in: RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: DanteRadius.card, style: .continuous)
                    .strokeBorder(
                        isDropTargeted ? palette.accentText : palette.borderSubtle,
                        lineWidth: isDropTargeted ? 1.5 : strokeWidth
                    )
            )
            .onDrop(of: [.fileURL, .image], isTargeted: isDisabled ? .constant(false) : $isDropTargeted) { providers in
                guard !isDisabled, let onAttachThumbnailData else { return false }
                return PackagingDropHelperMac.handleImageDrop(
                    providers: providers,
                    onData: onAttachThumbnailData,
                    onError: { message in onErrorMessage?(message) }
                )
            }
        }
        .task(id: thumbnailTaskKey) {
            await loadThumbnail()
        }
        .sheet(isPresented: $isShowingLightbox) {
            PackagingThumbnailLightboxView(
                snapshot: snapshot,
                thumbnailStore: thumbnailStore,
                hydrationRevision: hydrationRevision,
                palette: palette,
                onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                onClose: { isShowingLightbox = false }
            )
            .frame(minWidth: 560, idealWidth: 720, minHeight: 380, idealHeight: 460)
        }
    }

    private func loadThumbnail() async {
        guard let assetID = snapshot.thumbnailAssetID,
              let store = thumbnailStore else {
            loadedCGImage = nil
            return
        }
        let cgImage = await store.loadCGImage(forAssetID: assetID, tier: .thumbnail)
        guard !Task.isCancelled else { return }
        if let cgImage {
            loadedCGImage = cgImage
        } else {
            loadedCGImage = nil
            onRequestHydrateThumbnail?(assetID)
        }
    }
}

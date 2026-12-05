//
//  PackagingHeaderView.swift
//  TextreamiOS
//
//  Adaptive iOS / iPadOS Title & Thumbnail Packaging Scratchpad (`#44`):
//  - iPhone (compact width), PromptFoldLayout, & Accessibility Dynamic Type:
//    renders a single >=44pt compact pill/ribbon and opens a `.sheet` (.medium/.large)
//  - iPad (regular width): height-capped inline collapsible card (<= 220pt) persisted via
//    `@AppStorage("dante.packagingHeaderExpanded")` defaulting to `false`
//  - Supports PhotosPicker (zero Photo Library permission prompt), `.fileImporter`,
//    `.onDrop`, and SwiftUI `PasteButton` (zero iOS clipboard permission nag)
//  - Leaf-local `@State` 250ms debounced drafts, WCAG AA (`accentText`/`statusWarningText`),
//    RTL, >=44pt touch targets, Dynamic Type stacking, and VoiceOver announcements.
//

import CoreGraphics
import Foundation
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

private nonisolated struct PastedThumbnailPayload: Transferable, Sendable {
    let data: Data

    static var transferRepresentation: some TransferRepresentation {
        DataRepresentation(importedContentType: .png) { PastedThumbnailPayload(data: $0) }
        DataRepresentation(importedContentType: .jpeg) { PastedThumbnailPayload(data: $0) }
        DataRepresentation(importedContentType: .heic) { PastedThumbnailPayload(data: $0) }
        DataRepresentation(importedContentType: .tiff) { PastedThumbnailPayload(data: $0) }
        DataRepresentation(importedContentType: .bmp) { PastedThumbnailPayload(data: $0) }
        DataRepresentation(importedContentType: .gif) { PastedThumbnailPayload(data: $0) }
        DataRepresentation(importedContentType: .image) { PastedThumbnailPayload(data: $0) }
    }
}

enum PackagingDropHelperIOS {
    static func handleImageProviders(
        _ providers: [NSItemProvider],
        onData: @escaping @MainActor (Data) -> Void,
        onError: @escaping @MainActor (String) -> Void
    ) -> Bool {
        for provider in providers {
            for type in ScriptThumbnailStore.allowedContentTypes {
                if provider.hasItemConformingToTypeIdentifier(type.identifier) {
                    _ = provider.loadFileRepresentation(forTypeIdentifier: type.identifier) { tempURL, error in
                        if let tempURL {
                            do {
                                let bytes = try ScriptThumbnailStore.readRegularFilePOSIX(
                                    at: tempURL,
                                    maxBytes: ScriptThumbnailStore.maxInputFileBytes
                                )
                                Task { @MainActor in onData(bytes) }
                            } catch {
                                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                                Task { @MainActor in onError(msg) }
                            }
                        } else if let error {
                            let msg = error.localizedDescription
                            Task { @MainActor in onError(msg) }
                        }
                    }
                    return true
                }
            }

            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { tempURL, error in
                    if let tempURL {
                        do {
                            let bytes = try ScriptThumbnailStore.readRegularFilePOSIX(
                                at: tempURL,
                                maxBytes: ScriptThumbnailStore.maxInputFileBytes
                            )
                            Task { @MainActor in onData(bytes) }
                        } catch {
                            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                            Task { @MainActor in onError(msg) }
                        }
                    } else {
                        let msg = error?.localizedDescription ?? ScriptThumbnailError.decodeFailed.localizedDescription
                        Task { @MainActor in onError(msg) }
                    }
                }
                return true
            }

            if provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
                provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, error in
                    let resolvedURL: URL?
                    if let data = item as? Data {
                        resolvedURL = URL(dataRepresentation: data, relativeTo: nil)
                    } else if let url = item as? URL {
                        resolvedURL = url
                    } else if let nsURL = item as? NSURL {
                        resolvedURL = nsURL as URL
                    } else {
                        resolvedURL = nil
                    }
                    guard let fileURL = resolvedURL, fileURL.isFileURL else {
                        let msg = error?.localizedDescription ?? ScriptThumbnailError.remoteURLForbidden.localizedDescription
                        Task { @MainActor in onError(msg) }
                        return
                    }
                    let didAccess = fileURL.startAccessingSecurityScopedResource()
                    defer {
                        if didAccess {
                            fileURL.stopAccessingSecurityScopedResource()
                        }
                    }
                    do {
                        let bytes = try ScriptThumbnailStore.readRegularFilePOSIX(
                            at: fileURL,
                            maxBytes: ScriptThumbnailStore.maxInputFileBytes
                        )
                        Task { @MainActor in onData(bytes) }
                    } catch {
                        let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        Task { @MainActor in onError(msg) }
                    }
                }
                return true
            }
        }
        return false
    }

    @MainActor
    static func announce(_ message: String) {
        UIAccessibility.post(notification: .announcement, argument: message)
    }
}

struct PackagingHeaderView: View {
    let scriptID: UUID
    let packaging: ScriptPackaging?
    let thumbnailStore: ScriptThumbnailStore
    let hydrationRevision: Int
    let isFoldedLayout: Bool
    let palette: DantePalette
    var preferredColorScheme: ColorScheme? = nil
    @Binding var isExpanded: Bool
    @Binding var isShowingEditorSheet: Bool
    var presentsSheetLocally: Bool = true
    let onCommitPackaging: @MainActor (_ scriptID: UUID, _ packaging: ScriptPackaging?, _ immediateDiskWrite: Bool) -> Void
    let onPromoteTitle: @MainActor (String) -> Void
    let onAttachThumbnailURL: @MainActor (URL) -> Void
    let onAttachThumbnailData: @MainActor (Data) -> Void
    let onRemoveThumbnail: @MainActor () -> Void
    let onRequestHydrateThumbnail: @MainActor (String) -> Void
    let onErrorMessage: @MainActor (String) -> Void

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var isDropTargeted = false

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var normalizedPackaging: ScriptPackaging? {
        packaging?.normalizedOrNil()
    }

    private var snapshot: PackagingReferenceSnapshot {
        PackagingReferenceSnapshot(packaging: normalizedPackaging)
    }

    private var allowsInlineExpansion: Bool {
        horizontalSizeClass == .regular && !isFoldedLayout && !dynamicTypeSize.isAccessibilitySize
    }

    var body: some View {
        let baseContent = Group {
            if allowsInlineExpansion && isExpanded {
                PackagingInlineEditorCardIOS(
                    scriptID: scriptID,
                    packaging: normalizedPackaging,
                    thumbnailStore: thumbnailStore,
                    hydrationRevision: hydrationRevision,
                    palette: palette,
                    preferredColorScheme: preferredColorScheme,
                    reduceMotion: reduceMotion,
                    onCollapse: {
                        if reduceMotion {
                            isExpanded = false
                        } else {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                isExpanded = false
                            }
                        }
                    },
                    onOpenFullSheet: { isShowingEditorSheet = true },
                    onCommitPackaging: onCommitPackaging,
                    onPromoteTitle: onPromoteTitle,
                    onAttachThumbnailURL: onAttachThumbnailURL,
                    onAttachThumbnailData: onAttachThumbnailData,
                    onRemoveThumbnail: onRemoveThumbnail,
                    onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                    onErrorMessage: onErrorMessage
                )
            } else if snapshot.hasContent {
                PackagingReferenceBanner(
                    snapshot: snapshot,
                    style: .compactDraftingRibbon,
                    thumbnailStore: thumbnailStore,
                    hydrationRevision: hydrationRevision,
                    palette: palette,
                    compact: true,
                    isDropTargeted: isDropTargeted,
                    onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                    onAction: {
                        openPackagingEditor()
                    },
                    actionSystemImage: allowsInlineExpansion ? "chevron.down" : "slider.horizontal.3"
                )
                .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                    PackagingDropHelperIOS.handleImageProviders(
                        providers,
                        onData: onAttachThumbnailData,
                        onError: onErrorMessage
                    )
                }
                .accessibilityIdentifier("iosPackagingCollapsedRibbon")
            } else {
                compactEmptyButton
            }
        }

        return Group {
            if presentsSheetLocally {
                baseContent.sheet(isPresented: $isShowingEditorSheet) {
                    PackagingEditorSheetIOS(
                        scriptID: scriptID,
                        packaging: normalizedPackaging,
                        thumbnailStore: thumbnailStore,
                        hydrationRevision: hydrationRevision,
                        palette: palette,
                        preferredColorScheme: preferredColorScheme,
                        onCommitPackaging: onCommitPackaging,
                        onPromoteTitle: onPromoteTitle,
                        onAttachThumbnailURL: onAttachThumbnailURL,
                        onAttachThumbnailData: onAttachThumbnailData,
                        onRemoveThumbnail: onRemoveThumbnail,
                        onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                        onErrorMessage: onErrorMessage,
                        onClose: { isShowingEditorSheet = false }
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                    .preferredColorScheme(preferredColorScheme)
                }
            } else {
                baseContent
            }
        }
    }

    private var compactEmptyButton: some View {
        Button {
            openPackagingEditor()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "plus")
                    .font(.caption.weight(.bold))
                Text("Add Title & Thumbnail")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(palette.accentText)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .frame(minHeight: 44)
            .background(
                isDropTargeted ? palette.accent.opacity(0.24) : palette.accentSubtle,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        isDropTargeted ? palette.accentText : palette.accent.opacity(0.32),
                        lineWidth: isDropTargeted ? 1.5 : strokeWidth
                    )
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
            PackagingDropHelperIOS.handleImageProviders(
                providers,
                onData: onAttachThumbnailData,
                onError: onErrorMessage
            )
        }
        .accessibilityLabel("Add Title and Thumbnail")
        .accessibilityIdentifier("iosPackagingAddButton")
    }

    private func openPackagingEditor() {
        if allowsInlineExpansion {
            if reduceMotion {
                isExpanded = true
            } else {
                withAnimation(.easeInOut(duration: 0.16)) {
                    isExpanded = true
                }
            }
        } else {
            isShowingEditorSheet = true
        }
    }
}

// MARK: - iPad Regular-Width Inline Card (Capped <= 220pt)

private struct PackagingInlineEditorCardIOS: View {
    let scriptID: UUID
    let packaging: ScriptPackaging?
    let thumbnailStore: ScriptThumbnailStore
    let hydrationRevision: Int
    let palette: DantePalette
    var preferredColorScheme: ColorScheme? = nil
    let reduceMotion: Bool
    let onCollapse: @MainActor () -> Void
    let onOpenFullSheet: @MainActor () -> Void
    let onCommitPackaging: @MainActor (_ scriptID: UUID, _ packaging: ScriptPackaging?, _ immediateDiskWrite: Bool) -> Void
    let onPromoteTitle: @MainActor (String) -> Void
    let onAttachThumbnailURL: @MainActor (URL) -> Void
    let onAttachThumbnailData: @MainActor (Data) -> Void
    let onRemoveThumbnail: @MainActor () -> Void
    let onRequestHydrateThumbnail: @MainActor (String) -> Void
    let onErrorMessage: @MainActor (String) -> Void

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @State private var draftOwnerScriptID: UUID?
    @State private var draftTitles: [String] = []
    @State private var draftSelectedIndex: Int = 0
    @State private var draftPromise: String = ""
    @State private var draftThumbnailAssetID: String?
    @State private var hasPendingDirtyDraft = false
    @State private var debounceTask: Task<Void, Never>?
    @State private var loadedCGImage: CGImage?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isDropTargeted = false
    @State private var isShowingLightbox = false

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var thumbnailTaskKey: String {
        "\(packaging?.thumbnailAssetID ?? "")#ipad#\(hydrationRevision)"
    }

    var body: some View {
        let isPromiseRTL = PromptTextDirection.inferred(from: draftPromise) == .rightToLeft

        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 4) {
                Label("Title & Thumbnail", systemImage: "rectangle.stack.badge.play")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)

                Spacer(minLength: 4)

                if draftTitles.count < ScriptPackaging.maxWorkingTitlesCount {
                    Button {
                        draftTitles.append("")
                    } label: {
                        Label("Title", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 8)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add working title variant")
                    .accessibilityIdentifier("iosPackagingInlineAddTitleButton")
                }

                Button("All Options") {
                    flushPendingDraft(immediateDiskWrite: true)
                    onOpenFullSheet()
                }
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.accentText)
                .padding(.horizontal, 6)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())

                Button {
                    flushPendingDraft(immediateDiskWrite: true)
                    onCollapse()
                } label: {
                    Image(systemName: "chevron.up")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Collapse packaging")
                .accessibilityIdentifier("iosPackagingCollapseButton")
            }

            HStack(alignment: .top, spacing: 12) {
                Group {
                    if let cgImage = loadedCGImage {
                        Button {
                            isShowingLightbox = true
                        } label: {
                            Image(decorative: cgImage, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                                .frame(width: 144, height: 81)
                                .clipped()
                                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                .overlay(
                                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                                        .strokeBorder(
                                            isDropTargeted ? palette.accentText : palette.borderSubtle,
                                            lineWidth: isDropTargeted ? 1.5 : strokeWidth
                                        )
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Preview thumbnail full size")
                    } else {
                        PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                            ZStack {
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .fill(isDropTargeted ? palette.accentSubtle : palette.canvasBackground)
                                VStack(spacing: 4) {
                                    Image(systemName: packaging?.thumbnailAssetID != nil ? "icloud.and.arrow.down" : "photo.badge.plus")
                                        .font(.callout)
                                        .foregroundStyle(palette.accentText)
                                    Text(packaging?.thumbnailAssetID != nil ? "Syncing…" : "Add 16:9")
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                }
                            }
                            .frame(width: 144, height: 81)
                            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(
                                        isDropTargeted ? palette.accentText : palette.borderSubtle,
                                        lineWidth: isDropTargeted ? 1.5 : strokeWidth
                                    )
                            )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Choose thumbnail image")
                    }
                }
                .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                    PackagingDropHelperIOS.handleImageProviders(
                        providers,
                        onData: onAttachThumbnailData,
                        onError: onErrorMessage
                    )
                }

                VStack(alignment: .leading, spacing: 6) {
                    ScrollView(.vertical, showsIndicators: draftTitles.count > 1) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(draftTitles.indices), id: \.self) { index in
                                inlineTitleRow(at: index)
                            }
                        }
                    }
                    .frame(maxHeight: 88)

                    TextField(
                        "Core Viewer Promise (first 15s payoff)…",
                        text: Binding(
                            get: { draftPromise },
                            set: { newValue in
                                let clamped = ScriptPackaging.sanitizeViewerPromise(newValue, trimOuterWhitespace: false)
                                if draftPromise != clamped {
                                    draftPromise = clamped
                                    scheduleDraftCommit(immediateDiskWrite: false)
                                }
                            }
                        )
                    )
                    .font(.caption)
                    .foregroundStyle(palette.textPrimary)
                    .environment(\.layoutDirection, isPromiseRTL ? .rightToLeft : .leftToRight)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
                    )
                    .onSubmit { flushPendingDraft(immediateDiskWrite: true) }
                    .accessibilityLabel("Core Viewer Promise")
                }
            }
        }
        .padding(10)
        .frame(maxHeight: 220, alignment: .top)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Title and thumbnail packaging")
        .accessibilityIdentifier("iosPackagingHeaderLandmark")
        .onAppear {
            syncFromModel(for: scriptID, packaging: packaging)
        }
        .onChange(of: scriptID) { _, newID in
            flushPendingDraft(immediateDiskWrite: true)
            syncFromModel(for: newID, packaging: packaging)
        }
        .onChange(of: packaging) { _, newValue in
            let nextNormalized = newValue?.normalizedOrNil()
            if draftOwnerScriptID == scriptID {
                draftThumbnailAssetID = nextNormalized?.thumbnailAssetID
            }
            guard !hasPendingDirtyDraft else { return }
            syncFromModel(for: scriptID, packaging: nextNormalized)
        }
        .onChange(of: selectedPhotoItem) { _, item in
            guard let item else { return }
            Task { @MainActor in
                defer { selectedPhotoItem = nil }
                do {
                    if let data = try await item.loadTransferable(type: Data.self) {
                        onAttachThumbnailData(data)
                    } else {
                        onErrorMessage(ScriptThumbnailError.decodeFailed.localizedDescription)
                    }
                } catch {
                    onErrorMessage(error.localizedDescription)
                }
            }
        }
        .sheet(isPresented: $isShowingLightbox) {
            PackagingThumbnailLightboxView(
                snapshot: PackagingReferenceSnapshot(packaging: buildPackaging() ?? packaging),
                thumbnailStore: thumbnailStore,
                hydrationRevision: hydrationRevision,
                palette: palette,
                onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                onClose: { isShowingLightbox = false }
            )
            .preferredColorScheme(preferredColorScheme)
        }
        .onDisappear {
            flushPendingDraft(immediateDiskWrite: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            flushPendingDraft(immediateDiskWrite: true)
        }
        .task(id: thumbnailTaskKey) {
            await loadThumbnail()
        }
    }

    private func inlineTitleRow(at index: Int) -> some View {
        let text = draftTitles.indices.contains(index) ? draftTitles[index] : ""
        let isSelected = index == draftSelectedIndex
        let count = text.count
        let isOver = count > ScriptPackaging.youtubeRecommendedTitleLength
        let isRTL = PromptTextDirection.inferred(from: text) == .rightToLeft

        return HStack(spacing: 4) {
            Button {
                draftSelectedIndex = index
                scheduleDraftCommit(immediateDiskWrite: true)
            } label: {
                Image(systemName: isSelected ? "star.fill" : "star")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityLabel(isSelected ? "Chosen title \(index + 1)" : "Choose title \(index + 1)")

            TextField(
                index == 0 ? "Working YouTube title…" : "Title variant \(index + 1)…",
                text: Binding(
                    get: { draftTitles.indices.contains(index) ? draftTitles[index] : "" },
                    set: { newValue in
                        guard draftTitles.indices.contains(index) else { return }
                        let clamped = ScriptPackaging.sanitizeWorkingTitle(newValue, trimOuterWhitespace: false)
                        if draftTitles[index] != clamped {
                            draftTitles[index] = clamped
                            scheduleDraftCommit(immediateDiskWrite: false)
                        }
                    }
                )
            )
            .font(.caption.weight(isSelected ? .semibold : .regular))
            .foregroundStyle(palette.textPrimary)
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
            .onSubmit { flushPendingDraft(immediateDiskWrite: true) }

            if count > 0 {
                HStack(spacing: 2) {
                    if isOver {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption2)
                            .foregroundStyle(palette.statusWarningText)
                    }
                    Text("\(count)/\(ScriptPackaging.youtubeRecommendedTitleLength)")
                        .font(.caption2.monospacedDigit().weight(isOver ? .semibold : .regular))
                        .foregroundStyle(isOver ? palette.statusWarningText : palette.textTertiary)
                }
                .fixedSize()
                .accessibilityLabel(
                    isOver
                        ? "\(count) of 70 characters, warning, may truncate on YouTube"
                        : "\(count) of 70 characters"
                )
            }
        }
    }

    private func syncFromModel(for targetID: UUID, packaging: ScriptPackaging?) {
        debounceTask?.cancel()
        debounceTask = nil
        draftOwnerScriptID = targetID
        let titles = packaging?.workingTitles ?? []
        draftTitles = titles.isEmpty ? [""] : titles
        draftSelectedIndex = packaging?.clampedSelectedIndex ?? 0
        draftPromise = packaging?.viewerPromise ?? ""
        draftThumbnailAssetID = packaging?.thumbnailAssetID
        hasPendingDirtyDraft = false
    }

    private func buildPackaging() -> ScriptPackaging? {
        var cleaned: [String] = []
        var mappedIdx = 0
        var didMap = false
        for (idx, raw) in draftTitles.prefix(ScriptPackaging.maxWorkingTitlesCount).enumerated() {
            let clean = ScriptPackaging.sanitizeWorkingTitle(raw)
            guard !clean.isEmpty else { continue }
            if idx == draftSelectedIndex {
                mappedIdx = cleaned.count
                didMap = true
            }
            cleaned.append(clean)
        }
        if !didMap { mappedIdx = 0 }
        return ScriptPackaging(
            workingTitles: cleaned,
            selectedWorkingTitleIndex: mappedIdx,
            viewerPromise: draftPromise,
            thumbnailAssetID: draftThumbnailAssetID
        ).normalizedOrNil()
    }

    private func scheduleDraftCommit(immediateDiskWrite: Bool) {
        hasPendingDirtyDraft = true
        let ownerID = draftOwnerScriptID ?? scriptID
        debounceTask?.cancel()
        debounceTask = nil
        if immediateDiskWrite {
            let payload = buildPackaging()
            hasPendingDirtyDraft = false
            onCommitPackaging(ownerID, payload, true)
            return
        }
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            debounceTask = nil
            let payload = buildPackaging()
            hasPendingDirtyDraft = false
            onCommitPackaging(ownerID, payload, false)
        }
    }

    private func flushPendingDraft(immediateDiskWrite: Bool) {
        guard hasPendingDirtyDraft else {
            debounceTask?.cancel()
            debounceTask = nil
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        let ownerID = draftOwnerScriptID ?? scriptID
        let payload = buildPackaging()
        hasPendingDirtyDraft = false
        onCommitPackaging(ownerID, payload, immediateDiskWrite)
    }

    private func loadThumbnail() async {
        guard let assetID = packaging?.thumbnailAssetID else {
            loadedCGImage = nil
            return
        }
        let cgImage = await thumbnailStore.loadCGImage(forAssetID: assetID, tier: .thumbnail)
        guard !Task.isCancelled else { return }
        if let cgImage {
            loadedCGImage = cgImage
        } else {
            loadedCGImage = nil
            onRequestHydrateThumbnail(assetID)
        }
    }
}

// MARK: - Full iOS / iPadOS Packaging Editor Sheet (`.medium` / `.large`)

struct PackagingEditorSheetIOS: View {
    let scriptID: UUID
    let packaging: ScriptPackaging?
    let thumbnailStore: ScriptThumbnailStore
    let hydrationRevision: Int
    let palette: DantePalette
    var preferredColorScheme: ColorScheme? = nil
    var errorMessage: Binding<String?>? = nil
    let onCommitPackaging: @MainActor (_ scriptID: UUID, _ packaging: ScriptPackaging?, _ immediateDiskWrite: Bool) -> Void
    let onPromoteTitle: @MainActor (String) -> Void
    let onAttachThumbnailURL: @MainActor (URL) -> Void
    let onAttachThumbnailData: @MainActor (Data) -> Void
    let onRemoveThumbnail: @MainActor () -> Void
    let onRequestHydrateThumbnail: @MainActor (String) -> Void
    let onErrorMessage: @MainActor (String) -> Void
    let onClose: @MainActor () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    @State private var draftOwnerScriptID: UUID?
    @State private var draftTitles: [String] = []
    @State private var draftSelectedIndex: Int = 0
    @State private var draftPromise: String = ""
    @State private var draftThumbnailAssetID: String?
    @State private var hasPendingDirtyDraft = false
    @State private var debounceTask: Task<Void, Never>?
    @State private var loadedCGImage: CGImage?
    @State private var selectedPhotoItem: PhotosPickerItem?
    @State private var isShowingFileImporter = false
    @State private var isShowingLightbox = false
    @State private var isDropTargeted = false
    @State private var localErrorMessage: String? = nil

    private var activeErrorMessage: String? {
        errorMessage?.wrappedValue ?? localErrorMessage
    }

    private func reportError(_ message: String) {
        if let errorMessage {
            errorMessage.wrappedValue = message
        } else {
            localErrorMessage = message
        }
        onErrorMessage(message)
        PackagingDropHelperIOS.announce(message)
    }

    private func clearError() {
        errorMessage?.wrappedValue = nil
        localErrorMessage = nil
    }

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var thumbnailTaskKey: String {
        "\(packaging?.thumbnailAssetID ?? "")#sheet#\(hydrationRevision)"
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    if let message = activeErrorMessage {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.callout)
                                .foregroundStyle(palette.statusWarningText)
                                .accessibilityHidden(true)
                            Text(message)
                                .font(.caption)
                                .foregroundStyle(palette.textPrimary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Button {
                                clearError()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.textSecondary)
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss packaging error")
                        }
                        .padding(10)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .strokeBorder(palette.statusWarningText, lineWidth: strokeWidth)
                        )
                        .accessibilityIdentifier("iosPackagingSheetErrorBanner")
                    }

                    thumbnailSection
                    workingTitlesSection
                    viewerPromiseSection
                }
                .padding(16)
            }
            .background(palette.canvasBackground)
            .navigationTitle("Title & Thumbnail")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        flushPendingDraft(immediateDiskWrite: true)
                        onClose()
                    }
                    .accessibilityIdentifier("iosPackagingDoneButton")
                }
            }
        }
        .onAppear {
            syncFromModel(for: scriptID, packaging: packaging)
        }
        .onChange(of: scriptID) { _, newID in
            flushPendingDraft(immediateDiskWrite: true)
            syncFromModel(for: newID, packaging: packaging)
        }
        .onChange(of: packaging) { _, newValue in
            let nextNormalized = newValue?.normalizedOrNil()
            if draftOwnerScriptID == scriptID {
                draftThumbnailAssetID = nextNormalized?.thumbnailAssetID
            }
            guard !hasPendingDirtyDraft else { return }
            syncFromModel(for: scriptID, packaging: nextNormalized)
        }
        .onChange(of: selectedPhotoItem) { _, item in
            guard let item else { return }
            Task { @MainActor in
                defer { selectedPhotoItem = nil }
                do {
                    if let data = try await item.loadTransferable(type: Data.self) {
                        clearError()
                        onAttachThumbnailData(data)
                    } else {
                        reportError(ScriptThumbnailError.decodeFailed.localizedDescription)
                    }
                } catch {
                    reportError(error.localizedDescription)
                }
            }
        }
        .fileImporter(
            isPresented: $isShowingFileImporter,
            allowedContentTypes: ScriptThumbnailStore.allowedContentTypes,
            allowsMultipleSelection: false
        ) { result in
            switch result {
            case .success(let urls):
                if let first = urls.first {
                    clearError()
                    onAttachThumbnailURL(first)
                }
            case .failure(let error):
                reportError(error.localizedDescription)
            }
        }
        .sheet(isPresented: $isShowingLightbox) {
            PackagingThumbnailLightboxView(
                snapshot: PackagingReferenceSnapshot(packaging: buildPackaging() ?? packaging),
                thumbnailStore: thumbnailStore,
                hydrationRevision: hydrationRevision,
                palette: palette,
                onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                onClose: { isShowingLightbox = false }
            )
            .preferredColorScheme(preferredColorScheme)
        }
        .onDisappear {
            flushPendingDraft(immediateDiskWrite: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)) { _ in
            flushPendingDraft(immediateDiskWrite: true)
        }
        .task(id: thumbnailTaskKey) {
            await loadThumbnail()
        }
    }

    // MARK: - Thumbnail Section

    private var thumbnailSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Thumbnail Reference (16:9)")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(palette.textPrimary)

            Button {
                if loadedCGImage != nil {
                    isShowingLightbox = true
                }
            } label: {
                Color.clear
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(isDropTargeted ? palette.accentSubtle : palette.surface)
                            if let cgImage = loadedCGImage {
                                Image(decorative: cgImage, scale: 1.0)
                                    .resizable()
                                    .scaledToFill()
                                    .clipped()
                            } else if packaging?.thumbnailAssetID != nil {
                                VStack(spacing: 6) {
                                    Image(systemName: "icloud.and.arrow.down")
                                        .font(.title3)
                                        .foregroundStyle(palette.accentText)
                                    Text("Thumbnail stored on original device — enable iCloud Sync or attach locally.")
                                        .font(.caption)
                                        .foregroundStyle(palette.textSecondary)
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 16)
                                }
                            } else {
                                VStack(spacing: 6) {
                                    Image(systemName: "photo.badge.plus")
                                        .font(.title3)
                                        .foregroundStyle(palette.accentText)
                                    Text("Attach a 16:9 thumbnail mockup")
                                        .font(.callout.weight(.medium))
                                        .foregroundStyle(palette.textSecondary)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? palette.accentText : palette.borderSubtle,
                                lineWidth: isDropTargeted ? 1.5 : strokeWidth
                            )
                    )
            }
            .buttonStyle(.plain)
            .disabled(loadedCGImage == nil)
            .onDrop(of: [.image, .fileURL], isTargeted: $isDropTargeted) { providers in
                PackagingDropHelperIOS.handleImageProviders(
                    providers,
                    onData: { data in
                        clearError()
                        onAttachThumbnailData(data)
                    },
                    onError: { message in
                        reportError(message)
                    }
                )
            }
            .accessibilityLabel(loadedCGImage != nil ? "Preview thumbnail full size" : "Thumbnail preview area")

            let actionRow = Group {
                PhotosPicker(selection: $selectedPhotoItem, matching: .images) {
                    Label("Photos", systemImage: "photo.on.rectangle")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 44)
                        .padding(.horizontal, 12)
                        .background(palette.accentSubtle, in: Capsule())
                        .foregroundStyle(palette.accentText)
                }
                .accessibilityIdentifier("iosPackagingPhotosButton")

                Button {
                    isShowingFileImporter = true
                } label: {
                    Label("Files", systemImage: "folder")
                        .font(.caption.weight(.semibold))
                        .frame(minHeight: 44)
                        .padding(.horizontal, 12)
                        .background(palette.surface, in: Capsule())
                        .foregroundStyle(palette.textPrimary)
                        .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: strokeWidth))
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("iosPackagingFilesButton")

                PasteButton(payloadType: PastedThumbnailPayload.self) { payloads in
                    if let first = payloads.first {
                        clearError()
                        onAttachThumbnailData(first.data)
                    } else {
                        reportError("No supported image found on the clipboard.")
                    }
                }
                .labelStyle(.titleAndIcon)
                .frame(minHeight: 44)

                if loadedCGImage != nil || packaging?.thumbnailAssetID != nil {
                    Button(role: .destructive) {
                        clearError()
                        onRemoveThumbnail()
                        PackagingDropHelperIOS.announce("Thumbnail removed")
                    } label: {
                        Label("Remove", systemImage: "trash")
                            .font(.caption.weight(.semibold))
                            .frame(minHeight: 44)
                            .padding(.horizontal, 12)
                            .background(palette.surface, in: Capsule())
                            .foregroundStyle(palette.statusDanger)
                            .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: strokeWidth))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosPackagingRemoveThumbnailButton")
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    actionRow
                }
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        actionRow
                    }
                }
            }
        }
    }

    // MARK: - Working Titles Section

    private var workingTitlesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            let addTitleButton = Group {
                if draftTitles.count < ScriptPackaging.maxWorkingTitlesCount {
                    Button {
                        draftTitles.append("")
                    } label: {
                        Label("Add Title", systemImage: "plus")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosPackagingAddTitleButton")
                }
            }

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Working Title Variants")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    addTitleButton
                }
            } else {
                HStack {
                    Text("Working Title Variants")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    addTitleButton
                }
            }

            ForEach(Array(draftTitles.indices), id: \.self) { index in
                sheetTitleRow(at: index)
            }
        }
    }

    private func sheetTitleRow(at index: Int) -> some View {
        let text = draftTitles.indices.contains(index) ? draftTitles[index] : ""
        let isSelected = index == draftSelectedIndex
        let count = text.count
        let isOver = count > ScriptPackaging.youtubeRecommendedTitleLength
        let isRTL = PromptTextDirection.inferred(from: text) == .rightToLeft
        let cleanTitle = ScriptPackaging.sanitizeWorkingTitle(text)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Button {
                    draftSelectedIndex = index
                    scheduleDraftCommit(immediateDiskWrite: true)
                } label: {
                    Image(systemName: isSelected ? "star.fill" : "star")
                        .font(.callout.weight(.semibold))
                        .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
                .accessibilityLabel(isSelected ? "Chosen working title \(index + 1)" : "Choose working title \(index + 1)")

                TextField(
                    index == 0 ? "Working YouTube title…" : "Title variant \(index + 1)…",
                    text: Binding(
                        get: { draftTitles.indices.contains(index) ? draftTitles[index] : "" },
                        set: { newValue in
                            guard draftTitles.indices.contains(index) else { return }
                            let clamped = ScriptPackaging.sanitizeWorkingTitle(newValue, trimOuterWhitespace: false)
                            if draftTitles[index] != clamped {
                                draftTitles[index] = clamped
                                scheduleDraftCommit(immediateDiskWrite: false)
                            }
                        }
                    )
                )
                .font(.callout.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(palette.textPrimary)
                .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
                .padding(.horizontal, 10)
                .padding(.vertical, 10)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(
                            isSelected ? palette.accentText.opacity(0.5) : palette.borderSubtle,
                            lineWidth: strokeWidth
                        )
                )
                .onSubmit { flushPendingDraft(immediateDiskWrite: true) }

                Menu {
                    Button("Use as Script Title") {
                        flushPendingDraft(immediateDiskWrite: true)
                        onPromoteTitle(cleanTitle)
                        PackagingDropHelperIOS.announce("Script title updated")
                    }
                    .disabled(cleanTitle.isEmpty)

                    Button("Copy Title") {
                        UIPasteboard.general.string = cleanTitle
                        PackagingDropHelperIOS.announce("Title copied")
                    }
                    .disabled(cleanTitle.isEmpty)

                    Divider()

                    Button("Remove Variant", role: .destructive) {
                        removeTitleSlot(at: index)
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.callout)
                        .foregroundStyle(palette.textSecondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Actions for title variant \(index + 1)")
            }

            if count > 0 {
                HStack(spacing: 4) {
                    if isOver {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(palette.statusWarningText)
                    }
                    Text(
                        isOver
                            ? "\(count)/\(ScriptPackaging.youtubeRecommendedTitleLength) · may truncate on YouTube"
                            : "\(count)/\(ScriptPackaging.youtubeRecommendedTitleLength)"
                    )
                    .font(.caption)
                    .foregroundStyle(isOver ? palette.statusWarningText : palette.textTertiary)
                }
                .padding(.leading, 52)
            }
        }
    }

    // MARK: - Core Viewer Promise

    private var viewerPromiseSection: some View {
        let isRTL = PromptTextDirection.inferred(from: draftPromise) == .rightToLeft
        let count = draftPromise.count

        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Core Viewer Promise")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                if count >= 200 {
                    Text("\(count)/\(ScriptPackaging.maxViewerPromiseCharacters)")
                        .font(.caption)
                        .foregroundStyle(count >= ScriptPackaging.maxViewerPromiseCharacters ? palette.statusWarningText : palette.textTertiary)
                }
            }

            TextField(
                "What must the first 15 seconds pay off?",
                text: Binding(
                    get: { draftPromise },
                    set: { newValue in
                        let clamped = ScriptPackaging.sanitizeViewerPromise(newValue, trimOuterWhitespace: false)
                        if draftPromise != clamped {
                            draftPromise = clamped
                            scheduleDraftCommit(immediateDiskWrite: false)
                        }
                    }
                ),
                axis: .vertical
            )
            .lineLimit(1...3)
            .font(.callout)
            .foregroundStyle(palette.textPrimary)
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            .padding(10)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
            )
            .onSubmit { flushPendingDraft(immediateDiskWrite: true) }
            .accessibilityIdentifier("iosPackagingPromiseField")
        }
    }

    // MARK: - Helpers

    private func syncFromModel(for targetID: UUID, packaging: ScriptPackaging?) {
        debounceTask?.cancel()
        debounceTask = nil
        draftOwnerScriptID = targetID
        let titles = packaging?.workingTitles ?? []
        draftTitles = titles.isEmpty ? [""] : titles
        draftSelectedIndex = packaging?.clampedSelectedIndex ?? 0
        draftPromise = packaging?.viewerPromise ?? ""
        draftThumbnailAssetID = packaging?.thumbnailAssetID
        hasPendingDirtyDraft = false
    }

    private func removeTitleSlot(at index: Int) {
        guard draftTitles.indices.contains(index) else { return }
        draftTitles.remove(at: index)
        if draftTitles.isEmpty {
            draftTitles = [""]
            draftSelectedIndex = 0
        } else if draftSelectedIndex > index {
            draftSelectedIndex -= 1
        } else if draftSelectedIndex >= draftTitles.count {
            draftSelectedIndex = draftTitles.count - 1
        }
        scheduleDraftCommit(immediateDiskWrite: true)
    }

    private func buildPackaging() -> ScriptPackaging? {
        var cleaned: [String] = []
        var mappedIdx = 0
        var didMap = false
        for (idx, raw) in draftTitles.prefix(ScriptPackaging.maxWorkingTitlesCount).enumerated() {
            let clean = ScriptPackaging.sanitizeWorkingTitle(raw)
            guard !clean.isEmpty else { continue }
            if idx == draftSelectedIndex {
                mappedIdx = cleaned.count
                didMap = true
            }
            cleaned.append(clean)
        }
        if !didMap { mappedIdx = 0 }
        return ScriptPackaging(
            workingTitles: cleaned,
            selectedWorkingTitleIndex: mappedIdx,
            viewerPromise: draftPromise,
            thumbnailAssetID: draftThumbnailAssetID
        ).normalizedOrNil()
    }

    private func scheduleDraftCommit(immediateDiskWrite: Bool) {
        hasPendingDirtyDraft = true
        let ownerID = draftOwnerScriptID ?? scriptID
        debounceTask?.cancel()
        debounceTask = nil
        if immediateDiskWrite {
            let payload = buildPackaging()
            hasPendingDirtyDraft = false
            onCommitPackaging(ownerID, payload, true)
            return
        }
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            debounceTask = nil
            let payload = buildPackaging()
            hasPendingDirtyDraft = false
            onCommitPackaging(ownerID, payload, false)
        }
    }

    private func flushPendingDraft(immediateDiskWrite: Bool) {
        guard hasPendingDirtyDraft else {
            debounceTask?.cancel()
            debounceTask = nil
            return
        }
        debounceTask?.cancel()
        debounceTask = nil
        let ownerID = draftOwnerScriptID ?? scriptID
        let payload = buildPackaging()
        hasPendingDirtyDraft = false
        onCommitPackaging(ownerID, payload, immediateDiskWrite)
    }

    private func loadThumbnail() async {
        guard let assetID = packaging?.thumbnailAssetID else {
            loadedCGImage = nil
            return
        }
        let cgImage = await thumbnailStore.loadCGImage(forAssetID: assetID, tier: .thumbnail)
        guard !Task.isCancelled else { return }
        if let cgImage {
            loadedCGImage = cgImage
        } else {
            loadedCGImage = nil
            onRequestHydrateThumbnail(assetID)
        }
    }
}

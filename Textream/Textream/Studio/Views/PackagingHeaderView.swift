//
//  PackagingHeaderView.swift
//  Dante for Creators
//
//  Collapsible Write-stage Packaging Header for macOS (`#44`):
//  - Primary home for Working Title Variants (up to 10, chosen star, 70-char YouTube warning,
//    Copy, Use as Script Title), Core Viewer Promise, and 16:9 drag-and-drop Thumbnail reference
//  - Leaf-local `@State` 250ms debounced draft buffers so keystrokes stay off `ContentView` (`PERF-3`)
//  - Hard height cap (`<= 190pt` standard / `<= 160pt` compact) with internal scrollable title list (`UX-2`)
//  - Synchronous `NSItemProvider.loadFileRepresentation` byte capture (`FAIL-4`) + `NSOpenPanel` + paste
//  - WCAG AA (`accentText` / `statusWarningText`), RTL, `reduceMotion`, Increased Contrast, VoiceOver (`UX-5`)
//

import AppKit
import CoreGraphics
import Foundation
import SwiftUI
import UniformTypeIdentifiers

enum PackagingDropHelperMac {
    @MainActor
    static func chooseImageURLFromPanel() -> URL? {
        let panel = NSOpenPanel()
        panel.title = "Choose Thumbnail Image"
        panel.prompt = "Attach Thumbnail"
        panel.allowedContentTypes = ScriptThumbnailStore.allowedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        return panel.runModal() == .OK ? panel.url : nil
    }

    @MainActor
    static func pasteImageFromClipboard() -> Result<Data, Error>? {
        let pb = NSPasteboard.general
        let preferredTypes: [NSPasteboard.PasteboardType] = [
            .png,
            NSPasteboard.PasteboardType("public.jpeg"),
            NSPasteboard.PasteboardType("public.heic"),
            NSPasteboard.PasteboardType("org.webmproject.webp"),
            .tiff,
        ]
        for pbType in preferredTypes {
            if let data = pb.data(forType: pbType), !data.isEmpty {
                return .success(data)
            }
        }
        // If Finder copied file URLs are present, read the actual image file and NEVER fall through
        // to `NSImage(pasteboard:)`, which would silently attach the Finder document icon on error.
        if let urls = pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL],
           !urls.isEmpty {
            guard let imageURL = urls.first(where: { ScriptThumbnailStore.isSupportedImageFileURL($0) }) else {
                return .failure(ScriptThumbnailError.unsupportedImageFormat)
            }
            let didAccess = imageURL.startAccessingSecurityScopedResource()
            defer {
                if didAccess {
                    imageURL.stopAccessingSecurityScopedResource()
                }
            }
            do {
                let data = try ScriptThumbnailStore.readRegularFilePOSIX(
                    at: imageURL,
                    maxBytes: ScriptThumbnailStore.maxInputFileBytes
                )
                return .success(data)
            } catch {
                return .failure(error)
            }
        }
        if let image = NSImage(pasteboard: pb), let tiff = image.tiffRepresentation {
            return .success(tiff)
        }
        return nil
    }

    /// Synchronously captures bytes inside `NSItemProvider.loadFileRepresentation` before macOS deletes
    /// sandboxed drop temporaries (`FAIL-4`), then invokes `onData` or `onError` on `@MainActor`.
    static func handleImageDrop(
        providers: [NSItemProvider],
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
                                DispatchQueue.main.async { onData(bytes) }
                            } catch {
                                let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                                DispatchQueue.main.async { onError(message) }
                            }
                        } else if let error {
                            DispatchQueue.main.async { onError(error.localizedDescription) }
                        }
                    }
                    return true
                }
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
                        DispatchQueue.main.async {
                            onError(error?.localizedDescription ?? ScriptThumbnailError.remoteURLForbidden.localizedDescription)
                        }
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
                        DispatchQueue.main.async { onData(bytes) }
                    } catch {
                        let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                        DispatchQueue.main.async { onError(message) }
                    }
                }
                return true
            }

            if provider.hasItemConformingToTypeIdentifier(UTType.image.identifier) {
                _ = provider.loadFileRepresentation(forTypeIdentifier: UTType.image.identifier) { tempURL, error in
                    if let tempURL {
                        do {
                            let bytes = try ScriptThumbnailStore.readRegularFilePOSIX(
                                at: tempURL,
                                maxBytes: ScriptThumbnailStore.maxInputFileBytes
                            )
                            DispatchQueue.main.async { onData(bytes) }
                        } catch {
                            let message = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                            DispatchQueue.main.async { onError(message) }
                        }
                    } else {
                        DispatchQueue.main.async {
                            onError(error?.localizedDescription ?? ScriptThumbnailError.decodeFailed.localizedDescription)
                        }
                    }
                }
                return true
            }
        }
        return false
    }
}

struct PackagingHeaderView: View {
    let scriptID: UUID
    let packaging: ScriptPackaging?
    let thumbnailStore: ScriptThumbnailStore
    let hydrationRevision: Int
    let isDisabled: Bool
    let isCompactHeight: Bool
    let palette: DantePalette
    let reduceMotion: Bool
    @Binding var isExpanded: Bool
    var showEmptyPrompt: Bool = true
    var focusRequestID: UUID? = nil
    var onConsumeFocusRequest: (() -> Void)? = nil
    let onCommitPackaging: (_ scriptID: UUID, _ packaging: ScriptPackaging?, _ immediateDiskWrite: Bool) -> Void
    let onPromoteTitle: (String) -> Void
    let onAttachThumbnailURL: (URL) -> Void
    let onAttachThumbnailData: (Data) -> Void
    let onRemoveThumbnail: () -> Void
    let onRequestHydrateThumbnail: (String) -> Void
    var onErrorMessage: ((String) -> Void)? = nil
    var onPreviewThumbnail: (() -> Void)? = nil

    private enum FocusTarget: Hashable {
        case title(Int)
        case promise
    }

    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @FocusState private var focusedField: FocusTarget?

    @State private var draftOwnerScriptID: UUID?
    @State private var draftTitles: [String] = []
    @State private var draftSelectedIndex: Int = 0
    @State private var draftPromise: String = ""
    @State private var draftThumbnailAssetID: String?
    @State private var hasPendingDirtyDraft = false
    @State private var debounceTask: Task<Void, Never>?
    @State private var isDropTargeted = false
    @State private var isShowingLightbox = false
    @State private var loadedCGImage: CGImage?
    @State private var copiedTitleIndex: Int?

    private var strokeWidth: CGFloat {
        colorSchemeContrast == .increased ? 1.5 : 1
    }

    private var normalizedPackaging: ScriptPackaging? {
        packaging?.normalizedOrNil()
    }

    private var currentSnapshot: PackagingReferenceSnapshot {
        PackagingReferenceSnapshot(packaging: normalizedPackaging)
    }

    private var thumbnailTaskKey: String {
        "\(normalizedPackaging?.thumbnailAssetID ?? "")#\(hydrationRevision)"
    }

    var body: some View {
        Group {
            if !isExpanded {
                if let snapshot = normalizedPackaging.map({ PackagingReferenceSnapshot(packaging: $0) }),
                   snapshot.hasContent {
                    centeredContainer(topPadding: 8, bottomPadding: 2) {
                        PackagingReferenceBanner(
                            snapshot: snapshot,
                            style: .compactDraftingRibbon,
                            thumbnailStore: thumbnailStore,
                            hydrationRevision: hydrationRevision,
                            palette: palette,
                            compact: false,
                            isDropTargeted: isDropTargeted,
                            onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                            onAction: { toggleExpanded(true) }
                        )
                        .onDrop(of: [.fileURL, .image], isTargeted: isDisabled ? .constant(false) : $isDropTargeted) { providers in
                            handleDropProviders(providers)
                        }
                        .accessibilityIdentifier("macPackagingCollapsedRibbon")
                    }
                } else if showEmptyPrompt {
                    centeredContainer(topPadding: 8, bottomPadding: 2) {
                        HStack(spacing: 8) {
                            Button {
                                toggleExpanded(true)
                                ensureInitialTitleSlot(focus: true)
                            } label: {
                                HStack(spacing: 5) {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .bold))
                                    Text("Add Title & Thumbnail")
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
                            .accessibilityIdentifier("macPackagingAddButton")
                            .help("Pin working title variants, a Core Viewer Promise, and a 16:9 thumbnail reference")
                            Spacer(minLength: 0)
                        }
                        .onDrop(of: [.fileURL, .image], isTargeted: isDisabled ? .constant(false) : $isDropTargeted) { providers in
                            handleDropProviders(providers)
                        }
                    }
                } else {
                    EmptyView()
                }
            } else {
                centeredContainer(topPadding: 8, bottomPadding: 4) {
                    expandedCard
                }
            }
        }
        .disabled(isDisabled)
        .opacity(isDisabled ? 0.65 : 1)
        .onAppear {
            syncDraftsFromModel(for: scriptID, packaging: normalizedPackaging)
            if isExpanded && draftTitles.isEmpty {
                draftTitles = [""]
                draftSelectedIndex = 0
            }
            if focusRequestID != nil {
                if !isExpanded {
                    toggleExpanded(true)
                }
                ensureInitialTitleSlot(focus: true)
                onConsumeFocusRequest?()
            }
        }
        .onChange(of: scriptID) { _, newScriptID in
            flushPendingDraft(immediateDiskWrite: true)
            copiedTitleIndex = nil
            syncDraftsFromModel(for: newScriptID, packaging: normalizedPackaging)
            if isExpanded && draftTitles.isEmpty {
                draftTitles = [""]
                draftSelectedIndex = 0
            }
        }
        .onChange(of: packaging) { _, newValue in
            let nextNormalized = newValue?.normalizedOrNil()
            // Keep thumbnailAssetID synced for the active owner even while title/promise edits are debouncing,
            // so a pending debounce never overwrites a newly attached or removed thumbnail (`BLOCKER-4`).
            if draftOwnerScriptID == scriptID {
                draftThumbnailAssetID = nextNormalized?.thumbnailAssetID
            }
            guard !hasPendingDirtyDraft else { return }
            syncDraftsFromModel(for: scriptID, packaging: nextNormalized)
            if isExpanded && draftTitles.isEmpty {
                draftTitles = [""]
                draftSelectedIndex = 0
            }
        }
        .onChange(of: isExpanded) { _, expanded in
            if expanded && draftTitles.isEmpty {
                draftTitles = [""]
                draftSelectedIndex = 0
            } else if !expanded {
                flushPendingDraft(immediateDiskWrite: true)
            }
        }
        .onChange(of: focusedField) { oldValue, newValue in
            if oldValue != nil && newValue == nil {
                flushPendingDraft(immediateDiskWrite: true)
            }
        }
        .onChange(of: isDisabled) { _, disabled in
            if disabled {
                flushPendingDraft(immediateDiskWrite: true)
            }
        }
        .onChange(of: focusRequestID) { _, newID in
            guard newID != nil else { return }
            if !isExpanded {
                toggleExpanded(true)
            }
            ensureInitialTitleSlot(focus: true)
            onConsumeFocusRequest?()
        }
        .onDisappear {
            flushPendingDraft(immediateDiskWrite: true)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            flushPendingDraft(immediateDiskWrite: true)
        }
        .task(id: thumbnailTaskKey) {
            await loadThumbnailPreview()
        }
        .sheet(isPresented: $isShowingLightbox) {
            PackagingThumbnailLightboxView(
                snapshot: currentSnapshot,
                thumbnailStore: thumbnailStore,
                hydrationRevision: hydrationRevision,
                palette: palette,
                onRequestHydrateThumbnail: onRequestHydrateThumbnail,
                onClose: { isShowingLightbox = false }
            )
            .frame(minWidth: 560, idealWidth: 720, minHeight: 380, idealHeight: 460)
        }
    }

    private func centeredContainer<Content: View>(
        topPadding: CGFloat,
        bottomPadding: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        HStack {
            Spacer(minLength: 0)
            content()
                .frame(maxWidth: 820)
                .padding(.horizontal, 28)
            Spacer(minLength: 0)
        }
        .padding(.top, topPadding)
        .padding(.bottom, bottomPadding)
    }

    // MARK: - Expanded Packaging Card (`UX-2`: <= 190pt standard / <= 160pt compact)

    private var expandedCard: some View {
        let thumbWidth: CGFloat = isCompactHeight ? 112 : 160
        let thumbHeight: CGFloat = isCompactHeight ? 63 : 90
        let listMaxHeight: CGFloat = isCompactHeight ? 64 : 92
        let cardMaxHeight: CGFloat = isCompactHeight ? 160 : 190

        return VStack(alignment: .leading, spacing: 6) {
            // Top bar: Title + Actions + 1-Click Collapse
            HStack(spacing: 8) {
                Label("Title & Thumbnail", systemImage: "rectangle.stack.badge.play")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)

                let nonEmptyCount = draftTitles.filter { !ScriptPackaging.sanitizeWorkingTitle($0).isEmpty }.count
                if nonEmptyCount > 0 {
                    Text("\(nonEmptyCount)/\(ScriptPackaging.maxWorkingTitlesCount)")
                        .font(.system(size: 11, weight: .medium, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                }

                Spacer(minLength: 4)

                if draftTitles.count < ScriptPackaging.maxWorkingTitlesCount {
                    Button {
                        addTitleSlot()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "plus")
                                .font(.system(size: 11, weight: .semibold))
                            Text("Title")
                                .font(.system(size: 11, weight: .medium))
                        }
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2.5)
                        .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Add working title variant")
                    .accessibilityIdentifier("macPackagingAddTitleButton")
                }

                Button {
                    toggleExpanded(false)
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.up")
                            .font(.system(size: 11, weight: .semibold))
                        if !isCompactHeight {
                            Text("Collapse")
                                .font(.system(size: 11, weight: .medium))
                        }
                    }
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Collapse packaging")
                .accessibilityIdentifier("macPackagingCollapseButton")
                .help("Collapse packaging header for distraction-free writing")
            }

            HStack(alignment: .top, spacing: 12) {
                // Left: 16:9 Thumbnail Drop Zone
                thumbnailDropZone(width: thumbWidth, height: thumbHeight)

                // Right: Working Titles + Core Viewer Promise
                VStack(alignment: .leading, spacing: 6) {
                    ScrollView(.vertical, showsIndicators: draftTitles.count > 2) {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(draftTitles.indices), id: \.self) { index in
                                titleVariantRow(at: index)
                            }
                        }
                    }
                    .frame(maxHeight: listMaxHeight)

                    coreViewerPromiseRow
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, isCompactHeight ? 8 : 10)
        .frame(maxHeight: cardMaxHeight, alignment: .top)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isDropTargeted ? palette.accentText : palette.borderSubtle,
                    lineWidth: isDropTargeted ? 1.5 : strokeWidth
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Title and thumbnail packaging")
        .accessibilityIdentifier("macPackagingHeaderLandmark")
    }

    // MARK: - Thumbnail Drop Zone

    private func openThumbnailPreview() {
        if let onPreviewThumbnail {
            onPreviewThumbnail()
        } else {
            isShowingLightbox = true
        }
    }

    private func thumbnailDropZone(width: CGFloat, height: CGFloat) -> some View {
        let hasRemoteHash = normalizedPackaging?.thumbnailAssetID != nil

        return VStack(alignment: .leading, spacing: 4) {
            ZStack(alignment: .topTrailing) {
                Button {
                    if loadedCGImage != nil {
                        openThumbnailPreview()
                    } else if let url = PackagingDropHelperMac.chooseImageURLFromPanel() {
                        onAttachThumbnailURL(url)
                    }
                } label: {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isDropTargeted ? palette.accentSubtle : palette.canvasBackground)

                        if let cgImage = loadedCGImage {
                            Image(decorative: cgImage, scale: 1.0)
                                .resizable()
                                .scaledToFill()
                                .frame(width: width, height: height)
                                .clipped()
                        } else if hasRemoteHash {
                            VStack(spacing: 3) {
                                Image(systemName: "icloud.and.arrow.down")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(palette.accentText)
                                Text("Syncing thumbnail…")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                        } else {
                            VStack(spacing: 3) {
                                Image(systemName: "photo.badge.plus")
                                    .font(.system(size: isCompactHeight ? 14 : 16, weight: .medium))
                                    .foregroundStyle(isDropTargeted ? palette.accentText : palette.textTertiary)
                                Text("Drop 16:9 image")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(isDropTargeted ? palette.accentText : palette.textSecondary)
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 6)
                        }
                    }
                    .frame(width: width, height: height)
                    .clipShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(
                                isDropTargeted ? palette.accentText : palette.borderStrong,
                                style: StrokeStyle(
                                    lineWidth: isDropTargeted ? 1.5 : strokeWidth,
                                    dash: loadedCGImage == nil ? [4, 3] : []
                                )
                            )
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel(loadedCGImage != nil ? "Preview thumbnail full size" : "Attach 16 by 9 thumbnail image")
                .accessibilityIdentifier("macPackagingThumbnailZone")
                .help(loadedCGImage != nil ? "Click to preview full size, or drop a new image to replace" : "Drop a PNG, JPEG, HEIC, or WebP image here, or click to choose a file")

                if isCompactHeight || loadedCGImage != nil || hasRemoteHash {
                    Menu {
                        if loadedCGImage != nil {
                            Button("Preview Full Size") {
                                openThumbnailPreview()
                            }
                        }
                        Button(loadedCGImage != nil || hasRemoteHash ? "Replace Image…" : "Choose Image…") {
                            if let url = PackagingDropHelperMac.chooseImageURLFromPanel() {
                                onAttachThumbnailURL(url)
                            }
                        }
                        Button("Paste Image") {
                            pasteFromClipboard()
                        }
                        if loadedCGImage != nil || hasRemoteHash {
                            Divider()
                            Button("Remove Thumbnail", role: .destructive) {
                                onRemoveThumbnail()
                                LinkedFileActionsMac.postVoiceOverAnnouncement("Thumbnail removed", highPriority: false)
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle.fill")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Color.white)
                            .background(Color.black.opacity(0.65), in: Circle())
                            .padding(4)
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Thumbnail options")
                }
            }
            .onDrop(of: [.fileURL, .image], isTargeted: isDisabled ? .constant(false) : $isDropTargeted) { providers in
                handleDropProviders(providers)
            }
            .contextMenu {
                if loadedCGImage != nil {
                    Button("Preview Full Size") { openThumbnailPreview() }
                }
                Button("Choose Image…") {
                    if let url = PackagingDropHelperMac.chooseImageURLFromPanel() {
                        onAttachThumbnailURL(url)
                    }
                }
                Button("Paste Image") { pasteFromClipboard() }
                if loadedCGImage != nil || hasRemoteHash {
                    Divider()
                    Button("Remove Thumbnail", role: .destructive) {
                        onRemoveThumbnail()
                        LinkedFileActionsMac.postVoiceOverAnnouncement("Thumbnail removed", highPriority: false)
                    }
                }
            }

            if !isCompactHeight {
                HStack(spacing: 8) {
                    Button("Choose…") {
                        if let url = PackagingDropHelperMac.chooseImageURLFromPanel() {
                            onAttachThumbnailURL(url)
                        }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accentText)

                    Button("Paste") {
                        pasteFromClipboard()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)

                    Spacer(minLength: 0)
                }
                .frame(width: width)
            }
        }
    }

    // MARK: - Working Title Row

    private func titleVariantRow(at index: Int) -> some View {
        let titleText = draftTitles.indices.contains(index) ? draftTitles[index] : ""
        let isSelected = index == draftSelectedIndex
        let charCount = titleText.count
        let isOverYouTubeLimit = charCount > ScriptPackaging.youtubeRecommendedTitleLength
        let isRTL = PromptTextDirection.inferred(from: titleText) == .rightToLeft

        return HStack(spacing: 6) {
            Button {
                draftSelectedIndex = index
                scheduleDraftCommit(immediateDiskWrite: true)
            } label: {
                Image(systemName: isSelected ? "star.fill" : "star")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isSelected ? "Chosen working title \(index + 1)" : "Choose working title \(index + 1)")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .help(isSelected ? "Chosen working title" : "Mark as chosen working title")

            TextField(
                index == 0 ? "Working YouTube title…" : "Title variant \(index + 1)…",
                text: bindingForTitle(at: index)
            )
            .textFieldStyle(.plain)
            .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
            .foregroundStyle(palette.textPrimary)
            .focused($focusedField, equals: .title(index))
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            .onSubmit {
                flushPendingDraft(immediateDiskWrite: true)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(
                        isSelected ? palette.accentText.opacity(0.45) : palette.borderSubtle,
                        lineWidth: strokeWidth
                    )
            )

            // YouTube 70-char truncation guidance (non-color-only: icon + label — `UX-5`)
            if charCount > 0 {
                HStack(spacing: 3) {
                    if isOverYouTubeLimit {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.statusWarningText)
                    }
                    Text("\(charCount)/\(ScriptPackaging.youtubeRecommendedTitleLength)")
                        .font(.system(size: 11, weight: isOverYouTubeLimit ? .semibold : .regular, design: .monospaced))
                        .foregroundStyle(isOverYouTubeLimit ? palette.statusWarningText : palette.textTertiary)
                }
                .fixedSize()
                .accessibilityLabel(
                    isOverYouTubeLimit
                        ? "\(charCount) of 70 characters, warning, may truncate on YouTube"
                        : "\(charCount) of 70 characters"
                )
                .help(isOverYouTubeLimit ? "Titles over 70 characters may truncate in YouTube feeds" : "YouTube title length guide (70 chars)")
            }

            Menu {
                let cleanTitle = ScriptPackaging.sanitizeWorkingTitle(titleText)
                Button("Use as Script Title") {
                    flushPendingDraft(immediateDiskWrite: true)
                    onPromoteTitle(cleanTitle)
                    LinkedFileActionsMac.postVoiceOverAnnouncement("Script title updated", highPriority: false)
                }
                .disabled(cleanTitle.isEmpty)

                Button(copiedTitleIndex == index ? "Copied" : "Copy Title") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(cleanTitle, forType: .string)
                    copiedTitleIndex = index
                    LinkedFileActionsMac.postVoiceOverAnnouncement("Title copied", highPriority: false)
                }
                .disabled(cleanTitle.isEmpty)

                Divider()

                Button("Remove Variant", role: .destructive) {
                    removeTitleSlot(at: index)
                }
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
                    .frame(width: 20, height: 20)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .fixedSize()
            .accessibilityLabel("Actions for title variant \(index + 1)")
        }
    }

    // MARK: - Core Viewer Promise

    private var coreViewerPromiseRow: some View {
        let isRTL = PromptTextDirection.inferred(from: draftPromise) == .rightToLeft
        let count = draftPromise.count
        let showCounter = count >= 220

        return HStack(spacing: 6) {
            Image(systemName: "target")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(palette.accentText)
                .frame(width: 20)
                .accessibilityHidden(true)

            TextField(
                "Core Viewer Promise — what must the first 15s pay off?",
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
            .textFieldStyle(.plain)
            .font(.system(size: 11.5))
            .foregroundStyle(palette.textPrimary)
            .focused($focusedField, equals: .promise)
            .environment(\.layoutDirection, isRTL ? .rightToLeft : .leftToRight)
            .onSubmit {
                flushPendingDraft(immediateDiskWrite: true)
            }
            .padding(.horizontal, 7)
            .padding(.vertical, 3.5)
            .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 5, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: strokeWidth)
            )
            .accessibilityLabel("Core Viewer Promise")
            .accessibilityIdentifier("macPackagingPromiseField")

            if showCounter {
                Text("\(count)/\(ScriptPackaging.maxViewerPromiseCharacters)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(count >= ScriptPackaging.maxViewerPromiseCharacters ? palette.statusWarningText : palette.textTertiary)
                    .fixedSize()
            }
        }
    }

    // MARK: - Draft Synchronization & Actions

    private func bindingForTitle(at index: Int) -> Binding<String> {
        Binding(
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
    }

    private func toggleExpanded(_ next: Bool) {
        if reduceMotion {
            isExpanded = next
        } else {
            withAnimation(.easeInOut(duration: 0.16)) {
                isExpanded = next
            }
        }
    }

    private func ensureInitialTitleSlot(focus: Bool) {
        if draftTitles.isEmpty {
            draftTitles = [""]
            draftSelectedIndex = 0
        }
        if focus {
            let target = min(max(0, draftSelectedIndex), max(0, draftTitles.count - 1))
            DispatchQueue.main.async {
                focusedField = .title(target)
            }
        }
    }

    private func addTitleSlot() {
        guard draftTitles.count < ScriptPackaging.maxWorkingTitlesCount else { return }
        draftTitles.append("")
        let newIndex = draftTitles.count - 1
        DispatchQueue.main.async {
            focusedField = .title(newIndex)
        }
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

    private func syncDraftsFromModel(for targetScriptID: UUID, packaging: ScriptPackaging?) {
        debounceTask?.cancel()
        debounceTask = nil
        draftOwnerScriptID = targetScriptID
        draftTitles = packaging?.workingTitles ?? []
        draftSelectedIndex = packaging?.clampedSelectedIndex ?? 0
        draftPromise = packaging?.viewerPromise ?? ""
        draftThumbnailAssetID = packaging?.thumbnailAssetID
        hasPendingDirtyDraft = false
    }

    private func buildDraftPackaging() -> ScriptPackaging? {
        var sanitizedTitles: [String] = []
        var mappedSelectedIndex = 0
        var didMapSelection = false

        for (index, rawTitle) in draftTitles.prefix(ScriptPackaging.maxWorkingTitlesCount).enumerated() {
            let clean = ScriptPackaging.sanitizeWorkingTitle(rawTitle)
            guard !clean.isEmpty else { continue }
            if index == draftSelectedIndex {
                mappedSelectedIndex = sanitizedTitles.count
                didMapSelection = true
            }
            sanitizedTitles.append(clean)
        }
        if !didMapSelection {
            mappedSelectedIndex = 0
        }

        let built = ScriptPackaging(
            workingTitles: sanitizedTitles,
            selectedWorkingTitleIndex: mappedSelectedIndex,
            viewerPromise: draftPromise,
            thumbnailAssetID: draftThumbnailAssetID
        )
        return built.normalizedOrNil()
    }

    private func scheduleDraftCommit(immediateDiskWrite: Bool) {
        hasPendingDirtyDraft = true
        let ownerID = draftOwnerScriptID ?? scriptID
        debounceTask?.cancel()
        debounceTask = nil
        if immediateDiskWrite {
            let payload = buildDraftPackaging()
            hasPendingDirtyDraft = false
            onCommitPackaging(ownerID, payload, true)
            return
        }
        debounceTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            debounceTask = nil
            let payload = buildDraftPackaging()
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
        let payload = buildDraftPackaging()
        hasPendingDirtyDraft = false
        onCommitPackaging(ownerID, payload, immediateDiskWrite)
    }

    private func pasteFromClipboard() {
        switch PackagingDropHelperMac.pasteImageFromClipboard() {
        case .success(let data):
            onAttachThumbnailData(data)
        case .failure(let error):
            let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
            onErrorMessage?(msg)
            LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
        case nil:
            let msg = "No supported image found on the clipboard."
            onErrorMessage?(msg)
            LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
        }
    }

    private func handleDropProviders(_ providers: [NSItemProvider]) -> Bool {
        guard !isDisabled else { return false }
        return PackagingDropHelperMac.handleImageDrop(
            providers: providers,
            onData: { data in
                onAttachThumbnailData(data)
            },
            onError: { message in
                onErrorMessage?(message)
                LinkedFileActionsMac.postVoiceOverAnnouncement(message, highPriority: true)
            }
        )
    }

    private func loadThumbnailPreview() async {
        guard let assetID = normalizedPackaging?.thumbnailAssetID else {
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

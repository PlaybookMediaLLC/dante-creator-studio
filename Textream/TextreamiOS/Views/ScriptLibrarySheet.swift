import Foundation
import SwiftUI
import UniformTypeIdentifiers

private enum IOSLibrarySegment: String, CaseIterable, Identifiable {
    case all
    case pinned
    case templates
    case recentlyDeleted

    var id: String { rawValue }

    var label: String {
        switch self {
        case .all:             return "All scripts"
        case .pinned:          return "Pinned"
        case .templates:       return "Templates"
        case .recentlyDeleted: return "Deleted"
        }
    }
}

private enum LibraryFilePickerMode: Equatable {
    case importCopy
    case linkNew
    case linkExisting(UUID)

    var allowedContentTypes: [UTType] {
        switch self {
        case .importCopy:
            return ScriptImportFormat.allowedContentTypes
        case .linkNew, .linkExisting:
            return LinkedScriptFileFormat.allowedContentTypes
        }
    }

    var allowsMultipleSelection: Bool {
        self == .importCopy
    }
}

private struct PendingExistingScriptLink {
    let scriptID: UUID
    let url: URL
    let inspection: LinkedFileCandidateInspection
    let displayName: String
}

private struct LibraryActionError {
    let title: String
    let message: String
}

struct ScriptLibrarySheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var model: AppModel
    var onOpenStudioRemote: (() -> Void)? = nil
    var onImportFromURL: ((_ folderID: UUID?) -> Void)? = nil
    @State private var searchQuery = ""
    @State private var segment: IOSLibrarySegment = .all
    @State private var presetFilter: CreatorPresetID? = nil
    @State private var renamingScript: DanteScript?
    @State private var renameDraft = ""
    @State private var editingTagsScript: DanteScript?
    @State private var tagsDraft = ""
    @State private var isCreatingFolder = false
    @State private var newFolderDraft = ""
    @State private var renamingFolder: DanteFolder?
    @State private var renameFolderDraft = ""
    @State private var filePickerMode: LibraryFilePickerMode = .importCopy
    @State private var isShowingFilePicker = false
    @State private var pendingExistingScriptLink: PendingExistingScriptLink? = nil
    @State private var isShowingPaceCalibration = false
    @State private var actionError: LibraryActionError? = nil
    @State private var pendingPermanentDeleteItem: RecentlyDeletedScriptItem? = nil
    @State private var isConfirmingEmptyTrash = false
    @State private var restoreBannerMessage: String? = nil

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var filteredScripts: [DanteScript] {
        var result = model.filteredScripts(query: searchQuery)
        if let presetFilter {
            result = result.filter { $0.presetID == presetFilter }
        }
        return result
    }

    var body: some View {
        NavigationStack {
            applyLibraryAlerts(to: applyFileImportAndLinkModifiers(to: libraryMainStack))
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .sheet(isPresented: $isShowingPaceCalibration) {
            PaceCalibrationSheet(model: model)
        }
    }

    @ViewBuilder
    private var libraryMainStack: some View {
        VStack(spacing: 0) {
            topSegmentAndFilterBar
            if segment != .recentlyDeleted {
                folderFilterBar
                activeFiltersStrip
            }

            if let restoreBannerMessage {
                restoreNoticeBanner(message: restoreBannerMessage)
            }

            ScrollView {
                LazyVStack(spacing: 0) {
                    if segment == .recentlyDeleted {
                        recentlyDeletedSection
                    } else {
                        syncStatusStrip
                            .padding(.horizontal, 16)
                            .padding(.bottom, 10)
                        wpmEstimatorCard
                        scriptListSections
                        templatesGridSection
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
        }
        .background(palette.canvasBackground.ignoresSafeArea())
        .searchable(text: $searchQuery, prompt: "Search scripts")
        .navigationTitle("Scripts")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { libraryToolbarContent }
    }

    @ViewBuilder
    private func restoreNoticeBanner(message: String) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .foregroundStyle(palette.statusSuccess)
            Text(message)
                .font(.caption.weight(.medium))
                .foregroundStyle(palette.textPrimary)
            Spacer(minLength: 4)
            Button {
                self.restoreBannerMessage = nil
            } label: {
                Image(systemName: "xmark")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textSecondary)
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss notice")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(palette.surface)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    private func applyFileImportAndLinkModifiers<Content: View>(to content: Content) -> some View {
        content
            .fileImporter(
                isPresented: $isShowingFilePicker,
                allowedContentTypes: filePickerMode.allowedContentTypes,
                allowsMultipleSelection: filePickerMode.allowsMultipleSelection
            ) { result in
                switch filePickerMode {
                case .importCopy:
                    handleFileImportResult(result)
                case .linkNew:
                    handleFileLinkResult(result, existingTargetID: nil)
                case .linkExisting(let scriptID):
                    handleFileLinkResult(result, existingTargetID: scriptID)
                }
            }
            .confirmationDialog(
                "Link Local File",
                isPresented: Binding(
                    get: { pendingExistingScriptLink != nil },
                    set: { if !$0 { pendingExistingScriptLink = nil } }
                ),
                titleVisibility: .visible
            ) {
                if let pending = pendingExistingScriptLink {
                    Button("Load File & Link") {
                        pendingExistingScriptLink = nil
                        completeExistingScriptLink(pending, writeBackEnabled: false, initialMode: .loadFromDisk)
                    }
                    Button("Keep Dante & Write to File") {
                        pendingExistingScriptLink = nil
                        completeExistingScriptLink(pending, writeBackEnabled: true, initialMode: .keepLocalAndWriteToDisk)
                    }
                }
                Button("Cancel", role: .cancel) {
                    pendingExistingScriptLink = nil
                }
            } message: {
                if let pending = pendingExistingScriptLink {
                    Text("This script has different content than \"\(pending.displayName)\". Choose which version to keep when linking.")
                }
            }
    }

    private func applyLibraryAlerts<Content: View>(to content: Content) -> some View {
        let withEditAlerts = content
            .alert(actionError?.title ?? "Error", isPresented: Binding(
                get: { actionError != nil },
                set: { if !$0 { actionError = nil } }
            )) {
                Button("OK") { actionError = nil }
            } message: {
                Text(actionError?.message ?? "")
            }
            .alert("Rename Script", isPresented: Binding(
                get: { renamingScript != nil },
                set: { if !$0 { renamingScript = nil } }
            )) {
                TextField("Title", text: $renameDraft)
                Button("Cancel", role: .cancel) { renamingScript = nil }
                Button("Rename") {
                    if let script = renamingScript {
                        model.renameScript(scriptID: script.id, to: renameDraft)
                    }
                    renamingScript = nil
                }
            }
            .alert("Edit Tags", isPresented: Binding(
                get: { editingTagsScript != nil },
                set: { if !$0 { editingTagsScript = nil } }
            )) {
                TextField("e.g. YouTube, Sponsor, Q4", text: $tagsDraft)
                Button("Cancel", role: .cancel) { editingTagsScript = nil }
                Button("Save") {
                    if let script = editingTagsScript {
                        let parsed = tagsDraft
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        model.updateTags(scriptID: script.id, tags: parsed)
                    }
                    editingTagsScript = nil
                }
            } message: {
                Text("Separate tags with commas.")
            }
            .alert("New Project", isPresented: $isCreatingFolder) {
                TextField("Project name", text: $newFolderDraft)
                Button("Cancel", role: .cancel) { newFolderDraft = "" }
                Button("Create") {
                    let trimmed = newFolderDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty {
                        let created = model.createFolder(name: trimmed)
                        model.selectedFolderFilter = .folder(created.id)
                    }
                    newFolderDraft = ""
                }
            }

        return withEditAlerts
            .alert("Rename Project", isPresented: Binding(
                get: { renamingFolder != nil },
                set: { if !$0 { renamingFolder = nil } }
            )) {
                TextField("Project name", text: $renameFolderDraft)
                Button("Cancel", role: .cancel) { renamingFolder = nil }
                Button("Rename") {
                    if let folder = renamingFolder {
                        model.renameFolder(id: folder.id, to: renameFolderDraft)
                    }
                    renamingFolder = nil
                }
            }
            .alert("Delete Permanently?", isPresented: Binding(
                get: { pendingPermanentDeleteItem != nil },
                set: { if !$0 { pendingPermanentDeleteItem = nil } }
            )) {
                Button("Cancel", role: .cancel) { pendingPermanentDeleteItem = nil }
                Button("Delete Permanently", role: .destructive) {
                    if let item = pendingPermanentDeleteItem {
                        model.permanentlyDeleteScript(scriptID: item.id)
                    }
                    pendingPermanentDeleteItem = nil
                }
            } message: {
                if let item = pendingPermanentDeleteItem {
                    Text("\"\(item.script.displayTitle)\" will be permanently erased across synced devices and cannot be undone.")
                }
            }
            .alert("Empty Recently Deleted?", isPresented: $isConfirmingEmptyTrash) {
                Button("Cancel", role: .cancel) {}
                Button("Empty Trash", role: .destructive) {
                    model.emptyRecentlyDeleted()
                }
            } message: {
                Text("All \(model.recentlyDeletedScripts.count) deleted script(s) will be permanently erased and cannot be undone.")
            }
    }

    @ToolbarContentBuilder
    private var libraryToolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarLeading) {
            Button {
                model.createNewScript()
                dismiss()
            } label: {
                Label("New Script", systemImage: "square.and.pencil")
            }
            .accessibilityIdentifier("newScriptLibraryButton")

            Menu {
                Button {
                    filePickerMode = .importCopy
                    isShowingFilePicker = true
                } label: {
                    Label("Import One-Time Copy…", systemImage: "square.and.arrow.down")
                }
                if let onImportFromURL {
                    Button {
                        let targetFolderID: UUID? = {
                            if case .folder(let id) = model.selectedFolderFilter { return id }
                            return nil
                        }()
                        onImportFromURL(targetFolderID)
                        dismiss()
                    } label: {
                        Label("Import from URL…", systemImage: "globe")
                    }
                }
                Button {
                    filePickerMode = .linkNew
                    isShowingFilePicker = true
                } label: {
                    Label("Link Local .md / .txt File…", systemImage: "link")
                }
            } label: {
                Label("Import or Link", systemImage: "square.and.arrow.down")
            }
            .accessibilityIdentifier("importScriptLibraryButton")
        }

        ToolbarItem(placement: .confirmationAction) {
            Button("Done") { dismiss() }
                .buttonStyle(.glassProminent)
        }
    }

    private func handleFileImportResult(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard !urls.isEmpty else { return }
            let targetFolderID: UUID? = {
                if case .folder(let id) = model.selectedFolderFilter { return id }
                return nil
            }()
            Task {
                var importedCount = 0
                var failures: [String] = []
                for url in urls {
                    do {
                        _ = try await model.importDocument(
                            from: url,
                            options: model.defaultImportOptions,
                            folderID: targetFolderID
                        )
                        importedCount += 1
                    } catch {
                        failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                    }
                }
                if failures.isEmpty && importedCount > 0 {
                    dismiss()
                } else if !failures.isEmpty {
                    actionError = LibraryActionError(title: "Import Error", message: failures.joined(separator: "\n"))
                }
            }
        case .failure(let error):
            actionError = LibraryActionError(title: "Import Error", message: error.localizedDescription)
        }
    }

    private func handleFileLinkResult(_ result: Result<[URL], Error>, existingTargetID: UUID?) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            let targetFolderID: UUID? = {
                if case .folder(let id) = model.selectedFolderFilter { return id }
                return nil
            }()
            Task { @MainActor in
                do {
                    if let scriptID = existingTargetID {
                        let inspection = try await model.localFileSync.inspectCandidateFile(
                            at: url,
                            excludingScriptID: scriptID
                        )
                        if let duplicateID = inspection.existingLinkedScriptID {
                            throw LinkedFileError.duplicateTarget(existingScriptID: duplicateID)
                        }
                        if let content = model.currentScriptContent(for: scriptID) {
                            let localBody = LinkedMarkdownCodec.canonicalBody(fromPages: content.pages)
                            let hasNonEmptyLocal = !localBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            if hasNonEmptyLocal && LinkedMarkdownCodec.localPagesHash(pages: content.pages) != inspection.bodyHash {
                                pendingExistingScriptLink = PendingExistingScriptLink(
                                    scriptID: scriptID,
                                    url: url,
                                    inspection: inspection,
                                    displayName: LinkedMarkdownCodec.sanitizeDisplayFileName(url.lastPathComponent)
                                )
                                return
                            }
                        }
                        try await model.linkExistingScript(
                            scriptID: scriptID,
                            to: url,
                            writeBackEnabled: false,
                            initialMode: .loadFromDisk,
                            preInspected: inspection
                        )
                        if let updated = model.scripts.first(where: { $0.id == scriptID }) {
                            model.selectScript(updated)
                        }
                    } else {
                        _ = try await model.linkNewScript(
                            from: url,
                            writeBackEnabled: false,
                            folderID: targetFolderID
                        )
                    }
                    dismiss()
                } catch {
                    actionError = LibraryActionError(title: "Could Not Link File", message: error.localizedDescription)
                }
            }
        case .failure(let error):
            actionError = LibraryActionError(title: "Could Not Link File", message: error.localizedDescription)
        }
    }

    private func completeExistingScriptLink(
        _ pending: PendingExistingScriptLink,
        writeBackEnabled: Bool,
        initialMode: LinkedFileInitialMode
    ) {
        Task { @MainActor in
            do {
                try await model.linkExistingScript(
                    scriptID: pending.scriptID,
                    to: pending.url,
                    writeBackEnabled: writeBackEnabled,
                    initialMode: initialMode,
                    preInspected: pending.inspection
                )
                if let updated = model.scripts.first(where: { $0.id == pending.scriptID }) {
                    model.selectScript(updated)
                }
                dismiss()
            } catch {
                actionError = LibraryActionError(title: "Could Not Link File", message: error.localizedDescription)
            }
        }
    }

    private var topSegmentAndFilterBar: some View {
        HStack(spacing: 8) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 2) {
                    ForEach(IOSLibrarySegment.allCases) { item in
                        let isSelected = segment == item
                        let deletedCount = item == .recentlyDeleted ? model.recentlyDeletedScripts.count : 0
                        Button {
                            withAnimation(.snappy) { segment = item }
                        } label: {
                            HStack(spacing: 4) {
                                Text(item.label)
                                    .font(.caption.weight(isSelected ? .semibold : .medium))
                                if deletedCount > 0 {
                                    Text("\(deletedCount)")
                                        .font(.caption2.monospacedDigit().weight(.bold))
                                        .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                                }
                            }
                            .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                            .padding(.horizontal, 10)
                            .frame(minWidth: 44, minHeight: 44)
                            .background(
                                isSelected ? palette.activeTabBackground : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 7, style: .continuous)
                                    .strokeBorder(isSelected ? palette.borderSubtle : Color.clear, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("iosLibrarySegment_\(item.rawValue)")
                    }
                }
                .padding(3)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }

            Button {
                Task {
                    await model.syncScripts()
                }
            } label: {
                Image(systemName: model.syncStatus.systemImage)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(model.syncStatus == .syncing ? palette.accent : palette.textSecondary)
                    .frame(width: 34, height: 34)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("iCloud Sync: \(model.syncStatus.label)")

            if !model.availableTags.isEmpty {
                Menu {
                    Button {
                        model.selectedTagFilter = nil
                    } label: {
                        Label("All Tags", systemImage: model.selectedTagFilter == nil ? "checkmark" : "tag")
                    }
                    Divider()
                    ForEach(model.availableTags, id: \.self) { tag in
                        Button {
                            model.selectedTagFilter = tag
                        } label: {
                            Label(
                                "#\(tag)",
                                systemImage: model.selectedTagFilter?.caseInsensitiveCompare(tag) == .orderedSame ? "checkmark" : "number"
                            )
                        }
                    }
                } label: {
                    Image(systemName: model.selectedTagFilter == nil ? "tag" : "tag.fill")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(model.selectedTagFilter == nil ? palette.textSecondary : palette.accent)
                        .frame(width: 34, height: 34)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("Filter by tag")
            }

            Menu {
                Button {
                    presetFilter = nil
                } label: {
                    Label("All Presets", systemImage: presetFilter == nil ? "checkmark" : "line.3.horizontal.decrease")
                }
                Divider()
                ForEach(CreatorPreset.all) { preset in
                    Button {
                        presetFilter = preset.id
                    } label: {
                        Label(preset.name, systemImage: preset.systemImage)
                    }
                }
            } label: {
                Image(systemName: presetFilter == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(presetFilter == nil ? palette.textSecondary : palette.accent)
                    .frame(width: 34, height: 34)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .accessibilityLabel("Filter by creator preset")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var folderFilterBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                folderChip(
                    title: "All",
                    icon: "tray.full",
                    tint: palette.textSecondary,
                    count: model.scriptCount(for: .all),
                    isSelected: model.selectedFolderFilter == .all
                ) {
                    model.selectedFolderFilter = .all
                }

                folderChip(
                    title: "Unfiled",
                    icon: "tray",
                    tint: palette.textTertiary,
                    count: model.scriptCount(for: .unfiled),
                    isSelected: model.selectedFolderFilter == .unfiled
                ) {
                    model.selectedFolderFilter = .unfiled
                }

                ForEach(model.folders) { folder in
                    folderChip(
                        title: folder.name,
                        icon: folder.iconName,
                        tint: folder.colorToken.resolvedColor(colorScheme: colorScheme),
                        count: model.scriptCount(for: .folder(folder.id)),
                        isSelected: model.selectedFolderFilter == .folder(folder.id)
                    ) {
                        model.selectedFolderFilter = .folder(folder.id)
                    }
                    .contextMenu {
                        Button {
                            renameFolderDraft = folder.name
                            renamingFolder = folder
                        } label: {
                            Label("Rename Project", systemImage: "pencil")
                        }
                        Menu {
                            ForEach(FolderColorToken.allCases) { token in
                                Button {
                                    model.updateFolder(id: folder.id, colorToken: token)
                                } label: {
                                    Label(token.label, systemImage: folder.colorToken == token ? "checkmark" : "circle.fill")
                                }
                            }
                        } label: {
                            Label("Project Color", systemImage: "paintpalette")
                        }
                        Divider()
                        Button(role: .destructive) {
                            model.deleteFolder(id: folder.id)
                        } label: {
                            Label("Delete Project (Keep Scripts)", systemImage: "trash")
                        }
                    }
                }

                Button {
                    newFolderDraft = ""
                    isCreatingFolder = true
                } label: {
                    Label("New Project", systemImage: "folder.badge.plus")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 12)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.accentSubtle, in: Capsule())
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("newProjectFolderButton")
            }
            .padding(.horizontal, 16)
        }
        .padding(.bottom, 10)
    }

    @ViewBuilder
    private var activeFiltersStrip: some View {
        if presetFilter != nil || model.selectedTagFilter != nil {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    if let activeTag = model.selectedTagFilter {
                        DanteFilterPill(
                            icon: "tag",
                            field: "Tag",
                            relation: "is",
                            value: "#\(activeTag)",
                            palette: palette
                        ) {
                            model.selectedTagFilter = nil
                        }
                    }
                    if let presetFilter {
                        let preset = CreatorPreset.preset(for: presetFilter)
                        DanteFilterPill(
                            icon: preset.systemImage,
                            field: "Preset",
                            relation: "is",
                            value: preset.shortName,
                            palette: palette
                        ) {
                            self.presetFilter = nil
                        }
                    }
                }
                .padding(.horizontal, 16)
            }
            .padding(.bottom, 8)
        }
    }

    private var syncStatusStrip: some View {
        let summary = model.syncSummary
        let isSyncing = model.isSyncingLAN || model.syncStatus == .syncing

        let statusContent = HStack(spacing: 10) {
            if isSyncing {
                ProgressView()
                    .controlSize(.small)
            } else {
                Image(systemName: summary.icon)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(
                        summary.isError
                            ? palette.statusDanger
                            : (summary.isActive ? palette.statusSuccess : palette.textSecondary)
                    )
                    .accessibilityHidden(true)
            }

            Text(summary.shortLabel)
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(dynamicTypeSize.isAccessibilitySize ? 3 : 1)
                .fixedSize(horizontal: false, vertical: true)
        }

        let actionButtons = HStack(spacing: 8) {
            if !model.isLANSyncReady && model.lanSyncEnabled && onOpenStudioRemote != nil {
                Button {
                    onOpenStudioRemote?()
                    dismiss()
                } label: {
                    Text("Pair Mac")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.accentText)
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            Button {
                Task {
                    await model.syncScripts()
                }
            } label: {
                Text("Sync")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 12)
                    .frame(minWidth: 44, minHeight: 44)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isSyncing)
            .accessibilityLabel("Sync scripts now")
            .accessibilityIdentifier("librarySyncNowButton")
        }

        return Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 10) {
                    statusContent
                    actionButtons
                }
            } else {
                HStack(spacing: 10) {
                    statusContent
                    Spacer(minLength: 6)
                    actionButtons
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(summary.accessibilityLabel)
    }

    private var wpmEstimatorCard: some View {
        let wpmBinding = Binding<Double>(
            get: { Double(model.activeTargetWPM) },
            set: { model.setActiveTargetWPM(Int($0.rounded())) }
        )
        let wpmRange = Double(ScriptMetrics.minWPM)...Double(ScriptMetrics.maxWPM)
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Speaking Pace Estimator")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                Spacer()
                Text("\(model.activeTargetWPM) WPM")
                    .font(.caption.monospacedDigit().weight(.semibold))
                    .foregroundStyle(palette.accentText)
            }
            Slider(value: wpmBinding, in: wpmRange, step: 5)
                .tint(palette.accent)
            let baselineText = Text(
                model.hasCalibratedPace
                    ? "Baseline: \(model.effectiveBaselineWPM) WPM · Calibrated"
                    : "Baseline: 150 WPM (Default)"
            )
            .font(.caption.monospacedDigit())
            .foregroundStyle(palette.textTertiary)
            .fixedSize(horizontal: false, vertical: true)

            let calibrateButton = Button {
                isShowingPaceCalibration = true
            } label: {
                Label(model.hasCalibratedPace ? "Recalibrate" : "Calibrate", systemImage: "gauge.with.needle")
                    .font(.subheadline.weight(.semibold))
                    .frame(minHeight: 44)
                    .padding(.horizontal, 6)
            }
            .buttonStyle(.bordered)
            .disabled(model.isShowingSession)
            .accessibilityIdentifier("iosLibraryCalibratePaceButton")

            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    baselineText
                    calibrateButton
                }
            } else {
                HStack(spacing: 8) {
                    baselineText
                    Spacer()
                    calibrateButton
                }
            }
        }
        .padding(14)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .padding(.horizontal, 16)
        .padding(.bottom, 12)
    }

    @ViewBuilder
    private var recentlyDeletedSection: some View {
        let items = model.recentlyDeletedScripts
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Recently Deleted")
                        .font(.headline)
                        .foregroundStyle(palette.textPrimary)
                    Text("Scripts remain here for \(ScriptTrashOperations.retentionDays) days before permanent deletion.")
                        .font(.caption)
                        .foregroundStyle(palette.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 8)
                if !items.isEmpty {
                    Button(role: .destructive) {
                        isConfirmingEmptyTrash = true
                    } label: {
                        Text("Empty")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.statusDanger)
                            .padding(.horizontal, 12)
                            .frame(minWidth: 44, minHeight: 44)
                            .background(palette.statusDanger.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Empty Recently Deleted")
                    .accessibilityIdentifier("iosEmptyRecentlyDeletedButton")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 8)

            if items.isEmpty {
                ContentUnavailableView(
                    "Recently Deleted Is Empty",
                    systemImage: "trash",
                    description: Text("Deleted scripts stay recoverable here for 30 days.")
                )
                .padding(.top, 36)
            } else {
                ForEach(items) { item in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "doc.text")
                                .font(.subheadline)
                                .foregroundStyle(palette.textTertiary)
                                .frame(width: 20)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(item.script.displayTitle)
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                                Text("Deleted · \(item.daysRemaining) \(item.daysRemaining == 1 ? "day" : "days") remaining")
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(palette.textSecondary)
                                if let linkedName = item.previouslyLinkedFileName, !linkedName.isEmpty {
                                    Text("Previously linked to \(linkedName)")
                                        .font(.caption2)
                                        .foregroundStyle(palette.textTertiary)
                                }
                            }
                            Spacer(minLength: 6)
                        }

                        HStack(spacing: 10) {
                            Button {
                                let outcome = model.restoreScript(scriptID: item.id)
                                if let restored = outcome.restoredScript {
                                    if outcome.didResetDeletedFolder {
                                        restoreBannerMessage = "Restored \"\(restored.displayTitle)\" to Unfiled (original folder was removed)."
                                    } else {
                                        restoreBannerMessage = "Restored \"\(restored.displayTitle)\"."
                                    }
                                }
                            } label: {
                                Label("Restore", systemImage: "arrow.uturn.backward")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("iosRestoreScriptButton_\(item.id.uuidString)")

                            Button(role: .destructive) {
                                pendingPermanentDeleteItem = item
                            } label: {
                                Label("Delete Permanently", systemImage: "trash.slash")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.statusDanger)
                                    .frame(maxWidth: .infinity, minHeight: 44)
                                    .background(palette.statusDanger.opacity(0.12), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("iosPermanentDeleteScriptButton_\(item.id.uuidString)")
                        }
                    }
                    .padding(14)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .padding(.horizontal, 16)
                }
            }
        }
        .padding(.bottom, 20)
        .accessibilityIdentifier("iosRecentlyDeletedSection")
    }

    @ViewBuilder
    private var scriptListSections: some View {
        if segment != .templates {
            let grouped = model.groupedSections(matchedScripts: filteredScripts)
            if !grouped.pinned.isEmpty {
                DanteSectionHeaderBand(title: "Pinned", count: grouped.pinned.count, palette: palette)
                ForEach(grouped.pinned) { group in
                    scriptRow(group)
                }
            }

            if segment == .all {
                DanteSectionHeaderBand(title: "Active Scripts", count: grouped.unpinned.count, palette: palette)
                if grouped.unpinned.isEmpty {
                    emptyRow
                } else {
                    ForEach(grouped.unpinned) { group in
                        scriptRow(group)
                    }
                }
            } else if grouped.pinned.isEmpty {
                emptyRow
            }
        }
    }

    private var templatesGridSection: some View {
        VStack(spacing: 0) {
            DanteSectionHeaderBand(title: "Templates", count: CreatorPreset.all.count, palette: palette)
                .padding(.top, segment == .templates ? 0 : 10)

            LazyVGrid(
                columns: [
                    GridItem(.flexible(), spacing: 10),
                    GridItem(.flexible(), spacing: 10)
                ],
                spacing: 10
            ) {
                ForEach(CreatorPreset.all) { preset in
                    templateCard(preset)
                }
            }
            .padding(16)
        }
    }

    private func folderChip(
        title: String,
        icon: String,
        tint: Color,
        count: Int,
        isSelected: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 5) {
                Image(systemName: icon)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(isSelected ? palette.accent : tint)
                Text(title)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                Text("\(count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(palette.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                isSelected ? palette.activeTabBackground : palette.surface,
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(isSelected ? palette.accent.opacity(0.6) : palette.borderSubtle, lineWidth: 1)
            )
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func scriptRow(_ group: ScriptLibraryVariantGroup) -> some View {
        let script = group.representative
        let isSelected = group.variants.contains(where: { $0.id == model.selectedScriptID })
        let preset = script.presetID.map { CreatorPreset.preset(for: $0) }
        let folder = model.folder(for: script)
        let activeBadge = group.badge(for: script.id, fallbackLocale: model.speechLocaleIdentifier)

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                model.selectScript(script)
                dismiss()
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: preset?.systemImage ?? "doc.text")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
                        .frame(width: 20)

                    VStack(alignment: .leading, spacing: 3) {
                        HStack(spacing: 6) {
                            if group.isPinned {
                                Image(systemName: "pin.fill")
                                    .font(.caption2)
                                    .foregroundStyle(palette.accent)
                            }
                            Text(script.displayTitle)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            if model.localFileSync.linkedScriptIDs.contains(script.id) {
                                Image(systemName: "link")
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .accessibilityHidden(true)
                            }
                            if script.pages.count > 1 {
                                Text("\(script.pages.count)p")
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(palette.textTertiary)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.surfaceHover, in: Capsule())
                            }
                            if !group.isGrouped, let explicitLocale = script.localeIdentifier {
                                Text(ScriptLanguageVariants.compactBadge(for: explicitLocale, fallbackLocale: model.speechLocaleIdentifier))
                                    .font(.caption2.monospaced().weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(palette.accentSubtle, in: Capsule())
                            }
                        }

                        if folder != nil || !script.tags.isEmpty {
                            HStack(spacing: 6) {
                                if let folder {
                                    HStack(spacing: 3) {
                                        Circle()
                                            .fill(folder.colorToken.resolvedColor(colorScheme: colorScheme))
                                            .frame(width: 6, height: 6)
                                        Text(folder.name)
                                            .font(.caption2.weight(.medium))
                                            .foregroundStyle(palette.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                ForEach(script.tags.prefix(2), id: \.self) { tag in
                                    Text("#\(tag)")
                                        .font(.caption2)
                                        .foregroundStyle(palette.textTertiary)
                                        .lineLimit(1)
                                }
                            }
                        } else {
                            Text(script.previewSnippet)
                                .font(.caption)
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                        }
                    }

                    Spacer(minLength: 8)

                    let metrics = script.metrics
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(metrics.formattedDuration)
                            .font(.caption.monospacedDigit().weight(.medium))
                            .foregroundStyle(palette.textSecondary)
                        Text("\(metrics.spokenWordCount)w")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(palette.textTertiary)
                    }

                    if isSelected {
                        Circle()
                            .fill(palette.accent)
                            .frame(width: 7, height: 7)
                    }
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                group.isGrouped
                    ? "\(script.displayTitle), \(group.variants.count) linked language tracks, \(script.metrics.spokenWordCount) words, \(script.metrics.formattedDuration)"
                    : "\(script.displayTitle)\(script.localeIdentifier.map { ", \(ScriptLanguageVariants.localizedDisplayName(for: $0))" } ?? ""), \(script.metrics.spokenWordCount) words, \(script.metrics.formattedDuration)"
            )
            .accessibilityValue(model.localFileSync.linkedScriptIDs.contains(script.id) ? "Linked to local file" : "")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
            .accessibilityHint("Opens script in editor")

            if group.isGrouped {
                ScrollView(.horizontal, showsIndicators: false) {
                    ScriptVariantBadgesStrip(
                        group: group,
                        selectedScriptID: model.selectedScriptID,
                        globalSpeechLocale: model.speechLocaleIdentifier,
                        palette: palette,
                        onSelectVariant: { variant in
                            model.selectScript(variant)
                            dismiss()
                        }
                    )
                }
                .padding(.leading, 30)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(isSelected ? palette.surface : Color.clear)
        .overlay(alignment: .bottom) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
        .accessibilityElement(children: .contain)
        .contextMenu {
            ScriptLanguageVariantContextMenuContent(
                script: script,
                variants: group.variants,
                globalSpeechLocale: model.speechLocaleIdentifier,
                onSelectVariant: { variant in
                    model.selectScript(variant)
                    dismiss()
                },
                onAddVariant: { locale in
                    let outcome = model.createLanguageVariant(from: script.id, localeIdentifier: locale)
                    if outcome.script != nil {
                        dismiss()
                    }
                },
                onUnlinkVariant: {
                    model.unlinkLanguageVariant(scriptID: script.id)
                }
            )
            Divider()
            Button {
                if group.isGrouped {
                    model.togglePinForGroup(representativeID: script.id, targetPinned: !group.isPinned)
                } else {
                    model.togglePin(scriptID: script.id)
                }
            } label: {
                Label(group.isPinned ? "Unpin" : "Pin Script", systemImage: group.isPinned ? "pin.slash" : "pin")
            }
            Menu {
                Button {
                    if group.isGrouped {
                        model.moveGroupToFolder(representativeID: script.id, toFolderID: nil)
                    } else {
                        model.moveScript(scriptID: script.id, toFolderID: nil)
                    }
                } label: {
                    Label("Unfiled", systemImage: model.folder(for: script) == nil ? "checkmark" : "tray")
                }
                if !model.folders.isEmpty {
                    Divider()
                    ForEach(model.folders) { folder in
                        Button {
                            if group.isGrouped {
                                model.moveGroupToFolder(representativeID: script.id, toFolderID: folder.id)
                            } else {
                                model.moveScript(scriptID: script.id, toFolderID: folder.id)
                            }
                        } label: {
                            Label(folder.name, systemImage: script.folderID == folder.id ? "checkmark" : folder.iconName)
                        }
                    }
                }
            } label: {
                Label("Move to Project", systemImage: "folder")
            }
            Button {
                tagsDraft = script.tags.joined(separator: ", ")
                editingTagsScript = script
            } label: {
                Label("Edit Tags", systemImage: "tag")
            }
            Button {
                renameDraft = script.displayTitle
                renamingScript = script
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            Button {
                model.duplicateScript(scriptID: script.id)
            } label: {
                Label("Duplicate", systemImage: "plus.square.on.square")
            }
            if model.localFileSync.linkedScriptIDs.contains(script.id) {
                Button {
                    Task { @MainActor in
                        await model.localFileSync.unlinkScript(script.id)
                    }
                } label: {
                    Label("Unlink Local File", systemImage: "minus.circle")
                }
            } else {
                Button {
                    filePickerMode = .linkExisting(script.id)
                    isShowingFilePicker = true
                } label: {
                    Label("Link to Local File…", systemImage: "link")
                }
            }
            if model.scripts.count > 1 {
                Button(role: .destructive) {
                    model.deleteScript(scriptID: script.id)
                } label: {
                    Label(
                        group.isGrouped ? "Delete \(activeBadge) Variant" : "Delete",
                        systemImage: "trash"
                    )
                }
            }
        }
    }

    private var emptyRow: some View {
        HStack {
            Text("No matching scripts. Import a document or tap a template below to start.")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 16)
    }

    private func templateCard(_ preset: CreatorPreset) -> some View {
        Button {
            model.createScriptFromTemplate(preset)
            dismiss()
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: preset.systemImage)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.accent)
                    Text(preset.shortName)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                }

                Text(preset.tagline)
                    .font(.caption2)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(3)

                Spacer(minLength: 2)

                Text(preset.badgeLabel(forBaseline: model.calibratedBaselineWPM))
                    .font(.system(size: 10, weight: .medium, design: .monospaced))
                    .foregroundStyle(palette.textSecondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .padding(12)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

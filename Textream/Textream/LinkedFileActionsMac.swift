//
//  LinkedFileActionsMac.swift
//  Dante for Creators
//
//  Extracted macOS AppKit actions (`NSOpenPanel`, confirmation dialogs,
//  `NSWorkspace.activateFileViewerSelecting`, and VoiceOver announcements)
//  for Two-Way Local File Sync (Issue #42), keeping `ContentView.swift` thin.
//

import AppKit
import Foundation
import UniformTypeIdentifiers

@MainActor
enum LinkedFileActionsMac {
    static func pickLocalMarkdownFile(
        title: String,
        prompt: String,
        initialDirectory: URL? = nil
    ) -> URL? {
        let panel = NSOpenPanel()
        panel.title = title
        panel.prompt = prompt
        panel.allowedContentTypes = LinkedScriptFileFormat.allowedContentTypes
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.treatsFilePackagesAsDirectories = false
        panel.directoryURL = initialDirectory
        guard panel.runModal() == .OK else { return nil }
        return panel.url
    }

    static func linkNewScriptFromPicker(
        in library: ScriptLibraryStore,
        presetID: CreatorPresetID?,
        folderID: UUID?,
        onOpenScript: @escaping (DanteScript) -> Void,
        onError: @escaping (String, String) -> Void
    ) {
        guard let url = pickLocalMarkdownFile(
            title: "Link Local Markdown or Text File",
            prompt: "Link File"
        ) else {
            return
        }
        Task { @MainActor in
            await linkURLAsNewScript(
                url,
                writeBackEnabled: false,
                presetID: presetID,
                folderID: folderID,
                in: library,
                onOpenScript: onOpenScript,
                onError: onError
            )
        }
    }

    static func linkURLAsNewScript(
        _ url: URL,
        writeBackEnabled: Bool,
        presetID: CreatorPresetID?,
        folderID: UUID?,
        in library: ScriptLibraryStore,
        onOpenScript: @escaping (DanteScript) -> Void,
        onError: @escaping (String, String) -> Void
    ) async {
        do {
            let inspection = try await library.localFileSync.inspectCandidateFile(at: url)
            if let existingID = inspection.existingLinkedScriptID,
               let existing = library.scripts.first(where: { $0.id == existingID }) {
                presentDuplicateLinkAlert(
                    fileName: inspection.displayFileName,
                    existingScript: existing,
                    onOpenExisting: onOpenScript
                )
                return
            }

            let rawStem = url.deletingPathExtension().lastPathComponent
            let cleanTitle = LinkedMarkdownCodec.sanitizeDisplayFileName(
                rawStem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Linked Script" : rawStem
            )
            let previousSelectedID = library.selectedScriptID
            let created = library.createScript(
                title: cleanTitle,
                pages: [inspection.body],
                presetID: presetID,
                folderID: folderID
            )
            do {
                _ = try await library.localFileSync.linkScript(
                    created.id,
                    to: url,
                    writeBackEnabled: writeBackEnabled,
                    initialMode: .loadFromDisk,
                    preInspected: inspection
                )
            } catch {
                // Roll back orphan script and restore previous selection so editor pages stay in sync.
                library.deleteScript(id: created.id)
                if let previous = library.scripts.first(where: { $0.id == previousSelectedID }) {
                    library.selectScript(previous)
                } else if let fallback = library.activeScript {
                    onOpenScript(fallback)
                }
                throw error
            }
            TextreamService.shared.rememberDocumentURL(url)
            if let refreshed = library.scripts.first(where: { $0.id == created.id }) {
                onOpenScript(refreshed)
            } else {
                onOpenScript(created)
            }
        } catch {
            onError("Could Not Link File", error.localizedDescription)
        }
    }

    static func linkExistingScriptFromPicker(
        _ script: DanteScript,
        in library: ScriptLibraryStore,
        onOpenScript: @escaping (DanteScript) -> Void,
        onError: @escaping (String, String) -> Void
    ) {
        guard let url = pickLocalMarkdownFile(
            title: "Link \"\(script.displayTitle)\" to Local File",
            prompt: "Link File"
        ) else {
            return
        }
        Task { @MainActor in
            do {
                let inspection = try await library.localFileSync.inspectCandidateFile(
                    at: url,
                    excludingScriptID: script.id
                )
                if let existingID = inspection.existingLinkedScriptID,
                   let existing = library.scripts.first(where: { $0.id == existingID }) {
                    presentDuplicateLinkAlert(
                        fileName: inspection.displayFileName,
                        existingScript: existing,
                        onOpenExisting: onOpenScript
                    )
                    return
                }

                let localBody = LinkedMarkdownCodec.canonicalBody(fromPages: script.pages)
                let localIsNonEmpty = !localBody.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                let localHash = LinkedMarkdownCodec.localPagesHash(pages: script.pages)

                var initialMode: LinkedFileInitialMode = .loadFromDisk
                if localIsNonEmpty && localHash != inspection.bodyHash {
                    guard let chosen = confirmExistingScriptLinkDirection(
                        scriptTitle: script.displayTitle,
                        fileName: inspection.displayFileName,
                        diskWordCount: inspection.wordCount,
                        localWordCount: ScriptMetrics.measure(pages: script.pages).spokenWordCount
                    ) else {
                        return
                    }
                    initialMode = chosen
                }

                _ = try await library.localFileSync.linkScript(
                    script.id,
                    to: url,
                    writeBackEnabled: initialMode == .keepLocalAndWriteToDisk,
                    initialMode: initialMode,
                    preInspected: inspection
                )
                TextreamService.shared.rememberDocumentURL(url)
                if let refreshed = library.scripts.first(where: { $0.id == script.id }) {
                    onOpenScript(refreshed)
                }
            } catch {
                onError("Could Not Link File", error.localizedDescription)
            }
        }
    }

    static func relocateLinkFromPicker(
        for scriptID: UUID,
        in library: ScriptLibraryStore,
        onOpenScript: @escaping (DanteScript) -> Void,
        onError: @escaping (String, String) -> Void
    ) {
        guard let url = pickLocalMarkdownFile(
            title: "Relocate Linked File",
            prompt: "Relocate"
        ) else {
            return
        }
        Task { @MainActor in
            do {
                try await library.localFileSync.relocateLink(for: scriptID, to: url)
                TextreamService.shared.rememberDocumentURL(url)
            } catch LinkedFileError.duplicateTarget(let existingID) {
                if let existing = library.scripts.first(where: { $0.id == existingID }) {
                    presentDuplicateLinkAlert(
                        fileName: LinkedMarkdownCodec.sanitizeDisplayFileName(url.lastPathComponent),
                        existingScript: existing,
                        onOpenExisting: onOpenScript
                    )
                } else {
                    onError("Already Linked", LinkedFileError.duplicateTarget(existingScriptID: existingID).localizedDescription)
                }
            } catch {
                onError("Could Not Relocate File", error.localizedDescription)
            }
        }
    }

    static func revealInFinder(scriptID: UUID, in library: ScriptLibraryStore) {
        Task { @MainActor in
            guard let url = await library.localFileSync.resolvedURLForReveal(scriptID: scriptID) else {
                return
            }
            LinkedFileBookmarkHelper.withSecurityScopedAccess(url) {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            }
        }
    }

    static func makeViewActions(
        for scriptID: UUID,
        library: ScriptLibraryStore,
        onOpenScript: @escaping (DanteScript) -> Void,
        onError: @escaping (String, String) -> Void
    ) -> LinkedFileViewActions {
        LinkedFileViewActions(
            onToggleWriteBack: { enabled in
                library.localFileSync.setWriteBackEnabled(enabled, for: scriptID)
            },
            onToggleSplitOnHeadings: { enabled in
                library.localFileSync.setSplitOnHeadings(enabled, for: scriptID)
            },
            onReloadFromDisk: {
                Task { @MainActor in
                    await library.localFileSync.reloadFromDiskNow(for: scriptID)
                }
            },
            onWriteToDiskNow: {
                Task { @MainActor in
                    await library.localFileSync.writeToDiskNow(for: scriptID)
                }
            },
            onResolveUseExternal: {
                Task { @MainActor in
                    await library.localFileSync.resolveConflictUseExternal(for: scriptID)
                }
            },
            onResolveKeepLocal: {
                Task { @MainActor in
                    await library.localFileSync.resolveConflictKeepLocal(for: scriptID)
                }
            },
            onLoadConflictDiff: {
                await library.localFileSync.loadConflictDiffSnapshot(for: scriptID)
            },
            onRetry: {
                Task { @MainActor in
                    await library.localFileSync.retryLink(for: scriptID)
                }
            },
            onRelocate: {
                relocateLinkFromPicker(
                    for: scriptID,
                    in: library,
                    onOpenScript: onOpenScript,
                    onError: onError
                )
            },
            onUnlink: {
                Task { @MainActor in
                    await library.localFileSync.unlinkScript(scriptID)
                }
            },
            onRevealInFinder: {
                revealInFinder(scriptID: scriptID, in: library)
            }
        )
    }

    static func postVoiceOverAnnouncement(_ message: String, highPriority: Bool) {
        guard let element: Any = NSApp?.mainWindow ?? NSApp else { return }
        let priority: NSAccessibilityPriorityLevel = highPriority ? .high : .medium
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: priority.rawValue
            ]
        )
    }

    // MARK: - Dialogs

    private static func presentDuplicateLinkAlert(
        fileName: String,
        existingScript: DanteScript,
        onOpenExisting: (DanteScript) -> Void
    ) {
        let alert = NSAlert()
        alert.messageText = "\(fileName) is already linked"
        alert.informativeText = "This file is already linked to \"\(existingScript.displayTitle)\". Open that script to edit or manage its link."
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Open Linked Script")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            onOpenExisting(existingScript)
        }
    }

    private static func confirmExistingScriptLinkDirection(
        scriptTitle: String,
        fileName: String,
        diskWordCount: Int,
        localWordCount: Int
    ) -> LinkedFileInitialMode? {
        let alert = NSAlert()
        alert.messageText = "Link \"\(scriptTitle)\" to \(fileName)?"
        alert.informativeText = "Both Dante (\(localWordCount) words) and \(fileName) (\(diskWordCount) words) have content. Choose which version to start from. Your preset and WPM settings will be preserved."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Load File & Link")
        alert.addButton(withTitle: "Keep Dante & Write to File")
        alert.addButton(withTitle: "Cancel")
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            return .loadFromDisk
        case .alertSecondButtonReturn:
            return .keepLocalAndWriteToDisk
        default:
            return nil
        }
    }
}

//
//  AppModel+LocalFileSync.swift
//  Dante for Creators (iOS)
//
//  Conforms iOS `AppModel` to `LinkedScriptLibraryHost` and provides high-level
//  local `.md` / `.txt` file linking helpers for Issue #42.
//

import Foundation

extension AppModel: LinkedScriptLibraryHost {
    func currentScriptContent(for scriptID: UUID) -> (pages: [String], pageTitles: [String])? {
        guard let item = scripts.first(where: { $0.id == scriptID }) else { return nil }
        return (item.pages, item.pageTitles)
    }

    func applyExternalLinkedFileUpdate(scriptID: UUID, pages: [String], pageTitles: [String]?) {
        applyExternalLinkedFileUpdateInternal(scriptID: scriptID, pages: pages, pageTitles: pageTitles)
    }

    func scriptExists(_ scriptID: UUID) -> Bool {
        scripts.contains(where: { $0.id == scriptID })
    }

    @discardableResult
    func linkNewScript(
        from url: URL,
        writeBackEnabled: Bool = false,
        folderID: UUID? = nil
    ) async throws -> DanteScript {
        let inspection = try await localFileSync.inspectCandidateFile(at: url)
        if let existingID = inspection.existingLinkedScriptID {
            throw LinkedFileError.duplicateTarget(existingScriptID: existingID)
        }
        let rawStem = url.deletingPathExtension().lastPathComponent
        let title = LinkedMarkdownCodec.sanitizeDisplayFileName(
            rawStem.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Linked Script" : rawStem
        )
        let previousSelectedID = selectedScriptID
        let created = createNewScript(
            title: title,
            pages: [inspection.body],
            presetID: activePreset?.id,
            folderID: folderID
        )
        do {
            _ = try await localFileSync.linkScript(
                created.id,
                to: url,
                writeBackEnabled: writeBackEnabled,
                initialMode: .loadFromDisk,
                preInspected: inspection
            )
        } catch {
            // Roll back orphan script and restore previous selection if linking fails (PR-8 / RC-9).
            deleteScript(scriptID: created.id)
            if let previous = scripts.first(where: { $0.id == previousSelectedID }) {
                selectScript(previous)
            }
            throw error
        }
        return scripts.first(where: { $0.id == created.id }) ?? created
    }

    func linkExistingScript(
        scriptID: UUID,
        to url: URL,
        writeBackEnabled: Bool = false,
        initialMode: LinkedFileInitialMode = .loadFromDisk,
        preInspected: LinkedFileCandidateInspection? = nil
    ) async throws {
        _ = try await localFileSync.linkScript(
            scriptID,
            to: url,
            writeBackEnabled: writeBackEnabled,
            initialMode: initialMode,
            preInspected: preInspected
        )
    }

    func relocateLinkedFile(for scriptID: UUID, to newURL: URL) async throws {
        try await localFileSync.relocateLink(for: scriptID, to: newURL)
    }
}

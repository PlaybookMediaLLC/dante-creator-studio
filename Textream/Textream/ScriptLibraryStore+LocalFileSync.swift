//
//  ScriptLibraryStore+LocalFileSync.swift
//  Dante for Creators
//
//  Conforms `ScriptLibraryStore` to `LinkedScriptLibraryHost` and exposes
//  app-lifecycle hooks for Two-Way Local File Sync (Issue #42).
//

import Foundation

extension ScriptLibraryStore: LinkedScriptLibraryHost {
    func currentScriptContent(for scriptID: UUID) -> (pages: [String], pageTitles: [String])? {
        guard let script = scripts.first(where: { $0.id == scriptID }) else { return nil }
        return (script.pages, script.pageTitles)
    }

    func applyExternalLinkedFileUpdate(scriptID: UUID, pages: [String], pageTitles: [String]?) {
        applyExternalLinkedFileUpdateInternal(scriptID: scriptID, pages: pages, pageTitles: pageTitles)
    }

    func scriptExists(_ scriptID: UUID) -> Bool {
        scripts.contains(where: { $0.id == scriptID })
    }

    func recheckLinkedFilesOnAppActive() {
        localFileSync.recheckActiveLink()
    }

    func flushLinkedFilesForTermination() {
        flushPendingLibrarySave()
        localFileSync.flushPendingWriteBacksSynchronouslyForTermination()
    }
}

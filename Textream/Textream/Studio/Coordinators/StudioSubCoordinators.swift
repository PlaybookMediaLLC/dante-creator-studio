//
//  StudioSubCoordinators.swift
//  Dante for Creators
//
//  Three focused sub-coordinators (`MNT-2`) keeping `StudioWorkspaceCoordinator` thin
//  and isolating import, editor session/undo, and text-analysis responsibilities.
//

import Foundation
import Observation

/// Coordinates file drops and multi-format script imports without coupling to SwiftUI shell state.
@Observable
@MainActor
final class StudioImportCoordinator {
    var isDroppingInEditor = false
    var isDroppingInLibrary = false
    var lastImportError: String?

    func supportedDropURLs(from urls: [URL]) -> [URL] {
        urls.filter { url in
            let ext = url.pathExtension.lowercased()
            return ext == DanteAppLinks.fileExtension || ScriptImportFormat.isSupported(url: url)
        }
    }

    func clearDropHighlights() {
        isDroppingInEditor = false
        isDroppingInLibrary = false
    }
}

/// Coordinates per-document editor session state (scoped page-delete undo stack, external `.dante`
/// mutation guards, and imperative `NSTextView` focus requests).
@Observable
@MainActor
final class StudioEditorSessionCoordinator {
    var pageUndoStack = StudioPageUndoStack()
    var editorFocusRequestID: UUID?
    var pendingDeletedPageToast: String?

    func requestEditorFocus() {
        editorFocusRequestID = UUID()
    }

    func invalidateUndoIfScopeChanged(to scope: ActiveDocumentScope) {
        pageUndoStack.invalidateIfScopeChanged(to: scope)
    }

    func clearPageUndo() {
        pageUndoStack.clear()
        pendingDeletedPageToast = nil
    }

    /// External `.dante` files must never mutate library metadata or library script pages (`COR-3`, `COR-9`).
    func canMutateLibraryScript(for source: ActiveDocumentSource?) -> Bool {
        guard let source else { return false }
        return !source.isExternalFile
    }
}

/// Coordinates debounced script readability / speakability analysis and language detection
/// outside `ContentView` (`MNT-2`, `D29`).
@Observable
@MainActor
final class StudioTextAnalysisCoordinator {
    private(set) var lastAnalyzedTextHash: Int = 0
    private(set) var hardLineCount: Int = 0
    private(set) var plainEnglishSummary: String = "Reads smoothly aloud"
    private(set) var detectedLocaleIdentifier: String?

    func refreshIfNeeded(for text: String, localeIdentifier: String) {
        var hasher = Hasher()
        hasher.combine(text)
        hasher.combine(localeIdentifier)
        let hash = hasher.finalize()
        guard hash != lastAnalyzedTextHash else { return }
        lastAnalyzedTextHash = hash

        let analysis = SpeakabilityAnalyzer.analyze(rawText: text, localeIdentifier: localeIdentifier)
        let flaggedCount = analysis.issues.count
        hardLineCount = flaggedCount
        if flaggedCount == 0 {
            plainEnglishSummary = "Reads smoothly aloud"
        } else if flaggedCount == 1 {
            plainEnglishSummary = "1 line is hard to say"
        } else {
            plainEnglishSummary = "\(flaggedCount) lines are hard to say"
        }
    }

    func updateDetectedLocale(_ locale: String?) {
        if detectedLocaleIdentifier != locale {
            detectedLocaleIdentifier = locale
        }
    }
}

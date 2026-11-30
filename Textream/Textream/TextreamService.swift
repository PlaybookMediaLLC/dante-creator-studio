//
//  TextreamService.swift
//  Textream
//
//  Created by Fatih Kadir Akın on 8.02.2026.
//

import AppKit
import Combine
import SwiftUI
import UniformTypeIdentifiers

class TextreamService: NSObject, ObservableObject {
    static let shared = TextreamService()
    private static let lastDocumentBookmarkDefaultsKey = "lastDocumentDirectoryBookmark"
    let overlayController = NotchOverlayController()
    let externalDisplayController = ExternalDisplayController()
    let browserServer = BrowserServer()
    let directorServer = DirectorServer()
    let obsClient = OBSWebSocketClient()
    var onOverlayDismissed: (() -> Void)?
    var onBeforeRemoteScriptLaunch: (() -> Void)?
    var launchedExternally = false
    @Published var directorIsReading = false
    @Published private(set) var isPrompterActive = false
    @Published private(set) var directorPairingCode: String = ""
    @Published private(set) var isDirectorBridgeRunning: Bool = false
    @Published private(set) var directorBindError: String? = nil
    @Published private(set) var isDirectorLocalNetworkDenied: Bool = false

    @Published var pages: [String] = [""]
    @Published var currentPageIndex: Int = 0
    @Published var readPages: Set<Int> = []
    @Published var lastTakeRecord: TakeTranscriptRecord? = nil
    var activeScriptID: UUID? = nil
    var activeTargetWPM: Int = ScriptMetrics.defaultWPM
    var activeScriptTitle: String = "Untitled Script"
    private var activeAdHocText: String? = nil
    private var savedDirectorListeningMode: ListeningMode? = nil

    var hasNextPage: Bool {
        for i in (currentPageIndex + 1)..<pages.count {
            if !pages[i].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return true
            }
        }
        return false
    }

    var currentPageText: String {
        guard currentPageIndex < pages.count else { return "" }
        return pages[currentPageIndex]
    }

    func firstNonEmptyPageIndex(in sourcePages: [String], preferred: Int? = nil) -> Int? {
        if let preferred,
           sourcePages.indices.contains(preferred),
           !sourcePages[preferred].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return preferred
        }
        return sourcePages.firstIndex { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    func readText(_ text: String, isExternalTrigger: Bool = true, bypassPreRoll: Bool = false) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        if isExternalTrigger {
            launchedExternally = true
            hideMainWindow()
        }
        presentPrompterOverlay(
            trimmedText: trimmed,
            hasNextPage: hasNextPage,
            targetWPM: activeTargetWPM,
            scriptTitle: activeScriptTitle,
            invokeLocalDismissHandler: isExternalTrigger,
            bypassPreRoll: bypassPreRoll
        )
    }

    private func presentPrompterOverlay(
        trimmedText: String,
        hasNextPage: Bool,
        targetWPM: Int,
        scriptTitle: String,
        invokeLocalDismissHandler: Bool,
        bypassPreRoll: Bool = false
    ) {
        isPrompterActive = true
        overlayController.show(
            text: trimmedText,
            hasNextPage: hasNextPage,
            targetWPM: targetWPM,
            scriptTitle: scriptTitle,
            bypassPreRoll: bypassPreRoll
        ) { [weak self] in
            guard let self else { return }
            self.isPrompterActive = false
            self.readPages.removeAll()
            self.externalDisplayController.dismiss()
            self.browserServer.hideContent()
            if self.directorServer.isRunning {
                self.directorServer.hideContent()
            }
            if invokeLocalDismissHandler {
                self.onOverlayDismissed?()
            }
        }
        updatePageInfo()

        // Also show on external display if configured (same parsing as overlay)
        let words = splitTextIntoWords(trimmedText)
        let totalCharCount = words.joined(separator: " ").count
        let paragraphBreaks = paragraphBreakWordIndices(in: trimmedText)
        externalDisplayController.show(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            hasNextPage: hasNextPage,
            preRollSource: overlayController.overlayContent
        )

        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: hasNextPage,
                overlayContent: overlayController.overlayContent
            )
        }
        if directorServer.isRunning {
            directorServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                overlayContent: overlayController.overlayContent
            )
        }
    }

    func readCurrentPage(bypassPreRoll: Bool = false) {
        let trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        activeAdHocText = nil
        readPages.insert(currentPageIndex)
        readText(trimmed, bypassPreRoll: bypassPreRoll)
    }

    func advanceToNextPage() {
        // Skip empty pages
        var nextIndex = currentPageIndex + 1
        while nextIndex < pages.count {
            let text = pages[nextIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { break }
            nextIndex += 1
        }
        guard nextIndex < pages.count else { return }
        jumpToPage(index: nextIndex)
    }

    func goToPreviousPage() {
        var prevIndex = currentPageIndex - 1
        while prevIndex >= 0 {
            let text = pages[prevIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { break }
            prevIndex -= 1
        }
        guard prevIndex >= 0 else { return }
        jumpToPage(index: prevIndex)
    }

    func jumpToPage(index: Int) {
        guard overlayController.isShowing,
              !overlayController.isDismissingSession,
              !overlayController.overlayContent.isPreRollActive else { return }
        guard index >= 0 && index < pages.count else { return }
        let text = pages[index].trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }

        // Mute mic before switching page content
        let wasListening = overlayController.speechRecognizer.isListening
        if wasListening {
            overlayController.speechRecognizer.stop()
        }

        currentPageIndex = index
        readPages.insert(currentPageIndex)

        let trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Update content in-place without recreating the panel
        overlayController.updateContent(text: trimmed, hasNextPage: hasNextPage)
        updatePageInfo()

        // Also update external display content in-place
        let words = splitTextIntoWords(trimmed)
        externalDisplayController.overlayContent.words = words
        externalDisplayController.overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: trimmed)
        externalDisplayController.overlayContent.totalCharCount = words.joined(separator: " ").count
        externalDisplayController.overlayContent.hasNextPage = hasNextPage

        if browserServer.isRunning {
            browserServer.updateContent(
                words: words,
                totalCharCount: words.joined(separator: " ").count,
                hasNextPage: hasNextPage
            )
        }
        if directorServer.isRunning {
            directorServer.updateContent(
                words: words,
                totalCharCount: words.joined(separator: " ").count
            )
        }

        // Unmute after new page content is loaded
        if wasListening {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
                guard let recognizer = self?.overlayController.speechRecognizer,
                      !recognizer.isListening,
                      !recognizer.isStarting else { return }
                recognizer.resume()
            }
        }
    }

    func updatePageInfo() {
        let pagePreviews = pages.enumerated().map { (i, text) in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "" }
            let preview = String(trimmed.prefix(40))
            return preview + (trimmed.count > 40 ? "…" : "")
        }
        for content in [overlayController.overlayContent, externalDisplayController.overlayContent] {
            content.pageCount = pages.count
            content.currentPageIndex = currentPageIndex
            content.pagePreviews = pagePreviews
        }
    }

    func startAllPages() {
        readPages.removeAll()
        currentPageIndex = 0
        readCurrentPage()
    }

    func hideMainWindow() {
        DispatchQueue.main.async {
            for window in NSApp.windows where !(window is NSPanel) {
                window.makeFirstResponder(nil)
                window.orderOut(nil)
            }
        }
    }

    @Published var currentFileURL: URL?
    @Published var savedPages: [String] = [""]

    // MARK: - File Operations

    private var lastDocumentDirectoryURL: URL? {
        guard let bookmarkData = UserDefaults.standard.data(forKey: Self.lastDocumentBookmarkDefaultsKey) else {
            return nil
        }
        var isStale = false
        guard let resolved = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }
        let didAccess = resolved.startAccessingSecurityScopedResource()
        defer { if didAccess { resolved.stopAccessingSecurityScopedResource() } }
        if isStale,
           let refreshed = try? resolved.bookmarkData(
               options: [.withSecurityScope],
               includingResourceValuesForKeys: nil,
               relativeTo: nil
           ) {
            UserDefaults.standard.set(refreshed, forKey: Self.lastDocumentBookmarkDefaultsKey)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(
            atPath: resolved.path,
            isDirectory: &isDirectory
        ), isDirectory.boolValue else { return nil }
        return resolved
    }

    func rememberDocumentURL(_ url: URL) {
        guard url.isFileURL else { return }
        let directoryURL = url.standardizedFileURL.deletingLastPathComponent()
        if let bookmark = try? directoryURL.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            UserDefaults.standard.set(bookmark, forKey: Self.lastDocumentBookmarkDefaultsKey)
        }
    }

    func saveFile() {
        if let url = currentFileURL {
            saveToURL(url)
        } else {
            saveFileAs()
        }
    }

    func saveFileAs() {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: DanteAppLinks.fileExtension) ?? .json]
        panel.nameFieldStringValue = "Untitled.\(DanteAppLinks.fileExtension)"
        panel.canCreateDirectories = true
        panel.directoryURL = currentFileURL?.deletingLastPathComponent()
            ?? lastDocumentDirectoryURL

        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            self?.saveToURL(url)
        }
    }

    private func saveToURL(_ url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try JSONEncoder().encode(pages)
            try data.write(to: url, options: .atomic)
            currentFileURL = url
            savedPages = pages
            rememberDocumentURL(url)
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Failed to save file"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    var hasUnsavedChanges: Bool {
        pages != savedPages
    }

    func openFile() {
        guard confirmDiscardIfNeeded() else { return }

        let panel = NSOpenPanel()
        panel.allowedContentTypes = [
            UTType(filenameExtension: DanteAppLinks.fileExtension) ?? .json,
            UTType(filenameExtension: "key") ?? .data,
            UTType(filenameExtension: "pptx") ?? .data,
        ]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.directoryURL = currentFileURL?.deletingLastPathComponent()
            ?? lastDocumentDirectoryURL

        panel.begin { [weak self] response in
            guard response == .OK, let url = panel.url else { return }
            let ext = url.pathExtension.lowercased()
            if ext == "key" {
                let alert = NSAlert()
                alert.messageText = "Keynote files can't be imported directly"
                alert.informativeText = "Please export your Keynote presentation as PowerPoint (.pptx) first:\n\nIn Keynote: File → Export To → PowerPoint"
                alert.alertStyle = .informational
                alert.runModal()
            } else if ext == "pptx" {
                self?.importPresentation(from: url)
            } else {
                self?.openFileAtURL(url)
            }
        }
    }

    func importPresentation(from url: URL) {
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            do {
                let notes = try PresentationNotesExtractor.extractNotes(from: url)
                let title = url.deletingPathExtension().lastPathComponent
                DispatchQueue.main.async {
                    self?.pages = notes
                    self?.savedPages = notes
                    self?.currentPageIndex = 0
                    self?.readPages.removeAll()
                    self?.currentFileURL = nil
                    self?.activeScriptID = nil
                    self?.activeAdHocText = nil
                    self?.activeScriptTitle = title
                    self?.rememberDocumentURL(url)
                }
            } catch {
                DispatchQueue.main.async {
                    let alert = NSAlert()
                    alert.messageText = "Import Error"
                    alert.informativeText = error.localizedDescription
                    alert.runModal()
                }
            }
        }
    }

    /// Returns true if it's safe to proceed (saved, discarded, or no changes).
    /// Returns false if the user cancelled.
    func confirmDiscardIfNeeded() -> Bool {
        guard hasUnsavedChanges else { return true }

        let alert = NSAlert()
        alert.messageText = "You have unsaved changes"
        alert.informativeText = "Do you want to save your changes before opening another file?"
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            saveFile()
            return true
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    /// Synchronously prompts to save or discard unsaved script edits before an
    /// immediate update restart. Returns true only when changes are saved on
    /// disk or explicitly discarded by the user.
    func confirmSaveOrDiscardBeforeRestart() -> Bool {
        guard hasUnsavedChanges else { return true }

        let alert = NSAlert()
        alert.messageText = "Save changes before restarting?"
        alert.informativeText = "Dante for Creators needs to restart to install the downloaded update."
        alert.addButton(withTitle: "Save & Restart")
        alert.addButton(withTitle: "Discard & Restart")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        switch alert.runModal() {
        case .alertFirstButtonReturn:
            if let url = currentFileURL {
                saveToURL(url)
                return !hasUnsavedChanges
            }
            let panel = NSSavePanel()
            panel.allowedContentTypes = [UTType(filenameExtension: DanteAppLinks.fileExtension) ?? .json]
            panel.nameFieldStringValue = "Untitled.\(DanteAppLinks.fileExtension)"
            panel.canCreateDirectories = true
            panel.directoryURL = lastDocumentDirectoryURL
            guard panel.runModal() == .OK, let url = panel.url else {
                return false
            }
            saveToURL(url)
            return !hasUnsavedChanges
        case .alertSecondButtonReturn:
            return true
        default:
            return false
        }
    }

    func openFileAtURL(_ url: URL) {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
        do {
            let data = try Data(contentsOf: url)
            let loadedPages = try JSONDecoder().decode([String].self, from: data)
            guard !loadedPages.isEmpty else { return }
            pages = loadedPages
            savedPages = loadedPages
            currentPageIndex = 0
            readPages.removeAll()
            currentFileURL = url
            activeScriptID = nil
            activeAdHocText = nil
            activeScriptTitle = url.deletingPathExtension().lastPathComponent
            rememberDocumentURL(url)
            NSDocumentController.shared.noteNewRecentDocumentURL(url)
        } catch {
            let alert = NSAlert()
            alert.messageText = "Failed to open file"
            alert.informativeText = error.localizedDescription
            alert.runModal()
        }
    }

    // MARK: - Browser Server

    func updateBrowserServer() {
        if NotchSettings.shared.browserServerEnabled {
            if !browserServer.isRunning {
                browserServer.start()
            }
        } else {
            browserServer.stop()
        }
    }

    // MARK: - Director Server & Studio Remote Bridge

    private func syncDirectorPublishedState() {
        directorPairingCode = directorServer.pairingCode
        isDirectorBridgeRunning = directorServer.isWebSocketRunning
        directorBindError = directorServer.lastBindError
        isDirectorLocalNetworkDenied = directorServer.isLocalNetworkDenied
    }

    private func restoreDirectorListeningModeIfNeeded() {
        if let saved = savedDirectorListeningMode {
            NotchSettings.shared.listeningMode = saved
            savedDirectorListeningMode = nil
        }
    }

    func updateDirectorServer() {
        let wantsHTTP = NotchSettings.shared.directorModeEnabled
        let wantsBridge = NotchSettings.shared.lanScriptSyncEnabled

        if wantsHTTP || wantsBridge {
            wireDirectorCallbacks()
            directorServer.onStateChange = { [weak self] in
                self?.syncDirectorPublishedState()
            }
            directorServer.start(includeHTTP: wantsHTTP, lanSyncEnabled: wantsBridge)
            syncDirectorPublishedState()
            if !wantsHTTP && directorIsReading {
                stopDirectorReading()
            }
        } else {
            directorServer.stop()
            syncDirectorPublishedState()
            restoreDirectorListeningModeIfNeeded()
            if directorIsReading {
                overlayController.dismiss()
                directorIsReading = false
                isPrompterActive = false
            }
        }
    }

    @MainActor
    func startLibraryScript(id: UUID, pageIndex: Int? = nil) -> StudioRemoteCommandResult {
        if currentFileURL != nil && hasUnsavedChanges {
            let fileName = currentFileURL?.lastPathComponent ?? "current file"
            return StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "Mac has unsaved changes in \(fileName). Save or close it on Mac before launching another script.",
                activeScriptID: activeScriptID
            )
        }

        guard let script = ScriptLibraryStore.shared.scripts.first(where: { $0.id == id && !$0.isDeleted }) else {
            return StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "Script not found in Mac library.",
                activeScriptID: activeScriptID
            )
        }

        guard let targetPage = firstNonEmptyPageIndex(in: script.pages, preferred: pageIndex) else {
            return StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "\"\(script.displayTitle)\" has no readable text.",
                activeScriptID: activeScriptID
            )
        }

        onBeforeRemoteScriptLaunch?()
        restoreDirectorListeningModeIfNeeded()
        directorIsReading = false
        currentFileURL = nil
        activeAdHocText = nil

        ScriptLibraryStore.shared.selectScript(script)
        pages = script.pages
        savedPages = script.pages
        currentPageIndex = targetPage
        readPages = [targetPage]
        NotchSettings.shared.hasCompletedFirstSession = true

        let trimmed = pages[targetPage].trimmingCharacters(in: .whitespacesAndNewlines)
        presentPrompterOverlay(
            trimmedText: trimmed,
            hasNextPage: hasNextPage,
            targetWPM: script.targetWPM,
            scriptTitle: script.displayTitle,
            invokeLocalDismissHandler: false
        )

        return StudioRemoteCommandResult(
            action: .startScript,
            ok: true,
            error: nil,
            activeScriptID: script.id
        )
    }

    @MainActor
    func restartActiveTake() -> StudioRemoteCommandResult {
        if overlayController.isShowing {
            let trimmed: String
            let hasNext: Bool
            if directorIsReading {
                trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
                hasNext = false
            } else if let adHoc = activeAdHocText?.trimmingCharacters(in: .whitespacesAndNewlines), !adHoc.isEmpty {
                trimmed = adHoc
                hasNext = false
            } else {
                trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
                hasNext = hasNextPage
            }

            guard !trimmed.isEmpty else {
                return StudioRemoteCommandResult(
                    action: .restartTake,
                    ok: false,
                    error: "No active script text to restart.",
                    activeScriptID: activeScriptID
                )
            }

            externalDisplayController.cancelPendingDismiss()
            overlayController.restartCurrentPage(text: trimmed, hasNextPage: hasNext)
            updatePageInfo()

            let words = splitTextIntoWords(trimmed)
            let totalCharCount = words.joined(separator: " ").count
            let paragraphBreaks = paragraphBreakWordIndices(in: trimmed)

            externalDisplayController.overlayContent.words = words
            externalDisplayController.overlayContent.paragraphBreakBeforeWordIndices = paragraphBreaks
            externalDisplayController.overlayContent.totalCharCount = totalCharCount
            externalDisplayController.overlayContent.hasNextPage = hasNext
            externalDisplayController.overlayContent.takeRestartRevision &+= 1

            if browserServer.isRunning {
                browserServer.showContent(
                    speechRecognizer: overlayController.speechRecognizer,
                    words: words,
                    totalCharCount: totalCharCount,
                    hasNextPage: hasNext,
                    overlayContent: overlayController.overlayContent
                )
            }
            if directorServer.isRunning {
                directorServer.updateContent(words: words, totalCharCount: totalCharCount)
            }

            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: true,
                error: nil,
                activeScriptID: activeScriptID
            )
        }

        // Inactive session: relaunch the active ad-hoc text, open document, or library script.
        if let adHoc = activeAdHocText?.trimmingCharacters(in: .whitespacesAndNewlines), !adHoc.isEmpty {
            onBeforeRemoteScriptLaunch?()
            presentPrompterOverlay(
                trimmedText: adHoc,
                hasNextPage: false,
                targetWPM: activeTargetWPM,
                scriptTitle: activeScriptTitle,
                invokeLocalDismissHandler: false
            )
            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: true,
                error: nil,
                activeScriptID: nil
            )
        }

        if currentFileURL != nil {
            guard let targetPage = firstNonEmptyPageIndex(in: pages, preferred: currentPageIndex) else {
                return StudioRemoteCommandResult(
                    action: .restartTake,
                    ok: false,
                    error: "Current document has no readable text to restart.",
                    activeScriptID: nil
                )
            }
            onBeforeRemoteScriptLaunch?()
            currentPageIndex = targetPage
            readPages = [targetPage]
            let trimmed = pages[targetPage].trimmingCharacters(in: .whitespacesAndNewlines)
            presentPrompterOverlay(
                trimmedText: trimmed,
                hasNextPage: hasNextPage,
                targetWPM: activeTargetWPM,
                scriptTitle: activeScriptTitle,
                invokeLocalDismissHandler: false
            )
            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: true,
                error: nil,
                activeScriptID: nil
            )
        }

        if let targetID = activeScriptID ?? ScriptLibraryStore.shared.activeScript?.id {
            let started = startLibraryScript(id: targetID, pageIndex: currentPageIndex)
            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: started.ok,
                error: started.error,
                activeScriptID: started.activeScriptID
            )
        }

        if let targetPage = firstNonEmptyPageIndex(in: pages, preferred: currentPageIndex) {
            onBeforeRemoteScriptLaunch?()
            currentPageIndex = targetPage
            readPages = [targetPage]
            let trimmed = pages[targetPage].trimmingCharacters(in: .whitespacesAndNewlines)
            presentPrompterOverlay(
                trimmedText: trimmed,
                hasNextPage: hasNextPage,
                targetWPM: activeTargetWPM,
                scriptTitle: activeScriptTitle,
                invokeLocalDismissHandler: false
            )
            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: true,
                error: nil,
                activeScriptID: activeScriptID
            )
        }

        return StudioRemoteCommandResult(
            action: .restartTake,
            ok: false,
            error: "No script available on Mac to restart.",
            activeScriptID: nil
        )
    }

    private func wireDirectorCallbacks() {
        directorServer.onSetText = { [weak self] text in
            self?.setTextFromDirector(text)
        }
        directorServer.onUpdateText = { [weak self] text, readCharCount in
            self?.updateTextFromDirector(text, readCharCount: readCharCount)
        }
        directorServer.onStop = { [weak self] in
            guard let self else { return }
            if self.directorIsReading {
                self.stopDirectorReading()
            } else if self.overlayController.isShowing {
                self.overlayController.dismiss()
            }
        }
        directorServer.onToggleListening = { [weak self] in
            self?.overlayController.triggerTogglePause()
        }
        directorServer.onPause = { [weak self] in
            self?.overlayController.triggerPause()
        }
        directorServer.onResume = { [weak self] in
            self?.overlayController.triggerResume()
        }
        directorServer.onRewindSentence = { [weak self] in
            self?.overlayController.triggerRewindSentence()
        }
        directorServer.onNextPage = { [weak self] in
            self?.advanceToNextPage()
        }
        directorServer.onPreviousPage = { [weak self] in
            self?.goToPreviousPage()
        }
        directorServer.onAdjustSpeed = { [weak self] delta in
            self?.overlayController.triggerAdjustSpeed(delta: delta)
        }
        directorServer.onDropMarker = { [weak self] label in
            self?.overlayController.triggerDropMarker(label: label ?? "Studio Marker")
        }
        directorServer.onListScripts = { [weak self] in
            MainActor.assumeIsolated {
                StudioRemoteScriptListPayload(
                    activeScriptID: self?.activeScriptID,
                    isSessionActive: self?.isPrompterActive ?? false,
                    scripts: ScriptLibraryStore.shared.scriptSummaries(),
                    lanSyncEnabled: NotchSettings.shared.lanScriptSyncEnabled
                )
            }
        }
        directorServer.onStartScript = { [weak self] scriptID, pageIndex in
            MainActor.assumeIsolated {
                guard let self else {
                    return StudioRemoteCommandResult(
                        action: .startScript,
                        ok: false,
                        error: "Mac studio service is unavailable."
                    )
                }
                return self.startLibraryScript(id: scriptID, pageIndex: pageIndex)
            }
        }
        directorServer.onRestartTake = { [weak self] in
            MainActor.assumeIsolated {
                guard let self else {
                    return StudioRemoteCommandResult(
                        action: .restartTake,
                        ok: false,
                        error: "Mac studio service is unavailable."
                    )
                }
                return self.restartActiveTake()
            }
        }
        directorServer.onSyncScripts = { remoteScripts, _ in
            MainActor.assumeIsolated {
                guard NotchSettings.shared.lanScriptSyncEnabled else {
                    return .failure(NSError(
                        domain: "DanteDirectorSync",
                        code: 403,
                        userInfo: [NSLocalizedDescriptionKey: "Local Wi-Fi Script Sync is off on Mac."]
                    ))
                }
                let result = ScriptLibraryStore.shared.mergeFromLAN(remoteScripts: remoteScripts)
                return .success(result)
            }
        }
    }

    // MARK: - OBS Studio WebSocket v5

    func updateOBSConnection() {
        let settings = NotchSettings.shared
        MainActor.assumeIsolated {
            obsClient.onRecordingStarted = { [weak self] in
                guard let self, NotchSettings.shared.obsAutoStartTeleprompter else { return }
                if !self.overlayController.isShowing {
                    // OBS is already recording; bypass pre-roll so the script is live immediately.
                    self.readCurrentPage(bypassPreRoll: true)
                } else {
                    self.overlayController.triggerResume()
                }
            }
            obsClient.onRecordingStopped = { [weak self] in
                guard let self, NotchSettings.shared.obsAutoStopTeleprompter else { return }
                if self.overlayController.isShowing {
                    self.overlayController.dismiss()
                }
            }

            if settings.obsWebSocketEnabled {
                obsClient.connect(
                    host: settings.obsHost,
                    port: settings.obsPort,
                    password: settings.obsPassword
                )
            } else {
                obsClient.disconnect()
            }
        }
    }

    func setTextFromDirector(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Director mode is single page
        pages = [trimmed]
        currentPageIndex = 0
        readPages.removeAll()
        activeScriptID = nil
        activeAdHocText = trimmed
        activeScriptTitle = "Director Script"

        // Force word tracking mode for director without losing the original user preference
        // if multiple director scripts arrive back-to-back.
        if savedDirectorListeningMode == nil {
            savedDirectorListeningMode = NotchSettings.shared.listeningMode
        }
        NotchSettings.shared.listeningMode = .wordTracking

        directorIsReading = true
        isPrompterActive = true

        overlayController.show(
            text: trimmed,
            hasNextPage: false,
            targetWPM: activeTargetWPM,
            scriptTitle: "Director Script",
            bypassPreRoll: true
        ) { [weak self] in
            guard let self else { return }
            self.isPrompterActive = false
            self.directorIsReading = false
            self.directorServer.hideContent()
            self.externalDisplayController.dismiss()
            self.browserServer.hideContent()
            self.restoreDirectorListeningModeIfNeeded()
        }

        // Feed director server with speech recognizer
        let words = splitTextIntoWords(trimmed)
        let totalCharCount = words.joined(separator: " ").count
        directorServer.showContent(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            overlayContent: overlayController.overlayContent
        )

        // Also show on external display & browser if configured
        let paragraphBreaks = paragraphBreakWordIndices(in: trimmed)
        externalDisplayController.show(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            hasNextPage: false,
            preRollSource: overlayController.overlayContent
        )
        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: false,
                overlayContent: overlayController.overlayContent
            )
        }
    }

    func updateTextFromDirector(_ text: String, readCharCount: Int) {
        guard directorIsReading else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        pages = [trimmed]
        activeAdHocText = trimmed

        let words = splitTextIntoWords(trimmed)
        let totalCharCount = words.joined(separator: " ").count

        // Preserve only the prefix that was both recognized by the Mac and
        // locked in the director's edit snapshot. Recognition can advance
        // while an update is in flight, so trusting either count alone could
        // make newly read text unexpectedly editable or overwriteable.
        let recognizedCharCount = overlayController.speechRecognizer.recognizedCharCount
        let preservedCharCount = min(
            totalCharCount,
            min(recognizedCharCount, max(0, readCharCount))
        )

        // Update overlay content without resetting speech progress
        overlayController.overlayContent.words = words
        overlayController.overlayContent.promptScript = PromptScript(trimmed)
        overlayController.overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: trimmed)
        overlayController.overlayContent.totalCharCount = totalCharCount
        overlayController.overlayContent.hasNextPage = false
        overlayController.updatePendingTakeText(trimmed)

        // Update the speech recognizer with new full text once active take has begun
        if !overlayController.overlayContent.isPreRollActive {
            overlayController.speechRecognizer.updateText(trimmed, preservingCharCount: preservedCharCount)
        }

        // Update director server
        directorServer.updateContent(words: words, totalCharCount: totalCharCount)

        // Update external display & browser
        externalDisplayController.overlayContent.words = words
        externalDisplayController.overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: trimmed)
        externalDisplayController.overlayContent.totalCharCount = totalCharCount
        if browserServer.isRunning {
            browserServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: false
            )
        }
    }

    func stopDirectorReading() {
        guard directorIsReading else { return }
        overlayController.dismiss()
        directorIsReading = false
        isPrompterActive = false
        restoreDirectorListeningModeIfNeeded()
    }

    func updateKeepAwakeActivity(enabled: Bool) {
        overlayController.updateKeepAwakeActivity(enabled: enabled)
    }

    // macOS Services handler
    @objc func readInDante(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pboard.string(forType: .string) else {
            error.pointee = "No text found on pasteboard" as NSString
            return
        }
        activeScriptID = nil
        activeAdHocText = text
        activeScriptTitle = "Quick Read"
        readText(text)
    }

    func recordLastTake(_ record: TakeTranscriptRecord) {
        DispatchQueue.main.async { [weak self] in
            self?.lastTakeRecord = record
        }
    }

    func exportLastTake(format: TakeExportFormat, record overrideRecord: TakeTranscriptRecord? = nil) {
        guard let record = overrideRecord ?? lastTakeRecord else { return }
        let content = format.render(record: record)
        let panel = NSSavePanel()
        panel.title = "Export \(format.label)"
        panel.nameFieldStringValue = format.suggestedFilename(baseTitle: record.scriptTitle)
        if let utType = UTType(filenameExtension: format.fileExtension) {
            panel.allowedContentTypes = [utType]
        } else {
            panel.allowedContentTypes = [.plainText]
        }
        panel.canCreateDirectories = true
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            try? content.write(to: url, atomically: true, encoding: .utf8)
        }
    }

    // URL scheme handler: dante://read?text=Hello%20World
    func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == DanteAppLinks.urlScheme else { return }

        if url.host == "read" || url.path == "/read" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let textParam = components.queryItems?.first(where: { $0.name == "text" })?.value {
                activeScriptID = nil
                activeAdHocText = textParam
                activeScriptTitle = "Quick Read"
                readText(textParam)
            }
        }
    }
}

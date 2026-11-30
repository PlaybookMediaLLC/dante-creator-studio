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
    var launchedExternally = false
    @Published var directorIsReading = false

    @Published var pages: [String] = [""]
    @Published var pageTitles: [String] = []
    @Published var currentPageIndex: Int = 0
    @Published var readPages: Set<Int> = []
    @Published var lastTakeRecord: TakeTranscriptRecord? = nil
    var activeTargetWPM: Int = ScriptMetrics.defaultWPM
    var activeScriptTitle: String = "Untitled Script"
    /// Hooked by `ContentView` so `⌘O`, Finder "Open With", and drag-and-drop all share one unified import pipeline.
    var onRequestImportURLs: (([URL]) -> Void)?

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

    func titleForPage(at index: Int) -> String? {
        guard index >= 0, index < pageTitles.count else { return nil }
        let trimmed = pageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func readText(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        launchedExternally = true
        hideMainWindow()

        // Populate pageTitles/currentPageIndex BEFORE show() so Page 1's chapter title is ready at TakeTimelineRecorder.markStart
        updatePageInfo()

        overlayController.show(text: trimmed, hasNextPage: hasNextPage, targetWPM: activeTargetWPM) { [weak self] in
            self?.externalDisplayController.dismiss()
            self?.browserServer.hideContent()
            if self?.directorServer.isRunning == true {
                self?.directorServer.hideContent()
            }
            self?.onOverlayDismissed?()
        }
        updatePageInfo()

        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = promptScript.characterCount
        let paragraphBreaks = overlayController.overlayContent.paragraphBreakBeforeWordIndices
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }

        externalDisplayController.show(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            hasNextPage: hasNextPage,
            promptScript: promptScript
        )

        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: hasNextPage,
                emphasizedWordIndices: emphasizedIndices
            )
        }
        if directorServer.isRunning {
            directorServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                overlayContent: overlayController.overlayContent,
                rawText: trimmed
            )
        }
    }

    func readCurrentPage() {
        let trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        readPages.insert(currentPageIndex)
        readText(trimmed)
    }

    func advanceToNextPage() {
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

        // Update page index & titles before switching content so chapter marker & retake guards see the new page
        updatePageInfo()
        overlayController.updateContent(text: trimmed, hasNextPage: hasNextPage)

        // Also update external display content in-place
        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = promptScript.characterCount
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }

        externalDisplayController.overlayContent.applyScriptText(trimmed, hasNextPage: hasNextPage)

        if browserServer.isRunning {
            browserServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: hasNextPage,
                emphasizedWordIndices: emphasizedIndices
            )
        }
        if directorServer.isRunning {
            directorServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                rawText: trimmed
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
        let pagePreviews = pages.enumerated().map { (_, text) in
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty { return "" }
            let preview = String(trimmed.prefix(40))
            return preview + (trimmed.count > 40 ? "…" : "")
        }
        for content in [overlayController.overlayContent, externalDisplayController.overlayContent] {
            content.pageCount = pages.count
            content.currentPageIndex = currentPageIndex
            content.pagePreviews = pagePreviews
            content.pageTitles = pageTitles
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
        if currentFileURL != nil {
            guard confirmDiscardIfNeeded() else { return }
        }

        let panel = NSOpenPanel()
        var allowedTypes: [UTType] = [
            UTType(filenameExtension: DanteAppLinks.fileExtension) ?? .json
        ]
        for type in ScriptImportFormat.allowedContentTypes where !allowedTypes.contains(type) {
            allowedTypes.append(type)
        }
        panel.allowedContentTypes = allowedTypes
        panel.treatsFilePackagesAsDirectories = false
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.directoryURL = currentFileURL?.deletingLastPathComponent()
            ?? lastDocumentDirectoryURL

        panel.begin { [weak self] response in
            guard response == .OK, let self else { return }
            let urls = panel.urls
            guard !urls.isEmpty else { return }
            if urls.count == 1, urls[0].pathExtension.lowercased() == DanteAppLinks.fileExtension {
                self.openFileAtURL(urls[0])
            } else {
                self.requestImport(urls: urls)
            }
        }
    }

    func requestImport(urls: [URL]) {
        let supported = urls.filter {
            $0.pathExtension.lowercased() == DanteAppLinks.fileExtension || ScriptImportFormat.isSupported(url: $0)
        }
        guard !supported.isEmpty else { return }
        if let onRequestImportURLs {
            onRequestImportURLs(supported)
        } else if let first = supported.first {
            if first.pathExtension.lowercased() == DanteAppLinks.fileExtension {
                openFileAtURL(first)
            } else {
                importPresentation(from: first)
            }
        }
    }

    func importPresentation(from url: URL) {
        let options = NotchSettings.shared.defaultImportOptions
        Task {
            do {
                let doc = try await Task.detached(priority: .userInitiated) {
                    try await ScriptImporter.importDocument(from: url, options: options)
                }.value
                await MainActor.run { [weak self] in
                    guard let self else { return }
                    let created = ScriptLibraryStore.shared.createScript(
                        title: doc.title,
                        pages: doc.pages,
                        presetID: doc.suggestedPresetID,
                        pageTitles: doc.pageTitles
                    )
                    self.pages = created.pages
                    self.pageTitles = created.pageTitles
                    self.savedPages = created.pages
                    self.currentPageIndex = 0
                    self.readPages.removeAll()
                    self.currentFileURL = nil
                    self.activeScriptTitle = created.displayTitle
                    self.activeTargetWPM = created.targetWPM
                    self.rememberDocumentURL(url)
                }
            } catch {
                await MainActor.run {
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
        guard currentFileURL != nil, hasUnsavedChanges else { return true }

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
            pageTitles = []
            savedPages = loadedPages
            currentPageIndex = 0
            readPages.removeAll()
            currentFileURL = url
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

    // MARK: - Director Server

    func updateDirectorServer() {
        if NotchSettings.shared.directorModeEnabled {
            if !directorServer.isRunning {
                directorServer.start()
                wireDirectorCallbacks()
            }
        } else {
            directorServer.stop()
            if directorIsReading {
                overlayController.dismiss()
                directorIsReading = false
            }
        }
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
    }

    // MARK: - OBS Studio WebSocket v5

    func updateOBSConnection() {
        let settings = NotchSettings.shared
        MainActor.assumeIsolated {
            obsClient.onRecordingStarted = { [weak self] in
                guard let self, NotchSettings.shared.obsAutoStartTeleprompter else { return }
                if !self.overlayController.isShowing {
                    self.readCurrentPage()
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

        // Force word tracking mode for director
        let savedMode = NotchSettings.shared.listeningMode
        NotchSettings.shared.listeningMode = .wordTracking

        directorIsReading = true

        overlayController.show(text: trimmed, hasNextPage: false, targetWPM: activeTargetWPM) { [weak self] in
            self?.directorIsReading = false
            self?.directorServer.hideContent()
            self?.externalDisplayController.dismiss()
            self?.browserServer.hideContent()
            // Restore listening mode
            NotchSettings.shared.listeningMode = savedMode
        }

        // Feed director server with speech recognizer & rawText
        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = promptScript.characterCount
        let paragraphBreaks = overlayController.overlayContent.paragraphBreakBeforeWordIndices
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }

        directorServer.showContent(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            overlayContent: overlayController.overlayContent,
            rawText: trimmed
        )

        // Also show on external display & browser if configured
        externalDisplayController.show(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            hasNextPage: false,
            promptScript: promptScript
        )
        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: false,
                emphasizedWordIndices: emphasizedIndices
            )
        }
    }

    func updateTextFromDirector(_ text: String, readCharCount: Int) {
        guard directorIsReading else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        pages = [trimmed]

        // Update overlay content without resetting speech progress or sessionRevision
        overlayController.overlayContent.applyScriptText(trimmed, hasNextPage: false)
        externalDisplayController.overlayContent.applyScriptText(trimmed, hasNextPage: false)

        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = promptScript.characterCount
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }

        // Normalize identically to Web Director JS before converting incoming UTF-16 raw offset to plain prompt offset
        let normalizedRaw = DirectorServer.normalizeDirectorRawText(trimmed)
        let parsed = PromptMarkupParser.parse(normalizedRaw)
        let plainReadOffset = parsed.plainCharOffset(forUTF16RawOffset: max(0, readCharCount))

        let recognizedCharCount = overlayController.speechRecognizer.recognizedCharCount
        let preservedCharCount = min(
            totalCharCount,
            min(recognizedCharCount, max(0, plainReadOffset))
        )

        // Update the speech recognizer with new full text but keep char count
        overlayController.speechRecognizer.updateText(trimmed, preservingCharCount: preservedCharCount)

        // Update director server
        directorServer.updateContent(words: words, totalCharCount: totalCharCount, rawText: trimmed)

        if browserServer.isRunning {
            browserServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: false,
                emphasizedWordIndices: emphasizedIndices
            )
        }
    }

    func stopDirectorReading() {
        guard directorIsReading else { return }
        overlayController.dismiss()
        directorIsReading = false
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

    /// Exports chapter markers directly from the active script (estimated timestamps via target WPM).
    func exportScriptChapters(for script: DanteScript, format: TakeExportFormat) {
        let estimated = TakeTranscriptRecord.estimatedRecord(from: script)
        exportLastTake(format: format, record: estimated)
    }

    // URL scheme handler: dante://read?text=Hello%20World
    func handleURL(_ url: URL) {
        guard url.scheme?.lowercased() == DanteAppLinks.urlScheme else { return }

        if url.host == "read" || url.path == "/read" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let textParam = components.queryItems?.first(where: { $0.name == "text" })?.value {
                readText(textParam)
            }
        }
    }
}

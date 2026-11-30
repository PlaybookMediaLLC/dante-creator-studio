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

@MainActor
class TextreamService: NSObject, ObservableObject {
    static let shared = TextreamService()
    private static let lastDocumentBookmarkDefaultsKey = "lastDocumentDirectoryBookmark"
    let takeHistoryStore: TakeHistoryStore
    let overlayController: NotchOverlayController
    let externalDisplayController = ExternalDisplayController()
    let browserServer = BrowserServer()
    let directorServer = DirectorServer()
    let obsClient: OBSWebSocketClient
    private(set) var obsSyncCoordinator: OBSSyncCoordinator!
    var onOverlayDismissed: (() -> Void)?
    var canAutoStartPrompterFromOBS: (() -> Bool)?
    var launchedExternally = false
    private var savedListeningModeBeforeDirector: ListeningMode? = nil
    @Published var directorIsReading = false
    @Published private(set) var isPrompterRunning = false

    @Published var pages: [String] = [""]
    @Published var currentPageIndex: Int = 0
    @Published var readPages: Set<Int> = []
    @Published var lastTakeRecord: TakeTranscriptRecord? = nil
    @Published var activeScriptID: UUID? = nil
    var activeTargetWPM: Int = ScriptMetrics.defaultWPM
    var activeScriptTitle: String = "Untitled Script"

    internal init(
        takeHistoryStore: TakeHistoryStore? = nil,
        obsClient: OBSWebSocketClient? = nil
    ) {
        let resolvedStore = takeHistoryStore ?? .shared
        self.takeHistoryStore = resolvedStore
        self.overlayController = NotchOverlayController(takeHistoryStore: resolvedStore)
        self.obsClient = obsClient ?? OBSWebSocketClient()
        super.init()
        configureTakeHistoryCallbacks()
        configureOBSSyncCoordinator()
    }

    private func configureTakeHistoryCallbacks() {
        takeHistoryStore.onDeletedTakeIDs = { [weak self] deletedIDs in
            guard let self, let lastID = self.lastTakeRecord?.id, deletedIDs.contains(lastID) else {
                return
            }
            self.lastTakeRecord = nil
        }
    }

    private func configureOBSSyncCoordinator() {
        let coordinator = OBSSyncCoordinator(
            obsClient: obsClient,
            settings: {
                let s = NotchSettings.shared
                return OBSSyncCoordinator.SettingsSnapshot(
                    obsWebSocketEnabled: s.obsWebSocketEnabled,
                    obsTriggerRecordingOnStart: s.obsTriggerRecordingOnStart,
                    obsStopRecordingOnStop: s.obsStopRecordingOnStop,
                    obsAutoStartTeleprompter: s.obsAutoStartTeleprompter,
                    obsAutoStopTeleprompter: s.obsAutoStopTeleprompter
                )
            },
            canAutoStartPrompter: { [weak self] in
                guard let self else { return false }
                if let hook = self.canAutoStartPrompterFromOBS {
                    return hook()
                }
                return !NotchSettings.shared.directorModeEnabled
                    && !self.directorIsReading
                    && !self.currentPageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            },
            isPrompterActive: { [weak self] in
                self?.overlayController.isActiveSession ?? false
            },
            launchPrompter: { [weak self] anchorTimestamp, obsAnchored, awaitingOBSStart in
                guard let self else { return false }
                return self.launchCurrentPage(
                    anchorTimestamp: anchorTimestamp,
                    obsAnchored: obsAnchored,
                    awaitingOBSStart: awaitingOBSStart
                )
            },
            anchorAndResumeActivePrompter: { [weak self] timestamp in
                guard let self else { return }
                self.overlayController.anchorActiveSessionToOBSStart(at: timestamp)
                self.overlayController.triggerResume()
                self.postAccessibilityAnnouncement("OBS recording started, captions anchored to zero")
            },
            releasePrompter: { [weak self] anchorTimestamp, obsAnchored, warningMessage in
                guard let self else { return }
                self.overlayController.releaseOBSArmingAndStartTracking(
                    anchorTimestamp: anchorTimestamp,
                    obsAnchored: obsAnchored,
                    warningMessage: warningMessage
                )
                if obsAnchored {
                    self.postAccessibilityAnnouncement("OBS recording started, captions anchored to zero")
                } else if let warningMessage, !warningMessage.isEmpty {
                    self.postAccessibilityAnnouncement(warningMessage)
                }
            },
            dismissPrompter: { [weak self] obsOutputFilename in
                self?.overlayController.dismiss(obsOutputFilename: obsOutputFilename)
            },
            attachOBSOutputFilename: { [weak self] filename, takeID in
                guard let self else { return }
                self.takeHistoryStore.attachOBSOutputFilename(filename, to: takeID)
                if let last = self.lastTakeRecord, last.id == takeID {
                    self.lastTakeRecord = last.withOBSOutputFilename(filename)
                }
            },
            recordPendingOBSOutputFilename: { [weak self] filename in
                self?.overlayController.takeSession.recordPendingOBSOutputFilename(filename)
            }
        )
        self.obsSyncCoordinator = coordinator

        obsClient.onRecordingStarting = { [weak coordinator] in
            coordinator?.handleOBSRecordingStarting()
        }
        obsClient.onRecordingStarted = { [weak coordinator] timestamp in
            coordinator?.handleOBSRecordingStarted(at: timestamp)
        }
        obsClient.onRecordingStopped = { [weak coordinator] outputFilename in
            coordinator?.handleOBSRecordingStopped(outputFilename: outputFilename)
        }
        obsClient.onConnectionStateChanged = { [weak coordinator] state in
            coordinator?.handleOBSConnectionStateChanged(state)
        }
    }

    private func postAccessibilityAnnouncement(_ message: String) {
        guard let app = NSApp else { return }
        let userInfo: [NSAccessibility.NotificationUserInfoKey: Any] = [
            .announcement: message,
            .priority: NSAccessibilityPriorityLevel.high.rawValue
        ]
        NSAccessibility.post(
            element: app,
            notification: .announcementRequested,
            userInfo: userInfo
        )
    }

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

    /// Explicit local user Start entry point (Play button / ⌘↩).
    /// Routes through `OBSSyncCoordinator` so two-way OBS recording only triggers on deliberate user Start.
    func startCurrentPageWithOBSSyncIfNeeded() {
        let trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        obsSyncCoordinator.beginPrompterLaunch()
        if case .awaitingOBSStart = obsSyncCoordinator.state {
            postAccessibilityAnnouncement("Starting OBS recording")
        }
    }

    @discardableResult
    private func launchCurrentPage(
        anchorTimestamp: TimeInterval?,
        obsAnchored: Bool,
        awaitingOBSStart: Bool
    ) -> Bool {
        let trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        readPages.insert(currentPageIndex)
        return readText(
            trimmed,
            pageIndex: currentPageIndex,
            scriptIDOverride: nil,
            scriptTitleOverride: nil,
            isExternalLaunch: false,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart
        )
    }

    @discardableResult
    func readText(
        _ text: String,
        pageIndex: Int? = nil,
        scriptIDOverride: UUID?? = nil,
        scriptTitleOverride: String? = nil,
        isExternalLaunch: Bool = true,
        anchorTimestamp: TimeInterval? = nil,
        obsAnchored: Bool = false,
        awaitingOBSStart: Bool = false
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        let effectiveScriptID: UUID? = scriptIDOverride ?? activeScriptID
        let effectiveScriptTitle: String = scriptTitleOverride ?? activeScriptTitle
        let effectivePageIndex = isExternalLaunch ? 0 : (pageIndex ?? currentPageIndex)
        let effectiveHasNextPage = isExternalLaunch ? false : hasNextPage

        launchedExternally = isExternalLaunch
        isPrompterRunning = true
        hideMainWindow()

        overlayController.show(
            text: trimmed,
            pageIndex: effectivePageIndex,
            hasNextPage: effectiveHasNextPage,
            targetWPM: activeTargetWPM,
            scriptID: effectiveScriptID,
            scriptTitle: effectiveScriptTitle,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart,
            onSessionEnding: { [weak self] persistedTakeID in
                self?.obsSyncCoordinator.handlePrompterDismissed(persistedTakeID: persistedTakeID)
            },
            onComplete: { [weak self] in
                guard let self else { return }
                self.isPrompterRunning = false
                self.externalDisplayController.dismiss()
                self.browserServer.hideContent()
                if self.directorServer.isRunning {
                    self.directorServer.hideContent()
                }
                self.onOverlayDismissed?()
            }
        )
        updatePageInfo()

        // Also show on external display if configured (same parsing as overlay)
        let words = splitTextIntoWords(trimmed)
        let totalCharCount = words.joined(separator: " ").count
        let paragraphBreaks = paragraphBreakWordIndices(in: trimmed)
        externalDisplayController.show(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            hasNextPage: effectiveHasNextPage,
            takeSession: overlayController.takeSession
        )

        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: effectiveHasNextPage,
                isHolding: { [weak self] in
                    self?.overlayController.takeSession.isAwaitingOBSStart ?? false
                }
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
        return true
    }

    func readCurrentPage() {
        _ = launchCurrentPage(
            anchorTimestamp: nil,
            obsAnchored: false,
            awaitingOBSStart: false
        )
    }

    func advanceToNextPage() {
        guard !launchedExternally, !directorIsReading, !overlayController.takeSession.isAwaitingOBSStart else { return }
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
        guard !launchedExternally, !directorIsReading, !overlayController.takeSession.isAwaitingOBSStart else { return }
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
        guard !launchedExternally, !directorIsReading, !overlayController.takeSession.isAwaitingOBSStart else { return }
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
        overlayController.updateContent(text: trimmed, pageIndex: index, hasNextPage: hasNextPage)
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
                guard let self,
                      self.overlayController.isActiveSession,
                      !self.overlayController.takeSession.isAwaitingOBSStart else { return }
                let recognizer = self.overlayController.speechRecognizer
                guard !recognizer.isListening, !recognizer.isStarting else { return }
                recognizer.resume()
            }
        }
    }

    func updatePageInfo() {
        if launchedExternally {
            for content in [overlayController.overlayContent, externalDisplayController.overlayContent] {
                content.pageCount = 1
                content.currentPageIndex = 0
                content.pagePreviews = []
            }
            return
        }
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
            activeScriptID = nil
            let fileTitle = url.deletingPathExtension().lastPathComponent
            activeScriptTitle = fileTitle.isEmpty ? "Untitled Script" : fileTitle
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
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                let notes = try PresentationNotesExtractor.extractNotes(from: url)
                await MainActor.run {
                    guard let self else { return }
                    self.pages = notes
                    self.savedPages = notes
                    self.currentPageIndex = 0
                    self.readPages.removeAll()
                    self.currentFileURL = nil
                    self.activeScriptID = nil
                    let fileTitle = url.deletingPathExtension().lastPathComponent
                    self.activeScriptTitle = fileTitle.isEmpty ? "Imported Presentation" : fileTitle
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
            let fileTitle = url.deletingPathExtension().lastPathComponent
            activeScriptTitle = fileTitle.isEmpty ? "Untitled Script" : fileTitle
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

    func setTextFromDirector(_ text: String) {
        // Never allow an incoming Director command to abort an active local / OBS-synced studio take.
        guard !overlayController.isActiveSession || directorIsReading else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        // Force word tracking mode for director without clobbering the user's open script, activeScriptID,
        // or original listeningMode across consecutive Director setText commands.
        if savedListeningModeBeforeDirector == nil {
            savedListeningModeBeforeDirector = NotchSettings.shared.listeningMode
        }
        NotchSettings.shared.listeningMode = .wordTracking

        directorIsReading = true
        isPrompterRunning = true

        overlayController.show(
            text: trimmed,
            pageIndex: 0,
            hasNextPage: false,
            targetWPM: activeTargetWPM,
            scriptID: nil,
            scriptTitle: "Director Session",
            onSessionEnding: { [weak self] persistedTakeID in
                self?.obsSyncCoordinator.handlePrompterDismissed(persistedTakeID: persistedTakeID)
            },
            onComplete: { [weak self] in
                guard let self else { return }
                self.directorIsReading = false
                self.isPrompterRunning = false
                self.directorServer.hideContent()
                self.externalDisplayController.dismiss()
                self.browserServer.hideContent()
                if let savedMode = self.savedListeningModeBeforeDirector {
                    NotchSettings.shared.listeningMode = savedMode
                    self.savedListeningModeBeforeDirector = nil
                }
            }
        )
        for content in [overlayController.overlayContent, externalDisplayController.overlayContent] {
            content.pageCount = 1
            content.currentPageIndex = 0
            content.pagePreviews = []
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
            takeSession: overlayController.takeSession
        )
        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                hasNextPage: false,
                isHolding: { [weak self] in
                    self?.overlayController.takeSession.isAwaitingOBSStart ?? false
                }
            )
        }
    }

    func updateTextFromDirector(_ text: String, readCharCount: Int) {
        guard directorIsReading else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let words = splitTextIntoWords(trimmed)
        let totalCharCount = words.joined(separator: " ").count
        let promptScript = PromptScript(trimmed)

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
        overlayController.overlayContent.promptScript = promptScript
        overlayController.overlayContent.paragraphBreakBeforeWordIndices = paragraphBreakWordIndices(in: trimmed)
        overlayController.overlayContent.totalCharCount = totalCharCount
        overlayController.overlayContent.hasNextPage = false
        overlayController.takeSession.updateLiveScript(promptScript)

        // Update the speech recognizer with new full text but keep char count
        overlayController.speechRecognizer.updateText(trimmed, preservingCharCount: preservedCharCount)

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
    }

    func updateKeepAwakeActivity(enabled: Bool) {
        overlayController.updateKeepAwakeActivity(enabled: enabled)
    }

    // macOS Services handler (external launch: never triggers OBS StartRecord, mutates activeScriptID, or interrupts an active take)
    @objc func readInDante(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard !overlayController.isActiveSession, !directorIsReading else { return }
        guard let text = pboard.string(forType: .string) else {
            error.pointee = "No text found on pasteboard" as NSString
            return
        }
        _ = readText(
            text,
            pageIndex: 0,
            scriptIDOverride: .some(nil),
            scriptTitleOverride: "Quick Read",
            isExternalLaunch: true
        )
    }

    func recordLastTake(_ record: TakeTranscriptRecord) {
        lastTakeRecord = record
    }

    func exportTake(
        _ record: TakeTranscriptRecord,
        format: TakeExportFormat,
        frameRate: Int? = nil,
        suggestedBaseTitle: String? = nil,
        takeNumber: Int? = nil
    ) {
        let normalizedFPS = TakeExportFormat.normalizedFrameRate(
            frameRate ?? NotchSettings.shared.takeExportFrameRate
        )
        let resolvedTitle: String
        if let suggestedBaseTitle, !suggestedBaseTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = suggestedBaseTitle
        } else {
            resolvedTitle = record.scriptTitle
        }
        let exportRecord = record.withScriptTitle(resolvedTitle)
        let content = format.render(record: exportRecord, frameRate: normalizedFPS)
        let suggestedName = format.suggestedFilename(
            baseTitle: resolvedTitle,
            takeNumber: takeNumber
        )

        let presentSavePanel: () -> Void = { [weak self] in
            guard let self else { return }
            let panel = NSSavePanel()
            panel.title = "Export \(format.label)"
            panel.nameFieldStringValue = suggestedName
            if let utType = UTType(filenameExtension: format.fileExtension) {
                panel.allowedContentTypes = [utType]
            } else {
                panel.allowedContentTypes = [.plainText]
            }
            panel.canCreateDirectories = true
            panel.directoryURL = self.lastDocumentDirectoryURL

            let handleSaveResponse: (NSApplication.ModalResponse) -> Void = { [weak self] response in
                guard response == .OK, let url = panel.url else { return }
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    try content.write(to: url, atomically: true, encoding: .utf8)
                    self?.rememberDocumentURL(url)
                } catch {
                    let alert = NSAlert()
                    alert.messageText = "Failed to export \(format.label)"
                    alert.informativeText = error.localizedDescription
                    alert.alertStyle = .warning
                    alert.runModal()
                }
            }

            NSApp.activate(ignoringOtherApps: true)
            if let hostWindow = NSApp.windows.first(where: { !($0 is NSPanel) && $0.isVisible }) {
                panel.beginSheetModal(for: hostWindow, completionHandler: handleSaveResponse)
            } else {
                panel.begin(completionHandler: handleSaveResponse)
            }
        }

        // Dismiss any `.screenSaver`-level overlay before presenting NSSavePanel so it is never buried.
        let needsDismiss = overlayController.isShowing || externalDisplayController.isShowing
        if needsDismiss {
            if overlayController.isShowing {
                overlayController.dismiss()
            }
            if externalDisplayController.isShowing {
                externalDisplayController.dismiss()
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.45, execute: presentSavePanel)
        } else {
            presentSavePanel()
        }
    }

    func exportLastTake(format: TakeExportFormat, record overrideRecord: TakeTranscriptRecord? = nil) {
        guard let record = overrideRecord ?? lastTakeRecord ?? takeHistoryStore.latestExportableRecord() else {
            return
        }
        let takeNumber = takeHistoryStore.takeNumber(for: record.id)
        exportTake(record, format: format, takeNumber: takeNumber)
    }

    // URL scheme handler: dante://read?text=Hello%20World (never triggers OBS StartRecord, mutates activeScriptID, or interrupts an active take)
    @discardableResult
    func handleURL(_ url: URL) -> Bool {
        guard url.scheme?.lowercased() == DanteAppLinks.urlScheme else { return false }
        guard !overlayController.isActiveSession, !directorIsReading else { return false }

        if url.host == "read" || url.path == "/read" {
            if let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
               let textParam = components.queryItems?.first(where: { $0.name == "text" })?.value {
                return readText(
                    textParam,
                    pageIndex: 0,
                    scriptIDOverride: .some(nil),
                    scriptTitleOverride: "Quick Read",
                    isExternalLaunch: true
                )
            }
        }
        return false
    }
}

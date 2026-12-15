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
    var onBeforeRemoteScriptLaunch: (() -> Void)?
    var launchedExternally = false
    @Published var directorIsReading = false
    @Published private(set) var isPrompterActive = false {
        didSet {
            #if !APP_STORE
            if oldValue && !isPrompterActive {
                Task { @MainActor in
                    AppUpdateController.shared.checkForUpdatesInBackgroundIfNeeded()
                }
            }
            #endif
        }
    }
    @Published private(set) var directorPairingCode: String = ""
    @Published private(set) var isDirectorBridgeRunning: Bool = false
    @Published private(set) var directorBindError: String? = nil
    @Published private(set) var isDirectorLocalNetworkDenied: Bool = false

    @Published var pages: [String] = [""]
    @Published var pageTitles: [String] = []
    @Published var hookVariants: [String] = []
    @Published var activeHookVariantIndex: Int = 0
    @Published var filmAllHookVariants: Bool = false
    @Published var currentPageIndex: Int = 0
    @Published var readPages: Set<Int> = []
    @Published var lastTakeRecord: TakeTranscriptRecord? = nil
    @Published var activeScriptID: UUID? = nil
    private(set) var activeSessionPlan: HookVariantSessionPlan? = nil
    private(set) var currentStageIndex: Int = 0
    var activeTargetWPM: Int = ScriptMetrics.defaultWPM
    var activeScriptTitle: String = "Untitled Script"
    /// Per-script speech locale override for the active library script (`#43`).
    /// Never mutates `NotchSettings.shared.speechLocale`; ignored for external files, ad-hoc launches, and Director Mode.
    var activeScriptLocaleIdentifier: String? = nil

    /// Atomically binds (or clears) active library script metadata on `TextreamService`.
    func applyActiveLibraryScript(_ script: DanteScript?) {
        if let script {
            activeScriptID = script.id
            activeTargetWPM = script.targetWPM
            activeScriptTitle = script.displayTitle
            activeScriptLocaleIdentifier = script.localeIdentifier
        } else {
            activeScriptID = nil
            activeScriptLocaleIdentifier = nil
        }
    }

    /// Effective speech recognition locale for the current session: uses the active library variant's
    /// `localeIdentifier` only for library-backed sessions, falling back to `NotchSettings.shared.speechLocale`
    /// for external `.dante` files, ad-hoc `dante://` / Services launches, and Director Mode (`#43`).
    var effectiveSpeechLocaleIdentifier: String {
        let isLibrarySession = activeScriptID != nil
            && currentFileURL == nil
            && activeAdHocText == nil
            && !launchedExternally
            && !directorIsReading
        return LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: isLibrarySession ? activeScriptLocaleIdentifier : nil,
            globalSpeechLocale: NotchSettings.shared.speechLocale
        )
    }
    /// Hooked by `ContentView` so `⌘O`, Finder "Open With", and drag-and-drop all share one unified import pipeline.
    var onRequestImportURLs: (([URL]) -> Void)?
    private var activeAdHocText: String? = nil
    private var isApplyingStagedDirectorEdit: Bool = false
    private var savedDirectorListeningMode: ListeningMode? = nil
    private var savedDirectorDisplayMode: PrompterDisplayMode? = nil

    var activeHookText: String? {
        guard currentFileURL == nil, !hookVariants.isEmpty else { return nil }
        let idx = DanteScript.clampedHookVariantIndex(activeHookVariantIndex, count: hookVariants.count)
        let text = hookVariants[idx]
        return text.contains(where: { !$0.isWhitespace }) ? text : nil
    }

    var nonEmptyHookVariantCount: Int {
        guard currentFileURL == nil else { return 0 }
        return hookVariants.prefix(DanteScript.maxHookVariantsCount).reduce(0) { acc, hook in
            acc + (hook.contains(where: { !$0.isWhitespace }) ? 1 : 0)
        }
    }

    var hasPlayableContent: Bool {
        HookVariantSessionPlan.hasPlayableContent(
            hookVariants: currentFileURL == nil ? hookVariants : [],
            pages: pages
        )
    }

    func clearActiveHookSessionPlan() {
        activeSessionPlan = nil
        currentStageIndex = 0
    }

    var isDirectorReading: Bool { directorIsReading }

    var canEditCurrentLineInline: Bool {
        isPrompterActive
            && overlayController.isActiveSession
            && !directorIsReading
            && !overlayController.takeSession.isAwaitingOBSStart
            && !overlayController.overlayContent.isPreRollActive
            && !overlayController.overlayContent.isInlineEditing
    }

    func requestInlineEditFromMenu() {
        guard canEditCurrentLineInline else { return }
        overlayController.beginInlineEdit()
    }

    func refreshPronunciationHintsForActiveSession() {
        guard isPrompterActive else { return }
        overlayController.refreshPronunciationForActiveSession()
        externalDisplayController.overlayContent.copyPronunciationHints(from: overlayController.overlayContent)
    }

    private let transcriptDictionaryProvider: () -> PronunciationDictionary
    private let transcriptScriptLocaleProvider: (UUID) -> String?
    private let transcriptGlobalLocaleProvider: () -> String

    internal init(
        takeHistoryStore: TakeHistoryStore? = nil,
        obsClient: OBSWebSocketClient? = nil,
        transcriptDictionaryProvider: (() -> PronunciationDictionary)? = nil,
        transcriptScriptLocaleProvider: ((UUID) -> String?)? = nil,
        transcriptGlobalLocaleProvider: (() -> String)? = nil
    ) {
        let resolvedStore = takeHistoryStore ?? .shared
        self.takeHistoryStore = resolvedStore
        self.overlayController = NotchOverlayController(takeHistoryStore: resolvedStore)
        self.obsClient = obsClient ?? OBSWebSocketClient()
        self.transcriptDictionaryProvider = transcriptDictionaryProvider ?? {
            ScriptLibraryStore.shared.pronunciationDictionary
        }
        self.transcriptScriptLocaleProvider = transcriptScriptLocaleProvider ?? { id in
            ScriptLibraryStore.shared.scripts.first(where: { $0.id == id && !$0.isDeleted })?.localeIdentifier
        }
        self.transcriptGlobalLocaleProvider = transcriptGlobalLocaleProvider ?? {
            NotchSettings.shared.speechLocale
        }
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
                    && self.hasPlayableContent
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

    func titleForPage(at index: Int) -> String? {
        guard index >= 0, index < pageTitles.count else { return nil }
        let trimmed = pageTitles[index].trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    func firstNonEmptyPageIndex(in sourcePages: [String], preferred: Int? = nil) -> Int? {
        if let preferred,
           sourcePages.indices.contains(preferred),
           !sourcePages[preferred].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return preferred
        }
        return sourcePages.firstIndex { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// Explicit local user Start entry point (Play button / ⌘↩).
    private var pendingAllowScreenShareOverride: Bool = false

    /// Routes through `OBSSyncCoordinator` so two-way OBS recording only triggers on deliberate user Start.
    func startCurrentPageWithOBSSyncIfNeeded(allowScreenShareOverride: Bool = false) {
        guard hasPlayableContent else { return }
        pendingAllowScreenShareOverride = allowScreenShareOverride
        ScriptLibraryStore.shared.flushPendingDiskSave()
        activeAdHocText = nil
        obsSyncCoordinator.beginPrompterLaunch()
        if case .awaitingOBSStart = obsSyncCoordinator.state {
            postAccessibilityAnnouncement("Starting OBS recording")
        }
    }

    private func buildSessionPlanForLaunch(initialBodyPageIndex: Int) -> HookVariantSessionPlan {
        let effectiveHooks = currentFileURL == nil ? hookVariants : []
        let shouldFilmAll = currentFileURL == nil && filmAllHookVariants && nonEmptyHookVariantCount >= 2
        return HookVariantSessionPlan.build(
            hookVariants: effectiveHooks,
            activeHookVariantIndex: activeHookVariantIndex,
            pages: pages,
            pageTitles: pageTitles,
            filmAllHookVariants: shouldFilmAll,
            initialBodyPageIndex: initialBodyPageIndex
        )
    }

    @discardableResult
    private func launchCurrentPage(
        anchorTimestamp: TimeInterval?,
        obsAnchored: Bool,
        awaitingOBSStart: Bool,
        bypassPreRoll: Bool = false
    ) -> Bool {
        let plan = buildSessionPlanForLaunch(initialBodyPageIndex: currentPageIndex)
        guard !plan.isEmpty else {
            pendingAllowScreenShareOverride = false
            return false
        }

        activeAdHocText = nil
        let effectiveBypassPreRoll = bypassPreRoll || obsAnchored || awaitingOBSStart

        if plan.hasHooks, let firstStage = plan.stage(at: 0) {
            let trimmed = firstStage.resolveText(hookVariants: hookVariants, pages: pages)
            guard !trimmed.isEmpty else {
                pendingAllowScreenShareOverride = false
                return false
            }
            activeSessionPlan = plan
            currentStageIndex = 0
            launchedExternally = false
            hideMainWindow()

            presentPrompterOverlay(
                trimmedText: trimmed,
                pageIndex: currentPageIndex,
                chapterTitleOverride: firstStage.markerLabel,
                hasNextPage: plan.hasNextStage(after: 0),
                targetWPM: activeTargetWPM,
                scriptID: activeScriptID,
                scriptTitle: activeScriptTitle,
                anchorTimestamp: anchorTimestamp,
                obsAnchored: obsAnchored,
                awaitingOBSStart: awaitingOBSStart,
                invokeLocalDismissHandler: true,
                bypassPreRoll: effectiveBypassPreRoll,
                timelineStageIndex: firstStage.timelineSlot,
                initialMarkerKind: firstStage.markerKind,
                hookStageBadge: firstStage.badgeLabel,
                hookStageCompactBadge: firstStage.compactBadgeLabel,
                hookStageAccessibilityBadge: firstStage.accessibilityBadgeLabel,
                isHookStageAutoAdvance: plan.shouldAutoAdvanceAfterHook(at: 0)
            )
            return true
        }

        clearActiveHookSessionPlan()
        if currentPageText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
           let firstNonEmpty = firstNonEmptyPageIndex(in: pages) {
            currentPageIndex = firstNonEmpty
        }
        let trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            pendingAllowScreenShareOverride = false
            return false
        }
        readPages.insert(currentPageIndex)
        return readText(
            trimmed,
            pageIndex: currentPageIndex,
            scriptIDOverride: nil,
            scriptTitleOverride: nil,
            isExternalLaunch: false,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart,
            bypassPreRoll: effectiveBypassPreRoll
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
        awaitingOBSStart: Bool = false,
        bypassPreRoll: Bool = false
    ) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }

        if isExternalLaunch {
            clearActiveHookSessionPlan()
        }

        let effectiveScriptID: UUID? = scriptIDOverride ?? activeScriptID
        let effectiveScriptTitle: String = scriptTitleOverride ?? activeScriptTitle
        let effectivePageIndex = isExternalLaunch ? 0 : (pageIndex ?? currentPageIndex)
        let effectiveHasNextPage = isExternalLaunch ? false : hasNextPage

        launchedExternally = isExternalLaunch
        hideMainWindow()

        presentPrompterOverlay(
            trimmedText: trimmed,
            pageIndex: effectivePageIndex,
            hasNextPage: effectiveHasNextPage,
            targetWPM: activeTargetWPM,
            scriptID: effectiveScriptID,
            scriptTitle: effectiveScriptTitle,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart,
            invokeLocalDismissHandler: true,
            bypassPreRoll: bypassPreRoll,
            speechLocaleIdentifier: isExternalLaunch ? nil : (currentFileURL == nil && activeAdHocText == nil && effectiveScriptID != nil ? activeScriptLocaleIdentifier : nil)
        )
        return true
    }

    private func presentPrompterOverlay(
        trimmedText: String,
        pageIndex: Int = 0,
        chapterTitleOverride: String? = nil,
        hasNextPage: Bool,
        targetWPM: Int,
        scriptID: UUID? = nil,
        scriptTitle: String,
        anchorTimestamp: TimeInterval? = nil,
        obsAnchored: Bool = false,
        awaitingOBSStart: Bool = false,
        invokeLocalDismissHandler: Bool,
        bypassPreRoll: Bool = false,
        speechLocaleIdentifier: String? = nil,
        timelineStageIndex: Int? = nil,
        initialMarkerKind: TakeMarkerKind = .chapter,
        hookStageBadge: String? = nil,
        hookStageCompactBadge: String? = nil,
        hookStageAccessibilityBadge: String? = nil,
        isHookStageAutoAdvance: Bool = false
    ) {
        DictationManager.stopAllActive()
        onBeforeRemoteScriptLaunch?()
        isPrompterActive = true
        let isAdHocOrExternal = launchedExternally || activeAdHocText != nil
        let isNonLibrarySession = isAdHocOrExternal || currentFileURL != nil || directorIsReading
        let resolvedSessionLocale: String? = isNonLibrarySession
            ? nil
            : (speechLocaleIdentifier ?? (scriptID != nil ? activeScriptLocaleIdentifier : nil))
        let allowScreenShareForThisTake = pendingAllowScreenShareOverride
        pendingAllowScreenShareOverride = false
        // Populate or clear page metadata BEFORE show() so overlay chrome matches the launched session.
        updatePageInfo()
        overlayController.show(
            text: trimmedText,
            pageIndex: isAdHocOrExternal ? 0 : pageIndex,
            chapterTitle: isAdHocOrExternal ? nil : (chapterTitleOverride ?? titleForPage(at: pageIndex)),
            hasNextPage: isAdHocOrExternal ? false : hasNextPage,
            targetWPM: targetWPM,
            scriptID: scriptID,
            scriptTitle: scriptTitle,
            anchorTimestamp: anchorTimestamp,
            obsAnchored: obsAnchored,
            awaitingOBSStart: awaitingOBSStart,
            bypassPreRoll: bypassPreRoll,
            speechLocaleIdentifier: resolvedSessionLocale,
            onSessionEnding: { [weak self] persistedTakeID in
                self?.obsSyncCoordinator.handlePrompterDismissed(persistedTakeID: persistedTakeID)
            },
            onComplete: { [weak self] in
                guard let self else { return }
                self.isPrompterActive = false
                self.pendingAllowScreenShareOverride = false
                self.clearActiveHookSessionPlan()
                self.readPages.removeAll()
                self.externalDisplayController.dismiss()
                self.browserServer.hideContent()
                if self.directorServer.isRunning {
                    self.directorServer.hideContent()
                }
                if invokeLocalDismissHandler {
                    self.onOverlayDismissed?()
                }
                if NSApp.activationPolicy() == .regular {
                    self.launchedExternally = false
                } else {
                    #if !BENCHMARK
                    if let appDelegate = AppDelegate.shared,
                       appDelegate.allowsHeadlessAccessoryTermination {
                        DispatchQueue.main.async {
                            let hasVisibleMainWindow = appDelegate.resolveMainStudioWindow()?.isVisible
                                ?? NSApp.windows.contains { AppWindowLifecyclePolicy.isMainStudioWindowCandidate($0) && $0.isVisible }
                            if !self.isPrompterActive,
                               AppWindowLifecyclePolicy.shouldTerminateAfterPrompterComplete(
                                   activationPolicy: NSApp.activationPolicy(),
                                   launchedExternally: self.launchedExternally,
                                   hasVisibleMainWindow: hasVisibleMainWindow
                               ) {
                                NSApp.terminate(nil)
                            }
                        }
                    }
                    #endif
                }
            },
            timelineStageIndex: isAdHocOrExternal ? 0 : timelineStageIndex,
            initialMarkerKind: isAdHocOrExternal ? .chapter : initialMarkerKind,
            hookStageBadge: isAdHocOrExternal ? nil : hookStageBadge,
            hookStageCompactBadge: isAdHocOrExternal ? nil : hookStageCompactBadge,
            hookStageAccessibilityBadge: isAdHocOrExternal ? nil : hookStageAccessibilityBadge,
            isHookStageAutoAdvance: isAdHocOrExternal ? false : isHookStageAutoAdvance,
            allowScreenShareOverride: allowScreenShareForThisTake
        )
        updatePageInfo()

        // Mirror exact display words/counts from overlayContent (including Talking Points spoken script)
        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = overlayController.overlayContent.totalCharCount
        let paragraphBreaks = overlayController.overlayContent.paragraphBreakBeforeWordIndices
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }
        externalDisplayController.show(
            speechRecognizer: overlayController.speechRecognizer,
            words: words,
            totalCharCount: totalCharCount,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            hasNextPage: isAdHocOrExternal ? false : hasNextPage,
            promptScript: promptScript,
            takeSession: overlayController.takeSession,
            preRollSource: overlayController.overlayContent
        )
        externalDisplayController.overlayContent.promptScript = overlayController.overlayContent.promptScript

        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                paragraphBreakBeforeWordIndices: paragraphBreaks,
                hasNextPage: isAdHocOrExternal ? false : hasNextPage,
                emphasizedWordIndices: emphasizedIndices,
                overlayContent: overlayController.overlayContent,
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
                overlayContent: overlayController.overlayContent,
                rawText: trimmedText
            )
        }
    }

    private func syncOverlayToMirrorTargets(rawText: String, hasNextPage: Bool, isRestart: Bool = false) {
        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = overlayController.overlayContent.totalCharCount
        let paragraphBreaks = overlayController.overlayContent.paragraphBreakBeforeWordIndices
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }

        externalDisplayController.overlayContent.words = words
        externalDisplayController.overlayContent.promptScript = promptScript
        externalDisplayController.overlayContent.paragraphBreakBeforeWordIndices = paragraphBreaks
        externalDisplayController.overlayContent.totalCharCount = totalCharCount
        externalDisplayController.overlayContent.hasNextPage = hasNextPage
        externalDisplayController.overlayContent.contentRevision = OverlayContent.allocateContentRevision()
        if isRestart {
            externalDisplayController.overlayContent.takeRestartRevision &+= 1
        } else {
            externalDisplayController.overlayContent.contentResetRevision &+= 1
        }
        externalDisplayController.overlayContent.copyPronunciationHints(from: overlayController.overlayContent)

        if browserServer.isRunning {
            if isRestart {
                browserServer.showContent(
                    speechRecognizer: overlayController.speechRecognizer,
                    words: words,
                    totalCharCount: totalCharCount,
                    paragraphBreakBeforeWordIndices: paragraphBreaks,
                    hasNextPage: hasNextPage,
                    emphasizedWordIndices: emphasizedIndices,
                    overlayContent: overlayController.overlayContent,
                    isHolding: { [weak self] in
                        self?.overlayController.takeSession.isAwaitingOBSStart ?? false
                    }
                )
            } else {
                browserServer.updateContent(
                    words: words,
                    totalCharCount: totalCharCount,
                    paragraphBreakBeforeWordIndices: paragraphBreaks,
                    hasNextPage: hasNextPage,
                    emphasizedWordIndices: emphasizedIndices
                )
            }
        }
        if directorServer.isRunning {
            directorServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                rawText: rawText
            )
        }
    }

    func handleDisplayModeDidChange(_ newMode: PrompterDisplayMode) {
        guard !directorIsReading, overlayController.isActiveSession else { return }
        overlayController.applyDisplayModeChange(newMode)

        let words = overlayController.overlayContent.words
        let totalCharCount = overlayController.overlayContent.totalCharCount
        let paragraphBreaks = overlayController.overlayContent.paragraphBreakBeforeWordIndices
        let promptScript = overlayController.overlayContent.promptScript
        let currentPromptOffset = overlayController.overlayContent.inlineEditTargetCharOffset

        externalDisplayController.applyInlineEdit(
            words: words,
            promptScript: promptScript,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            totalCharCount: totalCharCount,
            talkingPointsDeck: overlayController.overlayContent.talkingPointsDeck,
            targetPromptOffset: currentPromptOffset
        )
        externalDisplayController.overlayContent.copyPronunciationHints(from: overlayController.overlayContent)

        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }
        if browserServer.isRunning {
            let preservedProgress = PromptInlineEditor.displayWordProgress(
                forPromptOffset: currentPromptOffset,
                inDisplayWords: words,
                prompt: promptScript
            )
            browserServer.updateContentPreservingProgress(
                words: words,
                totalCharCount: totalCharCount,
                paragraphBreakBeforeWordIndices: paragraphBreaks,
                hasNextPage: overlayController.overlayContent.hasNextPage,
                wordProgress: preservedProgress,
                emphasizedWordIndices: emphasizedIndices
            )
        }
        if directorServer.isRunning {
            directorServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                rawText: newMode == .teleprompter ? overlayController.overlayContent.rawText : nil
            )
        }
    }

    func persistAndPropagateInlineEdit(
        updatedRawText: String,
        displayWords: [String],
        promptScript: PromptScript,
        paragraphBreakBeforeWordIndices: Set<Int>,
        totalCharCount: Int,
        talkingPointsDeck: TalkingPointsDeck?,
        preservedPromptOffset: Int,
        preservedWordProgress: Double
    ) {
        if launchedExternally || activeAdHocText != nil || directorIsReading {
            activeAdHocText = updatedRawText
        } else if let plan = activeSessionPlan,
                  let target = plan.inlineEditTarget(at: currentStageIndex) {
            switch target {
            case .hookVariant(let variantIndex):
                if hookVariants.indices.contains(variantIndex) {
                    let previousText = hookVariants[variantIndex]
                    hookVariants[variantIndex] = updatedRawText
                    if currentFileURL == nil, let scriptID = activeScriptID {
                        _ = ScriptLibraryStore.shared.updateHookVariant(
                            scriptID: scriptID,
                            at: variantIndex,
                            replacing: previousText,
                            with: updatedRawText
                        )
                    }
                }
            case .bodyPage(let pageIndex):
                if pages.indices.contains(pageIndex) {
                    pages[pageIndex] = updatedRawText
                    if currentFileURL == nil,
                       let scriptID = activeScriptID,
                       ScriptLibraryStore.shared.activeScript?.id == scriptID {
                        ScriptLibraryStore.shared.updateActivePages(pages)
                        savedPages = pages
                    }
                    updatePageInfo()
                }
            }
        } else if pages.indices.contains(currentPageIndex) {
            pages[currentPageIndex] = updatedRawText
            if currentFileURL == nil,
               let scriptID = activeScriptID,
               ScriptLibraryStore.shared.activeScript?.id == scriptID {
                ScriptLibraryStore.shared.updateActivePages(pages)
                savedPages = pages
            }
            updatePageInfo()
        }

        externalDisplayController.applyInlineEdit(
            words: displayWords,
            promptScript: promptScript,
            paragraphBreakBeforeWordIndices: paragraphBreakBeforeWordIndices,
            totalCharCount: totalCharCount,
            talkingPointsDeck: talkingPointsDeck,
            targetPromptOffset: preservedPromptOffset
        )
        externalDisplayController.overlayContent.copyPronunciationHints(from: overlayController.overlayContent)

        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }
        if browserServer.isRunning {
            browserServer.updateContentPreservingProgress(
                words: displayWords,
                totalCharCount: totalCharCount,
                paragraphBreakBeforeWordIndices: paragraphBreakBeforeWordIndices,
                hasNextPage: overlayController.overlayContent.hasNextPage,
                wordProgress: preservedWordProgress,
                emphasizedWordIndices: emphasizedIndices
            )
        }
        if directorServer.isRunning {
            directorServer.updateContent(
                words: displayWords,
                totalCharCount: totalCharCount,
                rawText: updatedRawText
            )
        }
    }

    func readCurrentPage(bypassPreRoll: Bool = false) {
        _ = launchCurrentPage(
            anchorTimestamp: nil,
            obsAnchored: false,
            awaitingOBSStart: false,
            bypassPreRoll: bypassPreRoll
        )
    }

    /// Synchronously advances from a completed hook stage into either the next hook (with a 2s reset cue)
    /// or seamlessly (`0s`) into the Main Body without flashing `doneView`.
    func handleHookStageCompleted() {
        guard !launchedExternally,
              !directorIsReading,
              activeAdHocText == nil,
              !overlayController.takeSession.isAwaitingOBSStart,
              overlayController.isShowing,
              !overlayController.isDismissingSession,
              !overlayController.overlayContent.isInlineEditing,
              let plan = activeSessionPlan,
              let currentStage = plan.stage(at: currentStageIndex),
              currentStage.isHook,
              let nextIndex = plan.nextStageIndex(after: currentStageIndex) else {
            return
        }
        let resetSeconds = currentStage.resetCueSecondsAfter
        let resetNextLabel = resetSeconds > 0 ? plan.nextStageResetCueLabel(after: currentStageIndex) : nil
        transitionToStage(
            index: nextIndex,
            in: plan,
            resetCueSeconds: resetSeconds,
            resetCueNextLabel: resetNextLabel,
            startAtLastCard: false
        )
    }

    func advanceToNextPage() {
        guard !launchedExternally,
              !directorIsReading,
              activeAdHocText == nil,
              !overlayController.takeSession.isAwaitingOBSStart,
              !overlayController.overlayContent.isPreRollActive,
              !overlayController.overlayContent.isInlineEditing else { return }

        if let plan = activeSessionPlan {
            guard let nextStage = plan.nextStageIndex(after: currentStageIndex) else { return }
            transitionToStage(index: nextStage, in: plan, resetCueSeconds: 0, resetCueNextLabel: nil, startAtLastCard: false)
            return
        }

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

    func goToPreviousPage(startAtLastCard: Bool = false) {
        guard !launchedExternally,
              !directorIsReading,
              activeAdHocText == nil,
              !overlayController.takeSession.isAwaitingOBSStart,
              !overlayController.overlayContent.isPreRollActive,
              !overlayController.overlayContent.isInlineEditing else { return }

        if let plan = activeSessionPlan {
            guard let prevStage = plan.previousStageIndex(before: currentStageIndex) else { return }
            transitionToStage(index: prevStage, in: plan, resetCueSeconds: 0, resetCueNextLabel: nil, startAtLastCard: startAtLastCard)
            return
        }

        var prevIndex = currentPageIndex - 1
        while prevIndex >= 0 {
            let text = pages[prevIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { break }
            prevIndex -= 1
        }
        guard prevIndex >= 0 else { return }
        jumpToPage(index: prevIndex, startAtLastCard: startAtLastCard)
    }

    func jumpToPage(index: Int, startAtLastCard: Bool = false) {
        guard !launchedExternally,
              !directorIsReading,
              activeAdHocText == nil,
              !overlayController.takeSession.isAwaitingOBSStart,
              overlayController.isShowing,
              !overlayController.isDismissingSession,
              !overlayController.overlayContent.isPreRollActive,
              !overlayController.overlayContent.isInlineEditing else { return }

        if let plan = activeSessionPlan, let mappedStage = plan.stageIndex(forBodyPageIndex: index) {
            transitionToStage(index: mappedStage, in: plan, resetCueSeconds: 0, resetCueNextLabel: nil, startAtLastCard: startAtLastCard)
            return
        }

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

        // Update page index & titles before switching content so chapter markers & UI see the new page
        updatePageInfo()
        // Update content in-place without recreating the panel
        overlayController.updateContent(
            text: trimmed,
            pageIndex: index,
            chapterTitle: titleForPage(at: index),
            hasNextPage: hasNextPage,
            startAtLastCard: startAtLastCard
        )

        syncOverlayToMirrorTargets(rawText: trimmed, hasNextPage: hasNextPage)
    }

    private func transitionToStage(
        index targetStageIndex: Int,
        in plan: HookVariantSessionPlan,
        resetCueSeconds: Int,
        resetCueNextLabel: String?,
        startAtLastCard: Bool
    ) {
        guard overlayController.isShowing,
              !overlayController.isDismissingSession,
              let stage = plan.stage(at: targetStageIndex) else { return }

        let trimmed = stage.resolveText(hookVariants: hookVariants, pages: pages)
        guard !trimmed.isEmpty else { return }

        if overlayController.speechRecognizer.isListening {
            overlayController.speechRecognizer.stop()
        }

        currentStageIndex = targetStageIndex
        if let bodyPageIdx = stage.bodyPageIndex {
            currentPageIndex = bodyPageIdx
            readPages.insert(bodyPageIdx)
        }

        let stageHasNext = plan.hasNextStage(after: targetStageIndex)
        updatePageInfo()
        overlayController.updateContent(
            text: trimmed,
            pageIndex: stage.bodyPageIndex ?? currentPageIndex,
            chapterTitle: stage.markerLabel,
            hasNextPage: stageHasNext,
            startAtLastCard: startAtLastCard,
            timelineStageIndex: stage.timelineSlot,
            markerKind: stage.markerKind,
            hookStageBadge: stage.badgeLabel,
            hookStageCompactBadge: stage.compactBadgeLabel,
            hookStageAccessibilityBadge: stage.accessibilityBadgeLabel,
            isHookStageAutoAdvance: plan.shouldAutoAdvanceAfterHook(at: targetStageIndex),
            hookResetCueSeconds: resetCueSeconds,
            hookResetCueNextLabel: resetCueNextLabel
        )

        syncOverlayToMirrorTargets(rawText: trimmed, hasNextPage: stageHasNext)
    }

    func updatePageInfo() {
        if launchedExternally || activeAdHocText != nil {
            for content in [overlayController.overlayContent, externalDisplayController.overlayContent] {
                content.pageCount = 1
                content.currentPageIndex = 0
                content.pagePreviews = []
                content.pageTitles = []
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
            content.pageTitles = pageTitles
        }
    }

    func startAllPages() {
        readPages.removeAll()
        currentPageIndex = 0
        readCurrentPage()
    }

    func hideMainWindow(force: Bool = false) {
        if let appDelegate = AppDelegate.shared {
            appDelegate.hideMainStudioWindow(force: force)
            return
        }
        DispatchQueue.main.async {
            guard force || self.isPrompterActive || self.launchedExternally else { return }
            for window in NSApp.windows where AppWindowLifecyclePolicy.isMainStudioWindowCandidate(window) {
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
            applyActiveLibraryScript(nil)
            hookVariants = []
            activeHookVariantIndex = 0
            filmAllHookVariants = false
            clearActiveHookSessionPlan()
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
                    self.hookVariants = []
                    self.activeHookVariantIndex = 0
                    self.filmAllHookVariants = false
                    self.clearActiveHookSessionPlan()
                    self.savedPages = created.pages
                    self.currentPageIndex = 0
                    self.readPages.removeAll()
                    self.currentFileURL = nil
                    self.applyActiveLibraryScript(created)
                    self.activeAdHocText = nil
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
    /// Returns false if the user cancelled or if saving did not clear unsaved edits.
    func confirmDiscardIfNeeded(
        informativeText: String = "Do you want to save your changes before opening another file?"
    ) -> Bool {
        guard currentFileURL != nil, hasUnsavedChanges else { return true }

        let alert = NSAlert()
        alert.messageText = "You have unsaved changes"
        alert.informativeText = informativeText
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Discard")
        alert.addButton(withTitle: "Cancel")
        alert.alertStyle = .warning

        let response = alert.runModal()
        switch response {
        case .alertFirstButtonReturn:
            saveFile()
            return !hasUnsavedChanges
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
        ScriptLibraryStore.shared.flushPendingDiskSave()
        ScriptLibraryStore.shared.flushLinkedFilesForTermination()
        guard currentFileURL != nil, hasUnsavedChanges else { return true }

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
            hookVariants = []
            activeHookVariantIndex = 0
            filmAllHookVariants = false
            clearActiveHookSessionPlan()
            savedPages = loadedPages
            currentPageIndex = 0
            readPages.removeAll()
            currentFileURL = url
            applyActiveLibraryScript(nil)
            activeAdHocText = nil
            activeTargetWPM = NotchSettings.shared.effectiveBaselineWPM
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
        if let savedDisplay = savedDirectorDisplayMode {
            NotchSettings.shared.displayMode = savedDisplay
            savedDirectorDisplayMode = nil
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
        if overlayController.overlayContent.isInlineEditing {
            return StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "Finish editing the current line on Mac first.",
                activeScriptID: activeScriptID
            )
        }
        if overlayController.takeSession.isAwaitingOBSStart {
            return StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "OBS recording is starting. Please wait a moment.",
                activeScriptID: activeScriptID
            )
        }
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

        guard script.hasPlayableContent else {
            return StudioRemoteCommandResult(
                action: .startScript,
                ok: false,
                error: "\"\(script.displayTitle)\" has no readable text.",
                activeScriptID: activeScriptID
            )
        }

        let targetPage = firstNonEmptyPageIndex(in: script.pages, preferred: pageIndex) ?? 0

        onBeforeRemoteScriptLaunch?()
        restoreDirectorListeningModeIfNeeded()
        directorIsReading = false
        launchedExternally = false
        currentFileURL = nil
        activeAdHocText = nil

        let switchingScripts = activeScriptID != script.id
        ScriptLibraryStore.shared.selectScript(script)
        applyActiveLibraryScript(script)
        pages = script.pages
        pageTitles = script.pageTitles
        hookVariants = script.hookVariants
        activeHookVariantIndex = script.clampedActiveHookVariantIndex
        if switchingScripts || nonEmptyHookVariantCount < 2 {
            filmAllHookVariants = false
        }
        savedPages = script.pages
        currentPageIndex = targetPage
        readPages = [targetPage]

        let plan = buildSessionPlanForLaunch(initialBodyPageIndex: pageIndex ?? 0)
        if plan.hasHooks, let firstStage = plan.stage(at: 0) {
            let trimmed = firstStage.resolveText(hookVariants: hookVariants, pages: pages)
            guard !trimmed.isEmpty else {
                clearActiveHookSessionPlan()
                return StudioRemoteCommandResult(
                    action: .startScript,
                    ok: false,
                    error: "Selected script has no readable text.",
                    activeScriptID: script.id
                )
            }
            activeSessionPlan = plan
            currentStageIndex = 0
            presentPrompterOverlay(
                trimmedText: trimmed,
                pageIndex: targetPage,
                chapterTitleOverride: firstStage.markerLabel,
                hasNextPage: plan.hasNextStage(after: 0),
                targetWPM: script.targetWPM,
                scriptID: script.id,
                scriptTitle: script.displayTitle,
                invokeLocalDismissHandler: false,
                speechLocaleIdentifier: script.localeIdentifier,
                timelineStageIndex: firstStage.timelineSlot,
                initialMarkerKind: firstStage.markerKind,
                hookStageBadge: firstStage.badgeLabel,
                hookStageCompactBadge: firstStage.compactBadgeLabel,
                hookStageAccessibilityBadge: firstStage.accessibilityBadgeLabel,
                isHookStageAutoAdvance: plan.shouldAutoAdvanceAfterHook(at: 0)
            )
        } else {
            clearActiveHookSessionPlan()
            let trimmed = pages[targetPage].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else {
                return StudioRemoteCommandResult(
                    action: .startScript,
                    ok: false,
                    error: "Selected script has no readable text.",
                    activeScriptID: script.id
                )
            }
            presentPrompterOverlay(
                trimmedText: trimmed,
                pageIndex: targetPage,
                hasNextPage: hasNextPage,
                targetWPM: script.targetWPM,
                scriptID: script.id,
                scriptTitle: script.displayTitle,
                invokeLocalDismissHandler: false,
                speechLocaleIdentifier: script.localeIdentifier
            )
        }

        return StudioRemoteCommandResult(
            action: .startScript,
            ok: true,
            error: nil,
            activeScriptID: script.id
        )
    }

    @MainActor
    func restartActiveTake() -> StudioRemoteCommandResult {
        if overlayController.overlayContent.isInlineEditing {
            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: false,
                error: "Finish editing the current line on Mac first.",
                activeScriptID: activeScriptID
            )
        }
        if overlayController.takeSession.isAwaitingOBSStart {
            return StudioRemoteCommandResult(
                action: .restartTake,
                ok: false,
                error: "OBS recording is starting. Please wait a moment.",
                activeScriptID: activeScriptID
            )
        }
        if overlayController.isShowing {
            let trimmed: String
            let hasNext: Bool
            let restartStage: HookShootStage?
            if directorIsReading {
                let directorText = activeAdHocText ?? currentPageText
                trimmed = directorText.trimmingCharacters(in: .whitespacesAndNewlines)
                hasNext = false
                restartStage = nil
            } else if let adHoc = activeAdHocText?.trimmingCharacters(in: .whitespacesAndNewlines), !adHoc.isEmpty {
                trimmed = adHoc
                hasNext = false
                restartStage = nil
            } else if let plan = activeSessionPlan, let stage0 = plan.stage(at: 0) {
                trimmed = stage0.resolveText(hookVariants: hookVariants, pages: pages)
                hasNext = plan.hasNextStage(after: 0)
                restartStage = stage0
            } else {
                trimmed = currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
                hasNext = hasNextPage
                restartStage = nil
            }

            guard !trimmed.isEmpty else {
                return StudioRemoteCommandResult(
                    action: .restartTake,
                    ok: false,
                    error: "No active script text to restart.",
                    activeScriptID: activeScriptID
                )
            }

            // Preserve OBS two-way recording ownership and frame alignment across remote take restarts.
            var restartAnchorTimestamp: TimeInterval? = nil
            var restartOBSAnchored = false
            if case .syncedRecording(let initiatedByDante, let obsStartedAt) = obsSyncCoordinator.state {
                let settings = NotchSettings.shared
                let canCycleOBSRecording = !directorIsReading
                    && activeAdHocText == nil
                    && initiatedByDante
                    && settings.obsWebSocketEnabled
                    && settings.obsTriggerRecordingOnStart
                    && settings.obsStopRecordingOnStop
                    && obsClient.state.isConnected
                    && obsClient.isOBSRecording
                if canCycleOBSRecording {
                    // Finalize Take 1 via OBSSyncCoordinator (.syncedRecording -> .awaitingOBSStop),
                    // then immediately arm Take 2 (.awaitingOBSStopThenStart) so Take 1 receives
                    // its OBS output filename and Take 2 anchors cleanly to a fresh 00:00 recording.
                    overlayController.finalizeForOBSRestartHandoff()
                    obsSyncCoordinator.beginPrompterLaunch()
                    if case .awaitingOBSStopThenStart = obsSyncCoordinator.state {
                        postAccessibilityAnnouncement("Starting OBS recording")
                    }
                    return StudioRemoteCommandResult(
                        action: .restartTake,
                        ok: true,
                        error: nil,
                        activeScriptID: activeScriptID
                    )
                }
                // External OBS recording or stop-sync disabled: keep OBS REC badge & original anchor.
                restartAnchorTimestamp = obsStartedAt
                restartOBSAnchored = true
            }

            externalDisplayController.cancelPendingDismiss()
            let restartChapterTitle: String?
            let restartTimelineSlot: Int?
            let restartMarkerKind: TakeMarkerKind
            let restartBadge: String?
            let restartCompactBadge: String?
            let restartA11yBadge: String?
            let restartHookAutoAdvance: Bool

            if let plan = activeSessionPlan, let stage0 = restartStage {
                currentStageIndex = 0
                if let bodyIdx = stage0.bodyPageIndex {
                    currentPageIndex = bodyIdx
                }
                restartChapterTitle = stage0.markerLabel
                restartTimelineSlot = stage0.timelineSlot
                restartMarkerKind = stage0.markerKind
                restartBadge = stage0.badgeLabel
                restartCompactBadge = stage0.compactBadgeLabel
                restartA11yBadge = stage0.accessibilityBadgeLabel
                restartHookAutoAdvance = plan.shouldAutoAdvanceAfterHook(at: 0)
            } else {
                restartChapterTitle = (directorIsReading || launchedExternally || activeAdHocText != nil)
                    ? nil
                    : titleForPage(at: currentPageIndex)
                restartTimelineSlot = nil
                restartMarkerKind = .chapter
                restartBadge = nil
                restartCompactBadge = nil
                restartA11yBadge = nil
                restartHookAutoAdvance = false
            }

            overlayController.restartCurrentPage(
                text: trimmed,
                hasNextPage: hasNext,
                chapterTitle: restartChapterTitle,
                anchorTimestamp: restartAnchorTimestamp,
                obsAnchored: restartOBSAnchored,
                timelineStageIndex: restartTimelineSlot,
                initialMarkerKind: restartMarkerKind,
                hookStageBadge: restartBadge,
                hookStageCompactBadge: restartCompactBadge,
                hookStageAccessibilityBadge: restartA11yBadge,
                isHookStageAutoAdvance: restartHookAutoAdvance
            )
            updatePageInfo()
            syncOverlayToMirrorTargets(rawText: trimmed, hasNextPage: hasNext, isRestart: true)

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
            launchedExternally = false
            currentPageIndex = targetPage
            readPages = [targetPage]
            let trimmed = pages[targetPage].trimmingCharacters(in: .whitespacesAndNewlines)
            presentPrompterOverlay(
                trimmedText: trimmed,
                pageIndex: targetPage,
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

        let resolvedLibraryTargetID: UUID? = {
            if let currentID = activeScriptID,
               ScriptLibraryStore.shared.scripts.contains(where: { $0.id == currentID && !$0.isDeleted }) {
                return currentID
            }
            return ScriptLibraryStore.shared.activeScript?.id
        }()
        if let targetID = resolvedLibraryTargetID {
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
            launchedExternally = false
            currentPageIndex = targetPage
            readPages = [targetPage]
            let trimmed = pages[targetPage].trimmingCharacters(in: .whitespacesAndNewlines)
            presentPrompterOverlay(
                trimmedText: trimmed,
                pageIndex: targetPage,
                hasNextPage: hasNextPage,
                targetWPM: activeTargetWPM,
                scriptID: activeScriptID,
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
        directorServer.onApplyStagedEdit = { [weak self] applied in
            guard let self else { return }
            self.isApplyingStagedDirectorEdit = true
            self.applyStagedEditFromDirector(applied)
        }
        directorServer.onUpdateText = { [weak self] text, readCharCount in
            guard let self else { return }
            if self.isApplyingStagedDirectorEdit {
                self.isApplyingStagedDirectorEdit = false
                return
            }
            self.updateTextFromDirector(text, readCharCount: readCharCount)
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
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            self.overlayController.triggerTogglePause()
        }
        directorServer.onPause = { [weak self] in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            self.overlayController.triggerPause()
        }
        directorServer.onResume = { [weak self] in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            self.overlayController.triggerResume()
        }
        directorServer.onRewindSentence = { [weak self] in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            self.overlayController.triggerRewindSentence()
        }
        directorServer.onNextPage = { [weak self] in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            if NotchSettings.shared.displayMode == .talkingPoints {
                self.overlayController.advanceTalkingPointCard()
            } else {
                self.advanceToNextPage()
            }
        }
        directorServer.onPreviousPage = { [weak self] in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            if NotchSettings.shared.displayMode == .talkingPoints {
                self.overlayController.rewindTalkingPointCard()
            } else {
                self.goToPreviousPage()
            }
        }
        directorServer.onAdjustSpeed = { [weak self] delta in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            self.overlayController.triggerAdjustSpeed(delta: delta)
        }
        directorServer.onDropMarker = { [weak self] label in
            guard let self, !self.overlayController.overlayContent.isInlineEditing else { return }
            self.overlayController.triggerDropMarker(label: label ?? "Studio Marker")
        }
        directorServer.onSpeakProducerCue = { cueText in
            Task { @MainActor in
                let settings = NotchSettings.shared
                AudioRoutingCoordinator.shared.livePrivateCuesOptIn = settings.allowDirectorSpokenCues
                AudioRoutingCoordinator.shared.screenCaptureDisclosureAccepted = settings.screenCaptureCueDisclosureAccepted
                AudioRoutingCoordinator.shared.usbLoopbackVerified = settings.usbLoopbackVerified
                AudioRoutingCoordinator.shared.selectedSecondaryCueDeviceUID = settings.selectedSecondaryCueDeviceUID.isEmpty
                    ? nil
                    : settings.selectedSecondaryCueDeviceUID
                RecordingCueScheduler.shared.enqueueProducerCue(cueText)
            }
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
        directorServer.onSyncLibrary = { remoteScripts, remoteSnippets, _ in
            MainActor.assumeIsolated {
                guard NotchSettings.shared.lanScriptSyncEnabled else {
                    return .failure(NSError(
                        domain: "DanteDirectorSync",
                        code: 403,
                        userInfo: [NSLocalizedDescriptionKey: "Local Wi-Fi Script Sync is off on Mac."]
                    ))
                }
                let result = ScriptLibraryStore.shared.mergeLibraryFromLAN(
                    remoteScripts: remoteScripts,
                    remoteSnippets: remoteSnippets
                )
                return .success((scripts: result.scripts, snippets: result.snippets, didChange: result.didChange))
            }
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
        // Never allow an incoming Director command to abort an active local / OBS-synced studio take or inline edit.
        guard (!overlayController.isActiveSession || directorIsReading),
              !overlayController.overlayContent.isInlineEditing else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        DictationManager.stopAllActive()
        onBeforeRemoteScriptLaunch?()

        // Force word tracking + teleprompter mode for director without clobbering the user's open script,
        // activeScriptID, or original modes across consecutive Director setText commands.
        activeAdHocText = trimmed
        clearActiveHookSessionPlan()
        if savedDirectorListeningMode == nil {
            savedDirectorListeningMode = NotchSettings.shared.listeningMode
        }
        if savedDirectorDisplayMode == nil {
            savedDirectorDisplayMode = NotchSettings.shared.displayMode
        }
        NotchSettings.shared.listeningMode = .wordTracking
        if NotchSettings.shared.displayMode != .teleprompter {
            NotchSettings.shared.displayMode = .teleprompter
        }

        directorIsReading = true
        isPrompterActive = true

        for content in [overlayController.overlayContent, externalDisplayController.overlayContent] {
            content.pageCount = 1
            content.currentPageIndex = 0
            content.pagePreviews = []
            content.pageTitles = []
        }

        overlayController.show(
            text: trimmed,
            pageIndex: 0,
            chapterTitle: nil,
            hasNextPage: false,
            targetWPM: activeTargetWPM,
            scriptID: nil,
            scriptTitle: "Director Session",
            bypassPreRoll: true,
            speechLocaleIdentifier: nil,
            onSessionEnding: { [weak self] persistedTakeID in
                self?.obsSyncCoordinator.handlePrompterDismissed(persistedTakeID: persistedTakeID)
            },
            onComplete: { [weak self] in
                guard let self else { return }
                self.directorIsReading = false
                self.isPrompterActive = false
                self.directorServer.hideContent()
                self.externalDisplayController.dismiss()
                self.browserServer.hideContent()
                self.restoreDirectorListeningModeIfNeeded()
            }
        )

        // Feed director server with speech recognizer & rawText
        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let totalCharCount = overlayController.overlayContent.totalCharCount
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
            promptScript: promptScript,
            takeSession: overlayController.takeSession,
            preRollSource: overlayController.overlayContent
        )
        externalDisplayController.overlayContent.promptScript = overlayController.overlayContent.promptScript
        if browserServer.isRunning {
            browserServer.showContent(
                speechRecognizer: overlayController.speechRecognizer,
                words: words,
                totalCharCount: totalCharCount,
                paragraphBreakBeforeWordIndices: paragraphBreaks,
                hasNextPage: false,
                emphasizedWordIndices: emphasizedIndices,
                overlayContent: overlayController.overlayContent,
                isHolding: { [weak self] in
                    self?.overlayController.takeSession.isAwaitingOBSStart ?? false
                }
            )
        }
    }

    /// Applies a PIN-authorized staged Director edit to ANY active teleprompter session
    /// (both Director-launched sessions and normal Mac Studio UI sessions) while preserving
    /// the realigned reading anchor.
    func applyStagedEditFromDirector(_ applied: AppliedStagedEditResult) {
        let utf16Offset = DirectorServer.utf16Offset(
            forCharacterOffset: applied.anchoredReadCharCount,
            in: applied.committedText
        )
        applyLiveDirectorTextUpdate(
            applied.committedText,
            readCharCountUTF16: utf16Offset,
            allowActiveStudioSession: true
        )
    }

    func updateTextFromDirector(_ text: String, readCharCount: Int) {
        applyLiveDirectorTextUpdate(
            text,
            readCharCountUTF16: readCharCount,
            allowActiveStudioSession: false
        )
    }

    private func applyLiveDirectorTextUpdate(
        _ text: String,
        readCharCountUTF16: Int,
        allowActiveStudioSession: Bool
    ) {
        let canApply = directorIsReading || (allowActiveStudioSession && overlayController.isActiveSession)
        guard canApply, !overlayController.overlayContent.isInlineEditing else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        let preservedHasNextPage = directorIsReading ? false : overlayController.overlayContent.hasNextPage
        if directorIsReading || launchedExternally || activeAdHocText != nil {
            activeAdHocText = trimmed
        } else if pages.indices.contains(currentPageIndex) {
            pages[currentPageIndex] = trimmed
            updatePageInfo()
        }

        // Update overlay content without resetting speech progress or sessionRevision
        overlayController.overlayContent.applyScriptText(trimmed, hasNextPage: preservedHasNextPage)
        overlayController.refreshPronunciationHintsForCurrentContent()
        externalDisplayController.overlayContent.applyScriptText(trimmed, hasNextPage: preservedHasNextPage)
        externalDisplayController.overlayContent.copyPronunciationHints(from: overlayController.overlayContent)
        overlayController.updatePendingTakeText(trimmed)

        let promptScript = overlayController.overlayContent.promptScript
        let words = overlayController.overlayContent.words
        let paragraphBreaks = overlayController.overlayContent.paragraphBreakBeforeWordIndices
        let totalCharCount = promptScript.characterCount
        let emphasizedIndices = promptScript.words.compactMap { $0.isEmphasized ? $0.id : nil }

        // Normalize identically to Web Director JS before converting incoming UTF-16 raw offset to plain prompt offset
        let normalizedRaw = DirectorServer.normalizeDirectorRawText(trimmed)
        let parsed = PromptMarkupParser.parse(normalizedRaw)
        let plainReadOffset = parsed.plainCharOffset(forUTF16RawOffset: max(0, readCharCountUTF16))

        let recognizedCharCount = overlayController.speechRecognizer.recognizedCharCount
        let preservedCharCount: Int = allowActiveStudioSession
            ? min(totalCharCount, max(0, plainReadOffset))
            : min(totalCharCount, min(recognizedCharCount, max(0, plainReadOffset)))

        overlayController.overlayContent.inlineEditTargetCharOffset = preservedCharCount
        overlayController.overlayContent.inlineEditRevision &+= 1
        externalDisplayController.applyInlineEdit(
            words: words,
            promptScript: promptScript,
            paragraphBreakBeforeWordIndices: paragraphBreaks,
            totalCharCount: totalCharCount,
            talkingPointsDeck: overlayController.overlayContent.talkingPointsDeck,
            targetPromptOffset: preservedCharCount
        )

        overlayController.takeSession.updateScript(
            promptScript,
            preservingCharacterOffset: preservedCharCount,
            at: ProcessInfo.processInfo.systemUptime
        )

        // Update the speech recognizer with new full text once active take has begun
        if !overlayController.overlayContent.isPreRollActive {
            overlayController.updateSpeechRecognitionText(trimmed, preservingCharCount: preservedCharCount)
        }

        // Update director server
        directorServer.updateContent(words: words, totalCharCount: totalCharCount, rawText: trimmed)

        if browserServer.isRunning {
            browserServer.updateContent(
                words: words,
                totalCharCount: totalCharCount,
                paragraphBreakBeforeWordIndices: paragraphBreaks,
                hasNextPage: preservedHasNextPage,
                emphasizedWordIndices: emphasizedIndices
            )
            browserServer.invalidateScriptPayload()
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

    // macOS Services handler (external launch: never triggers OBS StartRecord, mutates activeScriptID, or interrupts an active take)
    @objc func readInDante(_ pboard: NSPasteboard, userData: String, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard !overlayController.isActiveSession, !directorIsReading else { return }
        guard let text = pboard.string(forType: .string) else {
            error.pointee = "No text found on pasteboard" as NSString
            return
        }
        activeAdHocText = text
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

    func resolvedTranscriptExportOptions(
        for record: TakeTranscriptRecord,
        explicit: TranscriptExportOptions? = nil
    ) -> TranscriptExportOptions {
        if let explicit {
            return explicit
        }
        let matchedScriptLocale = record.scriptID.flatMap { transcriptScriptLocaleProvider($0) }
        let fallbackLocale = ScriptLanguageVariants.normalizeLocaleIdentifier(matchedScriptLocale)
            ?? ScriptLanguageVariants.normalizeLocaleIdentifier(transcriptGlobalLocaleProvider())
        return TranscriptExportOptions(
            fallbackLocaleIdentifier: fallbackLocale,
            pronunciationDictionary: transcriptDictionaryProvider()
        )
    }

    func exportTake(
        _ record: TakeTranscriptRecord,
        format: TakeExportFormat,
        frameRate: Int? = nil,
        suggestedBaseTitle: String? = nil,
        takeNumber: Int? = nil,
        roughCutOptions: RoughCutOptions? = nil,
        transcriptOptions: TranscriptExportOptions? = nil
    ) {
        let normalizedFPS = TakeExportFormat.normalizedFrameRate(
            frameRate ?? NotchSettings.shared.takeExportFrameRate
        )
        let resolvedRoughCutOptions = roughCutOptions ?? NotchSettings.shared.roughCutOptions
        let resolvedTitle: String
        if let suggestedBaseTitle, !suggestedBaseTitle.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            resolvedTitle = suggestedBaseTitle
        } else {
            resolvedTitle = record.scriptTitle
        }
        let exportRecord = record.withScriptTitle(resolvedTitle)
        let resolvedTranscriptOptions: TranscriptExportOptions? = format.isTranscriptFormat
            ? resolvedTranscriptExportOptions(for: exportRecord, explicit: transcriptOptions)
            : transcriptOptions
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
                let data = format.renderData(
                    record: exportRecord,
                    frameRate: normalizedFPS,
                    roughCutOptions: resolvedRoughCutOptions,
                    transcriptOptions: resolvedTranscriptOptions
                )
                let didAccess = url.startAccessingSecurityScopedResource()
                defer { if didAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    try data.write(to: url, options: .atomic)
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
            let resolvedHost = AppDelegate.shared?.resolveMainStudioWindow()
                ?? NSApp.windows.first(where: { AppWindowLifecyclePolicy.isMainStudioWindowCandidate($0) })
            if let hostWindow = resolvedHost, hostWindow.isVisible, hostWindow.attachedSheet == nil {
                panel.beginSheetModal(for: hostWindow, completionHandler: handleSaveResponse)
            } else {
                panel.begin(completionHandler: handleSaveResponse)
            }
        }

        // Dismiss any `.screenSaver`-level overlay before presenting NSSavePanel so it is never buried.
        let needsDismiss = overlayController.isShowing
            || overlayController.isDismissingSession
            || externalDisplayController.isShowing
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

    /// Exports chapter markers directly from the active script (estimated timestamps via target WPM).
    func exportScriptChapters(for script: DanteScript, format: TakeExportFormat) {
        let estimated = TakeTranscriptRecord.estimatedRecord(from: script)
        exportLastTake(format: format, record: estimated)
    }

    /// Validates `dante://` URLs strictly for visual teleprompter reading (`#101a`).
    /// Only exact `dante://read?text=...` or `dante:///read?text=...` URLs are accepted;
    /// deep links are strictly forbidden from triggering TTS synthesis or Director spoken cues.
    static func allowedVisualReadText(from url: URL) -> String? {
        guard url.scheme?.lowercased() == DanteAppLinks.urlScheme else { return nil }
        let host = (url.host ?? "").lowercased()
        let path = url.path.lowercased()
        let isValidVisualRoute = (host == "read" && (path.isEmpty || path == "/"))
            || (host.isEmpty && path == "/read")
        guard isValidVisualRoute else { return nil }
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let textParam = components.queryItems?.first(where: { $0.name == "text" })?.value,
              !textParam.isEmpty,
              textParam.count <= 50_000 else {
            return nil
        }
        return textParam
    }

    // URL scheme handler: dante://read?text=Hello%20World (never triggers TTS, OBS StartRecord, mutates activeScriptID, or interrupts an active take)
    @discardableResult
    func handleURL(_ url: URL) -> Bool {
        guard let textParam = Self.allowedVisualReadText(from: url) else { return false }
        guard !overlayController.isActiveSession, !directorIsReading else { return false }

        let launched = readText(
            textParam,
            pageIndex: 0,
            scriptIDOverride: .some(nil),
            scriptTitleOverride: "Quick Read",
            isExternalLaunch: true
        )
        if launched {
            activeAdHocText = textParam
        }
        return launched
    }
}

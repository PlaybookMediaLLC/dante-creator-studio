//
//  ContentView.swift
//  Dante for Creators
//

import AppKit
import AVFoundation
import CoreImage
import CoreImage.CIFilterBuiltins
import CryptoKit
import Foundation
import Speech
import SwiftUI
import UniformTypeIdentifiers

enum StudioWorkspaceView: String, CaseIterable {
    case editor
    case library
}

private enum LibrarySegment: String, CaseIterable, Identifiable {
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
        case .recentlyDeleted: return "Recently Deleted"
        }
    }
}

struct ContentView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.undoManager) private var windowUndoManager
    @ObservedObject private var service = TextreamService.shared
    @State private var settings = NotchSettings.shared
    @State private var library = ScriptLibraryStore.shared
    private let takeHistoryStore: TakeHistoryStore
    #if !APP_STORE
    @State private var updateController = AppUpdateController.shared
    #endif

    @State private var workspaceView: StudioWorkspaceView
    @State private var librarySegment: LibrarySegment = .all
    @State private var presetFilter: CreatorPresetID? = nil
    @State private var isSidebarVisible = true
    @State private var isProjectsSectionExpanded = true
    @State private var isPinnedSectionExpanded = true
    @State private var isAllSectionExpanded = true
    @State private var isTemplatesSectionExpanded = true
    @State private var hoveredScriptID: ScriptLibraryCardID? = nil

    @State private var pendingRemoteReload = false
    @State private var dictation = DictationManager()
    @State private var dictationHighlightRange: NSRange? = nil
    @State private var dictationCaretPosition: Int? = nil
    @State private var editorCaretPosition: Int = 0
    @State private var isDroppingPresentation = false
    @State private var isDroppingInLibrary = false
    @State private var dropTargetedFolderID: UUID? = nil
    @State private var dropTargetedUnfiled = false
    @State private var dropError: String?
    @State private var dropAlertTitle: String = "Import Error"
    @State private var showSettings: Bool
    @State private var settingsInitialTab: SettingsTab
    @State private var showAbout = false
    @State private var showOnboarding = false
    @State private var showQuickComposer: Bool
    @State private var showRehearsalStudio = false
    @State private var showPronunciationEditor = false
    @State private var showVoiceoverStudio = false
    @State private var tableRead = TableReadController()
    @State private var showTakesHistory = false
    @State private var showSpeakabilityPopover: Bool
    #if !APP_STORE
    @State private var isUpdateDropdownOpen: Bool
    private let previewUpdateCardModel: AppUpdateCardModel?
    #endif
    @State private var showRambleSheet = false
    @State private var showPaceCalibration = false
    @State private var showURLImportSheet = false
    @State private var activeAICopilotAction: AIScriptActionKind? = nil
    @State private var showAIHookSuggestions = false
    @State private var showAIPronunciationSuggestions = false
    @State private var showAIPacingCritique = false
    @State private var showAITitleGenerator = false
    @State private var showThumbnailStudio = false
    @State private var showPublishPack = false
    @State private var showFormatsAndAudits = false
    @State private var publishingBundleRefreshRevision = 0
    @State private var urlImportInitialString = ""
    @State private var urlImportInitialFolderID: UUID? = nil
    @State private var urlImportSessionID = UUID()
    @State private var openQuickComposerAfterURLImportDismiss = false
    @State private var rambleInitialPresetID: CreatorPresetID = .shortsReels
    @State private var pendingStartPrompterAfterRambleDismiss = false
    @State private var pendingOpenModelsSettingsAfterRambleDismiss = false
    @State private var pendingPermanentDeleteItem: RecentlyDeletedScriptItem? = nil
    @State private var showEmptyRecentlyDeletedConfirmation = false
    @State private var trashNoticeMessage: String? = nil
    @State private var trashNoticeRestoreScriptID: UUID? = nil
    @State private var trashNoticeUndoPageAction = false
    @State private var trashNoticeUndoAIAction: (() -> Void)? = nil
    @State private var trashNoticeIsWarning = false
    @State private var trashNoticeTask: Task<Void, Never>? = nil
    @State private var pageUndoStack = StudioPageUndoStack()
    @State private var editorFocusRequestID: UUID? = nil
    @State private var studioCoordinator = StudioWorkspaceCoordinator(
        attachesToSharedServices: ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil
    )
    @State private var filmAudioMeter = MacAudioMeterMonitor()
    @State private var showOnScreenShareThisTakeOnly = false
    @State private var showKeyboardShortcutsSheet = false
    @State private var showWhatMovedSheet = false
    @State private var showFeatureGuideSheet = false
    @State private var lastMeasuredWindowWidth: CGFloat = 1080
    @State private var lastMeasuredWindowHeight: CGFloat = 720
    @AppStorage("dante.packagingHeaderExpanded") private var isPackagingHeaderExpanded = false
    @State private var packagingFocusRequestID: UUID? = nil
    @State private var showPackagingThumbnailLightbox = false

    #if !APP_STORE
    init(
        initialWorkspaceView: StudioWorkspaceView = .editor,
        initialShowQuickComposer: Bool = false,
        initialShowSettings: Bool = false,
        initialSettingsTab: SettingsTab = .general,
        initialShowSpeakabilityPopover: Bool = false,
        initialUpdateCardPreview: AppUpdateCardModel? = nil,
        initialShowUpdateDropdown: Bool = false,
        takeHistoryStore: TakeHistoryStore? = nil
    ) {
        self.takeHistoryStore = takeHistoryStore ?? .shared
        self.previewUpdateCardModel = initialUpdateCardPreview
        _workspaceView = State(initialValue: initialWorkspaceView)
        _showQuickComposer = State(initialValue: initialShowQuickComposer)
        _showSettings = State(initialValue: initialShowSettings)
        _settingsInitialTab = State(initialValue: initialSettingsTab)
        _showSpeakabilityPopover = State(initialValue: initialShowSpeakabilityPopover)
        _isUpdateDropdownOpen = State(initialValue: initialShowUpdateDropdown)
    }
    #else
    init(
        initialWorkspaceView: StudioWorkspaceView = .editor,
        initialShowQuickComposer: Bool = false,
        initialShowSettings: Bool = false,
        initialSettingsTab: SettingsTab = .general,
        initialShowSpeakabilityPopover: Bool = false,
        takeHistoryStore: TakeHistoryStore? = nil
    ) {
        self.takeHistoryStore = takeHistoryStore ?? .shared
        _workspaceView = State(initialValue: initialWorkspaceView)
        _showQuickComposer = State(initialValue: initialShowQuickComposer)
        _showSettings = State(initialValue: initialShowSettings)
        _settingsInitialTab = State(initialValue: initialSettingsTab)
        _showSpeakabilityPopover = State(initialValue: initialShowSpeakabilityPopover)
    }
    #endif
    @State private var showWPMPopover = false
    @State private var renamingScriptID: UUID?
    @State private var renameDraft: String = ""
    @State private var showFolderEditorSheet = false
    @State private var editingFolderID: UUID? = nil
    @State private var folderDraftName: String = ""
    @State private var folderDraftColor: FolderColorToken = .blue
    @State private var folderDraftIcon: String = DanteFolder.defaultIconName
    @State private var editingTagsScriptID: UUID? = nil
    @State private var tagsDraftText: String = ""
    @State private var pendingImportRequest: PendingScriptImport? = nil
    @State private var importGeneration: UInt64 = 0
    @State private var languageSuggestion: SpeechLanguageSuggestion?
    @State private var ignoredLanguageIdentifier: String?
    @State private var pendingSuppressedLanguageForScript: (scriptID: UUID, languageCode: String)?
    @State private var languageDetectionTask: Task<Void, Never>?
    @State private var speakabilityReport: SpeakabilityReport = .empty()
    @State private var speakabilityAnalysisTask: Task<Void, Never>?
    @State private var speakabilityFormatRequest: SpeakabilityFormatCommand? = nil
    @State private var speakabilityFocusRequest: SpeakabilityFocusRequest? = nil
    @State private var sectionBreakdownCache = SectionBreakdownCacheBox()
    @State private var externalFileTargetWPM: Int = ScriptMetrics.defaultWPM
    @State private var isComposingMarkedText = false
    @State private var editorHasSelection = false
    @State private var formatFeedbackBanner: String? = nil
    @State private var formatFeedbackTask: Task<Void, Never>? = nil
    @State private var showSnippetsManager = false
    @State private var snippetDraftTrigger: String? = nil
    @State private var slashSession = SlashCommandSessionState()
    @State private var slashCaretRect: CGRect? = nil
    @FocusState private var isTextFocused: Bool

    @State private var highlightClearTimer: Timer?
    @State private var dictationInsertion: DictationInsertion?
    @State private var followsDictationCaret = false
    @State private var isImporting = false

    private var isRunning: Bool {
        service.isPrompterActive
    }

    private var editorDocumentIdentity: String {
        let base = service.activeScriptID?.uuidString ?? service.currentFileURL?.absoluteString ?? "adhoc"
        return "\(base):\(service.currentPageIndex)"
    }

    private var canFormatCurrentPage: Bool {
        !isRunning
            && !isRecording
            && !service.directorIsReading
            && !settings.directorModeEnabled
            && service.currentPageText.contains(where: { !$0.isWhitespace && !$0.isNewline })
    }

    private var hasActiveAISheet: Bool {
        activeAICopilotAction != nil
            || showAIHookSuggestions
            || showAIPronunciationSuggestions
            || showAIPacingCritique
            || showAITitleGenerator
            || showThumbnailStudio
            || showPublishPack
            || showFormatsAndAudits
    }

    private var hasBlockingSheetPresented: Bool {
        showRambleSheet
            || showPaceCalibration
            || showRehearsalStudio
            || showPronunciationEditor
            || showVoiceoverStudio
            || showURLImportSheet
            || showPackagingThumbnailLightbox
            || hasActiveAISheet
    }

    private var canHandleFormatShortcut: Bool {
        workspaceView == .editor
            && !showSettings
            && !showOnboarding
            && !showAbout
            && !showQuickComposer
            && !hasBlockingSheetPresented
            && !showSnippetsManager
            && !showFolderEditorSheet
            && !showTakesHistory
            && renamingScriptID == nil
            && editingTagsScriptID == nil
            && pendingImportRequest == nil
            && dropError == nil
            && dictation.error == nil
            && canFormatCurrentPage
    }

    private var isOBSTwoWayArmed: Bool {
        settings.obsWebSocketEnabled
            && settings.obsTriggerRecordingOnStart
            && service.obsClient.state.isConnected
    }

    private var activeEditorTitle: String {
        service.currentFileURL?.deletingPathExtension().lastPathComponent
            ?? activeScript?.displayTitle
            ?? service.activeScriptTitle
    }

    private var activeTakeCount: Int {
        if let scriptID = service.activeScriptID {
            return takeHistoryStore.takeCount(forScriptID: scriptID)
        }
        return takeHistoryStore.entries.count
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var effectiveSpeechLocaleIdentifier: String {
        LocalizedNarrationCoordinator.effectiveLocale(
            scriptLocaleIdentifier: service.currentFileURL == nil ? library.activeScript?.localeIdentifier : nil,
            globalSpeechLocale: settings.speechLocale
        )
    }

    private var hasActiveScriptLocaleOverride: Bool {
        service.currentFileURL == nil && library.activeScript?.localeIdentifier != nil
    }

    private var activeFolderFilterID: UUID? {
        if case .folder(let id) = library.selectedFolderFilter {
            return id
        }
        return nil
    }

    private var languageLabel: String {
        ScriptLanguageVariants.localizedDisplayName(
            for: effectiveSpeechLocaleIdentifier,
            fallbackLocale: settings.speechLocale
        )
    }

    private var activeScript: DanteScript? {
        library.activeScript
    }

    private var activeTargetWPM: Int {
        if service.currentFileURL != nil {
            return ScriptMetrics.clampedWPM(externalFileTargetWPM)
        }
        return ScriptMetrics.clampedWPM(activeScript?.targetWPM ?? settings.effectiveBaselineWPM)
    }

    private var activePreset: CreatorPreset? {
        activeScript?.presetID.map { CreatorPreset.preset(for: $0) }
    }

    private var activeTargetDurationSeconds: Int? {
        service.currentFileURL == nil ? activePreset?.targetDurationSeconds : nil
    }

    private var activeSectionBreakdown: SectionDurationBreakdown {
        sectionBreakdownCache.breakdown(
            pages: service.pages,
            pageTitles: service.pageTitles,
            wordsPerMinute: activeTargetWPM,
            targetDurationSeconds: activeTargetDurationSeconds
        )
    }

    private var activeMetrics: ScriptMetrics {
        if service.currentFileURL == nil,
           let activeHook = service.activeHookText,
           activeHook.contains(where: { !$0.isWhitespace }) {
            return ScriptMetrics.measure(
                activeHook: activeHook,
                pages: service.pages,
                wordsPerMinute: activeTargetWPM
            )
        }
        return activeSectionBreakdown.aggregateMetrics
    }

    private var setupChecklist: CreatorSetupChecklistState {
        let micAuthorized = AVCaptureDevice.authorizationStatus(for: .audio) == .authorized
        let speechAuthorized = SFSpeechRecognizer.authorizationStatus() == .authorized
        let hasInstalledLocalModel = !settings.localModelFilename.isEmpty
            && LocalSpeechModelStore.shared.model(named: settings.localModelFilename) != nil
        let guidanceReady = StudioOnboardingProgressEvaluator.hasConfiguredGuidance(
            listeningMode: settings.listeningMode,
            speechEngine: settings.speechEngine,
            localModelFilename: settings.localModelFilename,
            hasInstalledLocalModel: hasInstalledLocalModel,
            micAuthorized: micAuthorized,
            speechAuthorized: speechAuthorized
        )
        let hasChosenPreset = StudioOnboardingProgressEvaluator.hasExplicitlyChosenPreset(
            hasCompletedOnboarding: UserDefaults.standard.bool(forKey: CreatorOnboardingView.completedDefaultsKey),
            hasCompletedFirstSession: settings.hasCompletedFirstSession
        )
        let hasCustomScript = StudioOnboardingProgressEvaluator.hasNonSeedPlayableScript(
            scripts: library.scripts,
            externalFileURL: service.currentFileURL,
            hasPlayableExternalContent: service.hasPlayableContent
        )
        return CreatorSetupChecklistState.evaluate(
            hasChosenPreset: hasChosenPreset,
            hasConfiguredGuidance: guidanceReady,
            hasCustomScript: hasCustomScript,
            hasRunSession: settings.hasCompletedFirstSession,
            hasCalibratedPace: settings.hasCalibratedPace
        )
    }

    private var startPrompterHelpText: String {
        if isRunning {
            return "Stop Prompter"
        }
        if isRecording {
            return "Finish or stop dictation before starting the prompter"
        }
        if !hasAnyContent {
            return "Type or import script text to start the prompter"
        }
        return isOBSTwoWayArmed ? "Start Prompter + OBS Record (⌘↩)" : "Start Prompter (⌘↩)"
    }

    private var currentText: Binding<String> {
        Binding(
            get: {
                guard service.currentPageIndex < service.pages.count else { return "" }
                return service.pages[service.currentPageIndex]
            },
            set: { newValue in
                guard service.currentPageIndex < service.pages.count else { return }
                let updatesLibrary = service.currentFileURL == nil && library.activeScript?.pages == service.pages
                if isRecording {
                    // A manual edit owns the document from this point forward.
                    dictation.stop()
                    clearDictationCallbacks()
                }
                service.pages[service.currentPageIndex] = newValue
                if updatesLibrary { library.updateActivePages(service.pages) }
            }
        )
    }

    private var hasAnyContent: Bool {
        service.hasPlayableContent
    }

    private var isRecording: Bool {
        dictation.isRecording || dictation.isStarting || dictation.isFinalizing
    }

    private var displayedLibraryScripts: [DanteScript] {
        var result = library.filteredScripts
        if let presetFilter {
            result = result.filter { $0.presetID == presetFilter }
        }
        return result
    }

    // MARK: - Body

    var body: some View {
        withLifecycleModifiers(
            withPresentationModifiers(rootLayer)
        )
    }

    private var rootLayer: some View {
        ZStack {
            Group {
                if settings.directorModeEnabled {
                    directorOverlay
                } else {
                    studioShell
                }
            }
            .opacity(showSettings ? 0 : 1)
            .allowsHitTesting(!showSettings)
            .accessibilityHidden(showSettings)

            #if !APP_STORE
            if !showSettings && !showOnboarding && !showQuickComposer && !hasBlockingSheetPresented && !isRunning && !isRecording {
                floatingUpdateCardLayer
            }
            #endif

            if showSettings {
                SettingsView(
                    settings: settings,
                    initialTab: settingsInitialTab,
                    isEmbeddedInWindow: true,
                    onClose: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            showSettings = false
                        }
                    }
                )
                .transition(.opacity)
                .zIndex(40)
            }

            if showQuickComposer && !showSettings {
                quickComposerLayer
                    .transition(.opacity)
                    .zIndex(50)
            }
        }
        .background(palette.sidebarBackground)
        .frame(minWidth: 840, minHeight: 540)
        .sheet(isPresented: $showRehearsalStudio) {
            RehearsalStudioView(
                scriptID: library.selectedScriptID,
                scriptTitle: library.activeScript?.displayTitle ?? "Current Script",
                pages: service.pages,
                targetWPM: service.currentFileURL != nil
                    ? service.activeTargetWPM
                    : (library.activeScript?.targetWPM ?? settings.effectiveBaselineWPM),
                dictionary: library.pronunciationDictionary,
                onAddPronunciationAlias: { entry in
                    library.upsertPronunciationEntry(entry, mergeAliasesOnly: true)
                },
                onStartProductionShoot: { handoff in
                    library.updateActiveMetadata(targetWPM: handoff.targetWPM)
                    run()
                }
            )
            .preferredColorScheme(settings.appAppearance.colorScheme)
        }
        .sheet(isPresented: $showPronunciationEditor) {
            PronunciationEditorSheet(
                scriptID: library.selectedScriptID,
                rawScriptText: service.pages.joined(separator: "\n\n"),
                localeIdentifier: effectiveSpeechLocaleIdentifier,
                dictionary: Binding(
                    get: { library.pronunciationDictionary },
                    set: { _ in }
                ),
                onSave: { updated in
                    library.savePronunciationDictionary(updated)
                    service.refreshPronunciationHintsForActiveSession()
                }
            )
            .preferredColorScheme(settings.appAppearance.colorScheme)
        }
        .sheet(isPresented: $showVoiceoverStudio) {
            VoiceoverStudioView(
                scriptID: library.selectedScriptID,
                scriptTitle: library.activeScript?.displayTitle ?? "Current Script",
                pages: service.pages,
                localeIdentifier: effectiveSpeechLocaleIdentifier,
                dictionary: library.pronunciationDictionary,
                speakerAssignments: library.activeScript?.speakerVoiceAssignments,
                installedModelRevision: "kokoro-v3",
                onExportCompleted: nil
            )
            .preferredColorScheme(settings.appAppearance.colorScheme)
        }
        .sheet(isPresented: $showSnippetsManager, onDismiss: {
            snippetDraftTrigger = nil
        }) {
            StudioSnippetsManagerSheet(
                library: library,
                initialCreateTrigger: snippetDraftTrigger,
                onInsertSnippet: { snippet in
                    insertSnippetDirectlyAtCaret(snippet)
                }
            )
            .preferredColorScheme(settings.appAppearance.colorScheme)
        }
        .onChange(of: editorDocumentIdentity) { _, _ in
            slashSession.resetForDocumentChange()
            slashCaretRect = nil
        }
        .onChange(of: library.remoteReloadRevision) { _, _ in
            slashSession.resetForDocumentChange()
            slashCaretRect = nil
        }
        .onChange(of: isRecording) { _, recording in
            if recording {
                slashSession.dismiss(suppressCurrentToken: false)
                slashCaretRect = nil
            }
        }
        .onChange(of: service.pages) { _, pages in
            tableRead.pauseForUserEdit(
                pages: pages,
                activeHook: service.activeHookText,
                caretAnchor: TableReadStartAnchor(pageIndex: service.currentPageIndex, rawUTF16Location: editorCaretPosition)
            )
        }
        .onChange(of: service.activeHookText) { _, hook in
            tableRead.pauseForUserEdit(
                pages: service.pages,
                activeHook: hook,
                caretAnchor: TableReadStartAnchor(pageIndex: SpeechSynthesisPlanner.activeHookPageIndex, rawUTF16Location: 0)
            )
        }
        .onChange(of: tableRead.highlight.activePageIndex) { _, pageIndex in
            guard tableRead.lifecycle.isPlaying,
                  pageIndex >= 0, pageIndex < service.pages.count,
                  pageIndex != service.currentPageIndex else { return }
            service.currentPageIndex = pageIndex
        }
        .onChange(of: activeTargetWPM) { _, newWPM in
            if !tableRead.lifecycle.isSynthesizing && tableRead.targetWPM != newWPM {
                tableRead.targetWPM = newWPM
            }
        }
        .onChange(of: settings.synthesisVoiceID) { _, _ in
            applyTableReadVoicePreferencesAndRestartIfActive()
        }
        .onChange(of: settings.appleSynthesisVoiceID) { _, _ in
            applyTableReadVoicePreferencesAndRestartIfActive()
        }
        .onChange(of: settings.preferredSynthesisProvider) { _, _ in
            applyTableReadVoicePreferencesAndRestartIfActive()
        }
        .onChange(of: tableRead.lifecycle.isEditPaused) { _, editPaused in
            if editPaused {
                TableReadTransportBar.postVoiceOverAfterHalt("Paused for edit. Press Re-read from Here to resume.")
            }
        }
        .onChange(of: tableRead.lifecycle.errorMessage) { _, message in
            if let message, !message.isEmpty {
                TableReadTransportBar.postVoiceOverAfterHalt(message)
            }
        }
        #if !APP_STORE
        .modifier(UpdateDropdownDismissalModifier(
            isDropdownOpen: $isUpdateDropdownOpen,
            isRunning: isRunning,
            isRecording: isRecording,
            showQuickComposer: showQuickComposer,
            showURLImportSheet: showURLImportSheet,
            showTakesHistory: showTakesHistory,
            showAbout: showAbout,
            showOnboarding: showOnboarding,
            directorModeEnabled: settings.directorModeEnabled,
            workspaceView: workspaceView
        ))
        #endif
    }

    private var isFloatingUpdateCardVisible: Bool {
        #if !APP_STORE
        guard !showSettings && !showOnboarding && !showQuickComposer && !hasBlockingSheetPresented && !isRunning && !isRecording else { return false }
        return activeUpdateCardModel != nil
        #else
        return false
        #endif
    }

    #if !APP_STORE
    private var activeUpdateCardModel: AppUpdateCardModel? {
        if let preview = previewUpdateCardModel {
            return preview
        }
        return updateController.cardModel(isPrompterActive: isRunning)
    }

    private var floatingUpdateCardBottomInset: CGFloat {
        let base: CGFloat = (!settings.directorModeEnabled && workspaceView == .editor) ? 58 : 20
        let hasWriteDock = tableRead.lifecycle.isSessionVisible
            && workspaceView == .editor
            && (!StudioFeatureFlags.stageLayoutEnabled || studioCoordinator.activeStage == .write)
        return hasWriteDock ? base + 48 : base
    }

    private var floatingUpdateCardTopInset: CGFloat {
        settings.directorModeEnabled ? 16 : 48
    }

    @ViewBuilder
    private var floatingUpdateCardLayer: some View {
        if let cardModel = activeUpdateCardModel {
            if isUpdateDropdownOpen {
                Color.clear
                    .ignoresSafeArea()
                    .contentShape(Rectangle())
                    .onTapGesture {
                        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                            isUpdateDropdownOpen = false
                        }
                    }
                    .zIndex(34)
                    .accessibilityHidden(true)
            }

            ZStack(alignment: .bottomTrailing) {
                Color.clear
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                AppUpdateFloatingCard(
                    model: cardModel,
                    isDropdownOpen: $isUpdateDropdownOpen,
                    palette: palette,
                    onPrimaryAction: {
                        handleUpdateCardPrimaryAction(for: cardModel)
                    },
                    onOpenChangelog: { url in
                        let safeURL = AppUpdatePolicy.sanitizedReleaseNotesURL(url, version: cardModel.version)
                        NSWorkspace.shared.open(safeURL)
                    },
                    onDismiss: {
                        isUpdateDropdownOpen = false
                        updateController.dismissReadyBanner()
                    },
                    onOpenUpdateSettings: {
                        isUpdateDropdownOpen = false
                        openSettings(tab: .about)
                    }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
            .padding(.top, floatingUpdateCardTopInset)
            .padding(.trailing, 20)
            .padding(.bottom, floatingUpdateCardBottomInset)
            .zIndex(35)
        }
    }

    private func handleUpdateCardPrimaryAction(for model: AppUpdateCardModel) {
        switch model.phase {
        case .readyToInstall:
            updateController.installStagedUpdateNow()
            revealDeferralNoticeIfPresent()
        case .updateAvailable:
            updateController.checkForUpdates()
            revealDeferralNoticeIfPresent()
        case .downloading:
            break
        }
    }

    private func revealDeferralNoticeIfPresent() {
        guard let notice = updateController.deferralNotice else { return }
        withAnimation(reduceMotion ? nil : .spring(response: 0.24, dampingFraction: 0.86)) {
            isUpdateDropdownOpen = true
        }
        AccessibilityNotification.Announcement(notice).post()
    }
    #endif

    private func openSettings(tab: SettingsTab = .general) {
        if isRecording {
            stopRecording { openSettings(tab: tab) }
            return
        }
        tableRead.stop()
        if showRambleSheet {
            DictationManager.stopAllActive()
            showRambleSheet = false
        }
        if showQuickComposer { showQuickComposer = false }
        if showURLImportSheet { showURLImportSheet = false }
        if showTakesHistory { showTakesHistory = false }
        if showWPMPopover { showWPMPopover = false }
        if showSpeakabilityPopover { showSpeakabilityPopover = false }
        #if !APP_STORE
        if isUpdateDropdownOpen { isUpdateDropdownOpen = false }
        #endif
        speakabilityFormatRequest = nil
        isTextFocused = false
        settingsInitialTab = tab
        NotificationCenter.default.post(name: .navigateSettingsTab, object: tab)
        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
            showSettings = true
        }
    }

    private func openRambleSheet(presetID: CreatorPresetID? = nil) {
        guard !showSettings, !showOnboarding, !showAbout, !hasBlockingSheetPresented, !settings.directorModeEnabled, !isRunning else { return }
        tableRead.stop()
        if isRecording {
            dictation.stop()
            clearDictationCallbacks()
        }
        showQuickComposer = false
        showTakesHistory = false
        showWPMPopover = false
        showSpeakabilityPopover = false
        #if !APP_STORE
        isUpdateDropdownOpen = false
        #endif
        speakabilityFormatRequest = nil
        isTextFocused = false
        rambleInitialPresetID = presetID ?? library.activeScript?.presetID ?? .shortsReels
        showRambleSheet = true
    }

    private func openPaceCalibration() {
        guard !showSettings, !showOnboarding, !showAbout, !hasBlockingSheetPresented, !settings.directorModeEnabled, !isRunning else { return }
        tableRead.stop()
        DictationManager.stopAllActive()
        if isRecording {
            dictation.stop()
            clearDictationCallbacks()
        }
        showQuickComposer = false
        showTakesHistory = false
        showWPMPopover = false
        showSpeakabilityPopover = false
        speakabilityFormatRequest = nil
        isTextFocused = false
        showPaceCalibration = true
    }

    private func openURLImportSheet(
        initialURL: String? = nil,
        folderID: UUID? = nil,
        inheritActiveFolderFilterWhenNil: Bool = true
    ) {
        guard !showSettings,
              !showOnboarding,
              !showAbout,
              !hasBlockingSheetPresented,
              !showKeyboardShortcutsSheet,
              !showFeatureGuideSheet,
              !showWhatMovedSheet,
              !showSnippetsManager,
              !showFolderEditorSheet,
              pendingImportRequest == nil,
              !settings.directorModeEnabled,
              !isRunning else { return }
        if isRecording {
            stopRecording {
                openURLImportSheet(
                    initialURL: initialURL,
                    folderID: folderID,
                    inheritActiveFolderFilterWhenNil: inheritActiveFolderFilterWhenNil
                )
            }
            return
        }
        tableRead.stop()
        filmAudioMeter.stop()
        showQuickComposer = false
        showTakesHistory = false
        showWPMPopover = false
        showSpeakabilityPopover = false
        #if !APP_STORE
        isUpdateDropdownOpen = false
        #endif
        speakabilityFormatRequest = nil
        isTextFocused = false
        urlImportInitialString = initialURL ?? ""
        urlImportInitialFolderID = folderID ?? (inheritActiveFolderFilterWhenNil ? activeFolderFilterID : nil)
        urlImportSessionID = UUID()
        showURLImportSheet = true
    }

    private func handleURLImportCommit(
        _ result: URLImportedScriptResult,
        folderID: UUID?,
        switchToTalkingPoints: Bool
    ) -> Bool {
        guard !isRunning else { return false }
        if service.currentFileURL != nil && service.hasUnsavedChanges {
            guard service.confirmDiscardIfNeeded() else { return false }
        }
        let created = library.createScript(
            title: result.title,
            pages: result.pages,
            presetID: activePreset?.id,
            folderID: folderID,
            pageTitles: result.pageTitles,
            inheritActiveFolderFilterWhenNil: false
        )
        if switchToTalkingPoints && result.mode == .talkingPoints {
            settings.displayMode = .talkingPoints
        }
        loadScriptIntoEditor(created)
        service.currentPageIndex = 0
        workspaceView = .editor
        selectStudioStage(.write)
        showURLImportSheet = false
        return true
    }

    private func openQuickComposer() {
        showTakesHistory = false
        showWPMPopover = false
        showSpeakabilityPopover = false
        #if !APP_STORE
        isUpdateDropdownOpen = false
        #endif
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            showQuickComposer = true
        }
    }

    private var quickComposerLayer: some View {
        QuickComposerOverlay(
            settings: settings,
            scripts: library.scripts,
            folders: library.folders,
            initialFolderID: activeFolderFilterID,
            onCreateScript: handleQuickComposerCreate,
            onSelectScript: { script in
                selectScript(script)
                workspaceView = .editor
            },
            onImportFile: {
                service.openFile()
            },
            onOpenRamble: { presetID in
                openRambleSheet(presetID: presetID)
            },
            onDismiss: dismissQuickComposer,
            onImportFromURL: { initialURL, folderID in
                openURLImportSheet(
                    initialURL: initialURL,
                    folderID: folderID,
                    inheritActiveFolderFilterWhenNil: false
                )
            }
        )
    }

    @discardableResult
    private func handleRambleSave(
        title: String,
        text: String,
        preset: CreatorPreset,
        targetWPM: Int,
        startImmediately: Bool
    ) -> Bool {
        if service.hasUnsavedChanges {
            guard service.confirmDiscardIfNeeded() else { return false }
        }
        let created = library.createScript(
            title: title,
            pages: [text],
            presetID: preset.id,
            targetWPM: targetWPM
        )
        if startImmediately {
            settings.apply(preset: preset)
        }
        loadScriptIntoEditor(created)
        workspaceView = .editor
        if startImmediately && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            pendingStartPrompterAfterRambleDismiss = true
        }
        return true
    }

    private func handleQuickComposerCreate(
        title: String,
        text: String,
        preset: CreatorPreset,
        folderID: UUID?,
        startImmediately: Bool
    ) {
        let created = library.createScript(
            title: title,
            pages: [text],
            presetID: preset.id,
            folderID: folderID
        )
        settings.apply(preset: preset)
        loadScriptIntoEditor(created)
        workspaceView = .editor
        if startImmediately && !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            DispatchQueue.main.async {
                run()
            }
        }
    }

    private func dismissQuickComposer() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
            showQuickComposer = false
        }
    }

    private func withPresentationModifiers<Content: View>(_ content: Content) -> some View {
        let dropPresented = Binding(
            get: { dropError != nil },
            set: { if !$0 { dropError = nil } }
        )
        let dictationErrorPresented = Binding(
            get: { dictation.error != nil },
            set: { if !$0 { dictation.error = nil } }
        )
        let renamePresented = Binding(
            get: { renamingScriptID != nil },
            set: { if !$0 { renamingScriptID = nil } }
        )
        let tagsPresented = Binding(
            get: { editingTagsScriptID != nil },
            set: { if !$0 { editingTagsScriptID = nil } }
        )

        return content
            .alert(dropAlertTitle, isPresented: dropPresented) {
                Button("OK") { dropError = nil }
            } message: {
                Text(dropError ?? "")
            }
            .alert("Microphone or Speech Unavailable", isPresented: dictationErrorPresented) {
                if dictation.permissionSettingsURL != nil {
                    Button("Open System Settings") {
                        dictation.openPermissionSettings()
                        dictation.error = nil
                    }
                }
                Button("OK", role: .cancel) { dictation.error = nil }
            } message: {
                Text(dictation.error ?? "")
            }
            .alert("Rename Script", isPresented: renamePresented) {
                TextField("Script title", text: $renameDraft)
                Button("Cancel", role: .cancel) { renamingScriptID = nil }
                Button("Rename") {
                    if let id = renamingScriptID {
                        library.renameScript(id: id, to: renameDraft)
                    }
                    renamingScriptID = nil
                }
            }
            .alert("Edit Script Tags", isPresented: tagsPresented) {
                TextField("e.g. YouTube, Sponsor, Q4", text: $tagsDraftText)
                Button("Cancel", role: .cancel) { editingTagsScriptID = nil }
                Button("Save") {
                    if let id = editingTagsScriptID {
                        let parsed = tagsDraftText
                            .split(separator: ",")
                            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                        library.updateTags(id: id, tags: parsed)
                    }
                    editingTagsScriptID = nil
                }
            } message: {
                Text("Separate tags with commas. Tags sync across devices via iCloud.")
            }
            .alert(
                "Delete Script Permanently?",
                isPresented: Binding(
                    get: { pendingPermanentDeleteItem != nil },
                    set: { if !$0 { pendingPermanentDeleteItem = nil } }
                ),
                presenting: pendingPermanentDeleteItem
            ) { item in
                Button("Cancel", role: .cancel) { pendingPermanentDeleteItem = nil }
                Button("Delete Permanently", role: .destructive) {
                    library.permanentlyDeleteScript(id: item.id)
                    pendingPermanentDeleteItem = nil
                }
            } message: { item in
                Text("\"\(item.script.displayTitle)\" and its rehearsal history will be permanently removed across all synced devices. This cannot be undone.")
            }
            .alert("Empty Recently Deleted?", isPresented: $showEmptyRecentlyDeletedConfirmation) {
                Button("Cancel", role: .cancel) { showEmptyRecentlyDeletedConfirmation = false }
                Button("Empty Recently Deleted", role: .destructive) {
                    library.emptyRecentlyDeleted()
                    showEmptyRecentlyDeletedConfirmation = false
                }
            } message: {
                Text("All \(library.recentlyDeletedScripts.count) recently deleted scripts and their rehearsal history will be permanently removed across all synced devices. This cannot be undone.")
            }
            .sheet(isPresented: $showFolderEditorSheet) {
                FolderEditorSheet(
                    isEditing: editingFolderID != nil,
                    name: $folderDraftName,
                    colorToken: $folderDraftColor,
                    iconName: $folderDraftIcon,
                    onCancel: {
                        showFolderEditorSheet = false
                        editingFolderID = nil
                    },
                    onSave: {
                        if let editingFolderID {
                            library.updateFolder(
                                id: editingFolderID,
                                name: folderDraftName,
                                colorToken: folderDraftColor,
                                iconName: folderDraftIcon
                            )
                        } else {
                            let created = library.createFolder(
                                name: folderDraftName,
                                colorToken: folderDraftColor,
                                iconName: folderDraftIcon
                            )
                            library.selectedFolderFilter = .folder(created.id)
                        }
                        showFolderEditorSheet = false
                        editingFolderID = nil
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(item: $pendingImportRequest) { request in
                ScriptImportOptionsSheet(
                    request: request,
                    folders: library.folders,
                    initialOptions: settings.defaultImportOptions,
                    initialFolderID: activeFolderFilterID,
                    onCancel: {
                        pendingImportRequest = nil
                    },
                    onImport: { options, targetFolderID in
                        pendingImportRequest = nil
                        executeImports(urls: [request.url], options: options, targetFolderID: targetFolderID)
                    },
                    onLinkLive: LinkedScriptFileFormat.isSupported(url: request.url) ? { writeBackEnabled, targetFolderID in
                        pendingImportRequest = nil
                        Task { @MainActor in
                            await LinkedFileActionsMac.linkURLAsNewScript(
                                request.url,
                                writeBackEnabled: writeBackEnabled,
                                presetID: activePreset?.id,
                                folderID: targetFolderID,
                                in: library,
                                onOpenScript: { linked in
                                    if linked.id != library.selectedScriptID {
                                        library.selectScript(linked)
                                    }
                                    loadScriptIntoEditor(linked)
                                    workspaceView = .editor
                                },
                                onError: { title, message in
                                    dropAlertTitle = title
                                    dropError = message
                                }
                            )
                        }
                    } : nil
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showAbout) {
                AboutView()
                    .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showOnboarding) {
                CreatorOnboardingView(
                    onApplyPreset: { preset in
                        let keepClassic = settings.listeningMode == .classic
                        settings.apply(preset: preset, preserveClassicFallback: keepClassic)
                        if service.currentFileURL == nil {
                            library.updateActiveMetadata(
                                targetWPM: settings.effectiveTargetWPM(for: preset),
                                presetID: .some(preset.id)
                            )
                        }
                    },
                    onNextAction: { action in
                        switch action {
                        case .writeScript:
                            workspaceView = .editor
                        case .importScript:
                            service.openFile()
                        case .rambleIdea:
                            openRambleSheet(presetID: activePreset?.id ?? .shortsReels)
                        case .setupRig:
                            openSettings(tab: .director)
                        }
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(
                isPresented: $showRambleSheet,
                onDismiss: {
                    if pendingStartPrompterAfterRambleDismiss {
                        pendingStartPrompterAfterRambleDismiss = false
                        run()
                    } else if pendingOpenModelsSettingsAfterRambleDismiss {
                        pendingOpenModelsSettingsAfterRambleDismiss = false
                        openSettings(tab: .models)
                    }
                }
            ) {
                RambleCaptureSheet(
                    settings: settings,
                    initialPresetID: rambleInitialPresetID,
                    onSaveScript: handleRambleSave,
                    onOpenSpeechModelsSettings: {
                        pendingOpenModelsSettingsAfterRambleDismiss = true
                    },
                    onDismiss: {
                        showRambleSheet = false
                    }
                )
            }
            .sheet(isPresented: $showPaceCalibration) {
                PaceCalibrationSheet(settings: settings) { calibratedWPM in
                    let previous = settings.applyCalibratedBaselineWPM(
                        calibratedWPM,
                        activePresetID: library.activeScript?.presetID
                    )
                    library.applyCalibratedBaselineWPM(calibratedWPM, previousBaselineWPM: previous)
                }
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(
                isPresented: $showURLImportSheet,
                onDismiss: {
                    urlImportInitialString = ""
                    urlImportInitialFolderID = nil
                    if openQuickComposerAfterURLImportDismiss {
                        openQuickComposerAfterURLImportDismiss = false
                        if !isRunning && !settings.directorModeEnabled && !showSettings {
                            openQuickComposer()
                        }
                    }
                }
            ) {
                let importDefaults = settings.defaultImportOptions
                URLImportSheetView(
                    initialURLString: urlImportInitialString,
                    initialFolderID: urlImportInitialFolderID,
                    defaultSplitHeadings: importDefaults.splitMarkdownHeadings,
                    defaultPreserveBold: importDefaults.preserveBoldEmphasis,
                    targetWPM: library.activeScript?.targetWPM ?? settings.effectiveBaselineWPM,
                    folders: library.folders,
                    currentDisplayMode: settings.displayMode,
                    onCancel: {
                        showURLImportSheet = false
                    },
                    onPasteManually: {
                        openQuickComposerAfterURLImportDismiss = true
                        showURLImportSheet = false
                    },
                    onCommitImport: { result, folderID, switchToTalkingPoints in
                        handleURLImportCommit(
                            result,
                            folderID: folderID,
                            switchToTalkingPoints: switchToTalkingPoints
                        )
                    }
                )
                .id(urlImportSessionID)
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(item: $activeAICopilotAction) { action in
                let targetScriptID = library.selectedScriptID
                let targetPageIndex = service.currentPageIndex
                let capturedOriginal = currentText.wrappedValue
                AIScriptCopilotSheet(
                    action: action,
                    scriptTitle: activeEditorTitle,
                    originalText: capturedOriginal,
                    targetWPM: activeTargetWPM,
                    presetName: activePreset?.name ?? "YouTube Video",
                    speakabilityDiagnostics: speakabilityReport.diagnostics,
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette,
                    onApply: { proposed in
                        guard !isRunning, !isRecording, !service.directorIsReading else { return }
                        if action == .draftFromBrief {
                            let derivedTitle = RambleScriptEngine.deriveTitle(from: proposed)
                            let created = library.createScript(
                                title: derivedTitle,
                                pages: [proposed],
                                presetID: activePreset?.id
                            )
                            loadScriptIntoEditor(created)
                            workspaceView = .editor
                            studioCoordinator.activeStage = .write
                        } else {
                            applyAIScriptRewriteWithUndo(
                                proposedText: proposed,
                                previousText: capturedOriginal,
                                targetScriptID: targetScriptID,
                                targetPageIndex: targetPageIndex,
                                actionTitle: action.title
                            )
                        }
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showAIHookSuggestions) {
                let targetScriptID = library.selectedScriptID
                AIHookSuggestionsSheet(
                    scriptTitle: activeEditorTitle,
                    scriptText: service.pages.joined(separator: "\n\n"),
                    existingHooks: service.hookVariants,
                    targetWPM: activeTargetWPM,
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette,
                    onInsertHooks: { newHooks in
                        guard !isRunning,
                              !isRecording,
                              !service.directorIsReading,
                              library.selectedScriptID == targetScriptID else { return }
                        var merged = service.hookVariants
                        for hook in newHooks {
                            if let emptyIdx = merged.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                                merged[emptyIdx] = hook
                            } else if merged.count < DanteScript.maxHookVariantsCount {
                                merged.append(hook)
                            } else {
                                break
                            }
                        }
                        let targetIdx = max(0, merged.count - 1)
                        if library.updateActiveHookVariants(merged, activeIndex: targetIdx, immediateDiskWrite: true) {
                            service.hookVariants = merged
                            service.activeHookVariantIndex = targetIdx
                        }
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showAIPronunciationSuggestions) {
                let targetScriptID = library.selectedScriptID
                let existingTerms = Set(
                    library.pronunciationDictionary.activeEntries
                        .filter { $0.scope == .personal || $0.scope == .project(targetScriptID) }
                        .map(\.term)
                )
                AIPronunciationSuggestionsSheet(
                    scriptText: service.pages.joined(separator: "\n\n"),
                    localeIdentifier: effectiveSpeechLocaleIdentifier,
                    existingTerms: existingTerms,
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette,
                    onImportEntries: { suggestions in
                        guard !isRunning, !service.directorIsReading else { return }
                        var updated = library.pronunciationDictionary
                        let scope: PronunciationScope = .project(targetScriptID)
                        for item in suggestions {
                            updated.upsert(item.toPronunciationEntry(
                                localeIdentifier: effectiveSpeechLocaleIdentifier,
                                scope: scope
                            ))
                        }
                        library.savePronunciationDictionary(updated)
                        service.refreshPronunciationHintsForActiveSession()
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showAIPacingCritique) {
                AIPacingCritiqueSheet(
                    scriptText: service.pages.joined(separator: "\n\n"),
                    targetWPM: activeTargetWPM,
                    speakabilitySummary: "\(speakabilityReport.metrics.gradeLabel) (\(speakabilityReport.metrics.issueCount) issues)",
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showAITitleGenerator) {
                let targetScriptID = library.selectedScriptID
                let currentPackaging = library.activeScript?.packaging
                AITitleGeneratorSheet(
                    scriptText: service.pages.joined(separator: "\n\n"),
                    viewerPromise: currentPackaging?.viewerPromise ?? "",
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette,
                    onAddWorkingTitles: { newTitles in
                        guard !isRunning, !isRecording, !service.directorIsReading else { return }
                        guard let targetScript = library.allScriptsSnapshot.first(where: { $0.id == targetScriptID && !$0.isDeleted }) else {
                            return
                        }
                        var updated = targetScript.packaging ?? ScriptPackaging()
                        var titles = updated.workingTitles
                        for title in newTitles {
                            let clean = ScriptPackaging.sanitizeWorkingTitle(title)
                            guard !clean.isEmpty,
                                  !titles.contains(where: { $0.caseInsensitiveCompare(clean) == .orderedSame }) else { continue }
                            if let emptyIdx = titles.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                                titles[emptyIdx] = clean
                            } else if titles.count < ScriptPackaging.maxWorkingTitlesCount {
                                titles.append(clean)
                            } else {
                                break
                            }
                        }
                        updated.workingTitles = titles
                        _ = library.updatePackaging(forScriptID: targetScriptID, packaging: updated, immediateDiskWrite: true)
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showThumbnailStudio) {
                let targetScriptID = library.selectedScriptID
                let currentPackaging = library.activeScript?.packaging
                ThumbnailStudioSheet(
                    scriptID: targetScriptID,
                    scriptText: service.pages.joined(separator: "\n\n"),
                    workingTitle: currentPackaging?.chosenWorkingTitle ?? activeEditorTitle,
                    viewerPromise: currentPackaging?.viewerPromise ?? "",
                    existingThumbnailAssetID: currentPackaging?.thumbnailAssetID,
                    thumbnailStore: library.thumbnailStore,
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette,
                    onAttachWinningThumbnailData: { jpegData in
                        guard !isRunning, !isRecording, !service.directorIsReading else {
                            throw CancellationError()
                        }
                        _ = try await library.attachThumbnail(
                            data: jpegData,
                            toScriptID: targetScriptID,
                            abortIfDeselected: false
                        )
                    }
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showPublishPack) {
                let targetScriptID = library.selectedScriptID
                let currentPackaging = library.activeScript?.packaging
                let liveTake = (service.lastTakeRecord?.scriptID == targetScriptID) ? service.lastTakeRecord : nil
                let fallbackEntryID = takeHistoryStore.entries.first(where: { $0.scriptID == targetScriptID })?.id
                let historyStore = takeHistoryStore
                let scopedTerms = library.pronunciationDictionary.activeEntries
                    .filter { $0.scope == .personal || $0.scope == .project(targetScriptID) }
                    .map(\.term)
                PublishPackSheet(
                    scriptID: targetScriptID,
                    scriptText: service.pages.joined(separator: "\n\n"),
                    workingTitle: currentPackaging?.chosenWorkingTitle ?? activeEditorTitle,
                    viewerPromise: currentPackaging?.viewerPromise ?? "",
                    resolveLatestTakeRecord: {
                        if let liveTake { return liveTake }
                        guard let fallbackEntryID else { return nil }
                        return await historyStore.loadRecordOffMainActor(for: fallbackEntryID)
                    },
                    targetWPM: activeTargetWPM,
                    sourceLocaleIdentifier: effectiveSpeechLocaleIdentifier,
                    pronunciationTerms: scopedTerms,
                    thumbnailStore: library.thumbnailStore,
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showFormatsAndAudits) {
                let targetScriptID = library.selectedScriptID
                let currentPackaging = library.activeScript?.packaging
                FormatAndAuditSheet(
                    scriptID: targetScriptID,
                    scriptText: service.pages.joined(separator: "\n\n"),
                    workingTitle: currentPackaging?.chosenWorkingTitle ?? activeEditorTitle,
                    winningThumbnailAssetID: currentPackaging?.thumbnailAssetID,
                    thumbnailStore: library.thumbnailStore,
                    snapshot: settings.geminiSettingsSnapshot,
                    palette: palette
                )
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
    }

    private func applyAIScriptRewriteWithUndo(
        proposedText: String,
        previousText: String,
        targetScriptID: UUID,
        targetPageIndex: Int,
        actionTitle: String,
        announceUndoToast: Bool = true
    ) {
        guard !isRunning,
              !isRecording,
              !service.directorIsReading,
              library.selectedScriptID == targetScriptID,
              targetPageIndex >= 0,
              targetPageIndex < service.pages.count else {
            return
        }
        service.currentPageIndex = targetPageIndex
        currentText.wrappedValue = proposedText
        if let undoManager = windowUndoManager {
            undoManager.registerUndo(withTarget: service) { _ in
                MainActor.assumeIsolated {
                    applyAIScriptRewriteWithUndo(
                        proposedText: previousText,
                        previousText: proposedText,
                        targetScriptID: targetScriptID,
                        targetPageIndex: targetPageIndex,
                        actionTitle: actionTitle,
                        announceUndoToast: false
                    )
                }
            }
            undoManager.setActionName(actionTitle)
        }
        if announceUndoToast {
            showTrashNotice(
                message: "Applied \(actionTitle).",
                restoreScriptID: nil,
                undoAIAction: {
                    if let undoManager = windowUndoManager,
                       undoManager.canUndo,
                       undoManager.undoActionName == actionTitle {
                        undoManager.undo()
                    } else {
                        applyAIScriptRewriteWithUndo(
                            proposedText: previousText,
                            previousText: proposedText,
                            targetScriptID: targetScriptID,
                            targetPageIndex: targetPageIndex,
                            actionTitle: actionTitle,
                            announceUndoToast: false
                        )
                    }
                    dismissTrashNotice()
                }
            )
        }
    }

    private var framingModalState: StudioFilmFramingGate.ModalState {
        StudioFilmFramingGate.ModalState(
            showSettings: showSettings,
            showOnboarding: showOnboarding,
            showAbout: showAbout,
            showQuickComposer: showQuickComposer,
            showRambleSheet: showRambleSheet,
            showURLImportSheet: showURLImportSheet,
            showPaceCalibration: showPaceCalibration,
            showRehearsalStudio: showRehearsalStudio,
            showPronunciationEditor: showPronunciationEditor,
            showVoiceoverStudio: showVoiceoverStudio,
            showTakesHistory: showTakesHistory,
            showSnippetsManager: showSnippetsManager,
            showFolderEditorSheet: showFolderEditorSheet,
            hasPendingImportRequest: pendingImportRequest != nil,
            showKeyboardShortcutsSheet: showKeyboardShortcutsSheet,
            showWhatMovedSheet: showWhatMovedSheet,
            showFeatureGuideSheet: showFeatureGuideSheet,
            showPackagingThumbnailLightbox: showPackagingThumbnailLightbox,
            showAIScriptSheet: hasActiveAISheet
        )
    }

    private var isFilmFramingEligible: Bool {
        StudioFilmFramingGate.isEligibleForFilmPreflight(
            isInEditor: workspaceView == .editor,
            isOnFilmStage: studioCoordinator.activeStage == .film,
            isRunning: isRunning,
            isRecording: isRecording,
            isDirectorModeEnabled: settings.directorModeEnabled,
            modals: framingModalState
        )
    }

    private func withLifecycleModifiers<Content: View>(_ content: Content) -> some View {
        let withNotifications = withNotificationModifiers(content)
        let withScriptState = withScriptStateModifiers(withNotifications)
        return withSpeakabilityModifiers(withScriptState)
            .onChange(of: showSettings) { _, isPresented in
                if isPresented {
                    filmAudioMeter.stop()
                }
            }
            .onChange(of: service.isPrompterActive) { _, isActive in
                if isActive {
                    filmAudioMeter.stop()
                    showPackagingThumbnailLightbox = false
                }
            }
            .onChange(of: activePackagingSnapshot?.thumbnailAssetID) { _, newAssetID in
                if newAssetID == nil {
                    showPackagingThumbnailLightbox = false
                }
            }
            .onChange(of: isFilmFramingEligible) { _, eligible in
                if !eligible {
                    MacCameraSessionCoordinator.shared.stop(
                        owner: .filmPreflight,
                        reason: .filmStageIneligible
                    )
                }
            }
            .onChange(of: workspaceView) { oldView, newView in
                if oldView == .library && newView == .editor && studioCoordinator.activeStage == .write {
                    editorFocusRequestID = UUID()
                }
            }
            .onChange(of: studioCoordinator.stageBlockedNotice) { _, notice in
                if let notice, !notice.isEmpty {
                    postAccessibilityAnnouncement(notice)
                }
            }
            .onDisappear {
                tableRead.stop()
                filmAudioMeter.stop()
                MacCameraSessionCoordinator.shared.stop(
                    owner: .filmPreflight,
                    reason: .windowHidden
                )
                languageDetectionTask?.cancel()
                speakabilityAnalysisTask?.cancel()
                formatFeedbackTask?.cancel()
                formatFeedbackTask = nil
                if studioCoordinator.attachesToSharedServices {
                    service.onBeforeRemoteScriptLaunch = nil
                    service.canAutoStartPrompterFromOBS = nil
                }
                if isRecording {
                    stopRecording()
                }
            }
            .onAppear(perform: handleOnAppear)
    }

    private func withNotificationModifiers<Content: View>(_ content: Content) -> some View {
        let primary = content
            .onReceive(NotificationCenter.default.publisher(for: .startPrompter)) { _ in
                guard !showSettings, !showOnboarding, !showQuickComposer, !hasBlockingSheetPresented, !settings.directorModeEnabled, !isRunning, !isRecording, hasAnyContent else { return }
                isTextFocused = false
                run()
            }
            .onReceive(NotificationCenter.default.publisher(for: .formatForTeleprompter)) { _ in
                guard canHandleFormatShortcut else { return }
                triggerFormatForTeleprompter()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openQuickComposer)) { _ in
                guard !showSettings, !showOnboarding, !hasBlockingSheetPresented, !settings.directorModeEnabled else { return }
                if isRecording { stopRecording() }
                showTakesHistory = false
                showWPMPopover = false
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                    showQuickComposer.toggle()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openRambleComposer)) { _ in
                guard !showSettings, !showOnboarding, !showAbout, !hasBlockingSheetPresented, !settings.directorModeEnabled, !isRunning else { return }
                openRambleSheet()
            }
            .onReceive(NotificationCenter.default.publisher(for: .openTakesHistory)) { _ in
                guard !showSettings, !showOnboarding, !showAbout, !hasBlockingSheetPresented, !isRunning, !settings.directorModeEnabled else { return }
                showQuickComposer = false
                showWPMPopover = false
                showSpeakabilityPopover = false
                if workspaceView != .editor {
                    workspaceView = .editor
                    DispatchQueue.main.async {
                        showTakesHistory = true
                    }
                } else {
                    showTakesHistory.toggle()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openSettings)) { _ in
                guard !hasBlockingSheetPresented else { return }
                if showSettings {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.16)) {
                        showSettings = false
                    }
                } else {
                    openSettings(tab: .general)
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .openAbout)) { _ in
                guard !hasBlockingSheetPresented else { return }
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                showAbout = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .openOnboarding)) { _ in
                guard !hasBlockingSheetPresented else { return }
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                showOnboarding = true
            }
        return withLibraryNotificationReceivers(withStageAndHelperReceivers(primary))
    }

    private func withStageAndHelperReceivers<Content: View>(_ content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .studioWindowWillHide)) { _ in
                tableRead.stop()
                filmAudioMeter.stop()
                MacCameraSessionCoordinator.shared.stop(
                    owner: .filmPreflight,
                    reason: .windowHidden
                )
                if isRecording { stopRecording() }
                showQuickComposer = false
                showURLImportSheet = false
                showTakesHistory = false
                showWPMPopover = false
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                showAbout = false
                showPackagingThumbnailLightbox = false
                #if !APP_STORE
                isUpdateDropdownOpen = false
                #endif
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleFramingPreview)) { _ in
                if isRunning {
                    service.overlayController.toggleCameraPreview()
                    return
                }
                guard StudioFilmFramingGate.canHandleToggleFramingShortcut(
                    isRecording: isRecording,
                    isDirectorModeEnabled: settings.directorModeEnabled,
                    modals: framingModalState
                ) else { return }
                let coordinator = MacCameraSessionCoordinator.shared
                if coordinator.activeOwner == .filmPreflight && coordinator.state != .idle {
                    coordinator.stop(owner: .filmPreflight, reason: .userToggledOff)
                    return
                }
                if workspaceView != .editor || studioCoordinator.activeStage != .film {
                    selectStudioStage(.film)
                }
                if workspaceView == .editor && studioCoordinator.activeStage == .film {
                    coordinator.start(
                        owner: .filmPreflight,
                        preferredCameraUID: settings.selectedCameraUID
                    )
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .studioWindowDidReopen)) { _ in
                if showSettings {
                    showSettings = false
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleStudioSidebar)) { _ in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                    isSidebarVisible.toggle()
                    if isSidebarVisible && lastMeasuredWindowWidth < 1040 {
                        studioCoordinator.isInspectorVisible = false
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .toggleStudioInspector)) { _ in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                    studioCoordinator.toggleInspector(windowWidth: lastMeasuredWindowWidth)
                    if studioCoordinator.isInspectorVisible && lastMeasuredWindowWidth < 1040 {
                        isSidebarVisible = false
                    }
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .selectStudioStage)) { notification in
                guard let raw = notification.object as? String,
                      let stage = StudioStage(rawValue: raw) else { return }
                selectStudioStage(stage)
            }
            .onReceive(NotificationCenter.default.publisher(for: .openKeyboardShortcuts)) { _ in
                guard !hasBlockingSheetPresented else { return }
                showKeyboardShortcutsSheet = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .openFeatureGuide)) { _ in
                guard !hasBlockingSheetPresented else { return }
                showFeatureGuideSheet = true
            }
    }

    private func withLibraryNotificationReceivers<Content: View>(_ content: Content) -> some View {
        content
            .onReceive(NotificationCenter.default.publisher(for: .triggerTableRead)) { _ in
                guard !isRunning, !hasBlockingSheetPresented, !settings.directorModeEnabled,
                      tableRead.lifecycle.isSessionVisible || hasAnyContent else { return }
                toggleTableReadPlayback()
            }
            .onReceive(NotificationCenter.default.publisher(for: .stopTableRead)) { _ in
                guard tableRead.lifecycle.isSessionVisible else { return }
                tableRead.stop()
                TableReadTransportBar.postVoiceOverAfterHalt("Stopped Table Read")
            }
            .onReceive(NotificationCenter.default.publisher(for: .openRehearsalStudio)) { _ in
                guard !isRunning, !hasBlockingSheetPresented, !settings.directorModeEnabled else { return }
                tableRead.stop()
                showRehearsalStudio = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .openPronunciationEditor)) { _ in
                guard !isRunning, !hasBlockingSheetPresented, !settings.directorModeEnabled else { return }
                tableRead.stop()
                showPronunciationEditor = true
            }
            .onReceive(NotificationCenter.default.publisher(for: .openVoiceoverStudio)) { _ in
                guard !isRunning, !hasBlockingSheetPresented, !settings.directorModeEnabled, hasAnyContent else { return }
                tableRead.stop()
                showVoiceoverStudio = true
            }
            .sheet(isPresented: $showKeyboardShortcutsSheet) {
                KeyboardShortcutsSheetView()
                    .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showWhatMovedSheet) {
                WhatMovedSheetView()
                    .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showFeatureGuideSheet) {
                FeatureGuideSheetView { journey in
                    handleFeatureGuideJourney(journey)
                }
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .sheet(isPresented: $showPackagingThumbnailLightbox) {
                if let snapshot = activePackagingSnapshot, snapshot.hasThumbnail {
                    PackagingThumbnailLightboxView(
                        snapshot: snapshot,
                        thumbnailStore: library.thumbnailStore,
                        hydrationRevision: library.thumbnailHydrationRevision,
                        palette: palette,
                        onRequestHydrateThumbnail: { assetID in
                            library.hydrateThumbnailIfNeeded(assetID: assetID)
                        },
                        onClose: { showPackagingThumbnailLightbox = false }
                    )
                    .frame(minWidth: 560, idealWidth: 720, minHeight: 380, idealHeight: 460)
                    .preferredColorScheme(settings.appAppearance.colorScheme)
                } else {
                    EmptyView()
                }
            }
            .onReceive(NotificationCenter.default.publisher(for: .newScript)) { _ in
                guard !showSettings, !showOnboarding, !hasBlockingSheetPresented else { return }
                tableRead.stop()
                showSpeakabilityPopover = false
                #if !APP_STORE
                isUpdateDropdownOpen = false
                #endif
                speakabilityFormatRequest = nil
                createNewScript()
            }
            .onReceive(NotificationCenter.default.publisher(for: .importFromURL)) { _ in
                openURLImportSheet()
            }
            .onReceive(NotificationCenter.default.publisher(for: .linkLocalMarkdownFile)) { _ in
                guard service.currentFileURL == nil,
                      !showSettings, !showOnboarding, !hasBlockingSheetPresented else { return }
                if isRecording { stopRecording() }
                tableRead.stop()
                LinkedFileActionsMac.linkNewScriptFromPicker(
                    in: library,
                    presetID: activePreset?.id,
                    folderID: activeFolderFilterID,
                    onOpenScript: { linked in
                        if linked.id != library.selectedScriptID {
                            library.selectScript(linked)
                        }
                        loadScriptIntoEditor(linked)
                        workspaceView = .editor
                    },
                    onError: { title, message in
                        dropAlertTitle = title
                        dropError = message
                    }
                )
            }
    }

    private func withScriptStateModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: showSettings) { _, isShowing in
                if isShowing {
                    tableRead.stop()
                    showSpeakabilityPopover = false
                    speakabilityFormatRequest = nil
                    if isRecording {
                        stopRecording()
                    }
                }
            }
            .onChange(of: workspaceView) { _, _ in
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
            }
            .onChange(of: service.isPrompterActive) { _, active in
                updateLinkedFileDeferralState()
                if active {
                    tableRead.stop()
                    DictationManager.stopAllActive()
                    showRambleSheet = false
                    showPaceCalibration = false
                    showRehearsalStudio = false
                    showPronunciationEditor = false
                    showVoiceoverStudio = false
                    showURLImportSheet = false
                    showTakesHistory = false
                    showWPMPopover = false
                    showSpeakabilityPopover = false
                    speakabilityFormatRequest = nil
                } else if !isRecording && pendingRemoteReload {
                    applyRemoteReloadIfNeeded()
                } else if service.currentFileURL == nil,
                          let activeScript = library.activeScript,
                          service.activeScriptID == activeScript.id {
                    service.activeScriptLocaleIdentifier = activeScript.localeIdentifier
                }
            }
            .onChange(of: tableRead.lifecycle.isPlaying) { _, _ in
                updateLinkedFileDeferralState()
                if !tableRead.lifecycle.isPlaying && !tableRead.lifecycle.isSynthesizing
                    && !service.isPrompterActive && !isRecording && pendingRemoteReload {
                    applyRemoteReloadIfNeeded()
                    tableRead.handleExternalReloadWhilePaused(
                        pages: service.pages,
                        activeHook: service.activeHookText
                    )
                }
            }
            .onChange(of: tableRead.lifecycle.isSynthesizing) { _, _ in
                updateLinkedFileDeferralState()
                if !tableRead.lifecycle.isPlaying && !tableRead.lifecycle.isSynthesizing
                    && !service.isPrompterActive && !isRecording && pendingRemoteReload {
                    applyRemoteReloadIfNeeded()
                    tableRead.handleExternalReloadWhilePaused(
                        pages: service.pages,
                        activeHook: service.activeHookText
                    )
                }
            }
            .onChange(of: library.remoteReloadRevision) { _, _ in
                guard service.currentFileURL == nil else { return }
                if service.isPrompterActive || isRecording
                    || tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing {
                    pendingRemoteReload = true
                } else {
                    applyRemoteReloadIfNeeded()
                    tableRead.handleExternalReloadWhilePaused(
                        pages: service.pages,
                        activeHook: service.activeHookText
                    )
                }
            }
            .onChange(of: isRecording) { _, recording in
                updateLinkedFileDeferralState()
                if recording {
                    tableRead.stop()
                    showSpeakabilityPopover = false
                    speakabilityAnalysisTask?.cancel()
                } else {
                    if !service.isPrompterActive && pendingRemoteReload {
                        applyRemoteReloadIfNeeded()
                    }
                    scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
                }
            }
            .onChange(of: service.currentFileURL) { _, fileURL in
                tableRead.stop()
                tableRead.targetWPM = activeTargetWPM
                if fileURL != nil {
                    pendingRemoteReload = false
                }
                speakabilityFormatRequest = nil
                speakabilityFocusRequest = nil
                dismissFormatFeedbackBanner()
                scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
            }
            .onChange(of: service.activeScriptID) { _, _ in
                tableRead.stop()
                tableRead.targetWPM = activeTargetWPM
                speakabilityFormatRequest = nil
                speakabilityFocusRequest = nil
                dismissFormatFeedbackBanner()
                scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
            }
    }

    private func withSpeakabilityModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: service.currentPageText, initial: true) { _, text in
                scheduleLanguageDetection(for: text)
                scheduleSpeakabilityAnalysis(for: text, immediate: false)
            }
            .onChange(of: service.currentPageIndex) { _, newIndex in
                if isRecording {
                    stopRecording()
                }
                speakabilityFormatRequest = nil
                if speakabilityFocusRequest?.targetPageIndex != newIndex {
                    speakabilityFocusRequest = nil
                }
                dismissFormatFeedbackBanner()
                ignoredLanguageIdentifier = nil
                scheduleLanguageDetection(for: service.currentPageText)
                scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
            }
            .onChange(of: effectiveSpeechLocaleIdentifier) { _, _ in
                tableRead.stop()
                if isRecording {
                    stopRecording()
                }
                if let pending = pendingSuppressedLanguageForScript {
                    pendingSuppressedLanguageForScript = nil
                    ignoredLanguageIdentifier = pending.scriptID == library.selectedScriptID ? pending.languageCode : nil
                } else {
                    ignoredLanguageIdentifier = nil
                }
                scheduleLanguageDetection(for: service.currentPageText)
            }
            .onChange(of: settings.speakabilityMaxWordsPerSentence) { _, _ in
                scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
            }
            .onChange(of: settings.speakabilityLinterEnabled) { _, enabled in
                if !enabled {
                    speakabilityAnalysisTask?.cancel()
                    speakabilityAnalysisTask = nil
                    speakabilityReport = .empty()
                    showSpeakabilityPopover = false
                } else {
                    scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
                }
            }
    }

    private func updateLinkedFileDeferralState() {
        library.localFileSync.setDeferralReason(.prompterSession, active: service.isPrompterActive)
        library.localFileSync.setDeferralReason(.dictation, active: isRecording)
        library.localFileSync.setDeferralReason(.tableRead, active: tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing)
        library.localFileSync.setDeferralReason(.imeComposition, active: isComposingMarkedText)
    }

    private func applyRemoteReloadIfNeeded() {
        pendingRemoteReload = false
        guard service.currentFileURL == nil,
              let active = library.activeScript else { return }
        let switchingScripts = service.activeScriptID != active.id
        guard switchingScripts
                || service.pages != active.pages
                || service.pageTitles != active.pageTitles
                || service.activeScriptTitle != active.displayTitle
                || service.activeTargetWPM != active.targetWPM
                || service.activeScriptLocaleIdentifier != active.localeIdentifier
                || service.hookVariants != active.hookVariants
                || service.activeHookVariantIndex != active.clampedActiveHookVariantIndex else {
            return
        }
        service.applyActiveLibraryScript(active)
        service.pages = active.pages
        service.pageTitles = active.pageTitles
        service.savedPages = active.pages
        service.hookVariants = active.hookVariants
        service.activeHookVariantIndex = active.clampedActiveHookVariantIndex
        if switchingScripts || service.nonEmptyHookVariantCount < 2 {
            service.filmAllHookVariants = false
        }
        if service.currentPageIndex >= active.pages.count {
            service.currentPageIndex = max(0, active.pages.count - 1)
        }
    }

    private func handleOnAppear() {
        StudioOnboardingProgressEvaluator.backfillExplicitPresetSelectionIfNeeded(
            hasCompletedOnboarding: UserDefaults.standard.bool(forKey: CreatorOnboardingView.completedDefaultsKey),
            hasCompletedFirstSession: settings.hasCompletedFirstSession
        )
        if studioCoordinator.attachesToSharedServices {
            service.onRequestImportURLs = { urls in
                handleImportURLs(urls)
            }
            library.onActiveScriptUpdatedRemotely = { updated in
                guard service.currentFileURL == nil else { return }
                if service.isPrompterActive || isRecording
                    || tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing {
                    pendingRemoteReload = true
                } else {
                    loadScriptIntoEditor(updated, preservePageIndex: true)
                    tableRead.handleExternalReloadWhilePaused(
                        pages: service.pages,
                        activeHook: service.activeHookText
                    )
                }
            }
            service.onBeforeRemoteScriptLaunch = { [self] in
                DictationManager.stopAllActive()
                filmAudioMeter.stop()
                MacCameraSessionCoordinator.shared.stop(
                    owner: .filmPreflight,
                    reason: .prompterStarting
                )
                if isRecording {
                    dictation.stop()
                    clearDictationCallbacks()
                }
                if showRambleSheet {
                    showRambleSheet = false
                }
                if showPaceCalibration {
                    showPaceCalibration = false
                }
                if showPackagingThumbnailLightbox {
                    showPackagingThumbnailLightbox = false
                }
                if showURLImportSheet {
                    showURLImportSheet = false
                }
            }
        }
        if service.currentFileURL == nil,
           let active = library.activeScript {
            if service.pages.count == 1 && service.pages[0].isEmpty {
                service.pages = active.pages
                service.pageTitles = active.pageTitles
                service.savedPages = active.pages
                service.currentPageIndex = 0
                service.applyActiveLibraryScript(active)
                service.hookVariants = active.hookVariants
                service.activeHookVariantIndex = active.clampedActiveHookVariantIndex
            } else if service.activeScriptID == nil && service.pages == active.pages {
                service.pageTitles = active.pageTitles
                service.applyActiveLibraryScript(active)
                service.hookVariants = active.hookVariants
                service.activeHookVariantIndex = active.clampedActiveHookVariantIndex
            } else if service.activeScriptID == active.id {
                service.activeScriptLocaleIdentifier = active.localeIdentifier
            }
        }
        if studioCoordinator.attachesToSharedServices {
            service.canAutoStartPrompterFromOBS = { [self] in
                !showSettings
                    && !showOnboarding
                    && !showQuickComposer
                    && !hasBlockingSheetPresented
                    && !isRecording
                    && !settings.directorModeEnabled
                    && hasAnyContent
            }
            service.onOverlayDismissed = {
                TextreamService.shared.readPages.removeAll()
                restoreSessionScreenShareOverrideIfNeeded()
                guard !TextreamService.shared.launchedExternally else { return }
                NSApp.activate(ignoringOtherApps: true)
                NSApp.windows.first(where: { !($0 is NSPanel) && $0.sheetParent == nil })?.makeKeyAndOrderFront(nil)
            }
        }
        if StudioFeatureFlags.shouldForceClassicModeOnLaunch {
            settings.listeningMode = .classic
        }
        if TextreamService.shared.launchedExternally {
            DispatchQueue.main.async {
                for window in NSApp.windows where !(window is NSPanel) {
                    window.orderOut(nil)
                }
            }
        } else {
            editorFocusRequestID = UUID()
            #if !BENCHMARK
            let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            if StudioFeatureFlags.shouldResetOnboardingOnLaunch {
                UserDefaults.standard.set(false, forKey: CreatorOnboardingView.completedDefaultsKey)
                showOnboarding = true
            } else if StudioFeatureFlags.shouldSkipOnboardingOnLaunch {
                UserDefaults.standard.set(true, forKey: CreatorOnboardingView.completedDefaultsKey)
            } else if !isRunningTests && !UserDefaults.standard.bool(forKey: CreatorOnboardingView.completedDefaultsKey) {
                showOnboarding = true
            } else if !StudioFeatureFlags.shouldSuppressWhatMovedSheet
                        && UserDefaults.standard.bool(forKey: CreatorOnboardingView.completedDefaultsKey)
                        && !UserDefaults.standard.bool(forKey: StudioFeatureFlags.whatMovedSeenDefaultsKey)
                        && settings.hasCompletedFirstSession {
                showWhatMovedSheet = true
            }
            #endif
        }
        tableRead.targetWPM = activeTargetWPM
        syncTableReadConfiguration()
        scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
    }

    // MARK: - Studio Shell (Sidebar Rail + Stage Switcher + Active Stage + Inspector)

    private var studioShell: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            HStack(spacing: 0) {
                if isSidebarVisible {
                    studioSidebar
                        .frame(width: 240)
                        .background(palette.sidebarBackground)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Script library sidebar")
                        .accessibilityIdentifier("macStudioSidebarLandmark")
                }

                VStack(spacing: 0) {
                    if StudioFeatureFlags.stageLayoutEnabled {
                        StudioStageBarView(
                            scriptTitle: activeEditorTitle,
                            activeStage: studioCoordinator.activeStage,
                            isInLibrary: workspaceView == .library,
                            isSidebarVisible: isSidebarVisible,
                            isInspectorVisible: studioCoordinator.isInspectorVisible,
                            isPrompterActive: isRunning,
                            availableWidth: width - (isSidebarVisible ? 240 : 0),
                            palette: palette,
                            onToggleSidebar: {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                    isSidebarVisible.toggle()
                                    if isSidebarVisible && width < 1040 {
                                        studioCoordinator.isInspectorVisible = false
                                    }
                                }
                            },
                            onSelectStage: { stage in
                                selectStudioStage(stage)
                            },
                            onStopPrompter: {
                                stop()
                            },
                            onNewBlankScript: {
                                createNewScript()
                                studioCoordinator.activeStage = .write
                            },
                            onNewFromTemplate: { preset in
                                createScriptFromTemplate(preset)
                                studioCoordinator.activeStage = .write
                            },
                            onImportFile: {
                                if isRecording { stopRecording() }
                                service.openFile()
                            },
                            onOpenRamble: {
                                openRambleSheet()
                            },
                            onOpenCommandPalette: {
                                withAnimation(reduceMotion ? nil : .easeOut(duration: 0.16)) {
                                    showQuickComposer.toggle()
                                }
                            },
                            onToggleInspector: {
                                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                    studioCoordinator.toggleInspector(windowWidth: width)
                                    if studioCoordinator.isInspectorVisible && width < 1040 {
                                        isSidebarVisible = false
                                    }
                                }
                            },
                            onImportFromURL: {
                                openURLImportSheet()
                            },
                            onDraftWithGemini: (settings.geminiEnabled && !isRunning && !isRecording) ? {
                                tableRead.stop()
                                activeAICopilotAction = .draftFromBrief
                            } : nil
                        )
                    } else {
                        studioTopBar
                    }

                    if let blockedReason = studioCoordinator.stageBlockedNotice {
                        HStack(spacing: 8) {
                            Image(systemName: "exclamationmark.circle.fill")
                                .foregroundStyle(palette.statusWarningText)
                            Text(blockedReason)
                                .font(.caption.weight(.medium))
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            if isRunning {
                                Button("Stop Prompter") { stop() }
                                    .buttonStyle(.borderedProminent)
                                    .controlSize(.small)
                            }
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 6)
                        .background(palette.surface)
                        .overlay(alignment: .bottom) {
                            Rectangle().fill(palette.borderSubtle).frame(height: 1)
                        }
                    }

                    HStack(spacing: 0) {
                        Group {
                            switch workspaceView {
                            case .editor:
                                activeStageCanvas
                            case .library:
                                libraryCanvas
                            }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(palette.settingsCanvasBackground)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .padding(.leading, isSidebarVisible ? 0 : 8)
                        .padding(.trailing, (workspaceView == .editor && studioCoordinator.isInspectorVisible) ? 0 : 8)
                        .padding(.bottom, 8)
                        .accessibilityElement(children: .contain)
                        .accessibilityLabel("Active studio workspace")
                        .accessibilityIdentifier("macStudioMainStageLandmark")

                        if StudioFeatureFlags.stageLayoutEnabled
                            && workspaceView == .editor
                            && studioCoordinator.isInspectorVisible {
                            StudioInspectorView(
                                activeScript: library.activeScript,
                                isExternalFile: service.currentFileURL != nil,
                                externalFileName: service.currentFileURL?.lastPathComponent,
                                folders: library.folders,
                                activePreset: activePreset,
                                targetWPM: activeTargetWPM,
                                metrics: activeMetrics,
                                hookVariants: service.hookVariants,
                                linkedFileName: library.activeScript.flatMap { library.localFileSync.linkedFileDisplayName(for: $0.id) },
                                speechLocale: settings.speechLocale,
                                palette: palette,
                                onApplyPreset: { preset in applyPreset(preset) },
                                onUpdateTargetWPM: { newWPM in
                                    service.activeTargetWPM = newWPM
                                    if service.currentFileURL == nil {
                                        library.updateActiveMetadata(targetWPM: newWPM)
                                    } else {
                                        externalFileTargetWPM = newWPM
                                    }
                                },
                                onAssignFolder: { folderID in
                                    if let id = library.activeScript?.id, service.currentFileURL == nil {
                                        library.moveScript(id: id, toFolderID: folderID)
                                    }
                                },
                                onAddTag: { tag in
                                    if let active = library.activeScript, service.currentFileURL == nil {
                                        var updated = active.tags
                                        if !updated.contains(tag) {
                                            updated.append(tag)
                                            library.updateTags(id: active.id, tags: updated)
                                        }
                                    }
                                },
                                onRemoveTag: { tag in
                                    if let active = library.activeScript, service.currentFileURL == nil {
                                        let updated = active.tags.filter { $0 != tag }
                                        library.updateTags(id: active.id, tags: updated)
                                    }
                                },
                                onOpenLinkMarkdown: {
                                    NotificationCenter.default.post(name: .linkLocalMarkdownFile, object: nil)
                                },
                                onClose: {
                                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.18)) {
                                        studioCoordinator.isInspectorVisible = false
                                    }
                                },
                                packagingSnapshot: activePackagingSnapshot,
                                thumbnailStore: library.thumbnailStore,
                                thumbnailHydrationRevision: library.thumbnailHydrationRevision,
                                isPackagingDisabled: isRunning || isRecording,
                                onEditPackaging: { openPackagingEditor() },
                                onAttachThumbnailData: { data in attachThumbnailFromData(data, autoExpandOnSuccess: true) },
                                onRequestHydrateThumbnail: { assetID in library.hydrateThumbnailIfNeeded(assetID: assetID) },
                                onPackagingError: { message in showTrashNotice(message: message, restoreScriptID: nil, isWarning: true) },
                                onPreviewPackagingThumbnail: {
                                    if activePackagingSnapshot?.hasThumbnail == true {
                                        showPackagingThumbnailLightbox = true
                                    }
                                },
                                onOpenApprovalDashboard: {
                                    selectStudioStage(.review)
                                },
                                refreshRevision: publishingBundleRefreshRevision
                            )
                            .padding(.trailing, 8)
                            .padding(.bottom, 8)
                        }
                    }
                }
            }
            .onChange(of: hasActiveAISheet) { _, isActive in
                if !isActive {
                    publishingBundleRefreshRevision &+= 1
                }
            }
            .onAppear {
                lastMeasuredWindowWidth = width
                lastMeasuredWindowHeight = height
            }
            .onChange(of: width) { _, newWidth in
                lastMeasuredWindowWidth = newWidth
                if newWidth < 1040 && isSidebarVisible && studioCoordinator.isInspectorVisible {
                    studioCoordinator.isInspectorVisible = false
                }
            }
            .onChange(of: height) { _, newHeight in
                lastMeasuredWindowHeight = newHeight
            }
        }
        .overlay(alignment: .bottom) {
            if let message = trashNoticeMessage {
                HStack(spacing: 10) {
                    Image(systemName: trashNoticeRestoreScriptID != nil ? "trash" : (trashNoticeIsWarning ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"))
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(trashNoticeIsWarning ? palette.statusWarningText : palette.accentText)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    if let restoreID = trashNoticeRestoreScriptID {
                        Button("Undo") {
                            restoreDeletedScript(id: restoreID)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("macTrashUndoButton")
                    } else if trashNoticeUndoPageAction {
                        Button("Undo") {
                            if let undoManager = windowUndoManager, undoManager.canUndo {
                                undoManager.undo()
                            } else {
                                undoDeletedPage()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("macPageDeleteUndoButton")
                    } else if let undoAI = trashNoticeUndoAIAction {
                        Button("Undo") {
                            undoAI()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .accessibilityIdentifier("macAIRewriteUndoButton")
                    }
                    Button {
                        dismissTrashNotice()
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Dismiss notification")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(palette.elevatedSurface, in: Capsule())
                .overlay(Capsule().strokeBorder(palette.borderSubtle, lineWidth: 1))
                .shadow(color: Color.black.opacity(0.2), radius: 10, y: 4)
                .padding(.bottom, 18)
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .ignoresSafeArea(.container, edges: .top)
    }

    @ViewBuilder
    private var activeStageCanvas: some View {
        if !StudioFeatureFlags.stageLayoutEnabled {
            editorCanvas
        } else {
            switch studioCoordinator.activeStage {
            case .write:
                editorCanvas
            case .rehearse:
                let hardCount = max(speakabilityReport.diagnostics.count, speakabilityReport.issues.count)
                let summary: String = {
                    if hardCount == 0 { return "Reads smoothly aloud" }
                    if hardCount == 1 { return "1 line is hard to say" }
                    return "\(hardCount) lines are hard to say"
                }()
                StudioRehearseStageView(
                    scriptTitle: activeEditorTitle,
                    pages: service.pages,
                    activeHook: service.activeHookText,
                    localeIdentifier: effectiveSpeechLocaleIdentifier,
                    tableRead: tableRead,
                    settings: settings,
                    speakabilitySummary: summary,
                    hardLineCount: hardCount,
                    hasCalibratedPace: settings.hasCalibratedPace,
                    calibratedWPM: settings.calibratedBaselineWPM,
                    hasPlayableContent: hasAnyContent,
                    isExternalFile: service.currentFileURL != nil,
                    palette: palette,
                    onStartTableRead: { startTableReadPlayback() },
                    onRereadFromHere: { rereadTableReadFromHere() },
                    onEditInWriteAt: { pageIdx, utf16Loc in
                        let targetPage: Int
                        let targetLoc: Int
                        if pageIdx == SpeechSynthesisPlanner.activeHookPageIndex {
                            targetPage = 0
                            targetLoc = 0
                        } else {
                            targetPage = max(0, min(pageIdx, max(0, service.pages.count - 1)))
                            targetLoc = max(0, utf16Loc)
                        }
                        if targetPage < service.pages.count {
                            service.currentPageIndex = targetPage
                        }
                        selectStudioStage(.write)
                        speakabilityFocusRequest = SpeakabilityFocusRequest(
                            utf16Range: NSRange(location: targetLoc, length: 0),
                            diagnosticHeadline: "Table Read",
                            selectRange: false,
                            targetPageIndex: targetPage
                        )
                    },
                    onVoicePreferenceChanged: { applyTableReadVoicePreferencesAndRestartIfActive() },
                    onOpenPronunciations: {
                        tableRead.stop()
                        showPronunciationEditor = true
                    },
                    onOpenRehearsalStudio: {
                        tableRead.stop()
                        showRehearsalStudio = true
                    },
                    onOpenPaceCalibration: { openPaceCalibration() },
                    onOpenVoiceoverStudio: {
                        tableRead.stop()
                        showVoiceoverStudio = true
                    },
                    onFormatForTeleprompter: {
                        selectStudioStage(.write)
                        DispatchQueue.main.async {
                            NotificationCenter.default.post(name: .formatForTeleprompter, object: nil)
                        }
                    },
                    onAdvanceToFilm: { selectStudioStage(.film) },
                    onReturnToWrite: { selectStudioStage(.write) },
                    packagingSnapshot: activePackagingSnapshot,
                    thumbnailStore: library.thumbnailStore,
                    thumbnailHydrationRevision: library.thumbnailHydrationRevision,
                    onEditPackaging: (isRunning || isRecording) ? nil : { openPackagingEditor() },
                    onRequestHydrateThumbnail: { assetID in library.hydrateThumbnailIfNeeded(assetID: assetID) },
                    onRewriteHardLinesWithAI: settings.geminiEnabled ? {
                        tableRead.stop()
                        activeAICopilotAction = .rewriteHardLines
                    } : nil,
                    onExtractPronunciationsWithAI: settings.geminiEnabled ? {
                        tableRead.stop()
                        showAIPronunciationSuggestions = true
                    } : nil,
                    onCritiquePacingWithAI: settings.geminiEnabled ? {
                        tableRead.stop()
                        showAIPacingCritique = true
                    } : nil
                )
            case .film:
                StudioFilmStageView(
                    scriptTitle: activeEditorTitle,
                    metrics: activeMetrics,
                    pageCount: service.pages.count,
                    settings: settings,
                    audioMeter: filmAudioMeter,
                    cameraCoordinator: MacCameraSessionCoordinator.shared,
                    isPrompterActive: isRunning,
                    isRecordingDictation: isRecording,
                    hasPlayableContent: hasAnyContent,
                    isOBSTwoWayArmed: isOBSTwoWayArmed,
                    isOBSConnected: service.obsClient.state.isConnected,
                    browserViewerCount: service.browserServer.connectedClients,
                    directorClientCount: service.directorServer.connectedClients,
                    showOnScreenShareThisTakeOnly: $showOnScreenShareThisTakeOnly,
                    startHelpText: startPrompterHelpText,
                    palette: palette,
                    onStartOrStopPrompter: {
                        if isRunning {
                            stop()
                        } else {
                            run()
                        }
                    },
                    onOpenSettingsTab: { tab in openSettings(tab: tab) },
                    onBackToWrite: { selectStudioStage(.write) },
                    packagingSnapshot: activePackagingSnapshot,
                    thumbnailStore: library.thumbnailStore,
                    thumbnailHydrationRevision: library.thumbnailHydrationRevision,
                    onEditPackaging: { openPackagingEditor() },
                    onRequestHydrateThumbnail: { assetID in library.hydrateThumbnailIfNeeded(assetID: assetID) }
                )
            case .review:
                StudioReviewStageView(
                    takeHistoryStore: takeHistoryStore,
                    settings: settings,
                    scriptID: service.activeScriptID,
                    scriptTitle: activeEditorTitle,
                    latestTakeRecord: service.lastTakeRecord,
                    palette: palette,
                    onRequestExport: { record, format, fps, baseTitle, takeNumber in
                        DispatchQueue.main.async {
                            TextreamService.shared.exportTake(
                                record,
                                format: format,
                                frameRate: fps,
                                suggestedBaseTitle: baseTitle,
                                takeNumber: takeNumber
                            )
                        }
                    },
                    onFilmAnotherTake: { selectStudioStage(.film) },
                    onEditScript: { selectStudioStage(.write) },
                    scriptText: service.pages.joined(separator: "\n\n"),
                    workingTitle: library.activeScript?.normalizedPackaging?.chosenWorkingTitle ?? activeEditorTitle,
                    winningThumbnailAssetID: library.activeScript?.normalizedPackaging?.thumbnailAssetID,
                    thumbnailStore: library.thumbnailStore,
                    refreshRevision: publishingBundleRefreshRevision,
                    onOpenThumbnailStudio: settings.geminiSettingsSnapshot.isEnabled ? {
                        showThumbnailStudio = true
                    } : nil,
                    onOpenTitleGenerator: settings.geminiSettingsSnapshot.isEnabled ? {
                        showAITitleGenerator = true
                    } : nil,
                    onOpenPublishPack: settings.geminiSettingsSnapshot.isEnabled ? {
                        showPublishPack = true
                    } : nil,
                    onOpenFormatsAndAudits: {
                        showFormatsAndAudits = true
                    }
                )
            }
        }
    }

    private var activePackagingSnapshot: PackagingReferenceSnapshot? {
        guard service.currentFileURL == nil else { return nil }
        return PackagingReferenceSnapshot(packaging: library.activeScript?.normalizedPackaging)
    }

    private var isCompactPackagingHeight: Bool {
        let editorWidth = lastMeasuredWindowWidth - (isSidebarVisible ? 240 : 0) - (studioCoordinator.isInspectorVisible ? 268 : 0)
        return editorWidth < 560 || lastMeasuredWindowHeight < 620
    }

    private func openPackagingEditor() {
        guard !isRunning && !isRecording else { return }
        selectStudioStage(.write, focusEditor: false)
        guard studioCoordinator.activeStage == .write else { return }
        isPackagingHeaderExpanded = true
        packagingFocusRequestID = UUID()
    }

    private func attachThumbnailFromURL(_ url: URL, autoExpandOnSuccess: Bool = false) {
        guard !isRunning && !isRecording else {
            let msg = "Stop the prompter before changing thumbnails."
            showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
            LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            return
        }
        guard service.currentFileURL == nil else {
            let msg = "Import this external .dante file into your library to attach a thumbnail."
            showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
            LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            return
        }
        let targetID = library.selectedScriptID
        Task { @MainActor in
            do {
                _ = try await library.attachThumbnail(fromFileURL: url, toScriptID: targetID)
                if autoExpandOnSuccess && !isPackagingHeaderExpanded {
                    isPackagingHeaderExpanded = true
                }
                LinkedFileActionsMac.postVoiceOverAnnouncement("Thumbnail attached", highPriority: false)
            } catch is CancellationError {
                return
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
                LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            }
        }
    }

    private func attachThumbnailFromData(_ data: Data, autoExpandOnSuccess: Bool = false) {
        guard !isRunning && !isRecording else {
            let msg = "Stop the prompter before changing thumbnails."
            showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
            LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            return
        }
        guard service.currentFileURL == nil else {
            let msg = "Import this external .dante file into your library to attach a thumbnail."
            showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
            LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            return
        }
        let targetID = library.selectedScriptID
        Task { @MainActor in
            do {
                _ = try await library.attachThumbnail(data: data, toScriptID: targetID)
                if autoExpandOnSuccess && !isPackagingHeaderExpanded {
                    isPackagingHeaderExpanded = true
                }
                LinkedFileActionsMac.postVoiceOverAnnouncement("Thumbnail attached", highPriority: false)
            } catch is CancellationError {
                return
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
                LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            }
        }
    }

    private func selectStudioStage(_ target: StudioStage, focusEditor: Bool = true) {
        if workspaceView != .editor {
            workspaceView = .editor
        }
        // Any stage -> Film enforces `#101a` acoustic drain if playing/synthesizing/draining (`FAIL-6`, `SEC-2`)
        if target == .film && (tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing || AudioRoutingCoordinator.shared.isAcousticDrainPending) {
            tableRead.handoffToTeleprompter {
                _ = studioCoordinator.transition(
                    to: .film,
                    isPrompterActive: isRunning,
                    isDictationFinalizing: dictation.isFinalizing
                )
            }
            return
        }
        _ = studioCoordinator.transition(
            to: target,
            isPrompterActive: isRunning,
            isDictationFinalizing: dictation.isFinalizing,
            onBeforeTransition: {
                filmAudioMeter.stop()
                if target != .film {
                    MacCameraSessionCoordinator.shared.stop(
                        owner: .filmPreflight,
                        reason: .filmStageIneligible
                    )
                }
                // Preserve Table Read across Write <-> Rehearse; stop cleanly when entering Film (paused) or Review (`MNT-5`)
                if target != .rehearse && target != .write {
                    tableRead.stop()
                }
                if target == .write && focusEditor {
                    editorFocusRequestID = UUID()
                }
            }
        )
    }

    private func resolvedTableReadScriptID() -> UUID {
        if let activeID = service.activeScriptID, service.currentFileURL == nil {
            return activeID
        }
        if let fileURL = service.currentFileURL {
            // Collision-resistant deterministic external-file UUID via SHA-256 (`FAIL-8`)
            let digest = SHA256.hash(data: Data(fileURL.standardizedFileURL.path.utf8))
            let bytes = Array(digest.prefix(16))
            return UUID(uuid: (
                bytes[0], bytes[1], bytes[2], bytes[3],
                bytes[4], bytes[5], bytes[6], bytes[7],
                bytes[8], bytes[9], bytes[10], bytes[11],
                bytes[12], bytes[13], bytes[14], bytes[15]
            ))
        }
        return library.selectedScriptID
    }

    private func syncTableReadConfiguration() {
        tableRead.localeIdentifier = effectiveSpeechLocaleIdentifier
        tableRead.selectedVoiceID = settings.synthesisVoiceID
        tableRead.selectedAppleVoiceID = settings.appleSynthesisVoiceID
        tableRead.preferredProvider = settings.preferredSynthesisProvider
        tableRead.onTargetWPMChanged = { newWPM in
            persistTableReadTargetWPM(newWPM)
        }
    }

    private func persistTableReadTargetWPM(_ newWPM: Int) {
        let clamped = ScriptMetrics.clampedWPM(newWPM)
        service.activeTargetWPM = clamped
        if service.currentFileURL == nil {
            library.updateActiveMetadata(targetWPM: clamped)
        } else {
            externalFileTargetWPM = clamped
        }
    }

    private func toggleTableReadPlayback() {
        if tableRead.lifecycle.isPlaying {
            tableRead.togglePlayPause()
            TableReadTransportBar.postVoiceOverAfterHalt("Paused Table Read")
            return
        }
        if tableRead.lifecycle.isPaused || tableRead.lifecycle.isEditPaused || tableRead.lifecycle.isExternalReloadStale {
            syncTableReadConfiguration()
            if tableRead.lifecycle.isEditPaused || tableRead.lifecycle.isExternalReloadStale {
                rereadTableReadFromHere()
            } else {
                tableRead.togglePlayPause()
            }
            return
        }
        if tableRead.lifecycle.isSynthesizing {
            tableRead.stop()
            TableReadTransportBar.postVoiceOverAfterHalt("Stopped Table Read")
            return
        }
        startTableReadPlayback()
    }

    private func startTableReadPlayback() {
        guard hasAnyContent else { return }
        filmAudioMeter.stop()
        if isRecording { stopRecording() }
        showSpeakabilityPopover = false
        speakabilityFormatRequest = nil
        syncTableReadConfiguration()
        tableRead.startTableRead(
            scriptID: resolvedTableReadScriptID(),
            pages: service.pages,
            dictionary: library.pronunciationDictionary,
            targetWPM: activeTargetWPM,
            activeHook: service.activeHookText
        )
    }

    private func rereadTableReadFromHere() {
        guard hasAnyContent else { return }
        filmAudioMeter.stop()
        if isRecording { stopRecording() }
        syncTableReadConfiguration()
        let fallbackAnchor: TableReadStartAnchor? =
            (tableRead.lifecycle.isExternalReloadStale || tableRead.hasCapturedEditResumeAnchor)
            ? nil
            : TableReadStartAnchor(pageIndex: service.currentPageIndex, rawUTF16Location: editorCaretPosition)
        tableRead.rereadFromHere(
            scriptID: resolvedTableReadScriptID(),
            pages: service.pages,
            activeHook: service.activeHookText,
            dictionary: library.pronunciationDictionary,
            anchor: fallbackAnchor
        )
    }

    private func applyTableReadVoicePreferencesAndRestartIfActive() {
        let changed = tableRead.localeIdentifier != effectiveSpeechLocaleIdentifier
            || tableRead.selectedVoiceID != settings.synthesisVoiceID
            || tableRead.selectedAppleVoiceID != settings.appleSynthesisVoiceID
            || tableRead.preferredProvider != settings.preferredSynthesisProvider
        syncTableReadConfiguration()
        guard changed,
              tableRead.lifecycle.isPlaying || tableRead.lifecycle.isPaused || tableRead.lifecycle.isSynthesizing else {
            return
        }
        let anchor = tableRead.currentPlaybackAnchor()
        let shouldPlay = tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing
        tableRead.startTableRead(
            scriptID: resolvedTableReadScriptID(),
            pages: service.pages,
            dictionary: library.pronunciationDictionary,
            autoPlay: shouldPlay,
            targetWPM: activeTargetWPM,
            activeHook: service.activeHookText,
            startAnchor: anchor,
            preservePausedState: !shouldPlay
        )
    }

    private func handleFeatureGuideJourney(_ journey: FeatureGuideJourney) {
        switch journey {
        case .writeAndFilm:
            workspaceView = .editor
            selectStudioStage(.write)
        case .importScript:
            if isRecording { stopRecording() }
            service.openFile()
        case .rambleIdea:
            openRambleSheet()
        case .rehearseAndPace:
            workspaceView = .editor
            selectStudioStage(.rehearse)
        case .organizeProjects:
            workspaceView = .library
            librarySegment = .all
        case .reviewAndExport:
            workspaceView = .editor
            selectStudioStage(.review)
        case .studioRig:
            openSettings(tab: .browser)
        case .dailyFastTrack:
            workspaceView = .editor
            selectStudioStage(.film)
        }
    }

    private func restoreSessionScreenShareOverrideIfNeeded() {
        showOnScreenShareThisTakeOnly = false
    }

    // MARK: - Left Navigation Rail (Screenshot 1)

    private var studioSidebar: some View {
        VStack(spacing: 0) {
            // Top bar aligned with traffic lights
            HStack(spacing: 8) {
                Spacer(minLength: 68)

                Button {
                    openQuickComposer()
                } label: {
                    Image(systemName: "magnifyingglass")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Search scripts and commands")
                .help("Quick Composer & Search (⌘K)")

                Button {
                    createNewScript()
                } label: {
                    Image(systemName: "square.and.pencil")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("New script")
                .help("New Script (⌘N)")
            }
            .padding(.horizontal, 10)
            .frame(height: 40)

            // Brand header row
            Button {
                openQuickComposer()
            } label: {
                HStack(spacing: 8) {
                    if let icon = NSImage(named: "AppIcon") {
                        Image(nsImage: icon)
                            .resizable()
                            .frame(width: 22, height: 22)
                            .clipShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
                    }
                    Text("Dante Studio")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Spacer()
                    DanteKeycapBadge(label: "⌘K", palette: palette)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dante Studio Quick Composer and Search")
            .help("Open Quick Composer & Search (⌘K)")

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    // Presets section (matching top rail section in Screenshot 1)
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Presets")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                            Spacer()
                            Menu {
                                ForEach(CreatorPreset.all) { preset in
                                    Button {
                                        applyPreset(preset)
                                    } label: {
                                        Label("\(preset.name) (\(settings.effectiveTargetWPM(for: preset)) WPM)", systemImage: preset.systemImage)
                                    }
                                }
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.textTertiary)
                                    .frame(width: 20, height: 20)
                                    .contentShape(Rectangle())
                            }
                            .menuStyle(.borderlessButton)
                            .menuIndicator(.hidden)
                            .fixedSize()
                            .help("Switch Creator Preset")
                        }
                        .padding(.horizontal, 12)

                        let currentPreset = activePreset ?? CreatorPreset.preset(for: .youtubeStudio)
                        Menu {
                            ForEach(CreatorPreset.all) { preset in
                                Button {
                                    applyPreset(preset)
                                } label: {
                                    Label("\(preset.name) · \(settings.effectiveTargetWPM(for: preset)) WPM", systemImage: preset.systemImage)
                                }
                            }
                        } label: {
                            HStack(spacing: 9) {
                                ZStack {
                                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                                        .fill(palette.accentSubtle)
                                        .frame(width: 30, height: 30)
                                    Image(systemName: currentPreset.systemImage)
                                        .font(.system(size: 13, weight: .semibold))
                                        .foregroundStyle(palette.accentText)
                                }
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(currentPreset.name)
                                        .font(.system(size: 12, weight: .semibold))
                                        .foregroundStyle(palette.textPrimary)
                                        .lineLimit(1)
                                    Text("\(settings.effectiveTargetWPM(for: currentPreset)) WPM · \(settings.listeningMode.label)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(palette.textTertiary)
                                        .lineLimit(1)
                                }
                                Spacer(minLength: 4)
                                Image(systemName: "chevron.up.chevron.down")
                                    .font(.system(size: 8.5, weight: .semibold))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 6)
                            .contentShape(Rectangle())
                        }
                        .menuStyle(.borderlessButton)
                        .menuIndicator(.hidden)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .padding(.horizontal, 10)
                    }

                    // Projects / Folders section
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Button {
                                withAnimation(.easeInOut(duration: 0.15)) {
                                    isProjectsSectionExpanded.toggle()
                                }
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: isProjectsSectionExpanded ? "chevron.down" : "chevron.right")
                                        .font(.system(size: 9, weight: .semibold))
                                        .foregroundStyle(palette.textTertiary)
                                        .frame(width: 10)
                                    Text("Projects")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(palette.textTertiary)
                                }
                            }
                            .buttonStyle(.plain)

                            Spacer()

                            Button {
                                presentCreateFolderSheet()
                            } label: {
                                Image(systemName: "folder.badge.plus")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .help("New Project Folder")
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)

                        if isProjectsSectionExpanded {
                            sidebarFolderRow(
                                title: "All Scripts",
                                icon: "tray.full",
                                tint: palette.textSecondary,
                                count: library.scriptCount(for: .all),
                                isSelected: library.selectedFolderFilter == .all && !(workspaceView == .library && librarySegment == .recentlyDeleted),
                                isDropTargeted: false
                            ) {
                                library.selectedFolderFilter = .all
                                if librarySegment == .recentlyDeleted {
                                    librarySegment = .all
                                }
                                workspaceView = .library
                            }

                            sidebarFolderRow(
                                title: "Unfiled",
                                icon: "tray",
                                tint: palette.textTertiary,
                                count: library.scriptCount(for: .unfiled),
                                isSelected: library.selectedFolderFilter == .unfiled && !(workspaceView == .library && librarySegment == .recentlyDeleted),
                                isDropTargeted: dropTargetedUnfiled
                            ) {
                                library.selectedFolderFilter = .unfiled
                                if librarySegment == .recentlyDeleted {
                                    librarySegment = .all
                                }
                                workspaceView = .library
                            }
                            .dropDestination(for: String.self) { items, _ in
                                moveDraggedScripts(items, toFolderID: nil)
                            } isTargeted: { targeted in
                                dropTargetedUnfiled = targeted
                            }

                            sidebarFolderRow(
                                title: "Recently Deleted",
                                icon: "trash",
                                tint: palette.textTertiary,
                                count: library.recentlyDeletedScripts.count,
                                isSelected: workspaceView == .library && librarySegment == .recentlyDeleted,
                                isDropTargeted: false
                            ) {
                                librarySegment = .recentlyDeleted
                                workspaceView = .library
                            }
                            .accessibilityIdentifier("macSidebarRecentlyDeletedRow")

                            ForEach(library.folders) { folder in
                                sidebarFolderRow(
                                    title: folder.name,
                                    icon: folder.iconName,
                                    tint: folder.colorToken.resolvedColor(colorScheme: colorScheme),
                                    count: library.scriptCount(for: .folder(folder.id)),
                                    isSelected: library.selectedFolderFilter == .folder(folder.id) && !(workspaceView == .library && librarySegment == .recentlyDeleted),
                                    isDropTargeted: dropTargetedFolderID == folder.id
                                ) {
                                    library.selectedFolderFilter = .folder(folder.id)
                                    if librarySegment == .recentlyDeleted {
                                        librarySegment = .all
                                    }
                                    workspaceView = .library
                                }
                                .dropDestination(for: String.self) { items, _ in
                                    moveDraggedScripts(items, toFolderID: folder.id)
                                } isTargeted: { targeted in
                                    dropTargetedFolderID = targeted ? folder.id : (dropTargetedFolderID == folder.id ? nil : dropTargetedFolderID)
                                }
                                .contextMenu {
                                    Button {
                                        presentEditFolderSheet(folder)
                                    } label: {
                                        Label("Edit Project…", systemImage: "pencil")
                                    }
                                    Divider()
                                    Button(role: .destructive) {
                                        library.deleteFolder(id: folder.id)
                                    } label: {
                                        Label("Delete Project (Keep Scripts)", systemImage: "trash")
                                    }
                                }
                            }
                        }
                    }

                    // Workspace & Scripts section
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text("Workspace")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                            Spacer()
                            Button {
                                createNewScript()
                            } label: {
                                Image(systemName: "plus")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .help("New Script (⌘N)")
                        }
                        .padding(.horizontal, 12)
                        .padding(.bottom, 4)

                        // Library nav item
                        Button {
                            workspaceView = .library
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: "square.grid.2x2")
                                    .font(.system(size: 11, weight: .medium))
                                    .foregroundStyle(workspaceView == .library ? palette.textPrimary : palette.textTertiary)
                                    .frame(width: 14)
                                Text("Scripts & Templates")
                                    .font(.system(size: 12, weight: workspaceView == .library ? .semibold : .medium))
                                    .foregroundStyle(workspaceView == .library ? palette.textPrimary : palette.textSecondary)
                                Text("\(library.scripts.count)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(palette.textTertiary)
                                Spacer()
                                if workspaceView == .library {
                                    Circle()
                                        .fill(palette.accent)
                                        .frame(width: 6, height: 6)
                                }
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .background(
                                workspaceView == .library ? palette.surfaceHover : Color.clear,
                                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                            )
                        }
                        .buttonStyle(.plain)
                        .padding(.horizontal, 8)

                        // Active script items (filtered by selected project folder, grouped by language variant)
                        let sidebarVisibleScripts = ScriptLibraryPersistence.filtered(
                            library.scripts,
                            query: "",
                            folderFilter: library.selectedFolderFilter,
                            validFolderIDs: library.validFolderIDs,
                            tag: nil
                        )
                        let sidebarGroups = library.groupedSections(
                            matchedScripts: sidebarVisibleScripts,
                            fallbackLocale: settings.speechLocale
                        ).all
                        ForEach(sidebarGroups.prefix(8)) { group in
                            let script = group.representative
                            let isSelected = workspaceView == .editor && group.variants.contains(where: { $0.id == library.selectedScriptID })
                            let activeBadge = group.badge(for: script.id, fallbackLocale: settings.speechLocale)
                            Button {
                                if selectScript(script) {
                                    workspaceView = .editor
                                }
                            } label: {
                                HStack(spacing: 8) {
                                    Image(systemName: group.isPinned ? "pin.fill" : "doc.text")
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(isSelected ? palette.accentText : palette.textTertiary)
                                        .frame(width: 14)
                                    Text(script.displayTitle)
                                        .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                                        .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                                        .lineLimit(1)
                                    if library.localFileSync.linkedScriptIDs.contains(script.id) {
                                        Image(systemName: "link")
                                            .font(.system(size: 9, weight: .semibold))
                                            .foregroundStyle(palette.accentText)
                                            .accessibilityHidden(true)
                                    }
                                    Spacer(minLength: 4)
                                    if group.isGrouped {
                                        Text("\(activeBadge)·\(group.variants.count)")
                                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                            .padding(.horizontal, 5)
                                            .padding(.vertical, 1.5)
                                            .background(
                                                isSelected ? palette.accentSubtle : palette.surface,
                                                in: Capsule()
                                            )
                                            .accessibilityHidden(true)
                                    } else if isSelected {
                                        Circle()
                                            .fill(palette.accent)
                                            .frame(width: 6, height: 6)
                                    } else {
                                        Text(script.metrics.formattedDuration)
                                            .font(.system(size: 10, design: .monospaced))
                                            .foregroundStyle(palette.textTertiary)
                                    }
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? palette.surfaceHover : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityValue(
                                [
                                    group.isGrouped
                                        ? "\(group.variants.count) linked language tracks, active \(ScriptLanguageVariants.localizedDisplayName(for: script.localeIdentifier, fallbackLocale: settings.speechLocale))"
                                        : nil,
                                    library.localFileSync.linkedScriptIDs.contains(script.id)
                                        ? "Linked to local file"
                                        : nil
                                ]
                                .compactMap { $0 }
                                .joined(separator: ", ")
                            )
                            .padding(.horizontal, 8)
                            .draggable(script.id.uuidString)
                            .contextMenu { scriptContextMenu(for: group) }
                        }

                        if sidebarGroups.count > 8 {
                            Button {
                                librarySegment = .all
                                workspaceView = .library
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "ellipsis.circle")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.accentText)
                                        .frame(width: 14)
                                    Text("Show all (\(sidebarGroups.count))")
                                        .font(.system(size: 11.5, weight: .medium))
                                        .foregroundStyle(palette.accentText)
                                    Spacer()
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                            }
                            .buttonStyle(.plain)
                            .padding(.horizontal, 8)
                            .accessibilityIdentifier("macSidebarShowAllScriptsButton")
                        }
                    }

                    // Active Script Pages section
                    if workspaceView == .editor && service.pages.count > 1 {
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Pages")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(palette.textTertiary)
                                Text("\(service.pages.count)")
                                    .font(.system(size: 10, design: .monospaced))
                                    .foregroundStyle(palette.textTertiary)
                                Spacer()
                                Button {
                                    addPage()
                                } label: {
                                    Image(systemName: "plus")
                                        .font(.system(size: 11, weight: .medium))
                                        .foregroundStyle(palette.textTertiary)
                                }
                                .buttonStyle(.plain)
                                .help("Add Page")
                            }
                            .padding(.horizontal, 12)
                            .padding(.bottom, 4)

                            ForEach(Array(service.pages.enumerated()), id: \.offset) { index, page in
                                let isCurrent = service.currentPageIndex == index
                                Button {
                                    if isRecording { stopRecording() }
                                    withAnimation(.easeInOut(duration: 0.15)) {
                                        service.currentPageIndex = index
                                    }
                                } label: {
                                    HStack(spacing: 8) {
                                        Text("\(index + 1)")
                                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                            .foregroundStyle(isCurrent ? .white : palette.textSecondary)
                                            .frame(width: 18, height: 18)
                                            .background(
                                                service.readPages.contains(index)
                                                    ? palette.statusSuccess.opacity(0.35)
                                                    : (isCurrent ? palette.accent : palette.surfaceHover),
                                                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                            )
                                        Text(service.titleForPage(at: index) ?? pagePreview(page))
                                            .font(.system(size: 11))
                                            .foregroundStyle(isCurrent ? palette.textPrimary : palette.textSecondary)
                                            .lineLimit(1)
                                        Spacer(minLength: 0)
                                    }
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(
                                        isCurrent ? palette.surfaceHover : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    )
                                }
                                .buttonStyle(.plain)
                                .padding(.horizontal, 8)
                                .contextMenu {
                                    if service.pages.count > 1 {
                                        Button(role: .destructive) {
                                            removePage(at: index)
                                        } label: {
                                            Label("Delete Page", systemImage: "trash")
                                        }
                                    }
                                }
                            }
                        }
                    }
                }
                .padding(.top, 8)
                .padding(.bottom, 12)
            }

            // Bottom "Finish setting up" checklist card (Screenshot 1 signature)
            if !settings.hasDismissedSetupChecklist && !setupChecklist.isAllComplete {
                setupChecklistCard
                    .padding(.horizontal, 10)
                    .padding(.bottom, 10)
            }

            // Bottom utility dock (Screenshot 1 bottom-left footer)
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            HStack(spacing: 6) {
                Button {
                    showAbout = true
                } label: {
                    Text("D")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(palette.textPrimary)
                        .frame(width: 24, height: 24)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .buttonStyle(.plain)
                .help("About Dante for Creators")

                Spacer()

                // iCloud Sync status & manual trigger
                Button {
                    Task {
                        await library.syncWithCloud()
                    }
                } label: {
                    Image(systemName: library.syncStatus.systemImage)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(
                            library.syncStatus == .syncing ? palette.accent : palette.textSecondary
                        )
                        .frame(width: 24, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("iCloud Sync: \(library.syncStatus.label) (Click to sync now)")

                Button {
                    if isRecording { stopRecording() }
                    service.openFile()
                } label: {
                    Image(systemName: "folder")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open script or presentation")
                .help("Open Script or Presentation (⌘O)")

                Button {
                    showOnboarding = true
                } label: {
                    Image(systemName: "sparkles")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Creator Setup Guide")
                .help("Creator Setup Guide")

                Button {
                    openSettings(tab: .general)
                } label: {
                    Image(systemName: "gearshape")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Open Settings")
                .help("Settings (⌘,)")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private var setupChecklistCard: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("Finish setting up")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                Button {
                    withAnimation(.easeOut(duration: 0.18)) {
                        settings.hasDismissedSetupChecklist = true
                    }
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 18, height: 18)
                }
                .buttonStyle(.plain)
            }

            HStack(spacing: 8) {
                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(palette.borderSubtle)
                        Capsule()
                            .fill(palette.accent)
                            .frame(width: max(6, geo.size.width * setupChecklist.progress))
                    }
                }
                .frame(height: 3)

                Text(setupChecklist.progressLabel)
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
            }

            VStack(alignment: .leading, spacing: 5) {
                ForEach(setupChecklist.steps) { step in
                    Button {
                        handleChecklistStepTap(step)
                    } label: {
                        HStack(spacing: 7) {
                            Image(systemName: step.isCompleted ? "checkmark.circle.fill" : "circle")
                                .font(.system(size: 11))
                                .foregroundStyle(step.isCompleted ? palette.accentText : palette.textTertiary)
                            Text(step.title)
                                .font(.system(size: 11))
                                .foregroundStyle(step.isCompleted ? palette.textTertiary : palette.textPrimary)
                                .strikethrough(step.isCompleted, color: palette.textTertiary)
                                .lineLimit(1)
                            Spacer(minLength: 4)
                            if step.id == CreatorSetupChecklistState.calibratePaceStepID && !step.isCompleted {
                                Text("30s")
                                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                    .foregroundStyle(palette.accentText)
                            } else if !step.isCompleted {
                                Image(systemName: "chevron.right")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.textTertiary)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isRunning && step.id != "session")
                    .accessibilityHint(checklistStepAccessibilityHint(for: step))
                    .accessibilityIdentifier(
                        step.id == CreatorSetupChecklistState.calibratePaceStepID
                            ? "macChecklistCalibratePaceButton"
                            : "macChecklistStep_\(step.id)"
                    )
                }
            }

            Button {
                if hasAnyContent {
                    run()
                } else {
                    showOnboarding = true
                }
            } label: {
                Text(hasAnyContent ? "Start your first take" : "Open Creator Setup")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                    .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
        }
        .padding(11)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func handleChecklistStepTap(_ step: CreatorSetupStep) {
        switch step.id {
        case "preset":
            showOnboarding = true
        case "guidance":
            openSettings(tab: .guidance)
        case "script":
            createNewScript()
        case "session":
            if hasAnyContent {
                run()
            } else {
                showOnboarding = true
            }
        case CreatorSetupChecklistState.calibratePaceStepID:
            openPaceCalibration()
        default:
            showOnboarding = true
        }
    }

    private func checklistStepAccessibilityHint(for step: CreatorSetupStep) -> String {
        switch step.id {
        case "preset":
            return "Opens Creator Setup to pick a format preset"
        case "guidance":
            return "Opens Voice Settings to configure Smart Follow or Classic Auto-Scroll"
        case "script":
            return "Creates a new script in the editor"
        case "session":
            return "Starts your first teleprompter take"
        case CreatorSetupChecklistState.calibratePaceStepID:
            return "Opens the 30-second speaking pace calibration test"
        default:
            return "Opens setup action"
        }
    }

    // MARK: - Top Tab & Command Chrome Bar (Screenshot 1)

    private var studioTopBar: some View {
        HStack(spacing: 8) {
            if !isSidebarVisible {
                Spacer().frame(width: 68)
            }

            Button {
                withAnimation(.easeInOut(duration: 0.18)) {
                    isSidebarVisible.toggle()
                }
            } label: {
                Image(systemName: "sidebar.left")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(isSidebarVisible ? "Hide Sidebar" : "Show Sidebar")

            // Tab pills (like "Automations" tab in Screenshot 1)
            HStack(spacing: 4) {
                topWorkspaceTab(
                    title: activeScript?.displayTitle ?? "Editor",
                    icon: "doc.text",
                    isSelected: workspaceView == .editor,
                    hasUnsavedDot: service.currentFileURL != nil && service.pages != service.savedPages
                ) {
                    workspaceView = .editor
                }

                topWorkspaceTab(
                    title: "Scripts",
                    icon: "square.grid.2x2",
                    isSelected: workspaceView == .library,
                    hasUnsavedDot: false
                ) {
                    workspaceView = .library
                }

                Button {
                    showSpeakabilityPopover = false
                    withAnimation(.easeOut(duration: 0.16)) {
                        showQuickComposer = true
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 26, height: 26)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Quick Composer (⌘K)")
            }

            Spacer(minLength: 12)

            // Quick Guidance / Engine status pill
            Button {
                openSettings(tab: .guidance)
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: settings.listeningMode.icon)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(palette.accentText)
                    Text(settings.listeningMode == .wordTracking
                         ? (settings.speechEngine == .local ? "Local AI" : languageLabel)
                         : settings.listeningMode.label)
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityValue(
                hasActiveScriptLocaleOverride
                    ? "Script language override \(languageLabel), global default \(ScriptLanguageVariants.localizedDisplayName(for: settings.speechLocale))"
                    : languageLabel
            )
            .help(
                hasActiveScriptLocaleOverride
                    ? "Script override: \(languageLabel) · Global default: \(ScriptLanguageVariants.localizedDisplayName(for: settings.speechLocale)) (Click to configure Guidance & Speech Settings)"
                    : "Configure Guidance & Speech Settings"
            )

            // Compact Cobalt-Blue Start / Stop CTA
            Button {
                if isRunning {
                    stop()
                } else {
                    run()
                }
            } label: {
                HStack(spacing: 5) {
                    Image(systemName: isRunning ? "stop.fill" : (isOBSTwoWayArmed ? "record.circle.fill" : "play.fill"))
                        .font(.system(size: 10, weight: .semibold))
                    Text(isRunning ? "Stop" : "Start")
                        .font(.system(size: 12, weight: .semibold))
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 11)
                .padding(.vertical, 5)
                .background(
                    isRunning ? palette.statusDanger : palette.accent,
                    in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .disabled((!isRunning && !hasAnyContent) || isRecording)
            .opacity((!hasAnyContent && !isRunning) || isRecording ? 0.45 : 1)
            .accessibilityLabel(
                isRunning
                    ? "Stop Prompter"
                    : (isOBSTwoWayArmed ? "Start Prompter and OBS Recording" : "Start Prompter")
            )
            .help(startPrompterHelpText)
        }
        .padding(.horizontal, 12)
        .frame(height: 40)
        .background(palette.sidebarBackground)
    }

    private func topWorkspaceTab(
        title: String,
        icon: String,
        isSelected: Bool,
        hasUnsavedDot: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textTertiary)
                if hasUnsavedDot {
                    Circle()
                        .fill(palette.statusWarning)
                        .frame(width: 5, height: 5)
                }
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                    .frame(maxWidth: 150, alignment: .leading)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isSelected ? palette.activeTabBackground : Color.clear,
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isSelected ? palette.borderSubtle : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
    }

    // MARK: - Library & Templates Canvas

    private var libraryCanvas: some View {
        VStack(spacing: 0) {
            // Page Header Row
            HStack {
                Text("Scripts")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                HStack(spacing: 8) {
                    // Inline search input
                    HStack(spacing: 6) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                        TextField("Search scripts…", text: $library.searchQuery)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12))
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 150)
                        if !library.searchQuery.isEmpty {
                            Button {
                                library.searchQuery = ""
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.textTertiary)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Clear script search")
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )

                    Menu {
                        Button {
                            if isRecording { stopRecording() }
                            service.openFile()
                        } label: {
                            Label("Import Script or Presentation…", systemImage: "square.and.arrow.down")
                        }
                        Button {
                            openURLImportSheet(folderID: activeFolderFilterID)
                        } label: {
                            Label("Import from URL…", systemImage: "globe")
                        }
                        .disabled(isRunning || settings.directorModeEnabled)
                        if service.currentFileURL == nil {
                            Divider()
                            Button {
                                NotificationCenter.default.post(name: .linkLocalMarkdownFile, object: nil)
                            } label: {
                                Label("Link Local Markdown File…", systemImage: "link")
                            }
                        }
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "square.and.arrow.down")
                                .font(.system(size: 11, weight: .medium))
                            Text("Import")
                                .font(.system(size: 11.5, weight: .medium))
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8.5, weight: .semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .foregroundStyle(palette.textPrimary)
                        .padding(.horizontal, 8)
                        .frame(height: 26)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize()
                    .accessibilityLabel("Import script from file or URL")
                    .accessibilityIdentifier("macLibraryImportMenu")
                    .help("Import file, article URL, or link local Markdown")

                    Button {
                        showSpeakabilityPopover = false
                        withAnimation(.easeOut(duration: 0.16)) {
                            showQuickComposer = true
                        }
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(palette.textPrimary)
                            .frame(width: 26, height: 26)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                    }
                    .buttonStyle(.plain)
                    .help("New Script via Quick Composer (⌘K)")
                }
            }
            .padding(.horizontal, 18)
            .frame(height: 44)
            .overlay(alignment: .bottom) {
                Rectangle().fill(palette.borderSubtle).frame(height: 1)
            }

            // Library filters
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    ForEach(LibrarySegment.allCases) { segment in
                        let isSelected = librarySegment == segment
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) {
                                librarySegment = segment
                            }
                        } label: {
                            Text(segment.label)
                                .font(.system(size: 12, weight: isSelected ? .medium : .regular))
                                .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(
                                    isSelected ? palette.activeTabBackground : palette.surface,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(isSelected ? palette.borderStrong : palette.borderSubtle, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(isSelected ? .isSelected : [])
                    }
                }

                Spacer()

                // Tag filter menu (when tags exist)
                if !library.availableTags.isEmpty {
                    Menu {
                        Button {
                            library.selectedTagFilter = nil
                        } label: {
                            HStack {
                                Text("All Tags")
                                if library.selectedTagFilter == nil { Image(systemName: "checkmark") }
                            }
                        }
                        Divider()
                        ForEach(library.availableTags, id: \.self) { tag in
                            Button {
                                library.selectedTagFilter = tag
                            } label: {
                                HStack {
                                    Text("#\(tag)")
                                    if library.selectedTagFilter?.caseInsensitiveCompare(tag) == .orderedSame {
                                        Image(systemName: "checkmark")
                                    }
                                }
                            }
                        }
                    } label: {
                        Image(systemName: library.selectedTagFilter == nil ? "tag" : "tag.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(library.selectedTagFilter == nil ? palette.textSecondary : palette.accentText)
                            .frame(width: 28, height: 28)
                            .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
                            )
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Filter by Tag")
                }

                // Preset filter menu
                Menu {
                    Button {
                        presetFilter = nil
                    } label: {
                        HStack {
                            Text("All Presets")
                            if presetFilter == nil { Image(systemName: "checkmark") }
                        }
                    }
                    Divider()
                    ForEach(CreatorPreset.all) { preset in
                        Button {
                            presetFilter = preset.id
                        } label: {
                            HStack {
                                Label(preset.name, systemImage: preset.systemImage)
                                if presetFilter == preset.id { Image(systemName: "checkmark") }
                            }
                        }
                    }
                } label: {
                    Image(systemName: presetFilter == nil ? "line.3.horizontal.decrease" : "line.3.horizontal.decrease.circle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(presetFilter == nil ? palette.textSecondary : palette.accentText)
                        .frame(width: 28, height: 28)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Filter by Creator Preset")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)

            // Active filters
            if library.selectedFolderFilter != .all || library.selectedTagFilter != nil || presetFilter != nil || !library.searchQuery.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        switch library.selectedFolderFilter {
                        case .all:
                            EmptyView()
                        case .unfiled:
                            DanteFilterPill(
                                icon: "tray",
                                field: "Project",
                                relation: "is",
                                value: "Unfiled",
                                palette: palette
                            ) {
                                library.selectedFolderFilter = .all
                            }
                        case .folder(let folderID):
                            if let folder = library.folders.first(where: { $0.id == folderID }) {
                                DanteFilterPill(
                                    icon: folder.iconName,
                                    field: "Project",
                                    relation: "is",
                                    value: folder.name,
                                    palette: palette
                                ) {
                                    library.selectedFolderFilter = .all
                                }
                            }
                        }
                        if let activeTag = library.selectedTagFilter {
                            DanteFilterPill(
                                icon: "tag",
                                field: "Tag",
                                relation: "is",
                                value: "#\(activeTag)",
                                palette: palette
                            ) {
                                library.selectedTagFilter = nil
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
                        if !library.searchQuery.isEmpty {
                            DanteFilterPill(
                                icon: "magnifyingglass",
                                field: "Query",
                                relation: "contains",
                                value: library.searchQuery,
                                palette: palette
                            ) {
                                library.searchQuery = ""
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                }
                .padding(.bottom, 10)
            }

            // Structured Table + Templates Grid
            let libraryGroups = library.groupedSections(
                matchedScripts: displayedLibraryScripts,
                fallbackLocale: settings.speechLocale
            )
            ZStack {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if librarySegment == .recentlyDeleted {
                            RecentlyDeletedScriptsView(
                                items: library.recentlyDeletedScripts,
                                palette: palette,
                                onRestore: { id in restoreDeletedScript(id: id) },
                                onRequestPermanentDelete: { item in pendingPermanentDeleteItem = item },
                                onRequestEmptyAll: { showEmptyRecentlyDeletedConfirmation = true }
                            )
                        } else {
                            if librarySegment != .templates {
                                if !libraryGroups.pinned.isEmpty {
                                    DanteSectionHeaderBand(
                                        title: "Pinned",
                                        count: libraryGroups.pinned.count,
                                        isExpanded: isPinnedSectionExpanded,
                                        onToggle: { isPinnedSectionExpanded.toggle() },
                                        palette: palette
                                    )

                                    if isPinnedSectionExpanded {
                                        ForEach(libraryGroups.pinned) { group in
                                            libraryScriptRow(group)
                                        }
                                    }
                                }

                                if librarySegment == .all {
                                    let hasActiveFilters = library.selectedFolderFilter != .all
                                        || library.selectedTagFilter != nil
                                        || presetFilter != nil
                                        || !library.searchQuery.isEmpty
                                    let shouldShowActiveSection = !libraryGroups.unpinned.isEmpty
                                        || libraryGroups.pinned.isEmpty
                                        || hasActiveFilters

                                    if shouldShowActiveSection {
                                        DanteSectionHeaderBand(
                                            title: "Active Scripts",
                                            count: libraryGroups.unpinned.count,
                                            isExpanded: isAllSectionExpanded,
                                            onToggle: { isAllSectionExpanded.toggle() },
                                            palette: palette
                                        )

                                        if isAllSectionExpanded {
                                            if libraryGroups.unpinned.isEmpty {
                                                if libraryGroups.pinned.isEmpty {
                                                    emptyLibraryRow
                                                }
                                            } else {
                                                ForEach(libraryGroups.unpinned) { group in
                                                    libraryScriptRow(group)
                                                }
                                            }
                                        }
                                    }
                                } else if libraryGroups.pinned.isEmpty {
                                    emptyLibraryRow
                                }
                            }

                            // Creator templates
                            DanteSectionHeaderBand(
                                title: "Templates",
                                count: CreatorPreset.all.count,
                                isExpanded: isTemplatesSectionExpanded,
                                onToggle: { isTemplatesSectionExpanded.toggle() },
                                palette: palette
                            )
                            .padding(.top, librarySegment == .templates ? 0 : 8)

                            if isTemplatesSectionExpanded {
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
                                .padding(10)
                            }
                        }
                    }
                    .padding(.bottom, isFloatingUpdateCardVisible ? 64 : 0)
                }

                if isDroppingInLibrary {
                    importDropOverlay
                        .allowsHitTesting(false)
                }
            }
            .onDrop(of: [.fileURL], isTargeted: $isDroppingInLibrary) { providers in
                handleDroppedFileProviders(providers)
            }
        }
    }

    private func libraryScriptRow(_ group: ScriptLibraryVariantGroup) -> some View {
        let script = group.representative
        let isHovered = hoveredScriptID == group.id
        let isActive = group.variants.contains(where: { $0.id == library.selectedScriptID })
        let preset = script.presetID.map { CreatorPreset.preset(for: $0) }
        let folder = library.folder(for: script)
        let takeCount = takeHistoryStore.takeCount(forScriptID: script.id)

        return VStack(alignment: .leading, spacing: 6) {
            Button {
                if selectScript(script) {
                    workspaceView = .editor
                }
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: preset?.systemImage ?? "doc.text")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(isActive ? palette.accentText : palette.textSecondary)
                        .frame(width: 16)

                    if group.isPinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(isActive ? palette.accentText : palette.textTertiary)
                            .accessibilityLabel("Pinned")
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(script.displayTitle)
                            .font(.system(size: 13, weight: isActive ? .medium : .regular))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                            .truncationMode(.tail)

                        if folder != nil || !script.tags.isEmpty {
                            HStack(spacing: 6) {
                                if let folder {
                                    HStack(spacing: 3) {
                                        Circle()
                                            .fill(folder.colorToken.resolvedColor(colorScheme: colorScheme))
                                            .frame(width: 6, height: 6)
                                        Text(folder.name)
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(palette.textSecondary)
                                            .lineLimit(1)
                                    }
                                }
                                ForEach(script.tags.prefix(2), id: \.self) { tag in
                                    Text("#\(tag)")
                                        .font(.system(size: 10))
                                        .foregroundStyle(palette.textTertiary)
                                        .lineLimit(1)
                                }
                                if script.tags.count > 2 {
                                    Text("+\(script.tags.count - 2)")
                                        .font(.system(size: 10, design: .monospaced))
                                        .foregroundStyle(palette.textTertiary)
                                }
                            }
                        }
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 8)

                    if !group.isGrouped, let explicitLocale = script.localeIdentifier {
                        Text(ScriptLanguageVariants.compactBadge(for: explicitLocale, fallbackLocale: settings.speechLocale))
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 2)
                            .background(palette.accentSubtle, in: Capsule())
                            .fixedSize()
                            .accessibilityLabel("Language \(ScriptLanguageVariants.localizedDisplayName(for: explicitLocale))")
                    }

                    if takeCount > 0 {
                        HStack(spacing: 3) {
                            Image(systemName: "clock.arrow.circlepath")
                                .font(.system(size: 9.5, weight: .medium))
                            Text("\(takeCount)")
                                .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        }
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2.5)
                        .background(palette.surface, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .fixedSize()
                        .accessibilityLabel("\(takeCount) saved \(takeCount == 1 ? "take" : "takes")")
                    }

                    if let preset {
                        Text(preset.shortName)
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textSecondary)
                            .lineLimit(1)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(palette.surface, in: Capsule())
                            .fixedSize()
                    }

                    Text(script.metrics.summaryLabel)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                        .frame(minWidth: 96, alignment: .trailing)

                    Text(relativeDateLabel(for: script.updatedAt))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(1)
                        .frame(minWidth: 52, alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(
                group.isGrouped
                    ? "\(script.displayTitle), \(group.variants.count) linked language tracks, \(script.metrics.summaryLabel)"
                    : "\(script.displayTitle), \(script.metrics.summaryLabel)"
            )
            .accessibilityAddTraits(isActive ? .isSelected : [])
            .accessibilityHint("Opens script in editor")

            if group.isGrouped {
                ScriptVariantBadgesStrip(
                    group: group,
                    selectedScriptID: library.selectedScriptID,
                    globalSpeechLocale: settings.speechLocale,
                    palette: palette,
                    onSelectVariant: { variant in
                        if switchToLanguageVariant(variant) {
                            workspaceView = .editor
                        }
                    }
                )
                .padding(.leading, 62)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .frame(minHeight: 44)
        .background(
            isHovered ? palette.surface : Color.clear,
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .padding(.horizontal, 8)
        .draggable(script.id.uuidString)
        .onHover { hovering in
            hoveredScriptID = hovering ? group.id : (hoveredScriptID == group.id ? nil : hoveredScriptID)
        }
        .contextMenu { scriptContextMenu(for: group) }
    }

    private var emptyLibraryRow: some View {
        HStack {
            Text("No matching scripts. Create a new script or choose a creator template below.")
                .font(.system(size: 12))
                .foregroundStyle(palette.textTertiary)
            Spacer()
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 16)
    }

    private func templateCard(_ preset: CreatorPreset) -> some View {
        Button {
            createScriptFromTemplate(preset)
        } label: {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 8) {
                    Image(systemName: preset.systemImage)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                    Text(preset.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                    Spacer()
                    Image(systemName: "arrow.up.right")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                }

                Text(preset.tagline)
                    .font(.system(size: 12))
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                HStack(spacing: 6) {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(palette.accent)
                            .frame(width: 5, height: 5)
                        Text(preset.badgeLabel(forBaseline: settings.calibratedBaselineWPM))
                            .font(.system(size: 10, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 5, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )

                    Spacer()
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 106, alignment: .topLeading)
            .background(palette.settingsCardBackground, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    // MARK: - Studio Editor Canvas

    private func jumpToSection(_ segment: SectionDurationSegment) {
        guard service.pages.indices.contains(segment.pageIndex) else { return }
        tableRead.stop()
        let expectedBase = service.activeScriptID?.uuidString ?? service.currentFileURL?.absoluteString ?? "adhoc"
        let performJump = {
            let currentBase = service.activeScriptID?.uuidString ?? service.currentFileURL?.absoluteString ?? "adhoc"
            guard currentBase == expectedBase else { return }
            let targetSegment = activeSectionBreakdown.segments.first { $0.id == segment.id } ?? segment
            guard service.pages.indices.contains(targetSegment.pageIndex) else { return }
            dictationCaretPosition = nil
            dictationHighlightRange = nil
            let targetDocIdentity = "\(currentBase):\(targetSegment.pageIndex)"
            speakabilityFocusRequest = SpeakabilityFocusRequest(
                utf16Range: targetSegment.utf16Range,
                diagnosticHeadline: targetSegment.title,
                selectRange: false,
                targetPageIndex: targetSegment.pageIndex,
                documentIdentity: targetDocIdentity
            )
            if service.currentPageIndex != targetSegment.pageIndex {
                service.currentPageIndex = targetSegment.pageIndex
            }
            if let element: Any = NSApp?.mainWindow ?? NSApp {
                let pageClause = service.pages.count > 1 ? ", page \(targetSegment.pageIndex + 1)" : ""
                let announcement = "Jumped to \(targetSegment.title)\(pageClause), \(targetSegment.spokenAccessibilityDuration)"
                NSAccessibility.post(
                    element: element,
                    notification: .announcementRequested,
                    userInfo: [
                        .announcement: announcement,
                        .priority: NSAccessibilityPriorityLevel.medium.rawValue
                    ]
                )
            }
        }
        if isRecording {
            stopRecording(followFinalText: false) {
                performJump()
            }
        } else {
            performJump()
        }
    }

    private var editorCanvas: some View {
        let breakdown = activeSectionBreakdown
        return VStack(spacing: 0) {
            editorHeaderBar

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            if let languageSuggestion {
                languageSuggestionBanner(languageSuggestion)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }

            if service.currentFileURL == nil,
               let activeID = activeScript?.id,
               library.localFileSync.linkedScriptIDs.contains(activeID),
               let linkedState = library.localFileSync.viewState(for: activeID) {
                HStack {
                    Spacer(minLength: 0)
                    LinkedFileEditorChrome(
                        viewState: linkedState,
                        compact: false,
                        maxWidth: 820,
                        actions: LinkedFileActionsMac.makeViewActions(
                            for: activeID,
                            library: library,
                            onOpenScript: { target in
                                selectScript(target)
                                workspaceView = .editor
                            },
                            onError: { title, message in
                                dropAlertTitle = title
                                dropError = message
                            }
                        ),
                        onPopoverOpened: {
                            showTakesHistory = false
                            showWPMPopover = false
                            showSpeakabilityPopover = false
                        },
                        onStatusAnnouncement: { message, highPriority in
                            LinkedFileActionsMac.postVoiceOverAnnouncement(message, highPriority: highPriority)
                        }
                    )
                    .id(activeID)
                    Spacer(minLength: 0)
                }
                .background(palette.canvasBackground)

                Rectangle()
                    .fill(palette.borderSubtle)
                    .frame(height: 1)
            }

            if service.currentFileURL == nil, let activeScript {
                ScriptPreProductionStripView(
                    scriptID: activeScript.id,
                    packaging: activeScript.packaging,
                    thumbnailStore: library.thumbnailStore,
                    hydrationRevision: library.thumbnailHydrationRevision,
                    hookVariants: service.hookVariants,
                    activeHookVariantIndex: service.activeHookVariantIndex,
                    targetWPM: activeTargetWPM,
                    filmAllHookVariants: $service.filmAllHookVariants,
                    isPackagingExpanded: $isPackagingHeaderExpanded,
                    isDisabled: isRunning || isRecording,
                    isCompactHeight: isCompactPackagingHeight,
                    palette: palette,
                    reduceMotion: reduceMotion,
                    packagingFocusRequestID: packagingFocusRequestID,
                    onConsumePackagingFocusRequest: {
                        packagingFocusRequestID = nil
                    },
                    onCommitPackaging: { ownerScriptID, nextPackaging, immediateDiskWrite in
                        _ = library.updatePackaging(
                            forScriptID: ownerScriptID,
                            packaging: nextPackaging,
                            immediateDiskWrite: immediateDiskWrite
                        )
                    },
                    onPromoteTitle: { cleanTitle in
                        _ = library.promoteWorkingTitleToScriptTitle(cleanTitle)
                    },
                    onAttachThumbnailURL: { url in
                        attachThumbnailFromURL(url, autoExpandOnSuccess: true)
                    },
                    onAttachThumbnailData: { data in
                        attachThumbnailFromData(data, autoExpandOnSuccess: true)
                    },
                    onRemoveThumbnail: {
                        library.removeThumbnail(fromScriptID: activeScript.id)
                    },
                    onRequestHydrateThumbnail: { assetID in
                        library.hydrateThumbnailIfNeeded(assetID: assetID)
                    },
                    onPackagingError: { message in
                        showTrashNotice(message: message, restoreScriptID: nil, isWarning: true)
                    },
                    onPreviewPackagingThumbnail: {
                        if activePackagingSnapshot?.hasThumbnail == true {
                            showPackagingThumbnailLightbox = true
                        }
                    },
                    onSelectHookVariant: { index in
                        guard service.hookVariants.indices.contains(index) else { return }
                        service.activeHookVariantIndex = index
                        library.updateActiveHookVariants(
                            service.hookVariants,
                            activeIndex: index,
                            immediateDiskWrite: true
                        )
                    },
                    onAddHookVariant: {
                        guard service.hookVariants.count < DanteScript.maxHookVariantsCount else { return }
                        var candidate = service.hookVariants
                        candidate.append("")
                        let newIndex = candidate.count - 1
                        guard library.updateActiveHookVariants(
                            candidate,
                            activeIndex: newIndex,
                            immediateDiskWrite: true
                        ) else { return }
                        service.hookVariants = candidate
                        service.activeHookVariantIndex = newIndex
                    },
                    onUpdateHookVariant: { index, newValue in
                        guard service.hookVariants.indices.contains(index) else { return }
                        var candidate = service.hookVariants
                        candidate[index] = newValue
                        guard library.updateActiveHookVariants(
                            candidate,
                            activeIndex: service.activeHookVariantIndex,
                            immediateDiskWrite: false
                        ) else { return }
                        service.hookVariants = candidate
                        if service.nonEmptyHookVariantCount < 2 && service.filmAllHookVariants {
                            service.filmAllHookVariants = false
                        }
                    },
                    onRemoveHookVariant: { index in
                        guard service.hookVariants.indices.contains(index) else { return }
                        var candidate = service.hookVariants
                        candidate.remove(at: index)
                        let nextIndex: Int
                        if candidate.isEmpty {
                            nextIndex = 0
                        } else if service.activeHookVariantIndex > index {
                            nextIndex = service.activeHookVariantIndex - 1
                        } else {
                            nextIndex = DanteScript.clampedHookVariantIndex(
                                service.activeHookVariantIndex,
                                count: candidate.count
                            )
                        }
                        guard library.updateActiveHookVariants(
                            candidate,
                            activeIndex: nextIndex,
                            immediateDiskWrite: true
                        ) else { return }
                        service.hookVariants = candidate
                        service.activeHookVariantIndex = nextIndex
                        if service.nonEmptyHookVariantCount < 2 {
                            service.filmAllHookVariants = false
                        }
                    },
                    onSuggestHooksWithAI: settings.geminiEnabled ? {
                        showAIHookSuggestions = true
                    } : nil,
                    onOpenAITitleGenerator: settings.geminiEnabled ? {
                        showAITitleGenerator = true
                    } : nil,
                    onOpenThumbnailStudio: settings.geminiEnabled ? {
                        showThumbnailStudio = true
                    } : nil
                )
            }

            if breakdown.shouldDisplayBar {
                HStack {
                    Spacer(minLength: 0)
                    SectionRuntimeBudgetBar(
                        breakdown: breakdown,
                        activeSegmentID: breakdown.activeSegmentID(
                            pageIndex: service.currentPageIndex,
                            caretUTF16Offset: editorCaretPosition
                        ),
                        showOverBudgetBadge: false,
                        compact: false,
                        onSelectSegment: { segment in
                            jumpToSection(segment)
                        }
                    )
                    .equatable()
                    .frame(maxWidth: 820)
                    .padding(.horizontal, 28)
                    .padding(.vertical, 6)
                    Spacer(minLength: 0)
                }
                .background(palette.canvasBackground)

                Rectangle()
                    .fill(palette.borderSubtle)
                    .frame(height: 1)
            }

            ZStack {
                HStack {
                    Spacer(minLength: 0)
                    GeometryReader { editorGeo in
                        ZStack(alignment: .topLeading) {
                            TableReadAwareMacEditor(
                                tableRead: tableRead,
                                currentPageIndex: service.currentPageIndex,
                                text: currentText,
                                font: settings.editorFont,
                                highlightRange: dictationHighlightRange,
                                caretPosition: $dictationCaretPosition,
                                editorCaretPosition: $editorCaretPosition,
                                onUserSelectionChange: {
                                    if isRecording { stopRecording() }
                                },
                                onDropImportURLs: { urls in
                                    handleImportURLs(urls)
                                },
                                onDropThumbnailURLs: { urls in
                                    handleImportURLs(urls)
                                },
                                documentIdentity: editorDocumentIdentity,
                                speakabilityDiagnostics: settings.speakabilityLinterEnabled ? speakabilityReport.diagnostics : [],
                                speakabilitySourceUTF16Length: speakabilityReport.sourceUTF16Length,
                                speakabilityHighlightsEnabled: settings.speakabilityLinterEnabled,
                                isDictating: isRecording,
                                formatRequest: speakabilityFormatRequest,
                                focusRequest: speakabilityFocusRequest,
                                onSelectionHasTextChanged: { hasSelection in
                                    editorHasSelection = hasSelection
                                },
                                onConsumeFormatRequest: { id in
                                    if speakabilityFormatRequest?.id == id {
                                        speakabilityFormatRequest = nil
                                    }
                                },
                                onFormatCompleted: { result, isSelection in
                                    handleFormatCompleted(result, isSelection: isSelection)
                                },
                                onConsumeFocusRequest: { id in
                                    if speakabilityFocusRequest?.id == id {
                                        speakabilityFocusRequest = nil
                                    }
                                },
                                onMarkedTextStateChanged: { composing in
                                    isComposingMarkedText = composing
                                    updateLinkedFileDeferralState()
                                },
                                isSlashMenuOpen: slashSession.isOpen && !isRecording && !showSnippetsManager,
                                slashInsertRequest: slashSession.pendingInsertCommand,
                                onSlashMatchChanged: { match, caretRect in
                                    slashSession.updateMatch(match)
                                    slashCaretRect = caretRect
                                    if let active = slashSession.activeMatch {
                                        slashSession.clampSelection(matchCount: library.filteredSnippets(query: active.query).count)
                                    }
                                },
                                onSlashKeyCommand: { event in
                                    handleSlashKeyCommand(event)
                                },
                                onConsumeSlashInsertRequest: { id in
                                    if slashSession.pendingInsertCommand?.id == id {
                                        slashSession.pendingInsertCommand = nil
                                    }
                                },
                                hasPendingStructuralUndo: hasPendingPageUndo || (windowUndoManager?.canUndo == true),
                                editorFocusRequestID: editorFocusRequestID,
                                onConsumeEditorFocusRequest: { id in
                                    if editorFocusRequestID == id {
                                        editorFocusRequestID = nil
                                    }
                                }
                            )

                            if let activeMatch = slashSession.activeMatch,
                               !isRecording,
                               !showSnippetsManager {
                                let matches = library.filteredSnippets(query: activeMatch.query)
                                SlashCommandPopoverView(
                                    query: activeMatch.query,
                                    matches: matches,
                                    selectedIndex: min(slashSession.selectedIndex, max(0, matches.count - 1)),
                                    caretRect: slashCaretRect,
                                    containerSize: editorGeo.size,
                                    onSelect: { snippet in
                                        slashSession.requestInsertion(of: snippet, documentIdentity: editorDocumentIdentity)
                                        slashCaretRect = nil
                                    },
                                    onCreateWithTrigger: { query in
                                        slashSession.dismiss(suppressCurrentToken: false)
                                        slashCaretRect = nil
                                        snippetDraftTrigger = query
                                        showSnippetsManager = true
                                    },
                                    onDismiss: {
                                        slashSession.dismiss()
                                        slashCaretRect = nil
                                    }
                                )
                            }
                        }
                    }
                    .frame(maxWidth: 820, maxHeight: .infinity)
                    .padding(.horizontal, 28)
                    Spacer(minLength: 0)
                }

                // Subtle post-format confirmation toast (auto-dismissing)
                if let banner = formatFeedbackBanner, !dictation.isRecording {
                    VStack {
                        Spacer()
                        HStack(spacing: 8) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.accentText)
                            Text(banner)
                                .font(.system(size: 11.5, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                            Button {
                                dismissFormatFeedbackBanner()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 9, weight: .semibold))
                                    .foregroundStyle(palette.textTertiary)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss format status")
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(palette.elevatedSurface, in: Capsule())
                        .overlay(
                            Capsule()
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .shadow(color: Color.black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 10, y: 4)
                        .padding(.bottom, (isFloatingUpdateCardVisible ? 64 : 14) + (tableRead.lifecycle.isSessionVisible ? 48 : 0))
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }

                // Centered dictation waveform pill when recording
                if dictation.isRecording {
                    VStack {
                        Spacer()
                        waveformPill
                            .padding(.bottom, 16)
                            .transition(reduceMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
                    }
                }

                // Multi-Format Document Drop Zone Overlay
                if isDroppingPresentation {
                    importDropOverlay
                }

                Color.clear
                    .contentShape(Rectangle())
                    .onDrop(of: [.fileURL], isTargeted: $isDroppingPresentation) { providers in
                        handleDroppedFileProviders(providers)
                    }
                    .allowsHitTesting(isDroppingPresentation)
            }

            // Docked single-row Table Read transport bar while active/paused/edit-paused (`#45`, `UX-3`, `API-4`)
            if tableRead.lifecycle.isSessionVisible && !isRunning {
                TableReadTransportBar(
                    tableRead: tableRead,
                    style: .compact,
                    localeIdentifier: effectiveSpeechLocaleIdentifier,
                    preferredProvider: $settings.preferredSynthesisProvider,
                    selectedKokoroVoiceID: $settings.synthesisVoiceID,
                    selectedAppleVoiceID: $settings.appleSynthesisVoiceID,
                    canStart: hasAnyContent,
                    onStartRequested: { startTableReadPlayback() },
                    onRereadFromHere: { rereadTableReadFromHere() },
                    onVoiceChanged: { applyTableReadVoicePreferencesAndRestartIfActive() }
                )
                .padding(.horizontal, 14)
                .padding(.vertical, 6)
                .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
            }

            // Bottom studio status & command strip
            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            editorFooterBar
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.2), value: isRecording)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: formatFeedbackBanner)
    }

    private func handleSlashKeyCommand(_ event: SlashCommandKeyEvent) -> Bool {
        guard let activeMatch = slashSession.activeMatch else { return false }
        let matches = library.filteredSnippets(query: activeMatch.query)
        switch event {
        case .moveUp:
            guard !matches.isEmpty else { return false }
            slashSession.moveSelection(delta: -1, matchCount: matches.count)
            return true
        case .moveDown:
            guard !matches.isEmpty else { return false }
            slashSession.moveSelection(delta: 1, matchCount: matches.count)
            return true
        case .confirm:
            guard !matches.isEmpty else {
                // Dismiss empty-state popover and let Return/Tab pass through normally to NSTextView.
                slashSession.dismiss(suppressCurrentToken: false)
                slashCaretRect = nil
                return false
            }
            let idx = min(slashSession.selectedIndex, matches.count - 1)
            slashSession.requestInsertion(of: matches[idx], documentIdentity: editorDocumentIdentity)
            slashCaretRect = nil
            return true
        case .dismiss:
            slashSession.dismiss()
            slashCaretRect = nil
            return true
        }
    }

    private func insertSnippetDirectlyAtCaret(_ snippet: StudioSnippet) {
        guard !snippet.insertionText.isEmpty else { return }
        slashSession.dismiss(suppressCurrentToken: false)
        slashCaretRect = nil
        slashSession.pendingInsertCommand = SlashSnippetInsertCommand(
            documentIdentity: editorDocumentIdentity,
            snippet: snippet
        )
    }

    private var importDropOverlay: some View {
        VStack(spacing: 8) {
            Image(systemName: "doc.badge.arrow.up")
                .font(.system(size: 28, weight: .light))
                .foregroundStyle(palette.accentText)
            Text("Drop scripts or presentations to import")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
            Text("Supports .md, .docx, .rtf, .txt, .pptx, .key, and .dante")
                .font(.system(size: 11))
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.accent, style: StrokeStyle(lineWidth: 2, dash: [8]))
                .background(palette.accentSubtle.clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous)))
        )
        .padding(14)
    }

    private var editorHeaderBar: some View {
        HStack(spacing: 8) {
            // Script title + quick rename
            Button {
                if let script = activeScript {
                    renameDraft = script.displayTitle
                    renamingScriptID = script.id
                }
            } label: {
                HStack(spacing: 5) {
                    Text(activeEditorTitle)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                    Image(systemName: "pencil")
                        .font(.system(size: 10))
                        .foregroundStyle(palette.textTertiary)
                }
                .frame(minWidth: 64, alignment: .leading)
            }
            .buttonStyle(.plain)
            .layoutPriority(-1)
            .help("Click to rename script")

            // Compact page switcher (inline pills for <=3 pages; dropdown menu for 4+ chapters/slides)
            if service.pages.count > 3 {
                Menu {
                    ForEach(Array(service.pages.enumerated()), id: \.offset) { index, page in
                        Button {
                            if isRecording { stopRecording() }
                            service.currentPageIndex = index
                        } label: {
                            HStack {
                                Text("P\(index + 1) · \(service.titleForPage(at: index) ?? pagePreview(page))")
                                if service.currentPageIndex == index {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        addPage()
                    } label: {
                        Label("Add Page", systemImage: "plus")
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text("P\(service.currentPageIndex + 1)/\(service.pages.count)")
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.textPrimary)
                        if let title = service.titleForPage(at: service.currentPageIndex) {
                            Text("· \(title)")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .frame(maxWidth: 110, alignment: .leading)
                        }
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .help("Switch chapter or page")
            } else {
                HStack(spacing: 4) {
                    ForEach(Array(service.pages.enumerated()), id: \.offset) { index, _ in
                        let isCurrent = service.currentPageIndex == index
                        Button {
                            if isRecording { stopRecording() }
                            service.currentPageIndex = index
                        } label: {
                            Text("P\(index + 1)")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(isCurrent ? palette.textPrimary : palette.textTertiary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(
                                    isCurrent ? palette.activeTabBackground : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                                        .strokeBorder(isCurrent ? palette.borderSubtle : Color.clear, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .help(service.titleForPage(at: index) ?? "Page \(index + 1)")
                    }

                    Button {
                        addPage()
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 9, weight: .semibold))
                            .foregroundStyle(palette.textTertiary)
                            .frame(width: 20, height: 20)
                    }
                    .buttonStyle(.plain)
                    .help("Add Page")
                }
                .padding(.horizontal, 4)
                .padding(.vertical, 2)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .fixedSize()
            }

            Spacer(minLength: 6)

            // Compact linked language variant switcher pill (EN | ES | FR)
            if let script = activeScript, service.currentFileURL == nil {
                LanguageVariantSwitcherPill(
                    activeScript: script,
                    variants: library.linkedVariants(for: script),
                    globalSpeechLocale: settings.speechLocale,
                    isDisabled: service.isPrompterActive,
                    palette: palette,
                    onSelectVariant: { variant in
                        switchToLanguageVariant(variant)
                    },
                    onAddVariant: { locale in
                        addLanguageVariant(localeIdentifier: locale, from: script)
                    },
                    onSetLocale: { locale in
                        setActiveScriptLocale(locale)
                    },
                    onUnlinkVariant: {
                        guard !service.isPrompterActive else { return }
                        if library.unlinkLanguageVariant(id: script.id) {
                            let fullName = ScriptLanguageVariants.localizedDisplayName(
                                for: script.localeIdentifier,
                                fallbackLocale: settings.speechLocale
                            )
                            postAccessibilityAnnouncement("Unlinked \(fullName) variant into a standalone script.")
                        }
                    }
                )
            }

            // Active script folder picker pill
            if let script = activeScript, service.currentFileURL == nil {
                let currentFolder = library.folder(for: script)
                Menu {
                    Button {
                        library.moveGroupToFolder(representativeID: script.id, toFolderID: nil)
                    } label: {
                        HStack {
                            Label("Unfiled", systemImage: "tray")
                            if currentFolder == nil { Image(systemName: "checkmark") }
                        }
                    }
                    if !library.folders.isEmpty {
                        Divider()
                        ForEach(library.folders) { folder in
                            Button {
                                library.moveGroupToFolder(representativeID: script.id, toFolderID: folder.id)
                            } label: {
                                HStack {
                                    Label(folder.name, systemImage: folder.iconName)
                                    if currentFolder?.id == folder.id { Image(systemName: "checkmark") }
                                }
                            }
                        }
                    }
                    Divider()
                    Button {
                        presentCreateFolderSheet()
                    } label: {
                        Label("New Project…", systemImage: "folder.badge.plus")
                    }
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Image(systemName: currentFolder?.iconName ?? "folder")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(currentFolder?.colorToken.resolvedColor(colorScheme: colorScheme) ?? palette.textTertiary)
                            Text(currentFolder?.name ?? "Unfiled")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .frame(maxWidth: 84, alignment: .leading)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        HStack(spacing: 3) {
                            Image(systemName: currentFolder?.iconName ?? "folder")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(currentFolder?.colorToken.resolvedColor(colorScheme: colorScheme) ?? palette.textTertiary)
                            Image(systemName: "chevron.down")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(palette.textTertiary)
                        }
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 4)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .accessibilityLabel("Project folder: \(currentFolder?.name ?? "Unfiled")")
                .help("Assign script to a project folder")
            }

            // Creator preset pill
            Menu {
                ForEach(CreatorPreset.all) { preset in
                    Button {
                        applyPreset(preset)
                    } label: {
                        Label("\(preset.name) (\(settings.effectiveTargetWPM(for: preset)) WPM)", systemImage: preset.systemImage)
                    }
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Image(systemName: activePreset?.systemImage ?? "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                        Text(activePreset?.shortName ?? "Preset")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize()
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    HStack(spacing: 3) {
                        Image(systemName: activePreset?.systemImage ?? "sparkles")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 8, weight: .bold))
                            .foregroundStyle(palette.textTertiary)
                    }
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
            .menuStyle(.borderlessButton)
            .menuIndicator(.hidden)
            .accessibilityLabel("Creator preset: \(activePreset?.name ?? "None")")
            .help("Apply a Creator Format Preset")

            // Target duration pill (e.g., 60s Shorts target)
            let targetPillMetrics = activeMetrics
            if let targetSeconds = activeTargetDurationSeconds,
               targetPillMetrics.spokenWordCount > 0 {
                let isWithinTarget = targetPillMetrics.estimatedSeconds <= targetSeconds
                let tint = isWithinTarget ? palette.statusSuccess : palette.statusWarningText
                Label(
                    isWithinTarget
                        ? "Fits \(targetSeconds)s"
                        : "+\(targetPillMetrics.estimatedSeconds - targetSeconds)s over \(targetSeconds)s",
                    systemImage: isWithinTarget ? "checkmark.circle.fill" : "clock.badge.exclamationmark"
                )
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background((isWithinTarget ? palette.statusSuccess : palette.statusWarning).opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .fixedSize()
            }

            // Studio Snippets button (ViewThatFits so 840pt min window never truncates)
            Button {
                showWPMPopover = false
                showSpeakabilityPopover = false
                showTakesHistory = false
                snippetDraftTrigger = nil
                showSnippetsManager = true
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Image(systemName: "text.badge.plus")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                        Text("Snippets")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize()
                    }
                    Image(systemName: "text.badge.plus")
                        .font(.system(size: 10.5, weight: .semibold))
                        .foregroundStyle(palette.accentText)
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(showSnippetsManager ? palette.accent : palette.borderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .help("Manage Studio Snippets (type / in editor)")
            .accessibilityLabel("Studio Snippets")
            .accessibilityIdentifier("macSnippetsButton")

            // Takes History pill + popover
            Button {
                showWPMPopover = false
                showSpeakabilityPopover = false
                showTakesHistory.toggle()
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(activeTakeCount > 0 ? palette.accentText : palette.textSecondary)
                        Text(activeTakeCount > 0 ? "Takes · \(activeTakeCount)" : "Takes")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize()
                    }
                    HStack(spacing: 4) {
                        Image(systemName: "clock.arrow.circlepath")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(activeTakeCount > 0 ? palette.accentText : palette.textSecondary)
                        Text(activeTakeCount > 0 ? "\(activeTakeCount)" : "Takes")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textPrimary)
                            .fixedSize()
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 4)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(showTakesHistory ? palette.accent : palette.borderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Takes History")
            .accessibilityValue(activeTakeCount == 1 ? "1 saved take" : "\(activeTakeCount) saved takes")
            .help("Takes History (⌘⇧T)")
            .popover(isPresented: $showTakesHistory, arrowEdge: .bottom) {
                TakesHistoryView(
                    store: takeHistoryStore,
                    settings: settings,
                    scriptID: service.activeScriptID,
                    scriptTitle: activeEditorTitle
                ) { record, format, fps, baseTitle, takeNumber in
                    showTakesHistory = false
                    DispatchQueue.main.async {
                        TextreamService.shared.exportTake(
                            record,
                            format: format,
                            frameRate: fps,
                            suggestedBaseTitle: baseTitle,
                            takeNumber: takeNumber
                        )
                    }
                }
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }

            // WPM / Read-time metrics popover (adapts cleanly down to 840px window width)
            let metrics = activeMetrics
            let talkingPointsDeck: TalkingPointsDeck? = settings.displayMode == .talkingPoints
                ? TalkingPointsParser.parse(
                    service.currentPageText,
                    targetWPM: metrics.targetWPM,
                    defaultCardSeconds: settings.talkingPointsDefaultCardSeconds
                )
                : nil
            Button {
                showTakesHistory = false
                showSpeakabilityPopover = false
                showWPMPopover.toggle()
            } label: {
                if let deck = talkingPointsDeck {
                    let cardWord = deck.cards.count == 1 ? "card" : "cards"
                    ViewThatFits(in: .horizontal) {
                        Text("\(deck.cards.count) \(cardWord) · ~\(deck.formattedTotalDuration)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize()
                        Text("\(deck.cards.count) \(cardWord)")
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                } else {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            Text(metrics.summaryLabel)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize()
                            Text("· \(metrics.targetWPM) WPM")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(palette.textTertiary)
                                .fixedSize()
                        }
                        Text(metrics.summaryLabel)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize()
                        Text(metrics.formattedDuration)
                            .font(.system(size: 11, weight: .medium, design: .monospaced))
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize()
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
            }
            .buttonStyle(.plain)
            .accessibilityLabel(talkingPointsDeck != nil ? "Talking Points card count and pace" : "Speaking pace and read time")
            .accessibilityValue(
                talkingPointsDeck.map {
                    "\($0.cards.count) \($0.cards.count == 1 ? "card" : "cards"), estimated \($0.formattedTotalDuration), \(metrics.targetWPM) words per minute"
                } ?? "\(metrics.summaryLabel), \(metrics.targetWPM) words per minute"
            )
            .popover(isPresented: $showWPMPopover, arrowEdge: .bottom) {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text("Speaking Pace")
                            .font(.system(size: 12, weight: .semibold))
                        Spacer()
                        Text("\(metrics.targetWPM) WPM")
                            .font(.system(size: 12, weight: .semibold, design: .monospaced))
                            .foregroundStyle(palette.accentText)
                    }
                    Slider(
                        value: Binding(
                            get: { Double(activeMetrics.targetWPM) },
                            set: { newValue in
                                let clamped = ScriptMetrics.clampedWPM(Int(newValue.rounded()))
                                if service.currentFileURL != nil {
                                    externalFileTargetWPM = clamped
                                    service.activeTargetWPM = clamped
                                } else {
                                    library.updateActiveMetadata(targetWPM: clamped)
                                }
                            }
                        ),
                        in: Double(ScriptMetrics.minWPM)...Double(ScriptMetrics.maxWPM),
                        step: 5
                    )
                    Text("Estimated read time: \(metrics.formattedDuration) for \(metrics.spokenWordCount) spoken words.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    Divider()

                    HStack {
                        Text(
                            settings.hasCalibratedPace
                                ? "Baseline: \(settings.effectiveBaselineWPM) WPM"
                                : "Baseline: 150 WPM (Default)"
                        )
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(palette.textTertiary)
                        Spacer()
                        Button(settings.hasCalibratedPace ? "Recalibrate…" : "Calibrate My Pace…") {
                            showWPMPopover = false
                            Task { @MainActor in
                                openPaceCalibration()
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRunning)
                        .accessibilityIdentifier("macWPMPopoverCalibrateButton")
                    }
                }
                .padding(14)
                .frame(width: 264)
                .preferredColorScheme(settings.appAppearance.colorScheme)
            }
            .help("Adjust target speaking pace (WPM)")
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(palette.canvasBackground)
    }

    private var speakabilityPillColor: Color {
        let score = speakabilityReport.metrics.speakabilityScore
        if speakabilityReport.diagnostics.isEmpty && score >= 85 {
            return palette.statusSuccess
        }
        if score >= 65 {
            return palette.statusWarningText
        }
        return palette.statusDanger
    }

    private var speakabilityPillIssueSummary: String {
        let count = speakabilityReport.diagnostics.count
        if count == 0 {
            return "Ready"
        }
        return count == 1 ? "1 issue" : "\(count) issues"
    }

    private var editorFooterBar: some View {
        HStack(spacing: 6) {
            if !StudioFeatureFlags.stageLayoutEnabled {
                // Adaptive Teleprompter / Cue Cards mode pill (legacy chrome only; lives in Settings → Prompter when stage layout is enabled)
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 2) {
                        ForEach(PrompterDisplayMode.allCases) { mode in
                            let selected = settings.displayMode == mode
                            Button {
                                settings.displayMode = mode
                            } label: {
                                HStack(spacing: 4) {
                                    Image(systemName: mode.systemImage)
                                        .font(.system(size: 9.5, weight: .semibold))
                                    Text(mode == .teleprompter ? "Prompter" : "Cue Cards")
                                        .font(.system(size: 10.5, weight: selected ? .semibold : .medium))
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                }
                                .foregroundStyle(selected ? palette.textPrimary : palette.textTertiary)
                                .padding(.horizontal, 7)
                                .padding(.vertical, 3)
                                .background(
                                    selected ? palette.activeTabBackground : Color.clear,
                                    in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(mode.label)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .padding(2)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )

                    HStack(spacing: 2) {
                        ForEach(PrompterDisplayMode.allCases) { mode in
                            let selected = settings.displayMode == mode
                            Button {
                                settings.displayMode = mode
                            } label: {
                                Image(systemName: mode.systemImage)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(selected ? palette.textPrimary : palette.textTertiary)
                                    .padding(.horizontal, 6)
                                    .padding(.vertical, 3.5)
                                    .background(
                                        selected ? palette.activeTabBackground : Color.clear,
                                        in: RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    )
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(mode.label)
                            .accessibilityAddTraits(selected ? .isSelected : [])
                        }
                    }
                    .padding(2)
                    .background(palette.canvasBackground, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .layoutPriority(1)
                .help("Switch between continuous Teleprompter and Talking Points cue cards")
            }

            // Left adaptive studio helper (in stage layout, ⌘K lives in StudioStageBarView per AGENTS.md §6.1)
            if !StudioFeatureFlags.stageLayoutEnabled {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 10) {
                        Text(
                            settings.displayMode == .talkingPoints
                                ? "Use - bullets, ## sections, and [0:30] timers"
                                : "Use [cues], **bold**, # chapters, / snippets · Drop .md/.docx/.rtf/.txt/.pptx/.key"
                        )
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Button {
                            openQuickComposer()
                        } label: {
                            HStack(spacing: 4) {
                                DanteKeycapBadge(label: "⌘K", palette: palette)
                                Text("Quick Composer")
                                    .font(.system(size: 11))
                                    .foregroundStyle(palette.textTertiary)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: true, vertical: false)
                            }
                        }
                        .buttonStyle(.plain)
                        .help("Quick Composer (⌘K)")
                        .accessibilityLabel("Quick Composer")
                    }

                    HStack(spacing: 10) {
                        Text(
                            settings.displayMode == .talkingPoints
                                ? "- bullets, ## sections, [0:30]"
                                : "[cues], **bold**, # chapters"
                        )
                            .font(.system(size: 11))
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Button {
                            openQuickComposer()
                        } label: {
                            DanteKeycapBadge(label: "⌘K", palette: palette)
                        }
                        .buttonStyle(.plain)
                        .help("Quick Composer (⌘K)")
                        .accessibilityLabel("Quick Composer")
                    }

                    Button {
                        openQuickComposer()
                    } label: {
                        DanteKeycapBadge(label: "⌘K", palette: palette)
                    }
                    .buttonStyle(.plain)
                    .help("Quick Composer (⌘K)")
                    .accessibilityLabel("Quick Composer")

                    EmptyView()
                }
                .layoutPriority(-1)
            }

            // Live Speakability plain-English pill + single popover anchor (numeric score inside popover per #146 glossary)
            if settings.speakabilityLinterEnabled && speakabilityReport.metrics.spokenWordCount > 0 {
                let score = speakabilityReport.metrics.speakabilityScore
                let issueCount = speakabilityReport.diagnostics.count
                let inlineSummary = issueCount == 0
                    ? "Ready to read"
                    : (issueCount == 1 ? "1 line is hard to say" : "\(issueCount) lines are hard to say")
                let compactSummary = issueCount == 0 ? "Ready" : "\(issueCount) \(issueCount == 1 ? "line" : "lines")"
                Button {
                    showTakesHistory = false
                    showWPMPopover = false
                    showSpeakabilityPopover.toggle()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Image(systemName: issueCount == 0 ? "checkmark.circle.fill" : "waveform.and.magnifyingglass")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(speakabilityPillColor)
                            Text(inlineSummary)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(issueCount == 0 ? palette.textPrimary : speakabilityPillColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        HStack(spacing: 4) {
                            Image(systemName: issueCount == 0 ? "checkmark.circle.fill" : "waveform.and.magnifyingglass")
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(speakabilityPillColor)
                            Text(compactSummary)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(issueCount == 0 ? palette.textPrimary : speakabilityPillColor)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4.5)
                    .background(
                        issueCount > 0 ? palette.statusWarning.opacity(0.11) : palette.surfaceHover,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(
                                showSpeakabilityPopover ? palette.accent : palette.borderSubtle,
                                lineWidth: 1
                            )
                    )
                }
                .buttonStyle(.plain)
                .layoutPriority(1)
                .accessibilityLabel("Speakability score")
                .accessibilityValue(
                    issueCount == 0
                        ? "\(score) out of 100, ready to read aloud"
                        : "\(score) out of 100, \(speakabilityPillIssueSummary)"
                )
                .help("Inspect Speakability score, breath traps, and read-aloud tips")
                .popover(isPresented: $showSpeakabilityPopover, arrowEdge: .top) {
                    SpeakabilityPopoverView(
                        report: speakabilityReport,
                        currentPageIndex: service.currentPageIndex,
                        pages: service.pages,
                        configuration: settings.speakabilityConfiguration,
                        hasSelection: editorHasSelection,
                        isFormatDisabled: !canFormatCurrentPage,
                        includePronunciationHints: $settings.speakabilityIncludePronunciationHints,
                        onSelectDiagnostic: { diagnostic in
                            showSpeakabilityPopover = false
                            speakabilityFocusRequest = SpeakabilityFocusRequest(
                                utf16Range: diagnostic.utf16Range,
                                diagnosticHeadline: diagnostic.headline
                            )
                        },
                        onSwitchPage: { pageIndex in
                            guard pageIndex >= 0 && pageIndex < service.pages.count else { return }
                            if isRecording { stopRecording() }
                            service.currentPageIndex = pageIndex
                        },
                        onFormat: {
                            showSpeakabilityPopover = false
                            triggerFormatForTeleprompter()
                        },
                        onOpenSettings: {
                            showSpeakabilityPopover = false
                            openSettings(tab: .reading)
                        }
                    )
                    .preferredColorScheme(settings.appAppearance.colorScheme)
                }
            }

            Spacer(minLength: 2)
                .layoutPriority(-2)

            // Voice-first Ramble button (in stage layout, Ramble lives in StudioStageBarView's New Script menu & ⇧⌘R)
            if !StudioFeatureFlags.stageLayoutEnabled {
                Button {
                    openRambleSheet()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) {
                            DanteKeycapBadge(label: "⇧⌘R", palette: palette)
                            Text("Ramble")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.accentText)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        Text("Ramble")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.accentText)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)

                        Image(systemName: "waveform.badge.mic")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.accent.opacity(0.35), lineWidth: 1)
                    )
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isRunning)
                .opacity(isRunning ? 0.45 : 1)
                .accessibilityLabel("Ramble to Script")
                .help("Record a freeform voice ramble and turn it into a formatted teleprompter script (⇧⌘R)")
            }

            // One-click Format for Teleprompter (upgraded to consolidated Format ▾ menu when Gemini is enabled;
            // keeps Write toolbar <= 5 primary actions per AGENTS.md §6.1).
            if settings.geminiEnabled {
                Menu {
                    Button {
                        triggerFormatForTeleprompter()
                    } label: {
                        Label(
                            editorHasSelection ? "Format Selection for Teleprompter" : "Format for Teleprompter",
                            systemImage: "wand.and.stars"
                        )
                    }
                    Divider()
                    Button {
                        activeAICopilotAction = .tightenToBudget
                    } label: {
                        Label("Tighten to Target Runtime…", systemImage: "scissors")
                    }
                    Button {
                        activeAICopilotAction = .insertStageCues
                    } label: {
                        Label("Insert Breathing & Stage Cues…", systemImage: "text.badge.plus")
                    }
                    Button {
                        activeAICopilotAction = .shortsCutdown
                    } label: {
                        Label("Adapt as 60s Shorts Cutdown…", systemImage: "rectangle.portrait.and.arrow.right")
                    }
                    Button {
                        activeAICopilotAction = .translateSpoken
                    } label: {
                        Label("Translate for Teleprompter…", systemImage: "globe")
                    }
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                        Text("Format")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 7.5, weight: .bold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .disabled(!canFormatCurrentPage)
                .opacity(canFormatCurrentPage ? 1 : 0.45)
                .accessibilityLabel("Format and Gemini AI script actions")
                .help("Format for teleprompter or run Gemini AI script edits (⇧⌘F)")
            } else {
                Button {
                    triggerFormatForTeleprompter()
                } label: {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.accentText)
                            Text(editorHasSelection ? "Format Selection" : "Format")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        HStack(spacing: 5) {
                            Image(systemName: "wand.and.stars")
                                .font(.system(size: 10.5, weight: .semibold))
                                .foregroundStyle(palette.accentText)
                            Text("Format")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        Image(systemName: "wand.and.stars")
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(palette.accentText)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canFormatCurrentPage)
                .opacity(canFormatCurrentPage ? 1 : 0.45)
                .accessibilityLabel(editorHasSelection ? "Format Selection for Teleprompter" : "Format for Teleprompter")
                .help("Format \(editorHasSelection ? "selection" : "script") into spoken lines (⇧⌘F). Preserves [stage cues] and Undo.")
            }

            // Adaptive Pillar 06 Audio & Studio controls (stage layout keeps Write <= 5 primary actions per AGENTS.md §6.1)
            let canTriggerAudioTools = !showSettings
                && !showOnboarding
                && !showAbout
                && !showQuickComposer
                && !hasBlockingSheetPresented
                && !settings.directorModeEnabled
                && !isRunning
                && !isRecording
            let isTableReadPlaying = tableRead.lifecycle.isPlaying
            let isTableReadSynthesizing = tableRead.lifecycle.isSynthesizing && !isTableReadPlaying
            let isTableReadNeedsReread = (tableRead.lifecycle.isEditPaused || tableRead.lifecycle.isExternalReloadStale) && !isTableReadPlaying && !isTableReadSynthesizing
            let isTableReadPaused = tableRead.lifecycle.isPaused && !isTableReadPlaying && !isTableReadSynthesizing && !isTableReadNeedsReread
            let isTableReadActive = isTableReadPlaying || isTableReadSynthesizing
            let isTableReadVisible = tableRead.lifecycle.isSessionVisible
            let canStopOrStartTableRead = isTableReadVisible || (canTriggerAudioTools && hasAnyContent)
            let tableReadIcon: String = {
                if isTableReadPlaying { return "pause.circle.fill" }
                if isTableReadSynthesizing { return "stop.circle.fill" }
                if isTableReadNeedsReread { return "arrow.clockwise.circle.fill" }
                if isTableReadPaused { return "play.circle.fill" }
                return "speaker.wave.2"
            }()
            let tableReadFullLabel: String = {
                if isTableReadPlaying { return "Pause Read" }
                if isTableReadSynthesizing { return "Stop Read" }
                if isTableReadNeedsReread { return "Re-read" }
                if isTableReadPaused { return "Resume Read" }
                return "Table Read"
            }()
            let tableReadCompactLabel: String = {
                if isTableReadPlaying { return "Pause" }
                if isTableReadSynthesizing { return "Stop" }
                if isTableReadNeedsReread { return "Re-read" }
                if isTableReadPaused { return "Resume" }
                return "Read"
            }()
            let tableReadAccessibilityLabel: String = {
                if isTableReadPlaying { return "Pause Table Read" }
                if isTableReadSynthesizing { return "Stop Table Read" }
                if isTableReadNeedsReread { return "Re-read from Here" }
                if isTableReadPaused { return "Resume Table Read" }
                return "Table Read"
            }()
            let toggleTableReadAction: () -> Void = {
                guard canStopOrStartTableRead else { return }
                toggleTableReadPlayback()
            }
            let openPronunciationsAction: () -> Void = {
                guard canTriggerAudioTools else { return }
                tableRead.stop()
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                showPronunciationEditor = true
            }
            let openRehearsalAction: () -> Void = {
                guard canTriggerAudioTools else { return }
                tableRead.stop()
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                showRehearsalStudio = true
            }
            let openVoiceoverAction: () -> Void = {
                guard canTriggerAudioTools && hasAnyContent else { return }
                tableRead.stop()
                showSpeakabilityPopover = false
                speakabilityFormatRequest = nil
                showVoiceoverStudio = true
            }

            if !StudioFeatureFlags.stageLayoutEnabled {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    // Table Read (⌥⌘L — avoids macOS Option+Space non-breaking space typing hijack)
                    Button(action: toggleTableReadAction) {
                        HStack(spacing: 5) {
                            Image(systemName: tableReadIcon)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                            Text(tableReadFullLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canStopOrStartTableRead)
                    .opacity(canStopOrStartTableRead ? 1 : 0.45)
                    .accessibilityLabel(tableReadAccessibilityLabel)
                    .help("Table Read with synchronized word highlighting (⌥⌘L)")

                    // Pronunciations quick-fix (⇧⌘P)
                    Button(action: openPronunciationsAction) {
                        HStack(spacing: 5) {
                            Image(systemName: "character.phonetic")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text("Pronunciations")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canTriggerAudioTools)
                    .opacity(canTriggerAudioTools ? 1 : 0.45)
                    .help("Pronunciation Dictionary & Speakability quick-fix (⇧⌘P)")

                    // Rehearsal Studio (⌥⌘R)
                    Button(action: openRehearsalAction) {
                        HStack(spacing: 5) {
                            Image(systemName: "person.wave.2")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text("Rehearse")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canTriggerAudioTools)
                    .opacity(canTriggerAudioTools ? 1 : 0.45)
                    .help("Open Rehearsal Studio (⌥⌘R)")

                    // Voiceover Studio (⌥⌘V)
                    Button(action: openVoiceoverAction) {
                        HStack(spacing: 5) {
                            Image(systemName: "waveform.badge.plus")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(palette.textSecondary)
                            Text("Voiceover")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 9)
                        .padding(.vertical, 5)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canTriggerAudioTools || !hasAnyContent)
                    .opacity((canTriggerAudioTools && hasAnyContent) ? 1 : 0.45)
                    .help("Open Voiceover Studio & Production Export (⌥⌘V)")
                }

                HStack(spacing: 6) {
                    Button(action: toggleTableReadAction) {
                        HStack(spacing: 5) {
                            Image(systemName: tableReadIcon)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                            Text(tableReadCompactLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                    }
                    .buttonStyle(.plain)
                    .disabled(!canStopOrStartTableRead)
                    .opacity(canStopOrStartTableRead ? 1 : 0.45)
                    .accessibilityLabel(tableReadAccessibilityLabel)
                    .help("Table Read with synchronized word highlighting (⌥⌘L)")

                    Menu {
                        Button("Rehearsal Studio (⌥⌘R)", systemImage: "person.wave.2", action: openRehearsalAction)
                        Button("Voiceover Studio (⌥⌘V)", systemImage: "waveform.badge.plus", action: openVoiceoverAction)
                            .disabled(!hasAnyContent)
                        Divider()
                        Button("Pronunciation Dictionary (⇧⌘P)", systemImage: "character.phonetic", action: openPronunciationsAction)
                    } label: {
                        HStack(spacing: 4) {
                            Image(systemName: "waveform")
                                .font(.system(size: 10.5, weight: .semibold))
                            Text("Audio")
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        .foregroundStyle(palette.textSecondary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                    }
                    .menuStyle(.borderlessButton)
                    .menuIndicator(.hidden)
                    .fixedSize(horizontal: true, vertical: false)
                    .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .disabled(!canTriggerAudioTools)
                    .opacity(canTriggerAudioTools ? 1 : 0.45)
                    .help("Rehearsal Studio, Voiceover Studio, and Pronunciation Dictionary")
                }

                Menu {
                    Button(
                        "\(tableReadAccessibilityLabel) (⌥⌘L)",
                        systemImage: tableReadIcon,
                        action: toggleTableReadAction
                    )
                    .disabled(!canStopOrStartTableRead)
                    Divider()
                    Button("Rehearsal Studio (⌥⌘R)", systemImage: "person.wave.2", action: openRehearsalAction)
                    Button("Voiceover Studio (⌥⌘V)", systemImage: "waveform.badge.plus", action: openVoiceoverAction)
                        .disabled(!hasAnyContent)
                    Button("Pronunciation Dictionary (⇧⌘P)", systemImage: "character.phonetic", action: openPronunciationsAction)
                } label: {
                    Image(systemName: tableReadIcon)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                        .padding(.horizontal, 7)
                        .padding(.vertical, 5)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize(horizontal: true, vertical: false)
                .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .disabled(!canTriggerAudioTools && !isTableReadActive)
                .opacity((canTriggerAudioTools || isTableReadActive) ? 1 : 0.45)
                .accessibilityLabel("Audio and Studio Tools")
                .help("Table Read, Rehearsal Studio, Voiceover Studio, and Pronunciations")
            }
            } else {
                // Stage layout Write footer: compact Table Read toggle (within <= 5 primary actions per AGENTS.md §6.1)
                Button(action: toggleTableReadAction) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 5) {
                            Image(systemName: tableReadIcon)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                            Text(tableReadFullLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        HStack(spacing: 4) {
                            Image(systemName: tableReadIcon)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                            Text(tableReadCompactLabel)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textPrimary)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }

                        Image(systemName: tableReadIcon)
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundStyle(isTableReadVisible ? palette.accentText : palette.textSecondary)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(
                        isTableReadVisible ? palette.accentSubtle : palette.surfaceHover,
                        in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(isTableReadVisible ? palette.accentText.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .disabled(!canStopOrStartTableRead)
                .opacity(canStopOrStartTableRead ? 1 : 0.45)
                .accessibilityLabel(tableReadAccessibilityLabel)
                .accessibilityIdentifier("macWriteFooterTableReadButton")
                .help("Listen to your script read aloud offline at Target WPM (⌥⌘L)")
            }

            // Dictate button (compact fallback keeps 840pt window unclipped even while recording)
            Button {
                if isRecording {
                    stopRecording(followFinalText: true)
                } else {
                    startRecording()
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        if dictation.isStarting || dictation.isFinalizing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: isRecording ? "stop.circle.fill" : "mic")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isRecording ? palette.statusDanger : palette.textSecondary)
                        }
                        Text(dictation.isFinalizing ? "Finishing…" : (isRecording ? "Stop Dictation" : "Dictate"))
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(isRecording ? palette.statusDanger : palette.textSecondary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }

                    HStack(spacing: 4) {
                        if dictation.isStarting || dictation.isFinalizing {
                            ProgressView()
                                .controlSize(.mini)
                        } else {
                            Image(systemName: isRecording ? "stop.circle.fill" : "mic")
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(isRecording ? palette.statusDanger : palette.textSecondary)
                        }
                        if isRecording {
                            Text("Stop")
                                .font(.system(size: 11, weight: .medium))
                                .foregroundStyle(palette.statusDanger)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
                .background(
                    isRecording ? palette.statusDanger.opacity(0.12) : palette.surfaceHover,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(isRecording ? palette.statusDanger.opacity(0.4) : palette.borderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .layoutPriority(1)
            .disabled(isRunning || dictation.isFinalizing)
            .accessibilityLabel(dictation.isFinalizing ? "Finishing Dictation" : (isRecording ? "Stop Dictation" : "Dictate"))
            .help("Dictate with " + settings.speechEngine.label + ". Moving the cursor finishes the current phrase.")
            .opacity(isRunning ? 0.45 : 1)

            if StudioFeatureFlags.stageLayoutEnabled && !isRunning {
                Button {
                    selectStudioStage(.rehearse)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("Rehearse →")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("Rehearse")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textPrimary)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 5)
                    .background(palette.elevatedSurface, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                }
                .buttonStyle(.plain)
                .layoutPriority(1.5)
                .disabled(!hasAnyContent || isRecording)
                .accessibilityLabel("Go to Rehearse stage")
                .accessibilityIdentifier("macWriteFooterRehearseButton")
                .help("Rehearse (⌘2)")

                Button {
                    selectStudioStage(.film)
                } label: {
                    ViewThatFits(in: .horizontal) {
                        Text("Film (⌘3)")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        Text("Film")
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.accentText)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 5)
                }
                .buttonStyle(.plain)
                .layoutPriority(1.2)
                .disabled(!hasAnyContent || isRecording)
                .accessibilityLabel("Go to Film stage")
                .accessibilityIdentifier("macWriteFooterFilmButton")
                .help("Open Film stage preflight (⌘3)")
            }

            // Primary Start Prompter CTA
            Button {
                if isRunning {
                    stop()
                } else {
                    run()
                }
            } label: {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 5) {
                        Image(systemName: isRunning ? "stop.fill" : (isOBSTwoWayArmed ? "record.circle.fill" : "play.fill"))
                            .font(.system(size: 10, weight: .semibold))
                        Text(isRunning ? "Stop Prompter" : (isOBSTwoWayArmed ? "Start + OBS" : "Start Prompter"))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                        if !isRunning {
                            Text("⌘↩")
                                .font(.system(size: 9, weight: .medium, design: .monospaced))
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.18), in: RoundedRectangle(cornerRadius: 3, style: .continuous))
                                .fixedSize(horizontal: true, vertical: false)
                        }
                    }

                    HStack(spacing: 5) {
                        Image(systemName: isRunning ? "stop.fill" : (isOBSTwoWayArmed ? "record.circle.fill" : "play.fill"))
                            .font(.system(size: 10, weight: .semibold))
                        Text(isRunning ? "Stop" : (isOBSTwoWayArmed ? "Start + OBS" : "Start"))
                            .font(.system(size: 11, weight: .semibold))
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
                .background(
                    isRunning ? palette.statusDanger : palette.accent,
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
            }
            .buttonStyle(.plain)
            .layoutPriority(2)
            .disabled((!isRunning && !hasAnyContent) || isRecording)
            .opacity((!hasAnyContent && !isRunning) || isRecording ? 0.45 : 1)
            .accessibilityLabel(
                isRunning
                    ? "Stop Prompter"
                    : (isOBSTwoWayArmed ? "Start Prompter and OBS Recording" : "Start Prompter")
            )
            .help(startPrompterHelpText)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
        .background(palette.surface)
    }

    // MARK: - Context Menu & Helpers

    @ViewBuilder
    private func scriptContextMenu(for group: ScriptLibraryVariantGroup) -> some View {
        let script = group.representative
        let activeBadge = group.badge(for: script.id, fallbackLocale: settings.speechLocale)
        Button {
            if selectScript(script) {
                workspaceView = .editor
            }
        } label: {
            Label("Open in Editor", systemImage: "doc.text")
        }
        ScriptLanguageVariantContextMenuContent(
            script: script,
            variants: group.variants,
            globalSpeechLocale: settings.speechLocale,
            onSelectVariant: { variant in
                if switchToLanguageVariant(variant) {
                    workspaceView = .editor
                }
            },
            onAddVariant: { locale in
                if addLanguageVariant(localeIdentifier: locale, from: script) {
                    workspaceView = .editor
                }
            },
            onUnlinkVariant: {
                guard !service.isPrompterActive else { return }
                if library.unlinkLanguageVariant(id: script.id) {
                    let fullName = ScriptLanguageVariants.localizedDisplayName(
                        for: script.localeIdentifier,
                        fallbackLocale: settings.speechLocale
                    )
                    postAccessibilityAnnouncement("Unlinked \(fullName) variant into a standalone script.")
                }
            }
        )
        Divider()
        Button {
            if group.isGrouped {
                library.togglePinForGroup(representativeID: script.id, targetPinned: !group.isPinned)
            } else {
                library.togglePin(id: script.id)
            }
        } label: {
            Label(group.isPinned ? "Unpin" : "Pin Script", systemImage: group.isPinned ? "pin.slash" : "pin")
        }
        Menu {
            Button {
                if group.isGrouped {
                    library.moveGroupToFolder(representativeID: script.id, toFolderID: nil)
                } else {
                    library.moveScript(id: script.id, toFolderID: nil)
                }
            } label: {
                HStack {
                    Label("Unfiled", systemImage: "tray")
                    if library.folder(for: script) == nil { Image(systemName: "checkmark") }
                }
            }
            if !library.folders.isEmpty {
                Divider()
                ForEach(library.folders) { folder in
                    Button {
                        if group.isGrouped {
                            library.moveGroupToFolder(representativeID: script.id, toFolderID: folder.id)
                        } else {
                            library.moveScript(id: script.id, toFolderID: folder.id)
                        }
                    } label: {
                        HStack {
                            Label(folder.name, systemImage: folder.iconName)
                            if script.folderID == folder.id { Image(systemName: "checkmark") }
                        }
                    }
                }
            }
        } label: {
            Label("Move to Project", systemImage: "folder")
        }
        Button {
            tagsDraftText = script.tags.joined(separator: ", ")
            editingTagsScriptID = script.id
        } label: {
            Label("Edit Tags…", systemImage: "tag")
        }
        Button {
            renameDraft = script.displayTitle
            renamingScriptID = script.id
        } label: {
            Label("Rename…", systemImage: "pencil")
        }
        Button {
            if let copy = library.duplicateScript(id: script.id) {
                loadScriptIntoEditor(copy)
                workspaceView = .editor
            }
        } label: {
            Label("Duplicate", systemImage: "plus.square.on.square")
        }
        Divider()
        if library.localFileSync.linkedScriptIDs.contains(script.id) {
            Button {
                LinkedFileActionsMac.revealInFinder(scriptID: script.id, in: library)
            } label: {
                Label("Reveal Linked File in Finder", systemImage: "folder")
            }
            Button {
                Task { @MainActor in
                    await library.localFileSync.unlinkScript(script.id)
                }
            } label: {
                Label("Unlink Local File", systemImage: "minus.circle")
            }
        } else {
            Button {
                LinkedFileActionsMac.linkExistingScriptFromPicker(
                    script,
                    in: library,
                    onOpenScript: { target in
                        selectScript(target)
                        workspaceView = .editor
                    },
                    onError: { title, message in
                        dropAlertTitle = title
                        dropError = message
                    }
                )
            } label: {
                Label("Link to Local .md / .txt File…", systemImage: "link")
            }
        }
        if library.scripts.count > 1 {
            Divider()
            Button(role: .destructive) {
                deleteScript(script)
            } label: {
                Label(
                    group.isGrouped ? "Delete \(activeBadge) Variant" : "Delete Script",
                    systemImage: "trash"
                )
            }
        }
    }

    private func relativeDateLabel(for date: Date) -> String {
        if date <= DanteScript.welcomeSeedEpoch { return "Starter" }
        let interval = max(0, Date().timeIntervalSince(date))
        if interval < 60 { return "now" }
        let minutes = Int(interval / 60)
        if minutes < 60 { return "\(minutes)m" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours)h" }
        let days = hours / 24
        return "\(days)d"
    }

    private func pagePreview(_ page: String) -> String {
        let trimmed = page.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return "Empty" }
        let words = trimmed.components(separatedBy: .whitespacesAndNewlines).filter { !$0.isEmpty }
        let preview = words.prefix(5).joined(separator: " ")
        return preview.count > 24 ? String(preview.prefix(24)) + "…" : preview
    }

    private func matchingSiblingVariant(for suggestion: SpeechLanguageSuggestion) -> DanteScript? {
        guard service.currentFileURL == nil, let active = activeScript else { return nil }
        return ScriptLanguageVariants.matchingSiblingVariant(
            for: active,
            detectedLocaleIdentifier: suggestion.localeIdentifier,
            in: library.linkedVariants(for: active)
        )
    }

    private func languageSuggestionBanner(_ suggestion: SpeechLanguageSuggestion) -> some View {
        let existingSibling = matchingSiblingVariant(for: suggestion)
        return HStack(spacing: 10) {
            Image(systemName: "character.bubble.fill")
                .foregroundStyle(palette.accentText)
                .accessibilityHidden(true)

            VStack(alignment: .leading, spacing: 2) {
                Text("This text looks like \(suggestion.languageName).")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text("Speech is currently set to \(languageLabel).")
                    .font(.system(size: 11))
                    .foregroundStyle(palette.textSecondary)
            }

            Spacer(minLength: 8)

            if service.currentFileURL == nil {
                Button(
                    existingSibling != nil
                        ? "Switch to \(suggestion.languageName) Variant"
                        : "Use \(suggestion.languageName) for Script"
                ) {
                    if isRecording { stopRecording() }
                    ignoredLanguageIdentifier = nil
                    languageSuggestion = nil
                    if let existingSibling {
                        switchToLanguageVariant(existingSibling)
                    } else {
                        setActiveScriptLocale(suggestion.localeIdentifier)
                    }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(service.isPrompterActive)
            }

            Button {
                ignoredLanguageIdentifier = suggestion.detectedLanguageIdentifier
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                    languageSuggestion = nil
                }
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss language suggestion")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(palette.accent.opacity(0.35), lineWidth: 1)
        )
        .padding(.horizontal, 18)
        .padding(.top, 10)
    }

    private var waveformPill: some View {
        AudioWaveformView(levels: dictation.audioLevels, color: palette.accent)
            .frame(height: 30)
            .frame(maxWidth: 220)
            .padding(.horizontal, 14)
            .padding(.vertical, 7)
            .background(palette.elevatedSurface, in: Capsule())
            .overlay(Capsule().strokeBorder(palette.borderStrong, lineWidth: 1))
            .shadow(color: .black.opacity(palette.isDark ? 0.35 : 0.12), radius: 12, y: 4)
    }

    // MARK: - Director Mode Overlay

    private var directorOverlay: some View {
        let statusMessage: String = {
            if service.directorIsReading {
                return "Reading from director…"
            } else if service.isPrompterActive {
                return "Running “\(service.activeScriptTitle)” via Studio Remote…"
            } else {
                return "Waiting for director or iOS Studio Remote…"
            }
        }()

        return VStack(spacing: 18) {
            Spacer()

            ZStack {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .fill(palette.surface)
                    .frame(width: 64, height: 64)
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                Image(systemName: "megaphone.fill")
                    .font(.system(size: 26, weight: .medium))
                    .foregroundStyle(palette.accentText)
            }

            VStack(spacing: 4) {
                Text("Director Console")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Text(statusMessage)
                    .font(.system(size: 13))
                    .foregroundStyle(palette.textSecondary)
            }

            if let ip = BrowserServer.localIPAddress() {
                let url = "http://\(ip):\(settings.directorServerPort)"

                if let qrImage = generateDirectorQRCode(from: url) {
                    Image(nsImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 140, height: 140)
                        .padding(10)
                        .background(Color.white, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                HStack(spacing: 8) {
                    Text(url)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(palette.accentText)
                        .textSelection(.enabled)

                    Button {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(url, forType: .string)
                    } label: {
                        Image(systemName: "doc.on.doc")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                    }
                    .buttonStyle(.plain)
                    .help("Copy Director URL")
                }
            }

            if !service.directorPairingCode.isEmpty {
                HStack(spacing: 10) {
                    Label("Studio Remote PIN", systemImage: "iphone.radiowaves.left.and.right")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    SettingsCopyablePill(
                        value: service.directorPairingCode,
                        accentValue: true,
                        isSensitive: true,
                        accessibilityContext: "6-digit Studio Remote PIN",
                        palette: palette
                    )
                }
            }

            Spacer()

            Button("Open Settings") {
                openSettings(tab: .director)
            }
            .buttonStyle(.bordered)
            .padding(.bottom, 22)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.canvasBackground)
    }

    private func generateDirectorQRCode(from string: String) -> NSImage? {
        let context = CIContext()
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(string.utf8)
        filter.correctionLevel = "M"
        guard let ciImage = filter.outputImage else { return nil }
        let scale = 10.0
        let scaled = ciImage.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        guard let cgImage = context.createCGImage(scaled, from: scaled.extent) else { return nil }
        return NSImage(cgImage: cgImage, size: NSSize(width: scaled.extent.width, height: scaled.extent.height))
    }

    // MARK: - Language Detection & Dictation

    private func scheduleLanguageDetection(for text: String) {
        languageDetectionTask?.cancel()
        languageSuggestion = nil
        guard service.currentFileURL == nil else { return }
        let pageIndex = service.currentPageIndex
        let localeIdentifier = effectiveSpeechLocaleIdentifier

        languageDetectionTask = Task { @MainActor in
            do {
                try await Task.sleep(nanoseconds: 2_500_000_000)
            } catch {
                return
            }
            guard !Task.isCancelled,
                  service.currentFileURL == nil,
                  service.currentPageIndex == pageIndex,
                  service.currentPageText == text,
                  effectiveSpeechLocaleIdentifier == localeIdentifier else { return }

            let suggestion = await Task.detached(priority: .utility) {
                SpeechLanguageDetector.suggestion(
                    for: text,
                    currentLocaleIdentifier: localeIdentifier
                )
            }.value
            guard !Task.isCancelled,
                  service.currentFileURL == nil,
                  service.currentPageIndex == pageIndex,
                  service.currentPageText == text,
                  effectiveSpeechLocaleIdentifier == localeIdentifier else { return }
            if let suggestion,
               ScriptLanguageVariants.matchesSuppressedLanguage(
                ignoredLanguageIdentifier,
                detectedIdentifier: suggestion.detectedLanguageIdentifier,
                languageCode: suggestion.languageCode
               ) {
                return
            }
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) {
                languageSuggestion = suggestion
            }
        }
    }

    private func startRecording() {
        guard !isRecording else { return }
        let page = service.currentPageIndex
        guard service.pages.indices.contains(page) else { return }
        let scriptID = library.selectedScriptID
        let fileURL = service.currentFileURL
        var expectedPages = service.pages
        let updatesLibrary = fileURL == nil && library.activeScript?.pages == expectedPages
        dictationInsertion = DictationInsertion(text: service.pages[page], caret: editorCaretPosition)
        guard dictationInsertion != nil else { return }
        followsDictationCaret = true
        dictation.onTextUpdate = { [self] transcript in
            guard var insertion = dictationInsertion,
                  let text = insertion.update(transcript, in: expectedPages[page]) else { return }
            let accepted: Bool
            if updatesLibrary {
                accepted = library.updateDictatedPage(scriptID: scriptID, page: page, replacing: expectedPages, with: text)
            } else {
                // Opened files and unsaved presentation imports do not belong to the selected library script.
                accepted = service.currentFileURL == fileURL && library.selectedScriptID == scriptID
                    && service.pages == expectedPages
            }
            guard accepted else {
                dictation.stop()
                clearDictationCallbacks()
                return
            }
            dictationInsertion = insertion
            let previousPages = expectedPages
            expectedPages[page] = text
            guard service.currentFileURL == fileURL,
                  (fileURL != nil || library.selectedScriptID == scriptID),
                  service.pages.indices.contains(page),
                  service.pages == previousPages else { return }
            service.pages[page] = text
            guard service.currentPageIndex == page, followsDictationCaret else { return }
            dictationHighlightRange = insertion.range
            dictationCaretPosition = NSMaxRange(insertion.range)
            highlightClearTimer?.invalidate()
            highlightClearTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: false) { _ in
                DispatchQueue.main.async { dictationHighlightRange = nil }
            }
        }
        // Pass only explicit per-script locale overrides (`nil` preserves Whisper auto-detect on standalone/external scripts).
        dictation.start(
            engine: settings.speechEngine,
            localeIdentifier: fileURL == nil ? library.activeScript?.localeIdentifier : nil
        )
    }

    private func stopRecording(followFinalText: Bool = false, completion: @escaping () -> Void = {}) {
        followsDictationCaret = followFinalText
        if !followFinalText { dictationCaretPosition = nil }
        dictation.stopAndFinalize {
            clearDictationCallbacks()
            completion()
        }
    }

    private func clearDictationCallbacks() {
        highlightClearTimer?.invalidate()
        highlightClearTimer = nil
        dictationHighlightRange = nil
        followsDictationCaret = false
        dictationInsertion = nil
        dictation.onTextUpdate = nil
    }

    // MARK: - Actions

    private func applyPreset(_ preset: CreatorPreset) {
        UserDefaults.standard.set(true, forKey: CreatorOnboardingView.explicitPresetChosenDefaultsKey)
        settings.apply(preset: preset)
        if service.currentFileURL == nil {
            library.updateActiveMetadata(
                targetWPM: settings.effectiveTargetWPM(for: preset),
                presetID: .some(preset.id)
            )
        }
    }

    private func createNewScript() {
        if service.currentFileURL != nil && service.hasUnsavedChanges {
            guard service.confirmDiscardIfNeeded() else { return }
        }
        if isRecording { stopRecording() }
        tableRead.stop()
        let created = library.createScript(
            title: "Untitled Script",
            pages: [""],
            presetID: activePreset?.id
        )
        loadScriptIntoEditor(created)
        workspaceView = .editor
    }

    private func createScriptFromTemplate(_ preset: CreatorPreset) {
        if service.currentFileURL != nil && service.hasUnsavedChanges {
            guard service.confirmDiscardIfNeeded() else { return }
        }
        if isRecording { stopRecording() }
        tableRead.stop()
        let created = library.createScript(
            title: "\(preset.name) Script",
            pages: preset.starterPages,
            presetID: preset.id
        )
        settings.apply(preset: preset)
        loadScriptIntoEditor(created)
        workspaceView = .editor
    }

    private func addPage() {
        if isRecording { stopRecording() }
        tableRead.stop()
        clearPageUndoStack()
        withAnimation(.easeInOut(duration: 0.2)) {
            service.pages.append("")
            if !service.pageTitles.isEmpty {
                while service.pageTitles.count < service.pages.count {
                    service.pageTitles.append("")
                }
            }
            service.currentPageIndex = service.pages.count - 1
            if service.currentFileURL == nil {
                library.updateActivePages(service.pages, pageTitles: service.pageTitles)
            }
        }
    }

    @discardableResult
    private func selectScript(_ script: DanteScript) -> Bool {
        guard !service.isPrompterActive else { return false }
        guard script.id != library.selectedScriptID
                || service.activeScriptID != script.id
                || service.currentFileURL != nil else { return true }
        if service.currentFileURL != nil && service.hasUnsavedChanges {
            guard service.confirmDiscardIfNeeded() else { return false }
        }
        tableRead.stop()
        if isRecording {
            stopRecording(followFinalText: false) {
                library.selectScript(script)
                loadScriptIntoEditor(script)
            }
            return true
        }
        library.selectScript(script)
        loadScriptIntoEditor(script)
        return true
    }

    @discardableResult
    private func switchToLanguageVariant(_ variant: DanteScript) -> Bool {
        guard !service.isPrompterActive else { return false }
        guard selectScript(variant) else { return false }
        let fullName = ScriptLanguageVariants.localizedDisplayName(
            for: variant.localeIdentifier,
            fallbackLocale: settings.speechLocale
        )
        postAccessibilityAnnouncement("Switched to \(fullName). Smart Follow set to \(fullName).")
        return true
    }

    @discardableResult
    private func addLanguageVariant(localeIdentifier: String, from source: DanteScript) -> Bool {
        guard !service.isPrompterActive else { return false }
        if service.currentFileURL != nil && service.hasUnsavedChanges {
            guard service.confirmDiscardIfNeeded() else { return false }
        }
        tableRead.stop()
        let performCreate = {
            let outcome = library.createLanguageVariant(
                from: source.id,
                localeIdentifier: localeIdentifier,
                fallbackSourceLocale: settings.speechLocale
            )
            switch outcome {
            case .created(let variant, let sourceStampedLocale):
                // Preserve suppression across the synchronous effectiveSpeechLocaleIdentifier transition (`#43`).
                let suppressedCode = ScriptLanguageVariants.primaryLanguageCode(sourceStampedLocale)
                if !suppressedCode.isEmpty {
                    pendingSuppressedLanguageForScript = (variant.id, suppressedCode)
                    ignoredLanguageIdentifier = suppressedCode
                }
                languageSuggestion = nil
                loadScriptIntoEditor(variant)
                let fullName = ScriptLanguageVariants.localizedDisplayName(
                    for: variant.localeIdentifier,
                    fallbackLocale: settings.speechLocale
                )
                postAccessibilityAnnouncement("Created \(fullName) variant. Smart Follow set to \(fullName).")
            case .existing(let existing):
                loadScriptIntoEditor(existing)
                let fullName = ScriptLanguageVariants.localizedDisplayName(
                    for: existing.localeIdentifier,
                    fallbackLocale: settings.speechLocale
                )
                postAccessibilityAnnouncement("Switched to \(fullName). Smart Follow set to \(fullName).")
            case .groupLimitReached, .invalidLocale, .sourceNotFound:
                break
            }
        }
        if isRecording {
            stopRecording(followFinalText: false) {
                performCreate()
            }
        } else {
            performCreate()
        }
        return true
    }

    private func setActiveScriptLocale(_ localeIdentifier: String?) {
        guard !service.isPrompterActive, let active = activeScript else { return }
        tableRead.stop()
        let outcome = library.setLocaleIdentifier(localeIdentifier, for: active.id)
        switch outcome {
        case .updated(let updated):
            let fullName = ScriptLanguageVariants.localizedDisplayName(
                for: updated.localeIdentifier,
                fallbackLocale: settings.speechLocale
            )
            postAccessibilityAnnouncement(
                updated.localeIdentifier != nil
                    ? "Script language set to \(fullName)."
                    : "Script language reset to global default, \(fullName)."
            )
        case .conflictingSibling(let sibling):
            switchToLanguageVariant(sibling)
        case .unchanged, .invalidLocale, .scriptNotFound:
            break
        }
    }

    private func postAccessibilityAnnouncement(_ message: String) {
        guard let element: Any = NSApp?.mainWindow ?? NSApp else { return }
        NSAccessibility.post(
            element: element,
            notification: .announcementRequested,
            userInfo: [
                .announcement: message,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue
            ]
        )
    }

    private var currentDocumentScope: ActiveDocumentScope {
        if let fileURL = service.currentFileURL {
            return .externalFile(fileURL)
        }
        return .library(library.selectedScriptID)
    }

    private var hasPendingPageUndo: Bool {
        pageUndoStack.hasUndo(
            for: currentDocumentScope,
            remoteReloadRevision: library.remoteReloadRevision
        )
    }

    private func clearPageUndoStack() {
        pageUndoStack.clear()
        windowUndoManager?.removeAllActions(withTarget: service)
        if trashNoticeUndoPageAction {
            dismissTrashNotice()
        }
    }

    private func loadScriptIntoEditor(_ script: DanteScript, preservePageIndex: Bool = false) {
        library.flushPendingDiskSave()
        clearPageUndoStack()
        pendingRemoteReload = false
        service.pages = script.pages
        service.pageTitles = script.pageTitles
        service.savedPages = script.pages
        service.hookVariants = script.hookVariants
        service.activeHookVariantIndex = script.clampedActiveHookVariantIndex
        if !preservePageIndex || service.nonEmptyHookVariantCount < 2 {
            service.filmAllHookVariants = false
        }
        if preservePageIndex {
            service.currentPageIndex = min(max(0, service.currentPageIndex), max(0, script.pages.count - 1))
        } else {
            service.currentPageIndex = 0
        }
        service.readPages.removeAll()
        service.currentFileURL = nil
        service.applyActiveLibraryScript(script)
    }

    private func deleteScript(_ script: DanteScript) {
        guard library.scripts.count > 1 else { return }
        if isRecording { stopRecording() }
        tableRead.stop()
        clearPageUndoStack()
        library.deleteScript(id: script.id)
        if service.currentFileURL == nil, let active = library.activeScript {
            loadScriptIntoEditor(active)
        }
        showTrashNotice(
            message: "Moved \"\(script.displayTitle)\" to Recently Deleted.",
            restoreScriptID: script.id
        )
    }

    private func restoreDeletedScript(id: UUID) {
        let outcome = library.restoreScript(id: id)
        guard let restored = outcome.restoredScript else { return }
        if service.currentFileURL == nil {
            loadScriptIntoEditor(restored)
        }
        if librarySegment == .recentlyDeleted && library.recentlyDeletedScripts.isEmpty {
            librarySegment = .all
        }
        if let fileName = outcome.previouslyLinkedFileName {
            showTrashNotice(
                message: "Restored \"\(restored.displayTitle)\". Previously linked to \(fileName) — re-link via File → Link Local Markdown File.",
                restoreScriptID: nil
            )
        } else if outcome.didResetDeletedFolder {
            showTrashNotice(
                message: "Restored \"\(restored.displayTitle)\" to Unfiled (original project was deleted).",
                restoreScriptID: nil
            )
        } else {
            showTrashNotice(
                message: "Restored \"\(restored.displayTitle)\".",
                restoreScriptID: nil
            )
        }
    }

    private func showTrashNotice(
        message: String,
        restoreScriptID: UUID?,
        undoPageAction: Bool = false,
        undoAIAction: (() -> Void)? = nil,
        isWarning: Bool = false
    ) {
        trashNoticeTask?.cancel()
        withAnimation(.easeInOut(duration: 0.18)) {
            trashNoticeMessage = message
            trashNoticeRestoreScriptID = restoreScriptID
            trashNoticeUndoPageAction = undoPageAction
            trashNoticeUndoAIAction = undoAIAction
            trashNoticeIsWarning = isWarning
        }
        trashNoticeTask = Task { @MainActor in
            try? await Task.sleep(for: .seconds(6))
            guard !Task.isCancelled else { return }
            dismissTrashNotice()
        }
    }

    private func dismissTrashNotice() {
        trashNoticeTask?.cancel()
        trashNoticeTask = nil
        withAnimation(.easeInOut(duration: 0.18)) {
            trashNoticeMessage = nil
            trashNoticeRestoreScriptID = nil
            trashNoticeUndoPageAction = false
            trashNoticeUndoAIAction = nil
        }
    }

    private func removePage(at index: Int) {
        guard service.pages.count > 1, service.pages.indices.contains(index) else { return }
        if isRecording { stopRecording() }
        tableRead.stop()

        let scope = currentDocumentScope
        let revision = library.remoteReloadRevision
        var pages = service.pages
        var pageTitles = service.pageTitles
        var currentIndex = service.currentPageIndex
        var readPages = service.readPages

        guard let snapshot = StudioPageUndoStack.removePage(
            at: index,
            pages: &pages,
            pageTitles: &pageTitles,
            currentPageIndex: &currentIndex,
            readPages: &readPages,
            scope: scope,
            remoteReloadRevision: revision
        ) else { return }

        withAnimation(.easeInOut(duration: 0.2)) {
            service.pages = pages
            service.pageTitles = pageTitles
            service.currentPageIndex = currentIndex
            service.readPages = readPages
            if case .library = scope, service.currentFileURL == nil {
                library.updateActivePages(service.pages, pageTitles: service.pageTitles)
            }
        }

        pageUndoStack.pushDeletedPage(snapshot)
        registerPageUndoAction()
        let label = snapshot.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? "Page \(index + 1)"
            : "\"\(snapshot.title)\""
        showTrashNotice(
            message: "Deleted \(label).",
            restoreScriptID: nil,
            undoPageAction: true
        )
    }

    private func registerPageUndoAction() {
        guard let undoManager = windowUndoManager else { return }
        undoManager.registerUndo(withTarget: service) { _ in
            MainActor.assumeIsolated {
                undoDeletedPage()
            }
        }
        undoManager.setActionName("Delete Page")
    }

    private func undoDeletedPage() {
        guard !service.isPrompterActive,
              !isRecording,
              !dictation.isFinalizing,
              !tableRead.lifecycle.isPlaying,
              !tableRead.lifecycle.isSynthesizing else {
            return
        }
        if tableRead.lifecycle.isSessionVisible {
            tableRead.stop()
        }
        let scope = currentDocumentScope
        let revision = library.remoteReloadRevision
        guard let snapshot = pageUndoStack.popUndo(for: scope, remoteReloadRevision: revision) else {
            return
        }

        var pages = service.pages
        var pageTitles = service.pageTitles
        var currentIndex = service.currentPageIndex
        var readPages = service.readPages
        StudioPageUndoStack.restorePage(
            snapshot,
            pages: &pages,
            pageTitles: &pageTitles,
            currentPageIndex: &currentIndex,
            readPages: &readPages
        )

        withAnimation(.easeInOut(duration: 0.2)) {
            service.pages = pages
            service.pageTitles = pageTitles
            service.currentPageIndex = currentIndex
            service.readPages = readPages
            if case .library = scope, service.currentFileURL == nil {
                library.updateActivePages(service.pages, pageTitles: service.pageTitles)
            }
        }
        dismissTrashNotice()

        if let undoManager = windowUndoManager {
            undoManager.registerUndo(withTarget: service) { _ in
                MainActor.assumeIsolated {
                    redoDeletedPage()
                }
            }
            undoManager.setActionName("Delete Page")
        }
        postAccessibilityAnnouncement("Restored deleted page.")
    }

    private func redoDeletedPage() {
        guard !service.isPrompterActive,
              !isRecording,
              !dictation.isFinalizing,
              !tableRead.lifecycle.isPlaying,
              !tableRead.lifecycle.isSynthesizing else {
            return
        }
        if tableRead.lifecycle.isSessionVisible {
            tableRead.stop()
        }
        let scope = currentDocumentScope
        let revision = library.remoteReloadRevision
        guard let snapshot = pageUndoStack.popRedo(for: scope, remoteReloadRevision: revision) else {
            return
        }

        var pages = service.pages
        var pageTitles = service.pageTitles
        var currentIndex = service.currentPageIndex
        var readPages = service.readPages
        guard StudioPageUndoStack.removePage(
            at: snapshot.index,
            pages: &pages,
            pageTitles: &pageTitles,
            currentPageIndex: &currentIndex,
            readPages: &readPages,
            scope: scope,
            remoteReloadRevision: revision
        ) != nil else { return }

        withAnimation(.easeInOut(duration: 0.2)) {
            service.pages = pages
            service.pageTitles = pageTitles
            service.currentPageIndex = currentIndex
            service.readPages = readPages
            if case .library = scope, service.currentFileURL == nil {
                library.updateActivePages(service.pages, pageTitles: service.pageTitles)
            }
        }
        registerPageUndoAction()
    }

    private func run() {
        if tableRead.lifecycle.isHandoffPending
            || MacCameraSessionCoordinator.shared.isHandoffPending {
            return
        }
        if tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing || AudioRoutingCoordinator.shared.isAcousticDrainPending {
            tableRead.handoffToTeleprompter { run() }
            return
        }
        if tableRead.lifecycle.isSessionVisible {
            tableRead.stop()
        }
        if MacCameraSessionCoordinator.shared.activeOwner == .filmPreflight {
            MacCameraSessionCoordinator.shared.handoffToPrompter(timeout: .milliseconds(800)) {
                run()
            }
            return
        }
        if isRecording {
            stopRecording { run() }
            return
        }
        guard hasAnyContent else { return }
        filmAudioMeter.stop()
        library.flushPendingDiskSave()
        showTakesHistory = false
        showWPMPopover = false
        showSpeakabilityPopover = false
        #if !APP_STORE
        isUpdateDropdownOpen = false
        #endif
        speakabilityFormatRequest = nil
        isTextFocused = false
        let allowScreenShareForThisTake = showOnScreenShareThisTakeOnly && settings.hideFromScreenShare
        showOnScreenShareThisTakeOnly = false
        service.onOverlayDismissed = {
            TextreamService.shared.readPages.removeAll()
            restoreSessionScreenShareOverrideIfNeeded()
            guard !TextreamService.shared.launchedExternally else { return }
            NSApp.activate(ignoringOtherApps: true)
            NSApp.windows.first(where: { AppWindowLifecyclePolicy.isMainStudioWindowCandidate($0) })?.makeKeyAndOrderFront(nil)
        }
        service.readPages.removeAll()
        let currentText = service.currentPageText.trimmingCharacters(in: .whitespacesAndNewlines)
        if currentText.isEmpty {
            if let firstNonEmpty = service.pages.firstIndex(where: { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                service.currentPageIndex = firstNonEmpty
            }
        }
        service.startCurrentPageWithOBSSyncIfNeeded(allowScreenShareOverride: allowScreenShareForThisTake)
    }

    // MARK: - Folders & Drag-and-Drop Helpers

    private func sidebarFolderRow(
        title: String,
        icon: String,
        tint: Color,
        count: Int,
        isSelected: Bool,
        isDropTargeted: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isSelected ? palette.accentText : tint)
                    .frame(width: 14)
                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? palette.textPrimary : palette.textSecondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text("\(count)")
                    .font(.system(size: 10, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                isDropTargeted
                    ? palette.accentSubtle
                    : (isSelected ? palette.surfaceHover : Color.clear),
                in: RoundedRectangle(cornerRadius: 7, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isDropTargeted ? palette.accent : Color.clear, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 8)
    }

    private func presentCreateFolderSheet() {
        editingFolderID = nil
        folderDraftName = ""
        folderDraftColor = .blue
        folderDraftIcon = DanteFolder.defaultIconName
        showFolderEditorSheet = true
    }

    private func presentEditFolderSheet(_ folder: DanteFolder) {
        editingFolderID = folder.id
        folderDraftName = folder.name
        folderDraftColor = folder.colorToken
        folderDraftIcon = folder.iconName
        showFolderEditorSheet = true
    }

    private func moveDraggedScripts(_ items: [String], toFolderID folderID: UUID?) -> Bool {
        var movedAny = false
        for rawID in items {
            if let uuid = UUID(uuidString: rawID.trimmingCharacters(in: .whitespacesAndNewlines)) {
                library.moveGroupToFolder(representativeID: uuid, toFolderID: folderID)
                movedAny = true
            }
        }
        return movedAny
    }

    // MARK: - Unified Multi-Format Import Pipeline

    private func handleDroppedFileProviders(_ providers: [NSItemProvider]) -> Bool {
        let urlProviders = providers.filter { $0.canLoadObject(ofClass: URL.self) }
        guard !urlProviders.isEmpty else { return false }

        let group = DispatchGroup()
        let lock = NSLock()
        var urls: [URL] = []

        for provider in urlProviders {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    lock.lock()
                    urls.append(url)
                    lock.unlock()
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            handleImportURLs(urls)
        }
        return true
    }

    private func handleImportURLs(_ urls: [URL]) {
        guard !hasBlockingSheetPresented else { return }
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty else { return }
        if fileURLs.allSatisfy({ ScriptThumbnailStore.isSupportedImageFileURL($0) }),
           let firstImage = fileURLs.first {
            guard workspaceView == .editor else {
                let msg = "Open a script in Write to attach a thumbnail image."
                showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
                LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
                return
            }
            if service.currentFileURL == nil {
                attachThumbnailFromURL(firstImage, autoExpandOnSuccess: true)
            } else {
                let msg = "Import this external .dante file into your library to attach a thumbnail."
                showTrashNotice(message: msg, restoreScriptID: nil, isWarning: true)
                LinkedFileActionsMac.postVoiceOverAnnouncement(msg, highPriority: true)
            }
            return
        }
        if service.currentFileURL != nil {
            guard service.confirmDiscardIfNeeded() else { return }
        }
        if isRecording { stopRecording() }

        let danteURLs = fileURLs.filter { $0.pathExtension.lowercased() == DanteAppLinks.fileExtension }
        let importableURLs = fileURLs.filter { ScriptImportFormat.isSupported(url: $0) }
        let unsupportedURLs = fileURLs.filter {
            $0.pathExtension.lowercased() != DanteAppLinks.fileExtension && !ScriptImportFormat.isSupported(url: $0)
        }

        if importableURLs.isEmpty && danteURLs.isEmpty {
            let names = unsupportedURLs.map(\.lastPathComponent).joined(separator: ", ")
            dropAlertTitle = "Unsupported File"
            dropError = "Could not import \(names). Supported formats: .md, .docx, .rtf, .txt, .pptx, .key, and .dante."
            return
        }

        if importableURLs.isEmpty, let firstDante = danteURLs.first {
            service.openFileAtURL(firstDante)
            workspaceView = .editor
            return
        }

        // Single .md or .docx file: inspect headings off-main-actor and show Import Options if headings exist
        if importableURLs.count == 1,
           let singleURL = importableURLs.first,
           let format = ScriptImportFormat.from(url: singleURL),
           format.supportsHeadingSplit {
            importGeneration &+= 1
            let generation = importGeneration
            isImporting = true
            Task {
                let headingCount = await Task.detached(priority: .userInitiated) {
                    ScriptImporter.inspectHeadingCount(at: singleURL, level: .h1AndH2)
                }.value
                await MainActor.run {
                    guard generation == importGeneration else { return }
                    isImporting = false
                    if headingCount > 0 {
                        pendingImportRequest = PendingScriptImport(
                            url: singleURL,
                            format: format,
                            detectedHeadingCount: headingCount
                        )
                    } else {
                        executeImports(
                            urls: [singleURL],
                            options: settings.defaultImportOptions,
                            targetFolderID: activeFolderFilterID
                        )
                    }
                }
            }
            return
        }

        executeImports(
            urls: importableURLs,
            options: settings.defaultImportOptions,
            targetFolderID: activeFolderFilterID
        )
    }

    private func executeImports(
        urls: [URL],
        options: ScriptImportOptions,
        targetFolderID: UUID?
    ) {
        guard !urls.isEmpty else { return }
        importGeneration &+= 1
        let generation = importGeneration
        isImporting = true

        Task {
            var importedDocs: [(URL, ImportedScriptDocument)] = []
            var failures: [String] = []

            for url in urls {
                do {
                    let doc = try await Task.detached(priority: .userInitiated) {
                        try await ScriptImporter.importDocument(from: url, options: options)
                    }.value
                    importedDocs.append((url, doc))
                } catch {
                    failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
                }
            }

            await MainActor.run {
                guard generation == importGeneration else { return }
                isImporting = false
                var lastCreated: DanteScript?
                for (url, doc) in importedDocs {
                    let created = library.createScript(
                        title: doc.title,
                        pages: doc.pages,
                        presetID: doc.suggestedPresetID ?? activePreset?.id,
                        folderID: targetFolderID,
                        pageTitles: doc.pageTitles
                    )
                    service.rememberDocumentURL(url)
                    lastCreated = created
                }
                if let lastCreated {
                    loadScriptIntoEditor(lastCreated)
                    service.currentPageIndex = 0
                    workspaceView = .editor
                }
                if !failures.isEmpty {
                    dropAlertTitle = importedDocs.isEmpty ? "Import Error" : "Partial Import Warning"
                    dropError = failures.joined(separator: "\n")
                }
            }
        }
    }

    private func stop() {
        service.overlayController.dismiss()
        service.readPages.removeAll()
        restoreSessionScreenShareOverrideIfNeeded()
        studioCoordinator.stageBlockedNotice = nil
    }

    // MARK: - Speakability Linter & Formatter

    private func scheduleSpeakabilityAnalysis(for text: String, immediate: Bool) {
        speakabilityAnalysisTask?.cancel()
        speakabilityAnalysisTask = nil

        guard settings.speakabilityLinterEnabled else {
            speakabilityReport = .empty()
            showSpeakabilityPopover = false
            return
        }
        guard !isRecording else { return }
        let configuration = settings.speakabilityConfiguration

        if immediate || text.utf16.count < 1_500 {
            let report = SpeakabilityAnalyzer.analyze(text, configuration: configuration)
            speakabilityReport = report
            if report.metrics.spokenWordCount == 0 {
                showSpeakabilityPopover = false
            }
            return
        }

        speakabilityAnalysisTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, !isRecording, settings.speakabilityLinterEnabled, service.currentPageText == text else { return }
            let activeConfig = settings.speakabilityConfiguration
            let report = await Task.detached(priority: .userInitiated) {
                SpeakabilityAnalyzer.analyze(text, configuration: activeConfig)
            }.value
            guard !Task.isCancelled, !isRecording, settings.speakabilityLinterEnabled, service.currentPageText == text else { return }
            speakabilityReport = report
            if report.metrics.spokenWordCount == 0 {
                showSpeakabilityPopover = false
            }
        }
    }

    private func triggerFormatForTeleprompter() {
        guard canFormatCurrentPage else { return }
        tableRead.stop()
        showSpeakabilityPopover = false
        showTakesHistory = false
        showWPMPopover = false
        speakabilityFormatRequest = SpeakabilityFormatCommand(
            configuration: settings.speakabilityConfiguration,
            explicitSelectionUTF16Range: nil,
            documentIdentity: editorDocumentIdentity
        )
    }

    private func handleFormatCompleted(_ result: SpokenLineFormatResult, isSelection: Bool) {
        let announcement = result.accessibilityAnnouncement(isSelection: isSelection, isMac: true)
        if let element: Any = NSApp?.mainWindow ?? NSApp {
            NSAccessibility.post(
                element: element,
                notification: .announcementRequested,
                userInfo: [
                    .announcement: announcement,
                    .priority: NSAccessibilityPriorityLevel.high.rawValue
                ]
            )
        }

        let bannerText: String
        if result.wasSkippedDueToSizeLimit {
            bannerText = "Script exceeds 200k characters — select a section to format"
        } else if !result.didChange {
            bannerText = isSelection
                ? "Selection is already formatted for teleprompter"
                : "Script is already formatted for teleprompter"
        } else {
            var details: [String] = []
            if result.sentencesSplit > 0 {
                details.append("\(result.sentencesSplit) \(result.sentencesSplit == 1 ? "line" : "lines") split")
            }
            if result.paragraphBreaksAdded > 0 {
                details.append("\(result.paragraphBreaksAdded) \(result.paragraphBreaksAdded == 1 ? "break" : "breaks") added")
            }
            if result.pronunciationHintsAdded > 0 {
                details.append("\(result.pronunciationHintsAdded) \(result.pronunciationHintsAdded == 1 ? "hint" : "hints")")
            }
            let summary = details.isEmpty ? "Spacing cleaned" : details.joined(separator: " · ")
            bannerText = "Formatted · \(summary) · Undo ⌘Z"
        }

        formatFeedbackTask?.cancel()
        formatFeedbackBanner = bannerText
        formatFeedbackTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(4_500))
            guard !Task.isCancelled else { return }
            formatFeedbackBanner = nil
            formatFeedbackTask = nil
        }
        scheduleSpeakabilityAnalysis(for: service.currentPageText, immediate: true)
    }

    private func dismissFormatFeedbackBanner() {
        formatFeedbackTask?.cancel()
        formatFeedbackTask = nil
        formatFeedbackBanner = nil
    }
}

// MARK: - Pending Import & Folder Sheets

private struct PendingScriptImport: Identifiable {
    let id = UUID()
    let url: URL
    let format: ScriptImportFormat
    let detectedHeadingCount: Int
}

private struct FolderEditorSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    let isEditing: Bool
    @Binding var name: String
    @Binding var colorToken: FolderColorToken
    @Binding var iconName: String
    let onCancel: () -> Void
    let onSave: () -> Void

    private static let iconOptions: [(symbol: String, label: String)] = [
        ("folder.fill", "Folder"),
        ("film.fill", "Film"),
        ("video.fill", "Video"),
        ("mic.fill", "Microphone"),
        ("sparkles", "Sparkles"),
        ("star.fill", "Star"),
        ("bookmark.fill", "Bookmark"),
        ("megaphone.fill", "Megaphone")
    ]

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text(isEditing ? "Edit Project Folder" : "New Project Folder")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(palette.textPrimary)
                Spacer()
                Button(action: onCancel) {
                    Image(systemName: "xmark")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(palette.textTertiary)
                        .frame(width: 24, height: 24)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Close")
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Project Name")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                TextField("e.g. YouTube Season 4, Sponsor Reads", text: $name)
                    .textFieldStyle(.roundedBorder)
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Color")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                HStack(spacing: 8) {
                    ForEach(FolderColorToken.allCases) { token in
                        let selected = colorToken == token
                        Button {
                            colorToken = token
                        } label: {
                            Circle()
                                .fill(token.resolvedColor(colorScheme: colorScheme))
                                .frame(width: 22, height: 22)
                                .overlay(
                                    Circle()
                                        .strokeBorder(palette.textPrimary, lineWidth: selected ? 2 : 0)
                                        .padding(-2)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(token.label)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }

            VStack(alignment: .leading, spacing: 6) {
                Text("Icon")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                HStack(spacing: 8) {
                    ForEach(Self.iconOptions, id: \.symbol) { option in
                        let selected = iconName == option.symbol
                        Button {
                            iconName = option.symbol
                        } label: {
                            Image(systemName: option.symbol)
                                .font(.system(size: 13, weight: .medium))
                                .foregroundStyle(selected ? colorToken.resolvedColor(colorScheme: colorScheme) : palette.textSecondary)
                                .frame(width: 30, height: 30)
                                .background(
                                    selected ? palette.surfaceHover : palette.surface,
                                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                                )
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                                        .strokeBorder(selected ? palette.accent : palette.borderSubtle, lineWidth: 1)
                                )
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(option.label)
                        .accessibilityAddTraits(selected ? .isSelected : [])
                    }
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "Save" : "Create Project", action: onSave)
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .background(palette.elevatedSurface)
    }
}

private struct ScriptImportOptionsSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    let request: PendingScriptImport
    let folders: [DanteFolder]
    let onCancel: () -> Void
    let onImport: (_ options: ScriptImportOptions, _ folderID: UUID?) -> Void
    let onLinkLive: ((_ writeBackEnabled: Bool, _ folderID: UUID?) -> Void)?

    @State private var linkLiveToFile: Bool = false
    @State private var writeBackEnabled: Bool = false
    @State private var splitHeadings: Bool
    @State private var splitLevel: MarkdownHeadingSplitLevel
    @State private var preserveBold: Bool
    @State private var selectedFolderID: UUID?

    init(
        request: PendingScriptImport,
        folders: [DanteFolder],
        initialOptions: ScriptImportOptions,
        initialFolderID: UUID?,
        onCancel: @escaping () -> Void,
        onImport: @escaping (_ options: ScriptImportOptions, _ folderID: UUID?) -> Void,
        onLinkLive: ((_ writeBackEnabled: Bool, _ folderID: UUID?) -> Void)? = nil
    ) {
        self.request = request
        self.folders = folders
        self.onCancel = onCancel
        self.onImport = onImport
        self.onLinkLive = onLinkLive
        _splitHeadings = State(initialValue: initialOptions.splitMarkdownHeadings)
        _splitLevel = State(initialValue: initialOptions.headingSplitLevel)
        _preserveBold = State(initialValue: initialOptions.preserveBoldEmphasis)
        _selectedFolderID = State(initialValue: initialFolderID)
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 10) {
                Image(systemName: linkLiveToFile ? "link.circle.fill" : "doc.text.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(palette.accentText)
                VStack(alignment: .leading, spacing: 2) {
                    Text(linkLiveToFile ? "Link \(request.format.displayName)" : "Import \(request.format.displayName)")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text("\(LinkedMarkdownCodec.sanitizeDisplayFileName(request.url.lastPathComponent)) · \(request.detectedHeadingCount) heading\(request.detectedHeadingCount == 1 ? "" : "s") detected")
                        .font(.system(size: 11))
                        .foregroundStyle(palette.textSecondary)
                        .lineLimit(1)
                }
                Spacer()
            }

            if onLinkLive != nil {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle("Link live to source file (stays synced)", isOn: $linkLiveToFile)
                        .font(.system(size: 12, weight: .medium))
                    if linkLiveToFile {
                        Toggle("Two-way write-back to file", isOn: $writeBackEnabled)
                            .font(.system(size: 12))
                            .padding(.leading, 16)
                        Text("Preserves YAML frontmatter, # Headings, [stage cues], and **bold** losslessly.")
                            .font(.system(size: 10.5))
                            .foregroundStyle(palette.textSecondary)
                            .padding(.leading, 16)
                    }
                }
            }

            if !linkLiveToFile {
                Toggle("Split into pages on headings", isOn: $splitHeadings)
                    .font(.system(size: 12, weight: .medium))

                if splitHeadings {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("Heading split level")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(palette.textSecondary)
                        Picker("Heading split level", selection: $splitLevel) {
                            ForEach(MarkdownHeadingSplitLevel.allCases) { level in
                                Text(level.displayName).tag(level)
                            }
                        }
                        .pickerStyle(.segmented)
                        .labelsHidden()
                    }
                }

                Toggle("Preserve **bold** vocal emphasis", isOn: $preserveBold)
                    .font(.system(size: 12, weight: .medium))
            }

            if !folders.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Save to Project")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(palette.textSecondary)
                    Picker("Project Folder", selection: $selectedFolderID) {
                        Text("Unfiled").tag(UUID?.none)
                        ForEach(folders) { folder in
                            Text(folder.name).tag(UUID?.some(folder.id))
                        }
                    }
                    .labelsHidden()
                }
            }

            HStack {
                Spacer()
                Button("Cancel", action: onCancel)
                    .keyboardShortcut(.cancelAction)
                Button(linkLiveToFile ? "Link Script" : "Import Script") {
                    if linkLiveToFile, let onLinkLive {
                        onLinkLive(writeBackEnabled, selectedFolderID)
                    } else {
                        let options = ScriptImportOptions(
                            splitMarkdownHeadings: splitHeadings,
                            headingSplitLevel: splitLevel,
                            preserveBoldEmphasis: preserveBold
                        )
                        onImport(options, selectedFolderID)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 400)
        .background(palette.elevatedSurface)
    }
}

// MARK: - About View

struct AboutView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var showAcknowledgements = false
    #if !APP_STORE
    @State private var updateController = AppUpdateController.shared
    #endif

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var appVersion: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        if let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String, !build.isEmpty {
            return "\(short) (\(build))"
        }
        return short
    }

    var body: some View {
        VStack(spacing: 16) {
            if let icon = NSImage(named: "AppIcon") {
                Image(nsImage: icon)
                    .resizable()
                    .frame(width: 76, height: 76)
                    .clipShape(RoundedRectangle(cornerRadius: 17, style: .continuous))
            }

            VStack(spacing: 4) {
                Text(DanteAppLinks.appName)
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(palette.textPrimary)
                Text("Version \(appVersion)")
                    .font(.system(size: 12, design: .monospaced))
                    .foregroundStyle(palette.textTertiary)
            }

            Text("A studio-grade teleprompter with Smart Follow speech tracking, on-device AI models, and creator workflow presets.")
                .font(.system(size: 13))
                .foregroundStyle(palette.textSecondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 12)

            HStack(spacing: 8) {
                Link(destination: DanteAppLinks.privacyURL) {
                    aboutPillLabel(icon: "hand.raised.fill", title: "Privacy")
                }

                Link(destination: DanteAppLinks.supportURL) {
                    aboutPillLabel(icon: "questionmark.circle.fill", title: "Support")
                }

                Button {
                    showAcknowledgements = true
                } label: {
                    aboutPillLabel(icon: "doc.text.fill", title: "Licenses")
                }
                .buttonStyle(.plain)
            }

            #if !APP_STORE
            if updateController.isConfiguredForSignedUpdates {
                let isDisabled = updateController.readyToInstallVersion == nil && !updateController.canTriggerManualCheck
                Button {
                    if updateController.readyToInstallVersion != nil {
                        updateController.installStagedUpdateNow()
                    } else {
                        updateController.checkForUpdates()
                    }
                } label: {
                    aboutPillLabel(
                        icon: updateController.readyToInstallVersion != nil ? "arrow.clockwise.circle.fill" : "arrow.down.circle.fill",
                        title: updateController.readyToInstallVersion.map { "Install Update v\($0)" } ?? "Check for Updates…"
                    )
                    .opacity(isDisabled ? 0.45 : 1)
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
            }
            #endif

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            VStack(spacing: 4) {
                Text(DanteAppLinks.companyName)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(palette.textSecondary)
                Text(DanteAppLinks.copyrightNotice)
                    .font(.system(size: 10))
                    .foregroundStyle(palette.textTertiary)
            }

            Button("OK") {
                dismiss()
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .padding(.top, 2)
        }
        .padding(24)
        .frame(width: 360)
        .background(palette.elevatedSurface)
        .sheet(isPresented: $showAcknowledgements) {
            OpenSourceLicensesView()
        }
    }

    private func aboutPillLabel(icon: String, title: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.system(size: 11, weight: .medium))
            Text(title)
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(palette.textPrimary)
        .padding(.horizontal, 11)
        .padding(.vertical, 6)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 7, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }
}

#if !APP_STORE
private struct UpdateDropdownDismissalModifier: ViewModifier {
    @Binding var isDropdownOpen: Bool
    let isRunning: Bool
    let isRecording: Bool
    let showQuickComposer: Bool
    let showURLImportSheet: Bool
    let showTakesHistory: Bool
    let showAbout: Bool
    let showOnboarding: Bool
    let directorModeEnabled: Bool
    let workspaceView: StudioWorkspaceView

    func body(content: Content) -> some View {
        content
            .onChange(of: isRunning) { _, active in
                if active && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: isRecording) { _, active in
                if active && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: showQuickComposer) { _, open in
                if open && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: showURLImportSheet) { _, open in
                if open && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: showTakesHistory) { _, open in
                if open && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: showAbout) { _, open in
                if open && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: showOnboarding) { _, open in
                if open && isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: directorModeEnabled) { _, _ in
                if isDropdownOpen { isDropdownOpen = false }
            }
            .onChange(of: workspaceView) { _, _ in
                if isDropdownOpen { isDropdownOpen = false }
            }
    }
}
#endif

private struct TableReadAwareMacEditor: View {
    let tableRead: TableReadController
    let currentPageIndex: Int
    @Binding var text: String
    let font: NSFont
    let highlightRange: NSRange?
    @Binding var caretPosition: Int?
    @Binding var editorCaretPosition: Int
    let onUserSelectionChange: (() -> Void)?
    let onDropImportURLs: (([URL]) -> Void)?
    let onDropThumbnailURLs: (([URL]) -> Void)?
    let documentIdentity: String
    let speakabilityDiagnostics: [SpeakabilityDiagnostic]
    let speakabilitySourceUTF16Length: Int?
    let speakabilityHighlightsEnabled: Bool
    let isDictating: Bool
    let formatRequest: SpeakabilityFormatCommand?
    let focusRequest: SpeakabilityFocusRequest?
    let onSelectionHasTextChanged: ((Bool) -> Void)?
    let onConsumeFormatRequest: ((UUID) -> Void)?
    let onFormatCompleted: ((SpokenLineFormatResult, Bool) -> Void)?
    let onConsumeFocusRequest: ((UUID) -> Void)?
    let onMarkedTextStateChanged: ((Bool) -> Void)?
    let isSlashMenuOpen: Bool
    let slashInsertRequest: SlashSnippetInsertCommand?
    let onSlashMatchChanged: ((SlashCommandMatch?, CGRect?) -> Void)?
    let onSlashKeyCommand: ((SlashCommandKeyEvent) -> Bool)?
    let onConsumeSlashInsertRequest: ((UUID) -> Void)?
    let hasPendingStructuralUndo: Bool
    let editorFocusRequestID: UUID?
    let onConsumeEditorFocusRequest: ((UUID) -> Void)?

    var body: some View {
        let highlight = tableRead.highlight
        let activeRange: NSRange? = (highlight.activePageIndex >= 0 && highlight.activePageIndex == currentPageIndex)
            ? highlight.activeHighlightRange
            : nil
        HighlightingTextEditor(
            text: $text,
            font: font,
            highlightRange: highlightRange,
            playbackHighlightRange: activeRange,
            caretPosition: $caretPosition,
            editorCaretPosition: $editorCaretPosition,
            onUserSelectionChange: onUserSelectionChange,
            onDropImportURLs: onDropImportURLs,
            onDropThumbnailURLs: onDropThumbnailURLs,
            documentIdentity: documentIdentity,
            speakabilityDiagnostics: speakabilityDiagnostics,
            speakabilitySourceUTF16Length: speakabilitySourceUTF16Length,
            speakabilityHighlightsEnabled: speakabilityHighlightsEnabled,
            isDictating: isDictating,
            formatRequest: formatRequest,
            focusRequest: focusRequest,
            onSelectionHasTextChanged: onSelectionHasTextChanged,
            onConsumeFormatRequest: onConsumeFormatRequest,
            onFormatCompleted: onFormatCompleted,
            onConsumeFocusRequest: onConsumeFocusRequest,
            onMarkedTextStateChanged: onMarkedTextStateChanged,
            isSlashMenuOpen: isSlashMenuOpen,
            slashInsertRequest: slashInsertRequest,
            onSlashMatchChanged: onSlashMatchChanged,
            onSlashKeyCommand: onSlashKeyCommand,
            onConsumeSlashInsertRequest: onConsumeSlashInsertRequest,
            hasPendingStructuralUndo: hasPendingStructuralUndo,
            editorFocusRequestID: editorFocusRequestID,
            onConsumeEditorFocusRequest: onConsumeEditorFocusRequest
        )
    }
}

#Preview {
    ContentView()
}

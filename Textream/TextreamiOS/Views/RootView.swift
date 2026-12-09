import Foundation
import SwiftUI
import UIKit
import UniformTypeIdentifiers

enum IOSStudioStage: String, CaseIterable, Identifiable, Sendable {
    case write
    case rehearse
    case film
    case review

    var id: String { rawValue }

    var label: String {
        switch self {
        case .write:    return "Write"
        case .rehearse: return "Rehearse"
        case .film:     return "Film"
        case .review:   return "Review"
        }
    }

    var systemImage: String {
        switch self {
        case .write:    return "square.and.pencil"
        case .rehearse: return "waveform"
        case .film:     return "video.fill"
        case .review:   return "film.stack"
        }
    }
}

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Bindable var model: AppModel
    @State private var activeStage: IOSStudioStage = .write
    @State private var reviewRecordingsStore = SavedRecordingsStore()
    @State private var isShowingPaceCalibration = false
    @State private var floatingActionOverlayHeight = RootFloatingActionLayout.fallbackOverlayHeight
    @State private var isShowingExpandedScriptEditor = false
    @State private var isInlineScriptEditorFocused = false
    @State private var isDroppingDocument = false
    @State private var dropImportError: String? = nil
    @State private var openStudioRemoteAfterSheetDismiss = false
    @State private var openRambleAfterQuickComposerDismiss = false
    @State private var openURLImporterAfterLibraryDismiss = false
    @State private var openURLImporterAfterQuickComposerDismiss = false
    @State private var openQuickComposerAfterURLImporterDismiss = false
    @State private var urlImportSessionID = UUID()
    @State private var pendingRamblePresetID: CreatorPresetID?
    @State private var pendingRambleInitialText = ""
    @State private var startSessionAfterRambleDismiss = false
    @State private var languageSuggestions = SpeechLanguageSuggestionCoordinator()
    @State private var foldLayout: PromptFoldLayout?
    @State private var tableRead = TableReadController()

    // View-local Speakability state (independent from ExpandedScriptEditor)
    @State private var speakabilityReport: SpeakabilityReport = .empty()
    @State private var speakabilityAnalysisTask: Task<Void, Never>?
    @State private var speakabilityFormatRequest: SpeakabilityFormatCommand?
    @State private var speakabilityUndoRequestID: UUID?
    @State private var speakabilityFocusRequest: SpeakabilityFocusRequest?
    @State private var sectionBreakdownCache = SectionBreakdownCacheBox()
    @State private var lastSelectedSectionID: String?
    @State private var inspectedDiagnostic: SpeakabilityDiagnostic?
    @State private var editorHasSelection = false
    @State private var capturedSelectionRange: NSRange?
    @State private var editorCaretLocation: Int = 0
    @State private var isShowingSpeakabilitySheet: Bool
    @State private var activeAICopilotAction: AIScriptActionKind? = nil
    @State private var isShowingAIHookSuggestions = false
    @State private var isShowingAIPronunciationSuggestions = false
    @State private var isShowingAIPacingCritique = false
    @State private var isShowingAITitleGenerator = false
    @State private var isShowingThumbnailStudio = false
    @State private var isShowingPublishPack = false
    @State private var isShowingFormatsAndAudits = false
    @State private var iosReviewShowsApproval = false
    @State private var publishingBundleRefreshRevision = 0
    @State private var openSettingsAfterSpeakabilityDismiss = false
    @State private var pendingAICopilotAfterSpeakabilityDismiss: AIScriptActionKind? = nil
    @State private var openAIPronunciationsAfterSpeakabilityDismiss = false
    @State private var openAIPacingCritiqueAfterSpeakabilityDismiss = false
    @State private var formatUndoSummary: String?
    @State private var formatUndoCanUndo = false
    @State private var formatUndoTask: Task<Void, Never>?
    @State private var lastFormattedScript: String?
    @State private var aiUndoSnapshot: (scriptID: UUID, pageIndex: Int, previousText: String)? = nil
    @State private var isComposingMarkedText = false
    @State private var isRelocatingLinkedFile = false
    @State private var linkedFileErrorMessage: String? = nil
    @State private var slashSession = SlashCommandSessionState()
    @State private var snippetDraftTrigger: String? = nil
    @AppStorage("dante.packagingHeaderExpanded") private var isPackagingHeaderExpanded = false
    @State private var isShowingPackagingSheet = false
    @State private var packagingErrorMessage: String? = nil
    @State private var iPadColumnVisibility: NavigationSplitViewVisibility = .automatic

    init(model: AppModel, initialShowSpeakabilitySheet: Bool = false) {
        self.model = model
        _isShowingSpeakabilitySheet = State(initialValue: initialShowSpeakabilitySheet)
    }

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var editorDocumentIdentity: String {
        "\(model.selectedScriptID.uuidString)#\(model.selectedPageIndex)"
    }

    private var canFormatScript: Bool {
        model.script.contains(where: { !$0.isWhitespace && !$0.isNewline })
    }

    var body: some View {
        let baseContent = GeometryReader { geometry in
            ZStack {
                AppBackground()
                    .ignoresSafeArea()

                if let foldLayout {
                    // Hardware foldables bypass bottom tab chrome to keep PromptFoldLayout intact (`UX-7`).
                    foldedLayout(foldLayout)
                        .accessibilityAction(.magicTap) {
                            toggleIOSTableRead()
                        }
                } else if horizontalSizeClass == .regular && geometry.size.width > 700 {
                    iPadSplitWorkspace(geometry: geometry)
                } else {
                    iPhoneTabbedWorkspace(geometry: geometry)
                }
            }
        }
        .background {
            // Measure the fold with the keyboard ignored. On a tabletop the
            // keyboard rises over the half on the table; measuring the space
            // above it would lose the split, and the script editor with its
            // focus, in the middle of typing.
            GeometryReader { proxy in
                let fold = PromptFoldLayout.current(in: proxy)
                Color.clear
                    .onChange(of: fold, initial: true) { _, fold in
                        foldLayout = fold
                    }
            }
            .ignoresSafeArea(.keyboard)
        }
        .onChange(of: activeStage) { _, newStage in
            handleStageTransition(to: newStage)
        }
        .onChange(of: model.isShowingSession) { wasShowing, isShowing in
            if wasShowing && !isShowing {
                Task { await reviewRecordingsStore.refreshIfAuthorized() }
            }
        }
        .sheet(isPresented: $isShowingPaceCalibration) {
            PaceCalibrationSheet(model: model)
        }
        let withPrimarySheets = withPrimaryPresentationModifiers(baseContent)
        let withSynthesisSheets = withSynthesisPresentationModifiers(withPrimarySheets)
        return withSpeakabilityModifiers(withSynthesisSheets)
    }

    private func handleStageTransition(to newStage: IOSStudioStage) {
        isInlineScriptEditorFocused = false
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder),
            to: nil,
            from: nil,
            for: nil
        )
        if newStage == .film {
            if tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing || AudioRoutingCoordinator.shared.isAcousticDrainPending {
                tableRead.handoffToTeleprompter {}
            } else if tableRead.lifecycle.isSessionVisible {
                tableRead.stop()
            }
        } else if newStage == .review {
            tableRead.stop()
            Task { await reviewRecordingsStore.refreshIfAuthorized() }
        }
    }

    private func iPhoneTabbedWorkspace(geometry: GeometryProxy) -> some View {
        TabView(selection: $activeStage) {
            // Write tab
            ScrollView {
                VStack(spacing: 14) {
                    header
                    editorPanel
                        .frame(minHeight: max(300, geometry.size.height * 0.52))
                    writeStageQuickFooter
                }
                .padding(.horizontal, 16)
                .padding(.top, 10)
                .padding(.bottom, 18)
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if tableRead.lifecycle.isSessionVisible {
                    iosCompactTableReadDock
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                }
            }
            .background(AppBackground().ignoresSafeArea())
            .accessibilityAction(.magicTap) {
                toggleIOSTableRead()
            }
            .tabItem {
                Label(IOSStudioStage.write.label, systemImage: IOSStudioStage.write.systemImage)
            }
            .tag(IOSStudioStage.write)
            .accessibilityIdentifier("iosTabWrite")

            // Rehearse tab
            rehearseStageView
                .background(AppBackground().ignoresSafeArea())
                .accessibilityAction(.magicTap) {
                    toggleIOSTableRead()
                }
                .tabItem {
                    Label(IOSStudioStage.rehearse.label, systemImage: IOSStudioStage.rehearse.systemImage)
                }
                .tag(IOSStudioStage.rehearse)
                .accessibilityIdentifier("iosTabRehearse")

            // Film tab — Preflight setup screen ONLY (never auto-launches camera on tab tap, `UX-7`)
            filmPreflightStageView
                .background(AppBackground().ignoresSafeArea())
                .tabItem {
                    Label(IOSStudioStage.film.label, systemImage: IOSStudioStage.film.systemImage)
                }
                .tag(IOSStudioStage.film)
                .accessibilityIdentifier("iosTabFilm")

            // Review tab — Top-level SavedRecordingsGallery with zero camera activation
            SavedRecordingsGallery(
                store: reviewRecordingsStore,
                roughCutOptions: model.roughCutOptions,
                fallbackLocaleIdentifier: model.speechLocaleIdentifier,
                pronunciationDictionaryProvider: { [model] in
                    await MainActor.run { model.pronunciationDictionary }
                },
                presentationMode: .tab
            )
            .tabItem {
                Label(IOSStudioStage.review.label, systemImage: IOSStudioStage.review.systemImage)
            }
            .tag(IOSStudioStage.review)
            .accessibilityIdentifier("iosTabReview")
        }
        .tint(palette.accent)
    }

    private func iPadSplitWorkspace(geometry: GeometryProxy) -> some View {
        NavigationSplitView(columnVisibility: $iPadColumnVisibility) {
            List {
                Section("Stages") {
                    ForEach(IOSStudioStage.allCases) { stage in
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy) {
                                activeStage = stage
                            }
                        } label: {
                            Label(stage.label, systemImage: stage.systemImage)
                                .font(.subheadline.weight(activeStage == stage ? .semibold : .regular))
                                .foregroundStyle(activeStage == stage ? palette.accentText : palette.textPrimary)
                                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(activeStage == stage ? .isSelected : [])
                        .accessibilityIdentifier("ipadStageRow_\(stage.rawValue)")
                    }
                }

                Section("Scripts") {
                    ForEach(model.scripts.prefix(12)) { script in
                        let isCurrent = script.id == model.selectedScriptID
                        Button {
                            model.selectScript(script)
                            if activeStage == .review {
                                activeStage = .write
                            }
                        } label: {
                            HStack(spacing: 8) {
                                Image(systemName: isCurrent ? "doc.text.fill" : "doc.text")
                                    .foregroundStyle(isCurrent ? palette.accentText : palette.textSecondary)
                                Text(script.displayTitle)
                                    .font(.subheadline.weight(isCurrent ? .semibold : .regular))
                                    .foregroundStyle(palette.textPrimary)
                                    .lineLimit(1)
                            }
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }

                    Button {
                        model.isShowingLibrary = true
                    } label: {
                        Label("All Scripts & Trash…", systemImage: "square.grid.2x2")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.accentText)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
            .navigationTitle(DanteAppLinks.shortName)
            .listStyle(.sidebar)
        } detail: {
            VStack(spacing: 0) {
                HStack(spacing: 12) {
                    Label(activeStage.label, systemImage: activeStage.systemImage)
                        .font(.headline)
                        .foregroundStyle(palette.textPrimary)

                    Spacer(minLength: 8)
                    studioRemoteButton
                    quickComposeButton
                    settingsButton
                }
                .padding(.horizontal, 18)
                .padding(.vertical, 10)
                .background(palette.surface)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(palette.borderSubtle).frame(height: 1)
                }

                Group {
                    switch activeStage {
                    case .write:
                        VStack(spacing: 14) {
                            editorPanel
                            if tableRead.lifecycle.isSessionVisible {
                                iosCompactTableReadDock
                            }
                            writeStageQuickFooter
                        }
                        .padding(.horizontal, 18)
                        .padding(.vertical, 14)
                        .accessibilityAction(.magicTap) {
                            toggleIOSTableRead()
                        }
                    case .rehearse:
                        rehearseStageView
                            .accessibilityAction(.magicTap) {
                                toggleIOSTableRead()
                            }
                    case .film:
                        filmPreflightStageView
                    case .review:
                        VStack(spacing: 0) {
                            ViewThatFits(in: .horizontal) {
                                HStack(spacing: 8) {
                                    Picker("Review Mode", selection: $iosReviewShowsApproval) {
                                        Text("Takes").tag(false)
                                        Text("Approval").tag(true)
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()
                                    .frame(minWidth: 140, maxWidth: 180)
                                    .accessibilityIdentifier("iosReviewSubmodePicker")
                                    Spacer(minLength: 4)
                                    DanteIOSButton(
                                        "Audits",
                                        icon: "slider.horizontal.below.rectangle",
                                        style: .secondary,
                                        compact: true,
                                        palette: palette
                                    ) {
                                        isShowingFormatsAndAudits = true
                                    }
                                    .accessibilityIdentifier("iosReviewOpenFormatsAndAuditsButton")
                                    if model.geminiEnabled {
                                        DanteIOSButton(
                                            "Publish Pack",
                                            icon: "sparkles.rectangle.stack",
                                            style: .primary,
                                            compact: true,
                                            palette: palette
                                        ) {
                                            isShowingPublishPack = true
                                        }
                                        .accessibilityIdentifier("iosReviewOpenPublishPackButton")
                                    }
                                }
                                VStack(spacing: 8) {
                                    Picker("Review Mode", selection: $iosReviewShowsApproval) {
                                        Text("Takes").tag(false)
                                        Text("Approval").tag(true)
                                    }
                                    .pickerStyle(.segmented)
                                    .labelsHidden()
                                    .accessibilityIdentifier("iosReviewSubmodePicker")
                                    HStack(spacing: 8) {
                                        DanteIOSButton(
                                            "Audits",
                                            icon: "slider.horizontal.below.rectangle",
                                            style: .secondary,
                                            compact: true,
                                            fullWidth: true,
                                            palette: palette
                                        ) {
                                            isShowingFormatsAndAudits = true
                                        }
                                        .accessibilityIdentifier("iosReviewOpenFormatsAndAuditsButton")
                                        if model.geminiEnabled {
                                            DanteIOSButton(
                                                "Publish Pack",
                                                icon: "sparkles.rectangle.stack",
                                                style: .primary,
                                                compact: true,
                                                fullWidth: true,
                                                palette: palette
                                            ) {
                                                isShowingPublishPack = true
                                            }
                                            .accessibilityIdentifier("iosReviewOpenPublishPackButton")
                                        }
                                    }
                                }
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(palette.surface)
                            Divider().overlay(palette.borderSubtle)
                            if iosReviewShowsApproval {
                                let currentPackaging = model.activeScript?.packaging
                                PublishApprovalViewIOS(
                                    scriptID: model.selectedScriptID,
                                    scriptTitle: model.activeScript?.displayTitle ?? "Current Script",
                                    scriptText: model.activePages.joined(separator: "\n\n"),
                                    workingTitle: currentPackaging?.chosenWorkingTitle ?? (model.activeScript?.displayTitle ?? "Current Script"),
                                    winningThumbnailAssetID: currentPackaging?.thumbnailAssetID,
                                    thumbnailStore: model.thumbnailStore,
                                    refreshRevision: publishingBundleRefreshRevision,
                                    onOpenPublishPack: model.geminiEnabled ? {
                                        isShowingPublishPack = true
                                    } : nil,
                                    onOpenFormatsAndAudits: {
                                        isShowingFormatsAndAudits = true
                                    }
                                )
                            } else {
                                SavedRecordingsGallery(
                                    store: reviewRecordingsStore,
                                    roughCutOptions: model.roughCutOptions,
                                    fallbackLocaleIdentifier: model.speechLocaleIdentifier,
                                    pronunciationDictionaryProvider: { [model] in
                                        await MainActor.run { model.pronunciationDictionary }
                                    },
                                    presentationMode: .tab
                                )
                            }
                        }
                        .onChange(of: hasActiveAISheet) { _, isActive in
                            if !isActive {
                                publishingBundleRefreshRevision &+= 1
                            }
                        }
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(AppBackground().ignoresSafeArea())
            }
        }
    }

    private var writeStageQuickFooter: some View {
        HStack(spacing: 10) {
            Button {
                activeStage = .rehearse
            } label: {
                Label("Rehearse", systemImage: "waveform")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                activeStage = .film
            } label: {
                Label("Film Preflight →", systemImage: "video.fill")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("iosWriteAdvanceToFilmButton")
        }
    }

    private var rehearseStageView: some View {
        let issueCount = speakabilityReport.diagnostics.count
        return ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if horizontalSizeClass != .regular {
                    header
                }

                // Embedded Primary Home for Audio Table Read (`#45`, `AGENTS.md §6.1`, `SIMP-5`)
                TableReadStudioPanel(
                    tableRead: tableRead,
                    pages: model.activePages,
                    activeHook: model.activeHookText,
                    localeIdentifier: model.effectiveSpeechLocaleIdentifier,
                    canStart: model.canStart && canPresentAudioTools,
                    primaryButtonAccessibilityID: "iosRehearseTableReadButton",
                    preferredProvider: $model.preferredSynthesisProvider,
                    selectedKokoroVoiceID: $model.synthesisVoiceID,
                    selectedAppleVoiceID: $model.appleSynthesisVoiceID,
                    onStartRequested: { startIOSTableRead() },
                    onRereadFromHere: { rereadIOSTableReadFromHere() },
                    onEditInWrite: { pageIdx, utf16Loc in
                        let targetPage: Int
                        let targetLoc: Int
                        if pageIdx == SpeechSynthesisPlanner.activeHookPageIndex {
                            targetPage = 0
                            targetLoc = 0
                        } else {
                            targetPage = max(0, min(pageIdx, max(0, model.activePages.count - 1)))
                            targetLoc = max(0, utf16Loc)
                        }
                        if targetPage < model.activePages.count {
                            model.selectPage(at: targetPage)
                        }
                        activeStage = .write
                        speakabilityFocusRequest = SpeakabilityFocusRequest(
                            utf16Range: NSRange(location: targetLoc, length: 0),
                            diagnosticHeadline: "Table Read",
                            selectRange: false,
                            targetPageIndex: targetPage
                        )
                    },
                    onVoiceChanged: { applyIOSVoicePreferencesAndRestartIfActive() }
                )

                if model.activePackagingSnapshot.hasContent {
                    PackagingReferenceBanner(
                        snapshot: model.activePackagingSnapshot,
                        style: .preShootCard,
                        thumbnailStore: model.thumbnailStore,
                        hydrationRevision: model.thumbnailHydrationRevision,
                        palette: palette,
                        compact: horizontalSizeClass != .regular,
                        onRequestHydrateThumbnail: { model.hydrateThumbnailIfNeeded(assetID: $0) },
                        onAction: { isShowingPackagingSheet = true },
                        actionLabel: "Edit"
                    )
                    .accessibilityIdentifier("iosRehearsePackagingBanner")
                }

                VStack(spacing: 10) {

                    Button {
                        inspectedDiagnostic = nil
                        isShowingSpeakabilitySheet = true
                    } label: {
                        HStack {
                            Label(
                                issueCount == 0 ? "Speakability: Reads Smoothly" : "Speakability: \(issueCount) \(issueCount == 1 ? "line" : "lines") to review",
                                systemImage: issueCount == 0 ? "checkmark.seal.fill" : "exclamationmark.bubble.fill"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(issueCount == 0 ? palette.statusSuccess : palette.statusWarningText)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosRehearseSpeakabilityButton")

                    Button {
                        tableRead.stop()
                        model.isShowingPronunciationEditor = true
                    } label: {
                        HStack {
                            Label("Pronunciation Dictionary", systemImage: "character.book.closed")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosRehearsePronunciationsButton")

                    Button {
                        tableRead.stop()
                        model.isShowingRehearsalStudio = true
                    } label: {
                        HStack {
                            Label("Practice Rehearsal Studio", systemImage: "person.2.wave.2")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canStart)
                    .accessibilityIdentifier("iosRehearsePracticeStudioButton")

                    Button {
                        tableRead.stop()
                        model.isShowingVoiceoverStudio = true
                    } label: {
                        HStack {
                            Label("Voiceover Studio", systemImage: "waveform.and.person.filled")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!model.canStart)
                    .accessibilityIdentifier("iosRehearseVoiceoverStudioButton")

                    Button {
                        isShowingPaceCalibration = true
                    } label: {
                        HStack {
                            Label(
                                model.hasCalibratedPace
                                    ? "Speaking Pace: \(model.effectiveBaselineWPM) WPM (Recalibrate)"
                                    : "Calibrate Speaking Pace (30s)",
                                systemImage: "gauge.with.needle"
                            )
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(palette.textTertiary)
                        }
                        .padding(.horizontal, 14)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("iosRehearseCalibratePaceButton")

                    Button {
                        activeStage = .film
                    } label: {
                        Label("Ready to Film →", systemImage: "video.fill")
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 48)
                            .background(palette.accent, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.top, 4)
                    .accessibilityIdentifier("iosRehearseAdvanceToFilmButton")
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 12)
            .padding(.bottom, 24)
        }
        .scrollIndicators(.hidden)
    }

    private var filmPreflightStageView: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(spacing: 14) {
                    if horizontalSizeClass != .regular {
                        header
                    }
                    if model.activePackagingSnapshot.hasContent {
                        PackagingReferenceBanner(
                            snapshot: model.activePackagingSnapshot,
                            style: .preShootCard,
                            thumbnailStore: model.thumbnailStore,
                            hydrationRevision: model.thumbnailHydrationRevision,
                            palette: palette,
                            compact: horizontalSizeClass != .regular,
                            onRequestHydrateThumbnail: { model.hydrateThumbnailIfNeeded(assetID: $0) },
                            onAction: { isShowingPackagingSheet = true },
                            actionLabel: "Edit"
                        )
                        .accessibilityIdentifier("iosFilmPackagingBanner")
                    }
                    setupPanel
                }
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(
                    .bottom,
                    RootFloatingActionLayout.contentBottomClearance(
                        measuredOverlayHeight: floatingActionOverlayHeight
                    )
                )
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)

            floatingStartAction(
                horizontalPadding: 16,
                bottomPadding: RootFloatingActionLayout.portraitBottomPadding
            )
        }
    }

    private func withPrimaryPresentationModifiers<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $model.isShowingSettings, onDismiss: {
                if model.refreshSynthesisPreferencesFromDefaults() {
                    applyIOSVoicePreferencesAndRestartIfActive()
                }
                if openStudioRemoteAfterSheetDismiss {
                    openStudioRemoteAfterSheetDismiss = false
                    model.isShowingStudioRemote = true
                }
            }) {
                SettingsView(model: model, onOpenStudioRemote: {
                    openStudioRemoteAfterSheetDismiss = true
                })
            }
            .sheet(isPresented: $model.isShowingLibrary, onDismiss: {
                if openStudioRemoteAfterSheetDismiss {
                    openStudioRemoteAfterSheetDismiss = false
                    model.isShowingStudioRemote = true
                } else if openURLImporterAfterLibraryDismiss {
                    openURLImporterAfterLibraryDismiss = false
                    openURLImporterSheet(
                        initialURL: model.pendingImportURLString,
                        folderID: model.pendingImportFolderID
                    )
                }
            }) {
                ScriptLibrarySheet(
                    model: model,
                    onOpenStudioRemote: {
                        openStudioRemoteAfterSheetDismiss = true
                    },
                    onImportFromURL: { folderID in
                        model.pendingImportURLString = ""
                        model.pendingImportFolderID = folderID
                        openURLImporterAfterLibraryDismiss = true
                    }
                )
            }
            .sheet(isPresented: $model.isShowingQuickComposer, onDismiss: {
                if openRambleAfterQuickComposerDismiss {
                    openRambleAfterQuickComposerDismiss = false
                    openRambleSheet(
                        presetID: pendingRamblePresetID,
                        initialText: pendingRambleInitialText
                    )
                } else if openURLImporterAfterQuickComposerDismiss {
                    openURLImporterAfterQuickComposerDismiss = false
                    openURLImporterSheet(
                        initialURL: model.pendingImportURLString,
                        folderID: model.pendingImportFolderID
                    )
                }
            }) {
                QuickComposerSheet(
                    model: model,
                    onOpenRamble: { presetID, initialText in
                        pendingRamblePresetID = presetID
                        pendingRambleInitialText = initialText
                        openRambleAfterQuickComposerDismiss = true
                    },
                    onImportFromURL: { initialURL, folderID in
                        model.pendingImportURLString = initialURL ?? ""
                        model.pendingImportFolderID = folderID
                        openURLImporterAfterQuickComposerDismiss = true
                    }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $model.isShowingURLImporter, onDismiss: {
                model.pendingImportURLString = ""
                model.pendingImportFolderID = nil
                if openQuickComposerAfterURLImporterDismiss {
                    openQuickComposerAfterURLImporterDismiss = false
                    if !model.isShowingSession {
                        model.isShowingQuickComposer = true
                    }
                }
            }) {
                URLImportSheet(
                    model: model,
                    initialURLString: model.pendingImportURLString,
                    initialFolderID: model.pendingImportFolderID,
                    onPasteManually: {
                        openQuickComposerAfterURLImporterDismiss = true
                    },
                    onImported: {
                        activeStage = .write
                    }
                )
                .id(urlImportSessionID)
            }
            .sheet(isPresented: $model.isShowingRambleSheet, onDismiss: {
                pendingRamblePresetID = nil
                pendingRambleInitialText = ""
                if startSessionAfterRambleDismiss {
                    startSessionAfterRambleDismiss = false
                    model.startSession()
                }
            }) {
                IOSRambleSheet(
                    model: model,
                    initialPresetID: pendingRamblePresetID ?? model.activePreset?.id,
                    initialSeedText: pendingRambleInitialText,
                    onRequestStartSession: {
                        startSessionAfterRambleDismiss = true
                    }
                )
            }
            .sheet(isPresented: $model.isShowingOnboarding) {
                CreatorOnboardingSheet(model: model)
            }
            .sheet(isPresented: $model.isShowingStudioRemote) {
                StudioRemoteView(model: model)
                    .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .fullScreenCover(isPresented: $isShowingExpandedScriptEditor) {
                ExpandedScriptEditor(
                    model: model,
                    languageSuggestions: languageSuggestions
                )
            }
            .fullScreenCover(isPresented: $model.isShowingSession) {
                PromptSessionView(
                    configuration: model.configuration(),
                    onScrollSpeedChanged: { speed in
                        model.scrollSpeed = speed
                    },
                    onDisplaySettingsChanged: { settings in
                        model.mirrorEnabled = settings.mirrorEnabled
                        model.mirrorAxis = settings.mirrorAxis
                        model.readingPosition = settings.readingPosition
                        model.fontSize = settings.fontSize
                        model.readingMarginPercent = settings.readingMarginPercent
                        model.lineSpacingMultiplier = settings.lineSpacingMultiplier
                        model.eyeLineIndicatorStyle = settings.eyeLineIndicatorStyle
                        model.smartTextFit = settings.smartTextFit
                        model.showPhoneticHints = settings.showPhoneticHints
                    },
                    onCaptureSettingsChanged: { rigSettings in
                        model.applyCaptureRigSettings(rigSettings)
                    },
                    onPagesDidUpdate: { pages, scriptID in
                        model.updatePages(pages, forScriptID: scriptID)
                        tableRead.markTimelineStaleIfSourceChanged(
                            pages: model.activePages,
                            activeHook: model.activeHookText
                        )
                    },
                    onHookVariantDidUpdate: { scriptID, variantIndex, expectedText, newText in
                        model.updateHookVariant(
                            scriptID: scriptID,
                            at: variantIndex,
                            replacing: expectedText,
                            with: newText
                        )
                        tableRead.markTimelineStaleIfSourceChanged(
                            pages: model.activePages,
                            activeHook: model.activeHookText
                        )
                    }
                )
                .preferredColorScheme(.dark)
            }
            .alert("Import Error", isPresented: Binding(
                get: { dropImportError != nil },
                set: { if !$0 { dropImportError = nil } }
            )) {
                Button("OK") { dropImportError = nil }
            } message: {
                Text(dropImportError ?? "")
            }
            .onChange(of: model.sessionMode) { _, mode in
                if mode == .record { model.cameraEnabled = true }
            }
            .onChange(of: model.effectiveSpeechLocaleIdentifier) { _, localeIdentifier in
                tableRead.stop()
                guard !isShowingExpandedScriptEditor else { return }
                let preserved = model.consumePendingSuppressedLanguage(for: model.selectedScriptID)
                languageSuggestions.reset(
                    text: model.script,
                    currentLocaleIdentifier: localeIdentifier,
                    preserveIgnoredLanguage: preserved
                )
            }
            .onAppear {
                tableRead.targetWPM = model.activeTargetWPM
                syncIOSTableReadConfiguration()
                scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
                let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
                if !isRunningTests && !model.hasCompletedOnboarding {
                    model.isShowingOnboarding = true
                }
            }
    }

    private func withSynthesisPresentationModifiers<Content: View>(_ content: Content) -> some View {
        content
            .sheet(isPresented: $model.isShowingRehearsalStudio) {
                RehearsalStudioView(
                    scriptID: model.selectedScriptID,
                    scriptTitle: model.activeScript?.displayTitle ?? "Current Script",
                    pages: model.activePages,
                    targetWPM: model.activeTargetWPM,
                    dictionary: model.pronunciationDictionary,
                    onAddPronunciationAlias: { entry in
                        model.upsertPronunciationEntry(entry, mergeAliasesOnly: true)
                    },
                    onStartProductionShoot: { handoff in
                        model.setActiveTargetWPM(handoff.targetWPM)
                        model.startSession()
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $model.isShowingPronunciationEditor) {
                PronunciationEditorSheet(
                    scriptID: model.selectedScriptID,
                    rawScriptText: model.activePages.joined(separator: "\n\n"),
                    localeIdentifier: model.effectiveSpeechLocaleIdentifier,
                    dictionary: Binding(
                        get: { model.pronunciationDictionary },
                        set: { _ in }
                    ),
                    onSave: { updated in
                        model.savePronunciationDictionary(updated)
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $model.isShowingVoiceoverStudio) {
                VoiceoverStudioView(
                    scriptID: model.selectedScriptID,
                    scriptTitle: model.activeScript?.displayTitle ?? "Current Script",
                    pages: model.activePages,
                    localeIdentifier: model.effectiveSpeechLocaleIdentifier,
                    dictionary: model.pronunciationDictionary,
                    speakerAssignments: model.activeScript?.speakerVoiceAssignments,
                    installedModelRevision: "kokoro-v3",
                    onExportCompleted: nil
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $model.isShowingSnippetsSheet, onDismiss: {
                snippetDraftTrigger = nil
            }) {
                StudioSnippetsSheet(
                    model: model,
                    initialCreateTrigger: snippetDraftTrigger,
                    onInsertSnippet: { snippet in
                        appendSnippetToInlineScript(snippet)
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .onChange(of: editorDocumentIdentity) { _, _ in
                slashSession.resetForDocumentChange()
            }
            .onChange(of: tableRead.highlight.activePageIndex) { _, pageIndex in
                guard tableRead.lifecycle.isPlaying,
                      pageIndex >= 0, pageIndex < model.activePages.count,
                      pageIndex != model.currentPageIndex else { return }
                model.selectPage(at: pageIndex)
            }
    }

    private func withSpeakabilityModifiers<Content: View>(_ content: Content) -> some View {
        let base = content
            .sheet(isPresented: $isShowingSpeakabilitySheet, onDismiss: {
                if openSettingsAfterSpeakabilityDismiss {
                    openSettingsAfterSpeakabilityDismiss = false
                    model.isShowingSettings = true
                } else if let pendingAction = pendingAICopilotAfterSpeakabilityDismiss {
                    pendingAICopilotAfterSpeakabilityDismiss = nil
                    activeAICopilotAction = pendingAction
                } else if openAIPronunciationsAfterSpeakabilityDismiss {
                    openAIPronunciationsAfterSpeakabilityDismiss = false
                    isShowingAIPronunciationSuggestions = true
                } else if openAIPacingCritiqueAfterSpeakabilityDismiss {
                    openAIPacingCritiqueAfterSpeakabilityDismiss = false
                    isShowingAIPacingCritique = true
                }
            }) {
                SpeakabilitySheetView(
                    report: speakabilityReport,
                    configuration: model.speakabilityConfiguration,
                    hasSelection: editorHasSelection,
                    isFormatDisabled: !canFormatScript,
                    includePronunciationHints: $model.speakabilityIncludePronunciationHints,
                    onSelectDiagnostic: { diagnostic in
                        activeStage = .write
                        inspectedDiagnostic = diagnostic
                        let request = SpeakabilityFocusRequest(
                            utf16Range: diagnostic.utf16Range,
                            diagnosticHeadline: diagnostic.headline
                        )
                        DispatchQueue.main.async {
                            speakabilityFocusRequest = request
                        }
                    },
                    onFormat: {
                        activeStage = .write
                        let selection = capturedSelectionRange
                        DispatchQueue.main.async {
                            triggerFormatForTeleprompter(explicitSelection: selection)
                        }
                    },
                    onOpenSettings: {
                        openSettingsAfterSpeakabilityDismiss = true
                    },
                    onRewriteHardLinesWithAI: model.geminiEnabled ? {
                        pendingAICopilotAfterSpeakabilityDismiss = .rewriteHardLines
                    } : nil,
                    onExtractPronunciationsWithAI: model.geminiEnabled ? {
                        openAIPronunciationsAfterSpeakabilityDismiss = true
                    } : nil,
                    onCritiquePacingWithAI: model.geminiEnabled ? {
                        openAIPacingCritiqueAfterSpeakabilityDismiss = true
                    } : nil
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(item: $activeAICopilotAction) { action in
                let targetScriptID = model.selectedScriptID
                let targetPageIndex = model.currentPageIndex
                let capturedOriginal = model.script
                AIScriptCopilotSheetIOS(
                    action: action,
                    scriptTitle: model.activeScript?.displayTitle ?? "Current Script",
                    originalText: capturedOriginal,
                    targetWPM: model.activeTargetWPM,
                    presetName: model.activePreset?.name ?? "YouTube Video",
                    speakabilityDiagnostics: speakabilityReport.diagnostics,
                    snapshot: model.geminiSettingsSnapshot,
                    onApply: { proposed in
                        guard !model.isShowingSession else { return }
                        if action == .draftFromBrief {
                            let derivedTitle = RambleScriptEngine.deriveTitle(from: proposed)
                            model.createNewScript(
                                title: derivedTitle,
                                text: proposed,
                                presetID: model.activePreset?.id,
                                targetWPM: model.activeTargetWPM
                            )
                            activeStage = .write
                        } else {
                            guard model.selectedScriptID == targetScriptID,
                                  model.currentPageIndex == targetPageIndex else { return }
                            model.script = proposed
                            presentAIUndoBanner(
                                scriptID: targetScriptID,
                                pageIndex: targetPageIndex,
                                previousText: capturedOriginal,
                                appliedText: proposed,
                                actionTitle: action.title
                            )
                        }
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingAIHookSuggestions) {
                let targetScriptID = model.selectedScriptID
                AIHookSuggestionsSheetIOS(
                    scriptTitle: model.activeScript?.displayTitle ?? "Current Script",
                    scriptText: model.activePages.joined(separator: "\n\n"),
                    existingHooks: model.activeHookVariants,
                    targetWPM: model.activeTargetWPM,
                    snapshot: model.geminiSettingsSnapshot,
                    onInsertHooks: { newHooks in
                        guard !model.isShowingSession,
                              model.selectedScriptID == targetScriptID else { return }
                        var merged = model.activeHookVariants
                        for hook in newHooks {
                            if let emptyIdx = merged.firstIndex(where: { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }) {
                                merged[emptyIdx] = hook
                            } else if merged.count < DanteScript.maxHookVariantsCount {
                                merged.append(hook)
                            } else {
                                break
                            }
                        }
                        model.updateHookVariants(merged)
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingAIPronunciationSuggestions) {
                let targetScriptID = model.selectedScriptID
                let existingTerms = Set(
                    model.pronunciationDictionary.activeEntries
                        .filter { $0.scope == .personal || $0.scope == .project(targetScriptID) }
                        .map(\.term)
                )
                AIPronunciationSuggestionsSheetIOS(
                    scriptText: model.activePages.joined(separator: "\n\n"),
                    localeIdentifier: model.effectiveSpeechLocaleIdentifier,
                    existingTerms: existingTerms,
                    snapshot: model.geminiSettingsSnapshot,
                    onImportEntries: { suggestions in
                        guard !model.isShowingSession else { return }
                        var updated = model.pronunciationDictionary
                        let scope: PronunciationScope = .project(targetScriptID)
                        for item in suggestions {
                            updated.upsert(item.toPronunciationEntry(
                                localeIdentifier: model.effectiveSpeechLocaleIdentifier,
                                scope: scope
                            ))
                        }
                        model.savePronunciationDictionary(updated)
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingAIPacingCritique) {
                AIPacingCritiqueSheetIOS(
                    scriptText: model.activePages.joined(separator: "\n\n"),
                    targetWPM: model.activeTargetWPM,
                    speakabilitySummary: "\(speakabilityReport.metrics.gradeLabel) (\(speakabilityReport.metrics.issueCount) issues)",
                    snapshot: model.geminiSettingsSnapshot
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingAITitleGenerator) {
                let targetScriptID = model.selectedScriptID
                let currentPackaging = model.activeScript?.packaging
                AITitleGeneratorSheetIOS(
                    scriptText: model.activePages.joined(separator: "\n\n"),
                    viewerPromise: currentPackaging?.viewerPromise ?? "",
                    snapshot: model.geminiSettingsSnapshot,
                    onAddWorkingTitles: { newTitles in
                        guard !model.isShowingSession else { return }
                        guard let targetScript = model.allScriptsSnapshot.first(where: { $0.id == targetScriptID && !$0.isDeleted }) else {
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
                        _ = model.updatePackaging(forScriptID: targetScriptID, packaging: updated, immediateDiskWrite: true)
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingThumbnailStudio) {
                let targetScriptID = model.selectedScriptID
                let currentPackaging = model.activeScript?.packaging
                ThumbnailStudioSheetIOS(
                    scriptID: targetScriptID,
                    scriptText: model.activePages.joined(separator: "\n\n"),
                    workingTitle: currentPackaging?.chosenWorkingTitle ?? (model.activeScript?.displayTitle ?? "Current Script"),
                    viewerPromise: currentPackaging?.viewerPromise ?? "",
                    existingThumbnailAssetID: currentPackaging?.thumbnailAssetID,
                    thumbnailStore: model.thumbnailStore,
                    snapshot: model.geminiSettingsSnapshot,
                    onAttachWinningThumbnailData: { jpegData in
                        guard !model.isShowingSession else {
                            throw CancellationError()
                        }
                        _ = try await model.attachThumbnail(
                            data: jpegData,
                            toScriptID: targetScriptID,
                            abortIfDeselected: false
                        )
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingPublishPack) {
                let targetScriptID = model.selectedScriptID
                let currentPackaging = model.activeScript?.packaging
                let candidateAssetIDs = reviewRecordingsStore.recordings.prefix(12).map(\.assetIdentifier)
                let sidecarPersistence = reviewRecordingsStore.sidecarPersistence
                let scopedTerms = model.pronunciationDictionary.activeEntries
                    .filter { $0.scope == .personal || $0.scope == .project(targetScriptID) }
                    .map(\.term)
                PublishPackSheetIOS(
                    scriptID: targetScriptID,
                    scriptText: model.activePages.joined(separator: "\n\n"),
                    workingTitle: currentPackaging?.chosenWorkingTitle ?? (model.activeScript?.displayTitle ?? "Current Script"),
                    viewerPromise: currentPackaging?.viewerPromise ?? "",
                    resolveLatestTakeRecord: {
                        await Task.detached(priority: .userInitiated) {
                            for assetID in candidateAssetIDs {
                                if let record = sidecarPersistence.load(for: assetID),
                                   record.scriptID == targetScriptID {
                                    return record
                                }
                            }
                            return nil
                        }.value
                    },
                    targetWPM: model.activeTargetWPM,
                    sourceLocaleIdentifier: model.effectiveSpeechLocaleIdentifier,
                    pronunciationTerms: scopedTerms,
                    thumbnailStore: model.thumbnailStore,
                    snapshot: model.geminiSettingsSnapshot
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .sheet(isPresented: $isShowingFormatsAndAudits) {
                let targetScriptID = model.selectedScriptID
                let currentPackaging = model.activeScript?.packaging
                let fullScript = model.activePages.joined(separator: "\n\n")
                let wordCount = fullScript.split(whereSeparator: \.isWhitespace).count
                let estSeconds = Double(wordCount) / (Double(max(80, model.activeTargetWPM)) / 60.0)
                FormatAndAuditSheetIOS(
                    scriptID: targetScriptID,
                    scriptText: fullScript,
                    workingTitle: currentPackaging?.chosenWorkingTitle ?? (model.activeScript?.displayTitle ?? "Current Script"),
                    estimatedDurationSeconds: estSeconds,
                    winningThumbnailAssetID: currentPackaging?.thumbnailAssetID,
                    thumbnailStore: model.thumbnailStore,
                    snapshot: model.geminiSettingsSnapshot
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .onChange(of: model.script, initial: true) { _, script in
                if tableRead.lifecycle.isSessionVisible {
                    tableRead.pauseForUserEdit(
                        pages: model.activePages,
                        activeHook: model.activeHookText,
                        caretAnchor: TableReadStartAnchor(
                            pageIndex: model.currentPageIndex,
                            rawUTF16Location: capturedSelectionRange?.location ?? editorCaretLocation
                        )
                    )
                }
                inspectedDiagnostic = nil
                if formatUndoSummary != nil && script != lastFormattedScript {
                    dismissFormatUndoBanner()
                }
                languageSuggestions.schedule(
                    text: script,
                    currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier
                )
                if !isShowingExpandedScriptEditor {
                    scheduleSpeakabilityAnalysis(for: script, immediate: false)
                }
            }
            .onChange(of: model.activeHookText) { _, hook in
                if tableRead.lifecycle.isSessionVisible {
                    tableRead.pauseForUserEdit(
                        pages: model.activePages,
                        activeHook: hook,
                        caretAnchor: TableReadStartAnchor(pageIndex: SpeechSynthesisPlanner.activeHookPageIndex, rawUTF16Location: 0)
                    )
                }
            }
            .onChange(of: model.selectedScriptID) { _, _ in
                tableRead.stop()
                tableRead.targetWPM = model.activeTargetWPM
                editorCaretLocation = 0
                inspectedDiagnostic = nil
                dismissFormatUndoBanner()
                speakabilityFormatRequest = nil
                speakabilityUndoRequestID = nil
                speakabilityFocusRequest = nil
                lastSelectedSectionID = nil
                editorHasSelection = false
                capturedSelectionRange = nil
                scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
            }
            .onChange(of: model.activeTargetWPM) { _, newWPM in
                if !tableRead.lifecycle.isSynthesizing && tableRead.targetWPM != newWPM {
                    tableRead.targetWPM = newWPM
                }
            }
            .onChange(of: model.selectedPageIndex) { _, newIndex in
                editorCaretLocation = 0
                inspectedDiagnostic = nil
                dismissFormatUndoBanner()
                speakabilityFormatRequest = nil
                speakabilityUndoRequestID = nil
                if speakabilityFocusRequest?.targetPageIndex != newIndex {
                    speakabilityFocusRequest = nil
                    lastSelectedSectionID = nil
                }
                editorHasSelection = false
                capturedSelectionRange = nil
                scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
            }
        return withPackagingAndFileModifiers(withTableReadAndSessionModifiers(base))
    }

    private func withTableReadAndSessionModifiers<Content: View>(_ content: Content) -> some View {
        content
            .onChange(of: model.isShowingSession) { _, showing in
                updateLinkedFileDeferralState()
                if showing {
                    if tableRead.lifecycle.isSessionVisible {
                        tableRead.stop()
                    }
                    isShowingSpeakabilitySheet = false
                    isShowingPackagingSheet = false
                    activeAICopilotAction = nil
                    isShowingAIHookSuggestions = false
                    isShowingAIPronunciationSuggestions = false
                    isShowingAIPacingCritique = false
                    isShowingAITitleGenerator = false
                    isShowingThumbnailStudio = false
                    isShowingPublishPack = false
                    isShowingFormatsAndAudits = false
                    inspectedDiagnostic = nil
                    model.isShowingURLImporter = false
                }
            }
            .onChange(of: tableRead.lifecycle.isPlaying) { _, _ in
                updateLinkedFileDeferralState()
            }
            .onChange(of: tableRead.lifecycle.isSynthesizing) { _, _ in
                updateLinkedFileDeferralState()
            }
            .onChange(of: tableRead.lifecycle.isEditPaused) { _, editPaused in
                if editPaused {
                    TableReadTransportBar.postVoiceOverAfterHalt("Paused for edit. Tap Re-read from Here to resume.")
                }
            }
            .onChange(of: tableRead.lifecycle.errorMessage) { _, message in
                if let message, !message.isEmpty {
                    TableReadTransportBar.postVoiceOverAfterHalt(message)
                }
            }
            .onChange(of: model.externalReloadRevision) { _, _ in
                tableRead.handleExternalReloadWhilePaused(
                    pages: model.activePages,
                    activeHook: model.activeHookText
                )
            }
    }

    private func withPackagingAndFileModifiers<Content: View>(_ content: Content) -> some View {
        let withFilesAndPackaging = content
            .fileImporter(
                isPresented: $isRelocatingLinkedFile,
                allowedContentTypes: LinkedScriptFileFormat.allowedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let targetID = model.selectedScriptID
                    Task { @MainActor in
                        do {
                            try await model.relocateLinkedFile(for: targetID, to: url)
                        } catch {
                            linkedFileErrorMessage = error.localizedDescription
                        }
                    }
                case .failure(let error):
                    linkedFileErrorMessage = error.localizedDescription
                }
            }
            .alert("Linked File Error", isPresented: Binding(
                get: { linkedFileErrorMessage != nil },
                set: { if !$0 { linkedFileErrorMessage = nil } }
            )) {
                Button("OK") { linkedFileErrorMessage = nil }
            } message: {
                Text(linkedFileErrorMessage ?? "")
            }
            .alert("Packaging Error", isPresented: Binding(
                get: { packagingErrorMessage != nil && !isShowingPackagingSheet },
                set: { if !$0 { packagingErrorMessage = nil } }
            )) {
                Button("OK") { packagingErrorMessage = nil }
            } message: {
                Text(packagingErrorMessage ?? "")
            }
            .sheet(isPresented: $isShowingPackagingSheet) {
                PackagingEditorSheetIOS(
                    scriptID: model.selectedScriptID,
                    packaging: model.activeScript?.packaging,
                    thumbnailStore: model.thumbnailStore,
                    hydrationRevision: model.thumbnailHydrationRevision,
                    palette: palette,
                    preferredColorScheme: model.appAppearance.colorScheme,
                    errorMessage: $packagingErrorMessage,
                    onCommitPackaging: { ownerScriptID, nextPackaging, immediateDiskWrite in
                        _ = model.updatePackaging(
                            forScriptID: ownerScriptID,
                            packaging: nextPackaging,
                            immediateDiskWrite: immediateDiskWrite
                        )
                    },
                    onPromoteTitle: { cleanTitle in
                        _ = model.promoteWorkingTitleToScriptTitle(cleanTitle)
                    },
                    onAttachThumbnailURL: { url in
                        attachThumbnailFromURLIOS(url)
                    },
                    onAttachThumbnailData: { data in
                        attachThumbnailFromDataIOS(data)
                    },
                    onRemoveThumbnail: {
                        model.removeThumbnail(fromScriptID: model.selectedScriptID)
                    },
                    onRequestHydrateThumbnail: { assetID in
                        model.hydrateThumbnailIfNeeded(assetID: assetID)
                    },
                    onErrorMessage: { message in
                        packagingErrorMessage = message
                    },
                    onClose: { isShowingPackagingSheet = false }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
        return withFilesAndPackaging
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
                model.handleMemoryWarning()
            }
            .onChange(of: isShowingExpandedScriptEditor) { _, showing in
                if showing {
                    tableRead.stop()
                    speakabilityAnalysisTask?.cancel()
                    inspectedDiagnostic = nil
                    dismissFormatUndoBanner()
                } else {
                    scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
                }
            }
            .onChange(of: model.speakabilityMaxWordsPerSentence) { _, _ in
                scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
            }
            .onChange(of: model.speakabilityLinterEnabled) { _, enabled in
                if !enabled {
                    speakabilityAnalysisTask?.cancel()
                    speakabilityAnalysisTask = nil
                    speakabilityReport = .empty()
                    inspectedDiagnostic = nil
                    isShowingSpeakabilitySheet = false
                } else {
                    scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
                }
            }
            .onDisappear {
                tableRead.stop()
                speakabilityAnalysisTask?.cancel()
                formatUndoTask?.cancel()
            }
    }

    private func attachThumbnailFromURLIOS(_ url: URL) {
        let targetID = model.selectedScriptID
        Task { @MainActor in
            do {
                _ = try await model.attachThumbnail(fromFileURL: url, toScriptID: targetID)
                PackagingDropHelperIOS.announce("Thumbnail attached")
            } catch is CancellationError {
                return
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                packagingErrorMessage = msg
                PackagingDropHelperIOS.announce(msg)
            }
        }
    }

    private func attachThumbnailFromDataIOS(_ data: Data) {
        let targetID = model.selectedScriptID
        Task { @MainActor in
            do {
                _ = try await model.attachThumbnail(data: data, toScriptID: targetID)
                PackagingDropHelperIOS.announce("Thumbnail attached")
            } catch is CancellationError {
                return
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                packagingErrorMessage = msg
                PackagingDropHelperIOS.announce(msg)
            }
        }
    }

    private var header: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 8) {
                        headerLogo
                        headerTitle
                        Spacer(minLength: 6)
                        studioRemoteButton
                        quickComposeButton
                        libraryButton
                        settingsButton
                    }

                    VStack(alignment: .leading, spacing: 0) {
                        Text("Smart teleprompter")
                            .font(.system(size: 17, weight: .medium))
                            .lineLimit(1)
                        Text("for creators")
                            .font(.system(size: 17, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(palette.textSecondary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Smart teleprompter for creators")
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
            } else {
                HStack(spacing: 10) {
                    headerLogo

                    VStack(alignment: .leading, spacing: 1) {
                        headerTitle
                        headerTagline
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 8)
                    studioRemoteButton
                    quickComposeButton
                    libraryButton
                    settingsButton
                }
            }
        }
    }

    private var studioRemoteButton: some View {
        let isConnected = model.studioRemoteClient.isAuthenticated
        let hostName = model.studioRemoteClient.connectedHostDisplayName

        return Button {
            isInlineScriptEditorFocused = false
            model.isShowingStudioRemote = true
        } label: {
            ZStack(alignment: .topTrailing) {
                Image(systemName: "antenna.radiowaves.left.and.right")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(isConnected ? palette.statusSuccess : palette.accentText)
                    .frame(width: 34, height: 34)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 9, style: .continuous)
                            .strokeBorder(isConnected ? palette.statusSuccess.opacity(0.6) : palette.borderSubtle, lineWidth: 1)
                    )

                if isConnected {
                    Circle()
                        .fill(palette.statusSuccess)
                        .frame(width: 8, height: 8)
                        .overlay(Circle().strokeBorder(palette.canvasBackground, lineWidth: 1.5))
                        .offset(x: 2, y: -2)
                }
            }
            .frame(minWidth: 44, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("iOS Studio Remote")
        .accessibilityValue(isConnected ? "Connected to \(hostName ?? "Mac")" : "Not connected")
        .accessibilityIdentifier("studioRemoteButton")
    }

    private var headerLogo: some View {
        Image("DanteLogo")
            .resizable()
            .scaledToFit()
            .frame(width: 40, height: 40)
            .accessibilityHidden(true)
    }

    private var headerTitle: some View {
        Text(DanteAppLinks.shortName)
            .font(.system(size: 20, weight: .bold))
            .foregroundStyle(palette.textPrimary)
    }

    private var headerTagline: some View {
        Text("Studio Teleprompter")
            .font(.caption.weight(.medium))
            .foregroundStyle(palette.textTertiary)
    }

    private var themeToggleButton: some View {
        Button {
            withAnimation(.snappy) {
                model.appAppearance = model.appAppearance.next()
            }
        } label: {
            Image(systemName: model.appAppearance.systemImage)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 34, height: 34)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Theme: \(model.appAppearance.label)")
        .accessibilityIdentifier("themeToggleButton")
    }

    private var quickComposeButton: some View {
        Button {
            isInlineScriptEditorFocused = false
            model.isShowingQuickComposer = true
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.textPrimary)
                .frame(width: 34, height: 34)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Quick compose script")
        .accessibilityIdentifier("quickComposeButton")
    }

    private var libraryButton: some View {
        Button {
            isInlineScriptEditorFocused = false
            model.isShowingLibrary = true
        } label: {
            Image(systemName: "square.grid.2x2")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 34, height: 34)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Script library")
        .accessibilityIdentifier("scriptLibraryButton")
    }

    private var settingsButton: some View {
        Button {
            model.isShowingSettings = true
        } label: {
            Image(systemName: "slider.horizontal.3")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(palette.textSecondary)
                .frame(width: 34, height: 34)
                .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settingsButton")
    }

    private func jumpToSection(_ segment: SectionDurationSegment) {
        guard model.activePages.indices.contains(segment.pageIndex) else { return }
        if segment.pageIndex != model.selectedPageIndex, model.activeScript == nil {
            return
        }
        tableRead.stop()
        lastSelectedSectionID = segment.id
        let targetDocIdentity = "\(model.selectedScriptID.uuidString)#\(segment.pageIndex)"
        speakabilityFocusRequest = SpeakabilityFocusRequest(
            utf16Range: segment.utf16Range,
            diagnosticHeadline: segment.title,
            selectRange: false,
            targetPageIndex: segment.pageIndex,
            documentIdentity: targetDocIdentity
        )
        if model.selectedPageIndex != segment.pageIndex {
            model.selectPage(at: segment.pageIndex)
        }
        let pageClause = model.activePages.count > 1 ? ", page \(segment.pageIndex + 1)" : ""
        let announcement = "Jumped to \(segment.title)\(pageClause), \(segment.spokenAccessibilityDuration)"
        UIAccessibility.post(notification: .announcement, argument: announcement)
    }

    private var editorPanel: some View {
        let breakdown = sectionBreakdownCache.breakdown(
            pages: model.activePages,
            pageTitles: model.activePageTitles,
            wordsPerMinute: model.activeTargetWPM,
            targetDurationSeconds: model.activePreset?.targetDurationSeconds
        )
        let metrics = breakdown.aggregateMetrics
        let activeSegID: String? = {
            if let lastID = lastSelectedSectionID,
               breakdown.segments.contains(where: { $0.id == lastID && $0.pageIndex == model.selectedPageIndex }) {
                return lastID
            }
            return breakdown.activeSegmentID(pageIndex: model.selectedPageIndex, caretUTF16Offset: nil)
        }()
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    isInlineScriptEditorFocused = false
                    model.isShowingLibrary = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.accent)
                        Text(model.activeScript?.displayTitle ?? "Script")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.system(size: 9, weight: .bold))
                            .foregroundStyle(palette.textTertiary)
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Spacer(minLength: 4)

                VStack(alignment: .trailing, spacing: 2) {
                    Text(metrics.summaryLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.textSecondary)
                    HStack(spacing: 6) {
                        if let pageCount = model.activeScript?.pages.count, pageCount > 1 {
                            let currentPageNumber = min(model.selectedPageIndex + 1, pageCount)
                            Text("Page \(currentPageNumber) of \(pageCount)")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(palette.accentText)
                                .accessibilityLabel("Editing page \(currentPageNumber) of \(pageCount). Additional pages are preserved.")
                        }
                        if let targetSeconds = model.activePreset?.targetDurationSeconds,
                           metrics.spokenWordCount > 0 {
                            let fits = metrics.estimatedSeconds <= targetSeconds
                            Text(fits ? "Fits \(targetSeconds)s" : "+\(metrics.estimatedSeconds - targetSeconds)s over \(targetSeconds)s")
                                .font(.caption2.monospacedDigit().weight(.semibold))
                                .foregroundStyle(fits ? palette.statusSuccess : palette.statusWarningText)
                        }
                    }
                }

                Button {
                    isInlineScriptEditorFocused = false
                    Task { @MainActor in
                        await Task.yield()
                        isShowingExpandedScriptEditor = true
                    }
                } label: {
                    Image(systemName: "arrow.up.left.and.arrow.down.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(palette.textSecondary)
                        .frame(width: 30, height: 30)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 7, style: .continuous)
                                .strokeBorder(palette.borderSubtle, lineWidth: 1)
                        )
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit script full screen")
                .accessibilityIdentifier("expandScriptEditorButton")
            }

            if let activeScript = model.activeScript {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        LanguageVariantSwitcherPill(
                            activeScript: activeScript,
                            variants: model.linkedVariants(for: activeScript),
                            globalSpeechLocale: model.speechLocaleIdentifier,
                            isDisabled: model.isShowingSession,
                            palette: palette,
                            onSelectVariant: { variant in
                                switchToLanguageVariant(variant)
                            },
                            onAddVariant: { locale in
                                addLanguageVariant(localeIdentifier: locale, from: activeScript)
                            },
                            onSetLocale: { locale in
                                setActiveScriptLocale(locale)
                            },
                            onUnlinkVariant: {
                                if model.unlinkLanguageVariant(scriptID: activeScript.id) {
                                    let fullName = ScriptLanguageVariants.localizedDisplayName(
                                        for: activeScript.localeIdentifier,
                                        fallbackLocale: model.speechLocaleIdentifier
                                    )
                                    UIAccessibility.post(
                                        notification: .announcement,
                                        argument: "Unlinked \(fullName) variant into a standalone script."
                                    )
                                }
                            }
                        )
                    }
                }
            }

            if model.activePages.count > 1 {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(Array(model.activePages.enumerated()), id: \.offset) { index, _ in
                            let isCurrent = model.selectedPageIndex == index
                            let pageTitle = model.titleForActivePage(at: index)
                            Button {
                                model.selectPage(at: index)
                            } label: {
                                HStack(spacing: 4) {
                                    Text("P\(index + 1)")
                                        .font(.caption2.monospacedDigit().weight(.bold))
                                    if let pageTitle {
                                        Text(pageTitle)
                                            .font(.caption2.weight(.medium))
                                            .lineLimit(1)
                                            .frame(maxWidth: 90, alignment: .leading)
                                    }
                                }
                                .foregroundStyle(isCurrent ? palette.textPrimary : palette.textSecondary)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(
                                    isCurrent ? palette.activeTabBackground : palette.canvasBackground,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isCurrent ? palette.accent.opacity(0.6) : palette.borderSubtle, lineWidth: 1)
                                )
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }

                        Button {
                            model.addPage()
                        } label: {
                            Image(systemName: "plus")
                                .font(.caption2.weight(.bold))
                                .foregroundStyle(palette.textSecondary)
                                .frame(width: 24, height: 24)
                                .background(palette.canvasBackground, in: Circle())
                                .overlay(Circle().strokeBorder(palette.borderSubtle, lineWidth: 1))
                                .frame(minWidth: 44, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add page")
                    }
                }
            }

            Rectangle()
                .fill(palette.borderSubtle)
                .frame(height: 1)

            if let suggestion = languageSuggestions.suggestion {
                let existingSibling = matchingSiblingVariant(for: suggestion)
                LanguageSuggestionBanner(
                    suggestion: suggestion,
                    currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier,
                    actionLabel: existingSibling != nil ? "Switch to \(suggestion.languageName) Variant" : nil,
                    actionHint: existingSibling != nil ? "Switches to the linked \(suggestion.languageName) variant" : nil,
                    onUse: useSuggestedLanguage,
                    onDismiss: { languageSuggestions.dismiss(suggestion) }
                )
                .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
            }

            if model.localFileSync.linkedScriptIDs.contains(model.selectedScriptID),
               let linkedState = model.localFileSync.viewState(for: model.selectedScriptID) {
                LinkedFileEditorChrome(
                    viewState: linkedState,
                    compact: true,
                    maxWidth: nil,
                    actions: makeLinkedFileActions(for: model.selectedScriptID),
                    onStatusAnnouncement: { message, _ in
                        UIAccessibility.post(notification: .announcement, argument: message)
                    }
                )
                .id(model.selectedScriptID)
            }

            let showUnifiedEmptyRow = !model.activePackagingSnapshot.hasContent
                && model.activeHookVariants.isEmpty
                && !(horizontalSizeClass == .regular && foldLayout == nil && isPackagingHeaderExpanded)
                && !dynamicTypeSize.isAccessibilitySize

            if showUnifiedEmptyRow {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        PackagingHeaderView(
                            scriptID: model.selectedScriptID,
                            packaging: model.activeScript?.packaging,
                            thumbnailStore: model.thumbnailStore,
                            hydrationRevision: model.thumbnailHydrationRevision,
                            isFoldedLayout: foldLayout != nil,
                            palette: palette,
                            preferredColorScheme: model.appAppearance.colorScheme,
                            isExpanded: $isPackagingHeaderExpanded,
                            isShowingEditorSheet: $isShowingPackagingSheet,
                            presentsSheetLocally: false,
                            onCommitPackaging: { ownerScriptID, nextPackaging, immediateDiskWrite in
                                _ = model.updatePackaging(
                                    forScriptID: ownerScriptID,
                                    packaging: nextPackaging,
                                    immediateDiskWrite: immediateDiskWrite
                                )
                            },
                            onPromoteTitle: { cleanTitle in
                                _ = model.promoteWorkingTitleToScriptTitle(cleanTitle)
                            },
                            onAttachThumbnailURL: { url in
                                attachThumbnailFromURLIOS(url)
                            },
                            onAttachThumbnailData: { data in
                                attachThumbnailFromDataIOS(data)
                            },
                            onRemoveThumbnail: {
                                model.removeThumbnail(fromScriptID: model.selectedScriptID)
                            },
                            onRequestHydrateThumbnail: { assetID in
                                model.hydrateThumbnailIfNeeded(assetID: assetID)
                            },
                            onErrorMessage: { message in
                                packagingErrorMessage = message
                            }
                        )
                        .fixedSize(horizontal: true, vertical: false)

                        Button {
                            model.addHookVariant()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "plus")
                                    .font(.caption.weight(.bold))
                                Text("Add Hook Variant")
                                    .font(.caption.weight(.semibold))
                            }
                            .foregroundStyle(palette.accentText)
                            .padding(.horizontal, 12)
                            .padding(.vertical, 8)
                            .frame(minHeight: 44)
                            .background(palette.accentSubtle, in: Capsule())
                            .overlay(
                                Capsule()
                                    .strokeBorder(
                                        palette.accent.opacity(0.32),
                                        lineWidth: colorSchemeContrast == .increased ? 1.5 : 1
                                    )
                            )
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Add Hook Variant")
                        .accessibilityIdentifier("addHookVariantButton")

                        if model.geminiEnabled {
                            Button {
                                isShowingAITitleGenerator = true
                            } label: {
                                Label("AI Titles", systemImage: "text.badge.star")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .frame(minHeight: 44)
                                    .background(palette.accentSubtle, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("iosOpenAITitleGeneratorButton")

                            Button {
                                isShowingThumbnailStudio = true
                            } label: {
                                Label("Thumbnail Studio", systemImage: "photo.stack")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                    .frame(minHeight: 44)
                                    .background(palette.accentSubtle, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("iosOpenThumbnailStudioButton")
                        }
                    }
                }
            } else {
                PackagingHeaderView(
                    scriptID: model.selectedScriptID,
                    packaging: model.activeScript?.packaging,
                    thumbnailStore: model.thumbnailStore,
                    hydrationRevision: model.thumbnailHydrationRevision,
                    isFoldedLayout: foldLayout != nil,
                    palette: palette,
                    preferredColorScheme: model.appAppearance.colorScheme,
                    isExpanded: $isPackagingHeaderExpanded,
                    isShowingEditorSheet: $isShowingPackagingSheet,
                    presentsSheetLocally: false,
                    onCommitPackaging: { ownerScriptID, nextPackaging, immediateDiskWrite in
                        _ = model.updatePackaging(
                            forScriptID: ownerScriptID,
                            packaging: nextPackaging,
                            immediateDiskWrite: immediateDiskWrite
                        )
                    },
                    onPromoteTitle: { cleanTitle in
                        _ = model.promoteWorkingTitleToScriptTitle(cleanTitle)
                    },
                    onAttachThumbnailURL: { url in
                        attachThumbnailFromURLIOS(url)
                    },
                    onAttachThumbnailData: { data in
                        attachThumbnailFromDataIOS(data)
                    },
                    onRemoveThumbnail: {
                        model.removeThumbnail(fromScriptID: model.selectedScriptID)
                    },
                    onRequestHydrateThumbnail: { assetID in
                        model.hydrateThumbnailIfNeeded(assetID: assetID)
                    },
                    onErrorMessage: { message in
                        packagingErrorMessage = message
                    }
                )

                if model.geminiEnabled {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 8) {
                            Button {
                                isShowingAITitleGenerator = true
                            } label: {
                                Label("AI Titles", systemImage: "text.badge.star")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 44)
                                    .background(palette.accentSubtle, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("iosOpenAITitleGeneratorButton")

                            Button {
                                isShowingThumbnailStudio = true
                            } label: {
                                Label("Thumbnail Studio Pro", systemImage: "photo.stack")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(palette.accentText)
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 6)
                                    .frame(minHeight: 44)
                                    .background(palette.accentSubtle, in: Capsule())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("iosOpenThumbnailStudioButton")
                        }
                    }
                }

                HookVariantsStripView(
                    variants: model.activeHookVariants,
                    activeIndex: model.activeHookVariantIndex,
                    targetWPM: model.activeTargetWPM,
                    palette: palette,
                    onSelectVariant: { index in
                        model.selectHookVariant(at: index)
                    },
                    onAddVariant: {
                        model.addHookVariant()
                    },
                    onUpdateVariant: { index, newValue in
                        model.updateHookVariant(at: index, text: newValue, immediateDiskWrite: false)
                    },
                    onRemoveVariant: { index in
                        model.removeHookVariant(at: index)
                    },
                    onSuggestHooksWithAI: model.geminiEnabled ? {
                        isShowingAIHookSuggestions = true
                    } : nil
                )
            }

            if breakdown.shouldDisplayBar {
                SectionRuntimeBudgetBar(
                    breakdown: breakdown,
                    activeSegmentID: activeSegID,
                    showOverBudgetBadge: false,
                    compact: true,
                    onSelectSegment: { segment in
                        jumpToSection(segment)
                    }
                )
                .equatable()
            }

            ZStack(alignment: .bottom) {
                TableReadAwareIOSEditor(
                    tableRead: tableRead,
                    currentPageIndex: model.currentPageIndex,
                    text: $model.script,
                    isFocused: $isInlineScriptEditorFocused,
                    accessibilityLabel: "Script",
                    accessibilityIdentifier: "scriptEditor",
                    documentIdentity: editorDocumentIdentity,
                    speakabilityDiagnostics: model.speakabilityLinterEnabled ? speakabilityReport.diagnostics : [],
                    speakabilitySourceUTF16Length: speakabilityReport.sourceUTF16Length,
                    speakabilityHighlightsEnabled: model.speakabilityLinterEnabled,
                    formatRequest: speakabilityFormatRequest,
                    undoRequestID: speakabilityUndoRequestID,
                    focusRequest: speakabilityFocusRequest,
                    onSelectionHasTextChanged: { hasSelection, range in
                        editorHasSelection = hasSelection
                        capturedSelectionRange = range
                    },
                    onTapDiagnostic: { diagnostic in
                        inspectedDiagnostic = diagnostic
                        if diagnostic != nil {
                            dismissFormatUndoBanner()
                        }
                    },
                    onConsumeFormatRequest: { id in
                        if speakabilityFormatRequest?.id == id {
                            speakabilityFormatRequest = nil
                        }
                    },
                    onFormatCompleted: { result, isSelection, canUndo in
                        handleFormatCompleted(result, isSelection: isSelection, canUndo: canUndo)
                    },
                    onConsumeUndoRequest: { id in
                        if speakabilityUndoRequestID == id {
                            speakabilityUndoRequestID = nil
                        }
                    },
                    onConsumeFocusRequest: { id in
                        if speakabilityFocusRequest?.id == id {
                            speakabilityFocusRequest = nil
                        }
                    },
                    onAccessibilityFormat: {
                        triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
                    },
                    onAccessibilityInspect: {
                        inspectedDiagnostic = nil
                        isInlineScriptEditorFocused = false
                        isShowingSpeakabilitySheet = true
                    },
                    onMarkedTextStateChanged: { composing in
                        isComposingMarkedText = composing
                        updateLinkedFileDeferralState()
                    },
                    isSlashMenuOpen: !model.isShowingSnippetsSheet
                        && (slashSession.activeMatch.map { !model.filteredSnippets(query: $0.query).isEmpty } ?? false),
                    slashInsertRequest: slashSession.pendingInsertCommand,
                    onSlashMatchChanged: { match in
                        slashSession.updateMatch(match)
                        if let active = slashSession.activeMatch {
                            slashSession.clampSelection(matchCount: model.filteredSnippets(query: active.query).count)
                        }
                    },
                    onSlashKeyCommand: { event in
                        handleInlineSlashKeyCommand(event)
                    },
                    onConsumeSlashInsertRequest: { id in
                        if slashSession.pendingInsertCommand?.id == id {
                            slashSession.pendingInsertCommand = nil
                        }
                    },
                    onAccessibilityInsertSnippet: {
                        snippetDraftTrigger = nil
                        isInlineScriptEditorFocused = false
                        model.isShowingSnippetsSheet = true
                    },
                    onCaretLocationChanged: { location in
                        editorCaretLocation = location
                    }
                )
                .padding(2)
                .frame(maxWidth: .infinity, minHeight: 110, maxHeight: .infinity)

                if let activeMatch = slashSession.activeMatch, !model.isShowingSnippetsSheet {
                    let matches = model.filteredSnippets(query: activeMatch.query)
                    SlashCommandTrayView(
                        query: activeMatch.query,
                        matches: matches,
                        selectedIndex: min(slashSession.selectedIndex, max(0, matches.count - 1)),
                        onSelect: { snippet in
                            slashSession.requestInsertion(of: snippet, documentIdentity: editorDocumentIdentity)
                        },
                        onCreateWithTrigger: { query in
                            slashSession.dismiss(suppressCurrentToken: false)
                            snippetDraftTrigger = query
                            isInlineScriptEditorFocused = false
                            model.isShowingSnippetsSheet = true
                        },
                        onDismiss: {
                            slashSession.dismiss()
                        }
                    )
                    .padding(.bottom, 4)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if let summary = formatUndoSummary {
                    SpeakabilityEditorOverlayPill(
                        content: .formatUndo(summary: summary, canUndo: formatUndoCanUndo),
                        onInspectAll: nil,
                        onUndo: {
                            if let snap = aiUndoSnapshot {
                                if !model.isShowingSession,
                                   model.selectedScriptID == snap.scriptID,
                                   model.currentPageIndex == snap.pageIndex {
                                    model.script = snap.previousText
                                    UIAccessibility.post(notification: .announcement, argument: "Undid Gemini AI edit")
                                }
                                dismissFormatUndoBanner()
                            } else {
                                speakabilityUndoRequestID = UUID()
                                dismissFormatUndoBanner()
                                UIAccessibility.post(notification: .announcement, argument: "Undid teleprompter formatting")
                            }
                        },
                        onDismiss: dismissFormatUndoBanner
                    )
                    .padding(.bottom, 4)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                } else if let diagnostic = inspectedDiagnostic {
                    SpeakabilityEditorOverlayPill(
                        content: .diagnostic(diagnostic),
                        onInspectAll: {
                            inspectedDiagnostic = nil
                            isShowingSpeakabilitySheet = true
                        },
                        onUndo: nil,
                        onDismiss: { inspectedDiagnostic = nil }
                    )
                    .padding(.bottom, 4)
                    .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: inspectedDiagnostic?.id)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: formatUndoSummary)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: slashSession.isOpen)

            editorBottomUtilityBar
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(isDroppingDocument ? palette.accent : palette.borderSubtle, lineWidth: isDroppingDocument ? 2 : 1)
        )
        .onDrop(of: ScriptImportFormat.allowedContentTypes, isTargeted: $isDroppingDocument) { providers in
            handleDroppedDocumentProviders(providers)
        }
    }

    private func handleInlineSlashKeyCommand(_ event: SlashCommandKeyEvent) -> Bool {
        guard let activeMatch = slashSession.activeMatch else { return false }
        let matches = model.filteredSnippets(query: activeMatch.query)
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
                slashSession.dismiss(suppressCurrentToken: false)
                return false
            }
            let idx = min(slashSession.selectedIndex, matches.count - 1)
            slashSession.requestInsertion(of: matches[idx], documentIdentity: editorDocumentIdentity)
            return true
        case .dismiss:
            slashSession.dismiss()
            return true
        }
    }

    private func appendSnippetToInlineScript(_ snippet: StudioSnippet) {
        guard !snippet.insertionText.isEmpty else { return }
        slashSession.dismiss(suppressCurrentToken: false)
        slashSession.pendingInsertCommand = SlashSnippetInsertCommand(
            documentIdentity: editorDocumentIdentity,
            snippet: snippet
        )
    }

    private func handleDroppedDocumentProviders(_ providers: [NSItemProvider]) -> Bool {
        let supportedTypes = ScriptImportFormat.allowedContentTypes
        guard let provider = providers.first(where: { item in
            supportedTypes.contains(where: { item.hasItemConformingToTypeIdentifier($0.identifier) })
        }) else {
            return false
        }
        guard let matchedType = supportedTypes.first(where: {
            provider.hasItemConformingToTypeIdentifier($0.identifier)
        }) else {
            return false
        }

        _ = provider.loadFileRepresentation(forTypeIdentifier: matchedType.identifier) { url, error in
            if let error {
                Task { @MainActor in
                    dropImportError = error.localizedDescription
                }
                return
            }
            guard let url else { return }
            // Synchronously copy out of the system's ephemeral drop directory before this callback returns!
            let tempDir = FileManager.default.temporaryDirectory
                .appendingPathComponent("dante-drop-\(UUID().uuidString)", isDirectory: true)
            let ext = url.pathExtension.isEmpty
                ? (matchedType.preferredFilenameExtension ?? "txt")
                : url.pathExtension
            let baseName = url.deletingPathExtension().lastPathComponent
            let destURL = tempDir.appendingPathComponent("\(baseName.isEmpty ? "DroppedScript" : baseName).\(ext)")
            do {
                try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
                try FileManager.default.copyItem(at: url, to: destURL)
            } catch {
                try? FileManager.default.removeItem(at: tempDir)
                Task { @MainActor in
                    dropImportError = error.localizedDescription
                }
                return
            }

            Task { @MainActor in
                defer { try? FileManager.default.removeItem(at: tempDir) }
                do {
                    _ = try await model.importDocument(from: destURL, options: model.defaultImportOptions)
                } catch {
                    dropImportError = error.localizedDescription
                }
            }
        }
        return true
    }

    private func updateLinkedFileDeferralState() {
        model.localFileSync.setDeferralReason(.prompterSession, active: model.isShowingSession)
        model.localFileSync.setDeferralReason(.tableRead, active: tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing)
        model.localFileSync.setDeferralReason(.imeComposition, active: isComposingMarkedText)
    }

    private func makeLinkedFileActions(for scriptID: UUID) -> LinkedFileViewActions {
        LinkedFileViewActions(
            onToggleWriteBack: { enabled in
                model.localFileSync.setWriteBackEnabled(enabled, for: scriptID)
            },
            onToggleSplitOnHeadings: { enabled in
                model.localFileSync.setSplitOnHeadings(enabled, for: scriptID)
            },
            onReloadFromDisk: {
                Task { @MainActor in
                    await model.localFileSync.reloadFromDiskNow(for: scriptID)
                }
            },
            onWriteToDiskNow: {
                Task { @MainActor in
                    await model.localFileSync.writeToDiskNow(for: scriptID)
                }
            },
            onResolveUseExternal: {
                Task { @MainActor in
                    await model.localFileSync.resolveConflictUseExternal(for: scriptID)
                }
            },
            onResolveKeepLocal: {
                Task { @MainActor in
                    await model.localFileSync.resolveConflictKeepLocal(for: scriptID)
                }
            },
            onLoadConflictDiff: {
                await model.localFileSync.loadConflictDiffSnapshot(for: scriptID)
            },
            onRetry: {
                Task { @MainActor in
                    await model.localFileSync.retryLink(for: scriptID)
                }
            },
            onRelocate: {
                isRelocatingLinkedFile = true
            },
            onUnlink: {
                Task { @MainActor in
                    await model.localFileSync.unlinkScript(scriptID)
                }
            }
        )
    }

    private var isTableReadActive: Bool {
        tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing
    }

    private var hasActiveAISheet: Bool {
        activeAICopilotAction != nil
            || isShowingAIHookSuggestions
            || isShowingAIPronunciationSuggestions
            || isShowingAIPacingCritique
            || isShowingAITitleGenerator
            || isShowingThumbnailStudio
            || isShowingPublishPack
            || isShowingFormatsAndAudits
    }

    private var canPresentAudioTools: Bool {
        !model.isShowingSession
        && !model.isShowingRambleSheet
        && !model.isShowingURLImporter
        && !model.isShowingRehearsalStudio
        && !model.isShowingVoiceoverStudio
        && !model.isShowingPronunciationEditor
        && !model.isShowingSettings
        && !model.isShowingLibrary
        && !model.isShowingQuickComposer
        && !model.isShowingOnboarding
        && !model.isShowingStudioRemote
        && !isShowingExpandedScriptEditor
        && !isShowingSpeakabilitySheet
        && !isShowingPackagingSheet
        && !hasActiveAISheet
    }

    private func prepareForAudioStudioSheet() {
        tableRead.stop()
        isInlineScriptEditorFocused = false
        isShowingSpeakabilitySheet = false
        isShowingPackagingSheet = false
        activeAICopilotAction = nil
        isShowingAIHookSuggestions = false
        isShowingAIPronunciationSuggestions = false
        isShowingAIPacingCritique = false
        isShowingAITitleGenerator = false
        isShowingThumbnailStudio = false
        isShowingPublishPack = false
        isShowingFormatsAndAudits = false
        inspectedDiagnostic = nil
        dismissFormatUndoBanner()
        speakabilityFormatRequest = nil
    }

    private var iosCompactTableReadDock: some View {
        TableReadTransportBar(
            tableRead: tableRead,
            style: .compact,
            localeIdentifier: model.effectiveSpeechLocaleIdentifier,
            preferredProvider: $model.preferredSynthesisProvider,
            selectedKokoroVoiceID: $model.synthesisVoiceID,
            selectedAppleVoiceID: $model.appleSynthesisVoiceID,
            isKeyboardFocused: isInlineScriptEditorFocused,
            canStart: model.canStart && canPresentAudioTools,
            onStartRequested: { startIOSTableRead() },
            onRereadFromHere: { rereadIOSTableReadFromHere() },
            onVoiceChanged: { applyIOSVoicePreferencesAndRestartIfActive() }
        )
    }

    private func syncIOSTableReadConfiguration() {
        tableRead.localeIdentifier = model.effectiveSpeechLocaleIdentifier
        tableRead.selectedVoiceID = model.synthesisVoiceID
        tableRead.selectedAppleVoiceID = model.appleSynthesisVoiceID
        tableRead.preferredProvider = model.preferredSynthesisProvider
        tableRead.onTargetWPMChanged = { newWPM in
            model.setActiveTargetWPM(newWPM)
        }
    }

    private func startIOSTableRead() {
        guard model.canStart, canPresentAudioTools else { return }
        isInlineScriptEditorFocused = false
        syncIOSTableReadConfiguration()
        tableRead.startTableRead(
            scriptID: model.selectedScriptID,
            pages: model.activePages,
            dictionary: model.pronunciationDictionary,
            targetWPM: model.activeTargetWPM,
            activeHook: model.activeHookText
        )
    }

    private func rereadIOSTableReadFromHere() {
        guard model.canStart, canPresentAudioTools else { return }
        isInlineScriptEditorFocused = false
        syncIOSTableReadConfiguration()
        let fallbackAnchor: TableReadStartAnchor? =
            (tableRead.lifecycle.isExternalReloadStale || tableRead.hasCapturedEditResumeAnchor)
            ? nil
            : TableReadStartAnchor(
                pageIndex: model.currentPageIndex,
                rawUTF16Location: capturedSelectionRange?.location ?? editorCaretLocation
            )
        tableRead.rereadFromHere(
            scriptID: model.selectedScriptID,
            pages: model.activePages,
            activeHook: model.activeHookText,
            dictionary: model.pronunciationDictionary,
            anchor: fallbackAnchor
        )
    }

    private func applyIOSVoicePreferencesAndRestartIfActive() {
        let changed = tableRead.localeIdentifier != model.effectiveSpeechLocaleIdentifier
            || tableRead.selectedVoiceID != model.synthesisVoiceID
            || tableRead.selectedAppleVoiceID != model.appleSynthesisVoiceID
            || tableRead.preferredProvider != model.preferredSynthesisProvider
        syncIOSTableReadConfiguration()
        guard changed,
              tableRead.lifecycle.isPlaying || tableRead.lifecycle.isPaused || tableRead.lifecycle.isSynthesizing else {
            return
        }
        let anchor = tableRead.currentPlaybackAnchor()
        let shouldPlay = tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing
        tableRead.startTableRead(
            scriptID: model.selectedScriptID,
            pages: model.activePages,
            dictionary: model.pronunciationDictionary,
            autoPlay: shouldPlay,
            targetWPM: model.activeTargetWPM,
            activeHook: model.activeHookText,
            startAnchor: anchor,
            preservePausedState: !shouldPlay
        )
    }

    private func toggleIOSTableRead() {
        if tableRead.lifecycle.isPlaying {
            tableRead.togglePlayPause()
            TableReadTransportBar.postVoiceOverAfterHalt("Paused Table Read")
            return
        }
        if tableRead.lifecycle.isPaused || tableRead.lifecycle.isEditPaused || tableRead.lifecycle.isExternalReloadStale {
            guard model.canStart, canPresentAudioTools else { return }
            isInlineScriptEditorFocused = false
            syncIOSTableReadConfiguration()
            if tableRead.lifecycle.isEditPaused || tableRead.lifecycle.isExternalReloadStale {
                rereadIOSTableReadFromHere()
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
        startIOSTableRead()
    }

    private func openRambleSheet(presetID: CreatorPresetID?, initialText: String) {
        guard !model.isShowingSession,
              !model.isShowingURLImporter,
              !model.isShowingRehearsalStudio,
              !model.isShowingVoiceoverStudio,
              !model.isShowingPronunciationEditor,
              !isShowingPackagingSheet else { return }
        tableRead.stop()
        isInlineScriptEditorFocused = false
        isShowingSpeakabilitySheet = false
        inspectedDiagnostic = nil
        dismissFormatUndoBanner()
        speakabilityFormatRequest = nil
        pendingRamblePresetID = presetID
        pendingRambleInitialText = initialText
        model.isShowingRambleSheet = true
    }

    private func openURLImporterSheet(initialURL: String, folderID: UUID?) {
        guard !model.isShowingSession,
              !model.isShowingURLImporter,
              !model.isShowingRambleSheet,
              !model.isShowingRehearsalStudio,
              !model.isShowingVoiceoverStudio,
              !model.isShowingPronunciationEditor,
              !model.isShowingSettings,
              !model.isShowingOnboarding,
              !model.isShowingStudioRemote,
              !model.isShowingSnippetsSheet,
              !isShowingExpandedScriptEditor,
              !isShowingPaceCalibration,
              !isShowingSpeakabilitySheet,
              !isShowingPackagingSheet else {
            model.pendingImportURLString = ""
            model.pendingImportFolderID = nil
            return
        }
        tableRead.stop()
        isInlineScriptEditorFocused = false
        isShowingSpeakabilitySheet = false
        inspectedDiagnostic = nil
        dismissFormatUndoBanner()
        speakabilityFormatRequest = nil
        model.pendingImportURLString = initialURL
        model.pendingImportFolderID = folderID
        urlImportSessionID = UUID()
        model.isShowingURLImporter = true
    }

    private func iosTableReadButton(compact: Bool, allowWrapping: Bool = false) -> some View {
        let playing = tableRead.lifecycle.isPlaying
        let synthesizing = tableRead.lifecycle.isSynthesizing && !playing
        let paused = tableRead.lifecycle.isPaused && !playing
        let active = playing || synthesizing
        let disabled = !active && !paused && !model.canStart
        let iconName: String = {
            if playing { return "pause.fill" }
            if synthesizing { return "stop.fill" }
            return "speaker.wave.2"
        }()
        let titleText: String = {
            if playing { return compact ? "Pause" : "Pause Read" }
            if synthesizing { return compact ? "Stop" : "Stop Read" }
            if paused { return compact ? "Resume" : "Resume Read" }
            return compact ? "Read" : "Table Read"
        }()
        let a11yLabel: String = {
            if playing { return "Pause Table Read" }
            if synthesizing { return "Stop Table Read" }
            if paused { return "Resume Table Read" }
            return "Start Table Read"
        }()
        return Button {
            toggleIOSTableRead()
        } label: {
            HStack(spacing: 5) {
                Image(systemName: iconName)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(synthesizing ? palette.statusDanger : palette.accentText)
                Text(titleText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(allowWrapping ? nil : 1)
                    .fixedSize(horizontal: !allowWrapping, vertical: allowWrapping)
            }
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, allowWrapping ? 8 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(
                active ? palette.accentSubtle : palette.surfaceHover,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(active ? palette.accentText.opacity(0.45) : palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(a11yLabel)
        .accessibilityIdentifier("iosTableReadButton")
    }

    private func iosAudioStudioMenu(compact: Bool, allowWrapping: Bool = false) -> some View {
        Menu {
            Button {
                guard canPresentAudioTools else { return }
                prepareForAudioStudioSheet()
                model.isShowingRehearsalStudio = true
            } label: {
                Label("Rehearsal Studio", systemImage: "person.wave.2")
            }

            Button {
                guard model.canStart, canPresentAudioTools else { return }
                prepareForAudioStudioSheet()
                model.isShowingVoiceoverStudio = true
            } label: {
                Label("Voiceover Studio", systemImage: "waveform.badge.plus")
            }
            .disabled(!model.canStart)

            Divider()

            Button {
                guard canPresentAudioTools else { return }
                prepareForAudioStudioSheet()
                model.isShowingPronunciationEditor = true
            } label: {
                Label("Pronunciation Dictionary", systemImage: "character.phonetic")
            }
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "person.wave.2")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textSecondary)
                if !compact || allowWrapping {
                    Text("Audio")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(allowWrapping ? nil : 1)
                        .fixedSize(horizontal: !allowWrapping, vertical: allowWrapping)
                }
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(palette.textTertiary)
            }
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, allowWrapping ? 8 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Audio Studio and Pronunciation Dictionary")
        .accessibilityIdentifier("iosAudioStudioMenuButton")
    }

    private func iosSnippetsButton(compact: Bool, allowWrapping: Bool = false) -> some View {
        Button {
            snippetDraftTrigger = nil
            isInlineScriptEditorFocused = false
            model.isShowingSnippetsSheet = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "text.badge.plus")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                if !compact {
                    Text("Snippets")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                        .lineLimit(allowWrapping ? nil : 1)
                        .fixedSize(horizontal: !allowWrapping, vertical: allowWrapping)
                }
            }
            .padding(.horizontal, compact ? 10 : 10)
            .padding(.vertical, allowWrapping ? 8 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Studio Snippets")
        .accessibilityIdentifier("iosSnippetsButton")
    }

    @ViewBuilder
    private var editorBottomUtilityBar: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 8) {
                if !canFormatScript {
                    Text("Use [cues], **bold**, # chapters, and / snippets. Cues and chapter headers are skipped while following your voice.")
                        .font(.caption2)
                        .foregroundStyle(palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    rambleButton(allowWrapping: true)
                } else {
                    if model.speakabilityLinterEnabled {
                        speakabilityPillButton(compact: false, allowWrapping: true)
                    }
                    rambleButton(allowWrapping: true)
                    formatForTeleprompterButton(compact: false, allowWrapping: true)
                }
                iosSnippetsButton(compact: false, allowWrapping: true)
                iosTableReadButton(compact: false, allowWrapping: true)
                iosAudioStudioMenu(compact: false, allowWrapping: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } else if !canFormatScript {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) {
                    Text("Use [cues], **bold**, # chapters, and / snippets. Cues and chapter headers are skipped while following your voice.")
                        .font(.caption2)
                        .foregroundStyle(palette.textTertiary)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    iosSnippetsButton(compact: true)
                    iosTableReadButton(compact: true)
                    iosAudioStudioMenu(compact: false)
                    rambleButton(allowWrapping: false)
                }

                VStack(alignment: .leading, spacing: 8) {
                    Text("Use [cues], **bold**, # chapters, and / snippets. Cues and chapter headers are skipped while following your voice.")
                        .font(.caption2)
                        .foregroundStyle(palette.textTertiary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        iosSnippetsButton(compact: false)
                        iosTableReadButton(compact: false)
                        iosAudioStudioMenu(compact: false)
                        Spacer(minLength: 4)
                        rambleButton(allowWrapping: false)
                    }
                }
            }
        } else {
            ViewThatFits(in: .horizontal) {
                // Wide / iPad / landscape single-row layout (preserves maximum vertical editor height)
                HStack(spacing: 8) {
                    if model.speakabilityLinterEnabled {
                        speakabilityPillButton(compact: false)
                    } else {
                        Text("Use [cues], **bold**, # chapters, / snippets")
                            .font(.caption2)
                            .foregroundStyle(palette.textTertiary)
                            .lineLimit(1)
                            .fixedSize(horizontal: true, vertical: false)
                    }
                    Spacer(minLength: 4)
                    iosSnippetsButton(compact: false)
                    iosTableReadButton(compact: true)
                    iosAudioStudioMenu(compact: false)
                    rambleButton(allowWrapping: false)
                    formatForTeleprompterButton(compact: false)
                }

                // Compact single-row layout for medium widths
                HStack(spacing: 6) {
                    if model.speakabilityLinterEnabled {
                        speakabilityPillButton(compact: true)
                    }
                    Spacer(minLength: 4)
                    iosSnippetsButton(compact: true)
                    iosTableReadButton(compact: true)
                    iosAudioStudioMenu(compact: true)
                    rambleButton(allowWrapping: false)
                    formatForTeleprompterButton(compact: true)
                }

                // Portrait iPhone two-row layout: zero clipping on 375pt displays
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        if model.speakabilityLinterEnabled {
                            speakabilityPillButton(compact: true)
                        }
                        Spacer(minLength: 4)
                        rambleButton(allowWrapping: false)
                        formatForTeleprompterButton(compact: true)
                    }
                    HStack(spacing: 8) {
                        iosSnippetsButton(compact: false)
                        iosTableReadButton(compact: false)
                        iosAudioStudioMenu(compact: false)
                        Spacer(minLength: 4)
                    }
                }
            }
        }
    }

    private func rambleButton(allowWrapping: Bool = false) -> some View {
        Button {
            openRambleSheet(presetID: model.activePreset?.id, initialText: "")
        } label: {
            HStack(spacing: 5) {
                Image(systemName: "waveform.and.mic")
                    .font(.caption.weight(.semibold))
                Text("Ramble")
                    .font(.caption.weight(.semibold))
                    .lineLimit(allowWrapping ? nil : 1)
                    .fixedSize(horizontal: !allowWrapping, vertical: allowWrapping)
            }
            .foregroundStyle(palette.accentText)
            .padding(.horizontal, 10)
            .padding(.vertical, allowWrapping ? 8 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(palette.accentSubtle, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.accent.opacity(0.45), lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Record voice ramble into teleprompter script")
        .accessibilityIdentifier("rootRambleButton")
    }

    private var speakabilityScoreTint: Color {
        let score = speakabilityReport.metrics.speakabilityScore
        if speakabilityReport.diagnostics.isEmpty && score >= 85 {
            return palette.statusSuccess
        }
        if score >= 65 {
            return palette.statusWarningText
        }
        return palette.statusDanger
    }

    private func speakabilityPillButton(compact: Bool, allowWrapping: Bool = false) -> some View {
        let score = speakabilityReport.metrics.speakabilityScore
        let issueCount = speakabilityReport.diagnostics.count
        let labelText: String
        if issueCount == 0 {
            labelText = compact ? "Ready" : "Reads smoothly"
        } else if compact {
            labelText = "\(issueCount) hard \(issueCount == 1 ? "line" : "lines")"
        } else {
            labelText = "\(issueCount) \(issueCount == 1 ? "line is" : "lines are") hard to say"
        }
        return Button {
            inspectedDiagnostic = nil
            isInlineScriptEditorFocused = false
            isShowingSpeakabilitySheet = true
        } label: {
            HStack(spacing: 5) {
                Image(systemName: issueCount == 0 ? "checkmark.circle.fill" : "waveform.and.magnifyingglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(speakabilityScoreTint)
                Text(labelText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(issueCount == 0 ? palette.textPrimary : speakabilityScoreTint)
                    .lineLimit(allowWrapping ? nil : 1)
                    .fixedSize(horizontal: !allowWrapping, vertical: allowWrapping)
            }
            .padding(.horizontal, compact ? 8 : 10)
            .padding(.vertical, allowWrapping ? 8 : 0)
            .frame(minWidth: 44, minHeight: 44)
            .background(
                issueCount > 0 ? palette.statusWarning.opacity(0.12) : palette.surfaceHover,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Speakability score")
        .accessibilityValue(
            issueCount == 0
                ? "\(score) out of 100, ready to read aloud"
                : "\(score) out of 100, \(issueCount) \(issueCount == 1 ? "issue" : "issues")"
        )
        .accessibilityIdentifier("speakabilityPillButton")
    }

    @ViewBuilder
    private func formatForTeleprompterButton(compact: Bool, allowWrapping: Bool = false) -> some View {
        let buttonLabel = HStack(spacing: 5) {
            Image(systemName: "wand.and.stars")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.accent)
            Text((!compact && editorHasSelection) ? "Format Selection" : "Format")
                .font(.caption.weight(.semibold))
                .foregroundStyle(palette.textPrimary)
                .lineLimit(allowWrapping ? nil : 1)
                .fixedSize(horizontal: !allowWrapping, vertical: allowWrapping)
        }
        .padding(.horizontal, compact ? 10 : 12)
        .padding(.vertical, allowWrapping ? 8 : 0)
        .frame(minWidth: 44, minHeight: 44)
        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
        .contentShape(Rectangle())

        if model.geminiEnabled {
            Menu {
                Button {
                    triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
                } label: {
                    Label(
                        editorHasSelection ? "Format Selection for Teleprompter" : "Format for Teleprompter",
                        systemImage: "wand.and.stars"
                    )
                }
                .disabled(!canFormatScript)
                .keyboardShortcut("f", modifiers: [.command, .shift])
                Divider()
                Button {
                    activeAICopilotAction = .draftFromBrief
                } label: {
                    Label("Draft Script from Brief…", systemImage: "sparkles.rectangle.stack")
                }
                Button {
                    activeAICopilotAction = .tightenToBudget
                } label: {
                    Label("Tighten to Target Runtime…", systemImage: "scissors")
                }
                .disabled(!canFormatScript)
                Button {
                    activeAICopilotAction = .insertStageCues
                } label: {
                    Label("Insert Breathing & Stage Cues…", systemImage: "text.badge.plus")
                }
                .disabled(!canFormatScript)
                Button {
                    activeAICopilotAction = .shortsCutdown
                } label: {
                    Label("Adapt as 60s Shorts Cutdown…", systemImage: "rectangle.portrait.and.arrow.right")
                }
                .disabled(!canFormatScript)
                Button {
                    activeAICopilotAction = .translateSpoken
                } label: {
                    Label("Translate for Teleprompter…", systemImage: "globe")
                }
                .disabled(!canFormatScript)
            } label: {
                buttonLabel
            }
            .accessibilityLabel("Format and Gemini AI script actions")
            .accessibilityIdentifier("formatForTeleprompterButton")
        } else {
            Button {
                triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
            } label: {
                buttonLabel
            }
            .buttonStyle(.plain)
            .disabled(!canFormatScript)
            .opacity(canFormatScript ? 1 : 0.45)
            .keyboardShortcut("f", modifiers: [.command, .shift])
            .accessibilityLabel(editorHasSelection ? "Format Selection for Teleprompter" : "Format for Teleprompter")
            .accessibilityIdentifier("formatForTeleprompterButton")
        }
    }

    private func scheduleSpeakabilityAnalysis(for text: String, immediate: Bool) {
        speakabilityAnalysisTask?.cancel()
        speakabilityAnalysisTask = nil

        guard model.speakabilityLinterEnabled else {
            speakabilityReport = .empty()
            return
        }

        let configuration = model.speakabilityConfiguration
        if immediate || text.utf16.count < 1_500 {
            speakabilityReport = SpeakabilityAnalyzer.analyze(text, configuration: configuration)
            return
        }

        speakabilityAnalysisTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, !isShowingExpandedScriptEditor, model.speakabilityLinterEnabled, model.script == text else { return }
            let activeConfig = model.speakabilityConfiguration
            let report = await Task.detached(priority: .userInitiated) {
                SpeakabilityAnalyzer.analyze(text, configuration: activeConfig)
            }.value
            guard !Task.isCancelled, !isShowingExpandedScriptEditor, model.speakabilityLinterEnabled, model.script == text else { return }
            speakabilityReport = report
        }
    }

    private func triggerFormatForTeleprompter(explicitSelection: NSRange?) {
        guard canFormatScript,
              !model.isShowingRambleSheet,
              !model.isShowingURLImporter,
              !model.isShowingRehearsalStudio,
              !model.isShowingPronunciationEditor,
              !model.isShowingVoiceoverStudio,
              !model.isShowingSettings,
              !model.isShowingLibrary,
              !model.isShowingQuickComposer,
              !model.isShowingOnboarding,
              !model.isShowingStudioRemote,
              !model.isShowingSession,
              !isShowingExpandedScriptEditor,
              !hasActiveAISheet else { return }
        tableRead.stop()
        inspectedDiagnostic = nil
        speakabilityFormatRequest = SpeakabilityFormatCommand(
            configuration: model.speakabilityConfiguration,
            explicitSelectionUTF16Range: explicitSelection,
            documentIdentity: editorDocumentIdentity
        )
    }

    private func handleFormatCompleted(_ result: SpokenLineFormatResult, isSelection: Bool, canUndo: Bool) {
        let announcement = result.accessibilityAnnouncement(isSelection: isSelection, isMac: false)
        UIAccessibility.post(notification: .announcement, argument: announcement)

        let summary: String
        if result.wasSkippedDueToSizeLimit {
            summary = "Too large to format at once — select a section"
        } else if !result.didChange {
            summary = isSelection ? "Selection already formatted" : "Already formatted for teleprompter"
        } else {
            var details: [String] = []
            if result.sentencesSplit > 0 {
                details.append("\(result.sentencesSplit) \(result.sentencesSplit == 1 ? "line" : "lines") split")
            }
            if result.paragraphBreaksAdded > 0 {
                details.append("\(result.paragraphBreaksAdded) \(result.paragraphBreaksAdded == 1 ? "break" : "breaks")")
            }
            if result.pronunciationHintsAdded > 0 {
                details.append("\(result.pronunciationHintsAdded) \(result.pronunciationHintsAdded == 1 ? "hint" : "hints")")
            }
            summary = "Formatted · " + (details.isEmpty ? "spacing cleaned" : details.joined(separator: ", "))
        }

        formatUndoTask?.cancel()
        aiUndoSnapshot = nil
        lastFormattedScript = model.script
        formatUndoCanUndo = result.didChange && canUndo
        formatUndoSummary = summary
        formatUndoTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(5_000))
            guard !Task.isCancelled else { return }
            formatUndoSummary = nil
            formatUndoCanUndo = false
            lastFormattedScript = nil
            aiUndoSnapshot = nil
            formatUndoTask = nil
        }
        scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
    }

    private func presentAIUndoBanner(
        scriptID: UUID,
        pageIndex: Int,
        previousText: String,
        appliedText: String,
        actionTitle: String
    ) {
        formatUndoTask?.cancel()
        aiUndoSnapshot = (scriptID: scriptID, pageIndex: pageIndex, previousText: previousText)
        lastFormattedScript = appliedText
        formatUndoCanUndo = true
        formatUndoSummary = "Applied \(actionTitle)"
        formatUndoTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(6_000))
            guard !Task.isCancelled else { return }
            formatUndoSummary = nil
            formatUndoCanUndo = false
            lastFormattedScript = nil
            aiUndoSnapshot = nil
            formatUndoTask = nil
        }
        scheduleSpeakabilityAnalysis(for: appliedText, immediate: true)
    }

    private func dismissFormatUndoBanner() {
        formatUndoTask?.cancel()
        formatUndoTask = nil
        formatUndoSummary = nil
        formatUndoCanUndo = false
        lastFormattedScript = nil
        aiUndoSnapshot = nil
    }

    private func matchingSiblingVariant(for suggestion: SpeechLanguageSuggestion) -> DanteScript? {
        model.matchingSiblingVariant(for: suggestion.localeIdentifier)
    }

    private func switchToLanguageVariant(_ variant: DanteScript) {
        tableRead.stop()
        model.selectScript(variant)
        let fullName = ScriptLanguageVariants.localizedDisplayName(
            for: variant.localeIdentifier,
            fallbackLocale: model.speechLocaleIdentifier
        )
        UIAccessibility.post(
            notification: .announcement,
            argument: "Switched to \(fullName). Smart Follow set to \(fullName)."
        )
    }

    private func addLanguageVariant(localeIdentifier: String, from source: DanteScript) {
        tableRead.stop()
        let outcome = model.createLanguageVariant(from: source.id, localeIdentifier: localeIdentifier)
        switch outcome {
        case .created(let variant, let sourceStampedLocale):
            languageSuggestions.ignoreLanguage(ScriptLanguageVariants.primaryLanguageCode(sourceStampedLocale))
            let fullName = ScriptLanguageVariants.localizedDisplayName(
                for: variant.localeIdentifier,
                fallbackLocale: model.speechLocaleIdentifier
            )
            UIAccessibility.post(
                notification: .announcement,
                argument: "Created \(fullName) variant. Smart Follow set to \(fullName)."
            )
        case .existing(let existing):
            let fullName = ScriptLanguageVariants.localizedDisplayName(
                for: existing.localeIdentifier,
                fallbackLocale: model.speechLocaleIdentifier
            )
            UIAccessibility.post(
                notification: .announcement,
                argument: "Switched to \(fullName). Smart Follow set to \(fullName)."
            )
        case .groupLimitReached, .invalidLocale, .sourceNotFound:
            break
        }
    }

    private func setActiveScriptLocale(_ localeIdentifier: String?) {
        tableRead.stop()
        let outcome = model.setActiveLocaleIdentifier(localeIdentifier)
        switch outcome {
        case .updated(let updated):
            let fullName = ScriptLanguageVariants.localizedDisplayName(
                for: updated.localeIdentifier,
                fallbackLocale: model.speechLocaleIdentifier
            )
            UIAccessibility.post(
                notification: .announcement,
                argument: updated.localeIdentifier != nil
                    ? "Script language set to \(fullName)."
                    : "Script language reset to global default, \(fullName)."
            )
        case .conflictingSibling(let sibling):
            switchToLanguageVariant(sibling)
        case .unchanged, .invalidLocale, .scriptNotFound:
            break
        }
    }

    private func useSuggestedLanguage() {
        let existingSibling = languageSuggestions.suggestion.flatMap { matchingSiblingVariant(for: $0) }
        guard let localeIdentifier = languageSuggestions.useSuggestedLocale() else { return }
        if let existingSibling {
            switchToLanguageVariant(existingSibling)
        } else {
            setActiveScriptLocale(localeIdentifier)
        }
    }

    private var setupPanel: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 8) {
                Text("CREATOR PRESET")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)

                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(CreatorPreset.all) { preset in
                            let isSelected = model.activePreset?.id == preset.id
                            Button {
                                withAnimation(.snappy) {
                                    model.apply(preset: preset)
                                }
                            } label: {
                                Label(preset.shortName, systemImage: preset.systemImage)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 6)
                                    .background(
                                        isSelected ? palette.accentSubtle : palette.canvasBackground,
                                        in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    )
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                                            .strokeBorder(isSelected ? palette.accent.opacity(0.65) : palette.borderSubtle, lineWidth: 1)
                                    }
                                    .frame(minWidth: 44, minHeight: 44)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("creatorPreset_\(preset.id.rawValue)")
                        }
                    }
                }
            }

            Picker("Session", selection: $model.sessionMode) {
                ForEach(SessionMode.allCases) { mode in
                    Label(mode.label, systemImage: mode.icon).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .accessibilityIdentifier("sessionModePicker")

            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("DISPLAY MODE")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(palette.textTertiary)
                    Spacer()
                    if model.displayMode == .talkingPoints {
                        let deck = TalkingPointsParser.parse(
                            pages: model.activeScript?.pages ?? [model.script],
                            targetWPM: model.activeTargetWPM,
                            defaultCardSeconds: model.talkingPointsDefaultCardSeconds
                        )
                        let cardWord = deck.cards.count == 1 ? "card" : "cards"
                        Text("\(deck.cards.count) \(cardWord) · ~\(deck.formattedTotalDuration)")
                            .font(.caption2.monospacedDigit().weight(.semibold))
                            .foregroundStyle(palette.accentText)
                            .accessibilityIdentifier("rootTalkingPointsCardCount")
                    }
                }

                Picker("Display mode", selection: $model.displayMode) {
                    ForEach(PrompterDisplayMode.allCases) { mode in
                        Label(mode.label, systemImage: mode.systemImage).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("rootDisplayModePicker")
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("FOLLOW MODE")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)

                HStack(spacing: 8) {
                    ForEach(FollowMode.allCases) { mode in
                        followModeButton(mode)
                    }
                }

                Text(model.followMode.description)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if model.followMode != .wordTracking && model.displayMode == .teleprompter {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Speed")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(palette.textPrimary)
                        Spacer()
                        Text(String(format: "%.1f words/s", model.scrollSpeed))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(palette.textSecondary)
                    }
                    Slider(value: $model.scrollSpeed, in: 0.5...8, step: 0.5)
                        .tint(palette.accent)
                        .accessibilityIdentifier("scrollSpeedSlider")
                }
            }

            if model.activeHookVariants.count >= 2 && model.displayMode == .teleprompter {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $model.filmAllHookVariants) {
                        Label("Film All Hook Variants", systemImage: "bolt.horizontal.fill")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .disabled(!model.canFilmAllHookVariants)
                    .tint(palette.accent)
                    .accessibilityIdentifier("rootFilmAllHooksToggle")

                    if !model.canFilmAllHookVariants {
                        Text("Add text to at least 2 hook variants to roll through them sequentially.")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if model.effectiveFilmAllHookVariants {
                        Text("Rolls through all \(model.nonEmptyHookVariantCount) hooks with a 2s reset cue between takes, then flows straight into Main Body with automatic NLE markers.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            if model.sessionMode == .record {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $model.multiTakeEnabled) {
                        Label("Multi-Take Scene Assembly", systemImage: "film.stack")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .disabled(model.effectiveFilmAllHookVariants)
                    .tint(palette.accent)
                    .accessibilityIdentifier("rootMultiTakeToggle")

                    if model.effectiveFilmAllHookVariants {
                        Text("Paused while Film All Hook Variants is active so every hook and Main Body share one continuous NLE timeline.")
                            .font(.caption)
                            .foregroundStyle(palette.textTertiary)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if model.multiTakeEnabled {
                        Text("Record scene by scene, pick keeper takes, and export stitched videos with optional burned-in kinetic captions.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            Toggle(isOn: $model.cameraEnabled) {
                Label(
                    model.sessionMode == .record ? "Camera required for recording" : "Show camera behind prompt",
                    systemImage: model.cameraEnabled ? "camera.fill" : "camera"
                )
                .font(.subheadline.weight(.medium))
                .foregroundStyle(palette.textPrimary)
            }
            .disabled(model.sessionMode == .record)
            .tint(palette.accent)
            .accessibilityIdentifier("cameraToggle")

            Rectangle().fill(palette.borderSubtle).frame(height: 1)

            HStack(spacing: 12) {
                Text("PRE-ROLL")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)

                Picker("Pre-roll countdown", selection: $model.preRollCountdown) {
                    ForEach(PreRollCountdownDuration.allCases) { duration in
                        Text(duration.label)
                            .accessibilityLabel(duration.accessibilityLabel)
                            .tag(duration)
                    }
                }
                .pickerStyle(.segmented)
                .accessibilityIdentifier("rootPreRollPicker")
            }

            if model.sessionMode == .read {
                Rectangle().fill(palette.borderSubtle).frame(height: 1)

                VStack(alignment: .leading, spacing: 10) {
                    Toggle(isOn: $model.mirrorEnabled) {
                        Label(
                            "Mirror in landscape",
                            systemImage: "arrow.left.and.right"
                        )
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(palette.textPrimary)
                    }
                    .tint(palette.accent)
                    .accessibilityIdentifier("mirrorModeToggle")

                    if model.mirrorEnabled {
                        Picker("Mirror axis", selection: $model.mirrorAxis) {
                            ForEach(PromptMirrorAxis.allCases) { axis in
                                Text(axis.label).tag(axis)
                            }
                        }
                        .pickerStyle(.segmented)
                        .accessibilityIdentifier("mirrorAxisPicker")

                        Text("Rotate to landscape for teleprompter glass. Prompt controls stay readable on the device.")
                            .font(.caption)
                            .foregroundStyle(palette.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    /// On a partially folded display the script takes the upright half of a
    /// tabletop, or the leading half of a book, and the setup controls with
    /// the start button take the other half, so nothing straddles the hinge.
    private func foldedLayout(_ fold: PromptFoldLayout) -> some View {
        ZStack {
            VStack(spacing: 18) {
                header
                editorPanel
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 14)
            .frame(width: fold.stage.width, height: fold.stage.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)

            VStack(spacing: 10) {
                if tableRead.lifecycle.isSessionVisible {
                    iosCompactTableReadDock
                }
                landscapeSetupColumn
            }
            .padding(.horizontal, 18)
            .padding(.top, 14)
            .frame(width: fold.controls.width, height: fold.controls.height)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        }
        // The panes keep their halves while the keyboard covers the lower one.
        .ignoresSafeArea(.keyboard)
    }

    private var landscapeSetupColumn: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                setupPanel
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(
                        .bottom,
                        RootFloatingActionLayout.contentBottomClearance(
                            measuredOverlayHeight: floatingActionOverlayHeight
                        )
                    )
            }
            .scrollDismissesKeyboard(.interactively)
            .scrollIndicators(.hidden)

            floatingStartAction(
                horizontalPadding: 20,
                bottomPadding: RootFloatingActionLayout.landscapeBottomPadding
            )
        }
        .frame(maxHeight: .infinity)
    }

    private func floatingStartAction(horizontalPadding: CGFloat, bottomPadding: CGFloat) -> some View {
        startSessionButton
            .padding(.horizontal, horizontalPadding)
            .padding(.bottom, bottomPadding)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { proxy in
                proxy.size.height
            } action: { height in
                floatingActionOverlayHeight = height
            }
    }

    private var startSessionButton: some View {
        Button {
            if tableRead.lifecycle.isPlaying || tableRead.lifecycle.isSynthesizing || AudioRoutingCoordinator.shared.isAcousticDrainPending {
                tableRead.handoffToTeleprompter {
                    model.startSession()
                }
            } else {
                if tableRead.lifecycle.isSessionVisible {
                    tableRead.stop()
                }
                model.startSession()
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: startSessionIcon)
                    .font(.subheadline.weight(.semibold))
                Text(startSessionLabel)
                    .font(.headline)
            }
            .foregroundStyle(.white)
            .frame(maxWidth: .infinity, minHeight: RootFloatingActionLayout.buttonMinimumHeight)
            .background(
                palette.accent,
                in: RoundedRectangle(cornerRadius: 12, style: .continuous)
            )
            .shadow(color: palette.accent.opacity(palette.isDark ? 0.35 : 0.22), radius: 14, y: 6)
        }
        .buttonStyle(.plain)
        .disabled(!model.canStart)
        .opacity(model.canStart ? 1 : 0.45)
        .accessibilityIdentifier("startSessionButton")
    }

    private var startSessionIcon: String {
        if model.sessionMode == .record { return "camera.fill" }
        return model.mirrorEnabled ? "arrow.left.and.right" : "play.fill"
    }

    private var startSessionLabel: String {
        if model.sessionMode == .record { return "Open Camera" }
        return model.mirrorEnabled ? "Start Mirror Mode" : "Start Prompter"
    }

    private func followModeButton(_ mode: FollowMode) -> some View {
        let isSelected = model.followMode == mode
        return Button {
            withAnimation(.snappy) { model.followMode = mode }
        } label: {
            VStack(spacing: 5) {
                Image(systemName: mode.icon)
                    .font(.system(size: 16, weight: .semibold))
                Text(mode.shortLabel)
                    .font(.caption2.weight(.semibold))
            }
            .foregroundStyle(isSelected ? .white : palette.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 52)
            .background(
                isSelected ? palette.accent : palette.canvasBackground,
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(isSelected ? palette.accent : palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(mode.label)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .accessibilityIdentifier("followMode_\(mode.rawValue)")
    }
}

enum RootFloatingActionLayout {
    static let buttonMinimumHeight: CGFloat = 48
    static let clearanceGap: CGFloat = 12
    static let portraitBottomPadding: CGFloat = 12
    static let landscapeBottomPadding: CGFloat = 18
    static let fallbackOverlayHeight: CGFloat = buttonMinimumHeight + landscapeBottomPadding

    static func contentBottomClearance(measuredOverlayHeight: CGFloat) -> CGFloat {
        max(measuredOverlayHeight, fallbackOverlayHeight) + clearanceGap
    }
}

enum ExpandedScriptEditorDraftPolicy {
    /// Prevents Format → Undo back to the initial snapshot from overwriting
    /// a newer CloudKit / LAN remote sync that arrived while the editor was open.
    static func shouldCommitDraft(
        hasLocalEdits: Bool,
        draft: String,
        initialSnapshot: String,
        currentModelScript: String
    ) -> Bool {
        hasLocalEdits && draft != initialSnapshot && currentModelScript != draft
    }
}

private struct ExpandedScriptEditor: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var model: AppModel
    let languageSuggestions: SpeechLanguageSuggestionCoordinator
    @State private var draft: String
    @State private var initialScriptSnapshot: String
    @State private var editingScriptID: UUID
    @State private var hasLocalEdits = false
    @State private var isEditorFocused = false

    // Independent view-local Speakability state for the expanded draft buffer
    @State private var speakabilityReport: SpeakabilityReport = .empty()
    @State private var speakabilityAnalysisTask: Task<Void, Never>?
    @State private var speakabilityFormatRequest: SpeakabilityFormatCommand?
    @State private var speakabilityUndoRequestID: UUID?
    @State private var speakabilityFocusRequest: SpeakabilityFocusRequest?
    @State private var sectionBreakdownCache = SectionBreakdownCacheBox()
    @State private var lastSelectedSectionID: String?
    @State private var inspectedDiagnostic: SpeakabilityDiagnostic?
    @State private var editorHasSelection = false
    @State private var capturedSelectionRange: NSRange?
    @State private var isShowingSpeakabilitySheet = false
    @State private var formatUndoSummary: String?
    @State private var formatUndoCanUndo = false
    @State private var formatUndoTask: Task<Void, Never>?
    @State private var lastFormattedDraft: String?
    @State private var isRelocatingLinkedFile = false
    @State private var linkedFileErrorMessage: String? = nil
    @State private var slashSession = SlashCommandSessionState()
    @State private var isShowingSnippetsSheet = false
    @State private var isShowingPackagingSheet = false
    @State private var packagingErrorMessage: String? = nil
    @State private var snippetDraftTrigger: String? = nil

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var editorDocumentIdentity: String {
        "expanded:\(model.selectedScriptID.uuidString)#\(model.selectedPageIndex)"
    }

    private var canFormatDraft: Bool {
        draft.contains(where: { !$0.isWhitespace && !$0.isNewline })
    }

    private var scoreTint: Color {
        let score = speakabilityReport.metrics.speakabilityScore
        if speakabilityReport.diagnostics.isEmpty && score >= 85 {
            return palette.statusSuccess
        }
        if score >= 65 {
            return palette.statusWarningText
        }
        return palette.statusDanger
    }

    init(model: AppModel, languageSuggestions: SpeechLanguageSuggestionCoordinator) {
        self.model = model
        self.languageSuggestions = languageSuggestions
        _draft = State(initialValue: model.script)
        _initialScriptSnapshot = State(initialValue: model.script)
        _editingScriptID = State(initialValue: model.selectedScriptID)
    }

    @ViewBuilder
    private var expandedUtilityButtons: some View {
        if model.speakabilityLinterEnabled && canFormatDraft {
            let score = speakabilityReport.metrics.speakabilityScore
            let issueCount = speakabilityReport.diagnostics.count
            Button {
                inspectedDiagnostic = nil
                isEditorFocused = false
                isShowingSpeakabilitySheet = true
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: issueCount == 0 ? "checkmark.circle.fill" : "waveform.and.magnifyingglass")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(scoreTint)
                    Text(
                        issueCount == 0
                            ? "Reads smoothly"
                            : "\(issueCount) \(issueCount == 1 ? "line is" : "lines are") hard to say"
                    )
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(issueCount == 0 ? palette.textPrimary : scoreTint)
                        .lineLimit(1)
                }
                .padding(.horizontal, 10)
                .frame(minHeight: 44)
                .background(
                    issueCount > 0 ? palette.statusWarning.opacity(0.12) : palette.surface,
                    in: RoundedRectangle(cornerRadius: 9, style: .continuous)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(palette.borderSubtle, lineWidth: 1)
                )
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Speakability score")
            .accessibilityValue(
                issueCount == 0
                    ? "\(score) out of 100, ready to read aloud"
                    : "\(score) out of 100, \(issueCount) \(issueCount == 1 ? "issue" : "issues")"
            )
        }

        Button {
            triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "wand.and.stars")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accent)
                Text(editorHasSelection ? "Format Selection" : "Format")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .lineLimit(1)
            }
            .padding(.horizontal, 10)
            .frame(minHeight: 44)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )
        }
        .buttonStyle(.plain)
        .disabled(!canFormatDraft)
        .opacity(canFormatDraft ? 1 : 0.45)
        .keyboardShortcut("f", modifiers: [.command, .shift])
        .accessibilityLabel(editorHasSelection ? "Format Selection for Teleprompter" : "Format for Teleprompter")
    }

    private func jumpToSection(_ segment: SectionDurationSegment) {
        lastSelectedSectionID = segment.id
        speakabilityFocusRequest = SpeakabilityFocusRequest(
            utf16Range: segment.utf16Range,
            diagnosticHeadline: segment.title,
            selectRange: false,
            targetPageIndex: model.selectedPageIndex,
            documentIdentity: editorDocumentIdentity
        )
        let announcement = "Jumped to \(segment.title), \(segment.spokenAccessibilityDuration)"
        UIAccessibility.post(notification: .announcement, argument: announcement)
    }

    var body: some View {
        let activePageTitle = model.titleForActivePage(at: model.selectedPageIndex).map { [$0] } ?? []
        let breakdown = sectionBreakdownCache.breakdown(
            pages: [draft],
            pageTitles: activePageTitle,
            wordsPerMinute: model.activeTargetWPM,
            targetDurationSeconds: model.activePreset?.targetDurationSeconds
        )
        let metrics: ScriptMetrics = {
            if model.activePages.count <= 1,
               let hook = model.activeHookText,
               hook.contains(where: { !$0.isWhitespace }) {
                return ScriptMetrics.measure(
                    activeHook: hook,
                    pages: [draft],
                    wordsPerMinute: model.activeTargetWPM
                )
            }
            return breakdown.aggregateMetrics
        }()
        let multiPageOverrunLabel: String? = {
            guard model.activePages.count > 1,
                  let target = model.activePreset?.targetDurationSeconds,
                  target > 0 else {
                return nil
            }
            var combinedPages = model.activePages
            if combinedPages.indices.contains(model.selectedPageIndex) {
                combinedPages[model.selectedPageIndex] = draft
            }
            let totalMetrics = ScriptMetrics.measure(
                activeHook: model.activeHookText,
                pages: combinedPages,
                wordsPerMinute: model.activeTargetWPM
            )
            guard totalMetrics.estimatedSeconds > target else { return nil }
            let over = totalMetrics.estimatedSeconds - target
            return "All pages: +\(over)s over \(ScriptMetrics.formattedDuration(seconds: target))"
        }()
        let headerSummaryText: String = {
            if model.activePages.count > 1 {
                let pageNum = min(model.selectedPageIndex + 1, model.activePages.count)
                return "P\(pageNum)/\(model.activePages.count) · \(metrics.summaryLabel)"
            }
            return metrics.summaryLabel
        }()
        let activeSegID: String? = {
            if let lastID = lastSelectedSectionID,
               breakdown.segments.contains(where: { $0.id == lastID }) {
                return lastID
            }
            return breakdown.segments.first?.id
        }()
        NavigationStack {
            VStack(spacing: 8) {
                Group {
                    if dynamicTypeSize.isAccessibilitySize {
                        VStack(alignment: .leading, spacing: 8) {
                            Text(headerSummaryText)
                                .font(.caption.monospacedDigit())
                                .foregroundStyle(palette.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let multiPageOverrunLabel {
                                Text(multiPageOverrunLabel)
                                    .font(.caption2.monospacedDigit().weight(.semibold))
                                    .foregroundStyle(palette.statusDanger)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            expandedUtilityButtons
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 8) {
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(headerSummaryText)
                                        .font(.caption.monospacedDigit())
                                        .foregroundStyle(palette.textSecondary)
                                        .lineLimit(1)
                                        .fixedSize(horizontal: true, vertical: false)
                                    if let multiPageOverrunLabel {
                                        Text(multiPageOverrunLabel)
                                            .font(.caption2.monospacedDigit().weight(.semibold))
                                            .foregroundStyle(palette.statusDanger)
                                            .lineLimit(1)
                                            .fixedSize(horizontal: true, vertical: false)
                                    }
                                }

                                Spacer(minLength: 4)

                                expandedUtilityButtons
                            }

                            VStack(alignment: .leading, spacing: 8) {
                                Text(headerSummaryText)
                                    .font(.caption.monospacedDigit())
                                    .foregroundStyle(palette.textSecondary)
                                    .lineLimit(1)
                                if let multiPageOverrunLabel {
                                    Text(multiPageOverrunLabel)
                                        .font(.caption2.monospacedDigit().weight(.semibold))
                                        .foregroundStyle(palette.statusDanger)
                                        .lineLimit(1)
                                }
                                HStack(spacing: 8) {
                                    expandedUtilityButtons
                                    Spacer(minLength: 0)
                                }
                            }
                        }
                    }
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)

                Rectangle()
                    .fill(palette.borderSubtle)
                    .frame(height: 1)

                if let suggestion = languageSuggestions.suggestion {
                    let existingSibling = model.matchingSiblingVariant(for: suggestion.localeIdentifier)
                    LanguageSuggestionBanner(
                        suggestion: suggestion,
                        currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier,
                        actionLabel: existingSibling != nil ? "Switch to \(suggestion.languageName) Variant" : nil,
                        actionHint: existingSibling != nil ? "Switches to the linked \(suggestion.languageName) variant" : nil,
                        onUse: useSuggestedLanguage,
                        onDismiss: { languageSuggestions.dismiss(suggestion) }
                    )
                    .padding(.horizontal, 12)
                    .transition(reduceMotion ? .opacity : .move(edge: .top).combined(with: .opacity))
                }

                if model.localFileSync.linkedScriptIDs.contains(model.selectedScriptID),
                   let linkedState = model.localFileSync.viewState(for: model.selectedScriptID) {
                    LinkedFileEditorChrome(
                        viewState: linkedState,
                        compact: true,
                        maxWidth: nil,
                        actions: LinkedFileViewActions(
                            onToggleWriteBack: { enabled in
                                model.localFileSync.setWriteBackEnabled(enabled, for: model.selectedScriptID)
                            },
                            onToggleSplitOnHeadings: { enabled in
                                if hasLocalEdits {
                                    commitDraft()
                                    initialScriptSnapshot = draft
                                    hasLocalEdits = false
                                    model.localFileSync.setDeferralReason(.expandedDraft, active: false)
                                }
                                model.localFileSync.setSplitOnHeadings(enabled, for: model.selectedScriptID)
                                initialScriptSnapshot = model.script
                                draft = model.script
                                hasLocalEdits = false
                            },
                            onReloadFromDisk: {
                                let targetID = model.selectedScriptID
                                Task { @MainActor in
                                    await model.localFileSync.reloadFromDiskNow(for: targetID)
                                    if model.selectedScriptID == targetID,
                                       case .synced = model.localFileSync.status(for: targetID) {
                                        initialScriptSnapshot = model.script
                                        draft = model.script
                                        hasLocalEdits = false
                                    }
                                }
                            },
                            onWriteToDiskNow: {
                                commitDraft()
                                initialScriptSnapshot = draft
                                hasLocalEdits = false
                                let targetID = model.selectedScriptID
                                Task { @MainActor in
                                    await model.localFileSync.writeToDiskNow(for: targetID)
                                }
                            },
                            onResolveUseExternal: {
                                let targetID = model.selectedScriptID
                                Task { @MainActor in
                                    await model.localFileSync.resolveConflictUseExternal(for: targetID)
                                    if model.selectedScriptID == targetID,
                                       case .synced = model.localFileSync.status(for: targetID) {
                                        initialScriptSnapshot = model.script
                                        draft = model.script
                                        hasLocalEdits = false
                                    }
                                }
                            },
                            onResolveKeepLocal: {
                                commitDraft()
                                initialScriptSnapshot = draft
                                hasLocalEdits = false
                                let targetID = model.selectedScriptID
                                Task { @MainActor in
                                    await model.localFileSync.resolveConflictKeepLocal(for: targetID)
                                }
                            },
                            onLoadConflictDiff: {
                                var combinedPages = model.activePages
                                if hasLocalEdits && combinedPages.indices.contains(model.selectedPageIndex) {
                                    combinedPages[model.selectedPageIndex] = draft
                                }
                                return await model.localFileSync.loadConflictDiffSnapshot(
                                    for: model.selectedScriptID,
                                    localPagesOverride: hasLocalEdits ? combinedPages : nil
                                )
                            },
                            onRetry: {
                                Task { @MainActor in
                                    await model.localFileSync.retryLink(for: model.selectedScriptID)
                                }
                            },
                            onRelocate: {
                                isRelocatingLinkedFile = true
                            },
                            onUnlink: {
                                Task { @MainActor in
                                    await model.localFileSync.unlinkScript(model.selectedScriptID)
                                }
                            }
                        ),
                        onStatusAnnouncement: { message, _ in
                            UIAccessibility.post(notification: .announcement, argument: message)
                        }
                    )
                    .id(model.selectedScriptID)
                    .padding(.horizontal, 14)
                }

                if model.activePackagingSnapshot.hasContent {
                    PackagingReferenceBanner(
                        snapshot: model.activePackagingSnapshot,
                        style: .compactDraftingRibbon,
                        thumbnailStore: model.thumbnailStore,
                        hydrationRevision: model.thumbnailHydrationRevision,
                        palette: palette,
                        compact: true,
                        onRequestHydrateThumbnail: { model.hydrateThumbnailIfNeeded(assetID: $0) },
                        onAction: { isShowingPackagingSheet = true },
                        actionSystemImage: "slider.horizontal.3"
                    )
                    .padding(.horizontal, 12)
                    .accessibilityIdentifier("iosExpandedEditorPackagingRibbon")
                }

                HookVariantsStripView(
                    variants: model.activeHookVariants,
                    activeIndex: model.activeHookVariantIndex,
                    targetWPM: model.activeTargetWPM,
                    palette: palette,
                    onSelectVariant: { index in
                        model.selectHookVariant(at: index)
                    },
                    onAddVariant: {
                        model.addHookVariant()
                    },
                    onUpdateVariant: { index, newValue in
                        model.updateHookVariant(at: index, text: newValue, immediateDiskWrite: false)
                    },
                    onRemoveVariant: { index in
                        model.removeHookVariant(at: index)
                    }
                )
                .padding(.horizontal, 12)

                if breakdown.shouldDisplayBar {
                    SectionRuntimeBudgetBar(
                        breakdown: breakdown,
                        activeSegmentID: activeSegID,
                        showOverBudgetBadge: true,
                        compact: true,
                        onSelectSegment: { segment in
                            jumpToSection(segment)
                        }
                    )
                    .equatable()
                    .padding(.horizontal, 14)
                }

                ZStack(alignment: .bottom) {
                    BracketHighlightingTextEditor(
                        text: $draft,
                        isFocused: $isEditorFocused,
                        accessibilityLabel: "Script",
                        accessibilityIdentifier: "expandedScriptEditor",
                        documentIdentity: editorDocumentIdentity,
                        speakabilityDiagnostics: model.speakabilityLinterEnabled ? speakabilityReport.diagnostics : [],
                        speakabilitySourceUTF16Length: speakabilityReport.sourceUTF16Length,
                        speakabilityHighlightsEnabled: model.speakabilityLinterEnabled,
                        formatRequest: speakabilityFormatRequest,
                        undoRequestID: speakabilityUndoRequestID,
                        focusRequest: speakabilityFocusRequest,
                        onSelectionHasTextChanged: { hasSelection, range in
                            editorHasSelection = hasSelection
                            capturedSelectionRange = range
                        },
                        onTapDiagnostic: { diagnostic in
                            inspectedDiagnostic = diagnostic
                            if diagnostic != nil {
                                dismissFormatUndoBanner()
                            }
                        },
                        onConsumeFormatRequest: { id in
                            if speakabilityFormatRequest?.id == id {
                                speakabilityFormatRequest = nil
                            }
                        },
                        onFormatCompleted: { result, isSelection, canUndo in
                            handleFormatCompleted(result, isSelection: isSelection, canUndo: canUndo)
                        },
                        onConsumeUndoRequest: { id in
                            if speakabilityUndoRequestID == id {
                                speakabilityUndoRequestID = nil
                            }
                        },
                        onConsumeFocusRequest: { id in
                            if speakabilityFocusRequest?.id == id {
                                speakabilityFocusRequest = nil
                            }
                        },
                        onAccessibilityFormat: {
                            triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
                        },
                        onAccessibilityInspect: {
                            inspectedDiagnostic = nil
                            isEditorFocused = false
                            isShowingSpeakabilitySheet = true
                        },
                        onMarkedTextStateChanged: { composing in
                            model.localFileSync.setDeferralReason(.imeComposition, active: composing)
                        },
                        isSlashMenuOpen: !isShowingSnippetsSheet
                            && (slashSession.activeMatch.map { !model.filteredSnippets(query: $0.query).isEmpty } ?? false),
                        slashInsertRequest: slashSession.pendingInsertCommand,
                        onSlashMatchChanged: { match in
                            slashSession.updateMatch(match)
                            if let active = slashSession.activeMatch {
                                slashSession.clampSelection(matchCount: model.filteredSnippets(query: active.query).count)
                            }
                        },
                        onSlashKeyCommand: { event in
                            handleExpandedSlashKeyCommand(event)
                        },
                        onConsumeSlashInsertRequest: { id in
                            if slashSession.pendingInsertCommand?.id == id {
                                slashSession.pendingInsertCommand = nil
                            }
                        },
                        onAccessibilityInsertSnippet: {
                            snippetDraftTrigger = nil
                            isEditorFocused = false
                            isShowingSnippetsSheet = true
                        }
                    )
                    .scrollDismissesKeyboard(.interactively)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    if let activeMatch = slashSession.activeMatch, !isShowingSnippetsSheet {
                        let matches = model.filteredSnippets(query: activeMatch.query)
                        SlashCommandTrayView(
                            query: activeMatch.query,
                            matches: matches,
                            selectedIndex: min(slashSession.selectedIndex, max(0, matches.count - 1)),
                            onSelect: { snippet in
                                slashSession.requestInsertion(of: snippet, documentIdentity: editorDocumentIdentity)
                            },
                            onCreateWithTrigger: { query in
                                slashSession.dismiss(suppressCurrentToken: false)
                                snippetDraftTrigger = query
                                isEditorFocused = false
                                isShowingSnippetsSheet = true
                            },
                            onDismiss: {
                                slashSession.dismiss()
                            }
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    } else if let summary = formatUndoSummary {
                        SpeakabilityEditorOverlayPill(
                            content: .formatUndo(summary: summary, canUndo: formatUndoCanUndo),
                            onInspectAll: nil,
                            onUndo: {
                                speakabilityUndoRequestID = UUID()
                                dismissFormatUndoBanner()
                                UIAccessibility.post(notification: .announcement, argument: "Undid teleprompter formatting")
                            },
                            onDismiss: dismissFormatUndoBanner
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    } else if let diagnostic = inspectedDiagnostic {
                        SpeakabilityEditorOverlayPill(
                            content: .diagnostic(diagnostic),
                            onInspectAll: {
                                inspectedDiagnostic = nil
                                isEditorFocused = false
                                isShowingSpeakabilitySheet = true
                            },
                            onUndo: nil,
                            onDismiss: { inspectedDiagnostic = nil }
                        )
                        .padding(.horizontal, 14)
                        .padding(.bottom, 10)
                        .transition(reduceMotion ? .opacity : .move(edge: .bottom).combined(with: .opacity))
                    }
                }
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: inspectedDiagnostic?.id)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.18), value: formatUndoSummary)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.15), value: slashSession.isOpen)
            }
            .background(AppBackground().ignoresSafeArea())
            .navigationTitle(model.activeScript?.displayTitle ?? "Edit Script")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") {
                        commitDraft()
                        dismiss()
                    }
                    .buttonStyle(.glassProminent)
                }

                ToolbarItemGroup(placement: .keyboard) {
                    Button {
                        snippetDraftTrigger = nil
                        isEditorFocused = false
                        isShowingSnippetsSheet = true
                    } label: {
                        Label("Snippets", systemImage: "text.badge.plus")
                    }
                    Button {
                        triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
                    } label: {
                        Label(
                            editorHasSelection ? "Format Selection" : "Format",
                            systemImage: "wand.and.stars"
                        )
                    }
                    .disabled(!canFormatDraft)
                    Spacer()
                    Button("Done") { isEditorFocused = false }
                }
            }
            .sheet(isPresented: $isShowingPackagingSheet) {
                PackagingEditorSheetIOS(
                    scriptID: model.selectedScriptID,
                    packaging: model.activeScript?.packaging,
                    thumbnailStore: model.thumbnailStore,
                    hydrationRevision: model.thumbnailHydrationRevision,
                    palette: palette,
                    preferredColorScheme: model.appAppearance.colorScheme,
                    errorMessage: $packagingErrorMessage,
                    onCommitPackaging: { ownerScriptID, nextPackaging, immediateDiskWrite in
                        _ = model.updatePackaging(
                            forScriptID: ownerScriptID,
                            packaging: nextPackaging,
                            immediateDiskWrite: immediateDiskWrite
                        )
                    },
                    onPromoteTitle: { cleanTitle in
                        _ = model.promoteWorkingTitleToScriptTitle(cleanTitle)
                    },
                    onAttachThumbnailURL: { url in
                        let targetID = model.selectedScriptID
                        Task { @MainActor in
                            do {
                                _ = try await model.attachThumbnail(fromFileURL: url, toScriptID: targetID)
                                PackagingDropHelperIOS.announce("Thumbnail attached")
                            } catch is CancellationError {
                                return
                            } catch {
                                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                                packagingErrorMessage = msg
                                PackagingDropHelperIOS.announce(msg)
                            }
                        }
                    },
                    onAttachThumbnailData: { data in
                        let targetID = model.selectedScriptID
                        Task { @MainActor in
                            do {
                                _ = try await model.attachThumbnail(data: data, toScriptID: targetID)
                                PackagingDropHelperIOS.announce("Thumbnail attached")
                            } catch is CancellationError {
                                return
                            } catch {
                                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                                packagingErrorMessage = msg
                                PackagingDropHelperIOS.announce(msg)
                            }
                        }
                    },
                    onRemoveThumbnail: {
                        model.removeThumbnail(fromScriptID: model.selectedScriptID)
                    },
                    onRequestHydrateThumbnail: { assetID in
                        model.hydrateThumbnailIfNeeded(assetID: assetID)
                    },
                    onErrorMessage: { message in
                        packagingErrorMessage = message
                    },
                    onClose: { isShowingPackagingSheet = false }
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .alert("Packaging Error", isPresented: Binding(
                get: { packagingErrorMessage != nil && !isShowingPackagingSheet },
                set: { if !$0 { packagingErrorMessage = nil } }
            )) {
                Button("OK") { packagingErrorMessage = nil }
            } message: {
                Text(packagingErrorMessage ?? "")
            }
            .onChange(of: model.isShowingSession) { _, showing in
                if showing {
                    isShowingPackagingSheet = false
                }
            }
            .sheet(isPresented: $isShowingSpeakabilitySheet) {
                SpeakabilitySheetView(
                    report: speakabilityReport,
                    configuration: model.speakabilityConfiguration,
                    hasSelection: editorHasSelection,
                    isFormatDisabled: !canFormatDraft,
                    includePronunciationHints: $model.speakabilityIncludePronunciationHints,
                    onSelectDiagnostic: { diagnostic in
                        inspectedDiagnostic = diagnostic
                        speakabilityFocusRequest = SpeakabilityFocusRequest(
                            utf16Range: diagnostic.utf16Range,
                            diagnosticHeadline: diagnostic.headline
                        )
                    },
                    onFormat: {
                        triggerFormatForTeleprompter(explicitSelection: capturedSelectionRange)
                    },
                    onOpenSettings: nil
                )
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
            .onChange(of: hasLocalEdits) { _, edited in
                model.localFileSync.setDeferralReason(.expandedDraft, active: edited)
            }
            .fileImporter(
                isPresented: $isRelocatingLinkedFile,
                allowedContentTypes: LinkedScriptFileFormat.allowedContentTypes,
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    let targetID = model.selectedScriptID
                    Task { @MainActor in
                        do {
                            try await model.relocateLinkedFile(for: targetID, to: url)
                        } catch {
                            linkedFileErrorMessage = error.localizedDescription
                        }
                    }
                case .failure(let error):
                    linkedFileErrorMessage = error.localizedDescription
                }
            }
            .alert("Linked File Error", isPresented: Binding(
                get: { linkedFileErrorMessage != nil },
                set: { if !$0 { linkedFileErrorMessage = nil } }
            )) {
                Button("OK") { linkedFileErrorMessage = nil }
            } message: {
                Text(linkedFileErrorMessage ?? "")
            }
            .sheet(isPresented: $isShowingSnippetsSheet, onDismiss: {
                snippetDraftTrigger = nil
            }) {
                StudioSnippetsSheet(
                    model: model,
                    initialCreateTrigger: snippetDraftTrigger,
                    onInsertSnippet: { snippet in
                        appendSnippetToExpandedDraft(snippet)
                    }
                )
                .preferredColorScheme(model.appAppearance.colorScheme)
            }
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .task {
            scheduleSpeakabilityAnalysis(for: draft, immediate: true)
            await Task.yield()
            isEditorFocused = true
        }
        .onChange(of: draft, initial: true) { oldValue, text in
            if text != initialScriptSnapshot && oldValue != text {
                hasLocalEdits = true
            }
            inspectedDiagnostic = nil
            if formatUndoSummary != nil && text != lastFormattedDraft {
                dismissFormatUndoBanner()
            }
            languageSuggestions.schedule(
                text: text,
                currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier
            )
            scheduleSpeakabilityAnalysis(for: text, immediate: false)
        }
        .onChange(of: model.script) { _, updatedScript in
            if !hasLocalEdits {
                initialScriptSnapshot = updatedScript
                draft = updatedScript
            }
        }
        .onChange(of: model.effectiveSpeechLocaleIdentifier) { _, localeIdentifier in
            let preserved = model.consumePendingSuppressedLanguage(for: model.selectedScriptID)
            languageSuggestions.reset(
                text: draft,
                currentLocaleIdentifier: localeIdentifier,
                preserveIgnoredLanguage: preserved
            )
        }
        .onChange(of: model.speakabilityMaxWordsPerSentence) { _, _ in
            scheduleSpeakabilityAnalysis(for: draft, immediate: true)
        }
        .onChange(of: model.selectedScriptID) { _, newScriptID in
            guard newScriptID != editingScriptID else { return }
            // Remote sync or variant switch changed the open script: clear stale overlays & never overwrite new script (`#43`).
            editingScriptID = newScriptID
            hasLocalEdits = false
            initialScriptSnapshot = model.script
            draft = model.script
            inspectedDiagnostic = nil
            isShowingSpeakabilitySheet = false
            speakabilityFormatRequest = nil
            speakabilityFocusRequest = nil
            speakabilityUndoRequestID = nil
            editorHasSelection = false
            capturedSelectionRange = nil
            dismissFormatUndoBanner()
            scheduleSpeakabilityAnalysis(for: model.script, immediate: true)
        }
        .onDisappear {
            speakabilityAnalysisTask?.cancel()
            formatUndoTask?.cancel()
            commitDraft()
            model.localFileSync.setDeferralReason(.expandedDraft, active: false)
            model.localFileSync.setDeferralReason(.imeComposition, active: false)
        }
    }

    private func handleExpandedSlashKeyCommand(_ event: SlashCommandKeyEvent) -> Bool {
        guard let activeMatch = slashSession.activeMatch else { return false }
        let matches = model.filteredSnippets(query: activeMatch.query)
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
                slashSession.dismiss(suppressCurrentToken: false)
                return false
            }
            let idx = min(slashSession.selectedIndex, matches.count - 1)
            slashSession.requestInsertion(of: matches[idx], documentIdentity: editorDocumentIdentity)
            return true
        case .dismiss:
            slashSession.dismiss()
            return true
        }
    }

    private func appendSnippetToExpandedDraft(_ snippet: StudioSnippet) {
        guard !snippet.insertionText.isEmpty else { return }
        slashSession.dismiss(suppressCurrentToken: false)
        slashSession.pendingInsertCommand = SlashSnippetInsertCommand(
            documentIdentity: editorDocumentIdentity,
            snippet: snippet
        )
        hasLocalEdits = true
    }

    private func commitDraft() {
        guard model.selectedScriptID == editingScriptID else { return }
        guard ExpandedScriptEditorDraftPolicy.shouldCommitDraft(
            hasLocalEdits: hasLocalEdits,
            draft: draft,
            initialSnapshot: initialScriptSnapshot,
            currentModelScript: model.script
        ) else { return }
        model.script = draft
    }

    private func scheduleSpeakabilityAnalysis(for text: String, immediate: Bool) {
        speakabilityAnalysisTask?.cancel()
        speakabilityAnalysisTask = nil

        guard model.speakabilityLinterEnabled else {
            speakabilityReport = .empty()
            return
        }

        let configuration = model.speakabilityConfiguration
        if immediate || text.utf16.count < 1_500 {
            speakabilityReport = SpeakabilityAnalyzer.analyze(text, configuration: configuration)
            return
        }

        speakabilityAnalysisTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, model.speakabilityLinterEnabled, draft == text else { return }
            let activeConfig = model.speakabilityConfiguration
            let report = await Task.detached(priority: .userInitiated) {
                SpeakabilityAnalyzer.analyze(text, configuration: activeConfig)
            }.value
            guard !Task.isCancelled, model.speakabilityLinterEnabled, draft == text else { return }
            speakabilityReport = report
        }
    }

    private func triggerFormatForTeleprompter(explicitSelection: NSRange?) {
        guard canFormatDraft else { return }
        inspectedDiagnostic = nil
        speakabilityFormatRequest = SpeakabilityFormatCommand(
            configuration: model.speakabilityConfiguration,
            explicitSelectionUTF16Range: explicitSelection,
            documentIdentity: editorDocumentIdentity
        )
    }

    private func handleFormatCompleted(_ result: SpokenLineFormatResult, isSelection: Bool, canUndo: Bool) {
        let announcement = result.accessibilityAnnouncement(isSelection: isSelection, isMac: false)
        UIAccessibility.post(notification: .announcement, argument: announcement)

        let summary: String
        if result.wasSkippedDueToSizeLimit {
            summary = "Too large to format at once — select a section"
        } else if !result.didChange {
            summary = isSelection ? "Selection already formatted" : "Already formatted for teleprompter"
        } else {
            var details: [String] = []
            if result.sentencesSplit > 0 {
                details.append("\(result.sentencesSplit) \(result.sentencesSplit == 1 ? "line" : "lines") split")
            }
            if result.paragraphBreaksAdded > 0 {
                details.append("\(result.paragraphBreaksAdded) \(result.paragraphBreaksAdded == 1 ? "break" : "breaks")")
            }
            if result.pronunciationHintsAdded > 0 {
                details.append("\(result.pronunciationHintsAdded) \(result.pronunciationHintsAdded == 1 ? "hint" : "hints")")
            }
            summary = "Formatted · " + (details.isEmpty ? "spacing cleaned" : details.joined(separator: ", "))
        }

        formatUndoTask?.cancel()
        lastFormattedDraft = draft
        formatUndoCanUndo = result.didChange && canUndo
        formatUndoSummary = summary
        formatUndoTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(5_000))
            guard !Task.isCancelled else { return }
            formatUndoSummary = nil
            formatUndoCanUndo = false
            lastFormattedDraft = nil
            formatUndoTask = nil
        }
        scheduleSpeakabilityAnalysis(for: draft, immediate: true)
    }

    private func dismissFormatUndoBanner() {
        formatUndoTask?.cancel()
        formatUndoTask = nil
        formatUndoSummary = nil
        formatUndoCanUndo = false
        lastFormattedDraft = nil
    }

    private func useSuggestedLanguage() {
        let existingSibling = languageSuggestions.suggestion.flatMap {
            model.matchingSiblingVariant(for: $0.localeIdentifier)
        }
        guard let localeIdentifier = languageSuggestions.useSuggestedLocale() else { return }
        if let existingSibling {
            commitDraft()
            model.selectScript(existingSibling)
            let fullName = ScriptLanguageVariants.localizedDisplayName(
                for: existingSibling.localeIdentifier,
                fallbackLocale: model.speechLocaleIdentifier
            )
            UIAccessibility.post(
                notification: .announcement,
                argument: "Switched to \(fullName). Smart Follow set to \(fullName)."
            )
            return
        }
        let outcome = model.setActiveLocaleIdentifier(localeIdentifier)
        if case .conflictingSibling(let sibling) = outcome {
            commitDraft()
            model.selectScript(sibling)
            let fullName = ScriptLanguageVariants.localizedDisplayName(
                for: sibling.localeIdentifier,
                fallbackLocale: model.speechLocaleIdentifier
            )
            UIAccessibility.post(
                notification: .announcement,
                argument: "Switched to \(fullName). Smart Follow set to \(fullName)."
            )
        }
    }
}

private struct TableReadAwareIOSEditor: View {
    let tableRead: TableReadController
    let currentPageIndex: Int
    @Binding var text: String
    @Binding var isFocused: Bool
    let accessibilityLabel: String
    let accessibilityIdentifier: String
    let documentIdentity: String
    let speakabilityDiagnostics: [SpeakabilityDiagnostic]
    let speakabilitySourceUTF16Length: Int?
    let speakabilityHighlightsEnabled: Bool
    let formatRequest: SpeakabilityFormatCommand?
    let undoRequestID: UUID?
    let focusRequest: SpeakabilityFocusRequest?
    let onSelectionHasTextChanged: ((Bool, NSRange?) -> Void)?
    let onTapDiagnostic: ((SpeakabilityDiagnostic?) -> Void)?
    let onConsumeFormatRequest: ((UUID) -> Void)?
    let onFormatCompleted: ((SpokenLineFormatResult, Bool, Bool) -> Void)?
    let onConsumeUndoRequest: ((UUID) -> Void)?
    let onConsumeFocusRequest: ((UUID) -> Void)?
    let onAccessibilityFormat: (() -> Void)?
    let onAccessibilityInspect: (() -> Void)?
    let onMarkedTextStateChanged: ((Bool) -> Void)?
    let isSlashMenuOpen: Bool
    let slashInsertRequest: SlashSnippetInsertCommand?
    let onSlashMatchChanged: ((SlashCommandMatch?) -> Void)?
    let onSlashKeyCommand: ((SlashCommandKeyEvent) -> Bool)?
    let onConsumeSlashInsertRequest: ((UUID) -> Void)?
    let onAccessibilityInsertSnippet: (() -> Void)?
    let onCaretLocationChanged: ((Int) -> Void)?

    var body: some View {
        let highlight = tableRead.highlight
        let activeRange: NSRange? = (highlight.activePageIndex >= 0 && highlight.activePageIndex == currentPageIndex)
            ? highlight.activeHighlightRange
            : nil
        BracketHighlightingTextEditor(
            text: $text,
            isFocused: $isFocused,
            playbackHighlightRange: activeRange,
            accessibilityLabel: accessibilityLabel,
            accessibilityIdentifier: accessibilityIdentifier,
            documentIdentity: documentIdentity,
            speakabilityDiagnostics: speakabilityDiagnostics,
            speakabilitySourceUTF16Length: speakabilitySourceUTF16Length,
            speakabilityHighlightsEnabled: speakabilityHighlightsEnabled,
            formatRequest: formatRequest,
            undoRequestID: undoRequestID,
            focusRequest: focusRequest,
            onSelectionHasTextChanged: onSelectionHasTextChanged,
            onTapDiagnostic: onTapDiagnostic,
            onConsumeFormatRequest: onConsumeFormatRequest,
            onFormatCompleted: onFormatCompleted,
            onConsumeUndoRequest: onConsumeUndoRequest,
            onConsumeFocusRequest: onConsumeFocusRequest,
            onAccessibilityFormat: onAccessibilityFormat,
            onAccessibilityInspect: onAccessibilityInspect,
            onMarkedTextStateChanged: onMarkedTextStateChanged,
            isSlashMenuOpen: isSlashMenuOpen,
            slashInsertRequest: slashInsertRequest,
            onSlashMatchChanged: onSlashMatchChanged,
            onSlashKeyCommand: onSlashKeyCommand,
            onConsumeSlashInsertRequest: onConsumeSlashInsertRequest,
            onAccessibilityInsertSnippet: onAccessibilityInsertSnippet,
            onCaretLocationChanged: onCaretLocationChanged
        )
    }
}

private struct AppBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        DantePalette(colorScheme: colorScheme).canvasBackground
    }
}

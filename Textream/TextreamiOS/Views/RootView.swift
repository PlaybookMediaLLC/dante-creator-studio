import Foundation
import SwiftUI
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Bindable var model: AppModel
    @State private var floatingActionOverlayHeight = RootFloatingActionLayout.fallbackOverlayHeight
    @State private var isShowingExpandedScriptEditor = false
    @State private var isInlineScriptEditorFocused = false
    @State private var isDroppingDocument = false
    @State private var dropImportError: String? = nil
    @State private var openStudioRemoteAfterSheetDismiss = false
    @State private var openRambleAfterQuickComposerDismiss = false
    @State private var pendingRamblePresetID: CreatorPresetID?
    @State private var pendingRambleInitialText = ""
    @State private var startSessionAfterRambleDismiss = false
    @State private var languageSuggestions = SpeechLanguageSuggestionCoordinator()
    @State private var foldLayout: PromptFoldLayout?
    @State private var tableRead = TableReadController()
    @State private var pronunciationDictionary = PronunciationDictionaryPersistence().load()

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    var body: some View {
        GeometryReader { geometry in
            ZStack {
                AppBackground()
                    .ignoresSafeArea()

                if let foldLayout {
                    foldedLayout(foldLayout)
                } else if geometry.size.width > 700 || geometry.size.width > geometry.size.height * 1.35 {
                    VStack(spacing: 16) {
                        header

                        HStack(spacing: 16) {
                            editorPanel
                            landscapeSetupColumn
                                .frame(width: min(390, geometry.size.width * 0.42))
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.vertical, 14)
                } else {
                    ZStack(alignment: .bottom) {
                        ScrollView {
                            VStack(spacing: 16) {
                                header

                                editorPanel
                                    .frame(height: max(280, min(380, geometry.size.height * 0.42)))

                                setupPanel
                            }
                            .padding(.horizontal, 18)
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
                            horizontalPadding: 18,
                            bottomPadding: RootFloatingActionLayout.portraitBottomPadding
                        )
                    }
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
        .accessibilityAction(.magicTap) {
            toggleIOSTableRead()
        }
        .sheet(isPresented: $model.isShowingSettings, onDismiss: {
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
            }
        }) {
            ScriptLibrarySheet(model: model, onOpenStudioRemote: {
                openStudioRemoteAfterSheetDismiss = true
            })
        }
        .sheet(isPresented: $model.isShowingQuickComposer, onDismiss: {
            if openRambleAfterQuickComposerDismiss {
                openRambleAfterQuickComposerDismiss = false
                openRambleSheet(
                    presetID: pendingRamblePresetID,
                    initialText: pendingRambleInitialText
                )
            }
        }) {
            QuickComposerSheet(model: model, onOpenRamble: { presetID, initialText in
                pendingRamblePresetID = presetID
                pendingRambleInitialText = initialText
                openRambleAfterQuickComposerDismiss = true
            })
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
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
        .sheet(isPresented: $model.isShowingRehearsalStudio) {
            RehearsalStudioView(
                scriptID: model.selectedScriptID,
                scriptTitle: model.activeScript?.displayTitle ?? "Current Script",
                pages: model.activePages,
                targetWPM: model.activeTargetWPM,
                dictionary: pronunciationDictionary,
                onAddPronunciationAlias: { entry in
                    var updated = pronunciationDictionary
                    updated.upsert(entry, mergeAliasesOnly: true)
                    pronunciationDictionary = updated
                    PronunciationDictionaryPersistence().save(updated)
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
                dictionary: $pronunciationDictionary,
                onSave: { updated in
                    PronunciationDictionaryPersistence().save(updated)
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
                dictionary: pronunciationDictionary,
                speakerAssignments: model.activeScript?.speakerVoiceAssignments,
                installedModelRevision: "kokoro-v3",
                onExportCompleted: nil
            )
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
                },
                onCaptureSettingsChanged: { rigSettings in
                    model.applyCaptureRigSettings(rigSettings)
                },
                onPagesDidUpdate: { pages, scriptID in
                    model.updatePages(pages, forScriptID: scriptID)
                    tableRead.markTimelineStaleIfSourceChanged(pages: model.activePages)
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
        .onChange(of: model.script) { _, script in
            tableRead.markTimelineStaleIfSourceChanged(pages: model.activePages)
            languageSuggestions.schedule(
                text: script,
                currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier
            )
        }
        .onChange(of: tableRead.activePageIndex) { _, pageIndex in
            guard tableRead.isPlaying, pageIndex != model.currentPageIndex else { return }
            model.selectPage(at: pageIndex)
        }
        .onChange(of: model.effectiveSpeechLocaleIdentifier) { _, localeIdentifier in
            guard !isShowingExpandedScriptEditor else { return }
            languageSuggestions.reset(
                text: model.script,
                currentLocaleIdentifier: localeIdentifier
            )
        }
        .onAppear {
            let isRunningTests = ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
            if !isRunningTests && !model.hasCompletedOnboarding {
                model.isShowingOnboarding = true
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
                        themeToggleButton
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
                    themeToggleButton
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
        .accessibilityLabel("Mac Studio Remote")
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
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("settingsButton")
    }

    private var editorPanel: some View {
        let metrics = model.scriptMetrics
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
                                .foregroundStyle(fits ? palette.statusSuccess : palette.statusWarning)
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
                        .frame(width: 40, height: 40)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Edit script full screen")
                .accessibilityIdentifier("expandScriptEditorButton")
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
                                .padding(.horizontal, 8)
                                .padding(.vertical, 4)
                                .background(
                                    isCurrent ? palette.activeTabBackground : palette.canvasBackground,
                                    in: Capsule()
                                )
                                .overlay(
                                    Capsule()
                                        .strokeBorder(isCurrent ? palette.accent.opacity(0.6) : palette.borderSubtle, lineWidth: 1)
                                )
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
                LanguageSuggestionBanner(
                    suggestion: suggestion,
                    currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier,
                    onUse: useSuggestedLanguage,
                    onDismiss: { languageSuggestions.dismiss(suggestion) }
                )
                .transition(.move(edge: .top).combined(with: .opacity))
            }

            BracketHighlightingTextEditor(
                text: $model.script,
                isFocused: $isInlineScriptEditorFocused,
                playbackHighlightRange: tableRead.activePageIndex == model.currentPageIndex ? tableRead.activeHighlightRange : nil,
                accessibilityLabel: "Script",
                accessibilityIdentifier: "scriptEditor"
            )
            .padding(2)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            HStack(spacing: 8) {
                Button {
                    toggleIOSTableRead()
                } label: {
                    Label(tableRead.isPlaying ? "Stop Read" : "Table Read", systemImage: tableRead.isPlaying ? "stop.fill" : "speaker.wave.2")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(minHeight: 44)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canStart)

                Button {
                    tableRead.stop()
                    model.isShowingRehearsalStudio = true
                } label: {
                    Label("Rehearse", systemImage: "waveform.and.mic")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)

                Button {
                    tableRead.stop()
                    model.isShowingVoiceoverStudio = true
                } label: {
                    Label("Voiceover", systemImage: "waveform.badge.plus")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!model.canStart)

                Button {
                    model.isShowingPronunciationEditor = true
                } label: {
                    Image(systemName: "character.phonetic")
                        .font(.caption.weight(.semibold))
                        .frame(minWidth: 44, minHeight: 44)
                        .background(palette.surfaceHover, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Pronunciations and Speakability")

                Spacer()
            }

            HStack(spacing: 8) {
                Text("Use [cues], **bold**, and # chapters. Cues and chapter headers are skipped while following your voice.")
                    .font(.caption2)
                    .foregroundStyle(palette.textTertiary)
                    .fixedSize(horizontal: false, vertical: true)

                Spacer(minLength: 4)

                Button {
                    openRambleSheet(presetID: model.activePreset?.id, initialText: "")
                } label: {
                    HStack(spacing: 5) {
                        Image(systemName: "waveform.and.mic")
                            .font(.caption.weight(.semibold))
                        Text("Ramble")
                            .font(.caption.weight(.semibold))
                    }
                    .foregroundStyle(palette.accentText)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(palette.accentSubtle, in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(palette.accent.opacity(0.45), lineWidth: 1)
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Record voice ramble into teleprompter script")
                .accessibilityIdentifier("rootRambleButton")
            }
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

    private func toggleIOSTableRead() {
        if tableRead.isPlaying || tableRead.isSynthesizing {
            tableRead.stop()
        } else {
            tableRead.localeIdentifier = model.effectiveSpeechLocaleIdentifier
            tableRead.startTableRead(
                scriptID: model.selectedScriptID,
                pages: model.activePages,
                dictionary: pronunciationDictionary
            )
        }
    }

    private func openRambleSheet(presetID: CreatorPresetID?, initialText: String) {
        guard !model.isShowingSession else { return }
        tableRead.stop()
        isInlineScriptEditorFocused = false
        pendingRamblePresetID = presetID
        pendingRambleInitialText = initialText
        model.isShowingRambleSheet = true
    }

    private func useSuggestedLanguage() {
        guard let localeIdentifier = languageSuggestions.useSuggestedLocale() else { return }
        model.setActiveLocaleIdentifier(localeIdentifier)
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
                                    .foregroundStyle(isSelected ? palette.accent : palette.textSecondary)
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

            if model.sessionMode == .record {
                VStack(alignment: .leading, spacing: 4) {
                    Toggle(isOn: $model.multiTakeEnabled) {
                        Label("Multi-Take Scene Assembly", systemImage: "film.stack")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(palette.textPrimary)
                    }
                    .tint(palette.accent)
                    .accessibilityIdentifier("rootMultiTakeToggle")

                    if model.multiTakeEnabled {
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

            landscapeSetupColumn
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
            if tableRead.isPlaying || tableRead.isSynthesizing {
                tableRead.handoffToTeleprompter {
                    model.startSession()
                }
            } else {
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

private struct ExpandedScriptEditor: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Bindable var model: AppModel
    let languageSuggestions: SpeechLanguageSuggestionCoordinator
    @State private var draft: String
    @State private var initialScriptSnapshot: String
    @State private var hasLocalEdits = false
    @State private var isEditorFocused = false

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    init(model: AppModel, languageSuggestions: SpeechLanguageSuggestionCoordinator) {
        self.model = model
        self.languageSuggestions = languageSuggestions
        _draft = State(initialValue: model.script)
        _initialScriptSnapshot = State(initialValue: model.script)
    }

    var body: some View {
        let metrics = ScriptMetrics.measure(text: draft, wordsPerMinute: model.activeTargetWPM)
        NavigationStack {
            VStack(spacing: 8) {
                HStack {
                    Text(metrics.summaryLabel)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(palette.textSecondary)
                    Spacer()
                    Text("\(model.activeTargetWPM) WPM")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(palette.textTertiary)
                }
                .padding(.horizontal, 16)
                .padding(.top, 6)

                Rectangle()
                    .fill(palette.borderSubtle)
                    .frame(height: 1)

                if let suggestion = languageSuggestions.suggestion {
                    LanguageSuggestionBanner(
                        suggestion: suggestion,
                        currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier,
                        onUse: useSuggestedLanguage,
                        onDismiss: { languageSuggestions.dismiss(suggestion) }
                    )
                    .padding(.horizontal, 12)
                    .transition(.move(edge: .top).combined(with: .opacity))
                }

                BracketHighlightingTextEditor(
                    text: $draft,
                    isFocused: $isEditorFocused,
                    accessibilityLabel: "Script",
                    accessibilityIdentifier: "expandedScriptEditor"
                )
                .scrollDismissesKeyboard(.interactively)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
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
                    Spacer()
                    Button("Done") { isEditorFocused = false }
                }
            }
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .task {
            await Task.yield()
            isEditorFocused = true
        }
        .onChange(of: draft, initial: true) { oldValue, text in
            if text != initialScriptSnapshot && oldValue != text {
                hasLocalEdits = true
            }
            languageSuggestions.schedule(
                text: text,
                currentLocaleIdentifier: model.effectiveSpeechLocaleIdentifier
            )
        }
        .onChange(of: model.script) { _, updatedScript in
            if !hasLocalEdits {
                initialScriptSnapshot = updatedScript
                draft = updatedScript
            }
        }
        .onChange(of: model.effectiveSpeechLocaleIdentifier) { _, localeIdentifier in
            languageSuggestions.reset(
                text: draft,
                currentLocaleIdentifier: localeIdentifier
            )
        }
        .onDisappear { commitDraft() }
    }

    private func commitDraft() {
        guard hasLocalEdits, model.script != draft else { return }
        model.script = draft
    }

    private func useSuggestedLanguage() {
        guard let localeIdentifier = languageSuggestions.useSuggestedLocale() else { return }
        model.setActiveLocaleIdentifier(localeIdentifier)
    }
}

private struct AppBackground: View {
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        DantePalette(colorScheme: colorScheme).canvasBackground
    }
}

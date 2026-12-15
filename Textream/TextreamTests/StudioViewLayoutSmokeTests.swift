//
//  StudioViewLayoutSmokeTests.swift
//  TextreamTests
//
//  Always-on macOS smoke tests (`#146` Phase 3 / `TEST-4`, `COR-9`, `FAIL-6`, `UX-1`)
//  verifying `StudioWorkspaceCoordinator`, sub-coordinators, modal/popover mutual exclusion,
//  responsive breakpoint behavior, and clean SwiftUI rendering of new Studio components.
//

import AppKit
import DanteSynthesisKit
import SwiftUI
import XCTest
@testable import Textream

private nonisolated struct StudioTestHangingFetcher: WebArticleFetching, Sendable {
    nonisolated func fetch(urlString: String) async throws -> FetchedWebDocument {
        try await Task.sleep(nanoseconds: 5_000_000_000)
        throw CancellationError()
    }
}

private nonisolated struct StudioTestInstantHTMLFetcher: WebArticleFetching, Sendable {
    let html: String

    nonisolated func fetch(urlString: String) async throws -> FetchedWebDocument {
        guard let url = URL(string: urlString) ?? URL(string: "https://example.com/post") else {
            throw URLImportError.invalidURL("Invalid test URL")
        }
        return FetchedWebDocument(
            finalURL: url,
            displayHost: url.host ?? "example.com",
            contentKind: .html,
            text: html
        )
    }
}

@MainActor
final class StudioViewLayoutSmokeTests: XCTestCase {

    func testStageTransitionBlocksLeavingFilmWhilePrompterActiveAndPersistsLastStage() {
        let suiteName = "dante.test.coordinator.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let coordinator = StudioWorkspaceCoordinator(
            initialStage: .write,
            attachesToSharedServices: true,
            defaults: defaults
        )
        XCTAssertEqual(coordinator.activeStage, .write)

        // Transition to Film persists lastActiveStage
        let toFilm = coordinator.transition(to: .film, isPrompterActive: false)
        XCTAssertEqual(toFilm, .transitioned(.film))
        XCTAssertEqual(
            defaults.string(forKey: StudioFeatureFlags.lastActiveStageDefaultsKey),
            StudioStage.film.rawValue
        )

        // Leaving Film while prompter is live is blocked (`FAIL-6`)
        let blocked = coordinator.transition(to: .write, isPrompterActive: true)
        XCTAssertEqual(blocked, .blocked(reason: "Stop Prompter to edit or rehearse."))
        XCTAssertEqual(coordinator.activeStage, .film)
        XCTAssertNotNil(coordinator.stageBlockedNotice)

        // Once stopped, transition succeeds
        let toReview = coordinator.transition(to: .review, isPrompterActive: false)
        XCTAssertEqual(toReview, .transitioned(.review))
        XCTAssertNil(coordinator.stageBlockedNotice)

        // New session with playable content restores lastActiveStage; empty script opens in Write (`UX-2`)
        let returning = StudioWorkspaceCoordinator(
            hasPlayableContent: true,
            attachesToSharedServices: false,
            defaults: defaults
        )
        XCTAssertEqual(returning.activeStage, .review)

        let emptySession = StudioWorkspaceCoordinator(
            hasPlayableContent: false,
            attachesToSharedServices: false,
            defaults: defaults
        )
        XCTAssertEqual(emptySession.activeStage, .write)
    }

    func testModalPresentationDismissesActivePopoverAndResponsiveInspectorCollapsesSidebar() {
        let coordinator = StudioWorkspaceCoordinator(
            initialStage: .write,
            isSidebarVisible: true,
            isInspectorVisible: false,
            attachesToSharedServices: false
        )
        coordinator.togglePopover(.quickComposer)
        XCTAssertEqual(coordinator.activePopover, .quickComposer)

        coordinator.presentModal(.onboarding)
        XCTAssertEqual(coordinator.activeModal, .onboarding)
        XCTAssertNil(coordinator.activePopover, "Presenting a modal must auto-dismiss any active popover (D14)")

        // Compact width (<1040pt) auto-collapses sidebar when opening inspector (`UX-1`)
        coordinator.toggleInspector(windowWidth: 900)
        XCTAssertTrue(coordinator.isInspectorVisible)
        XCTAssertFalse(coordinator.isSidebarVisible)

        coordinator.toggleSidebar(windowWidth: 900)
        XCTAssertTrue(coordinator.isSidebarVisible)
        XCTAssertFalse(coordinator.isInspectorVisible)

        // Wide width (>=1040pt) allows both panes simultaneously
        coordinator.toggleInspector(windowWidth: 1280)
        XCTAssertTrue(coordinator.isSidebarVisible)
        XCTAssertTrue(coordinator.isInspectorVisible)
    }

    func testSubCoordinatorsEnforceExternalDocumentIsolationAndPlainEnglishSpeakability() {
        let editorCoordinator = StudioEditorSessionCoordinator()
        XCTAssertTrue(editorCoordinator.canMutateLibraryScript(for: .library(UUID())))
        XCTAssertFalse(editorCoordinator.canMutateLibraryScript(for: .externalFile(URL(fileURLWithPath: "/tmp/demo.dante"))))

        let analysis = StudioTextAnalysisCoordinator()
        analysis.refreshIfNeeded(for: "Hello friends. Welcome back to the studio today.", localeIdentifier: "en-US")
        XCTAssertEqual(analysis.hardLineCount, 0)
        XCTAssertEqual(analysis.plainEnglishSummary, "Reads smoothly aloud")
    }

    func testStudioViewsLayoutCleanlyAtCompactAndWideSizes() {
        let palette = DantePalette(colorScheme: .dark)
        let banner310 = PrompterErrorBannerView(
            headline: "Voice follow paused",
            message: "Microphone access is denied. Open System Settings or switch to Classic Auto-Scroll.",
            showOpenSettings: true,
            availableWidth: 310,
            palette: palette,
            onOpenSettings: {},
            onContinueInClassic: {}
        )
        assertViewLaysOut(banner310, size: NSSize(width: 310, height: 150))

        let banner440 = PrompterErrorBannerView(
            headline: "Voice follow paused",
            message: "Speech recognition unavailable.",
            showOpenSettings: false,
            availableWidth: 440,
            palette: palette,
            onOpenSettings: {},
            onContinueInClassic: {}
        )
        assertViewLaysOut(banner440, size: NSSize(width: 440, height: 140))

        let pill = DictationWaveformPill(
            dictation: DictationManager(),
            palette: palette,
            onStop: {}
        )
        assertViewLaysOut(pill, size: NSSize(width: 200, height: 32))
    }

    func testPackagingViewsLayoutCleanlyAtCompactAndWideSizes() {
        let thumbStore = ScriptThumbnailStore(
            directoryURL: FileManager.default.temporaryDirectory
                .appendingPathComponent("dante-layout-smoke-\(UUID().uuidString)", isDirectory: true)
        )
        let tenTitles = (1...10).map { idx in
            idx == 1
                ? String(repeating: "YouTube Title Over Seventy Chars ", count: 3)
                : (idx == 2 ? "عنوان عربي للفيديو التجريبي" : "Working Title Variant \(idx)")
        }
        let packaging = ScriptPackaging(
            workingTitles: tenTitles,
            selectedWorkingTitleIndex: 0,
            viewerPromise: "Pay off the thumbnail curiosity gap within the first 15 seconds."
        )
        let snapshot = PackagingReferenceSnapshot(packaging: packaging)

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let palette = DantePalette(colorScheme: scheme)

            // Collapsed drafting ribbon at compact (520pt) and wide (820pt)
            let collapsed = PackagingHeaderView(
                scriptID: UUID(),
                packaging: packaging,
                thumbnailStore: thumbStore,
                hydrationRevision: 0,
                isDisabled: false,
                isCompactHeight: true,
                palette: palette,
                reduceMotion: true,
                isExpanded: .constant(false),
                onCommitPackaging: { _, _, _ in },
                onPromoteTitle: { _ in },
                onAttachThumbnailURL: { _ in },
                onAttachThumbnailData: { _ in },
                onRemoveThumbnail: {},
                onRequestHydrateThumbnail: { _ in }
            )
            assertViewLaysOut(collapsed, size: NSSize(width: 520, height: 48))

            // Expanded card with 10 titles + >70 warning + RTL at compact (<= 160pt) and wide (<= 190pt)
            let expandedCompact = PackagingHeaderView(
                scriptID: UUID(),
                packaging: packaging,
                thumbnailStore: thumbStore,
                hydrationRevision: 0,
                isDisabled: false,
                isCompactHeight: true,
                palette: palette,
                reduceMotion: true,
                isExpanded: .constant(true),
                onCommitPackaging: { _, _, _ in },
                onPromoteTitle: { _ in },
                onAttachThumbnailURL: { _ in },
                onAttachThumbnailData: { _ in },
                onRemoveThumbnail: {},
                onRequestHydrateThumbnail: { _ in }
            )
            assertViewLaysOut(expandedCompact, size: NSSize(width: 520, height: 170))

            let expandedWide = PackagingHeaderView(
                scriptID: UUID(),
                packaging: packaging,
                thumbnailStore: thumbStore,
                hydrationRevision: 0,
                isDisabled: false,
                isCompactHeight: false,
                palette: palette,
                reduceMotion: true,
                isExpanded: .constant(true),
                onCommitPackaging: { _, _, _ in },
                onPromoteTitle: { _ in },
                onAttachThumbnailURL: { _ in },
                onAttachThumbnailData: { _ in },
                onRemoveThumbnail: {},
                onRequestHydrateThumbnail: { _ in }
            )
            assertViewLaysOut(expandedWide, size: NSSize(width: 820, height: 200))

            // Pre-shoot review banner (Rehearse / Film) & Inspector card & Lightbox
            let preShoot = PackagingReferenceBanner(
                snapshot: snapshot,
                style: .preShootCard,
                thumbnailStore: thumbStore,
                palette: palette,
                onAction: {}
            )
            assertViewLaysOut(preShoot, size: NSSize(width: 640, height: 84))

            let inspectorCard = PackagingInspectorCard(
                snapshot: snapshot,
                thumbnailStore: thumbStore,
                palette: palette,
                onEditPackaging: {}
            )
            assertViewLaysOut(inspectorCard, size: NSSize(width: 240, height: 260))

            let lightbox = PackagingThumbnailLightboxView(
                snapshot: snapshot,
                thumbnailStore: thumbStore,
                palette: palette,
                onClose: {}
            )
            assertViewLaysOut(lightbox, size: NSSize(width: 640, height: 400))
        }
    }

    func testURLImportModalDismissesPopoverAndSheetPhasesLayoutCleanly() async throws {
        // 1. StudioModal.importFromURL dismisses active popover (`UX-2`)
        let coordinator = StudioWorkspaceCoordinator(
            initialStage: .write,
            attachesToSharedServices: false
        )
        coordinator.togglePopover(.quickComposer)
        XCTAssertEqual(coordinator.activePopover, .quickComposer)
        coordinator.presentModal(.importFromURL)
        XCTAssertEqual(coordinator.activeModal, .importFromURL)
        XCTAssertNil(coordinator.activePopover)

        let sampleFolders = [DanteFolder(name: "Newsletters"), DanteFolder(name: "Weekly Videos")]
        let sizes = [NSSize(width: 560, height: 480), NSSize(width: 720, height: 640)]
        let schemes: [ColorScheme] = [.dark, .light]

        // 2. Idle & Error phases layout cleanly in Dark & Light at min and wide sizes
        let idleVM = URLScriptImportViewModel()
        let errorVM = URLScriptImportViewModel(initialURLString: "http://example.com/post")
        errorVM.handleInitialURLOnAppear()

        // 3. Fetching phase (cancelled right after layout)
        let fetchingVM = URLScriptImportViewModel(initialURLString: "https://example.com/live", fetcher: StudioTestHangingFetcher())
        fetchingVM.fetch()
        defer { fetchingVM.cancelFetch() }

        // 4. Preview LTR & RTL phases
        let ltrHTML = """
        <html lang="en"><head><title>Studio Script Guide</title></head><body><article>
          <h1>Studio Script Guide</h1>
          <h2>Opening Hook</h2>
          <p>Start with one clear promise so viewers immediately understand why this video matters to their workflow.</p>
          <h2>Main Takeaway</h2>
          <p>Keep sentences conversational and punchy so Smart Follow tracks your natural voice smoothly.</p>
        </article></body></html>
        """
        let ltrVM = URLScriptImportViewModel(initialURLString: "https://example.com/ltr", fetcher: StudioTestInstantHTMLFetcher(html: ltrHTML))
        ltrVM.fetch()
        for _ in 0..<100 where ltrVM.previewResult == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(ltrVM.previewResult)

        let rtlHTML = """
        <html lang="ar" dir="rtl"><head><title>دليل الاستوديو</title></head><body><article>
          <h1>دليل الاستوديو</h1>
          <p>ابدأ كل مقطع بجملة واضحة ومباشرة تجذب انتباه المشاهد خلال الثواني الأولى وتشرح الفكرة ببساطة.</p>
        </article></body></html>
        """
        let rtlVM = URLScriptImportViewModel(initialURLString: "https://example.com/rtl", fetcher: StudioTestInstantHTMLFetcher(html: rtlHTML))
        rtlVM.fetch()
        for _ in 0..<100 where rtlVM.previewResult == nil {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertNotNil(rtlVM.previewResult)

        for vm in [idleVM, errorVM, fetchingVM, ltrVM, rtlVM] {
            for scheme in schemes {
                for size in sizes {
                    let sheet = URLImportSheetView(
                        viewModel: vm,
                        folders: sampleFolders,
                        currentDisplayMode: .teleprompter,
                        onCancel: {},
                        onPasteManually: {},
                        onCommitImport: { _, _, _ in true }
                    ).preferredColorScheme(scheme)
                    assertViewLaysOut(sheet, size: size)
                }
            }
        }

        // 5. QuickComposerOverlay with folders & URL import menu lays out cleanly at compact width
        let quickComposer = QuickComposerOverlay(
            settings: NotchSettings.shared,
            scripts: [],
            folders: sampleFolders,
            initialFolderID: sampleFolders[0].id,
            onCreateScript: { _, _, _, _, _ in },
            onSelectScript: { _ in },
            onImportFile: {},
            onOpenRamble: { _ in },
            onDismiss: {},
            onImportFromURL: { _, _ in }
        )
        assertViewLaysOut(quickComposer, size: NSSize(width: 840, height: 540))
    }

    func testTableReadTransportBarAndStudioPanelLayoutCleanlyAt556ptAnd840pt() {
        let controller = TableReadController(
            routingCoordinator: AudioRoutingCoordinator(),
            arbiter: SpeechResourceArbiter()
        )
        let compactDock = TableReadTransportBar(
            tableRead: controller,
            style: .compact,
            localeIdentifier: "en-US",
            preferredProvider: .constant("automatic"),
            selectedKokoroVoiceID: .constant("af_heart"),
            selectedAppleVoiceID: .constant(""),
            onStartRequested: {},
            onRereadFromHere: {}
        )
        assertViewLaysOut(compactDock, size: NSSize(width: 556, height: 44))
        assertViewLaysOut(compactDock, size: NSSize(width: 840, height: 44))

        let studioPanel = TableReadStudioPanel(
            tableRead: controller,
            pages: ["# Intro\n\nWelcome **creators** [pause 2s] to Dante for Creators."],
            activeHook: "Stop guessing your pacing.",
            localeIdentifier: "en-US",
            canStart: true,
            primaryButtonAccessibilityID: "macRehearseTableReadButton",
            preferredProvider: .constant("automatic"),
            selectedKokoroVoiceID: .constant("af_heart"),
            selectedAppleVoiceID: .constant(""),
            onStartRequested: {},
            onRereadFromHere: {},
            onEditInWrite: { _, _ in }
        )
        assertViewLaysOut(studioPanel, size: NSSize(width: 556, height: 420))
        assertViewLaysOut(studioPanel, size: NSSize(width: 840, height: 420))
    }

    func testCameraFramingPreviewViewsAndMinimumWidthOverlaysLayoutCleanly() {
        let suiteName = "dante.test.camera.smoke.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let sharedSettings = NotchSettings.shared
        let savedNotchWidth = sharedSettings.notchWidth
        let savedShowPacingCoach = sharedSettings.showPacingCoach
        defer {
            sharedSettings.notchWidth = savedNotchWidth
            sharedSettings.showPacingCoach = savedShowPacingCoach
        }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        let coordinator = MacCameraSessionCoordinator()

        // Compact & expanded drawer in dark and light appearances
        for preset in CameraPreviewSizePreset.allCases {
            settings.framingPreviewSizePreset = preset
            for usesDark in [true, false] {
                let drawer = MacCameraPreviewDrawerView(
                    coordinator: coordinator,
                    settings: settings,
                    usesDarkSurfaceOnly: usesDark,
                    usesGlassSurface: false,
                    onClose: {}
                )
                assertViewLaysOut(drawer, size: preset.panelSize)
            }
        }

        // Film stage preflight framing card (collapsed at 680pt + expanded at narrow 480pt studio width)
        let darkPalette = DantePalette(colorScheme: .dark)
        let collapsedFilmCard = FilmStageFramingPreflightCard(
            settings: settings,
            coordinator: coordinator,
            isPrompterActive: false,
            palette: darkPalette
        )
        assertViewLaysOut(collapsedFilmCard, size: NSSize(width: 680, height: 140))

        // Under XCTest headless guard, `start(owner: .filmPreflight)` transitions cleanly to `.permissionDenied`
        // without hardware/TCC prompts, exercising the expanded narrow-width card layout.
        coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
        let expandedNarrowFilmCard = FilmStageFramingPreflightCard(
            settings: settings,
            coordinator: coordinator,
            isPrompterActive: false,
            palette: darkPalette
        )
        assertViewLaysOut(expandedNarrowFilmCard, size: NSSize(width: 480, height: 240))
        coordinator.stopAll(reason: .userToggledOff)

        // Follow-Cursor 3-button StopButtonView at 118x36
        let stopContent = OverlayContent()
        stopContent.isCameraPreviewVisible = true
        let stopPill = StopButtonView(
            content: stopContent,
            takeSession: TakeSessionController(),
            onToggleCameraPreview: {},
            onEditInline: {},
            onStop: {}
        )
        assertViewLaysOut(stopPill, size: NSSize(width: 118, height: 36))

        // Worst-case 7-button NotchOverlayView at minimum notch width (310pt) and medium width (380pt with Pacing Coach)
        let notchContent = OverlayContent()
        notchContent.applyScriptText("Welcome back to the studio. Let's check framing before we roll.", hasNextPage: true)
        notchContent.pageCount = 3
        notchContent.isClassicPaused = true
        notchContent.isCameraPreviewVisible = true
        let recognizer = SpeechRecognizer()
        let tracker = NotchFrameTracker()

        sharedSettings.showPacingCoach = true
        for width in [CGFloat(310), CGFloat(380)] {
            sharedSettings.notchWidth = width
            let notch = NotchOverlayView(
                content: notchContent,
                speechRecognizer: recognizer,
                menuBarHeight: 37,
                frameTracker: tracker,
                startExpanded: true,
                onRequestInlineEdit: {},
                onToggleCameraPreview: {}
            )
            assertViewLaysOut(notch, size: NSSize(width: width, height: 150))
        }

        // Worst-case 7-button FloatingOverlayView at minimum floating panel width (280pt) and medium width (380pt)
        for width in [CGFloat(280), CGFloat(380)] {
            sharedSettings.notchWidth = width
            let floating = FloatingOverlayView(
                content: notchContent,
                speechRecognizer: recognizer,
                baseHeight: 150,
                startExpanded: true,
                onRequestInlineEdit: {},
                onToggleCameraPreview: {}
            )
            assertViewLaysOut(floating, size: NSSize(width: width, height: 150))
        }
    }

    func testFilmStageWithPackagingAndFramingPreflightLayoutsCleanly() {
        let suiteName = "dante.test.film.packaging.framing.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-film-smoke-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        let coordinator = MacCameraSessionCoordinator()
        let audioMeter = MacAudioMeterMonitor()
        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir)
        let packaging = ScriptPackaging(
            workingTitles: ["I Tested Every Framing Layout in Dante Studio"],
            selectedWorkingTitleIndex: 0,
            viewerPromise: "Verify packaging click promise and camera framing coexist cleanly before rolling."
        )
        let snapshot = PackagingReferenceSnapshot(packaging: packaging)
        let metrics = ScriptMetrics.measure(
            text: "Welcome back to the studio. Let's verify both packaging and framing.",
            wordsPerMinute: 150
        )

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let palette = DantePalette(colorScheme: scheme)
            for size in [NSSize(width: 520, height: 600), NSSize(width: 900, height: 760)] {
                let collapsedStage = StudioFilmStageView(
                    scriptTitle: "Studio Framing Test",
                    metrics: metrics,
                    pageCount: 2,
                    settings: settings,
                    audioMeter: audioMeter,
                    cameraCoordinator: coordinator,
                    isPrompterActive: false,
                    isRecordingDictation: false,
                    hasPlayableContent: true,
                    isOBSTwoWayArmed: false,
                    isOBSConnected: false,
                    browserViewerCount: 0,
                    directorClientCount: 0,
                    showOnScreenShareThisTakeOnly: .constant(false),
                    startHelpText: "Start Prompter",
                    palette: palette,
                    onStartOrStopPrompter: {},
                    onOpenSettingsTab: { _ in },
                    onBackToWrite: {},
                    packagingSnapshot: snapshot,
                    thumbnailStore: thumbStore,
                    thumbnailHydrationRevision: 0,
                    onEditPackaging: {},
                    onRequestHydrateThumbnail: { _ in }
                )
                assertViewLaysOut(collapsedStage, size: size)
            }

            // Exercise expanded framing card (headless `.permissionDenied` path) + dictation-disabled banner
            coordinator.start(owner: .filmPreflight, preferredCameraUID: "")
            let expandedStage = StudioFilmStageView(
                scriptTitle: "Studio Framing Test",
                metrics: metrics,
                pageCount: 2,
                settings: settings,
                audioMeter: audioMeter,
                cameraCoordinator: coordinator,
                isPrompterActive: false,
                isRecordingDictation: true,
                hasPlayableContent: true,
                isOBSTwoWayArmed: false,
                isOBSConnected: false,
                browserViewerCount: 1,
                directorClientCount: 0,
                showOnScreenShareThisTakeOnly: .constant(false),
                startHelpText: "Stop dictation to start prompter",
                palette: palette,
                onStartOrStopPrompter: {},
                onOpenSettingsTab: { _ in },
                onBackToWrite: {},
                packagingSnapshot: snapshot,
                thumbnailStore: thumbStore,
                thumbnailHydrationRevision: 0,
                onEditPackaging: {},
                onRequestHydrateThumbnail: { _ in }
            )
            assertViewLaysOut(expandedStage, size: NSSize(width: 520, height: 640))
            coordinator.stopAll(reason: .userToggledOff)
        }
    }

    func testRehearseStageWithPackagingAndTableReadLayoutsCleanly() {
        let suiteName = "dante.test.rehearse.packaging.tableread.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-rehearse-smoke-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        let tableRead = TableReadController(
            routingCoordinator: AudioRoutingCoordinator(),
            arbiter: SpeechResourceArbiter()
        )
        let thumbStore = ScriptThumbnailStore(directoryURL: tempDir)
        let packaging = ScriptPackaging(
            workingTitles: ["Audio Table-Read Meets Packaging Click Promise"],
            selectedWorkingTitleIndex: 0,
            viewerPromise: "Ensure the first 15 seconds sound natural aloud and pay off the title."
        )
        let snapshot = PackagingReferenceSnapshot(packaging: packaging)

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            let palette = DantePalette(colorScheme: scheme)
            for size in [NSSize(width: 556, height: 620), NSSize(width: 900, height: 760)] {
                let rehearseStage = StudioRehearseStageView(
                    scriptTitle: "Studio Rehearse Test",
                    pages: ["# Intro\n\nWelcome **creators** [pause 2s] to Dante for Creators."],
                    activeHook: "Stop guessing your pacing.",
                    localeIdentifier: "en-US",
                    tableRead: tableRead,
                    settings: settings,
                    speakabilitySummary: "Reads smoothly aloud",
                    hardLineCount: 0,
                    hasCalibratedPace: true,
                    calibratedWPM: 155,
                    hasPlayableContent: true,
                    isExternalFile: false,
                    palette: palette,
                    onStartTableRead: {},
                    onRereadFromHere: {},
                    onEditInWriteAt: { _, _ in },
                    onVoicePreferenceChanged: {},
                    onOpenPronunciations: {},
                    onOpenRehearsalStudio: {},
                    onOpenPaceCalibration: {},
                    onOpenVoiceoverStudio: {},
                    onFormatForTeleprompter: {},
                    onAdvanceToFilm: {},
                    onReturnToWrite: {},
                    packagingSnapshot: snapshot,
                    thumbnailStore: thumbStore,
                    thumbnailHydrationRevision: 0,
                    onEditPackaging: {},
                    onRequestHydrateThumbnail: { _ in },
                    onRewriteHardLinesWithAI: {},
                    onExtractPronunciationsWithAI: {},
                    onCritiquePacingWithAI: {}
                )
                assertViewLaysOut(rehearseStage, size: size)
            }
        }
    }

    func testRedesignedStageBarReviewAndInspectorLayoutCleanlyAtCompactWidths() {
        let suiteName = "dante.test.redesigned.smoke.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-review-smoke-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = TakeHistoryStore(
            persistence: TakeHistoryPersistence(baseDirectoryURL: tempDir),
            pruneOrphansOnLaunch: false
        )
        let settings = NotchSettings(defaults: defaults, notifyServices: false)
        let longFolder = DanteFolder(name: "Playbook Quarterly Investor Deep-Dive Series 2026")
        let script = DanteScript(title: "Why profitable businesses run out of cash", pages: ["Sample text [Pause]"], folderID: longFolder.id)

        for scheme in [ColorScheme.light, .dark] {
            let palette = DantePalette(colorScheme: scheme)

            // Stage bar with active prompter at compact 600pt stage width
            let stageBar = StudioStageBarView(
                scriptTitle: script.displayTitle,
                activeStage: .film,
                isInLibrary: false,
                isSidebarVisible: true,
                isInspectorVisible: false,
                isPrompterActive: true,
                availableWidth: 600,
                palette: palette,
                onToggleSidebar: {},
                onSelectStage: { _ in },
                onStopPrompter: {},
                onNewBlankScript: {},
                onNewFromTemplate: { _ in },
                onImportFile: {},
                onOpenRamble: {},
                onOpenCommandPalette: {},
                onToggleInspector: {}
            )
            assertViewLaysOut(stageBar, size: NSSize(width: 600, height: DanteLayout.stageBarHeight))

            // Review stage with Gemini actions enabled at compact 556pt stage width
            let reviewStage = StudioReviewStageView(
                takeHistoryStore: store,
                settings: settings,
                scriptID: script.id,
                scriptTitle: script.displayTitle,
                latestTakeRecord: nil,
                palette: palette,
                onRequestExport: { _, _, _, _, _ in },
                onFilmAnotherTake: {},
                onEditScript: {},
                onOpenPublishPack: {},
                onOpenFormatsAndAudits: {}
            )
            assertViewLaysOut(reviewStage, size: NSSize(width: 556, height: 620))

            // Script Inspector with long Project name at 280pt panel width
            let inspector = StudioInspectorView(
                activeScript: script,
                isExternalFile: false,
                externalFileName: nil,
                folders: [longFolder],
                activePreset: CreatorPreset.preset(for: .youtubeStudio),
                targetWPM: 150,
                metrics: script.metrics,
                hookVariants: ["Hook A"],
                linkedFileName: nil,
                speechLocale: "en-US",
                palette: palette,
                onApplyPreset: { _ in },
                onUpdateTargetWPM: { _ in },
                onAssignFolder: { _ in },
                onAddTag: { _ in },
                onRemoveTag: { _ in },
                onOpenLinkMarkdown: {},
                onClose: {},
                onEditPackaging: {}
            )
            assertViewLaysOut(inspector, size: NSSize(width: DanteLayout.inspectorWidth, height: 700))
        }
    }

    private func assertViewLaysOut<V: View>(_ view: V, size: NSSize) {
        let host = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        host.frame = NSRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        XCTAssertGreaterThan(host.fittingSize.width, 0)
        XCTAssertGreaterThan(host.fittingSize.height, 0)
        XCTAssertFalse(host.fittingSize.width.isNaN)
        XCTAssertFalse(host.fittingSize.height.isNaN)
    }
}

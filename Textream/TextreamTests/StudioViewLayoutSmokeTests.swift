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

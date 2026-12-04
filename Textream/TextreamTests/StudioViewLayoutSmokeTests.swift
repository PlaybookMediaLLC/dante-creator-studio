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

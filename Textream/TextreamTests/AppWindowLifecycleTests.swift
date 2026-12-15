//
//  AppWindowLifecycleTests.swift
//  TextreamTests
//
//  Verifies `#146` D6/D7 single-window hide-on-close policy, `.accessory`
//  external-launch termination, `.regular` non-demotion on `dante://read`,
//  `AppDelegate.applicationShouldTerminateAfterLastWindowClosed(_:)`,
//  visibility-invariant Studio window resolution across `orderOut(nil)`,
//  and `TextreamService.confirmDiscardIfNeeded` behavior.
//

import AppKit
import XCTest
@testable import Textream

@MainActor
final class AppWindowLifecycleTests: XCTestCase {

    func testRegularSessionCloseHidesWindowWhetherPrompterIsActiveOrIdle() {
        XCTAssertEqual(
            AppWindowLifecyclePolicy.closeAction(activationPolicy: .regular, isPrompterActive: false),
            .hideWindow
        )
        XCTAssertEqual(
            AppWindowLifecyclePolicy.closeAction(activationPolicy: .regular, isPrompterActive: true),
            .hideWindow
        )
    }

    func testAccessorySessionTerminatesWhenIdleAndHidesWhenPrompterActive() {
        XCTAssertEqual(
            AppWindowLifecyclePolicy.closeAction(activationPolicy: .accessory, isPrompterActive: false),
            .terminate
        )
        XCTAssertEqual(
            AppWindowLifecyclePolicy.closeAction(activationPolicy: .accessory, isPrompterActive: true),
            .hideWindow
        )
    }

    func testRegularSessionIsNeverDemotedToAccessoryOnExternalURL() {
        XCTAssertFalse(
            AppWindowLifecyclePolicy.shouldDemoteToAccessoryOnExternalURL(
                currentActivationPolicy: .regular,
                wasLaunchedExternally: false
            )
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.shouldDemoteToAccessoryOnExternalURL(
                currentActivationPolicy: .regular,
                wasLaunchedExternally: true
            )
        )
        XCTAssertTrue(
            AppWindowLifecyclePolicy.shouldDemoteToAccessoryOnExternalURL(
                currentActivationPolicy: .prohibited,
                wasLaunchedExternally: false
            )
        )
    }

    func testConfirmDiscardIfNeededReturnsTrueWhenNoExternalFileIsOpen() {
        let service = TextreamService.shared
        let previousURL = service.currentFileURL
        let previousPages = service.pages
        let previousSaved = service.savedPages
        defer {
            service.currentFileURL = previousURL
            service.pages = previousPages
            service.savedPages = previousSaved
        }

        service.currentFileURL = nil
        service.pages = ["Edited in-library script"]
        service.savedPages = ["Original"]
        XCTAssertTrue(service.confirmDiscardIfNeeded())
    }

    func testAppDelegatePreventsTerminationAfterLastWindowClosedWhenMainWindowHidesForPrompter() {
        let delegate = AppDelegate()
        let selector = #selector(NSApplicationDelegate.applicationShouldTerminateAfterLastWindowClosed(_:))
        XCTAssertTrue(
            delegate.responds(to: selector),
            "AppDelegate must implement applicationShouldTerminateAfterLastWindowClosed(_:) so hiding the single Window scene for Start Prompter or hide-on-close never terminates the app"
        )
        let protocolDelegate: NSApplicationDelegate = delegate
        let shouldTerminate = protocolDelegate.applicationShouldTerminateAfterLastWindowClosed?(NSApplication.shared)
        XCTAssertEqual(
            shouldTerminate,
            false,
            "Hiding or closing the main Studio window while PrompterPanel (NSPanel) is active or during hide-on-close must never trigger AppKit last-window termination"
        )
        XCTAssertFalse(AppWindowLifecyclePolicy.shouldTerminateAfterLastWindowClosed())
    }

    func testHeadlessAccessoryColdURLLaunchTerminatesAfterPrompterCompleteWhileRegularStaysAlive() {
        XCTAssertTrue(
            AppWindowLifecyclePolicy.shouldTerminateAfterPrompterComplete(
                activationPolicy: .accessory,
                launchedExternally: true,
                hasVisibleMainWindow: false
            ),
            "Headless cold dante://read session in .accessory mode with no visible Studio window must terminate cleanly after prompter completion"
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.shouldTerminateAfterPrompterComplete(
                activationPolicy: .accessory,
                launchedExternally: true,
                hasVisibleMainWindow: true
            ),
            "Must not terminate when the Studio window was opened"
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.shouldTerminateAfterPrompterComplete(
                activationPolicy: .regular,
                launchedExternally: false,
                hasVisibleMainWindow: false
            ),
            "Normal .regular sessions must stay alive when prompter completes"
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.shouldTerminateAfterPrompterComplete(
                activationPolicy: .regular,
                launchedExternally: true,
                hasVisibleMainWindow: false
            ),
            "Warm dante://read in a .regular session must stay alive"
        )
    }

    func testMainStudioWindowCandidateSurvivesOrderOutAndExcludesPanelsAndAuxiliaryWindows() {
        // Real AppKit NSWindow matching SwiftUI Window("Dante for Creators", id: "main"):
        // AppKit reports `canBecomeMain == false` before show AND after `orderOut(nil)`.
        let studioWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable, .miniaturizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        studioWindow.isReleasedWhenClosed = false
        defer { studioWindow.close() }

        XCTAssertFalse(studioWindow.isVisible)
        XCTAssertFalse(studioWindow.canBecomeMain, "Precondition: AppKit hidden NSWindow has canBecomeMain == false")
        XCTAssertTrue(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(studioWindow),
            "Main Studio NSWindow must still qualify before first orderFront (cold dante://read)"
        )

        studioWindow.orderFront(nil)
        XCTAssertTrue(studioWindow.isVisible)
        XCTAssertTrue(AppWindowLifecyclePolicy.isMainStudioWindowCandidate(studioWindow))

        studioWindow.orderOut(nil)
        XCTAssertFalse(studioWindow.isVisible)
        XCTAssertFalse(studioWindow.canBecomeMain, "Precondition: AppKit ordered-out NSWindow flips canBecomeMain to false")
        XCTAssertTrue(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(studioWindow),
            "Ordered-out Studio NSWindow must still qualify so Stop Prompter restores it"
        )

        // Real NSPanel (PrompterPanel / utility panels) must be excluded.
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 180),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        XCTAssertFalse(AppWindowLifecyclePolicy.isMainStudioWindowCandidate(panel))

        // Borderless auxiliary NSWindow (TUINSWindow analogue) must be excluded.
        let borderlessAuxiliary = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 120, height: 40),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        borderlessAuxiliary.isReleasedWhenClosed = false
        defer { borderlessAuxiliary.close() }
        XCTAssertFalse(AppWindowLifecyclePolicy.isMainStudioWindowCandidate(borderlessAuxiliary))

        // Floating / screenSaver-level window must be excluded.
        let floatingWindow = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        floatingWindow.isReleasedWhenClosed = false
        floatingWindow.level = .floating
        defer { floatingWindow.close() }
        XCTAssertFalse(AppWindowLifecyclePolicy.isMainStudioWindowCandidate(floatingWindow))

        // SwiftUI single-window `Window` sets `isExcludedFromWindowsMenu = true`;
        // a titled normal-level Studio window with that flag MUST still qualify.
        studioWindow.isExcludedFromWindowsMenu = true
        XCTAssertTrue(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(studioWindow),
            "SwiftUI single-Window scene sets isExcludedFromWindowsMenu = true and must still qualify"
        )

        // Pure trait check for attached sheets.
        XCTAssertFalse(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(
                isPanel: false,
                hasSheetParent: true,
                isNormalLevel: true,
                isTitled: true
            )
        )
    }

    func testRegisterMainStudioWindowBindsDelegateAndStyleIdempotently() {
        let delegate = AppDelegate()
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 640, height: 480),
            styleMask: [.titled, .closable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        defer {
            window.delegate = nil
            window.close()
        }

        delegate.registerMainStudioWindow(window)
        XCTAssertTrue(delegate.mainStudioWindow === window)
        XCTAssertTrue(delegate.resolveMainStudioWindow() === window)
        XCTAssertTrue(window.delegate === delegate)
        XCTAssertEqual(window.tabbingMode, .disallowed)
        XCTAssertTrue(window.styleMask.contains(.fullSizeContentView))

        // Non-candidate panel must not overwrite the bound Studio window.
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 200, height: 100),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isReleasedWhenClosed = false
        defer { panel.close() }
        delegate.registerMainStudioWindow(panel)
        XCTAssertTrue(delegate.mainStudioWindow === window)
    }
}

//
//  AppWindowLifecycleTests.swift
//  TextreamTests
//
//  Verifies `#146` D6/D7 single-window hide-on-close policy, `.accessory`
//  external-launch termination, `.regular` non-demotion on `dante://read`,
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
    }

    func testLifecyclePolicyNeverTerminatesAfterLastWindowClosedAcrossActivationPolicies() {
        let policies: [NSApplication.ActivationPolicy] = [.regular, .accessory, .prohibited]
        for policy in policies {
            XCTAssertFalse(
                AppWindowLifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                    activationPolicy: policy,
                    isPrompterActive: false
                ),
                "Automatic last-window-closed timer must never terminate for policy \(policy.rawValue) when idle"
            )
            XCTAssertFalse(
                AppWindowLifecyclePolicy.shouldTerminateAfterLastWindowClosed(
                    activationPolicy: policy,
                    isPrompterActive: true
                ),
                "Automatic last-window-closed timer must never terminate for policy \(policy.rawValue) while prompter is active"
            )
        }
    }

    func testMainStudioWindowCandidateExcludesPanelsSheetsAndAuxiliaryNonMainWindows() {
        XCTAssertTrue(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(
                isPanel: false,
                hasSheetParent: false,
                canBecomeMain: true
            )
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(
                isPanel: true,
                hasSheetParent: false,
                canBecomeMain: true
            ),
            "NSPanel overlays (PrompterPanel) must never be selected as the main Studio window"
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(
                isPanel: false,
                hasSheetParent: true,
                canBecomeMain: true
            ),
            "Attached sheets must never be selected as the main Studio window"
        )
        XCTAssertFalse(
            AppWindowLifecyclePolicy.isMainStudioWindowCandidate(
                isPanel: false,
                hasSheetParent: false,
                canBecomeMain: false
            ),
            "Auxiliary macOS system windows (e.g., TUINSWindow with canBecomeMain == false) must be excluded"
        )
    }
}

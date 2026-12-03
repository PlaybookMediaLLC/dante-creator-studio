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
}

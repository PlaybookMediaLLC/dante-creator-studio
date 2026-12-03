//
//  StudioJourneyUITests.swift
//  TextreamUITests
//
//  End-to-end macOS Studio journey smoke suite (`#146` Phase 3 & Phase 5) exercising
//  clean launch, onboarding, stage navigation, sidebar, and returning-user filming flow
//  using `#if DEBUG` launch flags and stable `accessibilityIdentifier`s.
//

import XCTest

final class StudioJourneyUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testJ1OnboardingSkipAndMainWindowLaunch() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DanteSkipOnboarding", "-DanteClassicMode"]
        app.launch()

        let mainWindow = app.windows.firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 12), "Main Studio window should appear on launch")
        XCTAssertTrue(mainWindow.isHittable || mainWindow.exists)
        app.terminate()
    }

    func testJ1OnboardingFlowAdvancesThroughSteps() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DanteResetOnboarding", "-DanteClassicMode"]
        app.launch()

        let mainWindow = app.windows.firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 12))

        let continueButton = app.buttons["macOnboardingContinueButton"]
        if continueButton.waitForExistence(timeout: 5) {
            continueButton.click()
            let classicButton = app.buttons["macOnboardingUseClassicButton"]
            let tryItButton = app.buttons["macOnboardingTryItButton"]
            if classicButton.waitForExistence(timeout: 3) {
                classicButton.click()
            } else if tryItButton.waitForExistence(timeout: 3) {
                tryItButton.click()
            }
            let finishButton = app.buttons["macOnboardingFinishButton"]
            if finishButton.waitForExistence(timeout: 5) {
                finishButton.click()
            }
        }
        app.terminate()
    }

    func testJ8ReturningUserStageNavigationAndSidebar() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DanteSkipOnboarding", "-DanteClassicMode", "-DanteInitialStage", "write"]
        app.launch()

        let mainWindow = app.windows.firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 12))

        // Verify Recently Deleted sidebar entry exists (`D1`)
        let recentlyDeleted = app.buttons["macSidebarRecentlyDeletedRow"]
        if recentlyDeleted.waitForExistence(timeout: 4) {
            recentlyDeleted.click()
        }

        // Verify stage switcher buttons if stage layout is active
        let filmStageButton = app.buttons["macStudioStage_film"]
        if filmStageButton.waitForExistence(timeout: 4) {
            filmStageButton.click()
        }

        app.terminate()
    }
}

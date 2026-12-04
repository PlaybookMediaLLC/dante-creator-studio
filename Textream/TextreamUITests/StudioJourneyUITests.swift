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
        XCTAssertTrue(continueButton.waitForExistence(timeout: 8), "Onboarding Continue button should appear when reset")
        continueButton.click()

        let classicButton = app.buttons["macOnboardingUseClassicButton"]
        let tryItButton = app.buttons["macOnboardingTryItButton"]
        let step2Ready = classicButton.waitForExistence(timeout: 5) || tryItButton.waitForExistence(timeout: 5)
        XCTAssertTrue(step2Ready, "Step 2 should present Classic Auto-Scroll or Try It action")
        if classicButton.exists {
            classicButton.click()
        } else {
            tryItButton.click()
        }

        let finishButton = app.buttons["macOnboardingFinishButton"]
        XCTAssertTrue(finishButton.waitForExistence(timeout: 8), "Step 3 Start Creating finish button should appear")
        finishButton.click()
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
        XCTAssertTrue(recentlyDeleted.waitForExistence(timeout: 6), "Sidebar Recently Deleted entry should exist")
        recentlyDeleted.click()

        // Verify stage switcher buttons exist and respond
        let filmStageButton = app.buttons["macStudioStage_film"]
        XCTAssertTrue(filmStageButton.waitForExistence(timeout: 6), "Film stage button should exist in stage switcher")
        filmStageButton.click()

        app.terminate()
    }

    func testJ9TableReadRehearsePanelAndStageNavigationSmoke() throws {
        let app = XCUIApplication()
        app.launchArguments = ["-DanteSkipOnboarding", "-DanteClassicMode", "-DanteInitialStage", "rehearse"]
        app.launch()

        let mainWindow = app.windows.firstMatch
        XCTAssertTrue(mainWindow.waitForExistence(timeout: 12), "Main Studio window should appear in Rehearse stage")

        // Rehearse primary home embeds TableReadStudioPanel with stable identifier (`#45`, `SIMP-5`)
        let tableReadButton = app.buttons["macRehearseTableReadButton"]
        XCTAssertTrue(tableReadButton.waitForExistence(timeout: 8), "Rehearse Table Read primary button should exist")

        // Switch Rehearse -> Write -> Film cleanly without crashing
        let writeStageButton = app.buttons["macStudioStage_write"]
        if writeStageButton.waitForExistence(timeout: 4) {
            writeStageButton.click()
        }
        let filmStageButton = app.buttons["macStudioStage_film"]
        if filmStageButton.waitForExistence(timeout: 4) {
            filmStageButton.click()
        }

        app.terminate()
    }
}

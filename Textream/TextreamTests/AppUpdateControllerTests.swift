//
//  AppUpdateControllerTests.swift
//  TextreamTests
//
//  Unit tests for AppUpdatePolicy, Ed25519 key & HTTPS feed validation,
//  creator-safe mid-take deferral rules, Sparkle license attribution,
//  and Settings search indexing for software updates.
//

import Foundation
import XCTest
@testable import Textream

final class AppUpdateControllerTests: XCTestCase {

    // MARK: - Cryptographic Key & Feed URL Validation

    func testEd25519PublicKeyValidationRequires32DecodedBytes() {
        let validKey = Data(repeating: 0xAB, count: 32).base64EncodedString()
        XCTAssertTrue(AppUpdatePolicy.isValidEd25519PublicKey(validKey))
        XCTAssertTrue(AppUpdatePolicy.isValidEd25519PublicKey("  \(validKey)\n"))

        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey(nil))
        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey(""))
        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey("   "))
        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey("not-valid-base64!!!"))
        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey(Data(repeating: 0x00, count: 32).base64EncodedString()))
        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey(Data(repeating: 0x01, count: 16).base64EncodedString()))
        XCTAssertFalse(AppUpdatePolicy.isValidEd25519PublicKey(Data(repeating: 0x01, count: 33).base64EncodedString()))
    }

    func testFeedURLValidationEnforcesHTTPSWithNonEmptyHost() {
        XCTAssertTrue(AppUpdatePolicy.isAllowedFeedURL("https://creators.usedante.app/appcast.xml"))
        XCTAssertTrue(AppUpdatePolicy.isAllowedFeedURL("https://github.com/PlaybookMediaLLC/textream/releases/latest/download/appcast.xml"))

        XCTAssertFalse(AppUpdatePolicy.isAllowedFeedURL(nil))
        XCTAssertFalse(AppUpdatePolicy.isAllowedFeedURL(""))
        XCTAssertFalse(AppUpdatePolicy.isAllowedFeedURL("http://creators.usedante.app/appcast.xml"))
        XCTAssertFalse(AppUpdatePolicy.isAllowedFeedURL("file:///tmp/appcast.xml"))
        XCTAssertFalse(AppUpdatePolicy.isAllowedFeedURL("https://"))
    }

    // MARK: - Startup Eligibility

    func testAutomaticUpdaterStartsOnlyForConfiguredDirectNonTestBuilds() {
        XCTAssertTrue(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: false,
                isRunningTests: false,
                isBenchmark: false,
                launchedExternally: false,
                hasValidPublicKey: true,
                hasValidFeedURL: true
            )
        )

        XCTAssertFalse(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: true,
                isRunningTests: false,
                isBenchmark: false,
                launchedExternally: false,
                hasValidPublicKey: true,
                hasValidFeedURL: true
            )
        )
        XCTAssertFalse(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: false,
                isRunningTests: true,
                isBenchmark: false,
                launchedExternally: false,
                hasValidPublicKey: true,
                hasValidFeedURL: true
            )
        )
        XCTAssertFalse(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: false,
                isRunningTests: false,
                isBenchmark: true,
                launchedExternally: false,
                hasValidPublicKey: true,
                hasValidFeedURL: true
            )
        )
        XCTAssertFalse(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: false,
                isRunningTests: false,
                isBenchmark: false,
                launchedExternally: true,
                hasValidPublicKey: true,
                hasValidFeedURL: true
            )
        )
        XCTAssertFalse(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: false,
                isRunningTests: false,
                isBenchmark: false,
                launchedExternally: false,
                hasValidPublicKey: false,
                hasValidFeedURL: true
            )
        )
        XCTAssertFalse(
            AppUpdatePolicy.canStartAutomaticUpdater(
                isAppStoreBuild: false,
                isRunningTests: false,
                isBenchmark: false,
                launchedExternally: false,
                hasValidPublicKey: true,
                hasValidFeedURL: false
            )
        )
    }

    // MARK: - Creator-Safe Deferral & Non-Interruption Rules

    func testBackgroundChecksAndPromptsDeferWhileStudioIsBusyOrExternal() {
        let idle = AppUpdateActivitySnapshot(
            isTeleprompterShowing: false,
            isDirectorReading: false,
            isSpeechRecognizerActive: false,
            hasActiveModelDownload: false,
            hasUnsavedChanges: false,
            launchedExternally: false
        )
        XCTAssertEqual(AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: false, activity: idle), .allow)
        XCTAssertEqual(AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: true, activity: idle), .allow)
        XCTAssertFalse(AppUpdatePolicy.shouldPostponeRelaunch(activity: idle))
        XCTAssertTrue(AppUpdatePolicy.shouldPresentScheduledPrompt(activity: idle))

        var filming = idle
        filming.isTeleprompterShowing = true
        if case .allow = AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: false, activity: filming) {
            XCTFail("Background check must defer while teleprompter is active")
        }
        if case .allow = AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: true, activity: filming) {
            XCTFail("Manual check must defer while teleprompter is active")
        }
        XCTAssertTrue(AppUpdatePolicy.shouldPostponeRelaunch(activity: filming))
        XCTAssertFalse(AppUpdatePolicy.shouldPresentScheduledPrompt(activity: filming))

        var downloadingModel = idle
        downloadingModel.hasActiveModelDownload = true
        if case .allow = AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: false, activity: downloadingModel) {
            XCTFail("Background check must defer while GGUF model download is active")
        }
        // User-initiated check is allowed while downloading a model (prompter not running)
        XCTAssertEqual(AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: true, activity: downloadingModel), .allow)
        XCTAssertTrue(AppUpdatePolicy.shouldPostponeRelaunch(activity: downloadingModel))
        XCTAssertFalse(AppUpdatePolicy.shouldPresentScheduledPrompt(activity: downloadingModel))

        var unsaved = idle
        unsaved.hasUnsavedChanges = true
        XCTAssertEqual(AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: false, activity: unsaved), .allow)
        XCTAssertTrue(AppUpdatePolicy.shouldPostponeRelaunch(activity: unsaved))

        var external = idle
        external.launchedExternally = true
        if case .allow = AppUpdatePolicy.shouldAllowUpdateCheck(isUserInitiated: false, activity: external) {
            XCTFail("Background check must defer during external dante:// accessory session")
        }
        XCTAssertFalse(AppUpdatePolicy.shouldPresentScheduledPrompt(activity: external))
    }

    // MARK: - License & Settings Search Integration

    func testSparkleLicenseIncludedOnlyWhenRequested() {
        let appStoreEntries = OpenSourceLicenseCatalog.entries(includeLocalSpeechModels: true, includeSparkle: false)
        XCTAssertFalse(appStoreEntries.contains(where: { $0.id == "sparkle" }))

        let directEntries = OpenSourceLicenseCatalog.entries(includeLocalSpeechModels: true, includeSparkle: true)
        let sparkle = directEntries.first(where: { $0.id == "sparkle" })
        XCTAssertNotNil(sparkle)
        XCTAssertEqual(sparkle?.licenseType, "MIT License")
        XCTAssertTrue(sparkle?.fullText.contains("Andy Matuschak") == true)
    }

    func testSettingsSearchFindsSoftwareUpdateControlsInDirectBuild() {
        #if !APP_STORE
        let results = SettingsSearchIndex.search("automatic download update")
        XCTAssertTrue(results.contains(where: { $0.id == "about.updates.autoDownload" }))
        XCTAssertTrue(SettingsSearchIndex.search("sparkle").contains(where: { $0.id == "about.updates.check" }))
        #endif
    }

    func testBusyInstallMessageDistinguishesTeleprompterAndModelDownload() {
        let idle = AppUpdateActivitySnapshot(
            isTeleprompterShowing: false,
            isDirectorReading: false,
            isSpeechRecognizerActive: false,
            hasActiveModelDownload: false,
            hasUnsavedChanges: false,
            launchedExternally: false
        )
        XCTAssertNil(AppUpdatePolicy.busyInstallMessage(for: idle))

        var filming = idle
        filming.isTeleprompterShowing = true
        XCTAssertTrue(AppUpdatePolicy.busyInstallMessage(for: filming)?.contains("teleprompter") == true)

        var downloading = idle
        downloading.hasActiveModelDownload = true
        XCTAssertTrue(AppUpdatePolicy.busyInstallMessage(for: downloading)?.contains("model download") == true)

        XCTAssertEqual(AppUpdateStatus.updateAvailable(version: "1.9.0").badgeLabel, "v1.9.0 available")
    }

    @MainActor
    func testControllerToggleResetAndBannerDismissalWorkWithoutStartingSparkle() {
        let controller = AppUpdateController.shared
        controller.automaticallyChecksForUpdates = false
        XCTAssertFalse(controller.automaticallyDownloadsUpdates)
        controller.resetPreferencesToDefaults()
        XCTAssertTrue(controller.automaticallyChecksForUpdates)
        XCTAssertTrue(controller.automaticallyDownloadsUpdates)

        controller.dismissReadyBanner()
        XCTAssertTrue(controller.isReadyToInstallBannerDismissed)
    }
}

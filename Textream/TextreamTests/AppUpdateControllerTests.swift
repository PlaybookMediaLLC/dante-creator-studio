//
//  AppUpdateControllerTests.swift
//  TextreamTests
//
//  Unit tests for AppUpdatePolicy, Ed25519 key & HTTPS feed validation,
//  creator-safe mid-take deferral rules, Sparkle license attribution,
//  and Settings search indexing for software updates.
//

import AppKit
import Foundation
import SwiftUI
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

    // MARK: - Changelog URL Anchoring & Release Notes Host Allowlist

    func testChangelogURLAnchorsValidSemverAndFallsBackSafely() {
        XCTAssertEqual(
            DanteAppLinks.changelogURL(forVersion: "1.14.0").absoluteString,
            "https://creators.usedante.app/changelog#v1-14-0"
        )
        XCTAssertEqual(
            DanteAppLinks.changelogURL(forVersion: "  v1.14.2-beta.1 ").absoluteString,
            "https://creators.usedante.app/changelog#v1-14-2"
        )
        XCTAssertEqual(
            DanteAppLinks.changelogURL(forVersion: "").absoluteString,
            "https://creators.usedante.app/changelog"
        )
        XCTAssertEqual(
            DanteAppLinks.changelogURL(forVersion: "1.2.3#injected").absoluteString,
            "https://creators.usedante.app/changelog"
        )
        XCTAssertEqual(
            DanteAppLinks.changelogURL(forVersion: "../evil").absoluteString,
            "https://creators.usedante.app/changelog"
        )
    }

    func testReleaseNotesURLAllowlistRejectsUntrustedHostsAndUpgradesBareChangelog() {
        XCTAssertTrue(AppUpdatePolicy.isAllowedReleaseNotesURL(URL(string: "https://creators.usedante.app/changelog#v1-14-0")))
        XCTAssertTrue(AppUpdatePolicy.isAllowedReleaseNotesURL(URL(string: "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.14.0")))
        XCTAssertTrue(AppUpdatePolicy.isAllowedReleaseNotesURL(URL(string: "https://github.com/PlaybookMediaLLC/textream/releases/tag/v1.9.0")))

        let rejected = [
            "http://creators.usedante.app/changelog",
            "javascript:alert(1)",
            "file:///etc/passwd",
            "https://evil.example.com/changelog",
            "https://user:pass@creators.usedante.app/changelog",
            "https://creators.usedante.app:8443/changelog",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio-evil/releases",
            "https://github.com/OtherOrg/dante-creator-studio/releases",
        ]
        for raw in rejected {
            XCTAssertFalse(
                AppUpdatePolicy.isAllowedReleaseNotesURL(URL(string: raw)),
                "Expected untrusted release notes URL to be rejected: \(raw)"
            )
        }

        // Bare /changelog upgrades to version-anchored deep link
        XCTAssertEqual(
            AppUpdatePolicy.sanitizedReleaseNotesURL(URL(string: "https://creators.usedante.app/changelog"), version: "1.14.0").absoluteString,
            "https://creators.usedante.app/changelog#v1-14-0"
        )
        // Untrusted URL falls back to official version-anchored changelog
        XCTAssertEqual(
            AppUpdatePolicy.sanitizedReleaseNotesURL(URL(string: "https://evil.example.com/notes"), version: "1.14.0").absoluteString,
            "https://creators.usedante.app/changelog#v1-14-0"
        )
        // Allowed explicit GitHub release URL is preserved
        XCTAssertEqual(
            AppUpdatePolicy.sanitizedReleaseNotesURL(
                URL(string: "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.14.0"),
                version: "1.14.0"
            ).absoluteString,
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/tag/v1.14.0"
        )
    }

    // MARK: - Release Notes Parser (HTML, Markdown, Security & Unicode)

    func testReleaseNotesParserHandlesAppcastHTMLSectionsEntitiesXSSAndUnicode() {
        let html = """
        <h3>Dante for Creators 1.14.0</h3>
        <script type="text/javascript">alert("xss")</script>
        <style>.evil { display: none; }</style>
        <h4>Features</h4>
        <ul>
          <li>Floating bottom-right update card &amp; changelog dropdown</li>
          <li>Turkish İstanbul Unicode safety &amp; &#8220;smart&#8221; quotes</li>
        </ul>
        <h4>Bug Fixes</h4>
        <ul>
          <li>Fixed &lt;script&gt; rendering with \u{202E}bidi\u{202C} guard</li>
          <li>Fixed &lt;script&gt; rendering with bidi guard</li>
        </ul>
        """

        let notes = AppUpdateReleaseNotesParser.parse(
            rawDescription: html,
            version: "1.14.0",
            buildNumber: "140",
            releaseNotesURL: URL(string: "https://creators.usedante.app/changelog")
        )

        XCTAssertEqual(notes.version, "1.14.0")
        XCTAssertEqual(notes.buildNumber, "140")
        XCTAssertEqual(notes.releaseNotesURL.absoluteString, "https://creators.usedante.app/changelog#v1-14-0")
        XCTAssertEqual(notes.sections.count, 2)
        XCTAssertEqual(notes.sections[0].title, "Features")
        XCTAssertEqual(notes.sections[0].items, [
            "Floating bottom-right update card & changelog dropdown",
            "Turkish İstanbul Unicode safety & “smart” quotes",
        ])
        XCTAssertEqual(notes.sections[1].title, "Bug Fixes")
        // Duplicate item after stripping Bidi overrides is deduplicated cleanly
        XCTAssertEqual(notes.sections[1].items, [
            "Fixed <script> rendering with bidi guard",
        ])
        XCTAssertFalse(notes.sections.flatMap(\.items).joined().contains("xss"))
        XCTAssertFalse(notes.sections.flatMap(\.items).joined().contains("display: none"))
    }

    func testReleaseNotesParserHandlesSemanticReleaseMarkdownAndItemCap() {
        let markdown = """
        # [1.14.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.13.0...v1.14.0) (2026-12-02)

        ### Features

        * **updates:** add bottom-right floating update card ([abc1234](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/abc1234)), closes #130
        * view [release notes](https://creators.usedante.app/changelog) right inside Dante

        ### Bug Fixes

        - prevent restart prompt from interrupting active takes
        """

        let notes = AppUpdateReleaseNotesParser.parse(rawDescription: markdown, version: "1.14.0")
        XCTAssertEqual(notes.sections.count, 2)
        XCTAssertEqual(notes.sections[0].title, "Features")
        XCTAssertEqual(notes.sections[0].items, [
            "updates: add bottom-right floating update card",
            "view release notes right inside Dante",
        ])
        XCTAssertEqual(notes.sections[1].title, "Bug Fixes")
        XCTAssertEqual(notes.sections[1].items, [
            "prevent restart prompt from interrupting active takes",
        ])

        // Verify maxItems cap prevents pathological payloads from freezing the UI
        let oversized = (1...80).map { "- Change item #\($0)" }.joined(separator: "\n")
        let capped = AppUpdateReleaseNotesParser.parse(rawDescription: oversized, version: "1.14.0")
        XCTAssertEqual(capped.totalChangeCount, AppUpdateReleaseNotesParser.maxItems)
    }

    // MARK: - Bottom-Right Update Card State Machine

    func testUpdateCardModelPhasesPriorityDismissalAndVersionBumpReappearance() {
        let notes14 = AppUpdateReleaseNotesParser.parse(
            rawDescription: "<h3>Dante for Creators 1.14.0</h3><ul><li>New update card</li></ul>",
            version: "1.14.0"
        )

        // Idle -> no card
        XCTAssertNil(
            AppUpdateCardModel.make(
                status: .idle,
                stagedUpdateVersion: nil,
                availableUpdateVersion: nil,
                releaseNotes: nil,
                deferralNotice: nil,
                isBannerDismissed: false,
                dismissedCardVersion: nil,
                currentVersion: "1.13.0",
                isPrompterActive: false
            )
        )

        // Ready to install -> "Restart to Update" with arrow and parsed changes
        let ready = AppUpdateCardModel.make(
            status: .readyToInstall(version: "1.14.0"),
            stagedUpdateVersion: "1.14.0",
            availableUpdateVersion: "1.13.5",
            releaseNotes: notes14,
            deferralNotice: nil,
            isBannerDismissed: false,
            dismissedCardVersion: nil,
            currentVersion: "1.13.0",
            isPrompterActive: false
        )
        XCTAssertEqual(ready?.phase, .readyToInstall(version: "1.14.0"))
        XCTAssertEqual(ready?.phase.primaryButtonTitle, "Restart to Update")
        XCTAssertEqual(ready?.phase.showsTrailingArrow, true)
        XCTAssertEqual(ready?.phase.dismissActionTitle, "Install on Quit")
        XCTAssertEqual(ready?.isPrimaryActionDisabled, false)
        XCTAssertEqual(ready?.releaseNotes.totalChangeCount, 1)

        // Hidden while teleprompter is active
        XCTAssertNil(
            AppUpdateCardModel.make(
                status: .readyToInstall(version: "1.14.0"),
                stagedUpdateVersion: "1.14.0",
                availableUpdateVersion: nil,
                releaseNotes: notes14,
                deferralNotice: nil,
                isBannerDismissed: false,
                dismissedCardVersion: nil,
                currentVersion: "1.13.0",
                isPrompterActive: true
            )
        )

        // Dismissed for v1.14.0 stays hidden for v1.14.0, but reappears for v1.15.0
        XCTAssertNil(
            AppUpdateCardModel.make(
                status: .readyToInstall(version: "1.14.0"),
                stagedUpdateVersion: "1.14.0",
                availableUpdateVersion: nil,
                releaseNotes: notes14,
                deferralNotice: nil,
                isBannerDismissed: true,
                dismissedCardVersion: "1.14.0",
                currentVersion: "1.13.0",
                isPrompterActive: false
            )
        )
        let newer = AppUpdateCardModel.make(
            status: .readyToInstall(version: "1.15.0"),
            stagedUpdateVersion: "1.15.0",
            availableUpdateVersion: nil,
            releaseNotes: nil,
            deferralNotice: nil,
            isBannerDismissed: true,
            dismissedCardVersion: "1.14.0",
            currentVersion: "1.13.0",
            isPrompterActive: false
        )
        XCTAssertEqual(newer?.phase, .readyToInstall(version: "1.15.0"))
        XCTAssertEqual(newer?.releaseNotes.releaseNotesURL.absoluteString, "https://creators.usedante.app/changelog#v1-15-0")

        // Available & downloading phases
        let available = AppUpdateCardModel.make(
            status: .updateAvailable(version: "1.14.0"),
            stagedUpdateVersion: nil,
            availableUpdateVersion: "1.14.0",
            releaseNotes: notes14,
            deferralNotice: nil,
            isBannerDismissed: false,
            dismissedCardVersion: nil,
            currentVersion: "1.13.0",
            isPrompterActive: false
        )
        XCTAssertEqual(available?.phase.primaryButtonTitle, "Update to v1.14.0")
        XCTAssertEqual(available?.phase.showsTrailingArrow, true)
        XCTAssertEqual(available?.phase.dismissActionTitle, "Dismiss")

        let downloading = AppUpdateCardModel.make(
            status: .downloading(version: "1.14.0"),
            stagedUpdateVersion: nil,
            availableUpdateVersion: nil,
            releaseNotes: notes14,
            deferralNotice: "Wait for model download to finish.",
            isBannerDismissed: false,
            dismissedCardVersion: nil,
            currentVersion: "1.13.0",
            isPrompterActive: false
        )
        XCTAssertEqual(downloading?.phase.primaryButtonTitle, "Downloading v1.14.0…")
        XCTAssertEqual(downloading?.phase.showsTrailingArrow, false)
        XCTAssertEqual(downloading?.isPrimaryActionDisabled, true)
        XCTAssertEqual(downloading?.deferralNotice, "Wait for model download to finish.")
    }

    @MainActor
    func testFloatingUpdateCardLayoutsCleanlyCollapsedAndExpanded() {
        let notes = AppUpdateReleaseNotesParser.parse(
            rawDescription: """
            <h3>Dante for Creators 1.14.0</h3>
            <h4>Features</h4>
            <ul>
              <li>Bottom-right floating update card with Restart to Update CTA</li>
              <li>Expandable changelog dropdown with categorized changes</li>
            </ul>
            <h4>Bug Fixes</h4>
            <ul>
              <li>Preserves active teleprompter takes before relaunch</li>
            </ul>
            """,
            version: "1.14.0",
            publishedAt: Date(timeIntervalSince1970: 1_796_227_200)
        )
        let model = AppUpdateCardModel(
            phase: .readyToInstall(version: "1.14.0"),
            currentVersion: "1.13.0",
            releaseNotes: notes,
            deferralNotice: "Wait for the active speech model download to finish."
        )

        for scheme in [ColorScheme.dark, ColorScheme.light] {
            for expanded in [false, true] {
                let card = AppUpdateFloatingCard(
                    model: model,
                    isDropdownOpen: .constant(expanded),
                    palette: DantePalette(colorScheme: scheme),
                    onPrimaryAction: {},
                    onOpenChangelog: { _ in },
                    onDismiss: {},
                    onOpenUpdateSettings: {}
                )
                .preferredColorScheme(scheme)

                let hosting = NSHostingView(rootView: card)
                let fittingSize = hosting.fittingSize
                XCTAssertGreaterThan(fittingSize.width, 160)
                XCTAssertGreaterThan(fittingSize.height, expanded ? 180 : 36)
            }
        }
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

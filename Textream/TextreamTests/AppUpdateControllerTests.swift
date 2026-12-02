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
            "https://creators.usedante.app/not-changelog",
            "https://objects.githubusercontent.com/attacker-bucket/notes.html",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio-evil/releases",
            "https://github.com/OtherOrg/dante-creator-studio/releases",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/../../OtherOrg/phishing",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/%2e%2e/%2e%2e/OtherOrg/phishing",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/releases/%2e%2e/%2e%2e/OtherOrg/phishing",
            "https://github.com/PlaybookMediaLLC/dante-creator-studio/issues/1",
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

    // MARK: - Release Notes Parser (HTML, Markdown, Security, Unicode & Linear-Time Bounds)

    func testReleaseNotesParserHandlesAppcastHTMLSectionsEntitiesXSSAndUnicode() {
        let html = """
        <h3>Dante for Creators 1.14.0</h3>
        <!-- ><li>Commented-out fake security notice</li> -->
        <script type="text/javascript">alert("xss")</script_fake>still hidden</script>
        <scr<script></script>ipt>nested_xss()</script>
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
            version: "1.14.0\u{202E}",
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
        let joined = notes.sections.flatMap(\.items).joined()
        XCTAssertFalse(joined.contains("xss"))
        XCTAssertFalse(joined.contains("nested_xss"))
        XCTAssertFalse(joined.contains("still hidden"))
        XCTAssertFalse(joined.contains("Commented-out"))
        XCTAssertFalse(joined.contains("display: none"))
    }

    func testReleaseNotesParserHandlesParagraphHeadingsLineBreaksAndAdversarialPayloads() {
        // Multi-heading <p> HTML assigns each paragraph to its own section heading
        let paragraphHTML = "<h3>Features</h3><p>Item A</p><h3>Bug Fixes</h3><p>Item B</p>"
        let pNotes = AppUpdateReleaseNotesParser.parse(rawDescription: paragraphHTML, version: "1.14.0")
        XCTAssertEqual(pNotes.sections.count, 2)
        XCTAssertEqual(pNotes.sections[0].title, "Features")
        XCTAssertEqual(pNotes.sections[0].items, ["Item A"])
        XCTAssertEqual(pNotes.sections[1].title, "Bug Fixes")
        XCTAssertEqual(pNotes.sections[1].items, ["Item B"])

        // <br>/<div> fallback extracts items cleanly
        let brHTML = "<div>First improvement</div><br/><div>Second improvement</div>"
        let brNotes = AppUpdateReleaseNotesParser.parse(rawDescription: brHTML, version: "1.14.0")
        XCTAssertEqual(brNotes.sections.flatMap(\.items), ["First improvement", "Second improvement"])

        // Pathological O(N^2) candidates & combining-mark Zalgo payloads stay bounded and fast
        let start = Date()
        let ampersands = String(repeating: "&", count: 65_536)
        _ = AppUpdateReleaseNotesParser.parse(rawDescription: ampersands, version: "1.14.0")
        let brackets = String(repeating: "[", count: 65_536)
        _ = AppUpdateReleaseNotesParser.parse(rawDescription: brackets, version: "1.14.0")
        let unclosedLis = String(repeating: "<li>", count: 16_384)
        _ = AppUpdateReleaseNotesParser.parse(rawDescription: unclosedLis, version: "1.14.0")
        let zalgo = "A" + String(repeating: "\u{0301}", count: 100_000)
        let zalgoParsed = AppUpdateReleaseNotesParser.parse(rawDescription: zalgo, version: "1.14.0")
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 2.0, "Adversarial release-notes payloads must parse in linear time")
        for item in zalgoParsed.sections.flatMap(\.items) {
            XCTAssertLessThanOrEqual(item.unicodeScalars.count, AppUpdateReleaseNotesParser.maxItemScalarCount)
        }
    }

    func testReleaseNotesParserHandlesSemanticReleaseMarkdownAndItemCap() {
        let markdown = """
        # [1.14.0](https://github.com/PlaybookMediaLLC/dante-creator-studio/compare/v1.13.0...v1.14.0) (2026-12-02)

        ---

        ### Features

        **Important:** requires macOS 15
        * **updates:** add bottom-right floating update card ([abc1234](https://github.com/PlaybookMediaLLC/dante-creator-studio/commit/abc1234)), closes #130
        * view [release notes](https://creators.usedante.app/changelog) right inside Dante

        ***

        ### Bug Fixes

        - prevent restart prompt from interrupting active takes
        """

        let notes = AppUpdateReleaseNotesParser.parse(rawDescription: markdown, version: "1.14.0")
        XCTAssertEqual(notes.sections.count, 2)
        XCTAssertEqual(notes.sections[0].title, "Features")
        XCTAssertEqual(notes.sections[0].items, [
            "Important: requires macOS 15",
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

    // MARK: - Sparkle State Transitions & One-Shot Install Contract

    func testSparkleSessionAndCancelTransitionsNeverStrandDownloadingOrFalselyReportUpToDate() {
        // User cancels download or clicks Remind Me Later -> never stuck in .downloading
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterUserSessionFinished(
                currentStatus: .downloading(version: "1.14.0"),
                stagedUpdateVersion: nil
            ),
            .idle
        )
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterUserSessionFinished(
                currentStatus: .checking,
                stagedUpdateVersion: nil
            ),
            .idle
        )
        // Staged update is preserved when driver session finishes
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterUserSessionFinished(
                currentStatus: .readyToInstall(version: "1.14.0"),
                stagedUpdateVersion: "1.14.0"
            ),
            .readyToInstall(version: "1.14.0")
        )

        // Ignored user cancellation reverts .downloading back to .updateAvailable or .idle
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterIgnoredUserCancellation(
                currentStatus: .downloading(version: "1.14.0"),
                stagedUpdateVersion: nil,
                availableUpdateVersion: "1.14.0"
            ),
            .updateAvailable(version: "1.14.0")
        )
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterIgnoredUserCancellation(
                currentStatus: .downloading(version: "1.14.0"),
                stagedUpdateVersion: nil,
                availableUpdateVersion: nil
            ),
            .idle
        )

        // Cycle completing after dismissed user session must NOT report .upToDate
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterCycleCompleted(
                currentStatus: .checking,
                stagedUpdateVersion: nil,
                availableUpdateVersion: nil,
                hadError: false,
                wasUserSessionDismissed: true
            ),
            .idle
        )
        // Genuine no-update cycle reports .upToDate
        let now = Date(timeIntervalSince1970: 1_796_227_200)
        XCTAssertEqual(
            AppUpdatePolicy.statusAfterCycleCompleted(
                currentStatus: .checking,
                stagedUpdateVersion: nil,
                availableUpdateVersion: nil,
                hadError: false,
                wasUserSessionDismissed: false,
                now: now
            ),
            .upToDate(checkedAt: now)
        )
    }

    @MainActor
    func testDeferredInstallHandlerExecutesAtMostOnce() {
        #if !APP_STORE
        let controller = AppUpdateController.shared
        defer { controller.setDeferredInstallHandlerForTesting(nil) }

        var invocations = 0
        controller.setDeferredInstallHandlerForTesting {
            invocations += 1
        }
        XCTAssertTrue(controller.consumeAndInvokeDeferredInstallHandler())
        XCTAssertFalse(controller.consumeAndInvokeDeferredInstallHandler())
        XCTAssertEqual(invocations, 1)
        #endif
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
    func testFloatingUpdateCardLayoutsCleanlyAcrossPhasesAndConstrainedCompactHeight() {
        #if !APP_STORE
        let manyItems = (1...25).map { "<li>Change highlight #\($0) with detailed creator notes</li>" }.joined()
        let richNotes = AppUpdateReleaseNotesParser.parse(
            rawDescription: "<h3>Dante for Creators 1.14.0</h3><h4>Features</h4><ul>\(manyItems)</ul>",
            version: "1.14.0",
            publishedAt: Date(timeIntervalSince1970: 1_796_227_200)
        )
        let emptyNotes = AppUpdateReleaseNotesParser.parse(rawDescription: nil, version: "1.14.0")

        let models: [AppUpdateCardModel] = [
            AppUpdateCardModel(
                phase: .readyToInstall(version: "1.14.0"),
                currentVersion: "1.13.0",
                releaseNotes: richNotes,
                deferralNotice: "Wait for the active speech model download to finish."
            ),
            AppUpdateCardModel(
                phase: .updateAvailable(version: "1.14.0"),
                currentVersion: "1.13.0",
                releaseNotes: emptyNotes,
                deferralNotice: nil
            ),
            AppUpdateCardModel(
                phase: .downloading(version: "1.14.0"),
                currentVersion: "1.13.0",
                releaseNotes: richNotes,
                deferralNotice: nil
            ),
        ]

        for model in models {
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

                    let constrained = ZStack(alignment: .bottomTrailing) {
                        Color.clear
                        card
                    }
                    .frame(width: 800, height: 434)

                    let hosting = NSHostingView(rootView: constrained)
                    hosting.frame = NSRect(x: 0, y: 0, width: 800, height: 434)
                    hosting.layoutSubtreeIfNeeded()
                    XCTAssertEqual(hosting.bounds.width, 800)
                    XCTAssertEqual(hosting.bounds.height, 434)
                }
            }
        }
        #endif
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
        defer {
            controller.resetPreferencesToDefaults()
            #if !APP_STORE
            controller.resetBannerDismissalForTesting()
            #endif
        }
        controller.automaticallyChecksForUpdates = false
        XCTAssertFalse(controller.automaticallyDownloadsUpdates)
        controller.resetPreferencesToDefaults()
        XCTAssertTrue(controller.automaticallyChecksForUpdates)
        XCTAssertTrue(controller.automaticallyDownloadsUpdates)

        controller.dismissReadyBanner()
        XCTAssertTrue(controller.isReadyToInstallBannerDismissed)
    }
}

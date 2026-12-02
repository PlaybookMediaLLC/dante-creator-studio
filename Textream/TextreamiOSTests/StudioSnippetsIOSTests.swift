//
//  StudioSnippetsIOSTests.swift
//  TextreamiOSTests
//
//  iOS / iPadOS Swift 6 unit tests for Issue #30:
//  - PromptTextView locked display text 1:1 UTF-16 parity & PromptUITextView pooled card layout
//  - BracketCueTextStyling amber locked-block highlights & stage cue exclusion
//  - AppModel snippet CRUD, persistence, CloudKit sync, and LAN legacy compatibility
//  - Cross-platform parity for StudioSnippet, SlashCommandDetector, and TakeTimelineRecorder
//

import Foundation
import Testing
import UIKit
@testable import TextreamiOS

@MainActor
private final class MockSnippetsLANBridge: LANScriptSyncBridge {
    var isLANSyncReady: Bool = true
    var connectedHostDisplayName: String? = "Studio Mac"
    var remoteScriptsToReturn: [DanteScript] = []
    var remoteSnippetsToReturn: [StudioSnippet]? = nil
    private(set) var lastSentSnippets: [StudioSnippet] = []

    func syncScripts(localScripts: [DanteScript]) async throws -> [DanteScript] {
        remoteScriptsToReturn
    }

    func syncLibrary(
        localScripts: [DanteScript],
        localSnippets: [StudioSnippet]
    ) async throws -> (scripts: [DanteScript], snippets: [StudioSnippet]?) {
        lastSentSnippets = localSnippets
        return (scripts: remoteScriptsToReturn, snippets: remoteSnippetsToReturn)
    }
}

@Suite("Studio snippets & locked blocks (iOS)")
struct StudioSnippetsIOSTests {

    @MainActor
    @Test
    func lockedDisplayTextPreservesExactUTF16LengthAndInsertsParagraphBreaks() {
        let raw = "Intro line. [LOCKED: Today's video is sponsored by Acme.] Outro line."
        let prompt = PromptScript(raw)
        let display = PromptTextView.Coordinator.buildLockedDisplayText(for: prompt)

        #expect((display as NSString).length == (prompt.text as NSString).length)
        #expect(prompt.lockedBlockNSRanges.count == 1)

        let nsDisplay = display as NSString
        let lockedRange = prompt.lockedBlockNSRanges[0]
        #expect(lockedRange.location > 0)
        #expect(nsDisplay.character(at: lockedRange.location - 1) == 0x0A) // '\n'
        let end = NSMaxRange(lockedRange)
        #expect(end < nsDisplay.length)
        #expect(nsDisplay.character(at: end) == 0x0A) // '\n'
    }

    @MainActor
    @Test
    func promptUITextViewAppliesParagraphZeroHeadroomAndPoolsLockedCardViews() {
        let raw = "[LOCKED: Opening sponsor block right at paragraph zero.]\n\nMain body paragraph.\n\n[LOCKED: Closing legal disclosure.]"
        let prompt = PromptScript(raw)

        let textView = PromptUITextView(usingTextLayoutManager: false)
        textView.frame = CGRect(x: 0, y: 0, width: 390, height: 640)
        textView.font = UIFont.systemFont(ofSize: 28, weight: .semibold)
        textView.baseLineHeight = textView.font?.lineHeight ?? 34
        textView.lockedStyleFontSize = 28
        textView.lockedBlockNSRanges = prompt.lockedBlockNSRanges
        textView.attributedText = NSAttributedString(
            string: PromptTextView.Coordinator.buildLockedDisplayText(for: prompt),
            attributes: [.font: UIFont.systemFont(ofSize: 28, weight: .semibold)]
        )
        textView.layoutIfNeeded()

        let expectedTokens = DanteLockedBlockStyle.overlay(
            fontSize: 28,
            containerWidth: 390,
            isDarkSurface: true,
            isTranslucentSurface: true,
            increaseContrast: UIAccessibility.isDarkerSystemColorsEnabled
        )
        #expect(textView.textContainerInset.top >= expectedTokens.headerHeight + 6)
        #expect(textView.lockedCardOverlayViewsCount == 2)

        // Removing locked blocks hides pooled views cleanly without crashing
        textView.lockedBlockNSRanges = []
        textView.setNeedsLayout()
        textView.layoutIfNeeded()
        #expect(textView.lockedCardOverlayViewsCount == 0)
    }

    @MainActor
    @Test
    func bracketCueTextStylingHighlightsLockedBlocksWithoutTreatingOuterDelimitersAsCues() {
        let raw = "Intro [LOCKED: Read verbatim [pause 2s] now.] [smile]"
        let attributed = NSMutableAttributedString(string: raw)
        BracketCueTextStyling.apply(
            to: attributed,
            font: UIFont.systemFont(ofSize: 17)
        )

        // Cue ranges include nested `[pause 2s]` and trailing `[smile]`, NOT `[LOCKED: ...]`
        let cueRanges = BracketCueTextStyling.ranges(in: raw)
        let nsRaw = raw as NSString
        let cueStrings = cueRanges.map { nsRaw.substring(with: $0) }
        #expect(cueStrings == ["[pause 2s]", "[smile]"])

        // Locked content range receives amber wash background color
        let lockedWordRange = nsRaw.range(of: "Read verbatim")
        let bg = attributed.attribute(.backgroundColor, at: lockedWordRange.location, effectiveRange: nil) as? UIColor
        #expect(bg != nil)
    }

    @MainActor
    @Test
    func appModelSeedsPersistsAndSyncsStudioSnippetsAcrossCloudAndLAN() async throws {
        let suiteName = "dante.ios.snippets.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteIOSSnippets-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let cloud = InMemoryScriptSyncTransport()
        let lanBridge = MockSnippetsLANBridge()
        let model = AppModel(
            defaults: defaults,
            filePersistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: cloud),
            lanSyncBridge: lanBridge
        )
        model.iCloudSyncEnabled = true
        model.lanSyncEnabled = true

        // 4 built-in starter templates seeded on clean launch
        #expect(model.snippets.count == 4)
        #expect(model.outboundSnippetsForSync.isEmpty)

        // Create a custom locked snippet
        let created = model.createSnippet(
            trigger: "midroll",
            title: "Mid-Roll Sponsor",
            body: "Use code CREATOR20 for 20% off.",
            isLocked: true
        )
        guard case .success(let snippet) = created else {
            Issue.record("Expected snippet creation to succeed")
            return
        }
        #expect(model.snippets.count == 5)
        #expect(model.outboundSnippetsForSync.contains { $0.id == snippet.id })

        // Sync to CloudKit pushes custom snippet while excluding untouched starters
        await model.syncWithCloud()
        let cloudSnippets = try await cloud.fetchAllSnippets()
        #expect(cloudSnippets.count == 1)
        #expect(cloudSnippets.first?.id == snippet.id)

        // LAN sync with legacy Mac (`snippets == nil`) preserves local snippets
        lanBridge.remoteSnippetsToReturn = nil
        await model.syncScripts()
        #expect(model.snippets.count == 5)

        // LAN sync receiving a remote Mac snippet merges cleanly
        let macSnippet = StudioSnippet(trigger: "outro", title: "Mac Outro", body: "See you next week!", isLocked: false)
        lanBridge.remoteSnippetsToReturn = [macSnippet]
        await model.syncScripts()
        #expect(model.snippets.contains { $0.id == macSnippet.id })

        // Soft-delete removes snippet from visible list
        model.deleteSnippet(id: snippet.id)
        #expect(!model.snippets.contains { $0.id == snippet.id })
    }

    @Test
    func sharedSnippetSlashAndSponsorMarkerParityOnIOS() {
        let match = SlashCommandDetector.activeMatch(in: "Start /sp", caretUTF16Location: 9)
        #expect(match == SlashCommandMatch(query: "sp", utf16Range: NSRange(location: 6, length: 3)))

        let raw = "Hello [LOCKED: Sponsored verbatim read.] Goodbye."
        let prompt = PromptScript(raw)
        #expect(prompt.lockedBlocks.count == 1)
        #expect(prompt.words.filter { $0.isLocked && !$0.isAnnotation }.count == 3)

        let spoken = prompt.words.filter { !$0.isAnnotation }
        var recorder = TakeTimelineRecorder(script: prompt)
        recorder.markStart(at: 10.0)
        recorder.recordProgress(characterOffset: spoken[1].characterRange.upperBound, at: 12.0)
        let record = recorder.makeRecord(at: 14.0, scriptTitle: "iOS Take", targetWPM: 150)
        #expect(record.markers.contains { $0.kind == .sponsorRead && $0.label == "Sponsor Read" })
    }
}

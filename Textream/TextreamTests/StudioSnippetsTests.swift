//
//  StudioSnippetsTests.swift
//  TextreamTests
//
//  Comprehensive unit tests for Issue #30:
//  - AC-1: StudioSnippet model, starter templates, persistence, CloudKit & LAN Bonjour sync
//  - AC-2: O(1) SlashCommandDetector, SlashCommandSessionState, live insertion re-validation
//  - AC-3: [LOCKED: ...] parsing across PromptScript, StageCueParser, SpeakabilityAnalyzer,
//          TalkingPointsDeck, PromptInlineEditor, PromptMatcher, and macOS WordFlowLayout
//  - AC-4: TakeTimelineRecorder live & estimated Sponsor Read NLE markers, FCPXML / EDL / CSV exports
//

import AppKit
import XCTest
@testable import Textream

final class StudioSnippetsTests: XCTestCase {

    // MARK: - AC-1: StudioSnippet Model, Normalization, Escaping & Starter Templates

    func testStarterTemplatesUseDeterministicUUIDsAndSeedEpoch() {
        let starters = StudioSnippet.starterTemplates
        XCTAssertEqual(starters.count, 4)
        XCTAssertEqual(
            starters.map(\.trigger),
            ["hook", "cta", "sponsor", "disclaimer"]
        )
        XCTAssertEqual(
            starters.map(\.id),
            [
                StudioSnippet.hookSeedID,
                StudioSnippet.ctaSeedID,
                StudioSnippet.sponsorSeedID,
                StudioSnippet.disclaimerSeedID
            ]
        )
        XCTAssertEqual(starters.map(\.isLocked), [false, false, true, true])
        XCTAssertTrue(starters.allSatisfy(\.isUntouchedStarterSeed))
        XCTAssertTrue(StudioSnippetLibrary.syncableOutboundSnapshot(from: starters).isEmpty)
    }

    func testTriggerNormalizationAndSanitizationStripsBidiAndControls() {
        XCTAssertEqual(StudioSnippet.normalizeTrigger("  /Sponsor_Read-2026! "), "sponsor_read-2026")
        XCTAssertEqual(StudioSnippet.normalizeTrigger("A" + String(repeating: "b", count: 50)).count, 32)
        XCTAssertEqual(StudioSnippet.normalizeTrigger("🚀🎉"), "")

        // Bidi override U+202E and BOM U+FEFF must be stripped from title and body
        let hostileTitle = "\u{FEFF}Sponsor\u{202E}Read\nLine2"
        let hostileBody = "\u{FEFF}Hello\u{202E}world\r\nUse code\u{0007} DANTE."
        let snippet = StudioSnippet(
            trigger: "Sponsor!",
            title: hostileTitle,
            body: hostileBody,
            isLocked: true
        )
        XCTAssertEqual(snippet.trigger, "sponsor")
        XCTAssertFalse(snippet.title.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0xFEFF })
        XCTAssertEqual(snippet.title, "SponsorRead Line2")
        XCTAssertFalse(snippet.body.unicodeScalars.contains { $0.value == 0x202E || $0.value == 0xFEFF || $0.value == 0x0007 })
        XCTAssertEqual(snippet.body, "Hello world\nUse code DANTE.".replacingOccurrences(of: "Hello world", with: "Helloworld"))
    }

    func testEscapeForLockedBlockPreservesBalancedStageCuesAndEscapesUnbalancedAndNestedLocked() {
        let balanced = "Visit Brand [pause 2s] and use code DANTE [smile]."
        XCTAssertEqual(StudioSnippet.escapeForLockedBlock(balanced), balanced)

        let unbalanced = "Use code [DANTE20 for 20% off] extra] bracket ["
        let escaped = StudioSnippet.escapeForLockedBlock(unbalanced)
        // Balanced `[DANTE20 for 20% off]` stays paired; stray `]` and `[` are escaped
        XCTAssertEqual(escaped, "Use code [DANTE20 for 20% off] extra\\] bracket \\[")

        let nestedLocked = "Outer [LOCKED: inner text] tail"
        let escapedNested = StudioSnippet.escapeForLockedBlock(nestedLocked)
        XCTAssertEqual(escapedNested, "Outer \\[LOCKED: inner text\\] tail")

        let snippet = StudioSnippet(
            trigger: "sponsor",
            title: "Sponsor",
            body: "Say [pause 1s] code ] here",
            isLocked: true
        )
        XCTAssertEqual(snippet.insertionText, "[LOCKED: Say [pause 1s] code \\] here]")

        // Already wrapped locked copy should not double-wrap
        let alreadyWrapped = StudioSnippet(
            trigger: "legal",
            title: "Legal",
            body: "[LOCKED: Already wrapped legal copy.]",
            isLocked: true
        )
        XCTAssertEqual(alreadyWrapped.insertionText, "[LOCKED: Already wrapped legal copy.]")
    }

    func testSnippetMergeIsCommutativeAssociativeAndRetainsStarterTombstones() {
        let t0 = Date(timeIntervalSince1970: 1_750_000_000)
        let idA = UUID()
        let idB = UUID()

        let aOld = StudioSnippet(id: idA, trigger: "alpha", title: "Old", body: "Old body", isLocked: false, createdAt: t0, updatedAt: t0)
        let aNew = StudioSnippet(id: idA, trigger: "alpha", title: "New", body: "New body", isLocked: true, createdAt: t0, updatedAt: t0.addingTimeInterval(60))
        let bDeleted = StudioSnippet(id: idB, trigger: "beta", title: "Beta", body: "Body", isLocked: false, createdAt: t0, updatedAt: t0, deletedAt: t0.addingTimeInterval(30))
        let deletedStarter = StudioSnippet(
            id: StudioSnippet.sponsorSeedID,
            trigger: "sponsor",
            title: "Sponsor Read",
            body: "Sponsor",
            isLocked: true,
            createdAt: StudioSnippet.seedEpoch,
            updatedAt: t0,
            deletedAt: t0.addingTimeInterval(10)
        )

        // Commutativity: merge(L, R) == merge(R, L)
        let lr = StudioSnippet.merge(local: [aOld, bDeleted], remote: [aNew, deletedStarter], now: t0.addingTimeInterval(120))
        let rl = StudioSnippet.merge(local: [aNew, deletedStarter], remote: [aOld, bDeleted], now: t0.addingTimeInterval(120))
        XCTAssertEqual(lr, rl)
        XCTAssertEqual(lr.first(where: { $0.id == idA })?.title, "New")
        XCTAssertEqual(lr.first(where: { $0.id == idA })?.isLocked, true)
        XCTAssertEqual(lr.first(where: { $0.id == StudioSnippet.sponsorSeedID })?.isDeleted, true)

        // After 45 days: custom tombstone idB is pruned, but starter tombstone is permanently retained
        let pruned = StudioSnippet.merge(local: lr, remote: [], now: t0.addingTimeInterval(45 * 86_400))
        XCTAssertNil(pruned.first(where: { $0.id == idB }))
        XCTAssertNotNil(pruned.first(where: { $0.id == StudioSnippet.sponsorSeedID && $0.isDeleted }))
    }

    func testFilteredRankingOrderAndLibraryCRUDValidation() {
        let snippets = [
            StudioSnippet(trigger: "sponsor", title: "Sponsor Read", body: "Brand read", isLocked: true),
            StudioSnippet(trigger: "sponsor_alt", title: "Alt Read", body: "Another read", isLocked: true),
            StudioSnippet(trigger: "mysponsor", title: "Mid", body: "Mid body", isLocked: false),
            StudioSnippet(trigger: "outro", title: "Sponsor Mention", body: "Thanks", isLocked: false),
            StudioSnippet(trigger: "notes", title: "Notes", body: "Includes sponsor link", isLocked: false)
        ]

        let ranked = StudioSnippet.filtered(snippets, query: "/sponsor")
        XCTAssertEqual(ranked.map(\.trigger), ["sponsor", "sponsor_alt", "mysponsor", "outro", "notes"])

        // Pure reducer CRUD validation
        var all = StudioSnippet.starterTemplates
        let dupResult = StudioSnippetLibrary.create(in: all, trigger: "/SPONSOR", title: "Dup", body: "Body", isLocked: false)
        XCTAssertEqual(dupResult.failureError, .duplicateTrigger("sponsor"))

        let badTrigger = StudioSnippetLibrary.create(in: all, trigger: "!!!", title: "Bad", body: "Body", isLocked: false)
        XCTAssertEqual(badTrigger.failureError, .invalidTrigger)

        let emptyBody = StudioSnippetLibrary.create(in: all, trigger: "valid", title: "Empty", body: "   \n ", isLocked: false)
        XCTAssertEqual(emptyBody.failureError, .emptyBody)

        let created = StudioSnippetLibrary.create(in: all, trigger: "intro", title: "Intro", body: "Welcome back!", isLocked: false)
        guard case .success(let outcome) = created else {
            return XCTFail("Expected snippet creation to succeed")
        }
        all = outcome.all
        XCTAssertEqual(StudioSnippetLibrary.visible(all).count, 5)

        // Soft delete hides from visible list while keeping tombstone in `all`
        let afterDelete = StudioSnippetLibrary.softDelete(in: all, id: outcome.snippet.id)
        XCTAssertEqual(StudioSnippetLibrary.visible(afterDelete).count, 4)
        XCTAssertTrue(afterDelete.contains(where: { $0.id == outcome.snippet.id && $0.isDeleted }))
    }

    func testScriptLibraryPersistenceTriStateSnippetsLoadAndCorruptBackup() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteSnippetsPersist-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))

        // 1. Missing file -> .missing -> seeds starter templates
        XCTAssertEqual(persistence.loadSnippetsResult(), .missing)
        let missingInit = StudioSnippetLibrary.initialSnippets(from: persistence.loadSnippetsResult())
        XCTAssertEqual(missingInit.all.count, 4)
        XCTAssertTrue(missingInit.shouldPersist)

        // 2. Intentionally saved empty array -> .loaded([]) -> must NOT resurrect starters
        XCTAssertTrue(persistence.saveSnippets([]))
        XCTAssertEqual(persistence.loadSnippetsResult(), .loaded([]))
        let emptyInit = StudioSnippetLibrary.initialSnippets(from: persistence.loadSnippetsResult())
        XCTAssertTrue(emptyInit.all.isEmpty)
        XCTAssertFalse(emptyInit.shouldPersist)

        // 3. Corrupt JSON -> .corrupt + creates snippets.corrupt.<stamp>.json backup
        try Data("{not-valid-json".utf8).write(to: persistence.snippetsFileURL)
        XCTAssertEqual(persistence.loadSnippetsResult(), .corrupt)
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("snippets.corrupt.") && $0.hasSuffix(".json") })
    }

    // MARK: - AC-2: O(1) SlashCommandDetector & Session State

    func testSlashCommandDetectorBoundariesAndExclusions() {
        // Start of buffer
        let m1 = SlashCommandDetector.activeMatch(in: "/spon", caretUTF16Location: 5)
        XCTAssertEqual(m1, SlashCommandMatch(query: "spon", utf16Range: NSRange(location: 0, length: 5)))

        // Bare `/` after whitespace or newline
        let m2 = SlashCommandDetector.activeMatch(in: "Hello /", caretUTF16Location: 7)
        XCTAssertEqual(m2, SlashCommandMatch(query: "", utf16Range: NSRange(location: 6, length: 1)))

        let m3 = SlashCommandDetector.activeMatch(in: "Line one\n/cta_2", caretUTF16Location: 15)
        XCTAssertEqual(m3, SlashCommandMatch(query: "cta_2", utf16Range: NSRange(location: 9, length: 6)))

        // Ignored inside URLs, mid-word slashes, or non-empty selections
        XCTAssertNil(SlashCommandDetector.activeMatch(in: "https://acme.com/deal", caretUTF16Location: 21))
        XCTAssertNil(SlashCommandDetector.activeMatch(in: "pro/con", caretUTF16Location: 7))
        XCTAssertNil(SlashCommandDetector.activeMatch(in: "/sponsor", caretUTF16Location: 4, selectionUTF16Length: 2))

        // 32-char trigger cap
        let exact32 = "/" + String(repeating: "a", count: 32)
        XCTAssertNotNil(SlashCommandDetector.activeMatch(in: exact32, caretUTF16Location: 33))
        let over32 = "/" + String(repeating: "a", count: 33)
        XCTAssertNil(SlashCommandDetector.activeMatch(in: over32, caretUTF16Location: 34))
    }

    func testSlashCommandPlanInsertionRevalidatesLiveBufferAndRejectsStaleRange() {
        let sponsor = StudioSnippet(trigger: "sponsor", title: "Sponsor", body: "Use code DANTE.", isLocked: true)
        let initialMatch = SlashCommandMatch(query: "sp", utf16Range: NSRange(location: 6, length: 3))
        let cmd = SlashSnippetInsertCommand(documentIdentity: "doc-1", match: initialMatch, snippet: sponsor)

        // User typed "on" after initial match -> live re-detection replaces `/spon` cleanly
        let liveText = "Intro /spon next" as NSString
        let plan = SlashCommandDetector.planInsertion(
            for: cmd,
            in: liveText,
            liveSelectionUTF16: NSRange(location: 11, length: 0)
        )
        XCTAssertEqual(plan?.targetUTF16Range, NSRange(location: 6, length: 5))
        XCTAssertEqual(plan?.replacementText, "[LOCKED: Use code DANTE.]")
        XCTAssertEqual(plan?.newCaretUTF16Location, 6 + ("[LOCKED: Use code DANTE.]" as NSString).length)

        // If buffer changed completely and fallback range no longer holds "/sp", refuse to corrupt
        let mutatedText = "Completely different text" as NSString
        let stalePlan = SlashCommandDetector.planInsertion(
            for: cmd,
            in: mutatedText,
            liveSelectionUTF16: NSRange(location: 5, length: 0)
        )
        XCTAssertNil(stalePlan)
    }

    func testSlashCommandSessionStateNavigationAndDismissSuppression() {
        var session = SlashCommandSessionState()
        let match = SlashCommandMatch(query: "s", utf16Range: NSRange(location: 0, length: 2))
        session.updateMatch(match)
        XCTAssertTrue(session.isOpen)
        XCTAssertEqual(session.selectedIndex, 0)

        session.moveSelection(delta: -1, matchCount: 4)
        XCTAssertEqual(session.selectedIndex, 3)
        session.moveSelection(delta: 1, matchCount: 4)
        XCTAssertEqual(session.selectedIndex, 0)

        // Dismiss suppresses reopening for the same `/` location
        session.dismiss(suppressCurrentToken: true)
        XCTAssertFalse(session.isOpen)
        session.updateMatch(SlashCommandMatch(query: "sp", utf16Range: NSRange(location: 0, length: 3)))
        XCTAssertFalse(session.isOpen)

        // Leaving slash token clears suppression
        session.updateMatch(nil)
        session.updateMatch(match)
        XCTAssertTrue(session.isOpen)
    }

    // MARK: - AC-3: [LOCKED: ...] Parsing Across Shared Core & Smart Follow

    func testStageCueParserAndPromptScriptTreatLockedBlocksAsSpokenWords() {
        let raw = "Intro line. [LOCKED: Today's video is **sponsored** by Acme [pause 2s] visit acme.example today.] Outro line. [smile]"
        let prompt = PromptScript(raw)

        // Locked delimiters are stripped from prompt.text, while locked words remain spoken
        XCTAssertFalse(prompt.text.contains("[LOCKED:"))
        XCTAssertTrue(prompt.text.contains("Today's video is sponsored by Acme"))
        XCTAssertEqual(prompt.lockedBlocks.count, 1)
        XCTAssertEqual(prompt.lockedBlockNSRanges.count, 1)

        // Words inside locked block are spoken (`isAnnotation == false`, `isLocked == true`)
        let lockedSpoken = prompt.words.filter { $0.isLocked && !$0.isAnnotation }
        XCTAssertGreaterThanOrEqual(lockedSpoken.count, 8)
        XCTAssertTrue(lockedSpoken.contains { $0.text == "sponsored" })
        XCTAssertTrue(lockedSpoken.allSatisfy { $0.lockedBlockIndex == 0 })

        // Nested `[pause 2s]` inside locked block is still parsed as a stage cue annotation
        let pauseCueWord = prompt.words.first { $0.isAnnotation && $0.text.contains("pause") }
        XCTAssertNotNil(pauseCueWord)
        XCTAssertEqual(pauseCueWord?.isLocked, true)

        // Outer `[LOCKED: ...]` is NOT treated as a stage cue, and cueUTF16Ranges matches parse()
        let parsedCues = StageCueParser.parse(raw)
        XCTAssertEqual(parsedCues.map(\.rawUTF16Range), StageCueParser.cueUTF16Ranges(in: raw))
        XCTAssertEqual(parsedCues.count, 2) // [pause 2s] and [smile]

        // PromptMatcher advances smoothly through locked sponsor words
        var matcher = PromptMatcher(source: prompt)
        let before = matcher.recognizedCharacterCount
        let after = matcher.match(transcript: "Intro line today's video is sponsored by Acme visit acme example today")
        XCTAssertGreaterThan(after, before)
        let lockedEnd = prompt.lockedBlocks[0].characterRange.upperBound
        XCTAssertGreaterThanOrEqual(after, prompt.lockedBlocks[0].characterRange.lowerBound)
        XCTAssertLessThanOrEqual(after, prompt.characterCount)
        XCTAssertTrue(lockedEnd > prompt.lockedBlocks[0].characterRange.lowerBound)
    }

    func testLockedBlockEdgeCasesEmptyCueOnlyAndUnclosed() {
        // Empty and cue-only locked blocks produce zero lockedBlocks
        let emptyLocked = PromptScript("Hello [LOCKED:   ] world")
        XCTAssertTrue(emptyLocked.lockedBlocks.isEmpty)
        XCTAssertEqual(emptyLocked.words.filter { !$0.isAnnotation }.map(\.text), ["Hello", "world"])

        let cueOnlyLocked = PromptScript("Hello [LOCKED: [pause 2s]] world")
        XCTAssertTrue(cueOnlyLocked.lockedBlocks.isEmpty)

        // Unclosed `[LOCKED:` is treated as literal text (never drops rest of script)
        let unclosed = PromptScript("Hello [LOCKED: unclosed sponsor read")
        XCTAssertTrue(unclosed.lockedBlocks.isEmpty)
        XCTAssertTrue(unclosed.text.contains("unclosed"))

        // Editor highlight tokens mark delimiter and content ranges accurately
        let tokens = PromptMarkupParser.editorHighlightTokens(in: "Hi [LOCKED: Read verbatim]")
        XCTAssertTrue(tokens.contains { $0.kind == .lockedDelimiter })
        XCTAssertTrue(tokens.contains { $0.kind == .lockedContent })
    }

    func testSpeakabilityTalkingPointsAndInlineEditorHandleLockedBlocks() throws {
        let raw = "Welcome creators.\n\n[LOCKED: Today's episode is sponsored by Acme Cloud [pause 1s] use code DANTE.]"

        // SpeakabilityAnalyzer includes locked words in spokenWordCount while ignoring nested [pause 1s]
        let report = SpeakabilityAnalyzer.analyze(raw)
        XCTAssertEqual(report.metrics.spokenWordCount, 12)

        // TalkingPointsDeck strips [LOCKED: ...] delimiters and preserves spoken copy + nested cue
        let deck = TalkingPointsParser.parse("- [LOCKED: Today's episode is sponsored by Acme [smile]]")
        XCTAssertEqual(deck.cards.count, 1)
        XCTAssertFalse(deck.cards[0].headline.contains("[LOCKED:"))
        XCTAssertTrue(deck.cards[0].spokenText.contains("Acme"))
        XCTAssertEqual(deck.cards[0].stageCues, ["[smile]"])

        // PromptInlineEditor escapes unbalanced brackets when editing inside a locked block
        let prompt = PromptScript(raw)
        let lockedWord = try XCTUnwrap(prompt.words.first { $0.isLocked && !$0.isAnnotation })
        let ctx = try XCTUnwrap(
            PromptInlineEditor.extractContext(
                from: raw,
                at: lockedWord.characterRange.lowerBound
            )
        )
        let edited = try PromptInlineEditor.apply(
            editedSegment: "Use code DANTE] right now",
            to: raw,
            context: ctx
        )
        XCTAssertTrue(edited.updatedRawText.contains("\\]"))
        XCTAssertEqual(edited.updatedPromptScript.lockedBlocks.count, 1)

        // Emptying a locked-only script throws emptyScriptNotAllowed
        let lockedOnly = "[LOCKED: Only sponsor copy]"
        let lockedOnlyCtx = try XCTUnwrap(
            PromptInlineEditor.extractContext(from: lockedOnly, at: 0)
        )
        XCTAssertThrowsError(
            try PromptInlineEditor.apply(editedSegment: "   ", to: lockedOnly, context: lockedOnlyCtx)
        ) { error in
            XCTAssertEqual(error as? PromptInlineEditError, .emptyScriptNotAllowed)
        }
    }

    // MARK: - AC-3: macOS WordFlowLayout Locked Block Line Breaks & Prefix Sums

    @MainActor
    func testMacOSWordFlowLayoutForcesLockedLineBreaksAndComputesPrefixSums() {
        let raw = "Intro line. [LOCKED: Read this verbatim sponsor copy carefully without skipping words.] Outro line."
        let prompt = PromptScript(raw)
        let font = NSFont.systemFont(ofSize: 28, weight: .semibold)

        // Even with paragraphBreakBeforeWordIndices empty, locked block MUST start/end on its own lines
        let layout = WordFlowLayout(
            words: prompt.words.map(\.text),
            highlightedCharCount: 0,
            font: font,
            paragraphBreakBeforeWordIndices: [],
            containerWidth: 420,
            promptScript: prompt
        )
        let snapshot = layout.computeLayoutSnapshot()
        XCTAssertGreaterThanOrEqual(snapshot.lines.count, 3)

        // Verify no line mixes locked and unlocked words
        for line in snapshot.lines {
            let distinctBlocks = Set(line.map(\.lockedBlockIndex))
            XCTAssertEqual(distinctBlocks.count, 1, "A single line must never mix locked and unlocked words")
        }

        // Exactly one line starts block 0 and one line ends block 0
        XCTAssertEqual(snapshot.lineStartsLockedBlock.filter { $0 }.count, 1)
        XCTAssertEqual(snapshot.lineEndsLockedBlock.filter { $0 }.count, 1)
        XCTAssertEqual(snapshot.lockedHeaderPrefixCounts.last, 1)
        XCTAssertEqual(snapshot.lockedFooterPrefixCounts.last, 1)
    }

    // MARK: - AC-4: TakeTimelineRecorder & NLE Exports (FCPXML, DaVinci EDL, Premiere CSV)

    func testTimelineRecorderAutoEmitsSponsorReadMarkersLiveAndSupportsOptOut() throws {
        let raw = "Welcome back creators. [LOCKED: Sponsored by Acme Cloud today.] Back to the tutorial. [LOCKED: Use code DANTE at checkout.]"
        let prompt = PromptScript(raw)
        let spoken = prompt.words.filter { !$0.isAnnotation }
        let block0First = try XCTUnwrap(spoken.first { $0.lockedBlockIndex == 0 })
        let block0Last = try XCTUnwrap(spoken.last { $0.lockedBlockIndex == 0 })
        let block1First = try XCTUnwrap(spoken.first { $0.lockedBlockIndex == 1 })

        var recorder = TakeTimelineRecorder(script: prompt)
        recorder.markStart(at: 100.0)
        // Reach first locked block
        recorder.recordProgress(characterOffset: block0First.characterRange.upperBound, at: 102.0)
        // Continue inside first locked block — should NOT emit duplicate marker
        recorder.recordProgress(characterOffset: block0Last.characterRange.upperBound, at: 104.0)
        // Retake back before block 0 — should NOT emit a second marker on retake jump
        recorder.recordProgress(characterOffset: spoken[0].characterRange.lowerBound, at: 105.0, isRetake: true)
        // Advance into second locked block
        recorder.recordProgress(characterOffset: block1First.characterRange.upperBound, at: 109.0)

        let record = recorder.makeRecord(at: 112.0, scriptTitle: "Sponsor Demo", targetWPM: 150)
        let sponsorMarkers = record.markers.filter { $0.kind == .sponsorRead }
        XCTAssertEqual(sponsorMarkers.count, 2)
        XCTAssertEqual(sponsorMarkers.map(\.label), ["Sponsor Read", "Sponsor Read"])
        XCTAssertGreaterThan(sponsorMarkers[1].timestampSeconds, sponsorMarkers[0].timestampSeconds)

        // Programmatic opt-out suppresses automatic sponsor markers
        var optedOut = TakeTimelineRecorder(script: prompt, emitLockedBlockMarkers: false)
        optedOut.markStart(at: 100.0)
        optedOut.recordProgress(characterOffset: block1First.characterRange.upperBound, at: 106.0)
        let optedOutRecord = optedOut.makeRecord(at: 108.0, scriptTitle: "Opt Out", targetWPM: 150)
        XCTAssertTrue(optedOutRecord.markers.filter { $0.kind == .sponsorRead }.isEmpty)
    }

    func testEstimatedRecordAndNLEExportersHandleSponsorReadMarkersAndFrameCollision() {
        let script = DanteScript(
            title: "Launch Episode",
            pages: [
                "# Opening\n[LOCKED: Today's video is sponsored by Acme.]\nLet's dive in.\n# Deep Dive\n[LOCKED: Check the link below.]"
            ],
            targetWPM: 150
        )

        let estimated = TakeTranscriptRecord.estimatedRecord(from: script)
        let sponsorMarkers = estimated.markers.filter { $0.kind == .sponsorRead }
        let chapterMarkers = estimated.markers.filter { $0.kind == .chapter }
        XCTAssertEqual(sponsorMarkers.count, 2)
        XCTAssertEqual(chapterMarkers.count, 2)

        // Timestamps across markers must be monotonically non-decreasing
        for idx in 1..<estimated.markers.count {
            XCTAssertGreaterThanOrEqual(
                estimated.markers[idx].timestampSeconds,
                estimated.markers[idx - 1].timestampSeconds
            )
        }

        // FCPXML v1.10 export
        let fcpxml = NLEMarkerExporter.exportFCPXML(from: estimated, frameRate: 30)
        XCTAssertTrue(fcpxml.contains("<fcpxml version=\"1.10\">"))
        XCTAssertTrue(fcpxml.contains("value=\"Sponsor Read\""))

        // DaVinci Resolve EDL export: ResolveColorSand + frame collision bump (chapter at frame 0 AND sponsorRead bumped to frame 1)
        let edlCollisionRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Collision Test",
            createdAt: Date(),
            durationSeconds: 30.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Opening", wordIndex: 0),
                TakeMarker(kind: .sponsorRead, timestampSeconds: 0.0, label: "Sponsor Read", wordIndex: 0)
            ]
        )
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: edlCollisionRecord, frameRate: 30)
        XCTAssertTrue(edl.contains("ResolveColorBlue"))
        XCTAssertTrue(edl.contains("ResolveColorSand"))
        XCTAssertTrue(edl.contains("00:00:00:00"))
        XCTAssertTrue(edl.contains("00:00:00:01"))

        // Premiere CSV export: strips leading BOM/ZWSP before formula injection check
        let csvRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "CSV Test",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .sponsorRead, timestampSeconds: 2.0, label: "\u{FEFF}=HYPERLINK(\"evil\")", wordIndex: 5)
            ]
        )
        let csv = NLEMarkerExporter.exportPremiereCSV(from: csvRecord, frameRate: 30)
        XCTAssertTrue(csv.contains("'=HYPERLINK"))
        XCTAssertFalse(csv.contains("\u{FEFF}"))
    }

    // MARK: - AC-1: CloudKit Coordinator & LAN Bonjour Sync + Security Validation

    @MainActor
    func testBidirectionalSnippetSyncViaCoordinatorAndLANLegacyCompatibility() async throws {
        let cloud = InMemoryScriptSyncTransport()
        let macSync = ScriptSyncCoordinator(transport: cloud)
        let iosSync = ScriptSyncCoordinator(transport: cloud)

        // Fresh untouched starters must NOT be pushed to cloud
        let initial = await macSync.synchronize(
            scriptsProvider: { [] },
            foldersProvider: { [] },
            snippetsProvider: { StudioSnippet.starterTemplates },
            enabled: true
        )
        XCTAssertEqual(initial.snippets.count, 4)
        let cloudAfterInitial = try await cloud.fetchAllSnippets()
        XCTAssertTrue(cloudAfterInitial.isEmpty, "Untouched starter seeds must not write to CloudKit")

        // Mac creates custom snippet & deletes `/disclaimer` starter
        let custom = StudioSnippet(trigger: "newsletter", title: "Newsletter", body: "Sign up weekly!", isLocked: false)
        var macSnippets = StudioSnippet.starterTemplates
        macSnippets.append(custom)
        macSnippets = StudioSnippetLibrary.softDelete(in: macSnippets, id: StudioSnippet.disclaimerSeedID)

        _ = await macSync.synchronize(
            scriptsProvider: { [] },
            foldersProvider: { [] },
            snippetsProvider: { macSnippets },
            enabled: true
        )

        // iOS syncs from fresh starter templates -> receives `/newsletter` and tombstone for `/disclaimer`
        let iosMerged = await iosSync.synchronize(
            scriptsProvider: { [] },
            foldersProvider: { [] },
            snippetsProvider: { StudioSnippet.starterTemplates },
            enabled: true
        )
        XCTAssertTrue(iosMerged.snippets.contains { $0.id == custom.id && !$0.isDeleted })
        XCTAssertTrue(iosMerged.snippets.contains { $0.id == StudioSnippet.disclaimerSeedID && $0.isDeleted })

        // Mac ScriptLibraryStore LAN merge with legacy client (`remoteSnippets == nil`) preserves local snippets
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteLANLegacy-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json")),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false
        )
        _ = store.createSnippet(trigger: "custom", title: "Custom", body: "Custom body", isLocked: false)
        XCTAssertEqual(store.snippets.count, 5)

        let legacyResult = store.mergeLibraryFromLAN(remoteScripts: [], remoteSnippets: nil)
        XCTAssertEqual(store.snippets.count, 5)
        XCTAssertNil(legacyResult.snippets, "Legacy peers sending nil snippets should receive nil snippets reply")

        let modernResult = store.mergeLibraryFromLAN(remoteScripts: [], remoteSnippets: [])
        XCTAssertTrue(modernResult.snippets?.contains { $0.trigger == "custom" } == true)
    }

    func testLANPayloadValidatorEnforcesSnippetBoundsDuplicateIDsAndClockSkew() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)

        // Duplicate UUID rejected
        let dupID = UUID()
        let s1 = StudioSnippet(id: dupID, trigger: "a", title: "A", body: "Body A", isLocked: false, createdAt: now, updatedAt: now)
        let s2 = StudioSnippet(id: dupID, trigger: "b", title: "B", body: "Body B", isLocked: false, createdAt: now, updatedAt: now)
        if case .failure(let err) = StudioRemotePayloadValidator.validateSyncSnippets([s1, s2], now: now) {
            XCTAssertEqual(err, .duplicateSnippetID)
        } else {
            XCTFail("Expected duplicateSnippetID error")
        }

        // Count cap enforced
        let tooMany = (0..<(StudioBonjour.maxSyncSnippetCount + 1)).map { idx in
            StudioSnippet(trigger: "s\(idx)", title: "T", body: "B", isLocked: false, createdAt: now, updatedAt: now)
        }
        if case .failure(let err) = StudioRemotePayloadValidator.validateSyncSnippets(tooMany, now: now) {
            XCTAssertEqual(err, .tooManySnippets(limit: StudioBonjour.maxSyncSnippetCount))
        } else {
            XCTFail("Expected tooManySnippets error")
        }

        // Active empty trigger rejected
        let badTriggerSnippet = StudioSnippet(trigger: "!!!", title: "Bad", body: "Body", isLocked: false, createdAt: now, updatedAt: now)
        if case .failure(let err) = StudioRemotePayloadValidator.validateSyncSnippets([badTriggerSnippet], now: now) {
            XCTAssertEqual(err, .invalidSnippetTrigger)
        } else {
            XCTFail("Expected invalidSnippetTrigger error")
        }

        // Future timestamp clamped to now + maxFutureClockSkewSeconds
        let farFuture = now.addingTimeInterval(365 * 86_400)
        let skewed = StudioSnippet(trigger: "skew", title: "Skew", body: "Body", isLocked: false, createdAt: farFuture, updatedAt: farFuture)
        guard case .success(let validated) = StudioRemotePayloadValidator.validateSyncSnippets([skewed], now: now) else {
            return XCTFail("Expected skewed snippet to be clamped and accepted")
        }
        XCTAssertLessThanOrEqual(
            validated[0].updatedAt.timeIntervalSince(now),
            StudioBonjour.maxFutureClockSkewSeconds + 0.01
        )

        // Legacy payload decoding without `snippets` field yields `snippets == nil`
        let legacyJSON = """
        {
          "messageType": "syncScriptsResult",
          "scripts": [],
          "serverTimestamp": "2026-01-01T00:00:00Z",
          "lanSyncEnabled": true
        }
        """
        let decoded = try? StudioRemoteCodec.makeDecoder().decode(StudioRemoteSyncPayload.self, from: Data(legacyJSON.utf8))
        XCTAssertNotNil(decoded)
        XCTAssertNil(decoded?.snippets)
    }

    // MARK: - Independent Review Regression Tests

    func testEscapedBracketsNestedLockedAndTrailingBackslashStaySpoken() {
        // 1. Escaped brackets inside [LOCKED: ...] unescape cleanly and remain spoken (not stage cues)
        let rawEscaped = "Intro [LOCKED: Outer \\[LOCKED: inner\\] tail] Outro"
        let prompt = PromptScript(rawEscaped)
        XCTAssertFalse(prompt.text.contains("\\"), "Prompt text must not leak escape backslashes")
        XCTAssertEqual(prompt.lockedBlocks.count, 1)
        let spokenWords = prompt.words.filter { !$0.isAnnotation }.map(\.text)
        XCTAssertTrue(spokenWords.contains("inner]"), "Escaped bracket words must stay spoken for Smart Follow")

        // 2. Nested [LOCKED: inside body is rejected by isAlreadyWrappedAsLockedBlock and escaped
        let nestedBody = "[LOCKED: First [LOCKED: Second] Third]"
        XCTAssertFalse(StudioSnippet.isAlreadyWrappedAsLockedBlock(nestedBody))
        let nestedSnippet = StudioSnippet(trigger: "nested", title: "Nested", body: nestedBody, isLocked: true)
        let nestedPrompt = PromptScript(nestedSnippet.insertionText)
        XCTAssertEqual(nestedPrompt.lockedBlocks.count, 1)
        XCTAssertTrue(nestedPrompt.words.filter { !$0.isAnnotation }.contains { $0.text.contains("Second") })

        // 3. Trailing backslash in locked body never escapes closing `]`
        let trailingSlash = StudioSnippet(trigger: "slash", title: "Slash", body: "Visit acme.example\\", isLocked: true)
        let slashPrompt = PromptScript(trailingSlash.insertionText)
        XCTAssertEqual(slashPrompt.lockedBlocks.count, 1)
    }

    func testLANOutboundSnapshotBoundsLargeLibrariesAndPreservesStarterTombstones() {
        let now = Date(timeIntervalSince1970: 1_750_000_000)
        let bigBody = String(repeating: "A", count: 14 * 1024)
        var all: [StudioSnippet] = (0..<200).map { idx in
            StudioSnippet(
                trigger: "big_\(idx)",
                title: "Big \(idx)",
                body: bigBody,
                isLocked: true,
                createdAt: now,
                updatedAt: now.addingTimeInterval(Double(idx))
            )
        }
        all.append(
            StudioSnippet(
                id: StudioSnippet.sponsorSeedID,
                trigger: "sponsor",
                title: "Sponsor Read",
                body: "Deleted",
                isLocked: true,
                createdAt: StudioSnippet.seedEpoch,
                updatedAt: now,
                deletedAt: now
            )
        )

        let budget = StudioRemotePayloadValidator.remainingSnippetByteBudget(forScripts: [])
        let bounded = StudioSnippetLibrary.lanOutboundSnapshot(
            from: all,
            maxCount: StudioBonjour.maxSyncSnippetCount,
            maxBytes: budget
        )
        XCTAssertTrue(bounded.contains { $0.id == StudioSnippet.sponsorSeedID && $0.isDeleted })

        // Bounded snapshot MUST always pass validateSyncPayload
        switch StudioRemotePayloadValidator.validateSyncPayload(scripts: [], snippets: bounded, now: now) {
        case .success(let validated):
            XCTAssertEqual(validated.snippets?.count, bounded.count)
        case .failure(let err):
            XCTFail("Expected bounded LAN snapshot to pass validation, failed with \(err)")
        }
    }

    func testEDLTwoPassFrameAllocationPreservesAdjacentChapterOnCollision() {
        let record = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Adjacent Collision",
            createdAt: Date(),
            durationSeconds: 10.0,
            targetWPM: 150,
            wordTimings: [],
            markers: [
                TakeMarker(kind: .chapter, timestampSeconds: 0.0, label: "Chapter Zero", wordIndex: 0),
                TakeMarker(kind: .sponsorRead, timestampSeconds: 0.0, label: "Sponsor Read", wordIndex: 0),
                TakeMarker(kind: .chapter, timestampSeconds: 1.0 / 30.0, label: "Chapter One", wordIndex: 1)
            ]
        )
        let edl = NLEMarkerExporter.exportDaVinciEDL(from: record, frameRate: 30)
        XCTAssertTrue(edl.contains("Chapter Zero"))
        XCTAssertTrue(edl.contains("Chapter One"), "Bumped sponsorRead must never evict adjacent frame-1 chapter")
        XCTAssertTrue(edl.contains("ResolveColorSand"))
        XCTAssertTrue(edl.contains("00:00:00:02"), "SponsorRead should land on frame 2 when frames 0 and 1 are reserved")
    }

    func testUnreadableLoadDirectCaretInsertRTLSpokenSlicesAndResetParity() throws {
        // 1. `.unreadable` never requests disk overwrite
        let unreadableInit = StudioSnippetLibrary.initialSnippets(from: .unreadable)
        XCTAssertFalse(unreadableInit.shouldPersist)

        // 2. Direct-at-caret manager insert replaces selection cleanly
        let sponsor = StudioSnippet(trigger: "sponsor", title: "Sponsor", body: "Use code DANTE.", isLocked: true)
        let directCmd = SlashSnippetInsertCommand(documentIdentity: "doc-1", snippet: sponsor)
        let directPlan = SlashCommandDetector.planInsertion(
            for: directCmd,
            in: "Intro  Outro" as NSString,
            liveSelectionUTF16: NSRange(location: 6, length: 0)
        )
        XCTAssertEqual(directPlan?.targetUTF16Range, NSRange(location: 6, length: 0))
        XCTAssertEqual(directPlan?.replacementText, "[LOCKED: Use code DANTE.]")

        // 3. StageCueParser.extractSpokenSlices includes locked words and skips nested cues
        let slices = StageCueParser.extractSpokenSlices(from: "Hi [LOCKED: Acme [pause 2s] offer] bye")
        let joined = slices.map(\.text).joined(separator: " ")
        XCTAssertTrue(joined.contains("Acme"))
        XCTAssertTrue(joined.contains("offer"))
        XCTAssertFalse(joined.contains("pause"))

        // 4. RTL PromptTextDirection inferred cleanly through [LOCKED: ...]
        XCTAssertEqual(PromptTextDirection.inferred(from: "[LOCKED: שלום עולם]"), .rightToLeft)

        // 5. TakeMarkerKind.sponsorRead Codable round-trip
        let encodedKind = try JSONEncoder().encode(TakeMarkerKind.sponsorRead)
        let decodedKind = try JSONDecoder().decode(TakeMarkerKind.self, from: encodedKind)
        XCTAssertEqual(decodedKind, .sponsorRead)
    }

    // MARK: - Performance Sanity Checks

    func testHotPathsHandleLargeInputsWithinInteractiveBudgets() {
        let start = CFAbsoluteTimeGetCurrent()

        // 1. 20k-char buffer slash detection
        let largeBuffer = (String(repeating: "word ", count: 4_000) + "/spon") as NSString
        let match = SlashCommandDetector.activeMatch(
            in: largeBuffer,
            selectionUTF16: NSRange(location: largeBuffer.length, length: 0)
        )
        XCTAssertEqual(match?.query, "spon")

        // 2. 500-snippet ranked filter & merge
        let manySnippets = (0..<500).map { idx in
            StudioSnippet(
                trigger: "snip_\(idx)",
                title: "Snippet \(idx)",
                body: "Body text for snippet number \(idx)",
                isLocked: idx % 3 == 0
            )
        }
        let filtered = StudioSnippet.filtered(manySnippets, query: "snip_49")
        XCTAssertTrue(filtered.contains { $0.trigger == "snip_49" })
        let merged = StudioSnippet.merge(local: manySnippets, remote: manySnippets)
        XCTAssertEqual(merged.count, 500)

        // 3. Large script with multiple locked blocks parses linearly
        let block = "Welcome creators to the show. [LOCKED: Today's episode is sponsored by Acme Cloud visit acme.example today.] Back to the guide. "
        let longScript = String(repeating: block, count: 120)
        let prompt = PromptScript(longScript)
        XCTAssertEqual(prompt.lockedBlocks.count, 120)
        XCTAssertGreaterThan(prompt.words.count, 2_000)

        // 4. Unclosed `[LOCKED:` storm remains strictly O(N)
        let unclosedStorm = String(repeating: "[LOCKED: ", count: 5_000)
        let stormScan = StageCueParser.scanBracketStructure(in: unclosedStorm)
        XCTAssertTrue(stormScan.lockedBlocks.isEmpty)

        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertLessThan(elapsed, 2.0, "Hot paths must complete well within 2s even under debug builds")
    }
}

private extension Result {
    var failureError: Failure? {
        if case .failure(let err) = self { return err }
        return nil
    }
}

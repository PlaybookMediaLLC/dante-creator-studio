//
//  InlineEditAndTalkingPointsTests.swift
//  TextreamTests
//
//  Comprehensive unit tests for Issue #27 (Pillars 1, 2, & shared Pillar 3 core):
//  - PromptInlineEditor (CRLF, emoji/CJK offsets, blank-line cues, offset preservation)
//  - TalkingPointsParser & TalkingPointsDeck (Markdown grammar, timers, budgets, voice advance)
//  - PacingCoachEngine & TakeTimelineRecorder mid-take updateScript invariants
//  - KineticCaptionPlanner monotonic timing, Classic fallback, and stitched sidecars
//  - BrowserServer timer gating & StudioRemoteState Talking Points telemetry compatibility
//

import Foundation
import XCTest
@testable import Textream

@MainActor
final class InlineEditAndTalkingPointsTests: XCTestCase {

    // MARK: - Pillar 1: PromptInlineEditor

    func testInlineEditorPreservesExactOffsetWhenEditingAheadOfCursorWithCRLFAndEmoji() throws {
        let raw = "Hello creator 🚀 today.\r\n\r\nWe are going to test inline editing right now.\r\n\r\nFinal closing sentence."
        let prompt = PromptScript(raw)
        let secondSentenceStart = prompt.sentenceStartOffsets[1]
        // Cursor sits mid-way through the second sentence ("We are ")
        let cursorOffset = secondSentenceStart + 7

        let ctx = try XCTUnwrap(
            PromptInlineEditor.extractContext(from: raw, at: cursorOffset, scope: .sentence)
        )
        XCTAssertEqual(ctx.segmentText, "We are going to test inline editing right now.")

        // Edit wording ahead of cursor ("inline editing" -> "live wording")
        let edited = "We are going to test live wording right now."
        let result = try PromptInlineEditor.apply(editedSegment: edited, to: raw, context: ctx)

        XCTAssertEqual(result.preservedPromptOffset, cursorOffset)
        XCTAssertTrue(result.updatedRawText.contains("Hello creator 🚀 today."))
        XCTAssertTrue(result.updatedRawText.contains("We are going to test live wording right now."))
        XCTAssertTrue(result.updatedRawText.contains("Final closing sentence."))
        XCTAssertFalse(result.updatedRawText.contains("\r"))
    }

    func testInlineEditorSnapsToFirstChangedWordWhenEditingBehindCursor() throws {
        let raw = "Opening line here. Second sentence has original phrasing inside."
        let prompt = PromptScript(raw)
        let cursorOffset = prompt.sentenceStartOffsets[1] + 25 // past "original"

        let ctx = try XCTUnwrap(
            PromptInlineEditor.extractContext(from: raw, at: cursorOffset, scope: .sentence)
        )
        let result = try PromptInlineEditor.apply(
            editedSegment: "Second sentence has fresh phrasing inside.",
            to: raw,
            context: ctx
        )

        // Offset snaps back cleanly to the start of "fresh"
        let freshRange = try XCTUnwrap(result.updatedPromptScript.text.range(of: "fresh"))
        let expectedOffset = result.updatedPromptScript.text.distance(
            from: result.updatedPromptScript.text.startIndex,
            to: freshRange.lowerBound
        )
        XCTAssertEqual(result.preservedPromptOffset, expectedOffset)
    }

    func testInlineEditorExcludesBlankLineSeparatedTrailingCueAndRejectsEmptyScript() throws {
        let raw = "First sentence ends here.\n\n[pause for applause]\n\nSecond sentence begins."
        let ctx = try XCTUnwrap(PromptInlineEditor.extractContext(from: raw, at: 5, scope: .sentence))
        XCTAssertEqual(ctx.segmentText, "First sentence ends here.")
        XCTAssertFalse(ctx.segmentText.contains("[pause for applause]"))

        // Cue-only script still extracts editable context without crashing
        let cueOnly = "[smile] [look at lens]"
        let cueCtx = try XCTUnwrap(PromptInlineEditor.extractContext(from: cueOnly, at: 0, scope: .sentence))
        XCTAssertEqual(cueCtx.segmentText, "[smile] [look at lens]")

        // Clearing the entire script throws emptyScriptNotAllowed
        XCTAssertThrowsError(
            try PromptInlineEditor.apply(editedSegment: "   \n  ", to: cueOnly, context: cueCtx)
        ) { error in
            XCTAssertEqual(error as? PromptInlineEditError, .emptyScriptNotAllowed)
        }
    }

    func testInlineEditorEndOfScriptAndDisplayWordOffsetRoundTrip() throws {
        let raw = "Alpha beta. Gamma delta."
        let prompt = PromptScript(raw)
        let ctx = try XCTUnwrap(
            PromptInlineEditor.extractContext(from: raw, at: prompt.characterCount, scope: .sentence)
        )
        XCTAssertEqual(ctx.segmentText, "Gamma delta.")

        let displayWords = splitTextIntoWords(raw)
        let targetPromptOffset = prompt.sentenceStartOffsets[1]
        let wordProgress = PromptInlineEditor.displayWordProgress(
            forPromptOffset: targetPromptOffset,
            inDisplayWords: displayWords,
            prompt: prompt
        )
        XCTAssertEqual(wordProgress, 2.0, accuracy: 0.05)

        let displayCharOffset = displayWords.prefix(2).reduce(0) { $0 + $1.count + 1 }
        let mappedBack = PromptInlineEditor.promptOffset(
            fromDisplayOffset: displayCharOffset,
            inDisplayWords: displayWords,
            prompt: prompt
        )
        XCTAssertEqual(mappedBack, targetPromptOffset)
    }

    func testInlineEditPreservesBoldMarkupDelimitersSymmetrically() throws {
        // 1. Leading bold at start of sentence
        let leadingBold = "**Hello** world. Second line."
        let leadingCtx = try XCTUnwrap(PromptInlineEditor.extractContext(from: leadingBold, at: 0, scope: .sentence))
        XCTAssertEqual(leadingCtx.segmentText, "**Hello** world.")
        let leadingResult = try PromptInlineEditor.apply(editedSegment: "Hi world.", to: leadingBold, context: leadingCtx)
        XCTAssertEqual(leadingResult.updatedRawText, "Hi world. Second line.")

        // 2. Leading bold on second sentence
        let secondBold = "First sentence. **Second** sentence."
        let secondPrompt = PromptScript(secondBold)
        let secondStart = try XCTUnwrap(secondPrompt.sentenceStartOffsets.last)
        let secondCtx = try XCTUnwrap(PromptInlineEditor.extractContext(from: secondBold, at: secondStart, scope: .sentence))
        XCTAssertEqual(secondCtx.segmentText, "**Second** sentence.")
        let secondResult = try PromptInlineEditor.apply(editedSegment: "Updated sentence.", to: secondBold, context: secondCtx)
        XCTAssertEqual(secondResult.updatedRawText, "First sentence. Updated sentence.")

        // 3. Trailing bold & mid-sentence bold
        let trailingBold = "Keep **emphasis** and **finish.**"
        let trailingCtx = try XCTUnwrap(PromptInlineEditor.extractContext(from: trailingBold, at: 0, scope: .sentence))
        XCTAssertEqual(trailingCtx.segmentText, trailingBold)
        let trailingResult = try PromptInlineEditor.apply(editedSegment: "Keep plain text.", to: trailingBold, context: trailingCtx)
        XCTAssertEqual(trailingResult.updatedRawText, "Keep plain text.")

        // 4. Whole-sentence bold with embedded stage cue
        let boldWithCue = "**Hello [pause] world.**"
        let cueCtx = try XCTUnwrap(PromptInlineEditor.extractContext(from: boldWithCue, at: 0, scope: .sentence))
        XCTAssertEqual(cueCtx.segmentText, boldWithCue)
        let cueResult = try PromptInlineEditor.apply(editedSegment: "Plain cue line.", to: boldWithCue, context: cueCtx)
        XCTAssertEqual(cueResult.updatedRawText, "Plain cue line.")

        // 5. Cross-sentence bold leaves outer delimiters untouched so neither sentence strands `**`
        let crossBold = "**First. Second.**"
        let crossPrompt = PromptScript(crossBold)
        let crossCtx1 = try XCTUnwrap(PromptInlineEditor.extractContext(from: crossBold, at: 0, scope: .sentence))
        XCTAssertEqual(crossCtx1.segmentText, "First.")
        let crossRes1 = try PromptInlineEditor.apply(editedSegment: "Intro.", to: crossBold, context: crossCtx1)
        XCTAssertEqual(crossRes1.updatedRawText, "**Intro. Second.**")

        let crossSecondStart = try XCTUnwrap(crossPrompt.sentenceStartOffsets.last)
        let crossCtx2 = try XCTUnwrap(PromptInlineEditor.extractContext(from: crossBold, at: crossSecondStart, scope: .sentence))
        XCTAssertEqual(crossCtx2.segmentText, "Second.")
        let crossRes2 = try PromptInlineEditor.apply(editedSegment: "Outro.", to: crossBold, context: crossCtx2)
        XCTAssertEqual(crossRes2.updatedRawText, "**First. Outro.**")
    }

    // MARK: - Pillar 2: TalkingPointsParser, Deck & Timers

    func testTalkingPointsParserHandlesMarkdownEdgeCasesTimersAndSectionBudgets() {
        let markdown = """
        ```swift
        # not a heading
        - not a bullet
        ```
        ---
        ## Demo Section [1:30]
        - [ ] **Q&A** with `array[0]` and [docs](https://example.com) ![img](a.png) [0:30]
          - Keep `snake_case_var` and 2 * 3 * 4 intact [smile]
        - > Second untimed point with [0:99] invalid cue
        - Third untimed point [1m 30sec]
        ## Orphan Section [45s]
        """

        let deck = TalkingPointsParser.parse(markdown, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertTrue(deck.hasStructuredBullets)
        XCTAssertEqual(deck.cards.count, 4)

        let card0 = deck.cards[0]
        XCTAssertEqual(card0.sectionTitle, "Demo Section")
        XCTAssertEqual(card0.explicitDurationSeconds, 30)
        XCTAssertEqual(card0.targetDurationSeconds, 30)
        XCTAssertTrue(card0.headline.contains("Q&A"))
        XCTAssertTrue(card0.headline.contains("docs"))
        XCTAssertFalse(card0.headline.contains("https://"))
        XCTAssertFalse(card0.headline.contains("img"))
        XCTAssertTrue(card0.spokenText.contains("Q and A"))
        XCTAssertEqual(card0.subBullets.count, 1)
        XCTAssertTrue(card0.subBullets[0].displayText.contains("snake_case_var"))
        XCTAssertTrue(card0.subBullets[0].displayText.contains("2 * 3 * 4"))
        XCTAssertTrue(card0.stageCues.contains("[smile]"))

        // Invalid timer [0:99] remains a cue, not a duration
        let card1 = deck.cards[1]
        XCTAssertNil(card1.explicitDurationSeconds)
        XCTAssertTrue(card1.stageCues.contains("[0:99]"))
        // explicitSum (30 + 90 = 120) >= sectionBudget (90), so untimed card gets safe default (>= 5s, never NaN)
        XCTAssertGreaterThanOrEqual(card1.targetDurationSeconds, 20)

        let card2 = deck.cards[2]
        XCTAssertEqual(card2.explicitDurationSeconds, 90)

        // Orphan heading emits standalone card with its explicit [45s] timer
        let card3 = deck.cards[3]
        XCTAssertEqual(card3.headline, "Orphan Section")
        XCTAssertEqual(card3.targetDurationSeconds, 45)
    }

    func testTalkingPointsParserProportionalSectionBudgetAndBlockquoteProseOffsets() throws {
        // Proportional section budget distribution when explicitSum < sectionBudget
        let budgeted = """
        ## Budgeted Section [1:00]
        - Intro point [0:20]
        - Short bullet
        - Much longer detailed bullet with several extra spoken words for pacing weight
        """
        let deck = TalkingPointsParser.parse(budgeted, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertEqual(deck.cards.count, 3)
        XCTAssertEqual(deck.cards[0].targetDurationSeconds, 20)
        XCTAssertGreaterThan(deck.cards[2].targetDurationSeconds, deck.cards[1].targetDurationSeconds)
        XCTAssertEqual(deck.cards[1].targetDurationSeconds + deck.cards[2].targetDurationSeconds, 40, accuracy: 2)

        // Long blockquoted prose paragraph preserves exact rawSourceStartOffset/EndOffset for inline edits
        let longBlockquote = (1...8).map {
            "> Sentence number \($0) talks about creator teleprompter ergonomics and smooth camera delivery."
        }.joined(separator: "\n")
        let quoteDeck = TalkingPointsParser.parse(longBlockquote, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertGreaterThanOrEqual(quoteDeck.cards.count, 2)
        let secondCard = quoteDeck.cards[1]
        let ctx = try XCTUnwrap(
            PromptInlineEditor.extractContext(
                from: longBlockquote,
                at: secondCard.promptCharacterRange.lowerBound,
                scope: .talkingPointCard(index: 1),
                talkingPointsDeck: quoteDeck
            )
        )
        XCTAssertTrue(ctx.segmentText.contains("Sentence number"))
        let edited = try PromptInlineEditor.apply(
            editedSegment: "> Updated middle quote sentence cleanly.",
            to: longBlockquote,
            context: ctx
        )
        XCTAssertTrue(edited.updatedRawText.contains("Sentence number 1"))
        XCTAssertTrue(edited.updatedRawText.contains("Updated middle quote sentence cleanly."))
    }

    func testInlineEditorTalkingPointCardScopeEditsExactBulletSlice() throws {
        let raw = """
        ## Outline
        - Opening hook line [0:15]
        - Second talking point with typo
          - Sub-detail stays attached
        - Closing CTA
        """
        let deck = TalkingPointsParser.parse(raw, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertEqual(deck.cards.count, 3)

        let card1 = deck.cards[1]
        let ctx = try XCTUnwrap(
            PromptInlineEditor.extractContext(
                from: raw,
                at: card1.promptCharacterRange.lowerBound,
                scope: .talkingPointCard(index: 1),
                talkingPointsDeck: deck
            )
        )
        XCTAssertTrue(ctx.segmentText.contains("Second talking point with typo"))
        XCTAssertTrue(ctx.segmentText.contains("Sub-detail stays attached"))

        let result = try PromptInlineEditor.apply(
            editedSegment: "- Second talking point polished\n  - Sub-detail stays attached",
            to: raw,
            context: ctx
        )
        XCTAssertTrue(result.updatedRawText.contains("- Opening hook line [0:15]"))
        XCTAssertTrue(result.updatedRawText.contains("- Second talking point polished"))
        XCTAssertTrue(result.updatedRawText.contains("- Closing CTA"))
    }

    func testTalkingPointsParserMultiPageUnmatchedBracketSanitizationAndCJKFallback() {
        let pages = [
            "- First card with [unmatched bracket",
            "- Second page card works cleanly"
        ]
        let deck = TalkingPointsParser.parse(pages: pages, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertEqual(deck.cards.count, 2)
        XCTAssertEqual(deck.cards[0].sourcePageIndex, 0)
        XCTAssertEqual(deck.cards[1].sourcePageIndex, 1)
        // Unmatched '[' in card 0 must NEVER swallow card 1 as an annotation
        XCTAssertGreaterThan(deck.cards[1].spokenWordCount, 0)
        XCTAssertFalse(deck.spokenPromptScript.text.contains("["))

        // CJK plain-prose fallback chunks cleanly
        let cjkProse = String(repeating: "今天我们来测试提词器。", count: 20)
        let cjkDeck = TalkingPointsParser.parse(cjkProse, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertFalse(cjkDeck.hasStructuredBullets)
        XCTAssertGreaterThanOrEqual(cjkDeck.cards.count, 2)
    }

    func testTalkingPointsVoiceAdvanceCapsSingleStepAndProtectsCueOnlyCards() {
        let script = """
        - 🔥 [smile]
        - Alpha beta gamma delta
        - Epsilon zeta eta theta
        - Iota kappa lambda mu
        """
        let deck = TalkingPointsParser.parse(script, targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertEqual(deck.cards.count, 4)

        // Card 0 is emoji/cue-only (spokenWordCount == 0): never auto-advances
        XCTAssertEqual(deck.cards[0].spokenWordCount, 0)
        XCTAssertEqual(deck.nextCardIndex(from: 0, recognizedCharacterCount: 999), 0)

        // Completing Card 1 advances to Card 2 (capped to 1 step unless >= 2 words matched in later card)
        let card1End = deck.cards[1].completionCharacterOffset
        XCTAssertEqual(deck.nextCardIndex(from: 1, recognizedCharacterCount: card1End), 2)

        // Never auto-advances past the final card
        let finalEnd = deck.cards[3].completionCharacterOffset
        XCTAssertEqual(deck.nextCardIndex(from: 3, recognizedCharacterCount: finalEnd + 50), 3)
    }

    func testTalkingPointsTimerStateFormatsNormalWarningAndMultiMinuteOvertime() {
        let normal = TalkingPointsTimerState(targetDurationSeconds: 30, elapsedSeconds: 5)
        XCTAssertEqual(normal.urgency, .normal)
        XCTAssertEqual(normal.formattedDisplay, "0:25")

        let warning = TalkingPointsTimerState(targetDurationSeconds: 30, elapsedSeconds: 26)
        XCTAssertEqual(warning.urgency, .warning)
        XCTAssertEqual(warning.formattedDisplay, "0:04")

        let overtimeShort = TalkingPointsTimerState(targetDurationSeconds: 20, elapsedSeconds: 28)
        XCTAssertEqual(overtimeShort.urgency, .overtime)
        XCTAssertEqual(overtimeShort.formattedDisplay, "+0:08")

        let overtimeLong = TalkingPointsTimerState(targetDurationSeconds: 20, elapsedSeconds: 85)
        XCTAssertEqual(overtimeLong.urgency, .overtime)
        XCTAssertEqual(overtimeLong.formattedDisplay, "+1:05")
    }

    // MARK: - Analytics & Timeline Mid-Take Script Update

    func testPacingCoachAndTimelineRecorderUpdateScriptPreservesPastAndPurgesStalePostCursorWords() {
        let original = PromptScript("One two three four five six")
        var pacing = PacingCoachEngine(script: original, targetWPM: 150)
        var timeline = TakeTimelineRecorder(script: original)
        timeline.markStart(at: 100.0)

        // Advance through word 3 ("four")
        let offsetBeforeEdit = original.words[3].characterRange.upperBound
        _ = pacing.recordProgress(characterOffset: offsetBeforeEdit, at: 102.0, isRetake: false)
        timeline.recordProgress(characterOffset: offsetBeforeEdit, at: 102.0, isRetake: false)

        // Edit words after cursor ("five six" -> "seven eight nine")
        let updated = PromptScript("One two three four seven eight nine")
        let preserveAt = updated.words[2].characterRange.upperBound // rewind slightly to word 2 ("three")
        pacing.updateScript(updated, preservingCharacterOffset: preserveAt, at: 105.0)
        timeline.updateScript(updated, preservingCharacterOffset: preserveAt, at: 105.0)

        let record = timeline.makeRecord(at: 106.0, scriptTitle: "Edit Test", targetWPM: 150)
        let resolved = record.resolvedWordTimings(cleanPassOnly: true)
        XCTAssertTrue(resolved.allSatisfy { $0.wordIndex <= 2 })
    }

    func testTakeSessionControllerUpdateScriptPreservesSessionAndReanchors() {
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("Issue27TakeHistory-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        let store = TakeHistoryStore(
            persistence: TakeHistoryPersistence(baseDirectoryURL: tempURL),
            pruneOrphansOnLaunch: false
        )
        var currentTime: TimeInterval = 10.0
        let session = TakeSessionController(clock: { currentTime })
        let original = PromptScript("Hello studio creators welcome back today.")
        session.beginSession(
            script: original,
            scriptID: nil,
            scriptTitle: "Inline Edit Take",
            targetWPM: 150,
            anchorTimestamp: currentTime,
            obsAnchored: false
        )
        currentTime = 12.0
        session.recordProgress(characterOffset: original.words[2].characterRange.upperBound, at: currentTime, isRetake: false)

        let updated = PromptScript("Hello studio creators welcome home today.")
        let preserveAt = updated.words[2].characterRange.upperBound
        currentTime = 15.0
        session.updateScript(updated, preservingCharacterOffset: preserveAt, at: currentTime)

        currentTime = 16.0
        let finished = session.finalizeAndPersist(at: currentTime, store: store)
        XCTAssertNotNil(finished)
        XCTAssertEqual(finished?.record.scriptTitle, "Inline Edit Take")
    }

    // MARK: - Pillar 3 Shared Core: KineticCaptionPlanner

    func testKineticCaptionPlannerEnforcesMonotonicNonOverlappingBoundsAndClassicFallback() {
        // Multi-pass TakeTranscriptRecord with a retake pass so cleanPassOnly filtering is exercised
        let passWords = [
            WordTimingSample(wordIndex: 0, text: "Stumbled", startSeconds: 0.1, endSeconds: 0.4, passIndex: 0),
            WordTimingSample(wordIndex: 0, text: "Welcome", startSeconds: 0.8, endSeconds: 1.2, passIndex: 1),
            WordTimingSample(wordIndex: 1, text: "creators", startSeconds: 1.3, endSeconds: 1.8, passIndex: 1),
            WordTimingSample(wordIndex: 2, text: "live", startSeconds: 1.9, endSeconds: 2.5, passIndex: 1)
        ]
        let transcriptRecord = TakeTranscriptRecord(
            id: UUID(),
            scriptTitle: "Hook",
            createdAt: Date(),
            durationSeconds: 3.0,
            targetWPM: 150,
            wordTimings: passWords,
            markers: [
                TakeMarker(kind: .goodTakeStart, timestampSeconds: 0.0, label: "Start", wordIndex: 0),
                TakeMarker(kind: .manual, timestampSeconds: 1.5, label: "Emphasis", wordIndex: 1)
            ]
        )

        let seg1 = KineticCaptionSegmentInput(
            sceneTitle: "Hook",
            spokenText: "Welcome creators live.",
            timelineStartSeconds: 0.0,
            durationSeconds: 3.0,
            transcriptRecord: transcriptRecord
        )
        let seg2 = KineticCaptionSegmentInput(
            sceneTitle: "Body",
            spokenText: "Here are three fast editing tips!",
            timelineStartSeconds: 3.0,
            durationSeconds: 2.5,
            transcriptRecord: nil // Classic fallback
        )
        // Degenerate < 0.08s segment must be skipped cleanly
        let degenerate = KineticCaptionSegmentInput(
            sceneTitle: "Tiny",
            spokenText: "Skipped",
            timelineStartSeconds: 5.5,
            durationSeconds: 0.04,
            transcriptRecord: nil
        )

        let plan = KineticCaptionPlanner.buildPlan(
            segments: [seg1, seg2, degenerate],
            scriptTitle: "Studio Demo",
            targetWPM: 150,
            isPortrait: true
        )

        XCTAssertGreaterThanOrEqual(plan.phrases.count, 2)
        XCTAssertEqual(plan.totalDurationSeconds, 5.5, accuracy: 0.01)
        // Clean pass filter dropped "Stumbled" from retake pass 0
        let allWords = plan.phrases.flatMap(\.words).map(\.text)
        XCTAssertFalse(allWords.contains("Stumbled"))
        XCTAssertTrue(allWords.contains("Welcome"))

        // Strictly non-overlapping monotonic phrases and intra-phrase words
        for i in plan.phrases.indices {
            let p = plan.phrases[i]
            XCTAssertGreaterThan(p.endSeconds, p.startSeconds)
            if i + 1 < plan.phrases.count {
                XCTAssertLessThanOrEqual(p.endSeconds, plan.phrases[i + 1].startSeconds + 0.0001)
            }
            for j in p.words.indices {
                let w = p.words[j]
                XCTAssertGreaterThanOrEqual(w.startSeconds, p.startSeconds - 0.0001)
                XCTAssertLessThanOrEqual(w.endSeconds, p.endSeconds + 0.0001)
                XCTAssertGreaterThan(w.endSeconds, w.startSeconds)
                if j + 1 < p.words.count {
                    XCTAssertLessThanOrEqual(w.endSeconds, p.words[j + 1].startSeconds + 0.0001)
                }
            }
        }

        // Stitched TakeTranscriptRecord includes scene pageBreak marker at segment 2 start (3.0s)
        // and preserves shifted manual marker from segment 1 (1.5s)
        XCTAssertTrue(
            plan.stitchedTranscriptRecord.markers.contains {
                $0.kind == .pageBreak && abs($0.timestampSeconds - 3.0) < 0.05
            }
        )
        XCTAssertTrue(
            plan.stitchedTranscriptRecord.markers.contains {
                $0.kind == .manual && abs($0.timestampSeconds - 1.5) < 0.05
            }
        )
    }

    // MARK: - BrowserServer & StudioRemoteState Compatibility

    func testBrowserServerTimerFreezesDuringInlineEditAndTalkingPoints() {
        let frozenEdit = BrowserServer.nextTimerWordProgress(
            current: 12.5,
            mode: .classic,
            scrollSpeed: 3.0,
            tickInterval: 0.5,
            scrollDone: false,
            isPreRollActive: false,
            isClassicPaused: false,
            isListening: false,
            isSpeaking: false,
            isInlineEditing: true,
            isTalkingPoints: false
        )
        XCTAssertEqual(frozenEdit, 12.5, accuracy: 0.0001)

        let frozenCards = BrowserServer.nextTimerWordProgress(
            current: 12.5,
            mode: .classic,
            scrollSpeed: 3.0,
            tickInterval: 0.5,
            scrollDone: false,
            isPreRollActive: false,
            isClassicPaused: false,
            isListening: false,
            isSpeaking: false,
            isInlineEditing: false,
            isTalkingPoints: true
        )
        XCTAssertEqual(frozenCards, 12.5, accuracy: 0.0001)
    }

    func testStudioRemoteStateDecodesLegacyJSONAndComputesTalkingPointsCardProgress() throws {
        // Legacy payload missing all Issue #27 optional fields must decode cleanly
        let legacyJSON = """
        {
          "highlightedCharCount": 20,
          "totalCharCount": 100,
          "isActive": true,
          "isDone": false,
          "isListening": true,
          "fontColor": "#ffffff",
          "cueColor": "#ffffff",
          "lastSpokenText": "",
          "audioLevels": [0.1, 0.2],
          "pageIndex": 0,
          "pageCount": 2,
          "currentWPM": 145,
          "elapsedSeconds": 12,
          "retakeCount": 0,
          "scriptTitle": "Legacy",
          "scrollSpeed": 3.0
        }
        """.data(using: .utf8)!
        let legacyState = try StudioRemoteCodec.makeDecoder().decode(StudioRemoteState.self, from: legacyJSON)
        XCTAssertNil(legacyState.displayMode)
        XCTAssertEqual(legacyState.progress, 0.2, accuracy: 0.001)

        // Talking Points state uses cardIndex / cardCount for progress
        let cardState = StudioRemoteState(
            highlightedCharCount: 10,
            totalCharCount: 200,
            isActive: true,
            isDone: false,
            isListening: true,
            fontColor: "#ffffff",
            cueColor: "#ffffff",
            lastSpokenText: "",
            audioLevels: [0.2],
            pageIndex: 0,
            pageCount: 1,
            currentWPM: 150,
            elapsedSeconds: 30,
            retakeCount: 0,
            scriptTitle: "Outline",
            scrollSpeed: 3.0,
            displayMode: PrompterDisplayMode.talkingPoints.rawValue,
            cardIndex: 2,
            cardCount: 4,
            cardTitle: "Demo",
            cardRemainingSeconds: -8,
            cardTargetSeconds: 20
        )
        XCTAssertEqual(cardState.progress, 0.75, accuracy: 0.001)
        XCTAssertEqual(cardState.cardRemainingSeconds, -8)
    }
}

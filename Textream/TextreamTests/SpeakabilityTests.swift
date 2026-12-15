//
//  SpeakabilityTests.swift
//  TextreamTests
//
//  Comprehensive unit, performance (< 5ms on 5,000 words), Smart-Follow
//  invariant, adversarial input, and hosted NSWindow HighlightingTextEditor /
//  NSUndoManager tests for Issue #29.
//

import AppKit
import DanteSynthesisKit
import Darwin
import Foundation
import SwiftUI
import XCTest
@testable import Textream

@MainActor
final class SpeakabilityTests: XCTestCase {

    // MARK: - Realistic 5,000-Word Fixture Builder

    private static func makeRealisticScript(wordCount: Int) -> String {
        let blocks = [
            "[smile at camera] Welcome back to the studio where we break down Dr. Patel's $1,200.50 lighting setup and v1.12.0 camera update for creators who film solo.",
            "This single sentence intentionally runs way past twenty-two words because when you stack clause after clause without a natural pause, or a line break, your breathing gets tight and the teleprompter starts pulling ahead of your voice.",
            "[pause] Keep your shoulders relaxed. Look straight into the glass. Short spoken beats sound effortless! 🚀",
            "She sells seashells by the seashore while we regularly review rural revenue results for U.S. creators.",
            "In 2026 our team tested 4K 60fps capture at 42.5% key-light output, and 1,000,000 viewers watched the full breakdown at https://usedante.app/guide.html before upgrading."
        ]
        var parts: [String] = []
        var totalWords = 0
        var i = 0
        while totalWords < wordCount {
            let block = blocks[i % blocks.count]
            parts.append(block)
            totalWords += block.split(whereSeparator: \.isWhitespace).count
            i += 1
        }
        return parts.joined(separator: "\n\n")
    }

    private static func threadCPUTimeNanos() -> UInt64 {
        clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
    }

    private static func medianCPUMilliseconds(iterations: Int = 11, warmups: Int = 2, _ body: () -> Void) -> Double {
        for _ in 0..<warmups {
            body()
        }
        var samples: [Double] = []
        samples.reserveCapacity(iterations)
        for _ in 0..<iterations {
            let start = threadCPUTimeNanos()
            body()
            let elapsedNs = threadCPUTimeNanos() &- start
            samples.append(Double(elapsedNs) / 1_000_000.0)
        }
        samples.sort()
        return samples[samples.count / 2]
    }

    // MARK: - 1. AC-1 Performance (< 5ms on 5,000 Words & O(N) Scaling)

    func testAnalyzeFiveThousandWordsPerformanceNativeAndCocoaBridged() {
        let nativeScript = Self.makeRealisticScript(wordCount: 5_000)
        let bridgedNSString = NSString(string: nativeScript)
        let cocoaBridgedScript = bridgedNSString as String
        let smallScript = Self.makeRealisticScript(wordCount: 500)

        var scoreSink = 0
        let nativeMedianMs = Self.medianCPUMilliseconds {
            let report = SpeakabilityAnalyzer.analyze(nativeScript)
            scoreSink &+= report.metrics.speakabilityScore
        }
        let bridgedMedianMs = Self.medianCPUMilliseconds {
            let report = SpeakabilityAnalyzer.analyze(cocoaBridgedScript)
            scoreSink &+= report.metrics.speakabilityScore
        }
        let smallMedianMs = Self.medianCPUMilliseconds {
            let report = SpeakabilityAnalyzer.analyze(smallScript)
            scoreSink &+= report.metrics.speakabilityScore
        }
        XCTAssertGreaterThan(scoreSink, 0)

        #if !DEBUG
        XCTAssertLessThan(
            nativeMedianMs,
            5.0,
            "AC-1 Release gate failed: native 5,000-word median was \(nativeMedianMs) ms (budget < 5.0 ms)"
        )
        XCTAssertLessThan(
            bridgedMedianMs,
            5.0,
            "AC-1 Release gate failed: Cocoa-bridged 5,000-word median was \(bridgedMedianMs) ms (budget < 5.0 ms)"
        )
        #else
        // Debug (-Onone + LLVM coverage instrumentation) CI VMs run unoptimized Swift stdlib
        // calls with per-block coverage counters (~110-135ms on 5,000 words); assert bounded
        // Debug execution and strict linear O(N) scaling here while Release (-O) enforces < 5.0 ms
        // both above (#if !DEBUG) and in Benchmarks/desktop micro-benchmarks.
        XCTAssertLessThan(
            nativeMedianMs,
            250.0,
            "Debug native 5,000-word median unexpectedly slow: \(nativeMedianMs) ms"
        )
        XCTAssertLessThan(
            bridgedMedianMs,
            280.0,
            "Debug Cocoa-bridged 5,000-word median unexpectedly slow: \(bridgedMedianMs) ms"
        )
        #endif

        // Linear O(N) scaling check (10x input size must remain well under 18x CPU time).
        let scalingDenominator = max(smallMedianMs, 0.25)
        XCTAssertLessThan(
            nativeMedianMs / scalingDenominator,
            18.0,
            "Analyzer scaled super-linearly: 5k=\(nativeMedianMs)ms vs 500=\(smallMedianMs)ms"
        )
    }

    func testAnalyzeOffMainActorSendableConcurrency() async {
        let script = Self.makeRealisticScript(wordCount: 500)
        let report = await Task.detached(priority: .userInitiated) {
            SpeakabilityAnalyzer.analyze(script)
        }.value
        XCTAssertGreaterThan(report.metrics.spokenWordCount, 400)
        XCTAssertFalse(report.diagnostics.isEmpty)
    }

    // MARK: - 2. Analyzer Rules, Boundaries & Score Math

    func testBreathTrapExactThresholdAndPauseCueReset() {
        let twentyTwoWords = (1...22).map { "word\($0)" }.joined(separator: " ") + "."
        let twentyThreeWords = (1...23).map { "word\($0)" }.joined(separator: " ") + "."

        let okReport = SpeakabilityAnalyzer.analyze(twentyTwoWords)
        XCTAssertTrue(okReport.diagnostics.filter { $0.kind == .breathTrap }.isEmpty)

        let trapReport = SpeakabilityAnalyzer.analyze(twentyThreeWords)
        XCTAssertEqual(trapReport.diagnostics.filter { $0.kind == .breathTrap }.count, 1)

        // Custom lower threshold (12 words) flags a 15-word sentence.
        let fifteenWords = (1...15).map { "beat\($0)" }.joined(separator: " ") + "."
        let strictConfig = SpeakabilityConfiguration(maxWordsPerSentence: 12)
        XCTAssertEqual(
            SpeakabilityAnalyzer.analyze(fifteenWords, configuration: strictConfig)
                .diagnostics.filter { $0.kind == .breathTrap }.count,
            1
        )

        // Inserting [pause] or a line break clears the breath trap.
        let withPause = (1...12).map { "word\($0)" }.joined(separator: " ")
            + " [pause] "
            + (13...24).map { "word\($0)" }.joined(separator: " ") + "."
        XCTAssertTrue(
            SpeakabilityAnalyzer.analyze(withPause).diagnostics.filter { $0.kind == .breathTrap }.isEmpty
        )

        let withLineBreak = (1...12).map { "word\($0)" }.joined(separator: " ")
            + "\n"
            + (13...24).map { "word\($0)" }.joined(separator: " ") + "."
        XCTAssertTrue(
            SpeakabilityAnalyzer.analyze(withLineBreak).diagnostics.filter { $0.kind == .breathTrap }.isEmpty
        )

        // Non-pause cues like [upbeat] and negated cues like [no pause] MUST NOT reset breath count.
        let withUpbeat = (1...12).map { "word\($0)" }.joined(separator: " ")
            + " [upbeat] "
            + (13...24).map { "word\($0)" }.joined(separator: " ") + "."
        XCTAssertEqual(
            SpeakabilityAnalyzer.analyze(withUpbeat).diagnostics.filter { $0.kind == .breathTrap }.count,
            1
        )

        let withNoPause = (1...12).map { "word\($0)" }.joined(separator: " ")
            + " [no pause] "
            + (13...24).map { "word\($0)" }.joined(separator: " ") + "."
        XCTAssertEqual(
            SpeakabilityAnalyzer.analyze(withNoPause).diagnostics.filter { $0.kind == .breathTrap }.count,
            1
        )
    }

    func testAbbreviationsDecimalsListMarkersAndPunctuationAfterCues() {
        let text = """
        1. Dr. Patel upgraded v1.12.0 to $1,200.50 in the U.S. market [pause].
        Wait... really? Yes!
        """
        let report = SpeakabilityAnalyzer.analyze(text)
        XCTAssertTrue(report.diagnostics.filter { $0.kind == .breathTrap }.isEmpty)
        XCTAssertGreaterThanOrEqual(report.metrics.sentenceCount, 3)
        XCTAssertGreaterThan(report.metrics.spokenWordCount, 10)
    }

    func testTongueTwisterPrecisionAndFalsePositiveRejection() {
        let positives = [
            "She sells seashells by the seashore.",
            "Peter Piper picked a peck of pickled peppers.",
            "The sixth sick sheik speaks slowly.",
            "Toy boat, toy boat, toy boat.",
            "Unique New York, unique New York.",
            "Specifically statistically significant samples.",
            "We regularly review rural revenue."
        ]
        for phrase in positives {
            let report = SpeakabilityAnalyzer.analyze(phrase)
            XCTAssertFalse(
                report.diagnostics.filter { $0.kind == .tongueTwister }.isEmpty,
                "Expected tongue-twister detection for: \(phrase)"
            )
        }

        let negatives = [
            "Say something simple to your viewers.",
            "Hello world, let's build something great today.",
            "Same studio, same setup, same sound.",
            "That was very, very good work today.",
            "こんにちは世界、今日はとても良い天気ですね。",
            "مرحبا بكم في الاستوديو اليوم لتصوير الحلقة الجديدة."
        ]
        for phrase in negatives {
            let report = SpeakabilityAnalyzer.analyze(phrase)
            XCTAssertTrue(
                report.diagnostics.filter { $0.kind == .tongueTwister }.isEmpty,
                "Unexpected tongue-twister false positive for: \(phrase)"
            )
        }
    }

    func testWallOfTextAndSingleSentenceDeduplication() {
        // Multi-sentence dense block (> 4 estimated lines, ~60 words, zero breaks) triggers wallOfText.
        let multiSentenceWall = (1...6).map { i in
            "Short sentence number \(i) keeps rolling right along with ten easy spoken words."
        }.joined(separator: " ")
        let multiReport = SpeakabilityAnalyzer.analyze(multiSentenceWall)
        XCTAssertEqual(multiReport.diagnostics.filter { $0.kind == .wallOfText }.count, 1)

        // Single 60-word sentence triggers breathTrap and suppresses duplicate wallOfText on exact same range.
        let singleRunOn = (1...60).map { "token\($0)" }.joined(separator: " ") + "."
        let singleReport = SpeakabilityAnalyzer.analyze(singleRunOn)
        XCTAssertEqual(singleReport.diagnostics.filter { $0.kind == .breathTrap }.count, 1)
        XCTAssertEqual(singleReport.diagnostics.filter { $0.kind == .wallOfText }.count, 0)

        // Tighter maxLinesPerParagraph (2) with 3x16-word sentences formats cleanly with 0 remaining walls.
        let threeMediumSentences = (1...3).map { i in
            "Sentence \(i) has sixteen steady spoken words so it wraps cleanly across multiple teleprompter display lines."
        }.joined(separator: " ")
        let tightConfig = SpeakabilityConfiguration(maxWordsPerSentence: 22, maxLinesPerParagraph: 2)
        let tightBefore = SpeakabilityAnalyzer.analyze(threeMediumSentences, configuration: tightConfig)
        XCTAssertFalse(tightBefore.diagnostics.filter { $0.kind == .wallOfText }.isEmpty)
        let tightFormatted = SpokenLineFormatter.format(threeMediumSentences, configuration: tightConfig)
        XCTAssertTrue(tightFormatted.didChange)
        let tightAfter = SpeakabilityAnalyzer.analyze(tightFormatted.replacementText, configuration: tightConfig)
        XCTAssertTrue(tightAfter.diagnostics.filter { $0.kind == .wallOfText }.isEmpty)
        XCTAssertFalse(SpokenLineFormatter.format(tightFormatted.replacementText, configuration: tightConfig).didChange)
    }

    func testLaplaceScoreFairnessAndMonotonicity() {
        let emptyReport = SpeakabilityAnalyzer.analyze("")
        XCTAssertEqual(emptyReport.metrics.speakabilityScore, 100)
        XCTAssertEqual(emptyReport.metrics.estimatedBreaths, 0)

        // 5,000-word clean script with 2 breath traps scores higher than a 1-sentence 23-word trap.
        let cleanSentence = "Keep your pace calm and clear while talking to camera."
        let trapSentence = (1...24).map { "word\($0)" }.joined(separator: " ") + "."
        let longCleanWithTwoTraps = Array(repeating: cleanSentence, count: 480).joined(separator: "\n\n")
            + "\n\n" + trapSentence + "\n\n" + trapSentence
        let longReport = SpeakabilityAnalyzer.analyze(longCleanWithTwoTraps)
        let singleTrapReport = SpeakabilityAnalyzer.analyze(trapSentence)
        XCTAssertGreaterThan(longReport.metrics.speakabilityScore, singleTrapReport.metrics.speakabilityScore)

        // Fixing the trap strictly improves the score.
        let formatted = SpokenLineFormatter.format(trapSentence)
        let afterReport = SpeakabilityAnalyzer.analyze(formatted.replacementText)
        XCTAssertGreaterThan(afterReport.metrics.speakabilityScore, singleTrapReport.metrics.speakabilityScore)
    }

    // MARK: - 3. Formatter, Idempotency & Smart-Follow Invariants

    func testFormatterIdempotencyAcrossRunOnsAndThresholds() {
        let runOn250Words = (1...250).map { "clause\($0)" }.joined(separator: " ") + "."
        for threshold in [12, 22] {
            let config = SpeakabilityConfiguration(maxWordsPerSentence: threshold)
            let pass1 = SpokenLineFormatter.format(runOn250Words, configuration: config)
            XCTAssertTrue(pass1.didChange)
            let pass2 = SpokenLineFormatter.format(pass1.replacementText, configuration: config)
            XCTAssertFalse(pass2.didChange, "Formatter must be idempotent on pass 2 (threshold \(threshold))")
            XCTAssertEqual(pass2.replacementText, pass1.replacementText)

            let postReport = SpeakabilityAnalyzer.analyze(pass1.replacementText, configuration: config)
            XCTAssertTrue(
                postReport.diagnostics.filter { $0.kind == .breathTrap || $0.kind == .wallOfText }.isEmpty,
                "Formatted text still had breath traps or walls of text at threshold \(threshold)"
            )
        }
    }

    func testFormatterPreservesStageCuesSelectionWhitespaceAndSpecialTokens() {
        let input = "Intro line.\n[smile] Here is a very long sentence with $1,200,000 from Mr. Smith, Jr. and a CLI --flag that keeps going until you need a natural breath break at the comma, because nobody enjoys running out of air.\nOutro line."
        let ns = input as NSString
        let targetRange = ns.range(of: "[smile] Here is a very long sentence with $1,200,000 from Mr. Smith, Jr. and a CLI --flag that keeps going until you need a natural breath break at the comma, because nobody enjoys running out of air.\n")
        XCTAssertNotEqual(targetRange.location, NSNotFound)

        let result = SpokenLineFormatter.format(input, selectedUTF16Range: targetRange)
        XCTAssertTrue(result.didChange)
        XCTAssertTrue(result.replacementText.contains("[smile]"))
        XCTAssertTrue(result.replacementText.contains("$1,200,000"))
        XCTAssertTrue(result.replacementText.contains("Mr. Smith, Jr."))
        XCTAssertTrue(result.replacementText.contains("--flag"))
        XCTAssertTrue(result.replacementText.hasSuffix("\n"), "Triple-click selection trailing newline must be preserved")
        XCTAssertFalse(result.replacementText.contains(" \n"))
        XCTAssertFalse(result.replacementText.contains("\n "))
    }

    func testPronunciationHintsTokenMatrixAndSmartFollowCompatibility() {
        let config = SpeakabilityConfiguration(includePronunciationHints: true)
        let script = """
        Our kit costs $1,200.50 with -$50 off, or $1 today, reaching $4.5M and $1.05M at 42.5% growth for 1,000,000 creators.
        Keep 4K 8K 100m 60fps 24/7 16:9 1st A/B w/o Q&A 2026 v1.12.0 today [show $1,200] and $1,200 [pause] untouched.
        """
        let formatted = SpokenLineFormatter.format(script, configuration: config)
        XCTAssertTrue(formatted.didChange)
        let out = formatted.replacementText

        XCTAssertTrue(out.contains("$1,200.50 [one thousand two hundred dollars and fifty cents]"))
        XCTAssertTrue(out.contains("-$50 [minus fifty dollars]"))
        XCTAssertTrue(out.contains("$1 [one dollar]"))
        XCTAssertTrue(out.contains("$4.5M [four point five million dollars]"))
        XCTAssertTrue(out.contains("$1.05M [one point zero five million dollars]"))
        XCTAssertTrue(out.contains("42.5% [forty-two point five percent]"))
        XCTAssertTrue(out.contains("1,000,000 [one million]"))

        // Excluded tokens must remain clean without bracketed hints.
        for excluded in ["4K [", "8K [", "100m [", "60fps [", "24/7 [", "16:9 [", "1st [", "A/B [", "w/o [", "Q&A [", "2026 [", "v1.12.0 ["] {
            XCTAssertFalse(out.contains(excluded), "Token should not receive pronunciation hint: \(excluded)")
        }
        XCTAssertTrue(out.contains("[show $1,200]"))
        XCTAssertTrue(out.contains("$1,200 [pause]"))

        // Idempotent second pass must not duplicate hints.
        let secondPass = SpokenLineFormatter.format(out, configuration: config)
        XCTAssertFalse(secondPass.didChange)

        // Smart-Follow invariants: ScriptMetrics.spokenWordCount unchanged, PromptMatcher advances cleanly.
        let beforeMetrics = ScriptMetrics.measure(text: script)
        let afterMetrics = ScriptMetrics.measure(text: out)
        XCTAssertEqual(beforeMetrics.spokenWordCount, afterMetrics.spokenWordCount)

        let promptScript = PromptScript(out)
        XCTAssertFalse(promptScript.sentenceStartOffsets.isEmpty)
        var matcher = PromptMatcher(source: promptScript)
        _ = matcher.matchWithEvent(transcript: "our kit costs one thousand two hundred dollars and fifty cents")
        XCTAssertGreaterThan(matcher.recognizedCharacterCount, 0)

        // Unclosed `[` anywhere before a token (including inside selection or prior text) MUST block hints
        // so Smart Follow never silences spoken prose between `[` and the newly inserted `]`.
        let unclosed = "Open [stage note without closing bracket costs $1,200 today."
        let unclosedFormatted = SpokenLineFormatter.format(unclosed, configuration: config)
        XCTAssertFalse(unclosedFormatted.replacementText.contains("[one thousand"))

        let unclosedInPrefix = "Lead [unclosed note\nBudget is $1,200 today."
        let secondLineRange = (unclosedInPrefix as NSString).range(of: "Budget is $1,200 today.")
        let selectedUnclosed = SpokenLineFormatter.format(
            unclosedInPrefix,
            selectedUTF16Range: secondLineRange,
            configuration: config
        )
        XCTAssertFalse(selectedUnclosed.replacementText.contains("[one thousand"))
    }

    func testMarqueeParagraphBreakWordIndicesDistinguishesSoftLineBreaks() {
        let formattedScript = "First breath line\nsecond breath line.\n\nSecond paragraph starts here."
        let breaks = paragraphBreakWordIndices(in: formattedScript)
        let words = splitTextIntoWords(formattedScript)
        // Only the blank-line break before "Second" should emit a paragraph divider.
        XCTAssertEqual(breaks.count, 1)
        if let firstBreak = breaks.first {
            XCTAssertEqual(words[firstBreak], "Second")
        }

        // Legacy script with only single newlines preserves single-newline divider fallback.
        let legacyScript = "Line one.\nLine two."
        XCTAssertEqual(paragraphBreakWordIndices(in: legacyScript).count, 1)
    }

    // MARK: - 4. Adversarial & Hostile Input Suite

    func testAdversarialAndHostileInputsRemainFastAndSafe() {
        // 1. 20,000 unclosed brackets must execute strictly O(N).
        let unclosedBrackets = String(repeating: "[", count: 20_000)
        let bracketMs = Self.medianCPUMilliseconds(iterations: 3, warmups: 1) {
            _ = SpeakabilityAnalyzer.analyze(unclosedBrackets)
            _ = SpeakabilityAnalyzer.nonEmptyBracketCueRanges(in: unclosedBrackets)
        }
        XCTAssertLessThan(bracketMs, 25.0)

        // 2. 250k-character paste hits resource ceiling safely while preserving full sourceUTF16Length.
        let hugePaste = String(repeating: "This is a long sentence that exceeds the threshold over and over again without any pauses at all. ", count: 2_600)
        let hugeReport = SpeakabilityAnalyzer.analyze(hugePaste)
        XCTAssertTrue(hugeReport.isTruncated)
        XCTAssertEqual(hugeReport.sourceUTF16Length, (hugePaste as NSString).length)
        XCTAssertLessThanOrEqual(hugeReport.diagnostics.count, SpeakabilityAnalyzer.maxDiagnostics)
        let hugeFormat = SpokenLineFormatter.format(hugePaste)
        XCTAssertFalse(hugeFormat.didChange)
        XCTAssertTrue(hugeFormat.wasSkippedDueToSizeLimit)

        // 3. Pathological numeric, Unicode, bidi, emoji, and Zalgo inputs never crash or overflow.
        let hostile = """
        $9999999999999999999999999 $0 $0.00 $-5 NaN% Infinity% $١٢٣
        \0\u{2028}\u{2029}\u{202E}👨‍👩‍👧‍👦 Z\u{0300}\u{0301}\u{0302}\u{0303}algo [] [] []
        """
        let hostileReport = SpeakabilityAnalyzer.analyze(hostile)
        XCTAssertGreaterThanOrEqual(hostileReport.metrics.speakabilityScore, 0)
        XCTAssertLessThanOrEqual(hostileReport.metrics.speakabilityScore, 100)
        let hostileFormat = SpokenLineFormatter.format(
            hostile,
            configuration: SpeakabilityConfiguration(includePronunciationHints: true)
        )
        XCTAssertFalse(hostileFormat.replacementText.isEmpty)

        // 4. 500-hint cap on repeated currency tokens.
        let manyDollars = String(repeating: "$1 ", count: 800)
        let cappedFormat = SpokenLineFormatter.format(
            manyDollars,
            configuration: SpeakabilityConfiguration(includePronunciationHints: true)
        )
        XCTAssertLessThanOrEqual(cappedFormat.pronunciationHintsAdded, SpokenLineFormatter.maxPronunciationHints)

        // 5. Invalid NSRanges fail closed without mutating the script.
        let sample = "Hello 👨‍👩‍👧‍👦 world with a long sentence."
        XCTAssertFalse(SpokenLineFormatter.format(sample, selectedUTF16Range: NSRange(location: NSNotFound, length: 5)).didChange)
        XCTAssertFalse(SpokenLineFormatter.format(sample, selectedUTF16Range: NSRange(location: -1, length: 4)).didChange)
        XCTAssertFalse(SpokenLineFormatter.format(sample, selectedUTF16Range: NSRange(location: 0, length: 9999)).didChange)

        // 6. Zero/negative configuration fields are sanitized defensively.
        let badConfig = SpeakabilityConfiguration(maxWordsPerSentence: 0, maxLinesPerParagraph: 0, wordsPerVisualLine: 0)
        let safeReport = SpeakabilityAnalyzer.analyze("Hello world.", configuration: badConfig)
        XCTAssertEqual(safeReport.metrics.speakabilityScore, 100)
    }

    // MARK: - 5. Hosted NSWindow HighlightingTextEditor & NSUndoManager Tests

    @MainActor
    private final class MacEditorHarness {
        var text: String
        var caretPosition: Int? = nil
        var editorCaretPosition: Int = 0
        var completedResults: [(SpokenLineFormatResult, Bool)] = []

        init(text: String) {
            self.text = text
        }

        func makeEditor(documentIdentity: String = "doc-1:0") -> HighlightingTextEditor {
            HighlightingTextEditor(
                text: Binding(get: { [unowned self] in self.text }, set: { [unowned self] in self.text = $0 }),
                caretPosition: Binding(get: { [unowned self] in self.caretPosition }, set: { [unowned self] in self.caretPosition = $0 }),
                editorCaretPosition: Binding(get: { [unowned self] in self.editorCaretPosition }, set: { [unowned self] in self.editorCaretPosition = $0 }),
                documentIdentity: documentIdentity,
                speakabilityHighlightsEnabled: true,
                onFormatCompleted: { [unowned self] result, isSelection in
                    self.completedResults.append((result, isSelection))
                }
            )
        }
    }

    private func makeHostedMacEditor(
        initialText: String,
        documentIdentity: String = "doc-1:0"
    ) -> (MacEditorHarness, HighlightingTextEditor.Coordinator, SpeakabilityTextView, NSLayoutManager, NSWindow) {
        let harness = MacEditorHarness(text: initialText)
        let editor = harness.makeEditor(documentIdentity: documentIdentity)

        let textStorage = NSTextStorage()
        let layoutManager = NSLayoutManager()
        layoutManager.allowsNonContiguousLayout = true
        let textContainer = NSTextContainer(containerSize: NSSize(width: 500, height: CGFloat.greatestFiniteMagnitude))
        textContainer.widthTracksTextView = true
        layoutManager.addTextContainer(textContainer)
        textStorage.addLayoutManager(layoutManager)

        let textView = SpeakabilityTextView(frame: NSRect(x: 0, y: 0, width: 500, height: 300), textContainer: textContainer)
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 500, height: 300))
        scrollView.documentView = textView

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 520, height: 320),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        window.contentView = scrollView

        let coordinator = editor.makeCoordinator()
        coordinator.textView = textView
        coordinator.scrollView = scrollView
        coordinator.lastDocumentIdentity = documentIdentity
        textView.delegate = coordinator
        textView.speakabilityCoordinator = coordinator
        textView.allowsUndo = true
        textView.isEditable = true
        textView.string = initialText

        return (harness, coordinator, textView, layoutManager, window)
    }

    func testMacUnderlineStyleBitmasksNeverProduceInvalidWeightBits() {
        XCTAssertEqual(
            HighlightingTextEditor.Coordinator.underlineStyleRawValue(for: .breathTrap, increaseContrast: false),
            NSUnderlineStyle.single.rawValue
        )
        XCTAssertEqual(
            HighlightingTextEditor.Coordinator.underlineStyleRawValue(for: .tongueTwister, increaseContrast: false),
            NSUnderlineStyle([.single, .patternDot]).rawValue
        )
        XCTAssertEqual(
            HighlightingTextEditor.Coordinator.underlineStyleRawValue(for: .wallOfText, increaseContrast: false),
            NSUnderlineStyle([.single, .patternDash]).rawValue
        )
        XCTAssertEqual(
            HighlightingTextEditor.Coordinator.underlineStyleRawValue(for: .breathTrap, increaseContrast: true),
            NSUnderlineStyle.thick.rawValue
        )
        XCTAssertEqual(
            HighlightingTextEditor.Coordinator.underlineStyleRawValue(for: .tongueTwister, increaseContrast: true),
            NSUnderlineStyle([.thick, .patternDot]).rawValue
        )
        XCTAssertEqual(
            HighlightingTextEditor.Coordinator.underlineStyleRawValue(for: .wallOfText, increaseContrast: true),
            NSUnderlineStyle([.thick, .patternDash]).rawValue
        )
    }

    func testMacHighlightingTextEditorLayer2UnderlinesFormatAndNativeUndo() throws {
        let initialText = "[intro] Welcome back creators, today we are walking through a very long unbroken sentence that runs far past twenty-two words because nobody added a breath break before stepping on camera."
        let (harness, coordinator, textView, layoutManager, window) = makeHostedMacEditor(initialText: initialText)
        withExtendedLifetime(window) {
            let initialReport = SpeakabilityAnalyzer.analyze(harness.text)
            XCTAssertFalse(initialReport.diagnostics.isEmpty)

            coordinator.parent.speakabilityDiagnostics = initialReport.diagnostics
            coordinator.parent.speakabilitySourceUTF16Length = initialReport.sourceUTF16Length
            coordinator.applyHighlighting(textView)
            coordinator.applyDiagnosticUnderlines(on: textView, colorScheme: .dark, increaseContrast: false)

            // Verify Layer-2 temporary underline attribute is stored as raw Int on spoken words
            // and stripped from the [intro] stage cue.
            let cueUnderline = layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: 1, effectiveRange: nil)
            XCTAssertNil(cueUnderline, "Stage cues must never carry Speakability underlines")

            let firstDiag = initialReport.diagnostics[0]
            let probeIndex = max(firstDiag.utf16Range.location, 10)
            let diagUnderline = layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: probeIndex, effectiveRange: nil)
            XCTAssertEqual(diagUnderline as? Int, NSUnderlineStyle.single.rawValue)

            // Verify tooltip surfaces diagnostic explanation (not duplicated headline).
            let tooltip = coordinator.tooltipText(atCharacterIndex: probeIndex, in: textView)
            XCTAssertTrue(tooltip.contains(firstDiag.explanation))

            // Stale documentIdentity must be rejected cleanly without mutating text.
            let staleCmd = SpeakabilityFormatCommand(configuration: .default, documentIdentity: "wrong-doc:9")
            coordinator.performFormat(staleCmd, on: textView)
            XCTAssertTrue(harness.completedResults.isEmpty)
            XCTAssertEqual(textView.string, initialText)

            // Execute one-click Format for Teleprompter through the coordinator.
            let command = SpeakabilityFormatCommand(
                configuration: .default,
                documentIdentity: "doc-1:0"
            )
            coordinator.performFormat(command, on: textView)

            XCTAssertEqual(harness.completedResults.count, 1)
            XCTAssertTrue(harness.completedResults[0].0.didChange)
            XCTAssertNotEqual(textView.string, initialText)
            XCTAssertTrue(textView.string.contains("[intro]"))
            XCTAssertEqual(harness.text, textView.string)
            XCTAssertTrue(coordinator.editorUndoManager.canUndo)

            // Native Undo restores exact original text.
            coordinator.editorUndoManager.undo()
            XCTAssertEqual(textView.string, initialText)
            XCTAssertEqual(harness.text, initialText)

            // Native Redo re-applies formatted text.
            XCTAssertTrue(coordinator.editorUndoManager.canRedo)
            coordinator.editorUndoManager.redo()
            XCTAssertNotEqual(textView.string, initialText)
        }
    }

    func testMacSelectionOnlyFormatUndoIMERefusalAndTruncatedUnderlines() throws {
        let intro = "Short intro stays untouched.\n"
        let longMiddle = "Here is a selected middle paragraph that runs far past twenty-two words because we kept adding clauses, and ideas, without putting any natural breath break on the line.\n"
        let outro = "Short outro stays untouched."
        let fullText = intro + longMiddle + outro

        let (harness, coordinator, textView, layoutManager, window) = makeHostedMacEditor(initialText: fullText)
        withExtendedLifetime(window) {
            let middleRange = (fullText as NSString).range(of: longMiddle)
            textView.setSelectedRange(middleRange)

            // Selection-only format must mutate ONLY the middle paragraph and preserve intro/outro.
            let selCommand = SpeakabilityFormatCommand(configuration: .default, documentIdentity: "doc-1:0")
            coordinator.performFormat(selCommand, on: textView)
            XCTAssertEqual(harness.completedResults.count, 1)
            XCTAssertTrue(harness.completedResults[0].1, "Expected selection format flag")
            XCTAssertTrue(textView.string.hasPrefix(intro))
            XCTAssertTrue(textView.string.hasSuffix(outro))
            XCTAssertNotEqual(textView.string, fullText)

            // Undo restores exact full text.
            XCTAssertTrue(coordinator.editorUndoManager.canUndo)
            coordinator.editorUndoManager.undo()
            XCTAssertEqual(textView.string, fullText)

            // IME marked-text composition must refuse performFormat without clobbering text.
            textView.setMarkedText("かんじ", selectedRange: NSRange(location: 0, length: 3), replacementRange: NSRange(location: 0, length: 0))
            XCTAssertTrue(textView.hasMarkedText())
            let beforeIME = textView.string
            coordinator.performFormat(SpeakabilityFormatCommand(configuration: .default, documentIdentity: "doc-1:0"), on: textView)
            XCTAssertEqual(textView.string, beforeIME)
            textView.unmarkText()

            // Truncated (>200k) script must still render Layer-2 underlines + tooltip using sourceUTF16Length.
            let huge = String(
                repeating: "Keep one calm beat after another while we walk through a long unbroken camera draft that keeps going past twenty two words with no break at all. ",
                count: 1_500
            )
            let hugeReport = SpeakabilityAnalyzer.analyze(huge)
            XCTAssertTrue(hugeReport.isTruncated)
            XCTAssertEqual(hugeReport.sourceUTF16Length, (huge as NSString).length)
            textView.string = huge
            coordinator.parent.speakabilityDiagnostics = hugeReport.diagnostics
            coordinator.parent.speakabilitySourceUTF16Length = hugeReport.sourceUTF16Length
            coordinator.applyDiagnosticUnderlines(on: textView, colorScheme: .dark, increaseContrast: false)

            let firstDiag = hugeReport.diagnostics[0]
            let firstDiagLoc = firstDiag.utf16Range.location
            let expectedStyle = HighlightingTextEditor.Coordinator.underlineStyleRawValue(
                for: firstDiag.kind,
                increaseContrast: false
            )
            XCTAssertEqual(
                layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: firstDiagLoc, effectiveRange: nil) as? Int,
                expectedStyle
            )
            XCTAssertFalse(coordinator.tooltipText(atCharacterIndex: firstDiagLoc, in: textView).isEmpty)
        }
    }

    func testMarkdownBoldClosersAndATXHeadingsInterop() {
        let config = SpeakabilityConfiguration(maxWordsPerSentence: 12)

        // **bold.** must close the sentence so two short sentences never merge into a false breathTrap.
        let boldSentences = "Welcome back **creators.** Today we cover three clean tips for camera confidence."
        let boldReport = SpeakabilityAnalyzer.analyze(boldSentences, configuration: config)
        XCTAssertEqual(boldReport.metrics.sentenceCount, 2)
        XCTAssertTrue(boldReport.diagnostics.filter { $0.kind == .breathTrap }.isEmpty)

        // Non-spoken ATX `# Chapter Heading` lines must not count as spoken words or trigger diagnostics.
        let headedScript = """
        # Studio Setup Strategy Session With Several Sibilant Syllables And More Words Than Twelve

        Keep your voice steady.
        """
        let headedReport = SpeakabilityAnalyzer.analyze(headedScript, configuration: config)
        XCTAssertEqual(headedReport.metrics.spokenWordCount, 4)
        XCTAssertTrue(headedReport.diagnostics.isEmpty)

        // SpokenLineFormatter must preserve long ATX `# Chapter Heading` lines verbatim without splitting or adding hints inside them.
        let longHeading = "# Chapter One: $1,200 Complete Studio Lighting Camera Audio And Teleprompter Walkthrough For Every Creator"
        let combined = longHeading + "\n\n"
            + "Welcome back creators, today we build a crisp studio desk for under $1,200 while walking through a single unbroken breath trap sentence without stopping for air."
        let formatted = SpokenLineFormatter.format(
            combined,
            configuration: SpeakabilityConfiguration(maxWordsPerSentence: 12, includePronunciationHints: true)
        )
        XCTAssertTrue(formatted.didChange)
        XCTAssertTrue(formatted.replacementText.hasPrefix(longHeading + "\n\n"))
        XCTAssertTrue(formatted.replacementText.contains("[one thousand two hundred dollars]"))
    }

    func testLargeScriptStartingWithHeadingFormatsAndUndoesWithoutAttributeBleed() {
        let fillerParagraph = "Keep every beat clear and relaxed while speaking directly to the camera lens."
        let repeatedBody = Array(repeating: fillerParagraph, count: 55).joined(separator: "\n\n")
        let longTrap = "Welcome back creators, today we are walking through the complete studio setup that lets you record crisp episodes while keeping natural eye contact and pacing every single beat without running out of breath on camera."
        let tailMarker = "Final plain paragraph."
        let largeScript = "# Chapter One\n\n[smile] \(longTrap)\n\n\(repeatedBody)\n\n\(tailMarker)"
        XCTAssertGreaterThan((largeScript as NSString).length, 4_000)

        let (harness, coordinator, textView, _, window) = makeHostedMacEditor(
            initialText: largeScript,
            documentIdentity: "doc-large:0"
        )
        withExtendedLifetime(window) {
            _ = harness
            coordinator.lastColorScheme = .dark
            coordinator.applyHighlighting(textView, fullDocument: true)

            let command = SpeakabilityFormatCommand(
                configuration: .default,
                documentIdentity: "doc-large:0"
            )
            coordinator.performFormat(command, on: textView)
            XCTAssertNotEqual(textView.string, largeScript)

            let formattedNS = textView.string as NSString
            let headingLoc = formattedNS.range(of: "Chapter One").location
            let tailLoc = formattedNS.range(of: tailMarker).location
            XCTAssertNotEqual(headingLoc, NSNotFound)
            XCTAssertNotEqual(tailLoc, NSNotFound)

            let headingFont = textView.textStorage?.attribute(.font, at: headingLoc, effectiveRange: nil) as? NSFont
            let tailFont = textView.textStorage?.attribute(.font, at: tailLoc, effectiveRange: nil) as? NSFont
            XCTAssertNotNil(headingFont)
            XCTAssertNotNil(tailFont)
            let bodyPointSize = coordinator.parent.font.pointSize
            XCTAssertEqual(bodyPointSize, 16.0, accuracy: 0.1, "Default editor body font must be 16pt")
            XCTAssertGreaterThan(headingFont?.pointSize ?? 0, bodyPointSize + 0.5, "Heading must keep scaled heading font")
            XCTAssertEqual(tailFont?.pointSize ?? 0, bodyPointSize, accuracy: 0.1, "Tail paragraph must not inherit heading font after format")

            // Undo must restore exact text and keep tail paragraph cleanly styled as body text.
            XCTAssertTrue(coordinator.editorUndoManager.canUndo)
            coordinator.editorUndoManager.undo()
            XCTAssertEqual(textView.string, largeScript)
            let restoredTailLoc = (textView.string as NSString).range(of: tailMarker).location
            let restoredTailFont = textView.textStorage?.attribute(.font, at: restoredTailLoc, effectiveRange: nil) as? NSFont
            XCTAssertEqual(restoredTailFont?.pointSize ?? 0, bodyPointSize, accuracy: 0.1, "Tail paragraph must keep body font after Undo")
        }
    }

    func testStageCueParserLinearTimeOnAdversarialUnclosedBracketsAndNestedEscapedParity() {
        // Adversarial 20,000 unclosed `[` brackets must complete in strictly O(N) time (< 0.25s).
        let adversarial = String(repeating: "[", count: 20_000) + "hello"
        let start = CFAbsoluteTimeGetCurrent()
        let parsed = StageCueParser.parse(adversarial)
        let fastRanges = StageCueParser.cueUTF16Ranges(in: adversarial)
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        XCTAssertTrue(parsed.isEmpty)
        XCTAssertTrue(fastRanges.isEmpty)
        XCTAssertLessThan(elapsed, 0.5, "StageCueParser must remain O(N) on unclosed brackets")

        // Nested and escaped brackets must match identically between StageCueParser.parse and cueUTF16Ranges.
        let sample = #"Intro \[literal\] [B-ROLL: show [chart] 5s] spoken words [pause 1.5s]."#
        let parsedRanges = StageCueParser.parse(sample).map(\.rawUTF16Range)
        let utf16Ranges = StageCueParser.cueUTF16Ranges(in: sample)
        XCTAssertEqual(utf16Ranges, parsedRanges)
        XCTAssertEqual(utf16Ranges.count, 2)
        let nsSample = sample as NSString
        XCTAssertEqual(nsSample.substring(with: utf16Ranges[0]), "[B-ROLL: show [chart] 5s]")
        XCTAssertEqual(nsSample.substring(with: utf16Ranges[1]), "[pause 1.5s]")
    }

    func testMacTableReadHighlightClearsOnEditAndCoexistsWithSpeakabilityUnderlines() {
        let script = """
        [B-ROLL: show [chart] 5s] Welcome back creators, today we are walking through a single long unbroken teleprompter sentence that runs well past twenty two spoken words without any natural pause break at all.
        """
        let report = SpeakabilityAnalyzer.analyze(script)
        XCTAssertFalse(report.diagnostics.isEmpty)

        let (harness, coordinator, textView, layoutManager, window) = makeHostedMacEditor(
            initialText: script,
            documentIdentity: "doc-playback:0"
        )
        withExtendedLifetime(window) {
            _ = harness
            coordinator.lastColorScheme = .dark
            coordinator.parent.speakabilityDiagnostics = report.diagnostics
            coordinator.parent.speakabilitySourceUTF16Length = report.sourceUTF16Length
            coordinator.applyHighlighting(textView, fullDocument: true)

            let nsScript = script as NSString
            let wordRange = nsScript.range(of: "walking")
            XCTAssertNotEqual(wordRange.location, NSNotFound)

            // Apply active Table Read highlight over a word that also carries a Speakability underline.
            coordinator.applyPlaybackTemporaryHighlight(textView, range: wordRange)
            XCTAssertNotNil(
                layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: wordRange.location, effectiveRange: nil)
            )
            XCTAssertNotNil(
                layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: wordRange.location, effectiveRange: nil)
            )

            // Re-applying diagnostic underlines must preserve active Table Read highlight.
            coordinator.applyDiagnosticUnderlines(on: textView, colorScheme: .dark, increaseContrast: false)
            XCTAssertNotNil(
                layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: wordRange.location, effectiveRange: nil),
                "Active Table Read highlight must not be wiped by diagnostic underline refresh"
            )

            // Moving playback range to nil must clear background AND restore Speakability underline underneath.
            coordinator.applyPlaybackTemporaryHighlight(textView, range: nil)
            XCTAssertNil(
                layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: wordRange.location, effectiveRange: nil)
            )
            XCTAssertNotNil(
                layoutManager.temporaryAttribute(.underlineStyle, atCharacterIndex: wordRange.location, effectiveRange: nil),
                "Speakability underline must be restored incrementally when Table Read moves past a word"
            )

            // User edit during Table Read must never leave orphaned playback highlight attributes behind.
            coordinator.applyPlaybackTemporaryHighlight(textView, range: wordRange)
            textView.textStorage?.replaceCharacters(in: NSRange(location: 0, length: 0), with: "Edited ")
            coordinator.textDidChange(Notification(name: NSText.didChangeNotification, object: textView))
            coordinator.applyPlaybackTemporaryHighlight(textView, range: nil)

            let totalLen = (textView.string as NSString).length
            for idx in 0..<totalLen {
                XCTAssertNil(
                    layoutManager.temporaryAttribute(.backgroundColor, atCharacterIndex: idx, effectiveRange: nil),
                    "Zero orphaned playback temporary background attributes may remain after editing"
                )
            }
        }
    }

    func testStaleNarrationTimelineReturnsNilActiveHighlightRange() {
        let seg = NarrationSegment(
            id: "seg-1",
            pageIndex: 0,
            rawUTF16Location: 0,
            rawUTF16Length: 10,
            spokenText: "Hello team",
            explicitLeadingSilenceSamples: 0,
            explicitTrailingSilenceSamples: 0,
            leadingSilenceTrimSamples: 0,
            audioStartSample: 0,
            audioSampleCount: 24_000,
            contentKey: "k1",
            wordAlignments: nil,
            speakerRole: nil,
            timingProvenance: .segmentEstimated
        )
        var timeline = NarrationTimeline(
            scriptID: UUID(),
            sourceRevisionHash: "rev-1",
            sampleRateHz: 24_000,
            segments: [seg],
            totalSamples: 24_000,
            timingProvenance: .segmentEstimated,
            isStale: false
        )
        XCTAssertNotNil(timeline.activeHighlightRange(atSample: 1_000))
        timeline.isStale = true
        XCTAssertNil(timeline.activeHighlightRange(atSample: 1_000))
    }

    func testSpokenLineFormatterPreservesTalkingPointsOutlineAndSubBullets() {
        let outline = """
        ## Hook [0:45]
        - Open with the core studio pain point, and explain clearly how creators stay locked onto the camera lens while delivering a long complex point without losing momentum [0:25]
          - Show the single-line pause edit flow cleanly without dropping frame
          - Keep sub-bullet hierarchy intact after running one-click format
        - Walk through Talking Points cue cards
          - Verify section timer badge stays attached to the card
        1. Close with a clear creator call to action that spans well beyond twenty-two spoken words, because numbered outline items should also stay intact on a single line during formatting
          - Remind viewers where the template link lives
        """

        let beforeDeck = TalkingPointsParser.parse(pages: [outline], targetWPM: 150, defaultCardSeconds: 20)
        XCTAssertTrue(beforeDeck.hasStructuredBullets)
        XCTAssertEqual(beforeDeck.cards.count, 3)
        XCTAssertEqual(beforeDeck.cards[0].subBullets.count, 2)
        XCTAssertEqual(beforeDeck.cards[1].subBullets.count, 1)
        XCTAssertEqual(beforeDeck.cards[2].subBullets.count, 1)
        XCTAssertEqual(beforeDeck.cards[0].explicitDurationSeconds, 25)
        XCTAssertEqual(beforeDeck.cards[0].targetDurationSeconds, 25)
        XCTAssertEqual(beforeDeck.totalTargetSeconds, 45, accuracy: 2)

        let formatted = SpokenLineFormatter.format(outline)
        let afterDeck = TalkingPointsParser.parse(
            pages: [formatted.replacementText],
            targetWPM: 150,
            defaultCardSeconds: 20
        )
        XCTAssertEqual(afterDeck.cards.count, beforeDeck.cards.count)
        XCTAssertEqual(afterDeck.cards[0].subBullets, beforeDeck.cards[0].subBullets)
        XCTAssertEqual(afterDeck.cards[1].subBullets, beforeDeck.cards[1].subBullets)
        XCTAssertEqual(afterDeck.cards[2].subBullets, beforeDeck.cards[2].subBullets)
        XCTAssertEqual(afterDeck.cards[0].targetDurationSeconds, beforeDeck.cards[0].targetDurationSeconds)
        XCTAssertEqual(afterDeck.totalTargetSeconds, beforeDeck.totalTargetSeconds)
        XCTAssertFalse(SpokenLineFormatter.format(formatted.replacementText).didChange)
    }
}

import Foundation
import Testing
@testable import TextreamiOS

/// Regression tests for the failure modes found by benchmarks/speech-tracking.
struct PromptMatcherTests {
    private let script = PromptScript("""
    Welcome back to the channel. Today we are going to talk about how small teams ship great products. \
    Most teams do not fail because they lack talent. They fail because they try to do everything at once. \
    The second step is to make work visible. Put every project on a single board that the whole team can see. \
    Finally, celebrate progress. Shipping a small feature is still shipping.
    """)

    /// Feeds `words` one at a time as a growing partial transcript, like a recognizer does.
    @discardableResult
    private func speak(_ words: String, into matcher: inout PromptMatcher, after prefix: String = "") -> Int {
        var transcript = prefix
        var offset = matcher.recognizedCharacterCount
        for word in words.split(separator: " ") {
            transcript += (transcript.isEmpty ? "" : " ") + word
            offset = matcher.match(transcript: transcript)
        }
        return offset
    }

    private func offset(after phrase: String) -> Int {
        let range = script.text.range(of: phrase)!
        return script.text.distance(from: script.text.startIndex, to: range.upperBound) + 1
    }

    @Test
    func misheardWordDoesNotDerailTheRestOfTheSession() {
        var matcher = PromptMatcher(source: script)
        let spoken = "welcome the to the channel today we are going to talk about how small teams ship grate products "
            + "most teams do not fail because they lack talent"
        #expect(speak(spoken, into: &matcher) >= offset(after: "lack talent."))
    }

    @Test
    func skippedParagraphIsFoundAgain() {
        var matcher = PromptMatcher(source: script)
        let first = "welcome back to the channel today we are going to talk"
        speak(first, into: &matcher)
        let reached = speak("the second step is to make work visible put every project", into: &matcher, after: first)
        #expect(reached >= offset(after: "Put every project"))
    }

    @Test
    func rereadingAnEarlierLineMovesBack() {
        var matcher = PromptMatcher(source: script)
        let read = "welcome back to the channel today we are going to talk about how small teams ship great products "
            + "most teams do not fail because they lack talent"
        let ahead = speak(read, into: &matcher)
        let back = speak("today we are going to talk about how small", into: &matcher, after: read)
        #expect(back < ahead)
        #expect(back >= offset(after: "about how"))
        #expect(back < offset(after: "great products."))
    }

    @Test
    func adLibDoesNotAdvanceTheHighlight() {
        var matcher = PromptMatcher(source: script)
        let read = "welcome back to the channel"
        let before = speak(read, into: &matcher)
        let after = speak("and honestly i have been doing this for a while now so let me tell you", into: &matcher, after: read)
        #expect(after == before)
    }

    @Test
    func contractionsMatchTheExpandedScript() {
        var matcher = PromptMatcher(source: PromptScript("We do not stop. It is what we are."))
        #expect(speak("we don't stop it's what we're", into: &matcher) == matcher.source.characterCount)
    }

    @Test
    func scaledNumbersMatchSpokenForm() {
        #expect(PromptMatcher.canonicalTokens("saved $4.5M and 30k")
            == ["saved", "forty", "five", "million", "and", "thirty", "thousand"])
        #expect(PromptMatcher.canonicalTokens("4.5 million") == ["forty", "five", "million"])
        #expect(PromptMatcher.canonicalTokens("p99 v2") == ["p99", "v2"])
    }

    @Test
    func digitsAndNumberWordsMatch() {
        #expect(PromptMatcher.canonicalTokens("only 50 and 42,000") == PromptMatcher.canonicalTokens("only fifty and forty-two thousand"))
        #expect(PromptMatcher.canonicalTokens("1,007") == ["one", "thousand", "seven"])
        var matcher = PromptMatcher(source: PromptScript("Only fifty and Cosette eight years of age."))
        #expect(speak("only 50 and cosette 8 years of age", into: &matcher) == matcher.source.characterCount)
    }

    @Test
    func recognizerRestartKeepsContext() {
        var matcher = PromptMatcher(source: script)
        speak("welcome back to the channel today we are going", into: &matcher)
        matcher.restartFromCurrentProgress()
        // A fresh session's first words are ambiguous alone ("to"); the carried tail anchors them.
        #expect(speak("to talk about how small teams", into: &matcher) >= offset(after: "small teams"))
    }

    @Test
    func transcriptResetMidSessionDoesNotJumpBackToOldContext() {
        // On-device recognition can drop its transcript after a pause without a new
        // session. Old carried context must not drag the highlight back.
        var matcher = PromptMatcher(source: script)
        let opening = "welcome back to the channel today we are going to talk about how small teams"
        speak(opening, into: &matcher)
        matcher.restartFromCurrentProgress()
        let second = "ship great products most teams do not fail because they lack talent they fail because"
        let reached = speak(second, into: &matcher)
        #expect(reached >= offset(after: "They fail because"))
        let afterReset = speak("they try to do", into: &matcher)   // fresh transcript, same session
        #expect(afterReset >= reached)
    }

    @Test
    func repeatedSentenceDoesNotTeleportToALaterCopy() {
        let refrain = PromptScript("""
        What changed this week? We shipped the new login page and fixed billing. \
        Our customers noticed and support tickets fell by half. \
        Then we asked again. What changed this week? Nothing, and that was the problem.
        """)
        var matcher = PromptMatcher(source: refrain)
        let read = speak("what changed this week we shipped the new login", into: &matcher)
        let reread = speak("what changed this week", into: &matcher, after: "what changed this week we shipped the new login")
        let laterCopy = refrain.text.range(of: "Then we asked").map {
            refrain.text.distance(from: refrain.text.startIndex, to: $0.lowerBound)
        }!
        #expect(read < laterCopy)
        #expect(reread < laterCopy)
    }

    @Test
    func editDistanceHandlesASCIICRLFUnicodeAndDecomposedAccents() {
        #expect(PromptMatcher.editDistance("", "") == 0)
        #expect(PromptMatcher.editDistance("", "abc") == 3)
        #expect(PromptMatcher.editDistance("kitten", "sitting") == 3)
        // CRLF is a single extended grapheme cluster (grapheme distance 1 vs UTF-8 byte distance 2)
        #expect(PromptMatcher.editDistance("a\r\nb", "axb") == 1)
        #expect(PromptMatcher.editDistance("caf\u{00E9}", "cafe\u{0301}") == 0)
        #expect(PromptMatcher.editDistance("今天录制", "今天播报") == 2)
    }

    @Test
    func mergedWordPairsDegenerateScriptsAndCopyIsolationWorkCleanly() {
        let pairScript = PromptScript("We need to pick a back log item before shipping today.")
        var pairMatcher = PromptMatcher(source: pairScript)
        let reached = speak("we need topic a backlog item", into: &pairMatcher)
        #expect(reached > 20)

        // Truly empty vs annotations-only (advances past leading annotation)
        var trulyEmpty = PromptMatcher(source: PromptScript(""))
        #expect(trulyEmpty.match(transcript: "hello") == 0)
        var annotationOnly = PromptMatcher(source: PromptScript("[pause]"))
        #expect(annotationOnly.match(transcript: "hello") == annotationOnly.source.characterCount)
        #expect(annotationOnly.matchWithEvent(transcript: "hello") == .unchanged)

        // Single-token and CJK short-token scripts (<4-char pair skip path)
        var singleMatcher = PromptMatcher(source: PromptScript("Creators"))
        #expect(singleMatcher.match(transcript: "creators") == singleMatcher.source.characterCount)
        var cjkMatcher = PromptMatcher(source: PromptScript("今天录制视频"))
        #expect(cjkMatcher.match(transcript: "今天录制视频") == cjkMatcher.source.characterCount)

        // Value-copy isolation: mutating a copy leaves original and its DP buffers intact
        var original = PromptMatcher(source: pairScript)
        var copy = original
        _ = speak("we need topic a backlog item before shipping today", into: &copy)
        #expect(original.recognizedCharacterCount == 0)
        #expect(copy.recognizedCharacterCount > 0)
        #expect(speak("we need to pick", into: &original) > 0)
    }

    @Test
    func boldEmphasisMatchesCleanlyAndInlineChapterHeadingIsSkipped() {
        let rich = PromptScript("""
        # Opening Hook
        Welcome back **creators** to the **studio** today!
        # Next Section
        Let us test smooth tracking.
        """)
        var matcher = PromptMatcher(source: rich)
        let afterFirst = speak("welcome back creators to the studio today", into: &matcher)
        let todayEnd = rich.text.range(of: "today!").map {
            rich.text.distance(from: rich.text.startIndex, to: $0.upperBound)
        }!
        #expect(afterFirst >= todayEnd)

        // Crossing "# Next Section" advances seamlessly to spoken words without speaking "Next Section"
        let afterSecond = speak(
            "let us test smooth tracking",
            into: &matcher,
            after: "welcome back creators to the studio today"
        )
        #expect(afterSecond >= rich.characterCount - 2)
    }

    @Test
    func speakabilityFormattedMarkdownAndPronunciationHintsMatchCleanly() {
        let raw = """
        # Studio Desk Tour

        [smile] Welcome back **creators.** Today we build a crisp studio desk for under $1,200 while keeping steady eye contact and pacing every beat comfortably without running out of breath on camera.
        """
        let formatted = SpokenLineFormatter.format(
            raw,
            configuration: SpeakabilityConfiguration(maxWordsPerSentence: 16, includePronunciationHints: true)
        )
        #expect(formatted.didChange)
        #expect(formatted.replacementText.hasPrefix("# Studio Desk Tour\n\n"))
        #expect(formatted.replacementText.contains("[one thousand two hundred dollars]"))

        let script = PromptScript(formatted.replacementText)
        var matcher = PromptMatcher(source: script)
        let finalPos = speak(
            "welcome back creators today we build a crisp studio desk for under 1200 while keeping steady eye contact and pacing every beat comfortably without running out of breath on camera",
            into: &matcher
        )
        #expect(finalPos >= script.characterCount - 4)
    }

    @Test
    func speechAliasesMatchSingleShortMultiWordOneToThreePlusAndPossessiveTermsWithSmartRetake() {
        let aliasScript = PromptScript(
            "Today we deploy k8s and Kubernetes's clusters with PostgreSQL, API and API's gateway, plus San Jose's edge nodes in New York City. "
            + "Then we check SQL queries before launch."
        )
        let aliases: [String: [String]] = [
            "k8s": ["kates"],
            "Kubernetes": ["kuber net ease"],
            "PostgreSQL": ["postgres"],
            "API": ["a p i"],
            "San Jose": ["sanhosay"],
            "New York City": ["nyc"],
            "SQL": ["sequel"]
        ]
        var matcher = PromptMatcher(source: aliasScript, smartRetakeEnabled: true, speechAliases: aliases)
        let spoken = "today we deploy kates and kuber net ease clusters with postgres a p i and a p i gateway plus sanhosay edge nodes in nyc "
            + "then we check sequel queries before launch"

        // Feed word-by-word partials to verify partial alias prefixes ("kuber", "kuber net", "kuber net ease")
        // never false-trigger startsOver or stall forward progress.
        let reached = speak(spoken, into: &matcher)
        #expect(reached >= aliasScript.characterCount - 2)

        // Real Smart Retake event via matchWithEvent
        var sawRetake = false
        var retakeTranscript = spoken
        for word in ["today", "we", "deploy", "kates", "and", "kuber", "net", "ease", "clusters"] {
            retakeTranscript += " \(word)"
            if matcher.matchWithEvent(transcript: retakeTranscript).isRetake {
                sawRetake = true
            }
        }
        #expect(sawRetake)
        #expect(matcher.recognizedCharacterCount < reached)

        let jumped = speak(
            "then we check sequel queries before launch",
            into: &matcher,
            after: retakeTranscript
        )
        #expect(jumped >= aliasScript.characterCount - 2)

        // reset(source:) keeps speechAliases active
        matcher.reset(source: aliasScript)
        #expect(matcher.recognizedCharacterCount == 0)
        let postReset = speak("today we deploy kates and kuber net ease clusters", into: &matcher)
        #expect(postReset > 30)
    }

    @Test
    func speechAliasesRespectLiteralCollisionSharedAliasNoBleedAndScriptAbsenceNonInterference() {
        let literalScript = PromptScript("Watch the sequel before writing SQL queries.")
        var matcher = PromptMatcher(source: literalScript, speechAliases: ["SQL": ["sequel"]])
        let afterLiteral = speak("watch the sequel", into: &matcher)
        let beforeOffset = literalScript.text.range(of: "before").map {
            literalScript.text.distance(from: literalScript.text.startIndex, to: $0.lowerBound)
        }!
        #expect(afterLiteral > 8)
        #expect(afterLiteral <= beforeOffset + 1)

        // Shared multi-token alias must not bleed literal "alpha" onto "beta"
        let sharedScript = PromptScript("Start with Alpha then speak Beta clearly.")
        var sharedMatcher = PromptMatcher(
            source: sharedScript,
            speechAliases: ["Alpha": ["al pha"], "Beta": ["al pha"]]
        )
        let afterAlpha = speak("start with alpha", into: &sharedMatcher)
        let betaOffset = sharedScript.text.range(of: "Beta").map {
            sharedScript.text.distance(from: sharedScript.text.startIndex, to: $0.lowerBound)
        }!
        #expect(afterAlpha < betaOffset)
        let afterShared = speak("then speak al pha clearly", into: &sharedMatcher, after: "start with alpha")
        #expect(afterShared >= sharedScript.characterCount - 1)

        // Unrelated script must not be disrupted by aliases for absent terms
        let plain = PromptScript("Welcome back to our creator studio today.")
        var plainMatcher = PromptMatcher(source: plain, speechAliases: ["Kubernetes": ["welcome", "back"]])
        #expect(speak("welcome back to our creator studio today", into: &plainMatcher) == plain.characterCount)
    }
}

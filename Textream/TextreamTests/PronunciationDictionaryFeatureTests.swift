//
//  PronunciationDictionaryFeatureTests.swift
//  TextreamTests
//
//  End-to-end unit tests for Issue #39 (Custom Pronunciation & Phonetic Dictionary):
//  - AC1: CRUD, edit-in-place UUID preservation, duplicate-key tombstone convergence,
//         sanitization, lossy persistence + quarantine, dirty-only CloudKit sync,
//         concurrent-edit preservation, pull-only APNs, and account-change reset.
//  - AC2: O(W+D) phonetic hint matching (CJK, C#/C++, multi-word, possessive, cues/headings,
//         cross-sentence/paragraph guards, project overrides) and macOS WordFlowLayout
//         cache invalidation, rubyPrefixCounts, and charOffset invariance.
//  - AC3: PromptMatcher speech alias equivalence (1->1, short <4-char, 1->2, 1->3+,
//         multi-token script, possessives, incremental partials without startsOver,
//         Smart Retake, Far Jump, literal collision guard, reset) and SpeechRecognizer
//         alias preservation & prioritized contextualStrings.
//

import AppKit
import Foundation
import XCTest
@testable import Textream

final class PronunciationDictionaryFeatureTests: XCTestCase {

    // MARK: - Helpers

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

    // MARK: - AC1: CRUD, Edit-in-Place, Tombstone Convergence, Sanitization & Persistence

    func testEditInPlacePreservesUUIDMandarinAndScopeAndSoftDeletesDuplicateKey() {
        let scriptID = UUID()
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        let original = PronunciationEntry(
            term: "Kubernetes",
            localeIdentifier: "en-US",
            scope: .project(scriptID),
            asrRecognitionAliases: ["kuber net ease"],
            synthesisSpokenAlias: "koo-ber-NET-eez",
            displayPhoneticHint: "koo-ber-NET-eez",
            mandarinPinyin: "kù bó ní sī",
            mandarinBopomofo: "ㄎㄨˋ",
            createdAt: t0,
            updatedAt: t0
        )
        let colliding = PronunciationEntry(
            term: "k8s",
            localeIdentifier: "en-US",
            scope: .global,
            asrRecognitionAliases: ["kates"],
            displayPhoneticHint: "KATES",
            createdAt: t0,
            updatedAt: t0
        )

        var deviceA = PronunciationDictionary(entries: [original, colliding])
        let deviceB = deviceA

        // Rename `original` in place to collide with `colliding`'s `(term, scope, locale)`
        let edited = PronunciationEntry(
            id: original.id,
            term: "k8s",
            localeIdentifier: "en-US",
            scope: .global,
            asrRecognitionAliases: ["k eights", "kates"],
            synthesisSpokenAlias: "koo-ber-NET-eez",
            displayPhoneticHint: "KAY-eights",
            mandarinPinyin: original.mandarinPinyin,
            mandarinBopomofo: original.mandarinBopomofo,
            createdAt: original.createdAt,
            updatedAt: t0
        )
        deviceA.upsert(edited, replacingID: original.id, now: t0.addingTimeInterval(5))

        // UUID, Mandarin fields, and updated scope preserved on the edited record
        let active = deviceA.activeEntries
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active[0].id, original.id)
        XCTAssertEqual(active[0].term, "k8s")
        XCTAssertEqual(active[0].scope, .global)
        XCTAssertEqual(active[0].displayPhoneticHint, "KAY-eights")
        XCTAssertEqual(active[0].mandarinPinyin, "kù bó ní sī")
        XCTAssertEqual(active[0].mandarinBopomofo, "ㄎㄨˋ")

        // The colliding record was soft-deleted as a tombstone with a monotonic timestamp
        let tombstone = deviceA.entries.first { $0.id == colliding.id }
        XCTAssertNotNil(tombstone?.deletedAt)
        XCTAssertGreaterThan(tombstone!.syncTimestamp, colliding.syncTimestamp)

        // Two-device merge MUST converge without resurrecting the colliding UUID
        let mergedAB = PronunciationDictionary.merge(local: deviceA.entries, remote: deviceB.entries)
        let mergedBA = PronunciationDictionary.merge(local: deviceB.entries, remote: deviceA.entries)
        XCTAssertEqual(mergedAB, mergedBA)
        let activeAfterMerge = PronunciationDictionary(entries: mergedAB).activeEntries
        XCTAssertEqual(activeAfterMerge.count, 1)
        XCTAssertEqual(activeAfterMerge[0].id, original.id)
        XCTAssertEqual(activeAfterMerge[0].displayPhoneticHint, "KAY-eights")
    }

    func testSanitizationStripsControlBidiNewlinesAndCapsLengths() {
        let noisy = PronunciationEntry(
            term: "  Ku\u{202E}ber\n\tnetes\u{0007}  ",
            localeIdentifier: "en_US\n",
            asrRecognitionAliases: [
                "  kuber\nnet\u{200F}ease ",
                "",
                "   ",
                "kuber net ease", // duplicate after normalization
                String(repeating: "a", count: 200)
            ] + (0..<25).map { "alias-\($0)" },
            displayPhoneticHint: "koo\r\nber-\u{202E}NET-eez " + String(repeating: "x", count: 120)
        )
        let clean = noisy.sanitized()
        XCTAssertFalse(clean.term.contains("\n"))
        XCTAssertFalse(clean.term.contains("\u{202E}"))
        XCTAssertFalse(clean.term.contains("\u{0007}"))
        XCTAssertEqual(clean.term, "Kuber netes")
        XCTAssertLessThanOrEqual(clean.displayPhoneticHint?.count ?? 0, PronunciationEntryLimits.maxHintCharacters)
        XCTAssertFalse(clean.displayPhoneticHint?.contains("\r") ?? false)
        XCTAssertFalse(clean.displayPhoneticHint?.contains("\u{202E}") ?? false)
        XCTAssertLessThanOrEqual(clean.asrRecognitionAliases.count, PronunciationEntryLimits.maxAliasesPerEntry)
        XCTAssertTrue(clean.asrRecognitionAliases.allSatisfy { $0.count <= PronunciationEntryLimits.maxAliasCharacters })
    }

    func testPersistenceLossyDecodeQuarantinesCorruptFileAndRoundTrips() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DantePronPersistence-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let fileURL = tempDir.appendingPathComponent("dictionary.json")
        let persistence = PronunciationDictionaryPersistence(fileURL: fileURL)

        // 1. Round-trip clean dictionary
        let entry = PronunciationEntry(
            term: "PostgreSQL",
            asrRecognitionAliases: ["postgres", "post gres"],
            displayPhoneticHint: "POST-gres-Q-L"
        )
        persistence.save(PronunciationDictionary(entries: [entry]))
        let loaded = persistence.load()
        XCTAssertEqual(loaded.activeEntries.count, 1)
        XCTAssertEqual(loaded.activeEntries[0].id, entry.id)
        XCTAssertEqual(loaded.activeEntries[0].displayPhoneticHint, "POST-gres-Q-L")

        // 2. Partial corruption: one valid entry + one malformed object -> lossy load rescues valid entry
        let validJSON = try XCTUnwrap(String(data: ScriptLibraryJSONCodec.makeEncoder().encode(entry), encoding: .utf8))
        let partialJSON = "{\"entries\":[\(validJSON),{\"id\":\"not-a-uuid\",\"term\":123}]}"
        try partialJSON.data(using: .utf8)!.write(to: fileURL)
        let rescued = persistence.load()
        XCTAssertEqual(rescued.activeEntries.count, 1)
        XCTAssertEqual(rescued.activeEntries[0].term, "PostgreSQL")

        // 3. Total corruption -> quarantined aside, returns empty dictionary
        try Data("<<<not json>>>".utf8).write(to: fileURL)
        let recovered = persistence.load()
        XCTAssertTrue(recovered.entries.isEmpty)
        let files = try FileManager.default.contentsOfDirectory(atPath: tempDir.path)
        XCTAssertTrue(files.contains { $0.hasPrefix("dictionary.corrupt-") && $0.hasSuffix(".json") })
    }

    @MainActor
    func testSyncCoordinatorDirtyOnlyPushConcurrentEditPullOnlyAPNsAndAccountChange() async {
        let t0 = Date(timeIntervalSince1970: 1_770_000_000)
        let existingRemote = PronunciationEntry(
            term: "Dante",
            asrRecognitionAliases: ["donte"],
            displayPhoneticHint: "DAHN-tay",
            createdAt: t0,
            updatedAt: t0
        )
        let transport = InMemoryPronunciationSyncTransport(initialEntries: [existingRemote], available: true)
        let coordinator = PronunciationSyncCoordinator(transport: transport)

        // 1. Clean sync with identical local & remote -> ZERO pushes (dirty-only)
        var local = PronunciationDictionary(entries: [existingRemote])
        let first = await coordinator.synchronizeWithOutcome(snapshotProvider: { local }, enabled: true)
        XCTAssertTrue(first.didSucceed)
        XCTAssertEqual(transport.pushCallCount, 0)

        // 2. Local edit added DURING network fetch await MUST be preserved and pushed!
        let concurrentEntry = PronunciationEntry(
            term: "Nginx",
            asrRecognitionAliases: ["engine x"],
            displayPhoneticHint: "EN-jin-ex",
            createdAt: t0.addingTimeInterval(10),
            updatedAt: t0.addingTimeInterval(10)
        )
        transport.onBeforeFetch = { @MainActor in
            local.upsert(concurrentEntry, now: t0.addingTimeInterval(10))
        }
        let second = await coordinator.synchronizeWithOutcome(snapshotProvider: { local }, enabled: true)
        transport.onBeforeFetch = nil
        XCTAssertTrue(second.didSucceed)
        XCTAssertEqual(transport.pushCallCount, 1)
        XCTAssertEqual(transport.lastPushedEntries.map(\.term), ["Nginx"])
        XCTAssertEqual(second.dictionary.activeEntries.count, 2)

        // 3. Pull-only APNs fetch brings remote entry WITHOUT pushing back
        let remoteOnly = PronunciationEntry(
            term: "SQLite",
            asrRecognitionAliases: ["sequel light"],
            displayPhoneticHint: "SEE-kwul-lite",
            createdAt: t0.addingTimeInterval(20),
            updatedAt: t0.addingTimeInterval(20)
        )
        transport.seedRemote([remoteOnly])
        let pushCountBeforePull = transport.pushCallCount
        let pullOutcome = await coordinator.pullRemoteChanges(snapshotProvider: { second.dictionary }, enabled: true)
        XCTAssertEqual(pullOutcome.result, .newData)
        XCTAssertEqual(transport.pushCallCount, pushCountBeforePull)
        XCTAssertTrue(pullOutcome.dictionary.activeEntries.contains { $0.term == "SQLite" })

        // 4. Account change resets cached transport state
        await coordinator.handleAccountChanged()
        XCTAssertEqual(transport.accountResetCount, 1)
    }

    @MainActor
    func testScriptLibraryStorePronunciationPersistenceSyncAndPullOnlyNotification() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("DanteStorePron-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let scriptFile = tempDir.appendingPathComponent("scripts.json")
        let pronFile = tempDir.appendingPathComponent("pronunciations.json")
        let scriptTransport = InMemoryScriptSyncTransport(initialScripts: [], available: true)
        let pronTransport = InMemoryPronunciationSyncTransport(initialEntries: [], available: true)

        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: scriptFile),
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            notifyService: false,
            pronunciationPersistence: PronunciationDictionaryPersistence(fileURL: pronFile),
            pronunciationSyncCoordinator: PronunciationSyncCoordinator(transport: pronTransport)
        )

        let entry = PronunciationEntry(
            term: "PyTorch",
            asrRecognitionAliases: ["pie torch"],
            displayPhoneticHint: "PIE-torch"
        )
        store.upsertPronunciationEntry(entry)
        XCTAssertEqual(store.pronunciationDictionary.activeEntries.count, 1)

        // Persisted synchronously -> fresh store instance sees it immediately
        let reloaded = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: scriptFile),
            syncCoordinator: ScriptSyncCoordinator(transport: scriptTransport),
            notifyService: false,
            pronunciationPersistence: PronunciationDictionaryPersistence(fileURL: pronFile),
            pronunciationSyncCoordinator: PronunciationSyncCoordinator(transport: pronTransport)
        )
        XCTAssertEqual(reloaded.pronunciationDictionary.activeEntries.map(\.term), ["PyTorch"])

        // Cloud sync pushes to remote transport
        await store.syncWithCloud()
        XCTAssertTrue(pronTransport.storedEntries().contains { $0.term == "PyTorch" })

        // Remote silent push pulls new pronunciation without echoing pushes
        let remoteEntry = PronunciationEntry(
            term: "Supabase",
            asrRecognitionAliases: ["super base"],
            displayPhoneticHint: "SOO-puh-base"
        )
        pronTransport.seedRemote([remoteEntry])
        let pushesBefore = pronTransport.pushCallCount
        let pullResult = await store.handleRemoteCloudKitNotification()
        XCTAssertEqual(pullResult, .newData)
        XCTAssertEqual(pronTransport.pushCallCount, pushesBefore)
        XCTAssertTrue(store.pronunciationDictionary.activeEntries.contains { $0.term == "Supabase" })
    }

    // MARK: - AC2: Phonetic Hint Matching & macOS WordFlowLayout Invariants

    func testPhoneticHintsMatchSingleMultiWordPossessiveCJKAndSymbolTerms() {
        let scriptID = UUID()
        let dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Kubernetes", scope: .global, displayPhoneticHint: "GLOBAL-kube"),
            PronunciationEntry(term: "Kubernetes", scope: .project(scriptID), displayPhoneticHint: "koo-ber-NET-eez"),
            PronunciationEntry(term: "C#", scope: .global, displayPhoneticHint: "see-SHARP"),
            PronunciationEntry(term: "C++", scope: .global, displayPhoneticHint: "see-plus-PLUS"),
            PronunciationEntry(term: "San Jose", scope: .global, displayPhoneticHint: "sahn-ho-ZAY"),
            PronunciationEntry(term: "New York", scope: .global, displayPhoneticHint: "nyoo-YORK"),
            PronunciationEntry(term: "東京", localeIdentifier: "ja-JP", scope: .global, displayPhoneticHint: "TOH-kyoh")
        ])

        let raw = """
        # Kubernetes Heading

        [Kubernetes stage cue] Welcome to **Kubernetes'** cluster in San Jose using C# and C++. Visit New. York later.
        """
        let prompt = PromptScript(raw)
        let hints = dict.phoneticHints(for: prompt, scriptID: scriptID, localeIdentifier: "en-US")

        let matchedTermsAndHints: [(String, String)] = prompt.words.compactMap { word in
            guard let hint = hints[word.id] else { return nil }
            return (word.text, hint)
        }

        // Heading & bracket cue MUST NOT receive phonetic hints
        XCTAssertEqual(matchedTermsAndHints.filter { $0.1 == "koo-ber-NET-eez" }.count, 1)
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0.contains("Kubernetes") && $0.1 == "koo-ber-NET-eez" })
        // Project override beats global entry
        XCTAssertFalse(matchedTermsAndHints.contains { $0.1 == "GLOBAL-kube" })
        // Multi-word term attaches cleanly to first word
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "San" && $0.1 == "sahn-ho-ZAY" })
        // Symbol-bearing terms C# and C++ match verbatim
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "C#" && $0.1 == "see-SHARP" })
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0.hasPrefix("C++") && $0.1 == "see-plus-PLUS" })
        // Cross-sentence "New. York" MUST NOT match "New York"
        XCTAssertFalse(matchedTermsAndHints.contains { $0.1 == "nyoo-YORK" })

        // CJK matching on ja-JP locale
        let jaPrompt = PromptScript("明日は東京に行きます")
        let jaHints = dict.phoneticHints(for: jaPrompt, scriptID: nil, localeIdentifier: "ja-JP")
        XCTAssertTrue(jaHints.values.contains("TOH-kyoh"))
    }

    @MainActor
    func testWordFlowLayoutRubyPrefixCountsCacheInvalidationAndCharOffsetInvariance() throws {
        let prompt = PromptScript("Welcome back to Kubernetes and PostgreSQL inside Dante studio.")
        let words = prompt.words.map(\.text)
        let font = NSFont.systemFont(ofSize: 28, weight: .semibold)
        let kubeID = try XCTUnwrap(prompt.words.first { $0.text == "Kubernetes" }?.id)
        let pgID = try XCTUnwrap(prompt.words.first { $0.text == "PostgreSQL" }?.id)

        let baselineLayout = WordFlowLayout(
            words: words,
            highlightedCharCount: 0,
            font: font,
            lineSpacingOverride: 0,
            containerWidth: 360,
            promptScript: prompt,
            contentRevision: 42,
            phoneticHints: [:],
            phoneticHintsRevision: 0
        ).cachedLayout()

        let hintedLayout = WordFlowLayout(
            words: words,
            highlightedCharCount: 0,
            font: font,
            lineSpacingOverride: 0,
            containerWidth: 360,
            promptScript: prompt,
            contentRevision: 42,
            phoneticHints: [kubeID: "koo-ber-NET-eez", pgID: "POST-gres-Q-L"],
            phoneticHintsRevision: 1
        ).cachedLayout()

        // Same contentRevision=42 MUST invalidate cache when hints/revision change
        XCTAssertEqual(baselineLayout.rubyPrefixCounts.last, 0)
        XCTAssertGreaterThan(hintedLayout.rubyPrefixCounts.last ?? 0, 0)
        XCTAssertEqual(hintedLayout.reservedHintWidths.count, 2)

        // Updating hint text under SAME contentRevision=42 & same hint count with bumped revision refreshes widths
        let updatedHintedLayout = WordFlowLayout(
            words: words,
            highlightedCharCount: 0,
            font: font,
            lineSpacingOverride: 0,
            containerWidth: 360,
            promptScript: prompt,
            contentRevision: 42,
            phoneticHints: [kubeID: "KUBE", pgID: "PG"],
            phoneticHintsRevision: 2
        ).cachedLayout()
        XCTAssertLessThan(
            updatedHintedLayout.reservedHintWidths[kubeID] ?? .greatestFiniteMagnitude,
            hintedLayout.reservedHintWidths[kubeID] ?? 0
        )

        // WordItem character offsets MUST be 100% invariant with vs without phonetic hints
        XCTAssertEqual(
            baselineLayout.items.map(\.charOffset),
            hintedLayout.items.map(\.charOffset)
        )
    }

    // MARK: - AC3: PromptMatcher Speech Aliases & SpeechRecognizer Integration

    func testPromptMatcherAliasesSingleShortMultiWordPossessiveRetakeFarJumpAndReset() {
        let raw = """
        Today we deploy k8s and Kubernetes's clusters with PostgreSQL, API, and San Jose edge nodes. \
        After testing SQL queries we verify final latency.
        """
        let script = PromptScript(raw)
        let aliases: [String: [String]] = [
            "k8s": ["kates"],
            "Kubernetes": ["kuber net ease"],
            "PostgreSQL": ["postgres"],
            "API": ["a p i"],
            "San Jose": ["sanhosay"],
            "SQL": ["sequel"],
            "UnusedTerm": ["never spoken"]
        ]

        var matcher = PromptMatcher(source: script, speechAliases: aliases)
        let spoken = "today we deploy kates and kuber net ease clusters with postgres a p i and sanhosay edge nodes "
            + "after testing sequel queries we verify final latency"
        let reached = speak(spoken, into: &matcher)
        XCTAssertGreaterThanOrEqual(reached, script.characterCount - 2)

        // Smart Retake back to aliased phrase
        let retakePos = speak("deploy kates and kuber net ease clusters", into: &matcher, after: spoken)
        XCTAssertLessThan(retakePos, reached)
        XCTAssertGreaterThan(retakePos, 10)

        // Far Jump forward past aliased tokens
        let jumpPos = speak("after testing sequel queries we verify final latency", into: &matcher, after: spoken + " deploy kates and kuber net ease clusters")
        XCTAssertGreaterThanOrEqual(jumpPos, script.characterCount - 2)

        // reset(source:) preserves configured speechAliases
        matcher.reset(source: script)
        XCTAssertEqual(matcher.recognizedCharacterCount, 0)
        let afterReset = speak("today we deploy kates and kuber net ease clusters", into: &matcher)
        let clustersEnd = script.text.range(of: "clusters").map {
            script.text.distance(from: script.text.startIndex, to: $0.upperBound)
        } ?? 0
        XCTAssertGreaterThanOrEqual(afterReset, clustersEnd)
    }

    func testPromptMatcherLiteralCollisionGuardAndScriptAbsenceNonInterference() {
        // Script literally contains "sequel" AND "SQL" — speaking "the sequel" must match literal "sequel"
        let script = PromptScript("Watch the sequel before writing SQL queries.")
        var matcher = PromptMatcher(source: script, speechAliases: ["SQL": ["sequel"]])
        let afterLiteral = speak("watch the sequel", into: &matcher)
        let beforeWriting = script.text.range(of: "before").map {
            script.text.distance(from: script.text.startIndex, to: $0.lowerBound)
        } ?? 0
        XCTAssertGreaterThan(afterLiteral, 8)
        XCTAssertLessThanOrEqual(afterLiteral, beforeWriting + 1)

        // Alias whose target term is NOT in the script must never disrupt ordinary matching
        let plain = PromptScript("Hello world from our studio.")
        var plainMatcher = PromptMatcher(source: plain, speechAliases: ["Kubernetes": ["hello", "world"]])
        XCTAssertEqual(speak("hello world from our studio", into: &plainMatcher), plain.characterCount)
    }

    @MainActor
    func testSpeechRecognizerPreservesAliasesAcrossUpdateTextAndPrioritizesContextualStrings() {
        let recognizer = SpeechRecognizer()
        let aliases = ["Kubernetes": ["kuber net ease"], "k8s": ["kates"]]
        let contextual = ["Kubernetes", "kuber net ease", "k8s"]

        recognizer.updateText(
            "Welcome to Kubernetes and k8s deployment automation today.",
            preservingCharCount: 0,
            speechAliases: aliases,
            contextualTerms: contextual
        )
        XCTAssertEqual(recognizer.activeSpeechAliases, aliases)
        XCTAssertEqual(recognizer.activeContextualTerms, contextual)

        let strings = recognizer.upcomingContextualStrings(limit: 50)
        XCTAssertEqual(Array(strings.prefix(3)), contextual)
        XCTAssertLessThanOrEqual(strings.count, 50)

        // Subsequent updateText with nil preserves active aliases & contextual terms
        recognizer.updateText(
            "Updated script with Kubernetes automation.",
            preservingCharCount: 5
        )
        XCTAssertEqual(recognizer.activeSpeechAliases, aliases)
        XCTAssertEqual(recognizer.activeContextualTerms, contextual)

        // forceStop clears session-scoped aliases and contextual terms
        recognizer.forceStop()
        XCTAssertTrue(recognizer.activeSpeechAliases.isEmpty)
        XCTAssertTrue(recognizer.activeContextualTerms.isEmpty)
    }
}

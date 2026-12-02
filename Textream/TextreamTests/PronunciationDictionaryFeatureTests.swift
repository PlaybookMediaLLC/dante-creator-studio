//
//  PronunciationDictionaryFeatureTests.swift
//  TextreamTests
//
//  End-to-end unit tests for Issue #39 (Custom Pronunciation & Phonetic Dictionary):
//  - AC1: CRUD, edit-in-place UUID preservation, duplicate-key tombstone convergence,
//         sanitization (incl. Zalgo & Mandarin lists), lossy persistence + quarantine,
//         dirty-only CloudKit sync, revived-tombstone protection, concurrent push edits,
//         partial push failures, pull-only APNs, and account-change queue reset.
//  - AC2: O(W+D) phonetic hint matching (CJK, C#/C++, multi-word, multi-bucket fallback,
//         possessive, cues/headings, cross-sentence/paragraph guards, project overrides),
//         TTS segmentLexiconHash invariance, and macOS WordFlowLayout cache invalidation,
//         rubyPrefixCounts, clamped widths, and charOffset invariance.
//  - AC3: PromptMatcher speech alias equivalence (1->1, short <4-char, 1->2, 1->3+,
//         multi-token script, possessives on base+possessive & 2-word terms, shared-alias
//         no-bleed isolation, incremental partials without startsOver, real Smart Retake
//         events, Far Jump, literal collision guard, reset) and SpeechRecognizer alias
//         preservation & script-scoped prioritized contextualStrings.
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
            displayPhoneticHint: "koo-ber-NET-eez",
            asrRecognitionAliases: ["kuber net ease"],
            synthesisSpokenAlias: "koo-ber-NET-eez",
            mandarinPinyin: ["ku4", "bo2", "ni2", "si1"],
            mandarinBopomofo: ["ㄎㄨˋ", "ㄅㄛˊ"],
            localeIdentifier: "en-US",
            scope: .project(scriptID),
            updatedAt: t0
        )
        let colliding = PronunciationEntry(
            term: "k8s",
            displayPhoneticHint: "KATES",
            asrRecognitionAliases: ["kates"],
            localeIdentifier: "en-US",
            scope: .personal,
            updatedAt: t0
        )

        var deviceA = PronunciationDictionary(entries: [original, colliding])
        let deviceB = deviceA

        // Rename `original` in place to collide with `colliding`'s `(term, scope, locale)`
        let edited = PronunciationEntry(
            id: original.id,
            term: "k8s",
            displayPhoneticHint: "KAY-eights",
            asrRecognitionAliases: ["k eights", "kates"],
            synthesisSpokenAlias: "koo-ber-NET-eez",
            mandarinPinyin: original.mandarinPinyin,
            mandarinBopomofo: original.mandarinBopomofo,
            localeIdentifier: "en-US",
            scope: .personal,
            updatedAt: t0
        )
        deviceA.upsert(edited, replacingID: original.id, now: t0.addingTimeInterval(5))

        // UUID, Mandarin fields, and updated scope preserved on the edited record
        let active = deviceA.activeEntries
        XCTAssertEqual(active.count, 1)
        XCTAssertEqual(active[0].id, original.id)
        XCTAssertEqual(active[0].term, "k8s")
        XCTAssertEqual(active[0].scope, .personal)
        XCTAssertEqual(active[0].displayPhoneticHint, "KAY-eights")
        XCTAssertEqual(active[0].mandarinPinyin, ["ku4", "bo2", "ni2", "si1"])
        XCTAssertEqual(active[0].mandarinBopomofo, ["ㄎㄨˋ", "ㄅㄛˊ"])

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

    func testSanitizationStripsControlBidiNewlinesZalgoAndCapsLengths() {
        let zalgo = "a" + String(repeating: "\u{0301}", count: 500) + "b"
        let noisy = PronunciationEntry(
            term: "  Ku\u{202E}ber\n\tnetes\u{0007}  ",
            displayPhoneticHint: "koo\r\nber-\u{202E}NET-eez " + String(repeating: "x", count: 120),
            asrRecognitionAliases: [
                "  kuber\nnet\u{200F}ease ",
                "",
                "   ",
                "kuber net ease", // duplicate after normalization
                zalgo,
                String(repeating: "a", count: 200)
            ] + (0..<25).map { "alias-\($0)" },
            mandarinPinyin: ["ni3\u{202E}\n\u{001E}", "hao3"] + (0..<40).map { "s\($0)" },
            mandarinBopomofo: ["ㄋㄧˇ\u{0007}\r\n"],
            localeIdentifier: "en_US\n"
        )
        let clean = noisy.sanitized()
        XCTAssertFalse(clean.term.contains("\n"))
        XCTAssertFalse(clean.term.contains("\u{202E}"))
        XCTAssertFalse(clean.term.contains("\u{0007}"))
        XCTAssertEqual(clean.term, "Kuber netes")
        XCTAssertLessThanOrEqual(clean.displayPhoneticHint?.count ?? 0, PronunciationEntryLimits.maxDisplayPhoneticHintLength)
        XCTAssertFalse(clean.displayPhoneticHint?.contains("\r") ?? false)
        XCTAssertFalse(clean.displayPhoneticHint?.contains("\u{202E}") ?? false)
        XCTAssertLessThanOrEqual(clean.asrRecognitionAliases.count, PronunciationEntryLimits.maxAliasesPerEntry)
        XCTAssertTrue(clean.asrRecognitionAliases.allSatisfy { $0.count <= PronunciationEntryLimits.maxAliasLength })
        XCTAssertTrue(clean.asrRecognitionAliases.allSatisfy { $0.unicodeScalars.count <= PronunciationEntryLimits.maxAliasLength * 4 })
        XCTAssertEqual(clean.mandarinPinyin?.count, PronunciationEntryLimits.maxSyllablesPerField)
        XCTAssertEqual(clean.mandarinPinyin?.first, "ni3")
        XCTAssertEqual(clean.mandarinBopomofo, ["ㄋㄧˇ"])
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
            displayPhoneticHint: "POST-gres-Q-L",
            asrRecognitionAliases: ["postgres", "post gres"]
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
    func testSyncCoordinatorDirtyOnlyPushConcurrentEditsRevivedTombstonePullOnlyAndAccountChange() async {
        let now = Date()
        let existingRemote = PronunciationEntry(
            term: "Dante",
            displayPhoneticHint: "DAHN-tay",
            asrRecognitionAliases: ["donte"],
            updatedAt: now.addingTimeInterval(-60)
        )
        let transport = InMemoryPronunciationSyncTransport(initialEntries: [existingRemote], available: true)
        let coordinator = PronunciationSyncCoordinator(transport: transport)

        // 1. Clean sync with identical local & remote -> ZERO pushes (dirty-only)
        var local = PronunciationDictionary(entries: [existingRemote])
        let first = await coordinator.synchronizeWithOutcome(snapshotProvider: { local }, enabled: true)
        XCTAssertTrue(first.didSucceed)
        XCTAssertFalse(first.hasUnpushedLocalEdits)
        XCTAssertEqual(transport.pushCallCount, 0)

        // 2. Local edit added DURING network fetch await MUST be preserved and pushed
        let concurrentFetchEntry = PronunciationEntry(
            term: "Nginx",
            displayPhoneticHint: "EN-jin-ex",
            asrRecognitionAliases: ["engine x"],
            updatedAt: now
        )
        transport.onBeforeFetch = { @MainActor in
            local.upsert(concurrentFetchEntry, now: now)
        }
        let second = await coordinator.synchronizeWithOutcome(snapshotProvider: { local }, enabled: true)
        transport.onBeforeFetch = nil
        XCTAssertTrue(second.didSucceed)
        XCTAssertEqual(transport.pushCallCount, 1)
        XCTAssertEqual(transport.lastPushedEntries.map(\.term), ["Nginx"])
        XCTAssertEqual(second.dictionary.activeEntries.count, 2)

        // 3. Local edit added DURING push await MUST set hasUnpushedLocalEdits == true for follow-up pass
        var localForPush = second.dictionary
        let triggerEntry = PronunciationEntry(term: "Redis", displayPhoneticHint: "RED-iss", updatedAt: now.addingTimeInterval(2))
        localForPush.upsert(triggerEntry, now: now.addingTimeInterval(2))
        let midPushEntry = PronunciationEntry(term: "Kafka", displayPhoneticHint: "KAHF-kuh", updatedAt: now.addingTimeInterval(4))
        transport.onBeforePush = { @MainActor in
            localForPush.upsert(midPushEntry, now: now.addingTimeInterval(4))
        }
        let third = await coordinator.synchronizeWithOutcome(snapshotProvider: { localForPush }, enabled: true)
        transport.onBeforePush = nil
        XCTAssertTrue(third.didSucceed)
        XCTAssertTrue(third.hasUnpushedLocalEdits)
        XCTAssertTrue(third.dictionary.activeEntries.contains { $0.term == "Kafka" })

        // 4. Push failure preserves fetched remote entries and reports didSucceed == false
        let remoteBeforeFail = PronunciationEntry(term: "GraphQL", displayPhoneticHint: "graph-Q-L", updatedAt: now.addingTimeInterval(5))
        transport.seedRemote([remoteBeforeFail])
        transport.shouldFailNextPush = true
        let failedOutcome = await coordinator.synchronizeWithOutcome(snapshotProvider: { third.dictionary }, enabled: true)
        XCTAssertFalse(failedOutcome.didSucceed)
        XCTAssertTrue(failedOutcome.dictionary.activeEntries.contains { $0.term == "GraphQL" })

        // 5. Revived >30d tombstone MUST NOT be hard-deleted from CloudKit, while unrevived >30d tombstone IS pruned
        let oldDate = now.addingTimeInterval(-35 * 86_400)
        let revivedID = UUID()
        let deadID = UUID()
        let remoteRevivedTombstone = PronunciationEntry(
            id: revivedID,
            term: "Docker",
            displayPhoneticHint: "DOK-er",
            updatedAt: oldDate,
            deletedAt: oldDate
        )
        let remoteDeadTombstone = PronunciationEntry(
            id: deadID,
            term: "ObsoleteTool",
            displayPhoneticHint: "OB-so-leet",
            updatedAt: oldDate,
            deletedAt: oldDate
        )
        transport.seedRemote([remoteRevivedTombstone, remoteDeadTombstone])
        var revivedLocal = failedOutcome.dictionary
        revivedLocal.entries.append(remoteRevivedTombstone)
        revivedLocal.upsert(
            PronunciationEntry(term: "Docker", displayPhoneticHint: "DOK-er-live"),
            now: now.addingTimeInterval(10)
        )
        let reviveOutcome = await coordinator.synchronizeWithOutcome(snapshotProvider: { revivedLocal }, enabled: true)
        XCTAssertTrue(reviveOutcome.didSucceed)
        XCTAssertFalse(transport.expiredDeletedIDs.contains(revivedID))
        XCTAssertTrue(transport.expiredDeletedIDs.contains(deadID))
        XCTAssertTrue(transport.storedEntries().contains { $0.id == revivedID && !$0.isDeleted })

        // 6. Pull-only APNs fetch brings remote entry WITHOUT pushing back
        let remoteOnly = PronunciationEntry(
            term: "SQLite",
            displayPhoneticHint: "SEE-kwul-lite",
            asrRecognitionAliases: ["sequel light"],
            updatedAt: now.addingTimeInterval(20)
        )
        transport.seedRemote([remoteOnly])
        let pushCountBeforePull = transport.pushCallCount
        let pullOutcome = await coordinator.pullRemoteChanges(snapshotProvider: { reviveOutcome.dictionary }, enabled: true)
        XCTAssertEqual(pullOutcome.result, .newData)
        XCTAssertEqual(transport.pushCallCount, pushCountBeforePull)
        XCTAssertTrue(pullOutcome.dictionary.activeEntries.contains { $0.term == "SQLite" })

        // 7. Account change resets cached transport state AND queuedPullOnly so subsequent APNs pull never pushes
        await coordinator.handleAccountChanged()
        XCTAssertEqual(transport.accountResetCount, 1)
        let pushesBeforePostAccountPull = transport.pushCallCount
        let postAccountPull = await coordinator.pullRemoteChanges(snapshotProvider: { pullOutcome.dictionary }, enabled: true)
        XCTAssertEqual(postAccountPull.result, .noData)
        XCTAssertEqual(transport.pushCallCount, pushesBeforePostAccountPull)
    }

    @MainActor
    func testScriptLibraryStorePronunciationPersistenceSyncAndPullOnlyNotification() async throws {
        let previousICloud = NotchSettings.shared.iCloudSyncEnabled
        NotchSettings.shared.iCloudSyncEnabled = true
        defer { NotchSettings.shared.iCloudSyncEnabled = previousICloud }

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
            displayPhoneticHint: "PIE-torch",
            asrRecognitionAliases: ["pie torch"]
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
            displayPhoneticHint: "SOO-puh-base",
            asrRecognitionAliases: ["super base"]
        )
        pronTransport.seedRemote([remoteEntry])
        let pushesBefore = pronTransport.pushCallCount
        let pullResult = await store.handleRemoteCloudKitNotification()
        XCTAssertEqual(pullResult, .newData)
        XCTAssertEqual(pronTransport.pushCallCount, pushesBefore)
        XCTAssertTrue(store.pronunciationDictionary.activeEntries.contains { $0.term == "Supabase" })
    }

    // MARK: - AC2: Phonetic Hint Matching, Privacy Scoping, Hash Invariance & macOS WordFlowLayout

    func testPhoneticHintsMatchSingleMultiWordMultiBucketPossessiveCJKAndSymbolTerms() {
        let scriptID = UUID()
        let dict = PronunciationDictionary(entries: [
            PronunciationEntry(term: "Kubernetes", displayPhoneticHint: "GLOBAL-kube", scope: .personal),
            PronunciationEntry(term: "Kubernetes", displayPhoneticHint: "koo-ber-NET-eez", scope: .project(scriptID)),
            PronunciationEntry(term: "C#", displayPhoneticHint: "see-SHARP", scope: .personal),
            PronunciationEntry(term: "C++", displayPhoneticHint: "see-plus-PLUS", scope: .personal),
            PronunciationEntry(term: "San Jose", displayPhoneticHint: "sahn-ho-ZAY", scope: .personal),
            PronunciationEntry(term: "New York", displayPhoneticHint: "nyoo-YORK", scope: .personal),
            PronunciationEntry(term: "Apple's Keynote", displayPhoneticHint: "KEY-note", scope: .personal),
            PronunciationEntry(term: "Apple", displayPhoneticHint: "AP-uhl", scope: .personal),
            PronunciationEntry(term: "Mr. Beast", displayPhoneticHint: "MR-beest", scope: .personal),
            PronunciationEntry(term: "(Beta) First", displayPhoneticHint: "BAY-tuh-first", scope: .personal),
            PronunciationEntry(term: "Beta Second", displayPhoneticHint: "BAY-tuh-second", scope: .personal),
            PronunciationEntry(term: "PrivateSecretName", displayPhoneticHint: "PRI-vit", asrRecognitionAliases: ["private alias"], scope: .personal),
            PronunciationEntry(term: "東京", displayPhoneticHint: "TOH-kyoh", localeIdentifier: "ja-JP", scope: .personal),
            PronunciationEntry(term: "インターナショナル", displayPhoneticHint: "in-taa-na-sho-na-ru", localeIdentifier: "ja-JP", scope: .personal)
        ])

        let raw = """
        # Kubernetes Heading

        [Kubernetes stage cue] Welcome to **Kubernetes'** cluster in San Jose using C# and C++. Visit New. York with Apple's iPhone, Mr. Beast, and (Beta) Second.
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
        // Project override beats personal entry
        XCTAssertFalse(matchedTermsAndHints.contains { $0.1 == "GLOBAL-kube" })
        // Multi-word term attaches cleanly to first word
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "San" && $0.1 == "sahn-ho-ZAY" })
        // Symbol-bearing terms C# and C++ match verbatim
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "C#" && $0.1 == "see-SHARP" })
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0.hasPrefix("C++") && $0.1 == "see-plus-PLUS" })
        // Cross-sentence "New. York" MUST NOT match "New York"
        XCTAssertFalse(matchedTermsAndHints.contains { $0.1 == "nyoo-YORK" })
        // Multi-word abbreviation with explicit internal period matches ("Mr. Beast")
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "Mr." && $0.1 == "MR-beest" })
        // Multi-bucket fallback: "Apple's Keynote" must NOT shadow "Apple" on "Apple's iPhone",
        // and "(Beta) First" must NOT shadow "Beta Second" on "(Beta) Second".
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "Apple's" && $0.1 == "AP-uhl" })
        XCTAssertTrue(matchedTermsAndHints.contains { $0.0 == "(Beta)" && $0.1 == "BAY-tuh-second" })

        // Privacy scoping: contextualStrings MUST NOT leak absent personal entries
        let contextual = dict.contextualStrings(for: prompt, scriptID: scriptID, localeIdentifier: "en-US", limit: 50)
        XCTAssertTrue(contextual.contains("Kubernetes"))
        XCTAssertFalse(contextual.contains("PrivateSecretName"))
        XCTAssertFalse(contextual.contains("private alias"))

        // CJK matching on ja-JP locale (including 9-char katakana and containsWholeTerm parity)
        let jaPrompt = PromptScript("明日は東京のインターナショナル会議に行きます")
        let jaHints = dict.phoneticHints(for: jaPrompt, scriptID: nil, localeIdentifier: "ja-JP")
        XCTAssertTrue(jaHints.values.contains("TOH-kyoh"))
        XCTAssertTrue(jaHints.values.contains("in-taa-na-sho-na-ru"))
        XCTAssertTrue(PronunciationDictionary.containsWholeTerm("東京", in: "明日は東京に行きます"))
    }

    func testSegmentLexiconHashInvariantToPhoneticHintAndASRAliasEdits() {
        let base = PronunciationDictionary(entries: [
            PronunciationEntry(
                term: "Dante",
                displayPhoneticHint: "DAHN-tay",
                asrRecognitionAliases: ["donte"],
                synthesisSpokenAlias: "Dahn tay"
            )
        ])
        let editedHintAndAlias = PronunciationDictionary(entries: [
            PronunciationEntry(
                term: "Dante",
                displayPhoneticHint: "DAHN-teh-NEW",
                asrRecognitionAliases: ["donte", "danti", "don tay"],
                synthesisSpokenAlias: "Dahn tay"
            )
        ])
        let hashBefore = base.segmentLexiconHash(for: "Welcome to Dante studio.", scriptID: nil, localeIdentifier: "en-US")
        let hashAfter = editedHintAndAlias.segmentLexiconHash(for: "Welcome to Dante studio.", scriptID: nil, localeIdentifier: "en-US")
        XCTAssertEqual(hashBefore, hashAfter)
    }

    @MainActor
    func testWordFlowLayoutRubyPrefixCountsCacheInvalidationWidthClampingAndCharOffsetInvariance() throws {
        let prompt = PromptScript("Welcome back to k8s and SQL inside Dante studio.")
        let words = prompt.words.map(\.text)
        let font = NSFont.systemFont(ofSize: 28, weight: .semibold)
        let k8sID = try XCTUnwrap(prompt.words.first { $0.text == "k8s" }?.id)
        let sqlID = try XCTUnwrap(prompt.words.first { $0.text == "SQL" }?.id)
        let containerWidth: CGFloat = 300

        let baselineLayout = WordFlowLayout(
            words: words,
            highlightedCharCount: 0,
            font: font,
            lineSpacingOverride: 0,
            containerWidth: containerWidth,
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
            containerWidth: containerWidth,
            promptScript: prompt,
            contentRevision: 42,
            phoneticHints: [k8sID: "koo-ber-NET-eez-long", sqlID: "ess-kyoo-EL-query"],
            phoneticHintsRevision: 1
        ).cachedLayout()

        // Same contentRevision=42 MUST invalidate cache when hints/revision change
        XCTAssertTrue(baselineLayout.rubyPrefixCounts.isEmpty)
        XCTAssertGreaterThan(hintedLayout.rubyPrefixCounts.last ?? 0, 0)
        XCTAssertEqual(hintedLayout.reservedHintWidths.count, 2)
        XCTAssertTrue(hintedLayout.reservedHintWidths.values.allSatisfy { $0 <= containerWidth })

        // Updating hint text under SAME contentRevision=42 & same hint count with bumped revision refreshes widths
        let updatedHintedLayout = WordFlowLayout(
            words: words,
            highlightedCharCount: 0,
            font: font,
            lineSpacingOverride: 0,
            containerWidth: containerWidth,
            promptScript: prompt,
            contentRevision: 42,
            phoneticHints: [k8sID: "KATES", sqlID: "SEQ"],
            phoneticHintsRevision: 2
        ).cachedLayout()
        XCTAssertLessThan(
            updatedHintedLayout.reservedHintWidths[k8sID] ?? 0,
            hintedLayout.reservedHintWidths[k8sID] ?? 0
        )

        // WordItem character offsets MUST be 100% invariant with vs without phonetic hints
        XCTAssertEqual(
            baselineLayout.items.map(\.charOffset),
            hintedLayout.items.map(\.charOffset)
        )
    }

    // MARK: - AC3: PromptMatcher Speech Aliases & SpeechRecognizer Integration

    func testPromptMatcherAliasesSingleShortMultiWordPossessiveOneToThreePlusSmartRetakeFarJumpAndReset() {
        let raw = """
        Today we deploy k8s and Kubernetes's clusters with PostgreSQL, API and API's gateway, plus San Jose's edge nodes in New York City. \
        After testing SQL queries we verify final latency.
        """
        let script = PromptScript(raw)
        let aliases: [String: [String]] = [
            "k8s": ["kates"],
            "Kubernetes": ["kuber net ease"],
            "PostgreSQL": ["postgres"],
            "API": ["a p i"],
            "San Jose": ["sanhosay"],
            "New York City": ["nyc"],
            "SQL": ["sequel"],
            "UnusedTerm": ["never spoken"]
        ]

        var matcher = PromptMatcher(source: script, smartRetakeEnabled: true, speechAliases: aliases)
        let spoken = "today we deploy kates and kuber net ease clusters with postgres a p i and a p i gateway plus sanhosay edge nodes in nyc "
            + "after testing sequel queries we verify final latency"
        let reached = speak(spoken, into: &matcher)
        XCTAssertGreaterThanOrEqual(reached, script.characterCount - 2)

        // Real Smart Retake event back to aliased phrase
        var sawRetakeEvent = false
        var retakeTranscript = spoken
        for word in ["today", "we", "deploy", "kates", "and", "kuber", "net", "ease", "clusters"] {
            retakeTranscript += " \(word)"
            let event = matcher.matchWithEvent(transcript: retakeTranscript)
            if event.isRetake {
                sawRetakeEvent = true
            }
        }
        XCTAssertTrue(sawRetakeEvent)
        XCTAssertLessThan(matcher.recognizedCharacterCount, reached)

        // Far Jump forward past aliased tokens
        let jumpPos = speak(
            "after testing sequel queries we verify final latency",
            into: &matcher,
            after: retakeTranscript
        )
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

    func testPromptMatcherLiteralCollisionGuardSharedAliasNoBleedAndScriptAbsenceNonInterference() {
        // Script literally contains "sequel" AND "SQL" — speaking "the sequel" must match literal "sequel"
        let script = PromptScript("Watch the sequel before writing SQL queries.")
        var matcher = PromptMatcher(source: script, speechAliases: ["SQL": ["sequel"]])
        let afterLiteral = speak("watch the sequel", into: &matcher)
        let beforeWriting = script.text.range(of: "before").map {
            script.text.distance(from: script.text.startIndex, to: $0.lowerBound)
        } ?? 0
        XCTAssertGreaterThan(afterLiteral, 8)
        XCTAssertLessThanOrEqual(afterLiteral, beforeWriting + 1)

        // Shared multi-token alias between two active terms MUST NOT bleed literal "alpha" onto "beta"
        let sharedScript = PromptScript("Start with Alpha then speak Beta clearly.")
        var sharedMatcher = PromptMatcher(
            source: sharedScript,
            speechAliases: ["Alpha": ["al pha"], "Beta": ["al pha"]]
        )
        let afterAlpha = speak("start with alpha", into: &sharedMatcher)
        let betaStart = sharedScript.text.range(of: "Beta").map {
            sharedScript.text.distance(from: sharedScript.text.startIndex, to: $0.lowerBound)
        } ?? 0
        XCTAssertLessThan(afterAlpha, betaStart)
        let afterShared = speak("then speak al pha clearly", into: &sharedMatcher, after: "start with alpha")
        XCTAssertGreaterThanOrEqual(afterShared, sharedScript.characterCount - 1)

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

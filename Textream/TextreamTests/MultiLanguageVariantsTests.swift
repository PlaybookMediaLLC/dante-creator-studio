//
//  MultiLanguageVariantsTests.swift
//  TextreamTests
//
//  Comprehensive macOS XCTest suite for Issue #43:
//  - AC-1: Linked multi-language script variants, BCP-47 normalization, structural badge disambiguation,
//          grouped project-card partitioning, O(N) scaling, and CRUD/deletion invariants.
//  - AC-2: Automatic per-variant speech locale on session launch (SpeechRecognizer, DictationManager,
//          NotchOverlayController, TextreamService) without mutating global NotchSettings.speechLocale,
//          plus strict external-file, ad-hoc, dante://, and Director Mode isolation.
//  - AC-3: Full backward compatibility with legacy JSON, pre-upgrade SyncedScriptFingerprint parity,
//          direct CKRecord round-trip/legacy/unlink tests, two-device sync, and LAN validator bounds.
//

import CloudKit
import CryptoKit
import Foundation
import XCTest
@testable import Textream

final class MultiLanguageVariantsTests: XCTestCase {

    // MARK: - AC-1: BCP-47 Normalization, Security & Structural Badges

    func testBCP47NormalizationRejectsUnsafeInputAndCanonicalizesCasing() {
        XCTAssertEqual(ScriptLanguageVariants.normalizeLocaleIdentifier("en_us"), "en-US")
        XCTAssertEqual(ScriptLanguageVariants.normalizeLocaleIdentifier("  es_MX \n"), "es-MX")
        XCTAssertEqual(ScriptLanguageVariants.normalizeLocaleIdentifier("zh_hans_cn"), "zh-Hans-CN")
        XCTAssertEqual(ScriptLanguageVariants.normalizeLocaleIdentifier("es_419"), "es-419")
        XCTAssertEqual(ScriptLanguageVariants.normalizeLocaleIdentifier("est-EE"), "est-EE")

        // Security: reject Bidi overrides, C0/C1 controls, newlines, HTML/XML, empty/leading/trailing separators, >64 bytes
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("en-US\u{202E}evil"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("en-US\nLanguage: fr"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("en-US\u{2028}inject"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("<script>"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("-en-US"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("en--US"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("en-US-"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("123-US"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("e"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier("english-US"))
        XCTAssertNil(ScriptLanguageVariants.normalizeLocaleIdentifier(String(repeating: "a", count: 65)))

        // Canonical deduplication equivalence for Chinese script tags & 3-letter non-collision
        XCTAssertEqual(
            ScriptLanguageVariants.canonicalDeduplicationKey(for: "zh-CN"),
            ScriptLanguageVariants.canonicalDeduplicationKey(for: "zh-Hans-CN")
        )
        XCTAssertEqual(
            ScriptLanguageVariants.canonicalDeduplicationKey(for: "zh-TW"),
            ScriptLanguageVariants.canonicalDeduplicationKey(for: "zh-Hant-TW")
        )
        XCTAssertNotEqual(
            ScriptLanguageVariants.primaryLanguageCode("est-EE"),
            ScriptLanguageVariants.primaryLanguageCode("es-ES")
        )
    }

    func testSentinelGroupIDRejectionAndDeterministicGroupIDDerivation() {
        XCTAssertFalse(ScriptLanguageVariants.isValidGroupID(ScriptLanguageVariants.nilUUID))
        XCTAssertFalse(ScriptLanguageVariants.isValidGroupID(DanteScript.welcomeScriptID))
        XCTAssertNil(ScriptLanguageVariants.validatedGroupID(ScriptLanguageVariants.nilUUID))
        XCTAssertNil(ScriptLanguageVariants.validatedGroupID(DanteScript.welcomeScriptID))

        let userScriptID = UUID()
        XCTAssertEqual(
            ScriptLanguageVariants.resolvedGroupID(forSourceID: userScriptID, existingGroupID: nil),
            userScriptID
        )

        // Welcome script must mint a fresh non-sentinel UUIDv4
        let welcomeGroup = ScriptLanguageVariants.resolvedGroupID(
            forSourceID: DanteScript.welcomeScriptID,
            existingGroupID: nil
        )
        XCTAssertTrue(ScriptLanguageVariants.isValidGroupID(welcomeGroup))
        XCTAssertNotEqual(welcomeGroup, DanteScript.welcomeScriptID)
    }

    func testStructuralBadgeDisambiguationForRegionalScriptAndOfflineDuplicates() {
        let base = Date(timeIntervalSince1970: 1_760_000_000)
        let groupID = UUID()

        // Distinct languages -> EN | ES | FR
        let en = DanteScript(title: "Launch", pages: ["Hi"], createdAt: base, localeIdentifier: "en-US", linkedVariantGroupID: groupID)
        let es = DanteScript(title: "Launch", pages: ["Hola"], createdAt: base.addingTimeInterval(1), localeIdentifier: "es-ES", linkedVariantGroupID: groupID)
        let fr = DanteScript(title: "Launch", pages: ["Bonjour"], createdAt: base.addingTimeInterval(2), localeIdentifier: "fr-FR", linkedVariantGroupID: groupID)
        let distinctBadges = ScriptLanguageVariants.badgeLabels(for: [fr, en, es])
        XCTAssertEqual(distinctBadges[en.id], "EN")
        XCTAssertEqual(distinctBadges[es.id], "ES")
        XCTAssertEqual(distinctBadges[fr.id], "FR")

        // Regional Spanish -> ES-ES | ES-MX | ES-419
        let esMX = DanteScript(title: "Launch", pages: ["Qué tal"], createdAt: base.addingTimeInterval(3), localeIdentifier: "es-MX", linkedVariantGroupID: groupID)
        let es419 = DanteScript(title: "Launch", pages: ["Hola latam"], createdAt: base.addingTimeInterval(4), localeIdentifier: "es-419", linkedVariantGroupID: groupID)
        let regionalBadges = ScriptLanguageVariants.badgeLabels(for: [es, esMX, es419])
        XCTAssertEqual(regionalBadges[es.id], "ES-ES")
        XCTAssertEqual(regionalBadges[esMX.id], "ES-MX")
        XCTAssertEqual(regionalBadges[es419.id], "ES-419")

        // Chinese scripts -> ZH-CN | ZH-TW and ZH-HANS | ZH-HANT
        let zhCN = DanteScript(title: "Launch", pages: ["你好"], createdAt: base, localeIdentifier: "zh-Hans-CN", linkedVariantGroupID: groupID)
        let zhTW = DanteScript(title: "Launch", pages: ["你好"], createdAt: base.addingTimeInterval(1), localeIdentifier: "zh-Hant-TW", linkedVariantGroupID: groupID)
        let zhBadges = ScriptLanguageVariants.badgeLabels(for: [zhCN, zhTW])
        XCTAssertEqual(zhBadges[zhCN.id], "ZH-CN")
        XCTAssertEqual(zhBadges[zhTW.id], "ZH-TW")

        let zhHans = DanteScript(title: "Launch", pages: ["你好"], createdAt: base, localeIdentifier: "zh-Hans", linkedVariantGroupID: groupID)
        let zhHant = DanteScript(title: "Launch", pages: ["你好"], createdAt: base.addingTimeInterval(1), localeIdentifier: "zh-Hant", linkedVariantGroupID: groupID)
        let zhScriptBadges = ScriptLanguageVariants.badgeLabels(for: [zhHans, zhHant])
        XCTAssertEqual(zhScriptBadges[zhHans.id], "ZH-HANS")
        XCTAssertEqual(zhScriptBadges[zhHant.id], "ZH-HANT")

        // Concurrent offline duplicates -> ES 1 | ES 2, all <= 8 ASCII chars
        let dupA = DanteScript(title: "Launch", pages: ["A"], createdAt: base, localeIdentifier: "es-ES", linkedVariantGroupID: groupID)
        let dupB = DanteScript(title: "Launch", pages: ["B"], createdAt: base.addingTimeInterval(5), localeIdentifier: "es-ES", linkedVariantGroupID: groupID)
        let dupBadges = ScriptLanguageVariants.badgeLabels(for: [dupA, dupB])
        XCTAssertEqual(dupBadges[dupA.id], "ES-ES 1")
        XCTAssertEqual(dupBadges[dupB.id], "ES-ES 2")
        for label in dupBadges.values {
            XCTAssertLessThanOrEqual(label.count, ScriptLanguageVariants.maxBadgeCharacters)
        }
    }

    // MARK: - AC-1: ScriptLibraryStore Variant CRUD, Grouping & Scaling

    @MainActor
    func testScriptLibraryStoreVariantCreationDedupUnlinkDeletionAndCopyInvariants() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-variants-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false
        )

        let folder = store.createFolder(name: "Global Campaign")
        let source = store.createScript(
            title: "Product Reveal",
            pages: ["# Hook\nWelcome creators!", "# CTA\nSubscribe today."],
            presetID: .youtubeStudio,
            targetWPM: 160,
            folderID: folder.id,
            tags: ["Launch", "Q4"],
            pageTitles: ["Hook", "CTA"]
        )
        let initialUpdatedAt = source.updatedAt

        // Pre-stamp dedup: requesting the same effective locale ("en-US") must NOT mutate source or allocate a groupID
        let sameOutcome = store.createLanguageVariant(from: source.id, localeIdentifier: "en_us", fallbackSourceLocale: "en-US")
        if case .existing(let matched) = sameOutcome {
            XCTAssertEqual(matched.id, source.id)
        } else {
            XCTFail("Expected .existing for matching source effective locale")
        }
        let untouchedSource = try XCTUnwrap(store.scripts.first(where: { $0.id == source.id }))
        XCTAssertNil(untouchedSource.linkedVariantGroupID)
        XCTAssertEqual(untouchedSource.updatedAt, initialUpdatedAt)

        // Create Spanish variant -> stamps deterministic groupID == source.id and source.localeIdentifier == "en-US"
        let esOutcome = store.createLanguageVariant(from: source.id, localeIdentifier: "es-ES", fallbackSourceLocale: "en-US")
        guard case .created(let esVariant, let stampedSourceLocale) = esOutcome else {
            return XCTFail("Expected .created for es-ES")
        }
        XCTAssertEqual(stampedSourceLocale, "en-US")
        XCTAssertEqual(esVariant.linkedVariantGroupID, source.id)
        XCTAssertEqual(esVariant.localeIdentifier, "es-ES")
        XCTAssertEqual(esVariant.title, "Product Reveal")
        XCTAssertEqual(esVariant.pages, source.pages)
        XCTAssertEqual(esVariant.pageTitles, ["Hook", "CTA"])
        XCTAssertEqual(esVariant.presetID, .youtubeStudio)
        XCTAssertEqual(esVariant.targetWPM, 160)
        XCTAssertEqual(esVariant.folderID, folder.id)
        XCTAssertEqual(esVariant.tags, ["Launch", "Q4"])
        XCTAssertNil(esVariant.speakerVoiceAssignments)
        XCTAssertEqual(store.selectedScriptID, esVariant.id)

        let stampedSource = try XCTUnwrap(store.scripts.first(where: { $0.id == source.id }))
        XCTAssertEqual(stampedSource.linkedVariantGroupID, source.id)
        XCTAssertEqual(stampedSource.localeIdentifier, "en-US")

        // Create French variant -> joins same group
        let frOutcome = store.createLanguageVariant(from: esVariant.id, localeIdentifier: "fr-FR", fallbackSourceLocale: "en-US")
        guard case .created(let frVariant, _) = frOutcome else {
            return XCTFail("Expected .created for fr-FR")
        }
        XCTAssertEqual(frVariant.linkedVariantGroupID, source.id)
        XCTAssertEqual(store.linkedVariants(for: frVariant).map(\.id), [source.id, esVariant.id, frVariant.id])

        // Re-adding Spanish deduplicates and selects existing ES variant
        let dedupOutcome = store.createLanguageVariant(from: frVariant.id, localeIdentifier: "es_ES", fallbackSourceLocale: "en-US")
        if case .existing(let existingES) = dedupOutcome {
            XCTAssertEqual(existingES.id, esVariant.id)
            XCTAssertEqual(store.selectedScriptID, esVariant.id)
        } else {
            XCTFail("Expected .existing on duplicate es-ES")
        }

        // setLocaleIdentifier prevents colliding with an existing sibling in the same group
        let conflictOutcome = store.setLocaleIdentifier("fr-FR", for: esVariant.id)
        if case .conflictingSibling(let conflict) = conflictOutcome {
            XCTAssertEqual(conflict.id, frVariant.id)
        } else {
            XCTFail("Expected .conflictingSibling when setting ES track to FR")
        }

        // Normal Duplicate preserves localeIdentifier but clears linkedVariantGroupID
        let independentCopy = try XCTUnwrap(store.duplicateScript(id: esVariant.id))
        XCTAssertEqual(independentCopy.localeIdentifier, "es-ES")
        XCTAssertNil(independentCopy.linkedVariantGroupID)

        // Unlink FR detaches only FR
        XCTAssertTrue(store.unlinkLanguageVariant(id: frVariant.id))
        XCTAssertNil(store.scripts.first(where: { $0.id == frVariant.id })?.linkedVariantGroupID)
        XCTAssertEqual(store.linkedVariants(for: esVariant).map(\.id), [source.id, esVariant.id])

        // Deleting active ES variant selects surviving sibling (EN) WITHOUT mutating EN's updatedAt
        store.selectScript(esVariant)
        let sourceUpdatedBeforeDelete = try XCTUnwrap(store.scripts.first(where: { $0.id == source.id })).updatedAt
        store.deleteScript(id: esVariant.id)
        XCTAssertEqual(store.selectedScriptID, source.id)
        XCTAssertEqual(store.scripts.first(where: { $0.id == source.id })?.updatedAt, sourceUpdatedBeforeDelete)
        // Tombstoned ES does not block re-creating es-ES later
        let recreated = store.createLanguageVariant(from: source.id, localeIdentifier: "es-ES", fallbackSourceLocale: "en-US")
        if case .created(let newES, _) = recreated {
            XCTAssertNotEqual(newES.id, esVariant.id)
        } else {
            XCTFail("Expected tombstone not to block re-creating es-ES")
        }
    }

    @MainActor
    func testDeletionGuardsForTwoVariantSoleProjectAndSingleScriptLibrary() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-del-guard-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false
        )
        // Starts with 1 Welcome script
        XCTAssertEqual(store.scripts.count, 1)
        let welcomeID = store.scripts[0].id
        // Deleting the last remaining script is a no-op
        store.deleteScript(id: welcomeID)
        XCTAssertEqual(store.scripts.count, 1)

        // Add 1 linked variant (total 2 scripts in a 2-variant group)
        guard case .created(let esWelcome, _) = store.createLanguageVariant(from: welcomeID, localeIdentifier: "es-ES") else {
            return XCTFail("Expected created variant on Welcome script")
        }
        XCTAssertEqual(store.scripts.count, 2)
        XCTAssertTrue(ScriptLanguageVariants.isValidGroupID(esWelcome.linkedVariantGroupID!))
        XCTAssertNotEqual(esWelcome.linkedVariantGroupID, DanteScript.welcomeScriptID)

        // Deleting 1 variant of a 2-variant sole project succeeds and selects surviving sibling
        store.deleteScript(id: esWelcome.id)
        XCTAssertEqual(store.scripts.count, 1)
        XCTAssertEqual(store.selectedScriptID, welcomeID)

        // Now deleting the final survivor is blocked
        store.deleteScript(id: welcomeID)
        XCTAssertEqual(store.scripts.count, 1)
    }

    func testGroupedSectionsMixedPinSearchRepresentativeTombstonesAnd500ScriptScaling() {
        let groupID = UUID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let enPinned = DanteScript(
            title: "Launch Video",
            pages: ["Hello creators"],
            isPinned: true,
            createdAt: now,
            updatedAt: now,
            localeIdentifier: "en-US",
            linkedVariantGroupID: groupID
        )
        let esUnpinned = DanteScript(
            title: "Launch Video",
            pages: ["Hola creadores desde Madrid"],
            isPinned: false,
            createdAt: now.addingTimeInterval(1),
            updatedAt: now.addingTimeInterval(20),
            localeIdentifier: "es-ES",
            linkedVariantGroupID: groupID
        )
        let frDeleted = DanteScript(
            title: "Launch Video",
            pages: ["Bonjour"],
            createdAt: now.addingTimeInterval(2),
            updatedAt: now.addingTimeInterval(25),
            deletedAt: now.addingTimeInterval(30),
            localeIdentifier: "fr-FR",
            linkedVariantGroupID: groupID
        )
        let orphanSingle = DanteScript(
            title: "Single Survivor",
            pages: ["Only one left"],
            createdAt: now.addingTimeInterval(3),
            updatedAt: now.addingTimeInterval(10),
            localeIdentifier: "de-DE",
            linkedVariantGroupID: UUID()
        )
        let active = ScriptLibraryPersistence.sorted([enPinned, esUnpinned, orphanSingle])
        let allWithTombstone = [enPinned, esUnpinned, frDeleted, orphanSingle]

        // Full library: mixed-pin group appears ONCE in pinned and ZERO times in unpinned; tombstone excluded
        let fullSections = ScriptLanguageVariants.groupedSections(
            matchedScripts: active,
            allActiveScripts: allWithTombstone,
            selectedScriptID: esUnpinned.id
        )
        XCTAssertEqual(fullSections.pinned.count, 1)
        XCTAssertEqual(fullSections.unpinned.count, 1)
        XCTAssertEqual(fullSections.pinned[0].id, .group(groupID))
        XCTAssertEqual(fullSections.pinned[0].representative.id, esUnpinned.id) // prefers selectedScriptID
        XCTAssertEqual(fullSections.pinned[0].variants.map(\.id), [enPinned.id, esUnpinned.id])
        XCTAssertFalse(fullSections.unpinned[0].isGrouped) // 1-member orphan renders standalone

        // Search query matching only Spanish text surfaces ES as representative while showing EN + ES badges
        let spanishMatch = ScriptLibraryPersistence.filtered(active, query: "Madrid")
        let searchSections = ScriptLanguageVariants.groupedSections(
            matchedScripts: spanishMatch,
            allActiveScripts: active,
            selectedScriptID: enPinned.id
        )
        XCTAssertEqual(searchSections.all.count, 1)
        XCTAssertEqual(searchSections.all[0].representative.id, esUnpinned.id)
        XCTAssertEqual(searchSections.all[0].variants.count, 2)

        // 500-script (100 5-language groups) O(N) scaling guardrail
        var bulk: [DanteScript] = []
        bulk.reserveCapacity(500)
        let locales = ["en-US", "es-ES", "fr-FR", "de-DE", "ja-JP"]
        for g in 0..<100 {
            let gid = UUID()
            for (i, loc) in locales.enumerated() {
                bulk.append(
                    DanteScript(
                        title: "Episode \(g)",
                        pages: ["Line \(g)-\(i)"],
                        isPinned: g < 5 && i == 0,
                        createdAt: now.addingTimeInterval(Double(g * 10 + i)),
                        updatedAt: now.addingTimeInterval(Double(g * 10 + i)),
                        localeIdentifier: loc,
                        linkedVariantGroupID: gid
                    )
                )
            }
        }
        let start = CFAbsoluteTimeGetCurrent()
        let bulkSections = ScriptLanguageVariants.groupedSections(
            matchedScripts: bulk,
            allActiveScripts: bulk,
            selectedScriptID: bulk.first?.id
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        XCTAssertEqual(bulkSections.all.count, 100)
        XCTAssertEqual(bulkSections.pinned.count, 5)
        XCTAssertEqual(bulkSections.unpinned.count, 95)
        XCTAssertLessThan(elapsedMs, 100.0, "Grouping 500 scripts took \(elapsedMs)ms")
    }

    // MARK: - AC-2: macOS Speech Locale Resolution, Warm Model & Isolation

    func testSpeechLocaleSupportPreservesChineseScriptSubtags() {
        let supported = [Locale(identifier: "zh-CN"), Locale(identifier: "zh-TW"), Locale(identifier: "en-US")]
        let traditional = SpeechLocaleSupport.closestSupportedLocale(to: "zh-Hant-TW", supportedLocales: supported)
        XCTAssertEqual(traditional?.identifier, "zh-TW")
        let simplified = SpeechLocaleSupport.closestSupportedLocale(to: "zh-Hans-CN", supportedLocales: supported)
        XCTAssertEqual(simplified?.identifier, "zh-CN")
    }

    @MainActor
    func testSpeechRecognizerAndDictationManagerLocaleLifecycleWithoutMutatingGlobalDefault() {
        let settings = NotchSettings.shared
        let originalLocale = settings.speechLocale
        defer { settings.speechLocale = originalLocale }

        settings.speechLocale = "en-US"

        // SpeechRecognizer localLanguageHint picks Spanish for multilingual model
        let multilingualInfo = LocalSpeechEngineInfo(
            arch: "whisper",
            variant: "whisper-small",
            backend: "metal",
            supportsStreaming: false,
            supportsLanguageDetection: true,
            supportsWordTimestamps: true,
            languages: ["en", "es", "fr", "ja"]
        )
        XCTAssertEqual(
            SpeechRecognizer.localLanguageHint(for: multilingualInfo, preferredLocale: "es_MX"),
            "es"
        )
        XCTAssertEqual(
            DictationManager.localLanguageHint(for: multilingualInfo, preferredLocale: "fr-FR", explicitLocaleOverride: true),
            "fr"
        )
        // Without explicit override, Whisper auto-detects free speech (nil)
        XCTAssertNil(
            DictationManager.localLanguageHint(for: multilingualInfo, preferredLocale: "fr-FR", explicitLocaleOverride: false)
        )

        // Stateful SpeechRecognizer lifecycle: start -> stop -> resume preserves override; forceStop clears;
        // warm-model start(..., localeIdentifier: nil) overwrites to nil!
        let recognizer = SpeechRecognizer()
        recognizer.start(with: "Hola mundo", localeIdentifier: "es-ES")
        XCTAssertEqual(recognizer.activeLocaleIdentifier, "es-ES")
        XCTAssertEqual(recognizer.effectiveSessionLocaleIdentifier, "es-ES")
        XCTAssertEqual(settings.speechLocale, "en-US") // global untouched!

        recognizer.stop()
        XCTAssertEqual(recognizer.activeLocaleIdentifier, "es-ES") // preserved across pause/page-jump stop()
        recognizer.resume()
        XCTAssertEqual(recognizer.activeLocaleIdentifier, "es-ES")

        // Warm-model handoff to a standalone/external script with nil override must clear stale es-ES
        recognizer.stop()
        recognizer.start(with: "Hello world", localeIdentifier: nil)
        XCTAssertNil(recognizer.activeLocaleIdentifier)
        XCTAssertEqual(recognizer.effectiveSessionLocaleIdentifier, "en-US")

        recognizer.start(with: "Bonjour", localeIdentifier: "fr-FR")
        XCTAssertEqual(recognizer.activeLocaleIdentifier, "fr-FR")
        recognizer.forceStop()
        XCTAssertNil(recognizer.activeLocaleIdentifier)
        XCTAssertEqual(settings.speechLocale, "en-US")

        // DictationManager session locale lifecycle
        let dictation = DictationManager()
        dictation.start(engine: .apple, localeIdentifier: "es-MX")
        XCTAssertEqual(dictation.activeLocaleIdentifier, "es-MX")
        XCTAssertEqual(dictation.effectiveSessionLocaleIdentifier, "es-MX")
        XCTAssertEqual(settings.speechLocale, "en-US")
        dictation.stop()
        XCTAssertNil(dictation.activeLocaleIdentifier)
        XCTAssertEqual(settings.speechLocale, "en-US")
    }

    @MainActor
    func testTextreamServiceSessionLocaleIsolationForLibraryExternalAdHocDirectorAndDeepLink() {
        let settings = NotchSettings.shared
        let originalLocale = settings.speechLocale
        defer { settings.speechLocale = originalLocale }
        settings.speechLocale = "en-US"

        let service = TextreamService()
        let esScript = DanteScript(
            title: "Bilingual Episode",
            pages: ["Hola a todos los creadores."],
            localeIdentifier: "es-ES"
        )
        service.applyActiveLibraryScript(esScript)
        XCTAssertEqual(service.activeScriptLocaleIdentifier, "es-ES")
        XCTAssertEqual(service.effectiveSpeechLocaleIdentifier, "es-ES")
        XCTAssertEqual(settings.speechLocale, "en-US")

        // Opening an external .dante file clears library binding and falls back to global default
        service.currentFileURL = URL(fileURLWithPath: "/tmp/external.dante")
        XCTAssertEqual(service.effectiveSpeechLocaleIdentifier, "en-US")
        service.currentFileURL = nil

        // Director Mode falls back to global default
        service.directorIsReading = true
        XCTAssertEqual(service.effectiveSpeechLocaleIdentifier, "en-US")
        service.directorIsReading = false

        // External / ad-hoc dante:// launch falls back to global default
        service.launchedExternally = true
        XCTAssertEqual(service.effectiveSpeechLocaleIdentifier, "en-US")
        service.launchedExternally = false

        // Clearing active library script clears activeScriptLocaleIdentifier
        service.applyActiveLibraryScript(nil)
        XCTAssertNil(service.activeScriptID)
        XCTAssertNil(service.activeScriptLocaleIdentifier)
        XCTAssertEqual(service.effectiveSpeechLocaleIdentifier, "en-US")

        // Deep link URL parsing invokes real TextreamService.allowedVisualReadText and ignores locale query param
        let url = URL(string: "dante://read?text=Hello%20World&locale=es-ES")!
        XCTAssertEqual(TextreamService.allowedVisualReadText(from: url), "Hello World")
        XCTAssertEqual(settings.speechLocale, "en-US")

        // Strict Apple Speech lookup with fallbackGlobalLocale: nil never falls back across languages (`SPEECH-5`)
        XCTAssertNil(
            SpeechLocaleSupport.makeSpeechRecognizer(
                forSessionLocale: "zz-ZZ",
                fallbackGlobalLocale: nil
            )
        )
    }

    @MainActor
    func testUnlinkSourceProducesUniqueCardIDsAndNeverReabsorbsIntoFormerGroup() {
        var scripts: [DanteScript] = [
            DanteScript(title: "Global Launch", pages: ["Hello world"], localeIdentifier: "en-US")
        ]
        let sourceID = scripts[0].id

        guard case .created(let es, _) = ScriptLanguageVariants.createVariant(
            in: &scripts,
            sourceID: sourceID,
            localeIdentifier: "es-ES",
            fallbackSourceLocale: "en-US",
            validFolderIDs: []
        ),
        case .created(let fr, _) = ScriptLanguageVariants.createVariant(
            in: &scripts,
            sourceID: sourceID,
            localeIdentifier: "fr-FR",
            fallbackSourceLocale: "en-US",
            validFolderIDs: []
        ) else {
            return XCTFail("Expected es-ES and fr-FR variants to be created")
        }

        let originalGroupID = es.linkedVariantGroupID
        XCTAssertEqual(originalGroupID, sourceID)
        XCTAssertEqual(fr.linkedVariantGroupID, originalGroupID)

        // Unlink original source S -> [ES, FR] keeps groupID == S.id, while S is standalone
        XCTAssertTrue(ScriptLanguageVariants.unlinkVariant(id: sourceID, in: &scripts))

        let sections = ScriptLanguageVariants.groupedSections(
            matchedScripts: scripts,
            allActiveScripts: scripts,
            selectedScriptID: sourceID,
            fallbackLocale: "en-US"
        )
        XCTAssertEqual(sections.all.count, 2)
        // Namespaced ScriptLibraryCardID guarantees unique ForEach IDs (never collides on S.id == groupID)
        XCTAssertEqual(Set(sections.all.map(\.id)).count, sections.all.count)

        // Later adding a new es-ES variant to unlinked S must mint a fresh groupID and NEVER re-join [ES, FR]
        guard case .created(let newES, _) = ScriptLanguageVariants.createVariant(
            in: &scripts,
            sourceID: sourceID,
            localeIdentifier: "es-ES",
            fallbackSourceLocale: "en-US",
            validFolderIDs: []
        ) else {
            return XCTFail("Expected fresh es-ES variant on unlinked source")
        }
        XCTAssertNotEqual(newES.linkedVariantGroupID, originalGroupID)
        let unlinkedSource = scripts.first(where: { $0.id == sourceID })
        XCTAssertEqual(unlinkedSource?.linkedVariantGroupID, newES.linkedVariantGroupID)
        XCTAssertEqual(
            ScriptLanguageVariants.linkedVariants(for: es, in: scripts).map(\.id).sorted(),
            [es.id, fr.id].sorted()
        )
    }

    func testOverflowVariantsBeyond24RenderStandaloneWithoutLosingScripts() {
        let groupID = UUID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let scripts = (0..<26).map { i in
            DanteScript(
                title: "Variant \(i)",
                pages: ["Body \(i)"],
                createdAt: now.addingTimeInterval(TimeInterval(i)),
                updatedAt: now.addingTimeInterval(TimeInterval(i)),
                localeIdentifier: "en-US",
                linkedVariantGroupID: groupID
            )
        }
        let sections = ScriptLanguageVariants.groupedSections(
            matchedScripts: scripts,
            allActiveScripts: scripts,
            selectedScriptID: scripts.last?.id,
            fallbackLocale: "en-US"
        )
        // 1 grouped card (first 24) + 2 standalone overflow cards (25, 26) -> all 26 scripts visible
        XCTAssertEqual(sections.all.count, 3)
        XCTAssertEqual(Set(sections.all.map(\.id)).count, 3)
        let representedCount = sections.all.reduce(0) { $0 + $1.variants.count }
        XCTAssertEqual(representedCount, 26)

        let overflowScript = scripts[25]
        let overflowLinked = ScriptLanguageVariants.linkedVariants(for: overflowScript, in: scripts)
        XCTAssertEqual(overflowLinked.map(\.id), [overflowScript.id])
    }

    func testMacOSSpeechLanguageDetectorIsNonisolatedOffMainActor() async {
        let suggestion = await Task.detached(priority: .utility) {
            SpeechLanguageDetector.suggestion(
                for: "Bonjour tout le monde, voici le nouveau script pour la video de cette semaine sur notre chaine.",
                currentLocaleIdentifier: "en-US"
            )
        }.value
        XCTAssertEqual(suggestion?.languageCode, "fr")
        XCTAssertTrue(
            ScriptLanguageVariants.matchesSuppressedLanguage(
                "zh",
                detectedIdentifier: "zh-Hans",
                languageCode: "zh"
            )
        )
        XCTAssertTrue(
            ScriptLanguageVariants.matchesSuppressedLanguage(
                "zh",
                detectedIdentifier: "zh-Hant",
                languageCode: "zh"
            )
        )
        XCTAssertFalse(
            ScriptLanguageVariants.matchesSuppressedLanguage(
                "en",
                detectedIdentifier: "fr",
                languageCode: "fr"
            )
        )
    }

    @MainActor
    func testScriptLibraryStoreMetadataValidationAndGroupPinFolderOperations() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-store-meta-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false
        )
        let folder = store.createFolder(name: "Dubbing")
        let en = store.createScript(title: "Series", pages: ["English"])
        guard case .created(let es, _) = store.createLanguageVariant(from: en.id, localeIdentifier: "es-ES") else {
            return XCTFail("Expected es-ES")
        }

        // Invalid non-nil locale must NOT wipe existing valid locale or bump updatedAt
        let updatedAtBeforeInvalid = store.activeScript?.updatedAt
        store.updateActiveMetadata(localeIdentifier: .some("bad\u{202E}locale"))
        XCTAssertEqual(store.activeScript?.localeIdentifier, "es-ES")
        XCTAssertEqual(store.activeScript?.updatedAt, updatedAtBeforeInvalid)

        // Sibling collision must NOT bump updatedAt or overwrite locale
        store.updateActiveMetadata(localeIdentifier: .some("en-US"))
        XCTAssertEqual(store.activeScript?.localeIdentifier, "es-ES")
        XCTAssertEqual(store.activeScript?.updatedAt, updatedAtBeforeInvalid)

        // Group pin and group folder move apply atomically to all linked siblings
        store.togglePinForGroup(representativeID: es.id, targetPinned: true)
        XCTAssertTrue(store.scripts.filter { $0.linkedVariantGroupID == es.linkedVariantGroupID }.allSatisfy(\.isPinned))
        store.moveGroupToFolder(representativeID: es.id, toFolderID: folder.id)
        XCTAssertTrue(store.scripts.filter { $0.linkedVariantGroupID == es.linkedVariantGroupID }.allSatisfy { $0.folderID == folder.id })
    }

    // MARK: - AC-3: Backward Compatibility, SyncedScriptFingerprint Continuity, CKRecord & LAN Sync

    func testLegacyJSONAndMalformedFieldsDecodeSafely() throws {
        let legacyJSON = """
        [
          {
            "id": "22222222-3333-4444-5555-666666666666",
            "title": "Legacy Script",
            "pages": ["Hello world"],
            "targetWPM": 150,
            "isPinned": false,
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-02T00:00:00Z"
          },
          {
            "id": "33333333-4444-5555-6666-777777777777",
            "title": "Corrupted Metadata",
            "pages": ["Still readable"],
            "localeIdentifier": "bad\\u202Elocale",
            "linkedVariantGroupID": "not-a-valid-uuid",
            "createdAt": "2026-01-01T00:00:00Z",
            "updatedAt": "2026-01-02T00:00:00Z"
          }
        ]
        """
        let decoder = ScriptLibraryJSONCodec.makeDecoder()
        let decoded = try decoder.decode([DanteScript].self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.count, 2)
        XCTAssertNil(decoded[0].localeIdentifier)
        XCTAssertNil(decoded[0].linkedVariantGroupID)
        XCTAssertNil(decoded[1].localeIdentifier)
        XCTAssertNil(decoded[1].linkedVariantGroupID)
    }

    @MainActor
    func testPreUpgradeSyncedScriptFingerprintContinuityAndDeltaPushOnLinkUnlink() async {
        let now = Date(timeIntervalSince1970: 1_760_000_000)
        let standalone = DanteScript(
            title: "Existing Cloud Script",
            pages: ["Unchanged body"],
            targetWPM: 150,
            isPinned: false,
            createdAt: now,
            updatedAt: now,
            localeIdentifier: "en-US",
            linkedVariantGroupID: nil
        )

        // Exact pre-upgrade canonical key format (without any linkedVariantGroupID suffix)
        let legacyCanonical = "Existing Cloud Script\u{1E}Unchanged body\u{1E}150\u{1E}0\u{1E}\u{1E}\u{1E}\u{1E}\u{1E}en-US\u{1E}"
        XCTAssertEqual(standalone.canonicalTieBreakerKey, legacyCanonical)

        let expectedDigest = SHA256.hash(data: Data(legacyCanonical.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        let preUpgradeBaseline = SyncedScriptFingerprint(script: standalone)
        XCTAssertEqual(preUpgradeBaseline.contentDigest, expectedDigest)

        // Delta sync with unchanged baseline pushes 0 scripts
        XCTAssertTrue(
            ScriptSyncCoordinator.scriptsNeedingPush(
                merged: [standalone],
                cloudBaseline: [standalone.id: preUpgradeBaseline]
            ).isEmpty
        )

        // Linking changes canonicalTieBreakerKey & SyncedScriptFingerprint -> triggers delta push
        var linked = standalone
        let groupID = UUID()
        linked.linkedVariantGroupID = groupID
        linked.updatedAt = now.addingTimeInterval(5)
        XCTAssertNotEqual(SyncedScriptFingerprint(script: linked), preUpgradeBaseline)
        XCTAssertFalse(standalone.isSyncEquivalent(to: linked))

        let transport = InMemoryScriptSyncTransport(initialScripts: [standalone])
        let coordinator = ScriptSyncCoordinator(transport: transport)
        _ = await coordinator.synchronize(localScripts: [standalone], enabled: true)
        let batchesBefore = await transport.pushedScriptBatches.count

        // Push linked script
        _ = await coordinator.synchronize(localScripts: [linked], enabled: true)
        let batchesAfterLink = await transport.pushedScriptBatches.count
        XCTAssertEqual(batchesAfterLink, batchesBefore + 1)

        // Unlinking also changes fingerprint and pushes
        var unlinked = linked
        unlinked.linkedVariantGroupID = nil
        unlinked.updatedAt = now.addingTimeInterval(10)
        _ = await coordinator.synchronize(localScripts: [unlinked], enabled: true)
        let batchesAfterUnlink = await transport.pushedScriptBatches.count
        XCTAssertEqual(batchesAfterUnlink, batchesAfterLink + 1)

        // Commutative LWW tie-break differing ONLY in linkedVariantGroupID
        let tieID = UUID()
        let tieA = DanteScript(id: tieID, title: "Tie", pages: ["Body"], updatedAt: now, linkedVariantGroupID: nil)
        let tieB = DanteScript(id: tieID, title: "Tie", pages: ["Body"], updatedAt: now, linkedVariantGroupID: groupID)
        XCTAssertEqual(
            DanteScript.merge(local: [tieA], remote: [tieB], now: now),
            DanteScript.merge(local: [tieB], remote: [tieA], now: now)
        )
    }

    func testCloudKitCKRecordRoundTripLegacyMalformedAndUnlinkClearing() throws {
        let groupID = UUID()
        let scriptID = UUID()
        let now = Date(timeIntervalSince1970: 1_760_000_000)

        let original = DanteScript(
            id: scriptID,
            title: "CloudKit Multilingual",
            pages: ["Bonjour le monde"],
            createdAt: now,
            updatedAt: now,
            localeIdentifier: "fr-FR",
            linkedVariantGroupID: groupID
        )
        let recordID = CKRecord.ID(recordName: scriptID.uuidString)
        let record = CKRecord(recordType: "DanteScriptRecord", recordID: recordID)
        CloudKitScriptSyncTransport.applyFields(from: original, onto: record)

        XCTAssertEqual(record["localeIdentifier"] as? String, "fr-FR")
        XCTAssertEqual(record["linkedVariantGroupID"] as? String, groupID.uuidString)

        let decoded = try XCTUnwrap(CloudKitScriptSyncTransport.script(from: record))
        XCTAssertEqual(decoded.localeIdentifier, "fr-FR")
        XCTAssertEqual(decoded.linkedVariantGroupID, groupID)

        // Legacy record missing linkedVariantGroupID decodes safely to nil
        let legacyRecord = CKRecord(recordType: "DanteScriptRecord", recordID: CKRecord.ID(recordName: UUID().uuidString))
        legacyRecord["title"] = "Legacy" as CKRecordValue
        legacyRecord["pagesJSON"] = "[\"Old\"]" as CKRecordValue
        let legacyDecoded = try XCTUnwrap(CloudKitScriptSyncTransport.script(from: legacyRecord))
        XCTAssertNil(legacyDecoded.linkedVariantGroupID)

        // Corrupted non-UUID string and sentinel UUID decode safely to nil
        legacyRecord["linkedVariantGroupID"] = "corrupted-not-a-uuid" as CKRecordValue
        XCTAssertNil(try XCTUnwrap(CloudKitScriptSyncTransport.script(from: legacyRecord)).linkedVariantGroupID)
        legacyRecord["linkedVariantGroupID"] = ScriptLanguageVariants.nilUUID.uuidString as CKRecordValue
        XCTAssertNil(try XCTUnwrap(CloudKitScriptSyncTransport.script(from: legacyRecord)).linkedVariantGroupID)

        // Unlinking clears record["linkedVariantGroupID"] explicitly to nil
        var unlinked = original
        unlinked.linkedVariantGroupID = nil
        CloudKitScriptSyncTransport.applyFields(from: unlinked, onto: record)
        XCTAssertNil(record["linkedVariantGroupID"])
    }

    func testLANPayloadValidatorEnforces36ByteBoundaryLocaleSanitizationSentinelAndGroupCap() throws {
        let groupID = UUID()
        let baseTitle = "Sync"
        let fillerCount = StudioBonjour.maxSingleScriptBytes - baseTitle.utf8.count - 20
        let tightBody = String(repeating: "a", count: fillerCount)

        // 36-byte boundary: succeeds without groupID, fails with .scriptTooLarge when linkedVariantGroupID != nil
        let withoutGroup = DanteScript(title: baseTitle, pages: [tightBody], linkedVariantGroupID: nil)
        if case .failure(let err) = StudioRemotePayloadValidator.validateSyncScripts([withoutGroup]) {
            XCTFail("Expected tight script without groupID to pass, got \(err)")
        }
        let withGroup = DanteScript(title: baseTitle, pages: [tightBody], linkedVariantGroupID: groupID)
        if case .failure(.scriptTooLarge) = StudioRemotePayloadValidator.validateSyncScripts([withGroup]) {
            // expected
        } else {
            XCTFail("Expected 36-byte linkedVariantGroupID to push tight script over maxSingleScriptBytes")
        }

        // Valid linked script survives validation and StudioRemoteCodec round-trip
        let valid = DanteScript(
            title: "Synced Pair",
            pages: ["Hola"],
            localeIdentifier: "es-ES",
            linkedVariantGroupID: groupID
        )
        let validated = try StudioRemotePayloadValidator.validateSyncScripts([valid]).get()
        XCTAssertEqual(validated.first?.linkedVariantGroupID, groupID)
        XCTAssertEqual(validated.first?.localeIdentifier, "es-ES")

        // Mutated invalid localeIdentifier fails validation
        var badLocale = valid
        badLocale.localeIdentifier = "es-ES\u{202E}bad"
        if case .failure(.scriptTooLarge) = StudioRemotePayloadValidator.validateSyncScripts([badLocale]) {
            // expected
        } else {
            XCTFail("Expected invalid Bidi localeIdentifier to be rejected")
        }

        // Mutated sentinel linkedVariantGroupID fails validation
        var badGroup = valid
        badGroup.linkedVariantGroupID = ScriptLanguageVariants.nilUUID
        if case .failure(.scriptTooLarge) = StudioRemotePayloadValidator.validateSyncScripts([badGroup]) {
            // expected
        } else {
            XCTFail("Expected sentinel nilUUID linkedVariantGroupID to be rejected")
        }

        // Multi-device LAN merges exceeding 24 variants in one group must NOT deadlock sync (`RC-2`)
        let oversizedGroup = (0..<26).map { i in
            DanteScript(title: "V\(i)", pages: ["Body"], localeIdentifier: "en-US", linkedVariantGroupID: groupID)
        }
        let mergedValidated = try StudioRemotePayloadValidator.validateSyncScripts(oversizedGroup).get()
        XCTAssertEqual(mergedValidated.count, 26)

        // Resilient StudioRemoteScriptSummary wire decode coerces malformed UUID & invalid locale to nil (`PR-3`)
        let maliciousSummaryJSON = """
        {
          "id": "11111111-2222-4333-8444-555555555555",
          "title": "Remote Script",
          "previewSnippet": "Hello",
          "pageCount": 1,
          "spokenWordCount": 1,
          "estimatedSeconds": 1,
          "targetWPM": 150,
          "isPinned": false,
          "updatedAt": "2026-01-01T00:00:00Z",
          "localeIdentifier": "es-ES\\u202Ebad",
          "linkedVariantGroupID": "not-a-uuid"
        }
        """
        let decodedMalicious = try StudioRemoteCodec.makeDecoder().decode(
            StudioRemoteScriptSummary.self,
            from: Data(maliciousSummaryJSON.utf8)
        )
        XCTAssertNil(decodedMalicious.localeIdentifier)
        XCTAssertNil(decodedMalicious.linkedVariantGroupID)

        // StudioRemoteScriptSummary carries additive localeIdentifier & linkedVariantGroupID cleanly
        let summary = StudioRemoteScriptSummary(
            id: valid.id,
            title: valid.displayTitle,
            previewSnippet: valid.previewSnippet,
            pageCount: 1,
            spokenWordCount: 1,
            estimatedSeconds: 1,
            targetWPM: 150,
            presetID: nil,
            isPinned: false,
            updatedAt: valid.updatedAt,
            localeIdentifier: valid.localeIdentifier,
            linkedVariantGroupID: valid.linkedVariantGroupID
        )
        let payload = StudioRemoteScriptListPayload(
            activeScriptID: valid.id,
            isSessionActive: false,
            scripts: [summary],
            lanSyncEnabled: true
        )
        let encoded = try StudioRemoteCodec.makeEncoder().encode(payload)
        let decoded = try StudioRemoteCodec.makeDecoder().decode(StudioRemoteScriptListPayload.self, from: encoded)
        XCTAssertEqual(decoded.scripts.first?.localeIdentifier, "es-ES")
        XCTAssertEqual(decoded.scripts.first?.linkedVariantGroupID, groupID)
    }

    @MainActor
    func testRemoteMergePrefersSiblingOnRemoteDeleteAndDoesNotBumpReloadOnMetadataOnlyChange() {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-remote-merge-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let persistence = ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json"))
        let store = ScriptLibraryStore(
            persistence: persistence,
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false
        )
        let en = store.createScript(title: "Shared Ep", pages: ["English"])
        guard case .created(let es, _) = store.createLanguageVariant(from: en.id, localeIdentifier: "es-ES") else {
            return XCTFail("Expected created es-ES")
        }
        store.selectScript(es)
        let revisionBefore = store.remoteReloadRevision

        // Metadata-only remote update (changing localeIdentifier from es-ES to es-MX) must NOT bump remoteReloadRevision
        var updatedES = es
        updatedES.localeIdentifier = "es-MX"
        updatedES.updatedAt = DanteScript.nextMonotonicTimestamp(after: es.syncTimestamp)
        _ = store.mergeFromLAN(remoteScripts: [updatedES])
        XCTAssertEqual(store.activeScript?.localeIdentifier, "es-MX")
        XCTAssertEqual(store.remoteReloadRevision, revisionBefore)

        // Remote deletion of active ES variant falls back to surviving EN sibling (not unrelated Welcome script)
        var deletedES = updatedES
        let deleteTime = DanteScript.nextMonotonicTimestamp(after: updatedES.syncTimestamp)
        deletedES.deletedAt = deleteTime
        deletedES.updatedAt = deleteTime
        _ = store.mergeFromLAN(remoteScripts: [deletedES])
        XCTAssertEqual(store.selectedScriptID, en.id)
    }

    @MainActor
    func testVariantGroupIndexStaysFreshAcrossPaceHooksAndExternalLinkedFileUpdates() throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-variant-index-fresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let coordinator = LocalFileSyncCoordinator(
            persistence: LinkedFilePersistence(fileURL: tempDir.appendingPathComponent("linked-files.json"))
        )
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json")),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false,
            localFileSync: coordinator
        )

        let en = store.createScript(title: "Launch Video", pages: ["Hello world"])
        guard case .created(let es, _) = store.createLanguageVariant(from: en.id, localeIdentifier: "es-ES") else {
            return XCTFail("Expected created es-ES variant")
        }
        XCTAssertEqual(store.selectedScriptID, es.id)

        // 1. applyCalibratedBaselineWPM refreshes variantGroupIndex snapshots
        _ = store.applyCalibratedBaselineWPM(168, previousBaselineWPM: nil, includeActiveScript: true, triggerCloudSync: false)
        let afterPace = store.linkedVariants(for: es)
        XCTAssertEqual(afterPace.first(where: { $0.id == en.id })?.targetWPM, 168)
        XCTAssertEqual(afterPace.first(where: { $0.id == es.id })?.targetWPM, 168)

        // 2. updateActiveHookVariants debounced fast-path updates variantGroupIndex in place
        XCTAssertTrue(store.updateActiveHookVariants(["Gancho A", "Gancho B"], activeIndex: 1, immediateDiskWrite: false))
        let afterDebouncedHooks = store.linkedVariants(for: es)
        XCTAssertEqual(afterDebouncedHooks.first(where: { $0.id == es.id })?.hookVariants, ["Gancho A", "Gancho B"])
        XCTAssertEqual(afterDebouncedHooks.first(where: { $0.id == es.id })?.activeHookVariantIndex, 1)

        // 3. updateActiveHookVariants immediate-write path refreshes variantGroupIndex
        XCTAssertTrue(store.updateActiveHookVariants(["Gancho A", "Gancho B", "Gancho C"], activeIndex: 2, immediateDiskWrite: true))
        let afterImmediateHooks = store.linkedVariants(for: es)
        XCTAssertEqual(afterImmediateHooks.first(where: { $0.id == es.id })?.hookVariants, ["Gancho A", "Gancho B", "Gancho C"])
        XCTAssertEqual(afterImmediateHooks.first(where: { $0.id == es.id })?.activeHookVariantIndex, 2)

        // 4. updateHookVariant targeted inline edit refreshes variantGroupIndex
        XCTAssertTrue(store.updateHookVariant(scriptID: es.id, at: 1, replacing: "Gancho B", with: "Gancho B Revisado"))
        let afterInlineHook = store.linkedVariants(for: es)
        XCTAssertEqual(afterInlineHook.first(where: { $0.id == es.id })?.hookVariants, ["Gancho A", "Gancho B Revisado", "Gancho C"])

        // 5. applyExternalLinkedFileUpdateInternal refreshes variantGroupIndex with updated pages & pageTitles
        store.applyExternalLinkedFileUpdateInternal(
            scriptID: es.id,
            pages: ["Hola desde Markdown local"],
            pageTitles: ["Introduccion"]
        )
        let afterExternalFile = store.linkedVariants(for: es)
        XCTAssertEqual(afterExternalFile.first(where: { $0.id == es.id })?.pages, ["Hola desde Markdown local"])
        XCTAssertEqual(afterExternalFile.first(where: { $0.id == es.id })?.pageTitles, ["Introduccion"])
    }

    @MainActor
    func testCreateLanguageVariantUpdatesLocalFileSyncActiveScriptWatcher() async throws {
        let tempDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-variant-filesync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: tempDir)
        }

        let timing = LocalFileSyncTiming(
            watchDebounce: .milliseconds(25),
            watchMaxWait: .milliseconds(100),
            writeBackDebounce: .milliseconds(40),
            pathRetryDelaysMs: [15, 35]
        )
        let coordinator = LocalFileSyncCoordinator(
            persistence: LinkedFilePersistence(fileURL: tempDir.appendingPathComponent("linked-files.json")),
            timing: timing
        )
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: tempDir.appendingPathComponent("scripts.json")),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false,
            localFileSync: coordinator
        )
        addTeardownBlock {
            await coordinator.stopAllWatchers()
        }

        let enURL = tempDir.appendingPathComponent("launch-en.md")
        let esURL = tempDir.appendingPathComponent("launch-es.md")
        try "Hello from English Markdown".write(to: enURL, atomically: true, encoding: .utf8)
        try "Hola desde Markdown".write(to: esURL, atomically: true, encoding: .utf8)

        let en = store.createScript(title: "Launch", pages: ["Hello from English Markdown"])
        _ = try await store.localFileSync.linkScript(en.id, to: enURL, writeBackEnabled: false)
        XCTAssertEqual(store.localFileSync.activeWatcherCount, 1)

        // Creating a new unlinked es-ES variant switches active script -> stops watcher on EN
        guard case .created(let es, _) = store.createLanguageVariant(from: en.id, localeIdentifier: "es-ES") else {
            return XCTFail("Expected created es-ES variant")
        }
        let stoppedAfterCreate = await waitUntilMainActor {
            store.localFileSync.activeWatcherCount == 0
        }
        XCTAssertTrue(stoppedAfterCreate, "Expected localFileSync watcher to stop when switching to unlinked created variant")

        // Link ES variant to es.md, unlink EN, switch back to EN (0 watchers),
        // then trigger deduplicated .existing(es) branch -> must re-activate ES watcher.
        _ = try await store.localFileSync.linkScript(es.id, to: esURL, writeBackEnabled: false)
        XCTAssertEqual(store.localFileSync.activeWatcherCount, 1)
        await store.localFileSync.unlinkScript(en.id)
        store.selectScript(en)
        let stoppedOnUnlinkedEN = await waitUntilMainActor {
            store.localFileSync.activeWatcherCount == 0
        }
        XCTAssertTrue(stoppedOnUnlinkedEN)

        guard case .existing(let deduplicatedES) = store.createLanguageVariant(from: en.id, localeIdentifier: "es-ES") else {
            return XCTFail("Expected deduplicated existing es-ES variant")
        }
        XCTAssertEqual(deduplicatedES.id, es.id)
        let resumedAfterExisting = await waitUntilMainActor {
            store.localFileSync.activeWatcherCount == 1
        }
        XCTAssertTrue(resumedAfterExisting, "Expected localFileSync watcher to activate when selecting deduplicated existing variant")
    }

    @MainActor
    private func waitUntilMainActor(
        timeout: TimeInterval = 5.0,
        pollIntervalNs: UInt64 = 15_000_000,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(nanoseconds: pollIntervalNs)
        }
        return condition()
    }
}

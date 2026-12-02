//
//  LocalFileSyncTests.swift
//  TextreamTests
//
//  Comprehensive macOS XCTest suite for Two-Way Local Markdown / Text File Sync
//  (Issue #42 — Phase A): AC-1 (<1s live reload preserving all 8 metadata fields),
//  AC-2 (opt-in lossless write-back, echo suppression, 3-way conflict safety),
//  AC-3 (same-volume move, Trash, missing, read-only, 0o555 sandbox fallback,
//  iCloud offline, FIFO/symlink/size security guards, persistence across restart).
//

import Darwin
import Foundation
import os
import XCTest
@testable import Textream

@MainActor
final class LocalFileSyncTests: XCTestCase {

    // MARK: - Isolated Test Harness Helpers

    private func makeTempDirectory() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-local-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    private func makeIsolatedStore(
        in dir: URL,
        timing: LocalFileSyncTiming = LocalFileSyncTiming(
            watchDebounce: .milliseconds(30),
            watchMaxWait: .milliseconds(120),
            writeBackDebounce: .milliseconds(60),
            pathRetryDelaysMs: [15, 35, 75]
        ),
        fileIO: any LinkedFileIOServicing = LinkedFileIO()
    ) -> ScriptLibraryStore {
        let scriptsURL = dir.appendingPathComponent("scripts.json")
        let sidecarURL = dir.appendingPathComponent("linked-files.json")
        let coordinator = LocalFileSyncCoordinator(
            persistence: LinkedFilePersistence(fileURL: sidecarURL),
            fileIO: fileIO,
            timing: timing
        )
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: scriptsURL),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false,
            localFileSync: coordinator
        )
        addTeardownBlock {
            await coordinator.stopAllWatchers()
        }
        return store
    }

    private func waitUntil(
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

    // MARK: - Codec & Lossless Round-Trip Tests

    func testCodecPreservesYAMLFrontmatterCRLFUTF8BOMAndTrailingNewlines() throws {
        let raw = "---\r\ntitle: Episode 42\r\ntags:\r\n  - obsidian\r\n  - dante\r\n---\r\n\r\n# Hook\r\nHello [smile] **creators**!\r\n\r\n# Core\r\nPoint one.\r\n"
        var rawData = Data([0xEF, 0xBB, 0xBF])
        rawData.append(Data(raw.utf8))

        let decoded = try LinkedMarkdownCodec.decode(data: rawData)
        XCTAssertEqual(decoded.envelope.encoding, .utf8BOM)
        XCTAssertTrue(decoded.envelope.usesCRLF)
        XCTAssertEqual(decoded.envelope.trailingNewlineCount, 1)
        XCTAssertTrue(decoded.envelope.frontmatterPrefix.hasPrefix("---\ntitle: Episode 42"))
        XCTAssertEqual(decoded.body, "# Hook\nHello [smile] **creators**!\n\n# Core\nPoint one.")

        let roundTripped = try LinkedMarkdownCodec.encode(pages: [decoded.body], envelope: decoded.envelope)
        XCTAssertEqual(roundTripped, rawData)
    }

    func testCodecSupportsYAMLThreeDotCloserAndNeverStripsHorizontalRule() throws {
        let withThreeDot = "---\nstatus: filming\n...\n\n# Intro\nSpoken line."
        let decodedThreeDot = try LinkedMarkdownCodec.decode(data: Data(withThreeDot.utf8))
        XCTAssertEqual(decodedThreeDot.envelope.frontmatterPrefix, "---\nstatus: filming\n...\n\n")
        XCTAssertEqual(decodedThreeDot.body, "# Intro\nSpoken line.")
        XCTAssertEqual(
            try LinkedMarkdownCodec.encode(pages: [decodedThreeDot.body], envelope: decodedThreeDot.envelope),
            Data(withThreeDot.utf8)
        )

        // Plain Markdown starting with horizontal rule `---` is NOT YAML frontmatter
        let horizontalRuleDoc = "---\n\nThis is spoken dialogue.\n\n---\n\nSecond section."
        let decodedHR = try LinkedMarkdownCodec.decode(data: Data(horizontalRuleDoc.utf8))
        XCTAssertEqual(decodedHR.envelope.frontmatterPrefix, "")
        XCTAssertEqual(decodedHR.body, horizontalRuleDoc)

        // Unclosed leading `---` is NOT YAML frontmatter
        let unclosed = "---\ntitle: Missing Closer\nHello world"
        let decodedUnclosed = try LinkedMarkdownCodec.decode(data: Data(unclosed.utf8))
        XCTAssertEqual(decodedUnclosed.envelope.frontmatterPrefix, "")
        XCTAssertEqual(decodedUnclosed.body, unclosed)
    }

    func testCodecSupportsUTF16AndRejectsBinaryAndInvalidUTF8() throws {
        let sample = "# Hook\nCafé [pause] **live**\n"
        var utf16LE = Data([0xFF, 0xFE])
        utf16LE.append(try XCTUnwrap(sample.data(using: .utf16LittleEndian)))
        let decodedLE = try LinkedMarkdownCodec.decode(data: utf16LE)
        XCTAssertEqual(decodedLE.envelope.encoding, .utf16LE)
        XCTAssertEqual(decodedLE.body, "# Hook\nCafé [pause] **live**")
        XCTAssertEqual(try LinkedMarkdownCodec.encode(pages: [decodedLE.body], envelope: decodedLE.envelope), utf16LE)

        var utf16BE = Data([0xFE, 0xFF])
        utf16BE.append(try XCTUnwrap(sample.data(using: .utf16BigEndian)))
        let decodedBE = try LinkedMarkdownCodec.decode(data: utf16BE)
        XCTAssertEqual(decodedBE.envelope.encoding, .utf16BE)
        XCTAssertEqual(try LinkedMarkdownCodec.encode(pages: [decodedBE.body], envelope: decodedBE.envelope), utf16BE)

        // Invalid UTF-8 bytes must fail closed (never silently fall back to Latin-1)
        let invalidUTF8 = Data([0x80, 0xC3, 0x28, 0xFF])
        XCTAssertThrowsError(try LinkedMarkdownCodec.decode(data: invalidUTF8)) { err in
            XCTAssertEqual(err as? LinkedFileError, .invalidTextEncoding)
        }

        // Embedded NUL byte in UTF-8 payload (binary file) must fail closed
        let binaryWithNul = Data([0x48, 0x65, 0x6C, 0x00, 0x6F])
        XCTAssertThrowsError(try LinkedMarkdownCodec.decode(data: binaryWithNul)) { err in
            XCTAssertEqual(err as? LinkedFileError, .invalidTextEncoding)
        }

        // Unpaired UTF-16 surrogate must fail closed (P2-3 / SEC-6)
        let unpairedSurrogateLE = Data([0xFF, 0xFE, 0x00, 0xD8])
        XCTAssertThrowsError(try LinkedMarkdownCodec.decode(data: unpairedSurrogateLE)) { err in
            XCTAssertEqual(err as? LinkedFileError, .invalidTextEncoding)
        }
        let unpairedSurrogateBE = Data([0xFE, 0xFF, 0xD8, 0x00])
        XCTAssertThrowsError(try LinkedMarkdownCodec.decode(data: unpairedSurrogateBE)) { err in
            XCTAssertEqual(err as? LinkedFileError, .invalidTextEncoding)
        }
    }

    func testCodecHandlesEmptyFilesMultipleTrailingNewlinesAndBiDiSanitization() throws {
        let emptyDecoded = try LinkedMarkdownCodec.decode(data: Data())
        XCTAssertEqual(emptyDecoded.body, "")
        XCTAssertEqual(emptyDecoded.envelope.trailingNewlineCount, 0)
        XCTAssertEqual(try LinkedMarkdownCodec.encode(pages: [""], envelope: emptyDecoded.envelope), Data())

        let multiNL = Data("Hello\n\n".utf8)
        let decodedMulti = try LinkedMarkdownCodec.decode(data: multiNL)
        XCTAssertEqual(decodedMulti.body, "Hello")
        XCTAssertEqual(decodedMulti.envelope.trailingNewlineCount, 2)
        XCTAssertEqual(try LinkedMarkdownCodec.encode(pages: [decodedMulti.body], envelope: decodedMulti.envelope), multiNL)

        let frontmatterOnly = Data("---\nstatus: draft\n---\n\n".utf8)
        let decodedFMOnly = try LinkedMarkdownCodec.decode(data: frontmatterOnly)
        XCTAssertEqual(decodedFMOnly.body, "")
        XCTAssertEqual(try LinkedMarkdownCodec.encode(pages: [""], envelope: decodedFMOnly.envelope), frontmatterOnly)

        // Frontmatter-only at EOF without trailing newline must still separate body on write-back (P1-10)
        let fmNoNewline = Data("---\ntitle: EOF\n---".utf8)
        let decodedFMNoNL = try LinkedMarkdownCodec.decode(data: fmNoNewline)
        XCTAssertEqual(decodedFMNoNL.body, "")
        XCTAssertEqual(
            try LinkedMarkdownCodec.encode(pages: [""], envelope: decodedFMNoNL.envelope),
            fmNoNewline
        )
        XCTAssertEqual(
            try LinkedMarkdownCodec.encode(pages: ["Body"], envelope: decodedFMNoNL.envelope),
            Data("---\ntitle: EOF\n---\nBody".utf8)
        )

        let spoofed = "script\u{202E}dm.exe\u{0007}.md"
        let sanitized = LinkedMarkdownCodec.sanitizeDisplayFileName(spoofed)
        XCTAssertFalse(sanitized.unicodeScalars.contains(where: { $0.value == 0x202E || $0.value == 0x0007 }))
        XCTAssertEqual(sanitized, "scriptdm.exe.md")
    }

    // MARK: - AC-1: Live External Reload (<1s) Preserving All 8 Metadata Fields

    func testAC1ExternalInPlaceAndConsecutiveAtomicSavesReloadWithinOneSecondPreservingMetadata() async throws {
        let dir = try makeTempDirectory()
        // Use PRODUCTION 150ms watcher debounce to directly validate the AC-1 <1.0s SLA!
        let store = makeIsolatedStore(in: dir, timing: .production)
        let folder = store.createFolder(name: "Season 4")
        let mdURL = dir.appendingPathComponent("episode-42.md")
        try Data("# Hook\nInitial line.\n".utf8).write(to: mdURL)

        let script = store.createScript(
            title: "My Custom Script Title",
            pages: [""],
            presetID: .shortsReels,
            targetWPM: 185,
            folderID: folder.id,
            tags: ["YouTube", "Sponsor"]
        )
        store.togglePin(id: script.id)
        store.updateActiveMetadata(localeIdentifier: .some("fr-FR"))
        let beforeReloadRevision = store.remoteReloadRevision

        var remoteCallbackCount = 0
        store.onActiveScriptUpdatedRemotely = { updated in
            if updated.id == script.id {
                remoteCallbackCount += 1
            }
        }

        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: false)
        XCTAssertEqual(store.activeScript?.pages, ["# Hook\nInitial line."])
        XCTAssertEqual(store.localFileSync.activeWatcherCount, 1)

        // Verify DanteScript JSON never leaks bookmark or filesystem path data
        let encodedScript = try String(data: ScriptLibraryJSONCodec.encode(try XCTUnwrap(store.activeScript)), encoding: .utf8) ?? ""
        XCTAssertFalse(encodedScript.contains(mdURL.path))
        XCTAssertFalse(encodedScript.contains("bookmarkData"))

        // 1. In-place external write -> assert < 1.0s reload
        let clock = ContinuousClock()
        let start1 = clock.now
        let handle = try FileHandle(forWritingTo: mdURL)
        try handle.truncate(atOffset: 0)
        try handle.write(contentsOf: Data("# Hook\nIn-place edit live!\n".utf8))
        try handle.close()

        let reloaded1 = await waitUntil(timeout: 3.0) {
            store.activeScript?.pages == ["# Hook\nIn-place edit live!"]
        }
        let elapsed1 = start1.duration(to: clock.now)
        XCTAssertTrue(reloaded1, "External in-place edit should reflect in Dante")
        XCTAssertLessThan(elapsed1, .seconds(1), "AC-1 requires < 1.0s reload; took \(elapsed1)")

        // 2. First atomic replacement (`Data.write(options: .atomic)`) -> < 1.0s
        let start2 = clock.now
        try Data("# Hook\nAtomic save #1 from Obsidian.\n".utf8).write(to: mdURL, options: .atomic)
        let reloaded2 = await waitUntil(timeout: 3.0) {
            store.activeScript?.pages == ["# Hook\nAtomic save #1 from Obsidian."]
        }
        let elapsed2 = start2.duration(to: clock.now)
        XCTAssertTrue(reloaded2, "First atomic save should reflect in Dante")
        XCTAssertLessThan(elapsed2, .seconds(1), "Atomic save #1 took \(elapsed2)")

        // 3. Second consecutive atomic save via temp file + POSIX rename() -> proves inode re-attachment!
        let start3 = clock.now
        let tmpURL = dir.appendingPathComponent(".episode-42.tmp")
        try Data("# Hook\nAtomic save #2 after re-attach.\n".utf8).write(to: tmpURL)
        XCTAssertEqual(Darwin.rename(tmpURL.path, mdURL.path), 0)
        let reloaded3 = await waitUntil(timeout: 3.0) {
            store.activeScript?.pages == ["# Hook\nAtomic save #2 after re-attach."]
        }
        let elapsed3 = start3.duration(to: clock.now)
        XCTAssertTrue(reloaded3, "Second consecutive atomic save must fire after watcher re-attach")
        XCTAssertLessThan(elapsed3, .seconds(1), "Atomic save #2 took \(elapsed3)")

        // Assert ALL 8 metadata fields preserved untouched!
        let finalScript = try XCTUnwrap(store.activeScript)
        XCTAssertEqual(finalScript.presetID, .shortsReels)
        XCTAssertEqual(finalScript.targetWPM, 185)
        XCTAssertEqual(finalScript.title, "My Custom Script Title")
        XCTAssertEqual(finalScript.folderID, folder.id)
        XCTAssertEqual(finalScript.tags, ["YouTube", "Sponsor"])
        XCTAssertTrue(finalScript.isPinned)
        XCTAssertEqual(finalScript.localeIdentifier, "fr-FR")
        XCTAssertGreaterThan(store.remoteReloadRevision, beforeReloadRevision)
        XCTAssertGreaterThanOrEqual(remoteCallbackCount, 3)
    }

    func testAC1DeferralDuringActivePrompterOrIMEAndConflictOnInlineEdit() async throws {
        let dir = try makeTempDirectory()
        let store = makeIsolatedStore(in: dir)
        let mdURL = dir.appendingPathComponent("deferred.md")
        try Data("Original line.\n".utf8).write(to: mdURL)

        let script = store.createScript(title: "Deferred", pages: [""])
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: false)

        // Defer reloads while rolling / composing IME
        store.localFileSync.isDeferringExternalReloads = true
        try Data("External update during take.\n".utf8).write(to: mdURL, options: .atomic)

        let markedDeferred = await waitUntil(timeout: 2.0) {
            store.localFileSync.viewState(for: script.id)?.isDeferredDuringSession == true
        }
        XCTAssertTrue(markedDeferred)
        XCTAssertEqual(store.activeScript?.pages, ["Original line."])

        // Ending prompter applies the queued update cleanly
        store.localFileSync.isDeferringExternalReloads = false
        let applied = await waitUntil(timeout: 2.0) {
            store.activeScript?.pages == ["External update during take."]
        }
        XCTAssertTrue(applied)
        XCTAssertEqual(store.localFileSync.viewState(for: script.id)?.isDeferredDuringSession, false)
    }

    // MARK: - AC-2: Optional Write-Back, Echo Suppression & Conflict Safety

    func testAC2ReadOnlyModeLeavesDiskUntouchedAndWriteBackPreservesFrontmatterWithoutEchoLoop() async throws {
        let dir = try makeTempDirectory()
        let store = makeIsolatedStore(in: dir)
        let mdURL = dir.appendingPathComponent("obsidian.md")
        let originalDisk = "---\r\nstatus: scripting\r\n---\r\n\r\n# Hook\r\nFirst draft [pause].\r\n"
        var originalBytes = Data([0xEF, 0xBB, 0xBF])
        originalBytes.append(Data(originalDisk.utf8))
        try originalBytes.write(to: mdURL)

        let script = store.createScript(title: "Obsidian Note", pages: [""], presetID: .youtubeStudio, targetWPM: 160)
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: false)

        // 1. Read-only mode: editing Dante must NOT modify disk
        store.updateActivePages(["# Hook\nLocal Dante tweak [smile]."])
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try Data(contentsOf: mdURL), originalBytes, "Read-only watch must never modify disk")
        XCTAssertEqual(store.localFileSync.status(for: script.id), .localChangesPending)

        // 2. Enable Two-Way Write-Back -> writes pending edit preserving frontmatter, BOM & CRLF
        let reloadsBeforeWrite = store.localFileSync.externalReloadCount
        store.localFileSync.setWriteBackEnabled(true, for: script.id)
        let wroteFirst = await waitUntil(timeout: 3.0) {
            store.localFileSync.completedWriteBackCount >= 1
        }
        XCTAssertTrue(wroteFirst)

        let diskAfterFirst = try Data(contentsOf: mdURL)
        let expectedFirst = "---\r\nstatus: scripting\r\n---\r\n\r\n# Hook\r\nLocal Dante tweak [smile].\r\n"
        var expectedFirstBytes = Data([0xEF, 0xBB, 0xBF])
        expectedFirstBytes.append(Data(expectedFirst.utf8))
        XCTAssertEqual(diskAfterFirst, expectedFirstBytes)

        // 3. Edit via updateDictatedPage -> also writes back cleanly with zero echo loop
        let currentPages = try XCTUnwrap(store.activeScript?.pages)
        XCTAssertTrue(
            store.updateDictatedPage(
                scriptID: script.id,
                page: 0,
                replacing: currentPages,
                with: "# Hook\nDictated **final** line [nod]."
            )
        )
        let wroteSecond = await waitUntil(timeout: 3.0) {
            store.localFileSync.completedWriteBackCount >= 2
        }
        XCTAssertTrue(wroteSecond)

        // Allow any kqueue echo from our own write to arrive and be suppressed
        try? await Task.sleep(for: .milliseconds(250))
        XCTAssertEqual(
            store.localFileSync.externalReloadCount,
            reloadsBeforeWrite,
            "Write-back must never trigger an external self-echo reload loop"
        )
        let finalDiskText = try LinkedMarkdownCodec.decode(data: Data(contentsOf: mdURL))
        XCTAssertEqual(finalDiskText.body, "# Hook\nDictated **final** line [nod].")
        XCTAssertEqual(finalDiskText.envelope.encoding, .utf8BOM)
        XCTAssertTrue(finalDiskText.envelope.usesCRLF)
        XCTAssertEqual(finalDiskText.envelope.frontmatterPrefix, "---\nstatus: scripting\n---\n\n")
    }

    func testAC2ConcurrentDivergenceTriggersConflictAndResolvesCleanlyBothWays() async throws {
        let dir = try makeTempDirectory()
        let store = makeIsolatedStore(in: dir)
        let mdURL = dir.appendingPathComponent("conflict.md")
        try Data("---\nowner: creator\n---\n\nBase text.\n".utf8).write(to: mdURL)

        let script = store.createScript(title: "Conflict Test", pages: [""], presetID: .podcastInterview, targetWPM: 145)
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: false)

        // Diverge locally (read-only) AND externally on disk
        store.updateActivePages(["Dante local rewrite one two three."])
        try Data("---\nowner: creator\n---\n\nExternal writer version four five.\n".utf8).write(to: mdURL, options: .atomic)

        let hitConflict = await waitUntil(timeout: 3.0) {
            store.localFileSync.status(for: script.id)?.isConflict == true
        }
        XCTAssertTrue(hitConflict, "Concurrent Dante + disk edits must surface .conflict")
        if case .conflict(let conflict) = store.localFileSync.status(for: script.id) {
            XCTAssertEqual(conflict.diskWordCount, 5)
            XCTAssertEqual(conflict.localWordCount, 6)
        } else {
            XCTFail("Expected .conflict status")
        }

        // Resolve Option 1: Keep Dante & Overwrite Disk (preserving frontmatter!)
        await store.localFileSync.resolveConflictKeepLocal(for: script.id)
        let afterKeepLocal = try LinkedMarkdownCodec.decode(data: Data(contentsOf: mdURL))
        XCTAssertEqual(afterKeepLocal.body, "Dante local rewrite one two three.")
        XCTAssertEqual(afterKeepLocal.envelope.frontmatterPrefix, "---\nowner: creator\n---\n\n")

        // Trigger a second conflict and Resolve Option 2: Use Disk Version (preserving preset/WPM!)
        store.updateActivePages(["Another unsaved local draft."])
        try Data("---\nowner: creator\n---\n\nFresh disk revision.\n".utf8).write(to: mdURL, options: .atomic)
        let hitConflict2 = await waitUntil(timeout: 3.0) {
            store.localFileSync.status(for: script.id)?.isConflict == true
        }
        XCTAssertTrue(hitConflict2)

        await store.localFileSync.resolveConflictUseExternal(for: script.id)
        XCTAssertEqual(store.activeScript?.pages, ["Fresh disk revision."])
        XCTAssertEqual(store.activeScript?.presetID, .podcastInterview)
        XCTAssertEqual(store.activeScript?.targetWPM, 145)
    }

    func testAC2RemoteCloudKitLANMergeNeverAutoWritesBack() async throws {
        let dir = try makeTempDirectory()
        // Short 40ms debounce proves remote merge truly suppresses write-back (not just waiting out debounce!)
        let store = makeIsolatedStore(
            in: dir,
            timing: LocalFileSyncTiming(
                watchDebounce: .milliseconds(30),
                watchMaxWait: .milliseconds(120),
                writeBackDebounce: .milliseconds(40),
                pathRetryDelaysMs: [15, 35, 75]
            )
        )
        let mdURL = dir.appendingPathComponent("remote-guard.md")
        try Data("Original synced text.\n".utf8).write(to: mdURL)

        let script = store.createScript(title: "Remote Guard", pages: [""])
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: true)

        // Simulate remote LAN merge updating the linked script's pages
        var remoteCopy = try XCTUnwrap(store.activeScript)
        remoteCopy.pages = ["Edited on iPhone over LAN."]
        remoteCopy.updatedAt = DanteScript.nextMonotonicTimestamp(after: remoteCopy.syncTimestamp)
        _ = store.mergeFromLAN(remoteScripts: [remoteCopy])

        // Wait far past the 40ms debounce AND run foreground reconcile (P0-1 regression check)
        try? await Task.sleep(for: .milliseconds(220))
        await store.localFileSync.recheckActiveLinkAndWait()
        try? await Task.sleep(for: .milliseconds(120))

        // Security S-6: Remote CloudKit/LAN merge MUST NEVER automatically write back to local disk!
        XCTAssertEqual(store.localFileSync.completedWriteBackCount, 0)
        XCTAssertEqual(
            try String(contentsOf: mdURL, encoding: .utf8),
            "Original synced text.\n",
            "Remote LAN/CloudKit merge must never auto-overwrite local disk"
        )
        XCTAssertEqual(store.localFileSync.status(for: script.id), .localChangesPending)
    }

    func testAC2TerminationFlushSavesDirtyEditsBeforeQuit() async throws {
        let dir = try makeTempDirectory()
        // Long write-back debounce (10s) to prove quit flush saves immediately
        let store = makeIsolatedStore(
            in: dir,
            timing: LocalFileSyncTiming(
                watchDebounce: .milliseconds(30),
                watchMaxWait: .milliseconds(120),
                writeBackDebounce: .seconds(10),
                pathRetryDelaysMs: [15, 35, 75]
            )
        )
        let mdURL = dir.appendingPathComponent("quit-flush.md")
        try Data("Original synced text.\n".utf8).write(to: mdURL)

        let script = store.createScript(title: "Quit Flush", pages: [""])
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: true)

        // Explicit local edit + bounded termination flush writes immediately despite 10s debounce
        store.updateActivePages(["Local edit right before quit."])
        store.flushLinkedFilesForTermination()
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Local edit right before quit.\n")

        let expectedHash = LinkedMarkdownCodec.sha256Hex(Data("Local edit right before quit.\n".utf8))
        // Second termination flush (e.g. window close -> applicationWillTerminate) must preserve post-flush hashes!
        store.flushLinkedFilesForTermination()
        let persistedRecords = LinkedFilePersistence(fileURL: dir.appendingPathComponent("linked-files.json")).load()
        let savedRecord = try XCTUnwrap(persistedRecords.first(where: { $0.scriptID == script.id }))
        XCTAssertEqual(savedRecord.lastSyncedDiskHash, expectedHash)
        XCTAssertEqual(store.localFileSync.record(for: script.id)?.lastSyncedDiskHash, expectedHash)
    }

    func testP0InitialWelcomeScriptLinkAttachesWatcherImmediately() async throws {
        let dir = try makeTempDirectory()
        let store = makeIsolatedStore(in: dir)
        let mdURL = dir.appendingPathComponent("welcome-link.md")
        try Data("Initial linked welcome text.\n".utf8).write(to: mdURL)

        // Link the initially selected welcome script immediately without calling selectScript/createScript first
        let initialID = store.selectedScriptID
        _ = try await store.localFileSync.linkScript(initialID, to: mdURL, writeBackEnabled: false)
        XCTAssertEqual(store.localFileSync.activeWatcherCount, 1)

        try Data("Live edit on initial script.\n".utf8).write(to: mdURL, options: .atomic)
        let reloaded = await waitUntil(timeout: 2.0) {
            store.activeScript?.pages == ["Live edit on initial script."]
        }
        XCTAssertTrue(reloaded)
    }

    func testP1ExternalUndoRevertBackToEarlierVersionReloadsCleanly() async throws {
        let dir = try makeTempDirectory()
        let store = makeIsolatedStore(in: dir)
        let mdURL = dir.appendingPathComponent("undo-revert.md")
        try Data("Version 1.\n".utf8).write(to: mdURL)

        let script = store.createScript(title: "Undo Test", pages: [""])
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: true)

        // Dante writes Version 1 -> Version 2
        store.updateActivePages(["Version 2 from Dante."])
        let wroteV2 = await waitUntil(timeout: 3.0) {
            store.localFileSync.completedWriteBackCount >= 1
        }
        XCTAssertTrue(wroteV2)
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Version 2 from Dante.\n")

        // External editor presses Cmd+Z (reverts disk back to Version 1, then edits to Version 3, then back to Version 2)
        try Data("Version 1.\n".utf8).write(to: mdURL, options: .atomic)
        let revertedToV1 = await waitUntil(timeout: 3.0) {
            store.activeScript?.pages == ["Version 1."]
        }
        XCTAssertTrue(revertedToV1, "External revert to V1 must reload cleanly")

        // Now external editor presses Shift+Cmd+Z (redo back to V2, whose hash matched an older in-flight Dante write!)
        try Data("Version 2 from Dante.\n".utf8).write(to: mdURL, options: .atomic)
        let redoneToV2 = await waitUntil(timeout: 3.0) {
            store.activeScript?.pages == ["Version 2 from Dante."]
        }
        XCTAssertTrue(redoneToV2, "External redo to V2 must not be swallowed by a stale in-flight write hash")
    }

    // MARK: - AC-3: Moved, Trashed, Deleted, Offline & Relocate Recovery

    func testAC3SubfolderMoveTracksFileRefreshesBookmarkAndContinuesLiveSync() async throws {
        let dir = try makeTempDirectory()
        let subDir = dir.appendingPathComponent("Archive", isDirectory: true)
        try FileManager.default.createDirectory(at: subDir, withIntermediateDirectories: true)

        let store = makeIsolatedStore(in: dir)
        let originalURL = dir.appendingPathComponent("vault-note.md")
        let movedURL = subDir.appendingPathComponent("vault-note-renamed.md")
        try Data("Initial vault text.\n".utf8).write(to: originalURL)

        let script = store.createScript(title: "Vault Script", pages: [""], presetID: .keynoteLive, targetWPM: 135)
        _ = try await store.localFileSync.linkScript(script.id, to: originalURL, writeBackEnabled: false)

        // Move file into a different subfolder and rename it on the same volume
        try FileManager.default.moveItem(at: originalURL, to: movedURL)
        await store.localFileSync.recheckActiveLinkAndWait()

        XCTAssertEqual(store.localFileSync.record(for: script.id)?.displayFileName, "vault-note-renamed.md")

        // Edit at new location and verify live sync still reflects in Dante preserving preset/WPM
        try Data("Edited at moved subfolder path.\n".utf8).write(to: movedURL, options: .atomic)
        let syncedAtNewPath = await waitUntil(timeout: 3.0) {
            store.activeScript?.pages == ["Edited at moved subfolder path."]
        }
        XCTAssertTrue(syncedAtNewPath)
        XCTAssertEqual(store.activeScript?.presetID, .keynoteLive)
        XCTAssertEqual(store.activeScript?.targetWPM, 135)
    }

    func testAC3DeletedFileAndPendingWriteDeletePreserveLocalCopyAndRelocateSurfacesConflict() async throws {
        let dir = try makeTempDirectory()
        let store = makeIsolatedStore(in: dir)
        let mdURL = dir.appendingPathComponent("ephemeral.md")
        try Data("Important filming script.\n".utf8).write(to: mdURL)

        let script = store.createScript(title: "Keep Safe", pages: [""], presetID: .shortsReels, targetWPM: 175)
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: true)

        // Trigger pending write-back, then delete the file before debounce finishes
        store.updateActivePages(["Unsaved local tweak."])
        try FileManager.default.removeItem(at: mdURL)

        let becameMissing = await waitUntil(timeout: 3.0) {
            store.localFileSync.status(for: script.id) == .unavailable(.missing)
        }
        XCTAssertTrue(becameMissing)
        // Must NOT recreate the deleted file on disk!
        XCTAssertFalse(FileManager.default.fileExists(atPath: mdURL.path))
        // Script content, preset, and WPM remain intact in Dante
        XCTAssertEqual(store.activeScript?.pages, ["Unsaved local tweak."])
        XCTAssertEqual(store.activeScript?.presetID, .shortsReels)
        XCTAssertEqual(store.activeScript?.targetWPM, 175)

        // Relocate onto a file with different content -> must surface .conflict, never silently overwrite
        let relocatedURL = dir.appendingPathComponent("replacement.md")
        try Data("Replacement content from backup.\n".utf8).write(to: relocatedURL)
        try await store.localFileSync.relocateLink(for: script.id, to: relocatedURL)
        XCTAssertEqual(store.localFileSync.status(for: script.id)?.isConflict, true)
        XCTAssertEqual(store.activeScript?.pages, ["Unsaved local tweak."])

        // Unlink keeps local copy and tears down watcher
        await store.localFileSync.unlinkScript(script.id)
        XCTAssertFalse(store.localFileSync.isLinked(script.id))
        XCTAssertEqual(store.localFileSync.activeWatcherCount, 0)
        XCTAssertEqual(store.activeScript?.pages, ["Unsaved local tweak."])
    }

    func testAC3TrashDetectionReadOnlyAndSandboxParentDirInPlaceFallback() async throws {
        let dir = try makeTempDirectory()

        // 1. Trash path detection (FM-5)
        let simulatedTrashURL = dir.appendingPathComponent(".Trash/trashed.md")
        XCTAssertTrue(LinkedFileBookmarkHelper.isInTrash(simulatedTrashURL))
        XCTAssertTrue(LinkedFileBookmarkHelper.isInTrash(URL(fileURLWithPath: "/Volumes/USB/.Trashes/501/script.md")))

        // 2. Read-only file (0o444) surfaces .unavailable(.readOnly) without losing local edits
        let store = makeIsolatedStore(in: dir)
        let roURL = dir.appendingPathComponent("readonly.md")
        try Data("Read-only text.\n".utf8).write(to: roURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: roURL.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: roURL.path)
        }

        let roScript = store.createScript(title: "RO", pages: [""])
        _ = try await store.localFileSync.linkScript(roScript.id, to: roURL, writeBackEnabled: true)
        store.updateActivePages(["Attempted edit on read-only file."])

        let becameReadOnly = await waitUntil(timeout: 3.0) {
            store.localFileSync.status(for: roScript.id) == .unavailable(.readOnly)
        }
        XCTAssertTrue(becameReadOnly)
        XCTAssertEqual(store.activeScript?.pages, ["Attempted edit on read-only file."])

        // 3. 0o555 parent dir + 0o644 writable file exercises zero-O_TRUNC in-place fallback!
        let lockedParent = dir.appendingPathComponent("sandbox-parent", isDirectory: true)
        try FileManager.default.createDirectory(at: lockedParent, withIntermediateDirectories: true)
        let inPlaceURL = lockedParent.appendingPathComponent("editable.md")
        try Data("Original longer text before shorter edit.\n".utf8).write(to: inPlaceURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: inPlaceURL.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: lockedParent.path)
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: lockedParent.path)
        }

        let io = LinkedFileIO()
        let beforeRead = try io.readFile(at: inPlaceURL, previouslyNonEmpty: false)
        let writeRes = try io.writeFile(
            at: inPlaceURL,
            pages: ["Shorter text."],
            expectedDiskHash: beforeRead.document.diskHash,
            forceOverwrite: false
        )
        XCTAssertFalse(writeRes.didReplaceInode)
        XCTAssertEqual(try String(contentsOf: inPlaceURL, encoding: .utf8), "Shorter text.\n")
    }

    // MARK: - Security Guards, Persistence Across Restart & Lifecycle

    func testSecurityGuardsFIFOAndDirectoryAndSymlinkAndSizeLimitAndSidecarPermissions() async throws {
        let dir = try makeTempDirectory()
        let io = LinkedFileIO()

        // 1. Named pipe (FIFO) must fail immediately via O_NONBLOCK + S_IFREG without blocking!
        let fifoURL = dir.appendingPathComponent("pipe.md")
        XCTAssertEqual(Darwin.mkfifo(fifoURL.path, 0o600), 0)
        XCTAssertThrowsError(try io.readFile(at: fifoURL, previouslyNonEmpty: false)) { err in
            XCTAssertEqual(err as? LinkedFileError, .nonRegularOrUnsafeFile)
        }

        // 2. Directory named `notes.md/` must fail
        let fakeDirURL = dir.appendingPathComponent("notes.md", isDirectory: true)
        try FileManager.default.createDirectory(at: fakeDirURL, withIntermediateDirectories: true)
        XCTAssertThrowsError(try io.readFile(at: fakeDirURL, previouslyNonEmpty: false)) { err in
            XCTAssertEqual(err as? LinkedFileError, .nonRegularOrUnsafeFile)
        }

        // 3. Symlink must fail via O_NOFOLLOW
        let realTarget = dir.appendingPathComponent("real.md")
        try Data("Real target\n".utf8).write(to: realTarget)
        let symlinkURL = dir.appendingPathComponent("link.md")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: realTarget)
        XCTAssertThrowsError(try io.readFile(at: symlinkURL, previouslyNonEmpty: false)) { err in
            XCTAssertEqual(err as? LinkedFileError, .nonRegularOrUnsafeFile)
        }

        // 4. Exact 4 MiB succeeds; 4 MiB + 1 byte is rejected
        let exactURL = dir.appendingPathComponent("exact4mb.md")
        try Data(repeating: 0x61, count: LinkedMarkdownCodec.maxLinkedFileBytes).write(to: exactURL)
        _ = try io.readFile(at: exactURL, previouslyNonEmpty: false)

        let overURL = dir.appendingPathComponent("over4mb.md")
        try Data(repeating: 0x61, count: LinkedMarkdownCodec.maxLinkedFileBytes + 1).write(to: overURL)
        XCTAssertThrowsError(try io.readFile(at: overURL, previouslyNonEmpty: false)) { err in
            XCTAssertEqual(err as? LinkedFileError, .fileTooLarge(maxBytes: LinkedMarkdownCodec.maxLinkedFileBytes))
        }

        // 5. Sidecar persistence enforces 0o600 permissions and handles corrupt/partial JSON lossily
        let sidecarURL = dir.appendingPathComponent("sec-linked-files.json")
        let persistence = LinkedFilePersistence(fileURL: sidecarURL)
        let validRec = LinkedScriptFileRecord(
            scriptID: UUID(),
            bookmarkData: Data([1, 2, 3, 4]),
            displayFileName: "ok.md",
            lastKnownParentDisplay: "~",
            writeBackEnabled: true,
            lastSyncedDiskHash: "abc",
            lastSyncedLocalHash: "def"
        )
        XCTAssertTrue(persistence.save([validRec]))
        let attrs = try FileManager.default.attributesOfItem(atPath: sidecarURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)

        // Corrupt sidecar recovers gracefully to []
        let corruptURL = dir.appendingPathComponent("corrupt.json")
        try Data("{not valid json".utf8).write(to: corruptURL)
        XCTAssertEqual(LinkedFilePersistence(fileURL: corruptURL).load(), [])
    }

    func testPersistenceAcrossRestartOfflineDivergenceAndScriptLifecycleGuards() async throws {
        let dir = try makeTempDirectory()
        let mdURL = dir.appendingPathComponent("persistent.md")
        try Data("Version 1.\n".utf8).write(to: mdURL)

        // Session 1: link & save
        let store1 = makeIsolatedStore(in: dir)
        let script = store1.createScript(title: "Persistent", pages: [""], presetID: .youtubeStudio, targetWPM: 155)
        _ = try await store1.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: true)
        await store1.localFileSync.stopAllWatchers()

        // Modify disk while Dante is closed!
        try Data("Version 2 while closed.\n".utf8).write(to: mdURL, options: .atomic)

        // Session 2: relaunch against the same temp library + linked-files.json
        let store2 = makeIsolatedStore(in: dir)
        store2.selectScript(try XCTUnwrap(store2.scripts.first(where: { $0.id == script.id })))
        await store2.localFileSync.recheckActiveLinkAndWait()

        XCTAssertEqual(store2.activeScript?.pages, ["Version 2 while closed."])
        XCTAssertEqual(store2.localFileSync.record(for: script.id)?.writeBackEnabled, true)

        // Duplicate-target guard: another script cannot link to the same canonical file
        let other = store2.createScript(title: "Second Script", pages: ["Other"])
        do {
            _ = try await store2.localFileSync.linkScript(other.id, to: mdURL, writeBackEnabled: false)
            XCTFail("Expected duplicateTarget error")
        } catch let err as LinkedFileError {
            XCTAssertEqual(err, .duplicateTarget(existingScriptID: script.id))
        }

        // Duplicate script must NOT copy the file link
        let duplicate = try XCTUnwrap(store2.duplicateScript(id: script.id))
        XCTAssertFalse(store2.localFileSync.isLinked(duplicate.id))
        store2.updateActivePages(["Edited duplicate should not touch disk."])
        try? await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Version 2 while closed.\n")

        // Deleting a linked script removes its link and leaves the disk file intact!
        store2.deleteScript(id: script.id)
        let unlinkedOnDelete = await waitUntil(timeout: 2.0) {
            !store2.localFileSync.isLinked(script.id)
        }
        XCTAssertTrue(unlinkedOnDelete)
        XCTAssertTrue(FileManager.default.fileExists(atPath: mdURL.path))
        XCTAssertEqual(try String(contentsOf: mdURL, encoding: .utf8), "Version 2 while closed.\n")
    }

    func testModePreservationSymlinkBookmarkRejectionRecheckNoChurnAndVolumeUnmount() async throws {
        let dir = try makeTempDirectory()
        let io = LinkedFileIO()

        // 1. Atomic write-back preserves restrictive 0o600 permissions (P1-9)
        let secretURL = dir.appendingPathComponent("private-script.md")
        try Data("Confidential draft.\n".utf8).write(to: secretURL)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: secretURL.path)
        let initialRead = try io.readFile(at: secretURL, previouslyNonEmpty: false)
        _ = try io.writeFile(
            at: secretURL,
            pages: ["Updated confidential draft."],
            expectedDiskHash: initialRead.document.diskHash,
            forceOverwrite: false
        )
        let modeAfter = ((try FileManager.default.attributesOfItem(atPath: secretURL.path)[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777
        XCTAssertEqual(modeAfter, 0o600, "Atomic write-back must preserve 0o600 permissions")

        // 2. createBookmark rejects symlinks (SEC-2)
        let symlinkURL = dir.appendingPathComponent("symlink-bookmark.md")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: secretURL)
        XCTAssertThrowsError(try LinkedFileBookmarkHelper.createBookmark(for: symlinkURL)) { err in
            XCTAssertEqual(err as? LinkedFileError, .nonRegularOrUnsafeFile)
        }

        // 3. Case-insensitive App Support guard (SEC-5)
        if let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            let mixedCase = appSupport.appendingPathComponent("Textream", isDirectory: true).appendingPathComponent("scripts.md")
            let upperCase = URL(fileURLWithPath: mixedCase.path.uppercased())
            XCTAssertTrue(LinkedFileBookmarkHelper.isInsideInternalAppSupport(mixedCase))
            XCTAssertTrue(LinkedFileBookmarkHelper.isInsideInternalAppSupport(upperCase))
        }

        // 4. Recheck on unchanged file does NOT churn/recreate watcher; volume unmount detaches watcher cleanly (P2-7)
        let scriptsURL = dir.appendingPathComponent("churn-scripts.json")
        let sidecarURL = dir.appendingPathComponent("churn-linked.json")
        let watcherCreateCounter = OSAllocatedUnfairLock(initialState: 0)
        let coordinator = LocalFileSyncCoordinator(
            persistence: LinkedFilePersistence(fileURL: sidecarURL),
            fileIO: io,
            watcherFactory: { url, debounce, maxWait, onEvent in
                watcherCreateCounter.withLock { $0 += 1 }
                return await LocalFileWatchHandle.makeDefaultWatcher(
                    url: url,
                    debounce: debounce,
                    maxWait: maxWait,
                    onEvent: onEvent
                )
            },
            timing: LocalFileSyncTiming(
                watchDebounce: .milliseconds(30),
                watchMaxWait: .milliseconds(120),
                writeBackDebounce: .milliseconds(60),
                pathRetryDelaysMs: [15, 35, 75]
            )
        )
        let store = ScriptLibraryStore(
            persistence: ScriptLibraryPersistence(fileURL: scriptsURL),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            notifyService: false,
            localFileSync: coordinator
        )
        addTeardownBlock {
            await coordinator.stopAllWatchers()
        }

        let script = store.createScript(title: "No Churn", pages: [""])
        _ = try await coordinator.linkScript(script.id, to: secretURL, writeBackEnabled: false)
        let countAfterLink = watcherCreateCounter.withLock { $0 }
        XCTAssertEqual(coordinator.activeWatcherCount, 1)

        await coordinator.recheckActiveLinkAndWait()
        await coordinator.recheckActiveLinkAndWait()
        XCTAssertEqual(watcherCreateCounter.withLock { $0 }, countAfterLink, "Foreground recheck must not churn healthy watcher")

        // Unmounting the volume containing the linked file detaches the watcher without losing script content
        let volumeURL = (try? secretURL.resourceValues(forKeys: [.volumeURLKey]).volume) ?? URL(fileURLWithPath: "/")
        await coordinator.handleVolumeWillUnmount(volumeURL: volumeURL)
        XCTAssertEqual(coordinator.activeWatcherCount, 0)
        XCTAssertEqual(store.activeScript?.pages, ["Updated confidential draft."])
    }

    func testCloudOfflinePlaceholderAndConcurrentToggleUnlinkRaceSafety() async throws {
        let dir = try makeTempDirectory()
        let mdURL = dir.appendingPathComponent("cloud-and-race.md")
        try Data("Initial cloud text.\n".utf8).write(to: mdURL)

        let mockIO = MockControllableLinkedFileIO()
        let store = makeIsolatedStore(in: dir, fileIO: mockIO)
        let script = store.createScript(title: "Cloud & Race", pages: [""])
        _ = try await store.localFileSync.linkScript(script.id, to: mdURL, writeBackEnabled: false)

        // 1. Offline iCloud stub surfaces .unavailable(.offline) and retryLink triggers download request (P2-1)
        mockIO.simulateOfflineOnNextProbe = true
        await store.localFileSync.recheckActiveLinkAndWait()
        XCTAssertEqual(store.localFileSync.status(for: script.id), .unavailable(.offline))
        XCTAssertEqual(mockIO.downloadRequestCount, 0)

        await store.localFileSync.retryLink(for: script.id)
        XCTAssertGreaterThanOrEqual(mockIO.downloadRequestCount, 1)

        mockIO.simulateOfflineOnNextProbe = false
        await store.localFileSync.retryLink(for: script.id)
        if case .synced = store.localFileSync.status(for: script.id) {
            // Expected
        } else {
            XCTFail("Expected .synced after retryLink, got \(String(describing: store.localFileSync.status(for: script.id)))")
        }

        // 2. Toggle writeBackEnabled while a slow read is in flight -> toggle MUST survive (P1-2)
        mockIO.readDelayMs = 150
        try Data("Slow external edit.\n".utf8).write(to: mdURL, options: .atomic)
        let recheckTask = Task { @MainActor in
            await store.localFileSync.recheckActiveLinkAndWait()
        }
        try? await Task.sleep(for: .milliseconds(35))
        store.localFileSync.setWriteBackEnabled(true, for: script.id)
        await recheckTask.value
        XCTAssertEqual(
            store.localFileSync.record(for: script.id)?.writeBackEnabled,
            true,
            "writeBackEnabled toggled during in-flight I/O must never be clobbered"
        )

        // 3. Unlink while a slow read is in flight -> record MUST NOT resurrect (P1-2)
        mockIO.readDelayMs = 150
        let slowRecheck = Task { @MainActor in
            await store.localFileSync.recheckActiveLinkAndWait()
        }
        try? await Task.sleep(for: .milliseconds(35))
        await store.localFileSync.unlinkScript(script.id)
        await slowRecheck.value
        XCTAssertFalse(store.localFileSync.isLinked(script.id), "Unlink during slow I/O must never resurrect record")
        XCTAssertEqual(store.localFileSync.activeWatcherCount, 0)
    }
}

private nonisolated struct MockControllableLinkedFileIO: LinkedFileIOServicing, Sendable {
    private nonisolated struct MutableState: Sendable {
        var simulateOffline = false
        var readDelayMs = 0
        var downloadRequests = 0
    }

    private let base = LinkedFileIO()
    private let state = OSAllocatedUnfairLock(initialState: MutableState())

    var simulateOfflineOnNextProbe: Bool {
        get { state.withLock { $0.simulateOffline } }
        nonmutating set { state.withLock { $0.simulateOffline = newValue } }
    }

    var readDelayMs: Int {
        get { state.withLock { $0.readDelayMs } }
        nonmutating set { state.withLock { $0.readDelayMs = newValue } }
    }

    var downloadRequestCount: Int {
        state.withLock { $0.downloadRequests }
    }

    func createBookmark(for url: URL) throws -> Data {
        try base.createBookmark(for: url)
    }

    func resolveBookmark(_ data: Data) throws -> LinkedFileResolvedBookmark {
        try base.resolveBookmark(data)
    }

    func probeFile(at url: URL) throws -> LinkedFileMetadataProbe {
        let probe = try base.probeFile(at: url)
        if simulateOfflineOnNextProbe {
            return LinkedFileMetadataProbe(stat: probe.stat, isOfflineInCloud: true)
        }
        return probe
    }

    func readFile(at url: URL, previouslyNonEmpty: Bool) throws -> LinkedFileReadResult {
        if simulateOfflineOnNextProbe {
            throw LinkedFileError.fileOfflineInCloud
        }
        let delay = readDelayMs
        if delay > 0 {
            Thread.sleep(forTimeInterval: Double(delay) / 1000.0)
        }
        return try base.readFile(at: url, previouslyNonEmpty: previouslyNonEmpty)
    }

    func writeFile(
        at url: URL,
        pages: [String],
        expectedDiskHash: String?,
        forceOverwrite: Bool
    ) throws -> LinkedFileWriteResult {
        try base.writeFile(at: url, pages: pages, expectedDiskHash: expectedDiskHash, forceOverwrite: forceOverwrite)
    }

    func isInTrash(_ url: URL) -> Bool {
        base.isInTrash(url)
    }

    func requestCloudDownload(at url: URL) {
        state.withLock { $0.downloadRequests += 1 }
    }
}

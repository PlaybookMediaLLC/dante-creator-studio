//
//  LocalFileSyncIOSTests.swift
//  TextreamiOSTests
//
//  iOS Swift Testing (`@Suite` / `@Test`) suite verifying Issue #42 parity:
//  AppModel active & inactive external reload, `isSynchronizingLibrary` no-echo
//  guard, `selectedPageIndex` clamping, all 4 local page mutation paths,
//  conflict resolution, missing fallback, background teardown (`0xdead10cc`
//  safety), and off-MainActor Swift 6 `nonisolated` codec/IO safety.
//

import Foundation
import Testing
@testable import TextreamiOS

@Suite("Local Markdown File Sync (iOS — Issue #42)")
struct LocalFileSyncIOSTests {

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-ios-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    @MainActor
    private func makeIsolatedModel(in dir: URL) -> AppModel {
        let suiteName = "dante.ios.sync.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let scriptsURL = dir.appendingPathComponent("scripts.json")
        let sidecarURL = dir.appendingPathComponent("linked-files.json")
        let coordinator = LocalFileSyncCoordinator(
            persistence: LinkedFilePersistence(fileURL: sidecarURL),
            timing: LocalFileSyncTiming(
                watchDebounce: .milliseconds(30),
                watchMaxWait: .milliseconds(120),
                writeBackDebounce: .milliseconds(60),
                pathRetryDelaysMs: [15, 35, 75]
            )
        )
        return AppModel(
            defaults: defaults,
            filePersistence: ScriptLibraryPersistence(fileURL: scriptsURL),
            syncCoordinator: ScriptSyncCoordinator(transport: InMemoryScriptSyncTransport()),
            localFileSync: coordinator
        )
    }

    @MainActor
    private func waitUntil(
        timeout: TimeInterval = 4.0,
        condition: @MainActor () -> Bool
    ) async -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(15))
        }
        return condition()
    }

    @Test("Off-MainActor nonisolated codec, I/O, and sidecar persistence (Swift 6)")
    nonisolated func offMainActorCodecAndIO() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("dante-ios-nonisolated-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let fileURL = dir.appendingPathComponent("note.md")
        let raw = "---\ntitle: Mobile\n---\n\n# Hook\nHello [smile] world!\n"
        try Data(raw.utf8).write(to: fileURL)

        let io = LinkedFileIO()
        let readResult = try io.readFile(at: fileURL, previouslyNonEmpty: false)
        #expect(readResult.document.body == "# Hook\nHello [smile] world!")
        #expect(readResult.document.envelope.frontmatterPrefix == "---\ntitle: Mobile\n---\n\n")

        let writeResult = try io.writeFile(
            at: fileURL,
            pages: ["# Hook\nUpdated on iOS [pause]."],
            expectedDiskHash: readResult.document.diskHash,
            forceOverwrite: false
        )
        #expect(writeResult.newDiskHash != readResult.document.diskHash)

        let persisted = try String(contentsOf: fileURL, encoding: .utf8)
        #expect(persisted == "---\ntitle: Mobile\n---\n\n# Hook\nUpdated on iOS [pause].\n")
    }

    @Test("AC-1 & AC-2: AppModel live external reload preserves preset/WPM and optional write-back works without echo")
    @MainActor
    func appModelLiveReloadAndOptionalWriteBack() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = makeIsolatedModel(in: dir)
        let mdURL = dir.appendingPathComponent("ios-script.md")
        try Data("---\nproject: reels\n---\n\n# Hook\nInitial mobile line.\n".utf8).write(to: mdURL)

        let created = model.createNewScript(
            title: "Mobile Reel",
            text: "",
            presetID: .shortsReels,
            targetWPM: 170
        )
        try await model.linkExistingScript(scriptID: created.id, to: mdURL, writeBackEnabled: false)
        #expect(model.script == "# Hook\nInitial mobile line.")
        #expect(model.activeScript?.presetID == .shortsReels)
        #expect(model.activeScript?.targetWPM == 170)

        // External atomic edit reflects live into both model.script and activeScript.pages
        try Data("---\nproject: reels\n---\n\n# Hook\nUpdated externally!\n".utf8).write(to: mdURL, options: .atomic)
        let reloaded = await waitUntil {
            model.script == "# Hook\nUpdated externally!"
        }
        #expect(reloaded)
        #expect(model.activeScript?.presetID == .shortsReels)
        #expect(model.activeScript?.targetWPM == 170)

        // Read-only edit leaves disk untouched
        model.script = "# Hook\nEdited in iOS editor."
        try? await Task.sleep(for: .milliseconds(120))
        let diskWhileReadOnly = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(diskWhileReadOnly.contains("Updated externally!"))

        // Enable write-back -> flushes cleanly preserving frontmatter without echo reload loop
        let reloadsBefore = model.localFileSync.externalReloadCount
        model.localFileSync.setWriteBackEnabled(true, for: created.id)
        let wrote = await waitUntil {
            model.localFileSync.completedWriteBackCount >= 1
        }
        #expect(wrote)
        try? await Task.sleep(for: .milliseconds(150))
        #expect(model.localFileSync.externalReloadCount == reloadsBefore)
        #expect(try String(contentsOf: mdURL, encoding: .utf8) == "---\nproject: reels\n---\n\n# Hook\nEdited in iOS editor.\n")

        // Create another script so `created` is NOT at index 0, then re-select `created` (RC-5 regression!)
        _ = model.createNewScript(title: "Newer Script", text: "Top of list")
        if let target = model.scripts.first(where: { $0.id == created.id }) {
            model.selectScript(target)
        }
        model.addPage(text: "Second page line.")
        let wrotePage2 = await waitUntil {
            model.localFileSync.completedWriteBackCount >= 2
        }
        #expect(wrotePage2)
        let joinedDisk = try String(contentsOf: mdURL, encoding: .utf8)
        #expect(joinedDisk.contains("Second page line."))

        // updatePages & removePage also propagate cleanly
        model.updatePages(["Page one edited.", "Page two edited."])
        let wroteUpdatedPages = await waitUntil {
            model.localFileSync.completedWriteBackCount >= 3
        }
        #expect(wroteUpdatedPages)
        #expect(try String(contentsOf: mdURL, encoding: .utf8).contains("Page two edited."))

        model.removePage(at: 1)
        let wroteRemovedPage = await waitUntil {
            model.localFileSync.completedWriteBackCount >= 4
        }
        #expect(wroteRemovedPage)
        #expect(!(try String(contentsOf: mdURL, encoding: .utf8).contains("Page two edited.")))

        // External reload collapsing back to single page clamps selectedPageIndex safely
        model.addPage(text: "Temp page")
        let wroteTempPage = await waitUntil {
            model.localFileSync.completedWriteBackCount >= 5
        }
        #expect(wroteTempPage)
        #expect(model.selectedPageIndex == 1)
        model.localFileSync.setWriteBackEnabled(false, for: created.id)
        try Data("---\nproject: reels\n---\n\nBack to single page.\n".utf8).write(to: mdURL, options: .atomic)
        let clamped = await waitUntil {
            model.script == "Back to single page." && model.selectedPageIndex == 0
        }
        #expect(clamped)

        await model.localFileSync.stopAllWatchers()
    }

    @Test("P0-2, Conflict Resolution & Inactive Script Reload on iOS")
    @MainActor
    func initialScriptLinkConflictResolutionAndInactiveReload() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = makeIsolatedModel(in: dir)
        let mdURL = dir.appendingPathComponent("ios-initial.md")
        try Data("Initial iOS linked line.\n".utf8).write(to: mdURL)

        // P0-2: Link initially selected welcome script right after init -> watcher attaches immediately
        let initialID = model.selectedScriptID
        try await model.linkExistingScript(scriptID: initialID, to: mdURL, writeBackEnabled: false)
        #expect(model.localFileSync.activeWatcherCount == 1)

        // Diverge locally and on disk -> .conflict -> resolve Use Disk
        model.script = "Local iOS unsaved draft."
        try Data("External desktop edit.\n".utf8).write(to: mdURL, options: .atomic)
        let hitConflict = await waitUntil {
            model.localFileSync.status(for: initialID)?.isConflict == true
        }
        #expect(hitConflict)
        await model.localFileSync.resolveConflictUseExternal(for: initialID)
        #expect(model.script == "External desktop edit.")

        // Switch to another script, edit disk while inactive, switch back -> reloads cleanly
        let other = model.createNewScript(title: "Other", text: "Other script")
        #expect(model.selectedScriptID == other.id)
        try Data("Edited while inactive on iOS.\n".utf8).write(to: mdURL, options: .atomic)
        if let first = model.scripts.first(where: { $0.id == initialID }) {
            model.selectScript(first)
        }
        await model.localFileSync.recheckActiveLinkAndWait()
        #expect(model.script == "Edited while inactive on iOS.")

        await model.localFileSync.stopAllWatchers()
    }

    @Test("AC-3: Missing file preserves local copy, background teardown closes watcher, and delete leaves disk intact")
    @MainActor
    func missingFallbackBackgroundTeardownAndDeleteSafety() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let model = makeIsolatedModel(in: dir)
        let mdURL = dir.appendingPathComponent("offline.md")
        try Data("Saved iOS copy.\n".utf8).write(to: mdURL)

        let linked = try await model.linkNewScript(from: mdURL, writeBackEnabled: true)
        #expect(model.localFileSync.activeWatcherCount == 1)

        // Background suspension flushes and tears down watcher fd (0xdead10cc safety)
        await model.localFileSync.handleEnterBackground()
        #expect(model.localFileSync.activeWatcherCount == 0)

        // Delete disk file and re-check -> graceful .missing preserving local script
        try FileManager.default.removeItem(at: mdURL)
        await model.localFileSync.recheckActiveLinkAndWait()
        #expect(model.localFileSync.status(for: linked.id) == .unavailable(.missing))
        #expect(model.script == "Saved iOS copy.")

        // Recreate file, re-link another script, duplicate (unlinked), and delete (leaves disk intact)
        try Data("Keep on disk.\n".utf8).write(to: mdURL)
        await model.localFileSync.unlinkScript(linked.id)
        let second = try await model.linkNewScript(from: mdURL, writeBackEnabled: true)
        let dup = model.duplicateScript(scriptID: second.id)
        #expect(dup != nil)
        if let dup {
            #expect(!model.localFileSync.isLinked(dup.id))
        }
        model.deleteScript(scriptID: second.id)
        let cleaned = await waitUntil { !model.localFileSync.isLinked(second.id) }
        #expect(cleaned)
        #expect(FileManager.default.fileExists(atPath: mdURL.path))

        await model.localFileSync.stopAllWatchers()
    }

    @Test("Follow-Up #1 & #3: Off-MainActor heading split & conflict diff engine (Swift 6)")
    nonisolated func offMainActorHeadingSplitAndDiffEngine() {
        let body = """
        # Hook
        Opening sentence.

        ```md
        # Not a heading inside fence
        ```

        # Outro
        Closing line.
        """
        let projected = LinkedMarkdownCodec.projectBodyToPages(body, splitOnHeadings: true)
        #expect(projected.pages.count == 2)
        #expect(projected.pageTitles == ["Hook", "Outro"])
        #expect(LinkedMarkdownCodec.canonicalBody(fromPages: projected.pages) == body)

        let diff = LinkedScriptDiffEngine.makeSnapshot(
            scriptID: UUID(),
            displayFileName: "reel.md",
            localPages: ["# Hook\nLocal line.\n# Outro\nSame."],
            diskBody: "# Hook\nDisk line.\n# Outro\nSame.\nExtra disk line.",
            diskHash: "h1",
            diskModifiedAt: nil
        )
        #expect(diff.modifiedCount == 1)
        #expect(diff.diskOnlyCount == 1)
        #expect(diff.localOnlyCount == 0)
        #expect(!diff.wasTruncated)
    }

    @Test("Follow-Up #1, #2, #3: iOS heading split sync, NSFilePresenter bridge, and conflict diff snapshot")
    @MainActor
    func iosFollowUpsHeadingSplitPresenterAndConflictDiff() async throws {
        let dir = try makeTempDir()
        defer { try? FileManager.default.removeItem(at: dir) }

        let mdURL = dir.appendingPathComponent("ios-followups.md")
        try Data("# Hook\nFirst mobile beat.\n\n# Body\nMain talking point.\n".utf8).write(to: mdURL)

        let model = makeIsolatedModel(in: dir)
        let linked = try await model.linkNewScript(from: mdURL, writeBackEnabled: false)
        #expect(model.activePages.count == 1)

        // Enable splitOnHeadings -> splits live into 2 pages with titles
        model.localFileSync.setSplitOnHeadings(true, for: linked.id)
        #expect(model.activePages.count == 2)
        #expect(model.activeScript?.pageTitles == ["Hook", "Body"])

        // Create conflict and verify loadConflictDiffSnapshot + localPagesOverride
        model.script = "# Hook\nEdited in iOS."
        try Data("# Hook\nEdited on desktop.\n\n# Body\nMain talking point.\n".utf8).write(to: mdURL, options: .atomic)
        let hitConflict = await waitUntil {
            model.localFileSync.status(for: linked.id)?.isConflict == true
        }
        #expect(hitConflict)

        let snapshot = await model.localFileSync.loadConflictDiffSnapshot(
            for: linked.id,
            localPagesOverride: ["# Hook\nUnsaved modal draft.", "# Body\nMain talking point."]
        )
        #expect(snapshot?.modifiedCount == 1)
        #expect(snapshot?.rows.first(where: { $0.kind == .modified })?.localText == "Unsaved modal draft.")

        // Exercise NSFilePresenter handle lifecycle directly on iOS
        let presenter = LocalFilePresenterHandle()
        let started = await presenter.start(
            url: mdURL,
            debounce: .milliseconds(25),
            maxWait: .milliseconds(100),
            onEvent: { _ in }
        )
        #expect(started)
        #expect(await presenter.isActivelyRegistered)
        let delErr = await presenter.triggerAccommodateDeletionForTesting()
        #expect(delErr == nil)
        await presenter.stop()
        #expect(!(await presenter.isActivelyRegistered))

        await model.localFileSync.stopAllWatchers()
    }
}

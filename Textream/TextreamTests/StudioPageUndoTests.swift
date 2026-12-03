//
//  StudioPageUndoTests.swift
//  TextreamTests
//
//  Unit tests for Issue #146 D2 (PR-1.2):
//  - Delete & undo/redo at first, middle, and last page indices preserving title, position, and readPages.
//  - Sparse `pageTitles` safety (no out-of-bounds crash when `pageTitles.count < pages.count`).
//  - Cross-script & external-file scope invalidation preventing `⌘Z` corruption.
//  - Single-page guard (`pages.count > 1`).
//  - Bounded snapshot count (`<= 25`) and retained byte cap (`<= 4 MB`).
//

import XCTest
@testable import Textream

final class StudioPageUndoTests: XCTestCase {

    func testDeleteAndRestorePageAtBeginningMiddleAndEndPreservesTitleAndReadPages() {
        let scriptID = UUID()
        let scope = ActiveDocumentScope.library(scriptID)

        for targetIndex in [0, 1, 2] {
            var pages = ["Intro text", "Main body", "Outro CTA"]
            var pageTitles = ["Intro", "Body", "Outro"]
            var currentPageIndex = targetIndex
            var readPages: Set<Int> = [0, 2]
            var stack = StudioPageUndoStack()

            let snapshot = StudioPageUndoStack.removePage(
                at: targetIndex,
                pages: &pages,
                pageTitles: &pageTitles,
                currentPageIndex: &currentPageIndex,
                readPages: &readPages,
                scope: scope,
                remoteReloadRevision: 1
            )
            XCTAssertNotNil(snapshot)
            XCTAssertEqual(pages.count, 2)
            XCTAssertEqual(pageTitles.count, 2)

            stack.pushDeletedPage(snapshot!)
            XCTAssertTrue(stack.hasUndo(for: scope, remoteReloadRevision: 1))

            let popped = stack.popUndo(for: scope, remoteReloadRevision: 1)
            XCTAssertEqual(popped, snapshot)
            StudioPageUndoStack.restorePage(
                popped!,
                pages: &pages,
                pageTitles: &pageTitles,
                currentPageIndex: &currentPageIndex,
                readPages: &readPages
            )

            XCTAssertEqual(pages, ["Intro text", "Main body", "Outro CTA"])
            XCTAssertEqual(pageTitles, ["Intro", "Body", "Outro"])
            XCTAssertEqual(currentPageIndex, targetIndex)
            XCTAssertEqual(readPages, [0, 2])
        }
    }

    func testSparsePageTitlesNeverCrashesOnRestore() {
        let scope = ActiveDocumentScope.library(UUID())
        var pages = ["Page 1", "Page 2", "Page 3"]
        var pageTitles = ["Only First"]
        var currentPageIndex = 2
        var readPages: Set<Int> = []

        let snapshot = StudioPageUndoStack.removePage(
            at: 2,
            pages: &pages,
            pageTitles: &pageTitles,
            currentPageIndex: &currentPageIndex,
            readPages: &readPages,
            scope: scope,
            remoteReloadRevision: 0
        )
        XCTAssertNotNil(snapshot)
        XCTAssertEqual(pages, ["Page 1", "Page 2"])
        XCTAssertEqual(pageTitles, ["Only First"])

        StudioPageUndoStack.restorePage(
            snapshot!,
            pages: &pages,
            pageTitles: &pageTitles,
            currentPageIndex: &currentPageIndex,
            readPages: &readPages
        )
        XCTAssertEqual(pages, ["Page 1", "Page 2", "Page 3"])
        XCTAssertEqual(pageTitles.count, 3)
        XCTAssertEqual(pageTitles[0], "Only First")
        XCTAssertEqual(pageTitles[2], "")
    }

    func testCrossScriptExternalFileAndRemoteReloadInvalidateUndo() {
        let scriptA = ActiveDocumentScope.library(UUID())
        let scriptB = ActiveDocumentScope.library(UUID())
        let externalFile = ActiveDocumentScope.externalFile(URL(fileURLWithPath: "/tmp/external.dante"))

        var pages = ["A1", "A2"]
        var titles: [String] = []
        var idx = 1
        var read: Set<Int> = []
        var stack = StudioPageUndoStack()

        let snap = StudioPageUndoStack.removePage(
            at: 1,
            pages: &pages,
            pageTitles: &titles,
            currentPageIndex: &idx,
            readPages: &read,
            scope: scriptA,
            remoteReloadRevision: 3
        )!
        stack.pushDeletedPage(snap)

        // Switching script invalidates undo
        XCTAssertFalse(stack.hasUndo(for: scriptB, remoteReloadRevision: 3))
        XCTAssertNil(stack.popUndo(for: scriptB, remoteReloadRevision: 3))
        XCTAssertFalse(stack.hasUndo(for: scriptA, remoteReloadRevision: 3))

        // Remote reload revision mismatch invalidates undo
        stack.pushDeletedPage(snap)
        XCTAssertNil(stack.popUndo(for: scriptA, remoteReloadRevision: 4))

        // External file mismatch invalidates undo
        stack.pushDeletedPage(snap)
        XCTAssertNil(stack.popUndo(for: externalFile, remoteReloadRevision: 3))
    }

    func testCannotDeleteSingleRemainingPage() {
        let scope = ActiveDocumentScope.library(UUID())
        var pages = ["Only page"]
        var titles = ["Sole"]
        var idx = 0
        var read: Set<Int> = []

        let snap = StudioPageUndoStack.removePage(
            at: 0,
            pages: &pages,
            pageTitles: &titles,
            currentPageIndex: &idx,
            readPages: &read,
            scope: scope,
            remoteReloadRevision: 0
        )
        XCTAssertNil(snap)
        XCTAssertEqual(pages, ["Only page"])
    }

    func testUndoStackEnforcesCountAndMemoryCaps() {
        let scope = ActiveDocumentScope.library(UUID())
        var stack = StudioPageUndoStack()

        for i in 0..<40 {
            stack.pushDeletedPage(
                DeletedPageSnapshot(
                    scope: scope,
                    remoteReloadRevision: 0,
                    index: 0,
                    text: "Page \(i)",
                    hadExplicitTitle: false,
                    title: "",
                    previousPageTitlesCount: 0,
                    previousCurrentPageIndex: 0,
                    previousReadPages: []
                )
            )
        }
        XCTAssertEqual(stack.undoSnapshots.count, StudioPageUndoStack.maxSnapshots)

        // Large 1.5 MB snapshots evict oldest to stay <= 4 MB
        let largeChunk = String(repeating: "a", count: 1_500_000)
        for i in 0..<5 {
            stack.pushDeletedPage(
                DeletedPageSnapshot(
                    scope: scope,
                    remoteReloadRevision: 0,
                    index: i,
                    text: largeChunk,
                    hadExplicitTitle: false,
                    title: "",
                    previousPageTitlesCount: 0,
                    previousCurrentPageIndex: 0,
                    previousReadPages: []
                )
            )
        }
        XCTAssertLessThanOrEqual(stack.totalRetainedBytes, StudioPageUndoStack.maxRetainedBytes)
    }
}

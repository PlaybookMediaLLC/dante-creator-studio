//
//  StudioPageUndoStack.swift
//  Dante for Creators
//
//  Scoped, memory-bounded page-deletion undo/redo value model (`#146` D2).
//  Prevents cross-script `⌘Z` corruption, sparse `pageTitles` index crashes,
//  and unbounded text retention across script switches or remote reloads.
//

import Foundation

enum ActiveDocumentScope: Equatable, Sendable {
    case library(UUID)
    case externalFile(URL)
}

struct DeletedPageSnapshot: Equatable, Sendable {
    let scope: ActiveDocumentScope
    let remoteReloadRevision: Int
    let index: Int
    let text: String
    let hadExplicitTitle: Bool
    let title: String
    let previousPageTitlesCount: Int
    let previousCurrentPageIndex: Int
    let previousReadPages: Set<Int>

    var estimatedUTF8Bytes: Int {
        text.utf8.count + title.utf8.count
    }
}

struct StudioPageUndoStack: Equatable, Sendable {
    static let maxSnapshots = 25
    static let maxRetainedBytes = 4 * 1024 * 1024

    private(set) var undoSnapshots: [DeletedPageSnapshot] = []
    private(set) var redoSnapshots: [DeletedPageSnapshot] = []

    var totalRetainedBytes: Int {
        undoSnapshots.reduce(0) { $0 + $1.estimatedUTF8Bytes }
            + redoSnapshots.reduce(0) { $0 + $1.estimatedUTF8Bytes }
    }

    func hasUndo(for scope: ActiveDocumentScope, remoteReloadRevision: Int) -> Bool {
        guard let last = undoSnapshots.last else { return false }
        return last.scope == scope && last.remoteReloadRevision == remoteReloadRevision
    }

    mutating func pushDeletedPage(_ snapshot: DeletedPageSnapshot) {
        if let existing = undoSnapshots.last,
           existing.scope != snapshot.scope || existing.remoteReloadRevision != snapshot.remoteReloadRevision {
            undoSnapshots.removeAll()
        }
        redoSnapshots.removeAll()
        undoSnapshots.append(snapshot)
        enforceBounds()
    }

    @discardableResult
    mutating func popUndo(for scope: ActiveDocumentScope, remoteReloadRevision: Int) -> DeletedPageSnapshot? {
        guard let last = undoSnapshots.last else { return nil }
        guard last.scope == scope && last.remoteReloadRevision == remoteReloadRevision else {
            clear()
            return nil
        }
        undoSnapshots.removeLast()
        redoSnapshots.append(last)
        enforceBounds()
        return last
    }

    @discardableResult
    mutating func popRedo(for scope: ActiveDocumentScope, remoteReloadRevision: Int) -> DeletedPageSnapshot? {
        guard let last = redoSnapshots.last else { return nil }
        guard last.scope == scope && last.remoteReloadRevision == remoteReloadRevision else {
            clear()
            return nil
        }
        redoSnapshots.removeLast()
        undoSnapshots.append(last)
        enforceBounds()
        return last
    }

    mutating func invalidateIfScopeChanged(to scope: ActiveDocumentScope) {
        if let lastUndo = undoSnapshots.last, lastUndo.scope != scope {
            clear()
            return
        }
        if let lastRedo = redoSnapshots.last, lastRedo.scope != scope {
            clear()
        }
    }

    mutating func clear() {
        undoSnapshots.removeAll()
        redoSnapshots.removeAll()
    }

    private mutating func enforceBounds() {
        while undoSnapshots.count > Self.maxSnapshots {
            undoSnapshots.removeFirst()
        }
        while redoSnapshots.count > Self.maxSnapshots {
            redoSnapshots.removeFirst()
        }
        while totalRetainedBytes > Self.maxRetainedBytes {
            if !redoSnapshots.isEmpty {
                redoSnapshots.removeFirst()
            } else if undoSnapshots.count > 1 {
                undoSnapshots.removeFirst()
            } else {
                break
            }
        }
    }

    // MARK: - Pure Page Array Mutations

    @discardableResult
    static func removePage(
        at index: Int,
        pages: inout [String],
        pageTitles: inout [String],
        currentPageIndex: inout Int,
        readPages: inout Set<Int>,
        scope: ActiveDocumentScope,
        remoteReloadRevision: Int
    ) -> DeletedPageSnapshot? {
        guard pages.count > 1, pages.indices.contains(index) else { return nil }
        let hadExplicitTitle = index < pageTitles.count
        let deletedTitle = hadExplicitTitle ? pageTitles[index] : ""
        let snapshot = DeletedPageSnapshot(
            scope: scope,
            remoteReloadRevision: remoteReloadRevision,
            index: index,
            text: pages[index],
            hadExplicitTitle: hadExplicitTitle,
            title: deletedTitle,
            previousPageTitlesCount: pageTitles.count,
            previousCurrentPageIndex: currentPageIndex,
            previousReadPages: readPages
        )

        pages.remove(at: index)
        if hadExplicitTitle {
            pageTitles.remove(at: index)
        }
        if currentPageIndex >= pages.count {
            currentPageIndex = max(0, pages.count - 1)
        } else if currentPageIndex > index {
            currentPageIndex -= 1
        }
        // Shift/prune readPages indices at or after the removed page
        var nextReadPages = Set<Int>()
        for pageIdx in readPages {
            if pageIdx < index {
                nextReadPages.insert(pageIdx)
            } else if pageIdx > index {
                nextReadPages.insert(pageIdx - 1)
            }
        }
        readPages = nextReadPages
        return snapshot
    }

    static func restorePage(
        _ snapshot: DeletedPageSnapshot,
        pages: inout [String],
        pageTitles: inout [String],
        currentPageIndex: inout Int,
        readPages: inout Set<Int>
    ) {
        let clampedIndex = min(max(0, snapshot.index), pages.count)
        pages.insert(snapshot.text, at: clampedIndex)

        if snapshot.hadExplicitTitle || !pageTitles.isEmpty {
            while pageTitles.count < clampedIndex {
                pageTitles.append("")
            }
            pageTitles.insert(snapshot.title, at: clampedIndex)
        }

        currentPageIndex = min(max(0, snapshot.previousCurrentPageIndex), max(0, pages.count - 1))
        readPages = snapshot.previousReadPages.filter { $0 >= 0 && $0 < pages.count }
    }
}

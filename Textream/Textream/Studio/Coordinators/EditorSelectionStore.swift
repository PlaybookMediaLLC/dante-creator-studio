//
//  EditorSelectionStore.swift
//  Dante for Creators
//
//  Leaf `@Observable` store isolating high-frequency caret / selection updates from
//  `ContentView` (`#146` Phase 3 / `PERF-2`).
//

import Foundation
import Observation

@Observable
@MainActor
final class EditorSelectionStore {
    private(set) var selectedRange: NSRange = NSRange(location: 0, length: 0)

    func update(range: NSRange) {
        if selectedRange != range {
            selectedRange = range
        }
    }

    func reset() {
        update(range: NSRange(location: 0, length: 0))
    }
}

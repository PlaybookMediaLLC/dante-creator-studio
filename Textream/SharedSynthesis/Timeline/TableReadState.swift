//
//  TableReadState.swift
//  Dante for Creators
//
//  Isolated 3-box `@Observable` state (`lifecycle`, `clock` 30 Hz, `highlight` 2-4 Hz)
//  and value types for `TableReadController` (`#45`, `PERF-2`, `MNT-4`).
//

import DanteSynthesisKit
import Foundation
import Observation

nonisolated enum TableReadSelectionMode: Equatable, Sendable {
    case wholeScript
    case selection(pageIndex: Int, rawUTF16Range: NSRange)
    case abLoop(startSample: Int64, endSample: Int64)
}

nonisolated struct TableReadStartAnchor: Equatable, Sendable {
    let pageIndex: Int
    let rawUTF16Location: Int

    init(pageIndex: Int, rawUTF16Location: Int) {
        self.pageIndex = pageIndex
        self.rawUTF16Location = max(0, rawUTF16Location)
    }
}

@Observable
@MainActor
final class TableReadLifecycleState {
    var isSynthesizing: Bool = false
    var isPlaying: Bool = false
    var isPaused: Bool = false
    var isEditPaused: Bool = false
    var isExternalReloadStale: Bool = false
    var isHandoffPending: Bool = false
    var isStreaming: Bool = false
    var synthesisProgress: Double = 0
    var statusMessage: String?
    var errorMessage: String?
    var bufferedSeconds: Double = 0
    var totalSeconds: Double = 0
    var targetWPM: Int = ScriptMetrics.defaultWPM
    var activeVoiceLabel: String = "Apple Neural"
    var activeProviderID: SpeechSynthesisProviderID = .appleSystemSpeech

    /// True whenever the Table Read transport dock should remain visible (including paused & edit-paused states).
    var isSessionVisible: Bool {
        isSynthesizing || isPlaying || isPaused || isEditPaused || isExternalReloadStale || errorMessage != nil
    }
}

@Observable
@MainActor
final class TableReadPlaybackClock {
    var currentSampleOffset: Int64 = 0
    var currentSeconds: Double = 0
}

@Observable
@MainActor
final class TableReadHighlightState {
    var activePageIndex: Int = 0
    var activeHighlightRange: NSRange?
    var activeSegmentID: String?
}

//
//  ListeningPlaylistController.swift
//  Dante for Creators
//
//  Accessible eyes-free Script Listening Playlist controller (`#104`):
//  - Plays ordered playlists from `ScriptQueue`, folders, hook variants, or speaker notes
//    with ZERO microphone permission required.
//  - Persists exact resume cursor (`scriptID`, `segmentIndex`, `sampleOffset`) across app relaunch.
//  - Integrates `MPNowPlayingInfoCenter` & `MPRemoteCommandCenter` strictly for audible playback
//    (never playing silent audio), completely tears down remote command targets & clears
//    `nowPlayingInfo` on recording/rehearsal entry so AirPod taps cannot restart audio mid-take,
//    and auto-pauses immediately on headphone unplug (`.oldDeviceUnavailable`).
//

import AVFoundation
import DanteSynthesisKit
import Foundation
import MediaPlayer
import Observation
import os

nonisolated struct ListeningPlaylistItem: Identifiable, Codable, Equatable, Sendable {
    let id: UUID
    let scriptID: UUID
    let title: String
    let pages: [String]
    let localeIdentifier: String

    init(
        id: UUID = UUID(),
        scriptID: UUID,
        title: String,
        pages: [String],
        localeIdentifier: String = "en-US"
    ) {
        self.id = id
        self.scriptID = scriptID
        self.title = title
        self.pages = pages
        self.localeIdentifier = localeIdentifier
    }
}

nonisolated struct ListeningResumeCursor: Codable, Equatable, Sendable {
    let scriptID: UUID
    let itemIndex: Int
    let segmentIndex: Int
    let sampleOffset: Int64
    let updatedAt: Date
}

@Observable
@MainActor
final class ListeningPlaylistController {
    private(set) var items: [ListeningPlaylistItem] = []
    private(set) var currentItemIndex: Int = 0
    private(set) var currentSegmentIndex: Int = 0
    private(set) var currentSampleOffset: Int64 = 0
    private(set) var isPlaying: Bool = false
    private(set) var isPaused: Bool = false
    private(set) var areRemoteCommandsRegistered: Bool = false
    private(set) var lastPauseReason: String?

    @ObservationIgnored private let cursorFileURL: URL
    @ObservationIgnored private let routingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored private let registerSystemMediaControls: Bool

    private nonisolated final class ObserverBox: @unchecked Sendable {
        var notificationObservers: [NSObjectProtocol] = []
        var emergencyHaltToken: UUID?
        var routingCoordinator: AudioRoutingCoordinator?
        var playTarget: Any?
        var pauseTarget: Any?
        var nextTarget: Any?
        var previousTarget: Any?
        var remoteCommandTargetsRegistered: Bool = false
        let registerSystemMediaControls: Bool

        init(registerSystemMediaControls: Bool, routingCoordinator: AudioRoutingCoordinator) {
            self.registerSystemMediaControls = registerSystemMediaControls
            self.routingCoordinator = routingCoordinator
        }
    }

    private nonisolated final class CleanupPayload: @unchecked Sendable {
        var observers: [NSObjectProtocol] = []
        var emergencyHaltToken: UUID?
        var routingCoordinator: AudioRoutingCoordinator?
        var playTarget: Any?
        var pauseTarget: Any?
        var nextTarget: Any?
        var previousTarget: Any?
        var hadCommands: Bool = false
        var useSystem: Bool = false
    }

    @ObservationIgnored private let observerLock: OSAllocatedUnfairLock<ObserverBox>

    init(
        cursorFileURL: URL? = nil,
        routingCoordinator: AudioRoutingCoordinator = .shared,
        registerSystemMediaControls: Bool = true
    ) {
        if let cursorFileURL {
            self.cursorFileURL = cursorFileURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
                ?? FileManager.default.temporaryDirectory
            self.cursorFileURL = appSupport
                .appendingPathComponent("Dante for Creators", isDirectory: true)
                .appendingPathComponent("ListeningPlaylist", isDirectory: true)
                .appendingPathComponent("resume-cursor.json")
        }
        self.routingCoordinator = routingCoordinator
        self.registerSystemMediaControls = registerSystemMediaControls
        self.observerLock = OSAllocatedUnfairLock(
            initialState: ObserverBox(
                registerSystemMediaControls: registerSystemMediaControls,
                routingCoordinator: routingCoordinator
            )
        )

        if let saved = loadPersistedCursor() {
            self.currentItemIndex = saved.itemIndex
            self.currentSegmentIndex = saved.segmentIndex
            self.currentSampleOffset = saved.sampleOffset
        }

        let haltToken = routingCoordinator.registerEmergencyHaltHandler { [weak self] _ in
            self?.suspendForCaptureOrRehearsal()
        }
        observerLock.withLockUnchecked { $0.emergencyHaltToken = haltToken }

        #if os(iOS)
        let routeToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let reasonValue = notification.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt,
                  let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }
            if reason == .oldDeviceUnavailable {
                Task { @MainActor [weak self] in
                    self?.handleHeadphonesDisconnected()
                }
            }
        }
        let interruptToken = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
            if type == .began {
                Task { @MainActor [weak self] in
                    self?.pause(reason: "Audio interrupted")
                }
            }
        }
        observerLock.withLockUnchecked {
            $0.notificationObservers.append(contentsOf: [routeToken, interruptToken])
        }
        #endif
    }

    deinit {
        let payload = CleanupPayload()
        observerLock.withLockUnchecked { box in
            payload.observers = box.notificationObservers
            payload.emergencyHaltToken = box.emergencyHaltToken
            payload.routingCoordinator = box.routingCoordinator
            payload.playTarget = box.playTarget
            payload.pauseTarget = box.pauseTarget
            payload.nextTarget = box.nextTarget
            payload.previousTarget = box.previousTarget
            payload.hadCommands = box.remoteCommandTargetsRegistered
            payload.useSystem = box.registerSystemMediaControls
            box.notificationObservers.removeAll()
            box.emergencyHaltToken = nil
            box.routingCoordinator = nil
            box.playTarget = nil
            box.pauseTarget = nil
            box.nextTarget = nil
            box.previousTarget = nil
            box.remoteCommandTargetsRegistered = false
        }

        for observer in payload.observers {
            NotificationCenter.default.removeObserver(observer)
        }
        if let haltToken = payload.emergencyHaltToken, let coord = payload.routingCoordinator {
            Task { @MainActor in
                coord.unregisterEmergencyHaltHandler(haltToken)
            }
        }
        if payload.hadCommands && payload.useSystem {
            Task { @MainActor in
                ListeningPlaylistController.clearSystemMediaControls(
                    playTarget: payload.playTarget,
                    pauseTarget: payload.pauseTarget,
                    nextTarget: payload.nextTarget,
                    previousTarget: payload.previousTarget
                )
            }
        }
    }

    var currentItem: ListeningPlaylistItem? {
        guard currentItemIndex >= 0 && currentItemIndex < items.count else { return nil }
        return items[currentItemIndex]
    }

    /// Loads a playlist and restores the exact persisted resume cursor if the matching `scriptID` is present.
    func loadPlaylist(_ items: [ListeningPlaylistItem]) {
        self.items = items
        if let saved = loadPersistedCursor(),
           let matchIdx = items.firstIndex(where: { $0.scriptID == saved.scriptID }) {
            currentItemIndex = matchIdx
            currentSegmentIndex = max(0, saved.segmentIndex)
            currentSampleOffset = max(0, saved.sampleOffset)
        } else {
            currentItemIndex = 0
            currentSegmentIndex = 0
            currentSampleOffset = 0
        }
    }

    /// Begins audible playback (requires zero microphone permission; never plays silent audio).
    @discardableResult
    func play() -> Bool {
        guard !items.isEmpty, !routingCoordinator.isCaptureRecordingActive else { return false }
        routingCoordinator.setMode(.playbackOnly)
        isPlaying = true
        isPaused = false
        lastPauseReason = nil
        installRemoteCommandsIfNeeded()
        updateNowPlayingMetadata()
        persistCurrentCursor()
        return true
    }

    func pause(reason: String? = nil) {
        guard isPlaying else { return }
        isPlaying = false
        isPaused = true
        lastPauseReason = reason
        updateNowPlayingMetadata()
        persistCurrentCursor()
    }

    func nextItem() {
        guard currentItemIndex + 1 < items.count else {
            stop()
            return
        }
        currentItemIndex += 1
        currentSegmentIndex = 0
        currentSampleOffset = 0
        updateNowPlayingMetadata()
        persistCurrentCursor()
    }

    func previousItem() {
        guard currentItemIndex > 0 else {
            currentSegmentIndex = 0
            currentSampleOffset = 0
            persistCurrentCursor()
            return
        }
        currentItemIndex -= 1
        currentSegmentIndex = 0
        currentSampleOffset = 0
        updateNowPlayingMetadata()
        persistCurrentCursor()
    }

    func updateProgress(segmentIndex: Int, sampleOffset: Int64) {
        currentSegmentIndex = max(0, segmentIndex)
        currentSampleOffset = max(0, sampleOffset)
        persistCurrentCursor()
    }

    /// Auto-pauses immediately on `.oldDeviceUnavailable` (headphone unplug, `#104`).
    func handleHeadphonesDisconnected() {
        pause(reason: "Headphones disconnected")
    }

    /// Hard `#104` invariant: entering recording or rehearsal MUST stop playlist playback,
    /// clear `MPNowPlayingInfoCenter.default().nowPlayingInfo`, and unregister all owned
    /// `MPRemoteCommandCenter` targets so AirPod taps cannot restart playback mid-take.
    func suspendForCaptureOrRehearsal() {
        isPlaying = false
        isPaused = false
        lastPauseReason = "Suspended for recording or rehearsal"
        persistCurrentCursor()
        teardownRemoteCommands()
    }

    func stop() {
        isPlaying = false
        isPaused = false
        persistCurrentCursor()
        teardownRemoteCommands()
    }

    // MARK: - MediaPlayer Lock-Screen Controls

    private func installRemoteCommandsIfNeeded() {
        guard !areRemoteCommandsRegistered else { return }
        areRemoteCommandsRegistered = true
        guard registerSystemMediaControls else {
            observerLock.withLockUnchecked { $0.remoteCommandTargetsRegistered = true }
            return
        }

        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        let playTarget = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in _ = self?.play() }
            return .success
        }
        center.pauseCommand.isEnabled = true
        let pauseTarget = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pause(reason: "Remote pause") }
            return .success
        }
        center.nextTrackCommand.isEnabled = true
        let nextTarget = center.nextTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.nextItem() }
            return .success
        }
        center.previousTrackCommand.isEnabled = true
        let previousTarget = center.previousTrackCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.previousItem() }
            return .success
        }

        observerLock.withLockUnchecked { box in
            box.remoteCommandTargetsRegistered = true
            box.playTarget = playTarget
            box.pauseTarget = pauseTarget
            box.nextTarget = nextTarget
            box.previousTarget = previousTarget
        }
    }

    private func teardownRemoteCommands() {
        areRemoteCommandsRegistered = false
        var playTarget: Any?
        var pauseTarget: Any?
        var nextTarget: Any?
        var previousTarget: Any?
        observerLock.withLockUnchecked { box in
            box.remoteCommandTargetsRegistered = false
            playTarget = box.playTarget
            pauseTarget = box.pauseTarget
            nextTarget = box.nextTarget
            previousTarget = box.previousTarget
            box.playTarget = nil
            box.pauseTarget = nil
            box.nextTarget = nil
            box.previousTarget = nil
        }
        guard registerSystemMediaControls else { return }
        Self.clearSystemMediaControls(
            playTarget: playTarget,
            pauseTarget: pauseTarget,
            nextTarget: nextTarget,
            previousTarget: previousTarget
        )
    }

    private static func clearSystemMediaControls(
        playTarget: Any?,
        pauseTarget: Any?,
        nextTarget: Any?,
        previousTarget: Any?
    ) {
        let center = MPRemoteCommandCenter.shared()
        if let playTarget { center.playCommand.removeTarget(playTarget) }
        if let pauseTarget { center.pauseCommand.removeTarget(pauseTarget) }
        if let nextTarget { center.nextTrackCommand.removeTarget(nextTarget) }
        if let previousTarget { center.previousTrackCommand.removeTarget(previousTarget) }
        center.playCommand.isEnabled = false
        center.pauseCommand.isEnabled = false
        center.nextTrackCommand.isEnabled = false
        center.previousTrackCommand.isEnabled = false
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func updateNowPlayingMetadata() {
        guard registerSystemMediaControls, let item = currentItem else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: item.title,
            MPMediaItemPropertyArtist: "Dante for Creators (Synthetic Narration)",
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? 1.0 : 0.0,
        ]
    }

    // MARK: - Resume Cursor Persistence

    private func persistCurrentCursor() {
        guard let item = currentItem else { return }
        let cursor = ListeningResumeCursor(
            scriptID: item.scriptID,
            itemIndex: currentItemIndex,
            segmentIndex: currentSegmentIndex,
            sampleOffset: currentSampleOffset,
            updatedAt: Date()
        )
        do {
            try FileManager.default.createDirectory(at: cursorFileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let enc = JSONEncoder()
            enc.dateEncodingStrategy = .iso8601
            let data = try enc.encode(cursor)
            #if os(iOS)
            try data.write(to: cursorFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            #else
            try data.write(to: cursorFileURL, options: .atomic)
            #endif
        } catch {
            // Best-effort resume cursor write
        }
    }

    func loadPersistedCursor() -> ListeningResumeCursor? {
        guard let data = try? Data(contentsOf: cursorFileURL) else { return nil }
        let dec = JSONDecoder()
        dec.dateDecodingStrategy = .iso8601
        return try? dec.decode(ListeningResumeCursor.self, from: data)
    }
}

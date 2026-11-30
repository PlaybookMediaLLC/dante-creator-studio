import Foundation
import os

#if canImport(UIKit)
import UIKit
#endif

// MARK: - Priority Resource Leases

public enum SpeechResourcePriority: Int, Comparable, Codable, Hashable, Sendable {
    case batchSynthesis = 20
    case interactiveAudition = 40
    case rehearsalTurn = 60
    case liveASR = 80
    case recording = 100

    public static func < (lhs: SpeechResourcePriority, rhs: SpeechResourcePriority) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    public var preemptionReason: PreemptionReason {
        switch self {
        case .recording: return .recordingStarted
        case .liveASR: return .liveASRStarted
        case .rehearsalTurn, .interactiveAudition, .batchSynthesis: return .userStopped
        }
    }
}

public struct SpeechResourceLease: Equatable, Hashable, Sendable {
    public let id: UUID
    public let priority: SpeechResourcePriority
    public let label: String
    public let acquiredAt: Date

    public init(
        id: UUID = UUID(),
        priority: SpeechResourcePriority,
        label: String,
        acquiredAt: Date = Date()
    ) {
        self.id = id
        self.priority = priority
        self.label = label
        self.acquiredAt = acquiredAt
    }
}

/// Coordinates CPU/GPU/ANE/RAM priority across recording, live ASR, rehearsal, table-read audition,
/// and background batch synthesis. Recording (priority 100) and live ASR (priority 80) always win;
/// entering `.recording` proactively unloads heavy Core ML synthesis engines.
public final class SpeechResourceArbiter: Sendable {
    public static let shared = SpeechResourceArbiter()

    private struct State: Sendable {
        var leases: [UUID: SpeechResourceLease] = [:]
        var synthesisPreemptHandlers: [UUID: @Sendable (PreemptionReason) -> Void] = [:]
        var proactiveUnloadHandlers: [UUID: @Sendable () async -> Void] = [:]
        var isUnderMemoryPressure: Bool = false
        var thermalState: ProcessInfo.ThermalState = .nominal
    }

    private struct WatchdogState: @unchecked Sendable {
        var installed: Bool = false
        var memorySource: DispatchSourceMemoryPressure?
        var notificationTokens: [NSObjectProtocol] = []
    }

    private let state = OSAllocatedUnfairLock<State>(initialState: State())
    private let watchdogLock = OSAllocatedUnfairLock<WatchdogState>(initialState: WatchdogState())

    public init() {}

    deinit {
        let (source, tokens) = watchdogLock.withLockUnchecked { wd -> (DispatchSourceMemoryPressure?, [NSObjectProtocol]) in
            let s = wd.memorySource
            let t = wd.notificationTokens
            wd.memorySource = nil
            wd.notificationTokens = []
            wd.installed = false
            return (s, t)
        }
        source?.cancel()
        for token in tokens {
            NotificationCenter.default.removeObserver(token)
        }
    }

    /// Installs OS memory-pressure and thermal watchdogs (strictly idempotent).
    @discardableResult
    public func installSystemWatchdogs() -> Bool {
        let shouldInstall = watchdogLock.withLockUnchecked { wd -> Bool in
            guard !wd.installed else { return false }
            wd.installed = true

            let source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical],
                queue: DispatchQueue.global(qos: .utility)
            )
            source.setEventHandler { [weak self, weak source] in
                guard let self, let source else { return }
                let flags = source.data
                if flags.contains(.warning) || flags.contains(.critical) {
                    self.handleMemoryPressure()
                } else if flags.contains(.normal) {
                    self.clearMemoryPressureFlag()
                }
            }
            source.resume()
            wd.memorySource = source

            var tokens: [NSObjectProtocol] = []
            let thermalToken = NotificationCenter.default.addObserver(
                forName: ProcessInfo.thermalStateDidChangeNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handleThermalStateChange(ProcessInfo.processInfo.thermalState)
            }
            tokens.append(thermalToken)

            #if canImport(UIKit)
            let memToken = NotificationCenter.default.addObserver(
                forName: UIApplication.didReceiveMemoryWarningNotification,
                object: nil,
                queue: nil
            ) { [weak self] _ in
                self?.handleMemoryPressure()
            }
            tokens.append(memToken)
            #endif

            wd.notificationTokens = tokens
            return true
        }
        return shouldInstall
    }

    @discardableResult
    public func registerSynthesisHandlers(
        onPreempt: @escaping @Sendable (PreemptionReason) -> Void,
        onProactiveUnload: @escaping @Sendable () async -> Void
    ) -> UUID {
        let token = UUID()
        state.withLock { st in
            st.synthesisPreemptHandlers[token] = onPreempt
            st.proactiveUnloadHandlers[token] = onProactiveUnload
        }
        return token
    }

    public func unregisterSynthesisHandlers(_ token: UUID) {
        state.withLock { st in
            st.synthesisPreemptHandlers.removeValue(forKey: token)
            st.proactiveUnloadHandlers.removeValue(forKey: token)
        }
    }

    /// Acquires a lease at `priority`. Returns `nil` if a strictly higher-priority lease or
    /// thermal/memory-pressure guard blocks lower-priority synthesis.
    @discardableResult
    public func acquireLease(priority: SpeechResourcePriority, label: String) -> SpeechResourceLease? {
        let outcome = state.withLock { st -> (lease: SpeechResourceLease?, preemptHandlers: [@Sendable (PreemptionReason) -> Void], unloadHandlers: [@Sendable () async -> Void]) in
            let highestExisting = st.leases.values.map(\.priority).max()
            if priority < .liveASR, let highestExisting, highestExisting >= .liveASR {
                return (nil, [], [])
            }
            if priority == .batchSynthesis {
                if st.isUnderMemoryPressure || st.thermalState == .serious || st.thermalState == .critical {
                    return (nil, [], [])
                }
                if let highestExisting, highestExisting > .batchSynthesis {
                    return (nil, [], [])
                }
            }
            let lease = SpeechResourceLease(priority: priority, label: label)
            st.leases[lease.id] = lease

            if priority >= .liveASR {
                let preempts = Array(st.synthesisPreemptHandlers.values)
                let unloads = priority == .recording ? Array(st.proactiveUnloadHandlers.values) : []
                return (lease, preempts, unloads)
            }
            return (lease, [], [])
        }

        if let lease = outcome.lease, !outcome.preemptHandlers.isEmpty {
            let reason = lease.priority.preemptionReason
            for handler in outcome.preemptHandlers {
                handler(reason)
            }
            if !outcome.unloadHandlers.isEmpty {
                let unloaders = outcome.unloadHandlers
                Task.detached(priority: .userInitiated) {
                    for unload in unloaders {
                        await unload()
                    }
                }
            }
        }
        return outcome.lease
    }

    public func releaseLease(_ lease: SpeechResourceLease) {
        state.withLock { st in
            _ = st.leases.removeValue(forKey: lease.id)
        }
    }

    public func releaseLease(id: UUID) {
        state.withLock { st in
            _ = st.leases.removeValue(forKey: id)
        }
    }

    public var highestActivePriority: SpeechResourcePriority? {
        state.withLock { $0.leases.values.map(\.priority).max() }
    }

    public var isRecordingOrLiveASRActive: Bool {
        state.withLock { st in
            st.leases.values.contains { $0.priority >= .liveASR }
        }
    }

    public var isBatchSynthesisAllowed: Bool {
        state.withLock { st in
            guard !st.isUnderMemoryPressure else { return false }
            guard st.thermalState != .serious && st.thermalState != .critical else { return false }
            return !st.leases.values.contains { $0.priority > .batchSynthesis }
        }
    }

    public func handleMemoryPressure() {
        let (preempts, unloads) = state.withLock { st -> ([@Sendable (PreemptionReason) -> Void], [@Sendable () async -> Void]) in
            st.isUnderMemoryPressure = true
            return (Array(st.synthesisPreemptHandlers.values), Array(st.proactiveUnloadHandlers.values))
        }
        for handler in preempts {
            handler(.memoryPressure)
        }
        Task.detached(priority: .userInitiated) {
            for unload in unloads {
                await unload()
            }
        }
    }

    public func clearMemoryPressureFlag() {
        state.withLock { $0.isUnderMemoryPressure = false }
    }

    public func handleThermalStateChange(_ thermal: ProcessInfo.ThermalState) {
        let preempts = state.withLock { st -> [@Sendable (PreemptionReason) -> Void] in
            st.thermalState = thermal
            if thermal == .serious || thermal == .critical {
                return Array(st.synthesisPreemptHandlers.values)
            }
            return []
        }
        for handler in preempts {
            handler(.thermalThrottling)
        }
    }

    /// Test helper resetting leases and flags.
    public func resetForTesting() {
        state.withLock { st in
            st.leases.removeAll()
            st.isUnderMemoryPressure = false
            st.thermalState = .nominal
        }
    }
}

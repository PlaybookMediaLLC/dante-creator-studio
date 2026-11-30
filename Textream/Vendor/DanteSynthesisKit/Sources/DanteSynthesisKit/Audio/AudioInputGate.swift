import Foundation
import os

/// Atomic, real-time-safe audio input gate with monotonic generation counter.
///
/// Separates the tiny RT snapshot lock (zero heap allocations, read on Core Audio /
/// AVCapture callbacks) from the control-plane token set lock, and bumps `generation`
/// strictly on real open/close transitions.
public final class AudioInputGate: Sendable {
    public static let shared = AudioInputGate()

    private struct RealtimeSnapshot: Sendable {
        var isOpen: Bool = true
        var generation: UInt64 = 0
    }

    private let rtLock = OSAllocatedUnfairLock<RealtimeSnapshot>(initialState: RealtimeSnapshot())
    private let controlLock = OSAllocatedUnfairLock<Set<UUID>>(initialState: [])

    public init() {}

    /// Fast, allocation-free snapshot safe to call from real-time Core Audio / AVCapture callbacks.
    public func snapshot() -> (isOpen: Bool, generation: UInt64) {
        rtLock.withLock { ($0.isOpen, $0.generation) }
    }

    public var isOpen: Bool {
        rtLock.withLock { $0.isOpen }
    }

    public var generation: UInt64 {
        rtLock.withLock { $0.generation }
    }

    /// Closes the gate for `token` and increments the monotonic generation counter so any
    /// in-flight `@MainActor` RMS dispatches from before closure are deterministically dropped.
    @discardableResult
    public func close(token: UUID = UUID()) -> (token: UUID, generation: UInt64) {
        let gen = controlLock.withLock { tokens -> UInt64 in
            let inserted = tokens.insert(token).inserted
            return rtLock.withLock { rt -> UInt64 in
                if inserted || rt.isOpen {
                    rt.isOpen = false
                    rt.generation &+= 1
                }
                return rt.generation
            }
        }
        return (token, gen)
    }

    /// Releases a closure hold. The gate re-opens only once all active closure tokens are released.
    /// Unknown tokens do not spuriously bump `generation`.
    @discardableResult
    public func open(token: UUID) -> (isOpen: Bool, generation: UInt64) {
        controlLock.withLock { tokens in
            let removed = tokens.remove(token) != nil
            let shouldOpen = tokens.isEmpty
            return rtLock.withLock { rt in
                if removed && shouldOpen && !rt.isOpen {
                    rt.isOpen = true
                    rt.generation &+= 1
                }
                return (rt.isOpen, rt.generation)
            }
        }
    }

    /// Unconditionally opens the gate (for explicit reset or tests).
    @discardableResult
    public func forceOpen() -> UInt64 {
        controlLock.withLock { tokens in
            tokens.removeAll()
            return rtLock.withLock { rt in
                if !rt.isOpen {
                    rt.isOpen = true
                    rt.generation &+= 1
                }
                return rt.generation
            }
        }
    }

    /// Computes hardware-aware acoustic tail drain delay triggered strictly after `.dataPlayedBack`.
    /// Formula from Pillar 06 `#101a`:
    /// `drainDelay = max(0.18, outputPresentationLatency + inputPresentationLatency + (isHeadphones ? 0.08 : 0.30))`
    /// capped at `outputPresentationLatency + 0.60 s`.
    public static func acousticTailDrainSeconds(
        outputPresentationLatency: TimeInterval,
        inputPresentationLatency: TimeInterval,
        isHeadphones: Bool,
        isBluetooth: Bool = false
    ) -> TimeInterval {
        let baseOut = max(0.0, outputPresentationLatency.isFinite ? outputPresentationLatency : 0.0)
        // Bluetooth A2DP presentation latency commonly reaches 180-300 ms even when CoreAudio reports less.
        let safeOut = isBluetooth ? max(baseOut, 0.25) : baseOut
        let safeIn = max(0.0, inputPresentationLatency.isFinite ? inputPresentationLatency : 0.0)
        let roomTail = isHeadphones ? 0.08 : 0.30
        let raw = max(0.18, safeOut + safeIn + roomTail)
        let cap = max(0.18, safeOut + 0.60)
        return min(raw, cap)
    }

    /// Quiet-floor threshold for post-drain verification (< 0.015 RMS for >= 60 ms).
    public static let quietFloorRMSThreshold: Double = 0.015
    public static let quietFloorRequiredHoldSeconds: TimeInterval = 0.060
}

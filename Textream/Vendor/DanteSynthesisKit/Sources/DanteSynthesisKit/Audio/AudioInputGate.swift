import Foundation
import os

/// Atomic, real-time-safe audio input gate with monotonic generation counter.
///
/// Installed at the entry of macOS `SpeechRecognizer` / `DictationManager` audio taps
/// and iOS `CaptureController.captureOutput` so synthesized playback and private cues
/// can NEVER leak audio frames or RMS levels into Smart Follow, VAD, or dictation.
public final class AudioInputGate: Sendable {
    public static let shared = AudioInputGate()

    private struct GateState: Sendable {
        var isOpen: Bool = true
        var generation: UInt64 = 0
        var activeHoldTokens: Set<UUID> = []
    }

    private let lock = OSAllocatedUnfairLock<GateState>(initialState: GateState())

    public init() {}

    /// Fast, non-blocking snapshot safe to call from real-time Core Audio / AVCapture callbacks.
    public func snapshot() -> (isOpen: Bool, generation: UInt64) {
        lock.withLock { ($0.isOpen, $0.generation) }
    }

    public var isOpen: Bool {
        lock.withLock { $0.isOpen }
    }

    public var generation: UInt64 {
        lock.withLock { $0.generation }
    }

    /// Closes the gate for `token` and increments the monotonic generation counter so any
    /// in-flight `@MainActor` RMS dispatches from before closure are deterministically dropped.
    @discardableResult
    public func close(token: UUID = UUID()) -> (token: UUID, generation: UInt64) {
        let gen = lock.withLock { st -> UInt64 in
            st.activeHoldTokens.insert(token)
            st.isOpen = false
            st.generation &+= 1
            return st.generation
        }
        return (token, gen)
    }

    /// Releases a closure hold. The gate re-opens only once all active closure tokens are released.
    @discardableResult
    public func open(token: UUID) -> (isOpen: Bool, generation: UInt64) {
        lock.withLock { st in
            st.activeHoldTokens.remove(token)
            if st.activeHoldTokens.isEmpty {
                st.isOpen = true
                st.generation &+= 1
            }
            return (st.isOpen, st.generation)
        }
    }

    /// Unconditionally opens the gate (for explicit reset or tests).
    @discardableResult
    public func forceOpen() -> UInt64 {
        lock.withLock { st in
            st.activeHoldTokens.removeAll()
            st.isOpen = true
            st.generation &+= 1
            return st.generation
        }
    }

    /// Computes hardware-aware acoustic tail drain delay triggered strictly after `.dataPlayedBack`.
    /// Formula from Pillar 06 `#101a`:
    /// `drainDelay = max(0.18, outputPresentationLatency + inputPresentationLatency + (isHeadphones ? 0.08 : 0.30))`
    /// capped at `outputPresentationLatency + 0.60 s`.
    public static func acousticTailDrainSeconds(
        outputPresentationLatency: TimeInterval,
        inputPresentationLatency: TimeInterval,
        isHeadphones: Bool
    ) -> TimeInterval {
        let safeOut = max(0.0, outputPresentationLatency.isFinite ? outputPresentationLatency : 0.0)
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

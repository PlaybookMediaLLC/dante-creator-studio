import CoreGraphics
import CoreMedia
import Foundation
import Observation

// MARK: - Video Capture Rig Models

nonisolated enum CaptureResolution: String, CaseIterable, Identifiable, Codable, Sendable {
    case hd1080 = "1080p"
    case uhd4K = "4k"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .hd1080: "1080p"
        case .uhd4K: "4K"
        }
    }

    var shortLabel: String { label }

    var width: Int32 {
        switch self {
        case .hd1080: 1920
        case .uhd4K: 3840
        }
    }

    var height: Int32 {
        switch self {
        case .hd1080: 1080
        case .uhd4K: 2160
        }
    }

    func matches(width: Int32, height: Int32) -> Bool {
        let longEdge = max(width, height)
        let shortEdge = min(width, height)
        return longEdge == self.width && shortEdge == self.height
    }
}

nonisolated enum CaptureFrameRate: Int, CaseIterable, Identifiable, Codable, Sendable {
    case fps24 = 24
    case fps30 = 30
    case fps60 = 60

    var id: Int { rawValue }

    var label: String { "\(rawValue) fps" }

    var shortLabel: String { "\(rawValue)" }

    var doubleValue: Double { Double(rawValue) }
}

nonisolated enum CameraZoomPreset: String, CaseIterable, Identifiable, Sendable {
    case ultraWide = "0.5x"
    case wide = "1x"
    case telephoto2x = "2x"

    var id: String { rawValue }

    var label: String {
        switch self {
        case .ultraWide: "0.5×"
        case .wide: "1×"
        case .telephoto2x: "2×"
        }
    }

    var accessibilityLabel: String {
        switch self {
        case .ultraWide: "0.5x ultra wide lens"
        case .wide: "1x wide lens"
        case .telephoto2x: "2x telephoto zoom"
        }
    }
}

nonisolated struct CaptureRigSettings: Equatable, Sendable {
    var resolution: CaptureResolution = .hd1080
    var frameRate: CaptureFrameRate = .fps30
    var preferredAudioInputUID: String? = nil
    var showSocialSafeZones: Bool = false
    var showRuleOfThirdsGrid: Bool = false
}

nonisolated struct CaptureFrameRateRangeDescriptor: Equatable, Sendable {
    let minFrameRate: Double
    let maxFrameRate: Double

    /// Uses ±0.15 fps tolerance so standard NTSC fractional rates
    /// (23.976, 29.97, 59.94) match 24 / 30 / 60 fps targets reliably.
    func supports(fps: CaptureFrameRate, tolerance: Double = 0.15) -> Bool {
        let target = fps.doubleValue
        return target >= minFrameRate - tolerance && target <= maxFrameRate + tolerance
    }
}

nonisolated struct CaptureFormatDescriptor: Equatable, Sendable {
    let index: Int
    let width: Int32
    let height: Int32
    let frameRateRanges: [CaptureFrameRateRangeDescriptor]
    let isVideoBinned: Bool
    let isTenBit: Bool
    let isFullRangeYCbCr: Bool
    let supportsSDRColorSpace: Bool
    let fieldOfView: Float
    let maxZoomFactor: CGFloat
    let supportsStandardStabilization: Bool
    let supportsAutoStabilization: Bool

    func supports(resolution: CaptureResolution) -> Bool {
        resolution.matches(width: width, height: height)
    }

    func supports(fps: CaptureFrameRate) -> Bool {
        frameRateRanges.contains { $0.supports(fps: fps) }
    }
}

nonisolated struct ResolvedCaptureFormat: Equatable, Sendable {
    let formatIndex: Int
    let resolution: CaptureResolution
    let frameRate: CaptureFrameRate
}

nonisolated enum CaptureFormatSelector {
    static func supportedResolutions(in formats: [CaptureFormatDescriptor]) -> [CaptureResolution] {
        CaptureResolution.allCases.filter { resolution in
            !supportedFrameRates(for: resolution, in: formats).isEmpty
        }
    }

    static func supportedFrameRates(
        for resolution: CaptureResolution,
        in formats: [CaptureFormatDescriptor]
    ) -> [CaptureFrameRate] {
        let matching = formats.filter { $0.supports(resolution: resolution) }
        return CaptureFrameRate.allCases.filter { fps in
            matching.contains { $0.supports(fps: fps) }
        }
    }

    static func resolveTarget(
        preferredResolution: CaptureResolution,
        preferredFrameRate: CaptureFrameRate,
        in formats: [CaptureFormatDescriptor]
    ) -> ResolvedCaptureFormat? {
        guard !formats.isEmpty else { return nil }

        // 1. Exact (preferredResolution, preferredFrameRate)
        if let exact = bestFormat(for: preferredResolution, frameRate: preferredFrameRate, in: formats) {
            return exact
        }

        // 2. Same resolution, highest supported frame rate <= preferredFrameRate (then nearest higher)
        let sameResRates = supportedFrameRates(for: preferredResolution, in: formats)
        if !sameResRates.isEmpty {
            let lowerOrEqual = sameResRates
                .filter { $0.rawValue <= preferredFrameRate.rawValue }
                .sorted { $0.rawValue > $1.rawValue }
            let higher = sameResRates
                .filter { $0.rawValue > preferredFrameRate.rawValue }
                .sorted { $0.rawValue < $1.rawValue }
            for candidateFPS in (lowerOrEqual + higher) {
                if let resolved = bestFormat(for: preferredResolution, frameRate: candidateFPS, in: formats) {
                    return resolved
                }
            }
        }

        // 3. Nearest fallback resolution (.hd1080 then .uhd4K) preferring preferredFPS, 30, 24, 60
        let fallbackResolutions: [CaptureResolution] = [.hd1080, .uhd4K].filter { $0 != preferredResolution }
        var fpsPriority: [CaptureFrameRate] = [preferredFrameRate, .fps30, .fps24, .fps60]
        var seenFPS: Set<CaptureFrameRate> = []
        fpsPriority = fpsPriority.filter { seenFPS.insert($0).inserted }

        for resolution in fallbackResolutions {
            for fps in fpsPriority {
                if let resolved = bestFormat(for: resolution, frameRate: fps, in: formats) {
                    return resolved
                }
            }
        }

        return nil
    }

    /// Clamps a target frame duration into the hardware range `[minFrameDuration, maxFrameDuration]`
    /// so assigning `1/60` on a `1001/60000` (59.94 fps) sensor range never throws
    /// `NSInvalidArgumentException`.
    static func clampedFrameDuration(
        for frameRate: CaptureFrameRate,
        minFrameDuration: CMTime,
        maxFrameDuration: CMTime
    ) -> CMTime {
        let desired = CMTime(value: 1, timescale: CMTimeScale(frameRate.rawValue))
        guard minFrameDuration.isNumeric, maxFrameDuration.isNumeric else { return desired }
        if CMTimeCompare(desired, minFrameDuration) < 0 {
            return minFrameDuration
        }
        if CMTimeCompare(desired, maxFrameDuration) > 0 {
            return maxFrameDuration
        }
        return desired
    }

    private static func bestFormat(
        for resolution: CaptureResolution,
        frameRate: CaptureFrameRate,
        in formats: [CaptureFormatDescriptor]
    ) -> ResolvedCaptureFormat? {
        let candidates = formats.filter { $0.supports(resolution: resolution) && $0.supports(fps: frameRate) }
        guard let winner = candidates.max(by: { lhs, rhs in
            compareCandidates(lhs, rhs) < 0
        }) else {
            return nil
        }
        return ResolvedCaptureFormat(
            formatIndex: winner.index,
            resolution: resolution,
            frameRate: frameRate
        )
    }

    /// Scoring priority:
    /// 1. 8-bit SDR (`!isTenBit && supportsSDRColorSpace`), preferring 420f full-range over 420v.
    ///    Never penalizes a format merely because `supportedColorSpaces` also includes HLG.
    /// 2. Higher `maxZoomFactor` (preserves 2x telephoto/sensor-crop range on Quad-Bayer sensors).
    /// 3. Non-binned (`!isVideoBinned`).
    /// 4. Wider `fieldOfView`.
    /// 5. Standard stabilization support, then Auto stabilization support.
    private static func compareCandidates(
        _ lhs: CaptureFormatDescriptor,
        _ rhs: CaptureFormatDescriptor
    ) -> Int {
        let lhsSDR = (!lhs.isTenBit && lhs.supportsSDRColorSpace) ? 2 : (lhs.supportsSDRColorSpace ? 1 : 0)
        let rhsSDR = (!rhs.isTenBit && rhs.supportsSDRColorSpace) ? 2 : (rhs.supportsSDRColorSpace ? 1 : 0)
        if lhsSDR != rhsSDR { return lhsSDR < rhsSDR ? -1 : 1 }

        if lhs.isFullRangeYCbCr != rhs.isFullRangeYCbCr {
            return lhs.isFullRangeYCbCr ? 1 : -1
        }

        let lhsZoomBucket = Int((lhs.maxZoomFactor * 20).rounded())
        let rhsZoomBucket = Int((rhs.maxZoomFactor * 20).rounded())
        if lhsZoomBucket != rhsZoomBucket {
            return lhsZoomBucket < rhsZoomBucket ? -1 : 1
        }

        if lhs.isVideoBinned != rhs.isVideoBinned {
            return lhs.isVideoBinned ? -1 : 1
        }

        let lhsFOVBucket = Int((lhs.fieldOfView * 4).rounded())
        let rhsFOVBucket = Int((rhs.fieldOfView * 4).rounded())
        if lhsFOVBucket != rhsFOVBucket {
            return lhsFOVBucket < rhsFOVBucket ? -1 : 1
        }

        let lhsStab = (lhs.supportsStandardStabilization ? 2 : 0) + (lhs.supportsAutoStabilization ? 1 : 0)
        let rhsStab = (rhs.supportsStandardStabilization ? 2 : 0) + (rhs.supportsAutoStabilization ? 1 : 0)
        if lhsStab != rhsStab { return lhsStab < rhsStab ? -1 : 1 }

        // Deterministic tie-breaker: prefer earlier format index.
        return lhs.index > rhs.index ? -1 : (lhs.index < rhs.index ? 1 : 0)
    }
}

// MARK: - Multi-Lens Zoom Mapper

nonisolated struct CameraZoomMapper: Equatable, Sendable {
    let hasUltraWideConstituent: Bool
    let wideSwitchOverFactor: CGFloat
    let minZoomFactor: CGFloat
    let maxZoomFactor: CGFloat
    let isCenterStageActive: Bool

    init(
        hasUltraWideConstituent: Bool,
        wideSwitchOverFactor: CGFloat,
        minZoomFactor: CGFloat,
        maxZoomFactor: CGFloat,
        isCenterStageActive: Bool = false
    ) {
        let safeMin = max(1.0, minZoomFactor.isFinite ? minZoomFactor : 1.0)
        let rawMax = maxZoomFactor.isFinite ? maxZoomFactor : safeMin
        let safeMax = max(safeMin, rawMax)
        let rawSwitch = wideSwitchOverFactor.isFinite ? wideSwitchOverFactor : safeMin
        let safeSwitch = min(max(rawSwitch, safeMin), safeMax)

        self.hasUltraWideConstituent = hasUltraWideConstituent
        self.minZoomFactor = safeMin
        self.maxZoomFactor = safeMax
        self.wideSwitchOverFactor = safeSwitch
        self.isCenterStageActive = isCenterStageActive
    }

    var availablePresets: [CameraZoomPreset] {
        guard !isCenterStageActive else { return [.wide] }
        var presets: [CameraZoomPreset] = []
        if hasUltraWideConstituent && wideSwitchOverFactor > 1.05 {
            presets.append(.ultraWide)
        }
        presets.append(.wide)
        if wideSwitchOverFactor * 2.0 <= maxZoomFactor + 0.01 {
            presets.append(.telephoto2x)
        }
        return presets
    }

    var defaultZoomFactor: CGFloat {
        wideSwitchOverFactor
    }

    func hardwareZoomFactor(for preset: CameraZoomPreset) -> CGFloat? {
        guard availablePresets.contains(preset) else { return nil }
        let raw: CGFloat = switch preset {
        case .ultraWide: minZoomFactor
        case .wide: wideSwitchOverFactor
        case .telephoto2x: wideSwitchOverFactor * 2.0
        }
        return min(maxZoomFactor, max(minZoomFactor, raw))
    }

    func nearestPreset(forHardwareZoomFactor factor: CGFloat) -> CameraZoomPreset {
        let presets = availablePresets
        guard !presets.isEmpty else { return .wide }
        var bestPreset: CameraZoomPreset = .wide
        var bestDistance = CGFloat.greatestFiniteMagnitude
        for preset in presets {
            guard let mapped = hardwareZoomFactor(for: preset) else { continue }
            let distance = abs(mapped - factor)
            if distance < bestDistance {
                bestDistance = distance
                bestPreset = preset
            }
        }
        return bestPreset
    }

    func displayZoomMultiplier(forHardwareZoomFactor factor: CGFloat) -> CGFloat {
        guard wideSwitchOverFactor > 0 else { return 1.0 }
        let ratio = factor / wideSwitchOverFactor
        return max(0.5, ratio)
    }
}

// MARK: - Focus & Exposure State Machine

nonisolated struct FocusExposureState: Equatable, Sendable {
    /// Hardware capture device point in `[0, 1] × [0, 1]`. Sole live source of truth
    /// projected dynamically through `CameraPreviewCoordinateBridge.layerPoint(forDevicePoint:)`.
    var normalizedDevicePoint: CGPoint?
    /// Normalized `[0, 1] × [0, 1]` preview coordinate used strictly for `#if DEBUG`
    /// Simulator fixture previews where no physical `AVCaptureVideoPreviewLayer` projection exists.
    var previewNormalizedPoint: CGPoint?
    var isLocked: Bool = false
    var exposureBiasEV: Float = 0.0
    var reticleRevision: Int = 0
}

nonisolated enum FocusExposureStateMachine {
    static let defaultExposureBiasRange: ClosedRange<Float> = -2.0...2.0

    static func clampedDevicePoint(_ point: CGPoint) -> CGPoint {
        let x = point.x.isFinite ? min(1.0, max(0.0, point.x)) : 0.5
        let y = point.y.isFinite ? min(1.0, max(0.0, point.y)) : 0.5
        return CGPoint(x: x, y: y)
    }

    static func safeExposureBiasRange(
        deviceMin: Float,
        deviceMax: Float,
        uiBounds: ClosedRange<Float> = defaultExposureBiasRange
    ) -> ClosedRange<Float> {
        let lower = max(deviceMin.isFinite ? deviceMin : uiBounds.lowerBound, uiBounds.lowerBound)
        let upper = min(deviceMax.isFinite ? deviceMax : uiBounds.upperBound, uiBounds.upperBound)
        return lower <= upper ? lower...upper : 0.0...0.0
    }

    static func clampedExposureBias(
        _ ev: Float,
        in range: ClosedRange<Float> = defaultExposureBiasRange
    ) -> Float {
        guard ev.isFinite else { return 0.0 }
        return min(range.upperBound, max(range.lowerBound, ev))
    }

    static func tapToFocus(
        state: FocusExposureState,
        devicePoint: CGPoint
    ) -> FocusExposureState {
        var next = state
        next.normalizedDevicePoint = clampedDevicePoint(devicePoint)
        next.previewNormalizedPoint = nil
        next.isLocked = false
        next.exposureBiasEV = 0.0
        next.reticleRevision &+= 1
        return next
    }

    static func lockFocusAndExposure(
        state: FocusExposureState,
        devicePoint: CGPoint?
    ) -> FocusExposureState {
        var next = state
        let resolved = devicePoint ?? state.normalizedDevicePoint ?? CGPoint(x: 0.5, y: 0.5)
        next.normalizedDevicePoint = clampedDevicePoint(resolved)
        next.previewNormalizedPoint = nil
        next.isLocked = true
        next.reticleRevision &+= 1
        return next
    }

    static func unlock(state: FocusExposureState) -> FocusExposureState {
        var next = state
        next.normalizedDevicePoint = nil
        next.previewNormalizedPoint = nil
        next.isLocked = false
        next.exposureBiasEV = 0.0
        return next
    }

    static func setExposureBias(
        state: FocusExposureState,
        ev: Float,
        range: ClosedRange<Float> = defaultExposureBiasRange
    ) -> FocusExposureState {
        var next = state
        next.exposureBiasEV = clampedExposureBias(ev, in: range)
        return next
    }

    static func handleSubjectAreaChanged(state: FocusExposureState) -> FocusExposureState {
        guard !state.isLocked else { return state }
        var next = state
        next.normalizedDevicePoint = nil
        next.previewNormalizedPoint = nil
        next.exposureBiasEV = 0.0
        return next
    }

    static func resetForCameraSwitch(state: FocusExposureState) -> FocusExposureState {
        var next = state
        next.normalizedDevicePoint = nil
        next.previewNormalizedPoint = nil
        next.isLocked = false
        next.exposureBiasEV = 0.0
        return next
    }
}

// MARK: - Audio Input Routing & Peak Metering Models

nonisolated enum AudioInputPortKind: String, Equatable, Hashable, Sendable {
    case builtInMic
    case usbAudio
    case bluetooth
    case wiredHeadset
    case lineIn
    case other

    var systemImage: String {
        switch self {
        case .builtInMic: "iphone"
        case .usbAudio: "cable.connector"
        case .bluetooth: "airpodspro"
        case .wiredHeadset: "headphones"
        case .lineIn: "cable.coaxial"
        case .other: "mic.fill"
        }
    }

    var shortCategoryLabel: String {
        switch self {
        case .builtInMic: "Built-in"
        case .usbAudio: "USB-C"
        case .bluetooth: "Bluetooth"
        case .wiredHeadset: "Wired"
        case .lineIn: "Line In"
        case .other: "External"
        }
    }
}

nonisolated struct AudioInputDevice: Identifiable, Equatable, Hashable, Sendable {
    /// Local `AVAudioSessionPortDescription.uid`. Never logged, displayed, or synced to CloudKit.
    let id: String
    let name: String
    let kind: AudioInputPortKind

    var isExternal: Bool { kind != .builtInMic }
}

nonisolated enum AudioInputRouteAction: Equatable, Sendable {
    case keepCurrent
    case setPreferred(AudioInputDevice)
    case clearPreferred
}

nonisolated enum AudioInputRouteSelector {
    /// Resolves which `AudioInputDevice` should be active given an optional saved UID.
    /// - Returns the saved device when currently connected.
    /// - Returns `nil` when `savedUID == nil` (Automatic system routing).
    /// - Falls back to `currentActive ?? available.first` if the saved external mic is unplugged
    ///   without clearing the saved UID preference.
    static func resolvePreferredInput(
        savedUID: String?,
        available: [AudioInputDevice],
        currentActive: AudioInputDevice?
    ) -> AudioInputDevice? {
        guard let savedUID, !savedUID.isEmpty else {
            return nil
        }
        if let matched = available.first(where: { $0.id == savedUID }) {
            return matched
        }
        return currentActive ?? available.first
    }

    /// Computes whether `CaptureController` should write `AVAudioSession.setPreferredInput`.
    /// Prevents route-change loops on `.override`/`.categoryChange`, clears stale
    /// `AVAudioSession.preferredInput` when Automatic (`savedUID == nil`) is chosen,
    /// and auto-restores a saved external mic only on initial setup or reconnect while idle.
    static func routeAction(
        savedUID: String?,
        currentPreferredUID: String?,
        available: [AudioInputDevice],
        previousAvailableUIDs: Set<String>,
        isSessionSetup: Bool,
        isNewDeviceAvailable: Bool,
        isRecordingOrTransitioning: Bool
    ) -> AudioInputRouteAction {
        guard !isRecordingOrTransitioning else { return .keepCurrent }

        if let savedUID, !savedUID.isEmpty {
            guard let target = available.first(where: { $0.id == savedUID }) else {
                return .keepCurrent
            }
            let shouldApplyOnSetup = isSessionSetup && currentPreferredUID != savedUID
            let justReconnected = isNewDeviceAvailable
                && !previousAvailableUIDs.contains(savedUID)
                && currentPreferredUID != savedUID
            if shouldApplyOnSetup || justReconnected {
                return .setPreferred(target)
            }
            return .keepCurrent
        }

        // Automatic mode (`savedUID == nil`): clear any stale process-wide preferredInput on session setup.
        if isSessionSetup, currentPreferredUID != nil {
            return .clearPreferred
        }
        return .keepCurrent
    }
}

nonisolated struct AudioMeterSample: Equatable, Sendable {
    static let floorDecibels: Double = -60.0

    let rmsLinear: CGFloat
    let peakLinear: CGFloat
    let rmsDecibels: Double
    let peakDecibels: Double
    let isClipping: Bool

    static func decibels(fromLinear linear: Double) -> Double {
        guard linear.isFinite, linear > 0 else { return floorDecibels }
        return max(floorDecibels, min(0.0, 20.0 * log10(linear)))
    }

    static func normalizedLevel(fromDecibels decibels: Double) -> CGFloat {
        guard decibels.isFinite else { return 0 }
        let clamped = max(floorDecibels, min(0.0, decibels))
        return CGFloat((clamped - floorDecibels) / abs(floorDecibels))
    }
}

nonisolated struct AudioMeterSnapshot: Equatable, Sendable {
    let rmsNormalized: CGFloat
    let peakHoldNormalized: CGFloat
    let peakDecibels: Double
    let isClippingLatched: Bool

    static let silent = AudioMeterSnapshot(
        rmsNormalized: 0,
        peakHoldNormalized: 0,
        peakDecibels: AudioMeterSample.floorDecibels,
        isClippingLatched: false
    )

    /// Coarse VoiceOver bucket preventing 15 Hz screen-reader spam.
    var accessibilityLevelBucket: String {
        if isClippingLatched { return "Clipping" }
        if peakDecibels >= -6.0 { return "Loud" }
        if peakDecibels >= -36.0 { return "Active" }
        return "Quiet"
    }
}

/// Thread-safe, `NSLock`-protected audio meter coalescer running on `sampleQueue`.
/// Throttles UI emissions to 15 Hz, suppresses idle silence (0 Hz when settled silent),
/// maintains a 0.9 s peak-hold needle with 18 dB/s smooth decay, and latches clipping for 1.5 s.
nonisolated final class AudioMeterCoalescer: @unchecked Sendable {
    static let publicationInterval: TimeInterval = 1.0 / 15.0
    static let peakHoldDuration: TimeInterval = 0.9
    static let peakDecayRateDBPerSecond: Double = 18.0
    static let clipLatchDuration: TimeInterval = 1.5

    private let lock = NSLock()
    private var windowMaxRMSDB: Double = AudioMeterSample.floorDecibels
    private var windowMaxPeakDB: Double = AudioMeterSample.floorDecibels
    private var windowClipping: Bool = false
    private var hasPendingSample: Bool = false
    private var lastPublicationTime: TimeInterval = -TimeInterval.infinity

    private var peakHoldDB: Double = AudioMeterSample.floorDecibels
    private var peakHoldUntil: TimeInterval = -TimeInterval.infinity
    private var clipLatchUntil: TimeInterval = -TimeInterval.infinity
    private var isSettledSilent: Bool = true

    func snapshotToPublish(
        for sample: AudioMeterSample,
        at timestamp: TimeInterval
    ) -> AudioMeterSnapshot? {
        lock.withLock {
            if !hasPendingSample {
                windowMaxRMSDB = sample.rmsDecibels
                windowMaxPeakDB = sample.peakDecibels
                windowClipping = sample.isClipping
                hasPendingSample = true
            } else {
                windowMaxRMSDB = max(windowMaxRMSDB, sample.rmsDecibels)
                windowMaxPeakDB = max(windowMaxPeakDB, sample.peakDecibels)
                windowClipping = windowClipping || sample.isClipping
            }

            guard timestamp - lastPublicationTime >= Self.publicationInterval else {
                return nil
            }

            let previousPublicationTime = lastPublicationTime
            let rmsDB = windowMaxRMSDB
            let peakDB = windowMaxPeakDB
            let clipped = windowClipping

            hasPendingSample = false
            windowMaxRMSDB = AudioMeterSample.floorDecibels
            windowMaxPeakDB = AudioMeterSample.floorDecibels
            windowClipping = false
            lastPublicationTime = timestamp

            if peakDB >= peakHoldDB {
                peakHoldDB = peakDB
                peakHoldUntil = timestamp + Self.peakHoldDuration
            } else if timestamp > peakHoldUntil {
                let decayStart = max(previousPublicationTime, peakHoldUntil)
                let decayElapsed = max(0, timestamp - decayStart)
                peakHoldDB = max(
                    peakDB,
                    max(
                        AudioMeterSample.floorDecibels,
                        peakHoldDB - Self.peakDecayRateDBPerSecond * decayElapsed
                    )
                )
            }

            if clipped {
                clipLatchUntil = max(clipLatchUntil, timestamp + Self.clipLatchDuration)
            }
            let isClipLatched = timestamp < clipLatchUntil

            let rmsNormalized = AudioMeterSample.normalizedLevel(fromDecibels: rmsDB)
            let peakHoldNormalized = AudioMeterSample.normalizedLevel(fromDecibels: peakHoldDB)
            let nowSilent = rmsNormalized < 0.005 && peakHoldNormalized < 0.005 && !isClipLatched

            if nowSilent {
                if isSettledSilent {
                    return nil
                }
                isSettledSilent = true
                return .silent
            }

            isSettledSilent = false
            return AudioMeterSnapshot(
                rmsNormalized: rmsNormalized,
                peakHoldNormalized: peakHoldNormalized,
                peakDecibels: peakDB,
                isClippingLatched: isClipLatched
            )
        }
    }

    func resetClipLatch() {
        lock.withLock {
            clipLatchUntil = -TimeInterval.infinity
            windowClipping = false
        }
    }

    func reset() {
        lock.withLock {
            windowMaxRMSDB = AudioMeterSample.floorDecibels
            windowMaxPeakDB = AudioMeterSample.floorDecibels
            windowClipping = false
            hasPendingSample = false
            lastPublicationTime = -TimeInterval.infinity
            peakHoldDB = AudioMeterSample.floorDecibels
            peakHoldUntil = -TimeInterval.infinity
            clipLatchUntil = -TimeInterval.infinity
            isSettledSilent = true
        }
    }
}

/// Isolated `@Observable` leaf store held as `@ObservationIgnored` on `CaptureController`.
/// Only tiny meter views observe `snapshot`, preventing 15 Hz body invalidations on `PromptSessionView`.
@Observable
@MainActor
final class AudioMeterStore {
    private(set) var snapshot: AudioMeterSnapshot = .silent

    func update(_ next: AudioMeterSnapshot) {
        guard snapshot != next else { return }
        snapshot = next
    }

    func clearClipLatch() {
        guard snapshot.isClippingLatched else { return }
        snapshot = AudioMeterSnapshot(
            rmsNormalized: snapshot.rmsNormalized,
            peakHoldNormalized: snapshot.peakHoldNormalized,
            peakDecibels: snapshot.peakDecibels,
            isClippingLatched: false
        )
    }

    func reset() {
        guard snapshot != .silent else { return }
        snapshot = .silent
    }
}

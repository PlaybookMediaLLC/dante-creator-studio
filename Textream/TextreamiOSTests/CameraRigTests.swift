@preconcurrency import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import Foundation
import Testing
@testable import TextreamiOS

struct CameraRigTests {

    // MARK: - AC-1: CaptureFormatSelector & NTSC Clamping

    @Test
    func formatSelectorFiltersResolutionsAndFrameRatesPerLens() {
        let rearProFormats: [CaptureFormatDescriptor] = [
            makeFormat(index: 0, width: 1920, height: 1080, ranges: [(3, 30)], isBinned: true, maxZoom: 6),
            makeFormat(index: 1, width: 1920, height: 1080, ranges: [(3, 60)], isBinned: false, maxZoom: 15),
            makeFormat(index: 2, width: 3840, height: 2160, ranges: [(3, 30)], isBinned: false, maxZoom: 15),
            makeFormat(index: 3, width: 3840, height: 2160, ranges: [(3, 60)], isBinned: false, maxZoom: 15)
        ]

        #expect(CaptureFormatSelector.supportedResolutions(in: rearProFormats) == [.hd1080, .uhd4K])
        #expect(CaptureFormatSelector.supportedFrameRates(for: .hd1080, in: rearProFormats) == [.fps24, .fps30, .fps60])
        #expect(CaptureFormatSelector.supportedFrameRates(for: .uhd4K, in: rearProFormats) == [.fps24, .fps30, .fps60])

        // Front TrueDepth: 4K up to 30fps only, 1080p up to 60fps
        let frontTrueDepthFormats: [CaptureFormatDescriptor] = [
            makeFormat(index: 0, width: 1920, height: 1080, ranges: [(3, 60)], isBinned: false, maxZoom: 4),
            makeFormat(index: 1, width: 3840, height: 2160, ranges: [(3, 30)], isBinned: false, maxZoom: 4)
        ]
        #expect(CaptureFormatSelector.supportedResolutions(in: frontTrueDepthFormats) == [.hd1080, .uhd4K])
        #expect(CaptureFormatSelector.supportedFrameRates(for: .uhd4K, in: frontTrueDepthFormats) == [.fps24, .fps30])
        #expect(CaptureFormatSelector.supportedFrameRates(for: .hd1080, in: frontTrueDepthFormats) == [.fps24, .fps30, .fps60])

        // Legacy 1080p 30fps-only lens
        let legacyFormats: [CaptureFormatDescriptor] = [
            makeFormat(index: 0, width: 1920, height: 1080, ranges: [(15, 30)], isBinned: true, maxZoom: 2)
        ]
        #expect(CaptureFormatSelector.supportedResolutions(in: legacyFormats) == [.hd1080])
        #expect(CaptureFormatSelector.supportedFrameRates(for: .hd1080, in: legacyFormats) == [.fps24, .fps30])
    }

    @Test
    func formatSelectorRespectsDisjointRangesAndNTSCFractionalRates() {
        // Disjoint ranges: 23.976..29.97 and 59.94..59.94 (gap at 45 fps, NTSC at 24/30/60)
        let ntscFormat = makeFormat(
            index: 0,
            width: 3840,
            height: 2160,
            ranges: [(23.976, 29.97), (59.94, 59.94)],
            isBinned: false,
            maxZoom: 12
        )
        #expect(ntscFormat.supports(fps: .fps24))
        #expect(ntscFormat.supports(fps: .fps30))
        #expect(ntscFormat.supports(fps: .fps60))

        // Disjoint ranges that skip 30fps (e.g., 15..24 and 60..60) must NOT match 30fps
        let gappedFormat = makeFormat(
            index: 1,
            width: 3840,
            height: 2160,
            ranges: [(15, 24), (60, 60)],
            isBinned: false,
            maxZoom: 12
        )
        #expect(gappedFormat.supports(fps: .fps24))
        #expect(!gappedFormat.supports(fps: .fps30))
        #expect(gappedFormat.supports(fps: .fps60))

        // CMTime clamping prevents NSInvalidArgumentException when hardware minFrameDuration is 1001/60000 (59.94)
        let ntscMinDuration = CMTime(value: 1001, timescale: 60_000)
        let ntscMaxDuration = CMTime(value: 1001, timescale: 24_000)
        let clamped60 = CaptureFormatSelector.clampedFrameDuration(
            for: .fps60,
            minFrameDuration: ntscMinDuration,
            maxFrameDuration: ntscMaxDuration
        )
        #expect(CMTimeCompare(clamped60, ntscMinDuration) == 0)

        // 1/24 (24.0 fps) is shorter than 1001/24000 (23.976 fps), so it sits inside [1001/60000, 1001/24000]
        let exact24 = CaptureFormatSelector.clampedFrameDuration(
            for: .fps24,
            minFrameDuration: ntscMinDuration,
            maxFrameDuration: ntscMaxDuration
        )
        #expect(CMTimeCompare(exact24, CMTime(value: 1, timescale: 24)) == 0)

        // Fixed 23.976 fps range clamps 1/24 up to 1001/24000
        let clampedFixed23976 = CaptureFormatSelector.clampedFrameDuration(
            for: .fps24,
            minFrameDuration: ntscMaxDuration,
            maxFrameDuration: ntscMaxDuration
        )
        #expect(CMTimeCompare(clampedFixed23976, ntscMaxDuration) == 0)

        // Range whose slowest rate is 25 fps (maxFrameDuration = 1/25) clamps 1/24 down to 1/25
        let max25Duration = CMTime(value: 1, timescale: 25)
        let clampedUpper = CaptureFormatSelector.clampedFrameDuration(
            for: .fps24,
            minFrameDuration: ntscMinDuration,
            maxFrameDuration: max25Duration
        )
        #expect(CMTimeCompare(clampedUpper, max25Duration) == 0)
    }

    @Test
    func formatSelectorScoresEightBitSDRAndHighMaxZoomOverTenBit() {
        let formats: [CaptureFormatDescriptor] = [
            // 10-bit HLG-only format (should lose to 8-bit SDR)
            makeFormat(
                index: 0,
                width: 3840,
                height: 2160,
                ranges: [(3, 60)],
                isBinned: false,
                isTenBit: true,
                isFullRange: false,
                supportsSDR: false,
                maxZoom: 15
            ),
            // 8-bit SDR video-range (420v) with lower zoom
            makeFormat(
                index: 1,
                width: 3840,
                height: 2160,
                ranges: [(3, 60)],
                isBinned: false,
                isTenBit: false,
                isFullRange: false,
                supportsSDR: true,
                maxZoom: 8
            ),
            // 8-bit SDR full-range (420f) with high zoom (e.g., modern iPhone 4K60 that also lists HLG)
            makeFormat(
                index: 2,
                width: 3840,
                height: 2160,
                ranges: [(3, 60)],
                isBinned: false,
                isTenBit: false,
                isFullRange: true,
                supportsSDR: true,
                maxZoom: 15
            )
        ]

        let resolved = CaptureFormatSelector.resolveTarget(
            preferredResolution: .uhd4K,
            preferredFrameRate: .fps60,
            in: formats
        )
        #expect(resolved == ResolvedCaptureFormat(formatIndex: 2, resolution: .uhd4K, frameRate: .fps60))

        // Camera-switch fallback: Rear 4K60 -> Front (4K30 max) -> steps down to 4K30 cleanly
        let frontFormats: [CaptureFormatDescriptor] = [
            makeFormat(index: 0, width: 1920, height: 1080, ranges: [(3, 60)], isBinned: false, maxZoom: 4),
            makeFormat(index: 1, width: 3840, height: 2160, ranges: [(3, 30)], isBinned: false, maxZoom: 4)
        ]
        let frontFallback = CaptureFormatSelector.resolveTarget(
            preferredResolution: .uhd4K,
            preferredFrameRate: .fps60,
            in: frontFormats
        )
        #expect(frontFallback == ResolvedCaptureFormat(formatIndex: 1, resolution: .uhd4K, frameRate: .fps30))
    }

    // MARK: - AC-1: CameraZoomMapper

    @Test
    func zoomMapperHandlesVirtualMultiLensSingleLensNarrowAndCenterStage() {
        let tripleCamera = CameraZoomMapper(
            hasUltraWideConstituent: true,
            wideSwitchOverFactor: 2.0,
            minZoomFactor: 1.0,
            maxZoomFactor: 15.0
        )
        #expect(tripleCamera.availablePresets == [.ultraWide, .wide, .telephoto2x])
        #expect(tripleCamera.defaultZoomFactor == 2.0)
        #expect(tripleCamera.hardwareZoomFactor(for: .ultraWide) == 1.0)
        #expect(tripleCamera.hardwareZoomFactor(for: .wide) == 2.0)
        #expect(tripleCamera.hardwareZoomFactor(for: .telephoto2x) == 4.0)
        #expect(tripleCamera.nearestPreset(forHardwareZoomFactor: 2.0) == .wide)
        #expect(abs(tripleCamera.displayZoomMultiplier(forHardwareZoomFactor: 4.0) - 2.0) < 0.001)

        let singleWide = CameraZoomMapper(
            hasUltraWideConstituent: false,
            wideSwitchOverFactor: 1.0,
            minZoomFactor: 1.0,
            maxZoomFactor: 5.0
        )
        #expect(singleWide.availablePresets == [.wide, .telephoto2x])
        #expect(singleWide.hardwareZoomFactor(for: .ultraWide) == nil)
        #expect(singleWide.hardwareZoomFactor(for: .wide) == 1.0)
        #expect(singleWide.hardwareZoomFactor(for: .telephoto2x) == 2.0)

        let narrowZoom = CameraZoomMapper(
            hasUltraWideConstituent: false,
            wideSwitchOverFactor: 1.0,
            minZoomFactor: 0.5, // malformed < 1.0 must sanitize to 1.0
            maxZoomFactor: 1.5
        )
        #expect(narrowZoom.availablePresets == [.wide])
        #expect(narrowZoom.minZoomFactor == 1.0)
        #expect(narrowZoom.hardwareZoomFactor(for: .wide) == 1.0)

        let centerStageActive = CameraZoomMapper(
            hasUltraWideConstituent: true,
            wideSwitchOverFactor: 2.0,
            minZoomFactor: 1.0,
            maxZoomFactor: 10.0,
            isCenterStageActive: true
        )
        #expect(centerStageActive.availablePresets == [.wide])
        #expect(centerStageActive.hardwareZoomFactor(for: .ultraWide) == nil)
    }

    // MARK: - AC-2: FocusExposureStateMachine, PromptStageTapRouter, Reticle & Duo Mirroring

    @Test
    func focusExposureStateMachineClampsAndPreservesLockOnSubjectAreaChange() {
        var state = FocusExposureState()
        state = FocusExposureStateMachine.tapToFocus(
            state: state,
            devicePoint: CGPoint(x: 1.4, y: -0.2)
        )
        #expect(state.normalizedDevicePoint == CGPoint(x: 1.0, y: 0.0))
        #expect(!state.isLocked)
        #expect(state.reticleRevision == 1)

        // Subject area change resets unlocked focus
        let afterUnlockedMove = FocusExposureStateMachine.handleSubjectAreaChanged(state: state)
        #expect(afterUnlockedMove.normalizedDevicePoint == nil)

        // Lock at tapped subject + adjust EV bias
        state = FocusExposureStateMachine.lockFocusAndExposure(
            state: state,
            devicePoint: CGPoint(x: 0.45, y: 0.35)
        )
        state = FocusExposureStateMachine.setExposureBias(state: state, ev: 4.5)
        #expect(state.isLocked)
        #expect(state.exposureBiasEV == 2.0)

        // Subject area change MUST NOT clear locked AE/AF
        let afterLockedMove = FocusExposureStateMachine.handleSubjectAreaChanged(state: state)
        #expect(afterLockedMove.isLocked)
        #expect(afterLockedMove.normalizedDevicePoint == CGPoint(x: 0.45, y: 0.35))
        #expect(afterLockedMove.exposureBiasEV == 2.0)

        // Camera switch resets everything cleanly
        let afterSwitch = FocusExposureStateMachine.resetForCameraSwitch(state: afterLockedMove)
        #expect(!afterSwitch.isLocked)
        #expect(afterSwitch.normalizedDevicePoint == nil)
        #expect(afterSwitch.exposureBiasEV == 0.0)

        // Safe EV range sanitization when device reports inverted bounds
        let invertedRange = FocusExposureStateMachine.safeExposureBiasRange(deviceMin: 1.0, deviceMax: -1.0)
        #expect(invertedRange == 0.0...0.0)
    }

    @Test
    func promptStageTapRouterSeparatesWordsBlankLinesMarginsAndDeceleration() {
        let lineRect = CGRect(x: 20, y: 120, width: 260, height: 40)

        // Tap inside rendered word line -> jumpToWord
        #expect(
            PromptStageTapRouter.routeTap(
                containerPoint: CGPoint(x: 100, y: 140),
                lineUsedRect: lineRect,
                hasVisibleText: true,
                resolvedWordOffset: 42,
                isDecelerating: false,
                allowsCameraFocusGestures: true
            ) == .jumpToWord(42)
        )

        // Tap on empty margin outside line -> cameraTapToFocus
        #expect(
            PromptStageTapRouter.routeTap(
                containerPoint: CGPoint(x: 100, y: 340),
                lineUsedRect: lineRect,
                hasVisibleText: true,
                resolvedWordOffset: 42,
                isDecelerating: false,
                allowsCameraFocusGestures: true
            ) == .cameraTapToFocus
        )

        // Tap on blank "\n\n" line (hasVisibleText == false) -> cameraTapToFocus
        #expect(
            PromptStageTapRouter.routeTap(
                containerPoint: CGPoint(x: 100, y: 140),
                lineUsedRect: lineRect,
                hasVisibleText: false,
                resolvedWordOffset: 42,
                isDecelerating: false,
                allowsCameraFocusGestures: true
            ) == .cameraTapToFocus
        )

        // Tap while scroll view is decelerating -> .none (no stray focus!)
        #expect(
            PromptStageTapRouter.routeTap(
                containerPoint: CGPoint(x: 100, y: 340),
                lineUsedRect: lineRect,
                hasVisibleText: false,
                resolvedWordOffset: 42,
                isDecelerating: true,
                allowsCameraFocusGestures: true
            ) == .none
        )

        // Camera off -> preserves existing nearest-word fallback
        #expect(
            PromptStageTapRouter.routeTap(
                containerPoint: CGPoint(x: 100, y: 340),
                lineUsedRect: lineRect,
                hasVisibleText: false,
                resolvedWordOffset: 42,
                isDecelerating: false,
                allowsCameraFocusGestures: false
            ) == .jumpToWord(42)
        )

        // Reticle badge flips below reticle near top chrome (static threshold and dynamic 2-row top chrome)
        #expect(FocusReticleOverlay.placesLockBadgeBelowReticle(reticleCenterY: 60))
        #expect(!FocusReticleOverlay.placesLockBadgeBelowReticle(reticleCenterY: 140))
        #expect(FocusReticleOverlay.placesLockBadgeBelowReticle(reticleCenterY: 180, topClearance: 151))
        #expect(!FocusReticleOverlay.placesLockBadgeBelowReticle(reticleCenterY: 260, topClearance: 151))

        // iPhone Duo rear multi-lens constituent device mirroring
        let facing = CameraFacing(
            forwardDeviceIDs: ["rear-wide-constituent"],
            backwardDeviceIDs: ["front-inner"]
        )
        #expect(
            facing.previewIsMirrored(
                deviceID: "rear-triple-virtual",
                position: .back,
                constituentDeviceIDs: ["rear-ultrawide", "rear-wide-constituent"]
            )
        )
    }

    // MARK: - AC-3: Multi-Channel / 24-bit PCM DSP, Coalescer, Routing & SpeechFollower Format Guard

    @Test
    func audioSampleMeterHandlesInt16Min24BitPackedAndUnpackedAndNonInterleavedStereo() throws {
        // 1. Int16.min (-32768) must not overflow and must register peak == 1.0 + clipping
        let int16Buffer = try makeInt16SampleBuffer(samples: [Int16.min, 0, 16_384, -16_384])
        let int16Measured = try #require(AudioSampleLevelMeter.measure(from: int16Buffer))
        #expect(abs(int16Measured.peakLinear - 1.0) < 0.001)
        #expect(int16Measured.isClipping)

        // 2. 24-bit packed signed little-endian LPCM (3 bytes/sample)
        // +0.5 full scale == 4_194_304 (0x400000 -> LE bytes: 0x00, 0x00, 0x40)
        // -0.5 full scale == -4_194_304 (0xC00000 -> LE bytes: 0x00, 0x00, 0xC0)
        let pcm24Bytes: [UInt8] = [
            0x00, 0x00, 0x40,
            0x00, 0x00, 0xC0,
            0x00, 0x00, 0x40,
            0x00, 0x00, 0xC0
        ]
        let pcm24Buffer = try make24BitLESampleBuffer(bytes: pcm24Bytes)
        let pcm24Measured = try #require(AudioSampleLevelMeter.measure(from: pcm24Buffer))
        #expect(abs(pcm24Measured.rmsLinear - 0.5) < 0.002)
        #expect(abs(pcm24Measured.peakLinear - 0.5) < 0.002)
        #expect(!pcm24Measured.isClipping)

        // 2b. Unpacked 24-in-32 signed LE LPCM (4 bytes/sample, high-aligned AND low-aligned)
        let halfHigh: Int32 = 1_073_741_824 // +0.5 in high-aligned 32-bit container
        let unpackedHighBuffer = try makeUnpacked24In32SampleBuffer(
            samples: [halfHigh, -halfHigh, halfHigh, -halfHigh],
            alignedHigh: true
        )
        let unpackedHighMeasured = try #require(AudioSampleLevelMeter.measure(from: unpackedHighBuffer))
        #expect(abs(unpackedHighMeasured.rmsLinear - 0.5) < 0.002)
        #expect(!unpackedHighMeasured.isClipping)

        let halfLow: Int32 = 4_194_304 // +0.5 in low-aligned 24-bit signed
        let unpackedLowBuffer = try makeUnpacked24In32SampleBuffer(
            samples: [halfLow, -halfLow, halfLow, -halfLow],
            alignedHigh: false
        )
        let unpackedLowMeasured = try #require(AudioSampleLevelMeter.measure(from: unpackedLowBuffer))
        #expect(abs(unpackedLowMeasured.rmsLinear - 0.5) < 0.002)
        #expect(!unpackedLowMeasured.isClipping)

        // 3. Big-endian LPCM rejected cleanly (returns nil)
        let bigEndianBuffer = try makeBigEndianInt16SampleBuffer(samples: [0, 1000])
        #expect(AudioSampleLevelMeter.measure(from: bigEndianBuffer) == nil)

        // 4. Non-interleaved 2-buffer stereo CMSampleBuffer (single-TX wireless mic: ch0 active, ch1 silent)
        // Must report maxChannelRMS (~0.5), NOT diluted ~0.353 (-3 dB)!
        let stereoBuffer = try makeNonInterleavedStereoFloatBuffer(
            left: [0.5, -0.5, 0.5, -0.5],
            right: [0.0, 0.0, 0.0, 0.0]
        )
        let stereoMeasured = try #require(AudioSampleLevelMeter.measure(from: stereoBuffer))
        #expect(abs(stereoMeasured.rmsLinear - 0.5) < 0.001)
        #expect(abs(stereoMeasured.peakLinear - 0.5) < 0.001)
        #expect(!stereoMeasured.isClipping)
        // normalizedRMS delegates cleanly to measure(from:)?.rmsLinear
        let delegatedRMS = try #require(AudioSampleLevelMeter.normalizedRMS(from: stereoBuffer))
        #expect(abs(delegatedRMS - 0.5) < 0.001)

        // 5. Per-channel consecutive hot sample clipping vs non-consecutive spikes
        let nonConsecutive = AudioSampleLevelMeter.measure([0.99, 0.1, 0.99, 0.1])
        #expect(!nonConsecutive.isClipping)
        let consecutive = AudioSampleLevelMeter.measure([0.1, 0.99, 0.99, 0.1])
        #expect(consecutive.isClipping)
    }

    @Test
    func audioMeterCoalescerThrottlesSuppressesIdleSilenceDecaysSmoothlyAndClearsClipLatch() throws {
        let coalescer = AudioMeterCoalescer()

        // Settled silence emits 0 updates (0 Hz idle CPU)
        let silentSample = AudioMeterSample(
            rmsLinear: 0,
            peakLinear: 0,
            rmsDecibels: -60,
            peakDecibels: -60,
            isClipping: false
        )
        #expect(coalescer.snapshotToPublish(for: silentSample, at: 1.0) == nil)

        // Hot clipping sample publishes immediately and latches clip for 1.5s
        let hotSample = AudioMeterSample(
            rmsLinear: 0.5,
            peakLinear: 1.0,
            rmsDecibels: -6.0,
            peakDecibels: 0.0,
            isClipping: true
        )
        let first = try #require(coalescer.snapshotToPublish(for: hotSample, at: 2.0))
        #expect(first.isClippingLatched)
        #expect(abs(first.peakHoldNormalized - 1.0) < 0.001)
        #expect(first.accessibilityLevelBucket == "Clipping")

        // Within 1/15s window -> throttled (nil)
        #expect(coalescer.snapshotToPublish(for: silentSample, at: 2.02) == nil)

        // During 0.9s peak-hold window (t = 2.5s): peak-hold stays pinned at 0 dB (1.0)
        let duringHold = try #require(coalescer.snapshotToPublish(for: silentSample, at: 2.5))
        #expect(abs(duringHold.peakHoldNormalized - 1.0) < 0.001)
        #expect(duringHold.isClippingLatched)

        // 0.5s AFTER peakHoldUntil (2.9s + 0.5s = 3.4s): decayed by exactly 0.5 * 18 = 9 dB -> -9 dB (51/60 = 0.85)
        let afterDecay = try #require(coalescer.snapshotToPublish(for: silentSample, at: 3.4))
        #expect(abs(afterDecay.peakHoldNormalized - (51.0 / 60.0)) < 0.02)
        #expect(afterDecay.isClippingLatched)

        // Clip latch clears automatically after 1.5s (t = 3.6s > 3.5s)
        let afterClipExpiry = try #require(coalescer.snapshotToPublish(for: silentSample, at: 3.6))
        #expect(!afterClipExpiry.isClippingLatched)

        // Pending window clip cleared by resetClipLatch()
        _ = coalescer.snapshotToPublish(for: hotSample, at: 3.61) // buffered inside window
        coalescer.resetClipLatch()
        let afterManualReset = try #require(coalescer.snapshotToPublish(for: silentSample, at: 3.7))
        #expect(!afterManualReset.isClippingLatched)

        // Post-decay return to silence emits `.silent` ONCE, then suppresses subsequent silence (0 Hz idle)
        let settledSilent = try #require(coalescer.snapshotToPublish(for: silentSample, at: 12.0))
        #expect(settledSilent == .silent)
        #expect(coalescer.snapshotToPublish(for: silentSample, at: 12.2) == nil)
    }

    @Test
    func audioInputRouteSelectorAndSpeechFormatFingerprint() {
        let builtIn = AudioInputDevice(id: "builtin-1", name: "iPhone Microphone", kind: .builtInMic)
        let djiMic = AudioInputDevice(id: "usb-dji-2", name: "DJI Mic 2", kind: .usbAudio)
        let airPods = AudioInputDevice(id: "bt-airpods", name: "AirPods Pro", kind: .bluetooth)

        // Saved external mic connected -> selected
        #expect(
            AudioInputRouteSelector.resolvePreferredInput(
                savedUID: "usb-dji-2",
                available: [builtIn, djiMic, airPods],
                currentActive: builtIn
            ) == djiMic
        )

        // Automatic (nil) -> returns nil (let iOS manage system route)
        #expect(
            AudioInputRouteSelector.resolvePreferredInput(
                savedUID: nil,
                available: [builtIn, djiMic],
                currentActive: djiMic
            ) == nil
        )

        // Saved external mic unplugged -> falls back to current active / built-in
        #expect(
            AudioInputRouteSelector.resolvePreferredInput(
                savedUID: "usb-dji-2",
                available: [builtIn],
                currentActive: builtIn
            ) == builtIn
        )

        // routeAction: Automatic mode clears stale process-wide preferredInput on session setup
        #expect(
            AudioInputRouteSelector.routeAction(
                savedUID: nil,
                currentPreferredUID: "usb-dji-2",
                available: [builtIn, djiMic],
                previousAvailableUIDs: [],
                isSessionSetup: true,
                isNewDeviceAvailable: false,
                isRecordingOrTransitioning: false
            ) == .clearPreferred
        )

        // routeAction: Saved mic applied on initial setup & on reconnect, never while recording or on .override
        #expect(
            AudioInputRouteSelector.routeAction(
                savedUID: "usb-dji-2",
                currentPreferredUID: nil,
                available: [builtIn, djiMic],
                previousAvailableUIDs: ["builtin-1"],
                isSessionSetup: false,
                isNewDeviceAvailable: true,
                isRecordingOrTransitioning: false
            ) == .setPreferred(djiMic)
        )
        #expect(
            AudioInputRouteSelector.routeAction(
                savedUID: "usb-dji-2",
                currentPreferredUID: nil,
                available: [builtIn, djiMic],
                previousAvailableUIDs: ["builtin-1"],
                isSessionSetup: false,
                isNewDeviceAvailable: true,
                isRecordingOrTransitioning: true
            ) == .keepCurrent
        )
        #expect(
            AudioInputRouteSelector.routeAction(
                savedUID: "usb-dji-2",
                currentPreferredUID: nil,
                available: [builtIn, djiMic],
                previousAvailableUIDs: ["builtin-1", "usb-dji-2"],
                isSessionSetup: false,
                isNewDeviceAvailable: false,
                isRecordingOrTransitioning: false
            ) == .keepCurrent
        )

        // SpeechFollower format fingerprint restart detection
        let builtInFormat = AudioFormatFingerprint(sampleRate: 48_000, channels: 1, formatFlags: 12, bitsPerChannel: 16)
        let btHFPFormat = AudioFormatFingerprint(sampleRate: 16_000, channels: 1, formatFlags: 12, bitsPerChannel: 16)
        #expect(!AudioFormatFingerprint.requiresRestart(current: builtInFormat, incoming: builtInFormat))
        #expect(AudioFormatFingerprint.requiresRestart(current: builtInFormat, incoming: btHFPFormat))
        #expect(!AudioFormatFingerprint.requiresRestart(current: nil, incoming: btHFPFormat))

        // Preserve existing audio analysis vs new metering output contracts
        #expect(
            !CaptureController.shouldInstallAudioAnalysisOutput(
                audioEnabled: true,
                audioAnalysisEnabled: false
            )
        )
        #expect(
            CaptureController.shouldInstallAudioDataOutput(
                audioEnabled: true,
                audioAnalysisEnabled: false,
                audioMeteringEnabled: true
            )
        )
        #expect(
            CaptureController.preferredCameraDeviceTypes == [
                .builtInWideAngleCamera,
                .builtInUltraWideCamera
            ]
        )
    }

    // MARK: - AC-4: FramingGuideGeometry, CreatorPreset & AppModel Persistence

    @Test
    func framingGuideGeometryComputesExactSafeZonesAcrossDevicesAndGravities() {
        // Zero-size guard
        #expect(FramingGuideGeometry.compute(in: .zero) == .zero)

        let sizes: [CGSize] = [
            CGSize(width: 393, height: 852),   // iPhone portrait (19.5:9)
            CGSize(width: 852, height: 393),   // iPhone landscape
            CGSize(width: 834, height: 1194),  // iPad portrait
            CGSize(width: 1194, height: 834),  // iPad landscape
            CGSize(width: 455, height: 669)    // Folded Duo stage
        ]

        for size in sizes {
            let bounds = CGRect(origin: .zero, size: size)
            for gravity in [FramingVideoGravity.resizeAspect, .resizeAspectFill] {
                let rects = FramingGuideGeometry.compute(
                    in: size,
                    videoAspect: size.width > size.height ? (16.0 / 9.0) : (9.0 / 16.0),
                    videoGravity: gravity,
                    showSocialSafeZones: true
                )
                #expect(!rects.socialFrameRect.isEmpty)
                #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(rects.socialFrameRect))
                #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(rects.topUnsafeRect))
                #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(rects.bottomUnsafeRect))
                #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(rects.trailingActionRect))
                #expect(bounds.insetBy(dx: -0.5, dy: -0.5).contains(rects.safeInteriorRect))
                #expect(abs((rects.socialFrameRect.width / rects.socialFrameRect.height) - (9.0 / 16.0)) < 0.01)
                #expect(rects.ruleOfThirdsRect == rects.socialFrameRect)
                #expect(rects.ruleOfThirdsVerticalX.count == 2)
                #expect(rects.ruleOfThirdsHorizontalY.count == 2)
            }
        }

        // Tabletop fold: landscape stage (669 x 455) hosting portrait 9:16 sensor preview via recordedVideoRectOverride
        let tabletopStage = CGSize(width: 669, height: 455)
        let portraitSensorWidth = 455.0 * (9.0 / 16.0)
        let sensorRect = CGRect(
            x: (669.0 - portraitSensorWidth) * 0.5,
            y: 0,
            width: portraitSensorWidth,
            height: 455.0
        )
        let tabletopRects = FramingGuideGeometry.compute(
            in: tabletopStage,
            showSocialSafeZones: true,
            recordedVideoRectOverride: sensorRect
        )
        #expect(abs(tabletopRects.socialFrameRect.width - portraitSensorWidth) < 0.5)
        #expect(abs(tabletopRects.socialFrameRect.height - 455.0) < 0.5)

        // When safe zones are OFF on landscape 16:9 video, Rule-of-Thirds tracks recorded video rect, not 9:16 crop
        let landscapeNoSafe = FramingGuideGeometry.compute(
            in: CGSize(width: 852, height: 393),
            videoAspect: 16.0 / 9.0,
            videoGravity: .resizeAspectFill,
            showSocialSafeZones: false
        )
        #expect(landscapeNoSafe.ruleOfThirdsRect.width > landscapeNoSafe.socialFrameRect.width)
    }

    @MainActor
    @Test
    func appModelPersistsCaptureRigSettingsAndPresetSafeZones() {
        let suiteName = "CameraRigTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults)
        model.captureResolution = .uhd4K
        model.captureFrameRate = .fps60
        model.preferredAudioInputUID = "usb-rode-wireless-pro"
        model.showSocialSafeZones = true
        model.showRuleOfThirdsGrid = true

        let restored = AppModel(defaults: defaults)
        #expect(restored.captureResolution == .uhd4K)
        #expect(restored.captureFrameRate == .fps60)
        #expect(restored.preferredAudioInputUID == "usb-rode-wireless-pro")
        #expect(restored.showSocialSafeZones)
        #expect(restored.showRuleOfThirdsGrid)

        let config = restored.configuration()
        #expect(config.captureRigSettings.resolution == .uhd4K)
        #expect(config.captureRigSettings.frameRate == .fps60)
        #expect(config.captureRigSettings.preferredAudioInputUID == "usb-rode-wireless-pro")
        #expect(config.captureRigSettings.showSocialSafeZones)
        #expect(config.captureRigSettings.showRuleOfThirdsGrid)

        // CreatorPreset.prefersSocialSafeZones wiring
        restored.apply(preset: CreatorPreset.preset(for: .youtubeStudio))
        #expect(!restored.showSocialSafeZones)
        restored.apply(preset: CreatorPreset.preset(for: .shortsReels))
        #expect(restored.showSocialSafeZones)
    }

    // MARK: - Swift 6 Off-MainActor Concurrency Contract

    @Test
    func pureRigEnginesExecuteCleanlyOffMainActor() async {
        let passed = await Task.detached(priority: .userInitiated) {
            let formats = [
                CaptureFormatDescriptor(
                    index: 0,
                    width: 3840,
                    height: 2160,
                    frameRateRanges: [CaptureFrameRateRangeDescriptor(minFrameRate: 3, maxFrameRate: 60)],
                    isVideoBinned: false,
                    isTenBit: false,
                    isFullRangeYCbCr: true,
                    supportsSDRColorSpace: true,
                    fieldOfView: 72,
                    maxZoomFactor: 15,
                    supportsStandardStabilization: true,
                    supportsAutoStabilization: true
                )
            ]
            let resolved = CaptureFormatSelector.resolveTarget(
                preferredResolution: .uhd4K,
                preferredFrameRate: .fps60,
                in: formats
            )
            let mapper = CameraZoomMapper(
                hasUltraWideConstituent: true,
                wideSwitchOverFactor: 2.0,
                minZoomFactor: 1.0,
                maxZoomFactor: 15.0
            )
            let focusState = FocusExposureStateMachine.lockFocusAndExposure(
                state: FocusExposureState(),
                devicePoint: CGPoint(x: 0.5, y: 0.5)
            )
            let sample = AudioSampleLevelMeter.measure([0.25, -0.25, 0.25, -0.25])
            let coalescer = AudioMeterCoalescer()
            let snapshot = coalescer.snapshotToPublish(for: sample, at: 1.0)
            let rects = FramingGuideGeometry.compute(in: CGSize(width: 393, height: 852))
            return resolved?.resolution == .uhd4K
                && mapper.availablePresets.count == 3
                && focusState.isLocked
                && snapshot != nil
                && !rects.socialFrameRect.isEmpty
        }.value

        #expect(passed)
    }

    // MARK: - Helpers

    private func makeFormat(
        index: Int,
        width: Int32,
        height: Int32,
        ranges: [(Double, Double)],
        isBinned: Bool,
        isTenBit: Bool = false,
        isFullRange: Bool = true,
        supportsSDR: Bool = true,
        fieldOfView: Float = 68,
        maxZoom: CGFloat
    ) -> CaptureFormatDescriptor {
        CaptureFormatDescriptor(
            index: index,
            width: width,
            height: height,
            frameRateRanges: ranges.map { CaptureFrameRateRangeDescriptor(minFrameRate: $0.0, maxFrameRate: $0.1) },
            isVideoBinned: isBinned,
            isTenBit: isTenBit,
            isFullRangeYCbCr: isFullRange,
            supportsSDRColorSpace: supportsSDR,
            fieldOfView: fieldOfView,
            maxZoomFactor: maxZoom,
            supportsStandardStabilization: true,
            supportsAutoStabilization: true
        )
    }

    private func makeInt16SampleBuffer(samples: [Int16]) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        return try makeSingleBufferSampleBuffer(
            asbd: &asbd,
            frameCount: samples.count,
            bytes: samples.withUnsafeBytes { Data($0) }
        )
    }

    private func makeBigEndianInt16SampleBuffer(samples: [Int16]) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked | kAudioFormatFlagIsBigEndian,
            mBytesPerPacket: 2,
            mFramesPerPacket: 1,
            mBytesPerFrame: 2,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )
        return try makeSingleBufferSampleBuffer(
            asbd: &asbd,
            frameCount: samples.count,
            bytes: samples.withUnsafeBytes { Data($0) }
        )
    }

    private func make24BitLESampleBuffer(bytes: [UInt8]) throws -> CMSampleBuffer {
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 3,
            mFramesPerPacket: 1,
            mBytesPerFrame: 3,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        return try makeSingleBufferSampleBuffer(
            asbd: &asbd,
            frameCount: bytes.count / 3,
            bytes: Data(bytes)
        )
    }

    private func makeUnpacked24In32SampleBuffer(
        samples: [Int32],
        alignedHigh: Bool
    ) throws -> CMSampleBuffer {
        var flags: AudioFormatFlags = kAudioFormatFlagIsSignedInteger
        if alignedHigh {
            flags |= kAudioFormatFlagIsAlignedHigh
        }
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: flags,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 24,
            mReserved: 0
        )
        return try makeSingleBufferSampleBuffer(
            asbd: &asbd,
            frameCount: samples.count,
            bytes: samples.withUnsafeBytes { Data($0) }
        )
    }

    private func makeSingleBufferSampleBuffer(
        asbd: inout AudioStreamBasicDescription,
        frameCount: Int,
        bytes: Data
    ) throws -> CMSampleBuffer {
        var formatDescription: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        try #require(fmtStatus == noErr)
        let format = try #require(formatDescription)

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: bytes.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: bytes.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        try #require(blockStatus == kCMBlockBufferNoErr)
        let block = try #require(blockBuffer)
        let replaceStatus = bytes.withUnsafeBytes { rawBuffer in
            CMBlockBufferReplaceDataBytes(
                with: rawBuffer.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: bytes.count
            )
        }
        try #require(replaceStatus == kCMBlockBufferNoErr)

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: frameCount,
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        try #require(sampleStatus == noErr)
        return try #require(sampleBuffer)
    }

    private func makeNonInterleavedStereoFloatBuffer(
        left: [Float],
        right: [Float]
    ) throws -> CMSampleBuffer {
        precondition(left.count == right.count)
        let frameCount = left.count
        let bytesPerChannel = frameCount * MemoryLayout<Float>.size
        var asbd = AudioStreamBasicDescription(
            mSampleRate: 48_000,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: UInt32(MemoryLayout<Float>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Float>.size),
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )

        var formatDescription: CMAudioFormatDescription?
        let fmtStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &formatDescription
        )
        try #require(fmtStatus == noErr)
        let format = try #require(formatDescription)

        var combined = Data()
        left.withUnsafeBytes { combined.append(contentsOf: $0) }
        right.withUnsafeBytes { combined.append(contentsOf: $0) }

        var blockBuffer: CMBlockBuffer?
        let blockStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: combined.count,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: combined.count,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        try #require(blockStatus == kCMBlockBufferNoErr)
        let block = try #require(blockBuffer)
        let replaceStatus = combined.withUnsafeBytes { rawBuffer in
            CMBlockBufferReplaceDataBytes(
                with: rawBuffer.baseAddress!,
                blockBuffer: block,
                offsetIntoDestination: 0,
                dataLength: combined.count
            )
        }
        try #require(replaceStatus == kCMBlockBufferNoErr)

        var sampleBuffer: CMSampleBuffer?
        let sampleStatus = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
            allocator: kCFAllocatorDefault,
            dataBuffer: block,
            formatDescription: format,
            sampleCount: frameCount,
            presentationTimeStamp: .zero,
            packetDescriptions: nil,
            sampleBufferOut: &sampleBuffer
        )
        try #require(sampleStatus == noErr)
        let result = try #require(sampleBuffer)

        // Sanity-verify that CoreMedia indeed splits this into 2 AudioBuffers.
        var needed = 0
        let checkStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            result,
            bufferListSizeNeededOut: &needed,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: 0,
            blockBufferOut: nil
        )
        try #require(checkStatus == noErr && needed > MemoryLayout<AudioBufferList>.size && bytesPerChannel > 0)
        return result
    }
}

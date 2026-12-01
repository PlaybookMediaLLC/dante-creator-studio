//
//  RambleFeatureTests.swift
//  TextreamiOSTests
//
//  iOS Simulator unit tests for the Voice-First "Ramble -> Teleprompter Script" engine:
//  - Swift 6 off-MainActor Task.detached isolation verification for all Shared Ramble types
//  - RambleTranscriptAccumulator multi-rollover, longest-match overlap, audioRange, CJK/Arabic
//  - Zero-alloc AudioSampleLevelMeter.measure(from: AVAudioPCMBuffer) across mono/stereo/int16/int32/NaN/0-frame
//  - AudioFormatFingerprint.from(audioFormat:) & IOSRambleCaptureController route-change filtering
//  - Simulator init() isolation & atomic AppModel.createNewScript(title:text:presetID:targetWPM:)
//

@preconcurrency import AVFoundation
import CoreGraphics
import Foundation
import Testing
@testable import TextreamiOS

struct RambleFeatureTests {

    // MARK: - 1. Swift 6 Off-MainActor Task.detached Concurrency Gate

    @Test
    func sharedRambleCoreExecutesOffMainActorInSwift6() async {
        let outcome = await Task.detached(priority: .userInitiated) { () -> (Int, Bool, String, Bool) in
            let preset = CreatorPreset.preset(for: .shortsReels)
            let format = RambleTargetFormat(presetID: preset.id, targetWPM: 165, targetDurationSeconds: 60)
            let options = RambleCleanupOptions(localeIdentifier: "en-US")

            var acc = RambleTranscriptAccumulator()
            acc.updateApple("Um, today I want to build", audioRange: 0...2.0)
            acc.beginSegment(overlapping: true)
            acc.updateApple("want to build — wait no, today I want to show you our studio.", audioRange: 2.1...5.5)

            let transformed = RambleScriptEngine.transform(
                rawTranscript: acc.text,
                format: format,
                options: options
            )
            let estimate = RambleRuntimeEstimate.measure(text: transformed.cleanedText, format: format)

            var history = RambleDraftHistory(rawTranscript: acc.text, initialCleanedText: transformed.cleanedText)
            _ = history.push(text: "Edited off-main-actor.", label: "Manual", source: .manualEdit)
            let restored = history.restoreRaw()

            let endpointOK: Bool
            if case .success = LocalLLMEndpointValidator.validate("http://127.0.0.1:11434/v1/chat/completions", policy: .loopbackOnly) {
                endpointOK = true
            } else {
                endpointOK = false
            }

            return (estimate.spokenWordCount, transformed.summary.fillersRemovedCount >= 1, restored, endpointOK)
        }.value

        #expect(outcome.0 > 0)
        #expect(outcome.1 == true)
        #expect(outcome.2.contains("Um, today"))
        #expect(outcome.3 == true)
    }

    // MARK: - 2. RambleTranscriptAccumulator Multi-Rollover, Overlap & Multilingual Spacing

    @Test
    func accumulatorHandlesLongestMatchOverlapTimedRangesPauseResumeAndMultilingualSpacing() {
        // Longest-match-first overlap trimming ("... to go to" + "to go to the studio")
        var overlapAcc = RambleTranscriptAccumulator()
        overlapAcc.update("I want to go to")
        overlapAcc.beginSegment(overlapping: true)
        overlapAcc.update("to go to the studio right now.")
        #expect(overlapAcc.text == "I want to go to the studio right now.")

        // Multi-rollover 3-minute simulation with mid-request audioRange resets
        var longAcc = RambleTranscriptAccumulator()
        longAcc.updateApple("Minute one intro.", audioRange: 0...4.0)
        longAcc.updateApple("Minute one intro and key point.", audioRange: 0...8.0)
        longAcc.updateApple("Second utterance in minute one.", audioRange: 9.0...14.0)
        longAcc.beginSegment(overlapping: true) // Rollover at ~55s
        longAcc.updateApple("Minute two keeps rolling smoothly.", audioRange: 0...5.0)
        longAcc.beginSegment(overlapping: false) // Pause / Resume boundary
        longAcc.updateApple("Minute three wraps cleanly.", audioRange: 0...4.0)
        #expect(longAcc.text == "Minute one intro and key point. Second utterance in minute one. Minute two keeps rolling smoothly. Minute three wraps cleanly.")

        // CJK joining (no stray ASCII spaces between ideographs)
        #expect(RambleTranscriptAccumulator.joined("今天我们", "拍一条短视频") == "今天我们拍一条短视频")

        // Arabic RTL joining (space between Arabic words, no space before Arabic comma/question mark)
        #expect(RambleTranscriptAccumulator.joined("مرحبا بكم", "اليوم") == "مرحبا بكم اليوم")
        #expect(RambleTranscriptAccumulator.joined("هل الصوت واضح", "؟") == "هل الصوت واضح؟")
    }

    // MARK: - 3. AudioSampleLevelMeter (AVAudioPCMBuffer) & AudioFormatFingerprint

    @Test
    func pcmBufferMeterHandlesMonoStereoChannel2Int16Int32NaNAndEmptyBuffers() throws {
        // 1. Mono float32 at 0.5 amplitude -> RMS ~0.5
        let monoFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let monoBuf = try #require(AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 512))
        monoBuf.frameLength = 512
        let monoPtr = try #require(monoBuf.floatChannelData)[0]
        for i in 0..<512 { monoPtr[i] = 0.5 }
        let monoSample = try #require(AudioSampleLevelMeter.measure(from: monoBuf))
        #expect(abs(monoSample.rmsLinear - 0.5) < 0.01)
        #expect(!monoSample.isClipping)

        // 2. Stereo non-interleaved USB-C mic with signal ONLY on channel 2 (ch0 silent)
        let stereoFormat = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))
        let stereoBuf = try #require(AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: 256))
        stereoBuf.frameLength = 256
        let stereoData = try #require(stereoBuf.floatChannelData)
        for i in 0..<256 {
            stereoData[0][i] = 0.0
            stereoData[1][i] = 0.4
        }
        let stereoSample = try #require(AudioSampleLevelMeter.measure(from: stereoBuf))
        #expect(abs(stereoSample.rmsLinear - 0.4) < 0.01)

        // 3. Int16 non-interleaved at half-scale (16384 -> ~0.5)
        let int16Format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 16_000, channels: 1, interleaved: false))
        let int16Buf = try #require(AVAudioPCMBuffer(pcmFormat: int16Format, frameCapacity: 256))
        int16Buf.frameLength = 256
        let int16Ptr = try #require(int16Buf.int16ChannelData)[0]
        for i in 0..<256 { int16Ptr[i] = 16_384 }
        let int16Sample = try #require(AudioSampleLevelMeter.measure(from: int16Buf))
        #expect(abs(int16Sample.rmsLinear - 0.5) < 0.01)

        // 4. Int32 interleaved at half-scale
        let int32Format = try #require(AVAudioFormat(commonFormat: .pcmFormatInt32, sampleRate: 48_000, channels: 2, interleaved: true))
        let int32Buf = try #require(AVAudioPCMBuffer(pcmFormat: int32Format, frameCapacity: 128))
        int32Buf.frameLength = 128
        let abl = UnsafeMutableAudioBufferListPointer(int32Buf.mutableAudioBufferList)
        let rawInt32 = try #require(abl[0].mData).assumingMemoryBound(to: Int32.self)
        for i in 0..<256 { rawInt32[i] = (i % 2 == 1) ? 1_073_741_824 : 0 }
        let int32Sample = try #require(AudioSampleLevelMeter.measure(from: int32Buf))
        #expect(abs(int32Sample.rmsLinear - 0.5) < 0.01)

        // 5. NaN samples ignored cleanly; 0-frame buffer returns nil
        let nanBuf = try #require(AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 64))
        nanBuf.frameLength = 64
        let nanPtr = try #require(nanBuf.floatChannelData)[0]
        for i in 0..<64 { nanPtr[i] = Float.nan }
        #expect(AudioSampleLevelMeter.measure(from: nanBuf) == nil)

        let emptyBuf = try #require(AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: 64))
        emptyBuf.frameLength = 0
        #expect(AudioSampleLevelMeter.measure(from: emptyBuf) == nil)
    }

    @Test
    func formatFingerprintAndRouteChangeFilterDetectHardwareTransitions() throws {
        let hfp16k = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false))
        let usb48kMono = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false))
        let usb48kStereo = try #require(AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false))

        let fpHFP = AudioFormatFingerprint.from(audioFormat: hfp16k)
        let fpMono = AudioFormatFingerprint.from(audioFormat: usb48kMono)
        let fpStereo = AudioFormatFingerprint.from(audioFormat: usb48kStereo)

        #expect(AudioFormatFingerprint.requiresRestart(current: fpMono, incoming: fpHFP))
        #expect(AudioFormatFingerprint.requiresRestart(current: fpMono, incoming: fpStereo))
        #expect(!AudioFormatFingerprint.requiresRestart(current: fpMono, incoming: fpMono))

        #expect(IOSRambleCaptureController.shouldRestartEngine(for: .newDeviceAvailable))
        #expect(IOSRambleCaptureController.shouldRestartEngine(for: .oldDeviceUnavailable))
        #expect(IOSRambleCaptureController.shouldRestartEngine(for: .routeConfigurationChange))
        #expect(IOSRambleCaptureController.shouldRestartEngine(for: .wakeFromSleep))
        #expect(!IOSRambleCaptureController.shouldRestartEngine(for: .categoryChange))
        #expect(!IOSRambleCaptureController.shouldRestartEngine(for: .override))
    }

    // MARK: - 4. Simulator Isolation & Atomic AppModel.createNewScript

    @Test
    @MainActor
    func captureControllerInitIsIsolatedAndAppModelCreateNewScriptIsAtomic() throws {
        // Creating controller on Simulator must never crash or mutate audio session state
        let controller = IOSRambleCaptureController()
        #expect(controller.state == .idle)
        #expect(controller.liveTranscript.isEmpty)

        // Isolated AppModel atomic createNewScript(title:text:presetID:targetWPM:)
        let suiteName = "com.dante.ios.tests.ramble.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let model = AppModel(defaults: defaults, filePersistence: nil)
        let created = model.createNewScript(
            title: "60s Studio Hook",
            text: "Start with eye contact and finish strong.",
            presetID: .shortsReels,
            targetWPM: 185
        )
        #expect(created.presetID == .shortsReels)
        #expect(created.targetWPM == 185)
        #expect(model.selectedScriptID == created.id)
        #expect(model.activeTargetWPM == 185)
        #expect(model.script == "Start with eye contact and finish strong.")

        // Applying preset with preserveScriptTargetWPM: true keeps the creator's custom 185 WPM!
        model.apply(preset: CreatorPreset.preset(for: .shortsReels), preserveScriptTargetWPM: true)
        #expect(model.activeTargetWPM == 185)
        #expect(model.sessionMode == .record)
    }
}

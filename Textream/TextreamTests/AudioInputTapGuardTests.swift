//
//  AudioInputTapGuardTests.swift
//  TextreamTests
//
//  Regression coverage for Bluetooth HFP / CoreAudio HAL `AVAudioNode.installTap`
//  Objective-C `NSException` crashes (`"Input HW format is invalid"`) when starting
//  Smart Follow prompter tracking, dictation, or mic level checks.
//

import AVFoundation
import XCTest
@testable import Textream

@MainActor
final class AudioInputTapGuardTests: XCTestCase {

    func testValidateInputFormatsAcceptsMatchingAirPodsAndUSBMicFormats() throws {
        let airPodsHFP = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
        )
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: airPodsHFP,
                outputBusFormat: airPodsHFP
            )
        )

        let usbStereo = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: usbStereo,
                outputBusFormat: usbStereo
            )
        )
        let captureFormat = try XCTUnwrap(speechCaptureFormat(for: usbStereo))
        XCTAssertEqual(captureFormat.sampleRate, 48_000)
        XCTAssertEqual(captureFormat.channelCount, 1)
    }

    func testValidateInputFormatsRejectsSampleRateMismatchAndInvalidHardwareFormats() throws {
        let hfp24k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
        )
        let stale48k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        XCTAssertFalse(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: hfp24k,
                outputBusFormat: stale48k
            ),
            "Mismatched hardware input vs output bus sample rates during Bluetooth HFP transition must be rejected"
        )

        var zeroRateASBD = AudioStreamBasicDescription(
            mSampleRate: 0,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        let zeroRateFormat = try XCTUnwrap(AVAudioFormat(streamDescription: &zeroRateASBD))
        XCTAssertFalse(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: zeroRateFormat,
                outputBusFormat: stale48k
            ),
            "Zero sample-rate hardware input format must be rejected before installTap"
        )
        XCTAssertFalse(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: hfp24k,
                outputBusFormat: zeroRateFormat
            ),
            "Zero sample-rate output bus format must be rejected before installTap"
        )
    }

    func testInstallTapSafelyCatchesRealAVAudioNodeObjCExceptionWithoutCrashing() throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)

        let validFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )

        // First tap installation on an un-tapped bus must succeed cleanly.
        try AudioInputTapGuard.installTapSafely(
            on: mixer,
            bus: 0,
            bufferSize: 1024,
            format: validFormat
        ) { _, _ in }

        defer {
            mixer.removeTap(onBus: 0)
        }

        // Installing a second tap on bus 0 without removing the first raises a real
        // `com.apple.coreaudio.avfaudio` Objective-C NSException inside AVFAudio.
        // AudioInputTapGuard must convert it into a catchable Swift NSError instead of crashing.
        do {
            try AudioInputTapGuard.installTapSafely(
                on: mixer,
                bus: 0,
                bufferSize: 1024,
                format: validFormat
            ) { _, _ in }
            XCTFail("Expected AVFAudio NSException to be caught and bridged as a Swift Error")
        } catch let nsError as NSError {
            XCTAssertEqual(nsError.domain, "com.dante.objc-exception")
            XCTAssertEqual(nsError.userInfo["NSExceptionName"] as? String, "com.apple.coreaudio.avfaudio")
            XCTAssertFalse(nsError.localizedDescription.isEmpty)
        }
    }

    func testCatchingObjCExceptionPreservesInputHWFormatReason() {
        do {
            try DanteObjCExceptionCatcher.execute {
                NSException(
                    name: NSExceptionName("com.apple.coreaudio.avfaudio"),
                    reason: "Input HW format is invalid",
                    userInfo: nil
                ).raise()
            }
            XCTFail("Expected raised NSException to throw a Swift Error")
        } catch let nsError as NSError {
            XCTAssertEqual(nsError.domain, "com.dante.objc-exception")
            XCTAssertEqual(nsError.localizedDescription, "Input HW format is invalid")
            XCTAssertEqual(nsError.userInfo["NSExceptionName"] as? String, "com.apple.coreaudio.avfaudio")
        }
    }
}

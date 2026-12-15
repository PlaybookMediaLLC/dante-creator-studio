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

    private final class CaptureLeakSentinel {}

    func testValidateInputFormatsAcceptsMatchingAndLegitimateSRCFormats() throws {
        let airPodsHFP = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false)
        )
        let usbStereo48k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: false)
        )
        let usbMono44k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 44_100, channels: 1, interleaved: false)
        )

        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: airPodsHFP,
                outputBusFormat: airPodsHFP
            )
        )
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: usbStereo48k,
                outputBusFormat: usbStereo48k
            )
        )
        // Non-default selectedMicUID (e.g., 24 kHz AirPods HFP or 44.1 kHz USB mic with 48 kHz bus)
        // and Aggregate/Voice-Isolation SRC routes must NOT be falsely rejected.
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: airPodsHFP,
                outputBusFormat: usbStereo48k
            )
        )
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: usbMono44k,
                outputBusFormat: usbStereo48k
            )
        )

        let captureFormat = try XCTUnwrap(speechCaptureFormat(for: usbStereo48k))
        XCTAssertEqual(captureFormat.sampleRate, 48_000)
        XCTAssertEqual(captureFormat.channelCount, 1)
    }

    func testValidateInputFormatsRejectsZeroNaNInfinityAndNonPCMFormats() throws {
        let valid48k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )

        func makeFormat(sampleRate: Double, formatID: AudioFormatID = kAudioFormatLinearPCM) throws -> AVAudioFormat {
            var asbd = AudioStreamBasicDescription(
                mSampleRate: sampleRate,
                mFormatID: formatID,
                mFormatFlags: formatID == kAudioFormatLinearPCM ? (kAudioFormatFlagIsFloat | kAudioFormatFlagIsNonInterleaved) : 0,
                mBytesPerPacket: 4,
                mFramesPerPacket: 1,
                mBytesPerFrame: 4,
                mChannelsPerFrame: 1,
                mBitsPerChannel: 32,
                mReserved: 0
            )
            return try XCTUnwrap(AVAudioFormat(streamDescription: &asbd))
        }

        let zeroRate = try makeFormat(sampleRate: 0)
        let negativeRate = try makeFormat(sampleRate: -48_000)
        let nanRate = try makeFormat(sampleRate: .nan)
        let infRate = try makeFormat(sampleRate: .infinity)
        let otherFormat = try makeFormat(sampleRate: 48_000, formatID: kAudioFormatMPEG4AAC)

        for invalid in [zeroRate, negativeRate, nanRate, infRate, otherFormat] {
            XCTAssertFalse(AudioInputFormatValidation.isUsableFormat(invalid))
            XCTAssertFalse(
                AudioInputFormatValidation.areInputNodeFormatsValid(
                    inputHardwareFormat: invalid,
                    outputBusFormat: valid48k
                )
            )
            XCTAssertFalse(
                AudioInputFormatValidation.areInputNodeFormatsValid(
                    inputHardwareFormat: valid48k,
                    outputBusFormat: invalid
                )
            )
        }
    }

    func testValidateCaptureSourceWorksForNonInputNodesLikeBenchmarkPlayer() {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)

        let validated = AudioInputFormatValidation.validateCaptureSource(node: mixer, bus: 0)
        XCTAssertNotNil(validated)
        XCTAssertGreaterThan(validated?.sampleRate ?? 0, 0)
        XCTAssertGreaterThan(validated?.channelCount ?? 0, 0)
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
        // Because `DanteObjCExceptionCatcher.installTapOnNode:` calls AVFAudio directly
        // inside Objective-C @try/@catch with zero Swift frames unwound, the exception
        // must bridge cleanly AND must NOT leak strong captures held by the tap closure.
        weak var weakSentinel: CaptureLeakSentinel?
        var caughtError: NSError?

        autoreleasepool {
            let sentinel = CaptureLeakSentinel()
            weakSentinel = sentinel
            do {
                try AudioInputTapGuard.installTapSafely(
                    on: mixer,
                    bus: 0,
                    bufferSize: 1024,
                    format: validFormat
                ) { _, _ in
                    _ = sentinel
                }
                XCTFail("Expected AVFAudio NSException to be caught and bridged as a Swift Error")
            } catch let nsError as NSError {
                caughtError = nsError
            }
        }

        let nsError = try XCTUnwrap(caughtError)
        XCTAssertEqual(nsError.domain, "com.dante.objc-exception")
        XCTAssertEqual(nsError.userInfo["NSExceptionName"] as? String, "com.apple.coreaudio.avfaudio")
        XCTAssertFalse(nsError.localizedDescription.isEmpty)
        XCTAssertNil(
            weakSentinel,
            "Dedicated Objective-C installTapOnNode: must not unwind across a Swift frame or leak captured tap-block objects"
        )
    }
}

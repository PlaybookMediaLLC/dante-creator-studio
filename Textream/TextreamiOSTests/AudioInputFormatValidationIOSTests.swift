//
//  AudioInputFormatValidationIOSTests.swift
//  TextreamiOSTests
//
//  Verifies shared AVAudioInputNode hardware/bus format validation and dedicated
//  Objective-C `installTapOnNode:` exception catching & ARC non-leak on iOS.
//

import AVFoundation
import XCTest
@testable import TextreamiOS

@MainActor
final class AudioInputFormatValidationIOSTests: XCTestCase {

    private final class CaptureLeakSentinel {}

    func testSharedAudioInputFormatValidationAcceptsSRCAndRejectsInvalidFormats() throws {
        let hfp16k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 16_000, channels: 1, interleaved: false)
        )
        let usb48k = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: hfp16k,
                outputBusFormat: hfp16k
            )
        )
        // iOS RemoteIO/VPIO/Bluetooth HFP with format: nil legitimately converts rates across buses.
        XCTAssertTrue(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: hfp16k,
                outputBusFormat: usb48k
            )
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
        let zeroRate = try XCTUnwrap(AVAudioFormat(streamDescription: &zeroRateASBD))
        XCTAssertFalse(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: zeroRate,
                outputBusFormat: usb48k
            )
        )
        XCTAssertFalse(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: hfp16k,
                outputBusFormat: zeroRate
            )
        )
    }

    func testObjCInstallTapCatchesRealAVAudioNodeExceptionWithoutLeakingOnIOS() throws {
        let engine = AVAudioEngine()
        let mixer = AVAudioMixerNode()
        engine.attach(mixer)

        let validFormat = try XCTUnwrap(
            AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)
        )
        try DanteObjCExceptionCatcher.installTap(
            on: mixer,
            bus: 0,
            bufferSize: 1024,
            format: validFormat
        ) { _, _ in }
        defer { mixer.removeTap(onBus: 0) }

        weak var weakSentinel: CaptureLeakSentinel?
        var caughtError: NSError?

        autoreleasepool {
            let sentinel = CaptureLeakSentinel()
            weakSentinel = sentinel
            do {
                try DanteObjCExceptionCatcher.installTap(
                    on: mixer,
                    bus: 0,
                    bufferSize: 1024,
                    format: validFormat
                ) { _, _ in
                    _ = sentinel
                }
                XCTFail("Expected AVFAudio NSException to be caught cleanly on iOS")
            } catch let nsError as NSError {
                caughtError = nsError
            }
        }

        let nsError = try XCTUnwrap(caughtError)
        XCTAssertEqual(nsError.domain, "com.dante.objc-exception")
        XCTAssertEqual(nsError.userInfo["NSExceptionName"] as? String, "com.apple.coreaudio.avfaudio")
        XCTAssertNil(weakSentinel)
    }
}

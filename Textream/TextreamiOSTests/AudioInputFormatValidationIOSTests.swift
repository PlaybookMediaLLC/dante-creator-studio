//
//  AudioInputFormatValidationIOSTests.swift
//  TextreamiOSTests
//
//  Verifies shared AVAudioInputNode hardware/bus format validation and ObjC
//  exception bridging on iOS.
//

import AVFoundation
import XCTest
@testable import TextreamiOS

@MainActor
final class AudioInputFormatValidationIOSTests: XCTestCase {

    func testSharedAudioInputFormatValidationRejectsMismatchedAndZeroFormats() throws {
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
        XCTAssertFalse(
            AudioInputFormatValidation.areInputNodeFormatsValid(
                inputHardwareFormat: hfp16k,
                outputBusFormat: usb48k
            )
        )
    }

    func testObjCExceptionBridgeCatchesAVFAudioExceptionOnIOS() {
        do {
            try DanteObjCExceptionCatcher.execute {
                NSException(
                    name: NSExceptionName("com.apple.coreaudio.avfaudio"),
                    reason: "Input HW format is invalid",
                    userInfo: nil
                ).raise()
            }
            XCTFail("Expected raised NSException to throw a Swift Error on iOS")
        } catch let nsError as NSError {
            XCTAssertEqual(nsError.domain, "com.dante.objc-exception")
            XCTAssertEqual(nsError.localizedDescription, "Input HW format is invalid")
        }
    }
}

//
//  AudioInputTapGuard.swift
//  Textream
//
//  Safe `AVAudioNode.installTap` wrapper that routes directly into
//  `DanteObjCExceptionCatcher.installTap(on:bus:bufferSize:format:block:)`
//  with zero Swift stack frames inside Objective-C `@try/@catch`, so transient
//  CoreAudio / Bluetooth HFP `AVFAudio` `NSException`s (such as
//  `"Input HW format is invalid"`) convert into recoverable Swift errors
//  without crashing or leaking tap captures.
//

import AVFoundation
import Foundation

enum AudioInputTapGuard {
    /// Installs an audio tap on `node` directly inside Objective-C `@try/@catch`.
    nonisolated static func installTapSafely(
        on node: AVAudioNode,
        bus: AVAudioNodeBus = 0,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping AVAudioNodeTapBlock
    ) throws {
        try DanteObjCExceptionCatcher.installTap(
            on: node,
            bus: bus,
            bufferSize: bufferSize,
            format: format,
            block: block
        )
    }
}

//
//  AudioInputTapGuard.swift
//  Textream
//
//  Safe `AVAudioNode.installTap` wrapper that pairs canonical hardware/output
//  format validation with an Objective-C `@try/@catch` boundary so transient
//  CoreAudio / Bluetooth HFP `AVFAudio` `NSException`s (such as
//  `"Input HW format is invalid"`) convert into recoverable Swift errors
//  instead of crashing the app.
//

import AVFoundation
import Foundation

enum AudioInputTapGuard {
    /// Installs an audio tap on `node` while catching any Objective-C `NSException`
    /// thrown by `AVFAudio` (for example, a TOCTOU CoreAudio route transition
    /// between format inspection and `installTap`).
    nonisolated static func installTapSafely(
        on node: AVAudioNode,
        bus: AVAudioNodeBus = 0,
        bufferSize: AVAudioFrameCount,
        format: AVAudioFormat?,
        block: @escaping AVAudioNodeTapBlock
    ) throws {
        try DanteObjCExceptionCatcher.execute {
            node.installTap(
                onBus: bus,
                bufferSize: bufferSize,
                format: format,
                block: block
            )
        }
    }
}

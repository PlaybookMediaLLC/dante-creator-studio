//
//  AudioInputFormatValidation.swift
//  Dante for Creators
//
//  Canonical pre-tap validation for `AVAudioInputNode` hardware & bus formats.
//  Prevents `AVAudioIONodeImpl::SetOutputFormat` from raising an Objective-C
//  `NSException` (`"Input HW format is invalid"`) when Bluetooth HFP headsets
//  (e.g., AirPods switching from A2DP to SCO) or CoreAudio HAL transitions leave
//  `inputFormat(forBus: 0)` invalid or mismatched with `outputFormat(forBus: 0)`.
//

import AVFoundation
import Foundation

enum AudioInputFormatValidation {
    /// Returns `true` when `format` has a positive, finite sample rate,
    /// at least one channel, and a known PCM common format.
    nonisolated static func isUsableFormat(_ format: AVAudioFormat) -> Bool {
        format.sampleRate.isFinite
            && format.sampleRate > 0
            && format.channelCount > 0
            && format.commonFormat != .otherFormat
    }

    /// Validates both the hardware input bus format (`inputFormat(forBus: 0)`) and
    /// the node output bus format (`outputFormat(forBus: 0)`) of an `AVAudioInputNode`.
    /// During Bluetooth HFP wake-up or device changes, `outputFormat` can report a
    /// stale non-zero rate while `inputFormat` is `0 Hz / 0 ch` or has already
    /// switched to a different sample rate (e.g., 24 kHz vs 48 kHz).
    nonisolated static func areInputNodeFormatsValid(
        inputHardwareFormat: AVAudioFormat,
        outputBusFormat: AVAudioFormat
    ) -> Bool {
        guard isUsableFormat(inputHardwareFormat),
              isUsableFormat(outputBusFormat) else {
            return false
        }
        return abs(inputHardwareFormat.sampleRate - outputBusFormat.sampleRate) <= 1.0
    }

    /// Validates any `AVAudioNode` used as a capture source (`AVAudioInputNode` in
    /// production, or an `AVAudioPlayerNode` in benchmark harnesses).
    nonisolated static func validateCaptureSource(
        node: AVAudioNode,
        bus: AVAudioNodeBus = 0
    ) -> AVAudioFormat? {
        let outputFormat = node.outputFormat(forBus: bus)
        if let inputNode = node as? AVAudioInputNode {
            let inputHWFormat = inputNode.inputFormat(forBus: bus)
            guard areInputNodeFormatsValid(
                inputHardwareFormat: inputHWFormat,
                outputBusFormat: outputFormat
            ) else {
                return nil
            }
            return outputFormat
        }
        guard isUsableFormat(outputFormat) else { return nil }
        return outputFormat
    }
}

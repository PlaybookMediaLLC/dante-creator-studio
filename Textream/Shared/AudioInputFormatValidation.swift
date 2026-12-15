//
//  AudioInputFormatValidation.swift
//  Dante for Creators
//
//  Canonical pre-tap validation for `AVAudioInputNode` hardware & bus formats.
//  Prevents `AVAudioIONodeImpl::SetOutputFormat` from raising an Objective-C
//  `NSException` (`"Input HW format is invalid"`) when Bluetooth HFP headsets
//  (e.g., AirPods switching from A2DP to SCO) or CoreAudio HAL transitions leave
//  `inputFormat(forBus: 0)` or `outputFormat(forBus: 0)` with invalid zero/NaN
//  sample rate, zero channels, or `.otherFormat`.
//
//  Note: Legitimate sample-rate-converting devices (macOS non-default USB mics,
//  Aggregate Devices, Voice Isolation, and iOS RemoteIO/VPIO/Bluetooth HFP with
//  `format: nil`) can report differing non-zero input vs output sample rates;
//  transient mismatches during route switches are handled by the ObjC tap guard.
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
    nonisolated static func areInputNodeFormatsValid(
        inputHardwareFormat: AVAudioFormat,
        outputBusFormat: AVAudioFormat
    ) -> Bool {
        isUsableFormat(inputHardwareFormat) && isUsableFormat(outputBusFormat)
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

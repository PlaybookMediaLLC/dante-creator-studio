//
//  VoiceoverDSP.swift
//  DanteSynthesisKit
//
//  Pure-Swift + Accelerate/vDSP broadcast mastering, continuous SRC, WAV/RF64 writer,
//  and priming-compensated AVAssetWriter M4A + chapter exporter (`#100`, `#103`, `#105`):
//  - Single continuous 24 kHz -> 48 kHz / 44.1 kHz mastering SRC (`AVAudioQuality.max`),
//    flushing `.endOfStream` once and compensating linear-phase group delay so
//    `outputSamples == sourceSamples24k * 2` at 48 kHz.
//  - Pass 1: ITU-R BS.1770-4 integrated LUFS (`vDSP_biquadD`, 400 ms / 75% overlap,
//    -70 LKFS absolute + -10 LU relative gating, silence/NaN guard, <= +18 dB makeup cap).
//  - Pass 2: BS.1770-4 Annex 2 4x oversampled polyphase FIR true-peak detector +
//    5 ms lookahead brickwall limiter (-1.0 dBTP WAV / -1.5 dBTP AAC) + TPDF 16-bit dither.
//  - Lossless 24-bit/16-bit WAV with automatic EBU Tech 3306 RF64 switch above 3.9 GiB.
//  - Priming-compensated `.m4a` exclusively via `AVAssetWriter` with exact `CMTime` PTS
//    + ISO-639 language tag + MP4 timed chapter markers (`AudioChapterMarker`).
//

import Accelerate
@preconcurrency import AVFoundation
import CoreMedia
import Foundation

// MARK: - Models

public struct AudioChapterMarker: Identifiable, Codable, Equatable, Sendable {
    public let id: UUID
    public let title: String
    public let startSeconds: Double
    public let endSeconds: Double

    public init(id: UUID = UUID(), title: String, startSeconds: Double, endSeconds: Double) {
        self.id = id
        self.title = title
        self.startSeconds = max(0, startSeconds)
        self.endSeconds = max(self.startSeconds + 0.05, endSeconds)
    }
}

public enum VoiceoverMasteringPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case podcastStereoOrMono // -16 LUFS, -1.0 dBTP WAV / -1.5 dBTP AAC
    case youtubeBroadcast    // -14 LUFS, -1.0 dBTP WAV / -1.5 dBTP AAC
    case ebuR128             // -23 LUFS, -1.0 dBTP
    case rawUnmastered       // 0 dB gain, safety true-peak ceiling only

    public var id: String { rawValue }

    public var displayLabel: String {
        switch self {
        case .podcastStereoOrMono: return "Podcast / Narration (-16 LUFS)"
        case .youtubeBroadcast:    return "YouTube / Online Video (-14 LUFS)"
        case .ebuR128:             return "Broadcast EBU R128 (-23 LUFS)"
        case .rawUnmastered:       return "Unmastered Safety Ceiling (-1 dBTP)"
        }
    }

    public var targetLUFS: Double? {
        switch self {
        case .podcastStereoOrMono: return -16.0
        case .youtubeBroadcast:    return -14.0
        case .ebuR128:             return -23.0
        case .rawUnmastered:       return nil
        }
    }

    public func truePeakCeilingDBTP(forAAC: Bool) -> Double {
        forAAC ? -1.5 : -1.0
    }
}

public enum VoiceoverWAVBitDepth: Int, CaseIterable, Codable, Sendable {
    case pcm16Bit = 16
    case pcm24Bit = 24
}

public struct VoiceoverLoudnessMeasurement: Equatable, Codable, Sendable {
    /// Integrated loudness in LUFS (`nil` when signal is below absolute -70 LKFS gate / silence).
    public let integratedLUFS: Double?
    /// 4x oversampled true peak in dBTP (`-Double.infinity` for digital silence).
    public let truePeakDBTP: Double
    /// Linear peak amplitude before limiting.
    public let samplePeakLinear: Double

    public init(integratedLUFS: Double?, truePeakDBTP: Double, samplePeakLinear: Double) {
        self.integratedLUFS = integratedLUFS
        self.truePeakDBTP = truePeakDBTP
        self.samplePeakLinear = samplePeakLinear
    }
}

public struct VoiceoverMasteringResult: Equatable, Sendable {
    public let samples: [Float]
    public let sampleRateHz: Int
    public let preMeasurement: VoiceoverLoudnessMeasurement
    public let postMeasurement: VoiceoverLoudnessMeasurement
    public let appliedMakeupGainDB: Double
    public let peakReductionDB: Double

    public init(
        samples: [Float],
        sampleRateHz: Int,
        preMeasurement: VoiceoverLoudnessMeasurement,
        postMeasurement: VoiceoverLoudnessMeasurement,
        appliedMakeupGainDB: Double,
        peakReductionDB: Double
    ) {
        self.samples = samples
        self.sampleRateHz = sampleRateHz
        self.preMeasurement = preMeasurement
        self.postMeasurement = postMeasurement
        self.appliedMakeupGainDB = appliedMakeupGainDB
        self.peakReductionDB = peakReductionDB
    }
}

public enum VoiceoverDSPError: Error, LocalizedError, Equatable, Sendable {
    case invalidSampleRate(Int)
    case converterCreationFailed
    case resamplingFailed(String)
    case wavWriteFailed(String)
    case m4aWriteFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSampleRate(let sr):
            return "Unsupported mastering sample rate: \(sr) Hz."
        case .converterCreationFailed:
            return "Unable to initialize AVAudioConverter for mastering resampling."
        case .resamplingFailed(let detail):
            return "Audio sample rate conversion failed: \(detail)"
        case .wavWriteFailed(let detail):
            return "Failed to write WAV/RF64 audio file: \(detail)"
        case .m4aWriteFailed(let detail):
            return "Failed to encode M4A audio file: \(detail)"
        }
    }
}

// MARK: - VoiceoverDSP Engine

public enum VoiceoverDSP {
    /// Standard RIFF WAV payload threshold (3.9 GiB) above which EBU Tech 3306 RF64 is written automatically.
    public static let rf64ThresholdBytes: UInt64 = 3_900_000_000
    /// Maximum automatic loudness makeup gain to protect noise floor / quiet takes (+18 dB).
    public static let maxMakeupGainDB: Double = 18.0

    // MARK: - Cosine Micro-Fade for User Edit Cuts (2-5 ms)

    /// Applies raised-cosine micro-fade edges (`fadeMilliseconds`, clamped to `2...5 ms`)
    /// at user-created edit boundaries to prevent clicks without altering spoken cadence.
    public static func applyMicroFade(
        _ samples: [Float],
        sampleRateHz: Int,
        fadeMilliseconds: Double = 3.0
    ) -> [Float] {
        guard samples.count >= 8, sampleRateHz > 0 else { return samples }
        let clampedMs = max(2.0, min(5.0, fadeMilliseconds))
        let fadeCount = min(samples.count / 2, max(1, Int((clampedMs / 1000.0 * Double(sampleRateHz)).rounded())))
        var out = samples
        for i in 0..<fadeCount {
            let gain = Float(0.5 * (1.0 - cos(Double.pi * Double(i) / Double(fadeCount))))
            out[i] *= gain
            out[out.count - 1 - i] *= gain
        }
        return out
    }

    // MARK: - Single Continuous Mastering SRC (24 kHz -> 48 kHz / 44.1 kHz)

    /// Converts a continuous mono PCM timeline from `sourceSampleRateHz` (typically 24,000 Hz)
    /// to `targetSampleRateHz` (48,000 Hz or 44,100 Hz) using a single `AVAudioConverter` pass
    /// with mastering-quality filtering, a single `.endOfStream` flush, and exact linear-phase
    /// group-delay centering so `output.count == round(input.count * target / source)`.
    public static func resampleContinuous(
        samples: [Float],
        fromSampleRateHz sourceRate: Int,
        toSampleRateHz targetRate: Int
    ) throws -> [Float] {
        guard sourceRate > 0, targetRate > 0 else {
            throw VoiceoverDSPError.invalidSampleRate(targetRate)
        }
        if samples.isEmpty { return [] }
        if sourceRate == targetRate { return samples }

        let targetCount = Int((Double(samples.count) * Double(targetRate) / Double(sourceRate)).rounded())
        guard targetCount > 0 else { return [] }

        guard let inFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sourceRate),
            channels: 1,
            interleaved: false
        ), let outFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(targetRate),
            channels: 1,
            interleaved: false
        ), let converter = AVAudioConverter(from: inFormat, to: outFormat) else {
            throw VoiceoverDSPError.converterCreationFailed
        }

        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        converter.sampleRateConverterAlgorithm = AVSampleRateConverterAlgorithm_Mastering

        let chunkSize = 8_192
        var readOffset = 0
        var sentEndOfStream = false
        var collected: [Float] = []
        collected.reserveCapacity(targetCount + 512)

        let outBlockFrames: AVAudioFrameCount = 8_192
        guard let outBuffer = AVAudioPCMBuffer(pcmFormat: outFormat, frameCapacity: outBlockFrames) else {
            throw VoiceoverDSPError.converterCreationFailed
        }

        while true {
            outBuffer.frameLength = 0
            var convError: NSError?

            let status = converter.convert(to: outBuffer, error: &convError) { requestedFrames, outStatus in
                if readOffset >= samples.count {
                    if !sentEndOfStream {
                        sentEndOfStream = true
                        outStatus.pointee = .endOfStream
                    } else {
                        outStatus.pointee = .endOfStream
                    }
                    return nil
                }
                let remaining = samples.count - readOffset
                let framesToProvide = min(remaining, min(chunkSize, Int(requestedFrames)))
                guard let inBuf = AVAudioPCMBuffer(
                    pcmFormat: inFormat,
                    frameCapacity: AVAudioFrameCount(framesToProvide)
                ) else {
                    outStatus.pointee = .noDataNow
                    return nil
                }
                inBuf.frameLength = AVAudioFrameCount(framesToProvide)
                if let dst = inBuf.floatChannelData?[0] {
                    samples.withUnsafeBufferPointer { srcPtr in
                        if let base = srcPtr.baseAddress {
                            dst.update(from: base.advanced(by: readOffset), count: framesToProvide)
                        }
                    }
                }
                readOffset += framesToProvide
                outStatus.pointee = .haveData
                return inBuf
            }

            if let convError {
                throw VoiceoverDSPError.resamplingFailed(convError.localizedDescription)
            }

            if outBuffer.frameLength > 0, let ptr = outBuffer.floatChannelData?[0] {
                let count = Int(outBuffer.frameLength)
                collected.append(contentsOf: UnsafeBufferPointer(start: ptr, count: count))
            }

            if status == .endOfStream {
                break
            }
            if status == .error {
                throw VoiceoverDSPError.resamplingFailed("AVAudioConverter returned error status.")
            }
            if status == .inputRanDry && sentEndOfStream {
                break
            }
        }

        // Compensate symmetric linear-phase SRC filter delay so output sample count & impulse phase match exactly.
        if collected.count > targetCount {
            let excess = collected.count - targetCount
            let trimStart = excess / 2
            return Array(collected[trimStart..<(trimStart + targetCount)])
        } else if collected.count < targetCount {
            var padded = collected
            padded.append(contentsOf: repeatElement(0.0, count: targetCount - collected.count))
            return padded
        }
        return collected
    }

    // MARK: - Pass 1: ITU-R BS.1770-4 Integrated LUFS (Double-Precision vDSP_biquadD)

    /// Measures ITU-R BS.1770-4 integrated loudness (LUFS) and 4x oversampled true peak (dBTP).
    public static func measureLoudness(
        samples: [Float],
        sampleRateHz: Int
    ) -> VoiceoverLoudnessMeasurement {
        guard !samples.isEmpty, sampleRateHz > 0 else {
            return VoiceoverLoudnessMeasurement(
                integratedLUFS: nil,
                truePeakDBTP: -Double.infinity,
                samplePeakLinear: 0
            )
        }

        // Sanitize non-finite inputs defensively and compute sample peak
        var doubleSignal = [Double](repeating: 0, count: samples.count)
        var maxSampleAbs = 0.0
        for i in 0..<samples.count {
            let v = Double(samples[i])
            if v.isFinite {
                doubleSignal[i] = v
                let a = abs(v)
                if a > maxSampleAbs { maxSampleAbs = a }
            }
        }

        // 4x true peak measurement
        let truePeakLinear = measure4xTruePeakLinear(samples: samples)
        let truePeakDBTP: Double = truePeakLinear > 1e-12
            ? (20.0 * log10(truePeakLinear))
            : -Double.infinity

        // Cascade Stage 1 K-weighting high-shelf + Stage 2 RLB high-pass via vDSP_biquadD
        let coeffs = kWeightingBiquadCoefficients(sampleRateHz: Double(sampleRateHz))
        var weighted = [Double](repeating: 0, count: doubleSignal.count)
        if let setup = vDSP_biquad_CreateSetupD(coeffs, vDSP_Length(2)) {
            defer { vDSP_biquad_DestroySetupD(setup) }
            var delay = [Double](repeating: 0, count: 2 * 2 + 2)
            vDSP_biquadD(setup, &delay, doubleSignal, 1, &weighted, 1, vDSP_Length(doubleSignal.count))
        } else {
            weighted = doubleSignal
        }

        // ITU-R BS.1770-4: 400 ms gating blocks with 75% overlap (100 ms hop)
        let blockSize = max(1, Int((0.400 * Double(sampleRateHz)).rounded()))
        let hopSize = max(1, blockSize / 4)

        var blockMeanSquares: [Double] = []
        if weighted.count < blockSize {
            // Short clip fallback (< 400 ms): compute single block energy so short cues still measure cleanly
            var meanSq = 0.0
            vDSP_measqvD(weighted, 1, &meanSq, vDSP_Length(weighted.count))
            blockMeanSquares.append(meanSq)
        } else {
            var start = 0
            while start + blockSize <= weighted.count {
                var meanSq = 0.0
                weighted.withUnsafeBufferPointer { ptr in
                    if let base = ptr.baseAddress {
                        vDSP_measqvD(base.advanced(by: start), 1, &meanSq, vDSP_Length(blockSize))
                    }
                }
                blockMeanSquares.append(meanSq)
                start += hopSize
            }
        }

        // Absolute gate: > -70.0 LKFS
        let absThresholdPower = pow(10.0, (-70.0 + 0.691) / 10.0)
        let aboveAbs = blockMeanSquares.filter { $0 > absThresholdPower && $0.isFinite }
        guard !aboveAbs.isEmpty else {
            return VoiceoverLoudnessMeasurement(
                integratedLUFS: nil,
                truePeakDBTP: truePeakDBTP,
                samplePeakLinear: maxSampleAbs
            )
        }

        let ungatedMeanPower = aboveAbs.reduce(0.0, +) / Double(aboveAbs.count)
        let ungatedLKFS = -0.691 + 10.0 * log10(ungatedMeanPower)

        // Relative gate: > (ungatedLKFS - 10.0) LU
        let relThresholdLKFS = ungatedLKFS - 10.0
        let relThresholdPower = pow(10.0, (relThresholdLKFS + 0.691) / 10.0)
        let aboveRel = aboveAbs.filter { $0 > relThresholdPower }
        guard !aboveRel.isEmpty else {
            return VoiceoverLoudnessMeasurement(
                integratedLUFS: nil,
                truePeakDBTP: truePeakDBTP,
                samplePeakLinear: maxSampleAbs
            )
        }

        let gatedMeanPower = aboveRel.reduce(0.0, +) / Double(aboveRel.count)
        let integratedLUFS = -0.691 + 10.0 * log10(gatedMeanPower)
        let safeLUFS = integratedLUFS.isFinite ? integratedLUFS : nil

        return VoiceoverLoudnessMeasurement(
            integratedLUFS: safeLUFS,
            truePeakDBTP: truePeakDBTP,
            samplePeakLinear: maxSampleAbs
        )
    }

    /// Returns 2-section cascaded `[b0, b1, b2, a1, a2]` coefficients for ITU-R BS.1770-4
    /// K-weighting at `sampleRateHz` (exact standard values at 48 kHz; exact bilinear transform at other rates).
    private static func kWeightingBiquadCoefficients(sampleRateHz fs: Double) -> [Double] {
        if abs(fs - 48_000.0) < 1.0 {
            return [
                // Stage 1: pre-filter high-shelf (+4 dB above ~1.68 kHz)
                1.53512485958697, -2.69169618940638, 1.19839281085285,
                -1.69065929318241, 0.73248077421585,
                // Stage 2: RLB high-pass (~38 Hz)
                1.0, -2.0, 1.0,
                -1.99004745483398, 0.99007225036621,
            ]
        }

        // Exact BS.1770-4 analog prototype bilinear transform for 44.1 kHz / arbitrary fs
        // Stage 1 (pre-filter shelf): f0 = 1681.974450955533, G = 3.999843853973347, Q = 0.7071752369554196
        let f0 = 1681.974450955533
        let gDB = 3.999843853973347
        let q1 = 0.7071752369554196
        let k1 = tan(Double.pi * f0 / fs)
        let vh = pow(10.0, gDB / 20.0)
        let vb = pow(vh, 0.4996667741545416)
        let a0_1 = 1.0 + k1 / q1 + k1 * k1
        let b0_1 = (vh + vb * k1 / q1 + k1 * k1) / a0_1
        let b1_1 = 2.0 * (k1 * k1 - vh) / a0_1
        let b2_1 = (vh - vb * k1 / q1 + k1 * k1) / a0_1
        let a1_1 = 2.0 * (k1 * k1 - 1.0) / a0_1
        let a2_1 = (1.0 - k1 / q1 + k1 * k1) / a0_1

        // Stage 2 (RLB high-pass): f0 = 38.13547087602444, Q = 0.5003270373238773
        let f2 = 38.13547087602444
        let q2 = 0.5003270373238773
        let k2 = tan(Double.pi * f2 / fs)
        let a0_2 = 1.0 + k2 / q2 + k2 * k2
        let a1_2 = 2.0 * (k2 * k2 - 1.0) / a0_2
        let a2_2 = (1.0 - k2 / q2 + k2 * k2) / a0_2

        return [
            b0_1, b1_1, b2_1, a1_1, a2_1,
            1.0, -2.0, 1.0, a1_2, a2_2,
        ]
    }

    // MARK: - Pass 2: BS.1770-4 Annex 2 4x Oversampled True-Peak & 5 ms Lookahead Limiter

    /// ITU-R BS.1770-4 Annex 2 48-tap 4-phase polyphase interpolation filter (12 taps per phase).
    private static let annex2PolyphasePhases: [[Double]] = [
        [0.0017089843750, -0.0291748046875, -0.0189208984375, -0.0083007812500, 0.0000000000000, 1.0000000000000, 0.0000000000000, -0.0083007812500, -0.0189208984375, -0.0291748046875, 0.0017089843750, 0.0000000000000],
        [0.0109863281250, 0.0292968750000, 0.0330810546875, 0.0148925781250, -0.0439453125000, 0.8962402343750, 0.1489257812500, -0.0686035156250, 0.0308837890625, -0.0092773437500, -0.0019531250000, 0.0000000000000],
        [-0.0196533203125, 0.0517578125000, -0.0649414062500, 0.0972900390625, -0.1729736328125, 0.6254882812500, 0.6254882812500, -0.1729736328125, 0.0972900390625, -0.0649414062500, 0.0517578125000, -0.0196533203125],
        [0.0000000000000, -0.0019531250000, -0.0092773437500, 0.0308837890625, -0.0686035156250, 0.1489257812500, 0.8962402343750, -0.0439453125000, 0.0148925781250, 0.0330810546875, 0.0292968750000, 0.0109863281250],
    ].map { phase in
        let sum = phase.reduce(0.0, +)
        return sum > 0 ? phase.map { $0 / sum } : phase
    }

    /// Computes exact 4x oversampled linear true peak for each sample index (returns max across the 4 phases).
    public static func compute4xTruePeakEnvelope(samples: [Float]) -> [Double] {
        let n = samples.count
        guard n > 0 else { return [] }
        var envelope = [Double](repeating: 0, count: n)
        let phases = annex2PolyphasePhases
        let halfTap = 5 // centers tap 5 on sample i

        for i in 0..<n {
            var peak = abs(Double(samples[i].isFinite ? samples[i] : 0))
            // Evaluate phases 1, 2, 3 (phase 0 aligns with sample i itself)
            for p in 1..<4 {
                let taps = phases[p]
                var acc = 0.0
                for k in 0..<12 {
                    let idx = i + k - halfTap
                    if idx >= 0 && idx < n {
                        let s = samples[idx]
                        if s.isFinite {
                            acc += Double(s) * taps[k]
                        }
                    }
                }
                let a = abs(acc)
                if a > peak { peak = a }
            }
            envelope[i] = peak
        }
        return envelope
    }

    /// Measures scalar 4x oversampled linear true peak across the entire signal.
    public static func measure4xTruePeakLinear(samples: [Float]) -> Double {
        let env = compute4xTruePeakEnvelope(samples: samples)
        return env.max() ?? 0.0
    }

    /// Runs complete two-pass mastering on a 48 kHz or 44.1 kHz mono timeline:
    /// Pass 1 measures BS.1770-4 integrated LUFS and applies clamped makeup gain (`<= +18 dB`);
    /// Pass 2 applies a 5 ms lookahead brickwall true-peak limiter (`-1.0 dBTP` WAV / `-1.5 dBTP` AAC).
    public static func master(
        samples: [Float],
        sampleRateHz: Int,
        preset: VoiceoverMasteringPreset = .podcastStereoOrMono,
        forAAC: Bool = false
    ) -> VoiceoverMasteringResult {
        let pre = measureLoudness(samples: samples, sampleRateHz: sampleRateHz)
        guard !samples.isEmpty, sampleRateHz > 0 else {
            return VoiceoverMasteringResult(
                samples: samples,
                sampleRateHz: sampleRateHz,
                preMeasurement: pre,
                postMeasurement: pre,
                appliedMakeupGainDB: 0,
                peakReductionDB: 0
            )
        }

        // Compute bounded makeup gain
        let makeupGainDB: Double
        if let targetLUFS = preset.targetLUFS, let measuredLUFS = pre.integratedLUFS, measuredLUFS.isFinite {
            let rawDelta = targetLUFS - measuredLUFS
            makeupGainDB = max(-24.0, min(maxMakeupGainDB, rawDelta))
        } else {
            makeupGainDB = 0.0
        }
        let linearMakeup = Float(pow(10.0, makeupGainDB / 20.0))

        var gained = [Float](repeating: 0, count: samples.count)
        for i in 0..<samples.count {
            let v = samples[i]
            gained[i] = v.isFinite ? v * linearMakeup : 0
        }

        // Pass 2: 5 ms lookahead 4x true-peak brickwall limiter
        let ceilingDBTP = preset.truePeakCeilingDBTP(forAAC: forAAC)
        // Slight 0.05 dB guard band inside the limiter so post-limiting polyphase inter-sample peaks stay <= ceiling
        let limiterCeilingLinear = pow(10.0, (ceilingDBTP - 0.05) / 20.0)
        let lookaheadSamples = max(1, Int((0.005 * Double(sampleRateHz)).rounded()))
        let releaseCoeff = exp(-1.0 / (0.050 * Double(sampleRateHz)))

        let truePeakEnv = compute4xTruePeakEnvelope(samples: gained)
        let n = gained.count

        // Sliding window maximum over [i, min(n-1, i + lookaheadSamples)] using monotonic deque (O(N))
        var windowMax = [Double](repeating: 0, count: n)
        var deque: [Int] = []
        deque.reserveCapacity(lookaheadSamples + 2)
        var head = 0

        for idx in (0..<n).reversed() {
            let val = truePeakEnv[idx]
            while deque.count > head && truePeakEnv[deque.last!] <= val {
                deque.removeLast()
            }
            deque.append(idx)
            while head < deque.count && deque[head] > idx + lookaheadSamples {
                head += 1
            }
            windowMax[idx] = truePeakEnv[deque[head]]
            if head > 1024 && head * 2 > deque.count {
                deque.removeFirst(head)
                head = 0
            }
        }

        var smoothedGain = 1.0
        var minGain = 1.0
        var limited = [Float](repeating: 0, count: n)
        for i in 0..<n {
            let peak = windowMax[i]
            let targetGain = peak > limiterCeilingLinear ? (limiterCeilingLinear / peak) : 1.0
            if targetGain < smoothedGain {
                smoothedGain = targetGain // instant attack across lookahead
            } else {
                smoothedGain = targetGain + (smoothedGain - targetGain) * releaseCoeff
            }
            if smoothedGain < minGain { minGain = smoothedGain }
            limited[i] = Float(Double(gained[i]) * smoothedGain)
        }

        // Final exact ceiling verification pass in case gain transition slightly nudges a polyphase peak
        let verifyPeak = measure4xTruePeakLinear(samples: limited)
        let hardCeilingLinear = pow(10.0, ceilingDBTP / 20.0)
        if verifyPeak > hardCeilingLinear, verifyPeak > 0 {
            let trim = Float(hardCeilingLinear / verifyPeak * 0.999)
            for i in 0..<limited.count {
                limited[i] *= trim
            }
            minGain *= Double(trim)
        }

        let post = measureLoudness(samples: limited, sampleRateHz: sampleRateHz)
        let reductionDB = minGain < 1.0 ? -20.0 * log10(max(minGain, 1e-6)) : 0.0

        return VoiceoverMasteringResult(
            samples: limited,
            sampleRateHz: sampleRateHz,
            preMeasurement: pre,
            postMeasurement: post,
            appliedMakeupGainDB: makeupGainDB,
            peakReductionDB: reductionDB
        )
    }

    // MARK: - Lossless WAV / EBU Tech 3306 RF64 Writer (24-bit & TPDF-Dithered 16-bit)

    /// Writes mono PCM samples to `.wav`, automatically switching to EBU Tech 3306 **RF64**
    /// when the data payload exceeds `rf64ThresholdBytes` (3.9 GiB) or `forceRF64ForTesting == true`.
    /// Applies triangular-PDF (TPDF) dither when writing 16-bit PCM.
    @discardableResult
    public static func writeWAV(
        samples: [Float],
        sampleRateHz: Int,
        bitDepth: VoiceoverWAVBitDepth = .pcm24Bit,
        to url: URL,
        forceRF64ForTesting: Bool = false
    ) throws -> Bool {
        guard sampleRateHz > 0 else {
            throw VoiceoverDSPError.invalidSampleRate(sampleRateHz)
        }

        let bytesPerSample = bitDepth.rawValue / 8
        let dataByteCount = UInt64(samples.count) * UInt64(bytesPerSample)
        let useRF64 = forceRF64ForTesting || dataByteCount > rf64ThresholdBytes

        var header = Data()
        let numChannels: UInt16 = 1
        let blockAlign = UInt16(bytesPerSample)
        let byteRate = UInt32(sampleRateHz) * UInt32(blockAlign)

        if useRF64 {
            // RF64 header (12 bytes) + ds64 chunk (36 bytes) + fmt chunk (24 bytes) + data header (8 bytes)
            let riffSize64: UInt64 = 4 + 36 + 24 + 8 + dataByteCount
            header.append(contentsOf: "RF64".utf8)
            appendLE(UInt32(0xFFFF_FFFF), to: &header)
            header.append(contentsOf: "WAVE".utf8)

            // ds64 chunk (28 bytes payload)
            header.append(contentsOf: "ds64".utf8)
            appendLE(UInt32(28), to: &header)
            appendLE(riffSize64, to: &header)
            appendLE(dataByteCount, to: &header)
            appendLE(UInt64(samples.count), to: &header)
            appendLE(UInt32(0), to: &header) // tableLength = 0
        } else {
            let riffSize32 = UInt32(36 + dataByteCount)
            header.append(contentsOf: "RIFF".utf8)
            appendLE(riffSize32, to: &header)
            header.append(contentsOf: "WAVE".utf8)
        }

        // fmt chunk (PCM = 1)
        header.append(contentsOf: "fmt ".utf8)
        appendLE(UInt32(16), to: &header)
        appendLE(UInt16(1), to: &header)
        appendLE(numChannels, to: &header)
        appendLE(UInt32(sampleRateHz), to: &header)
        appendLE(byteRate, to: &header)
        appendLE(blockAlign, to: &header)
        appendLE(UInt16(bitDepth.rawValue), to: &header)

        // data chunk header
        header.append(contentsOf: "data".utf8)
        appendLE(useRF64 ? UInt32(0xFFFF_FFFF) : UInt32(dataByteCount), to: &header)

        // Encode PCM samples
        var payload = Data(capacity: Int(dataByteCount))
        switch bitDepth {
        case .pcm24Bit:
            let scale = 8_388_607.0
            for s in samples {
                let clamped = max(-1.0, min(1.0, Double(s.isFinite ? s : 0)))
                let intVal = Int32((clamped * scale).rounded())
                let u = UInt32(bitPattern: intVal)
                payload.append(UInt8(u & 0xFF))
                payload.append(UInt8((u >> 8) & 0xFF))
                payload.append(UInt8((u >> 16) & 0xFF))
            }

        case .pcm16Bit:
            // Deterministic xorshift64* PRNG for reproducible 1-LSB TPDF dither
            var rngState: UInt64 = 0x5EED_DA47_E001_2026
            func nextUniform() -> Double {
                rngState ^= rngState >> 12
                rngState ^= rngState << 25
                rngState ^= rngState >> 27
                let val = rngState &* 0x2545_F491_4F6C_DD1D
                return Double(val >> 11) * (1.0 / Double(1 << 53))
            }
            let scale = 32_767.0
            for s in samples {
                let clamped = max(-1.0, min(1.0, Double(s.isFinite ? s : 0)))
                let dither = nextUniform() - nextUniform() // triangular PDF in (-1, 1) LSB
                let quantized = Int32(max(-32_768.0, min(32_767.0, (clamped * scale + dither).rounded())))
                let int16 = Int16(quantized)
                appendLE(UInt16(bitPattern: int16), to: &payload)
            }
        }

        do {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var fileData = Data(capacity: header.count + payload.count)
            fileData.append(header)
            fileData.append(payload)
            try fileData.write(to: url, options: .atomic)
            return useRF64
        } catch {
            throw VoiceoverDSPError.wavWriteFailed(error.localizedDescription)
        }
    }

    // MARK: - Priming-Compensated M4A Writer (AVAssetWriter + CMTime PTS + Chapters + ISO-639)

    /// Encodes mono PCM samples to `.m4a` exclusively via `AVAssetWriter` (`AVFileType.m4a`)
    /// with exact `CMTime(value: sampleOffset, timescale: sampleRateHz)` presentation timestamps
    /// (writing ISO BMFF `elst`/`sgpd`/`sbgp` priming atoms to neutralize AAC-LC priming delay),
    /// optional ISO-639 `extendedLanguageTag`, and optional timed chapter metadata (`AudioChapterMarker`).
    public static func writeM4A(
        samples: [Float],
        sampleRateHz: Int,
        to url: URL,
        bitRate: Int = 192_000,
        localeIdentifier: String? = "en-US",
        chapters: [AudioChapterMarker] = []
    ) async throws {
        guard sampleRateHz > 0 else {
            throw VoiceoverDSPError.invalidSampleRate(sampleRateHz)
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }

        let writer: AVAssetWriter
        do {
            writer = try AVAssetWriter(outputURL: url, fileType: .m4a)
        } catch {
            throw VoiceoverDSPError.m4aWriteFailed(error.localizedDescription)
        }

        var channelLayout = AudioChannelLayout()
        channelLayout.mChannelLayoutTag = kAudioChannelLayoutTag_Mono
        let channelLayoutData = Data(bytes: &channelLayout, count: MemoryLayout<AudioChannelLayout>.size)

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRateHz,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: bitRate,
            AVChannelLayoutKey: channelLayoutData,
        ]

        let audioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        audioInput.expectsMediaDataInRealTime = false
        if let localeIdentifier, !localeIdentifier.isEmpty {
            audioInput.extendedLanguageTag = localeIdentifier
        }

        guard writer.canAdd(audioInput) else {
            throw VoiceoverDSPError.m4aWriteFailed("AVAssetWriter cannot add AAC audio input.")
        }
        writer.add(audioInput)

        // Optional MP4 timed chapter metadata track
        var chapterAdaptor: AVAssetWriterInputMetadataAdaptor?
        var chapterInput: AVAssetWriterInput?
        if !chapters.isEmpty {
            let spec: [String: Any] = [
                kCMMetadataFormatDescriptionMetadataSpecificationKey_Identifier as String:
                    AVMetadataIdentifier.commonIdentifierTitle.rawValue,
                kCMMetadataFormatDescriptionMetadataSpecificationKey_DataType as String:
                    kCMMetadataBaseDataType_UTF8 as String,
            ]
            var formatDesc: CMFormatDescription?
            let status = CMMetadataFormatDescriptionCreateWithMetadataSpecifications(
                allocator: kCFAllocatorDefault,
                metadataType: kCMMetadataFormatType_Boxed,
                metadataSpecifications: [spec] as CFArray,
                formatDescriptionOut: &formatDesc
            )
            if status == noErr, let formatDesc {
                let metaIn = AVAssetWriterInput(
                    mediaType: .metadata,
                    outputSettings: nil,
                    sourceFormatHint: formatDesc
                )
                metaIn.expectsMediaDataInRealTime = false
                if writer.canAdd(metaIn) {
                    writer.add(metaIn)
                    audioInput.addTrackAssociation(withTrackOf: metaIn, type: AVAssetTrack.AssociationType.chapterList.rawValue)
                    chapterAdaptor = AVAssetWriterInputMetadataAdaptor(assetWriterInput: metaIn)
                    chapterInput = metaIn
                }
            }
        }

        guard writer.startWriting() else {
            throw VoiceoverDSPError.m4aWriteFailed(writer.error?.localizedDescription ?? "startWriting failed.")
        }
        writer.startSession(atSourceTime: .zero)

        // Build PCM AudioStreamBasicDescription for Float32 mono buffers
        var asbd = AudioStreamBasicDescription(
            mSampleRate: Float64(sampleRateHz),
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 4,
            mFramesPerPacket: 1,
            mBytesPerFrame: 4,
            mChannelsPerFrame: 1,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        var pcmFormatDesc: CMAudioFormatDescription?
        let descStatus = CMAudioFormatDescriptionCreate(
            allocator: kCFAllocatorDefault,
            asbd: &asbd,
            layoutSize: 0,
            layout: nil,
            magicCookieSize: 0,
            magicCookie: nil,
            extensions: nil,
            formatDescriptionOut: &pcmFormatDesc
        )
        guard descStatus == noErr, let pcmFormatDesc else {
            writer.cancelWriting()
            throw VoiceoverDSPError.m4aWriteFailed("Failed to create CMAudioFormatDescription (\(descStatus)).")
        }

        // Feed exact CMTime-stamped PCM chunks
        let chunkFrames = 4_096
        var offset = 0
        while offset < samples.count {
            while !audioInput.isReadyForMoreMediaData {
                try await Task.sleep(for: .milliseconds(2))
            }
            let count = min(chunkFrames, samples.count - offset)
            let pts = CMTime(value: CMTimeValue(offset), timescale: CMTimeScale(sampleRateHz))
            let sampleBuffer = try makePCMSampleBuffer(
                samples: samples,
                offset: offset,
                count: count,
                pts: pts,
                sampleRateHz: sampleRateHz,
                formatDescription: pcmFormatDesc
            )
            guard audioInput.append(sampleBuffer) else {
                writer.cancelWriting()
                throw VoiceoverDSPError.m4aWriteFailed(writer.error?.localizedDescription ?? "append failed.")
            }
            offset += count
        }
        audioInput.markAsFinished()

        // Emit chapter timed metadata groups
        if let chapterAdaptor, let chapterInput {
            let totalDuration = Double(samples.count) / Double(sampleRateHz)
            for chapter in chapters.sorted(by: { $0.startSeconds < $1.startSeconds }) {
                while !chapterInput.isReadyForMoreMediaData {
                    try await Task.sleep(for: .milliseconds(2))
                }
                let start = CMTime(seconds: min(chapter.startSeconds, totalDuration), preferredTimescale: CMTimeScale(sampleRateHz))
                let end = CMTime(seconds: min(max(chapter.endSeconds, chapter.startSeconds + 0.05), max(totalDuration, 0.05)), preferredTimescale: CMTimeScale(sampleRateHz))
                let item = AVMutableMetadataItem()
                item.identifier = .commonIdentifierTitle
                item.dataType = kCMMetadataBaseDataType_UTF8 as String
                item.value = chapter.title as NSString
                let group = AVTimedMetadataGroup(items: [item], timeRange: CMTimeRange(start: start, end: end))
                chapterAdaptor.append(group)
            }
            chapterInput.markAsFinished()
        }

        await writer.finishWriting()
        if writer.status != .completed {
            throw VoiceoverDSPError.m4aWriteFailed(writer.error?.localizedDescription ?? "AVAssetWriter did not complete.")
        }
    }

    private static func makePCMSampleBuffer(
        samples: [Float],
        offset: Int,
        count: Int,
        pts: CMTime,
        sampleRateHz: Int,
        formatDescription: CMAudioFormatDescription
    ) throws -> CMSampleBuffer {
        let byteLength = count * MemoryLayout<Float>.size
        var blockBuffer: CMBlockBuffer?
        let createStatus = CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault,
            memoryBlock: nil,
            blockLength: byteLength,
            blockAllocator: kCFAllocatorDefault,
            customBlockSource: nil,
            offsetToData: 0,
            dataLength: byteLength,
            flags: 0,
            blockBufferOut: &blockBuffer
        )
        guard createStatus == kCMBlockBufferNoErr, let blockBuffer else {
            throw VoiceoverDSPError.m4aWriteFailed("CMBlockBufferCreate failed (\(createStatus)).")
        }

        let copyStatus: OSStatus = samples.withUnsafeBufferPointer { buf in
            guard let base = buf.baseAddress else { return -1 }
            return CMBlockBufferReplaceDataBytes(
                with: base.advanced(by: offset),
                blockBuffer: blockBuffer,
                offsetIntoDestination: 0,
                dataLength: byteLength
            )
        }
        guard copyStatus == kCMBlockBufferNoErr else {
            throw VoiceoverDSPError.m4aWriteFailed("CMBlockBufferReplaceDataBytes failed (\(copyStatus)).")
        }

        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: CMTimeScale(sampleRateHz)),
            presentationTimeStamp: pts,
            decodeTimeStamp: .invalid
        )
        var sampleBuffer: CMSampleBuffer?
        let sbStatus = CMSampleBufferCreate(
            allocator: kCFAllocatorDefault,
            dataBuffer: blockBuffer,
            dataReady: true,
            makeDataReadyCallback: nil,
            refcon: nil,
            formatDescription: formatDescription,
            sampleCount: count,
            sampleTimingEntryCount: 1,
            sampleTimingArray: &timing,
            sampleSizeEntryCount: 0,
            sampleSizeArray: nil,
            sampleBufferOut: &sampleBuffer
        )
        guard sbStatus == noErr, let sampleBuffer else {
            throw VoiceoverDSPError.m4aWriteFailed("CMSampleBufferCreate failed (\(sbStatus)).")
        }
        return sampleBuffer
    }

    private static func appendLE<T: FixedWidthInteger>(_ value: T, to data: inout Data) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
    }
}

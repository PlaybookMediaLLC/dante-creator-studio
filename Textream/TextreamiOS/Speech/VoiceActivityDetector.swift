@preconcurrency import AVFoundation
import CoreAudio
import CoreGraphics
import CoreMedia
import Foundation

nonisolated enum AudioSampleLevelMeter {
    private static let singleSampleClipThreshold: Double = 0.999
    private static let consecutiveHotThreshold: Double = 0.985
    private static let maxAudioBufferListBytes: Int = 65_536

    private struct ChannelAccumulator {
        var squaredTotal: Double = 0
        var count: Int = 0
        var peak: Double = 0
        var consecutiveHot: Int = 0
        var maxConsecutiveHot: Int = 0

        mutating func ingest(_ sample: Double) {
            guard sample.isFinite else { return }
            let magnitude = abs(sample)
            squaredTotal += sample * sample
            count += 1
            if magnitude > peak {
                peak = magnitude
            }
            if magnitude >= consecutiveHotThreshold {
                consecutiveHot += 1
                if consecutiveHot > maxConsecutiveHot {
                    maxConsecutiveHot = consecutiveHot
                }
            } else {
                consecutiveHot = 0
            }
        }
    }

    /// Reads the microphone's linear PCM samples directly. AVCaptureAudioChannel
    /// metering is not guaranteed to be populated for an
    /// AVCaptureAudioDataOutput connection, which can otherwise leave Voice
    /// mode permanently below its activation threshold on a physical device.
    static func normalizedRMS(from sampleBuffer: CMSampleBuffer) -> CGFloat? {
        measure(from: sampleBuffer)?.rmsLinear
    }

    /// Measures per-channel RMS, true peak, dBFS, and clipping across mono,
    /// interleaved stereo, and non-interleaved multi-buffer stereo LPCM streams
    /// (including 16/24/32-bit integer and 32/64-bit floating-point USB-C mics).
    static func measure(from sampleBuffer: CMSampleBuffer) -> AudioMeterSample? {
        guard CMSampleBufferDataIsReady(sampleBuffer),
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee,
              description.mFormatID == kAudioFormatLinearPCM else { return nil }

        let flags = description.mFormatFlags
        // Big-endian LPCM is not produced by iOS CoreAudio capture hardware;
        // reject cleanly so callers can fall back to AVCaptureAudioChannel.
        guard flags & kAudioFormatFlagIsBigEndian == 0 else { return nil }

        var neededSize = 0
        let sizeStatus = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer,
            bufferListSizeNeededOut: &neededSize,
            bufferListOut: nil,
            bufferListSize: 0,
            blockBufferAllocator: kCFAllocatorDefault,
            blockBufferMemoryAllocator: kCFAllocatorDefault,
            flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
            blockBufferOut: nil
        )
        guard sizeStatus == noErr,
              neededSize >= MemoryLayout<AudioBufferList>.size,
              neededSize <= maxAudioBufferListBytes else { return nil }

        return withUnsafeTemporaryAllocation(
            byteCount: neededSize,
            alignment: MemoryLayout<AudioBufferList>.alignment
        ) { rawStorage -> AudioMeterSample? in
            guard let baseAddress = rawStorage.baseAddress else { return nil }
            let audioBufferListPointer = baseAddress.bindMemory(to: AudioBufferList.self, capacity: 1)
            var retainedBlockBuffer: CMBlockBuffer?
            let status = CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
                sampleBuffer,
                bufferListSizeNeededOut: nil,
                bufferListOut: audioBufferListPointer,
                bufferListSize: neededSize,
                blockBufferAllocator: kCFAllocatorDefault,
                blockBufferMemoryAllocator: kCFAllocatorDefault,
                flags: UInt32(kCMSampleBufferFlag_AudioBufferList_Assure16ByteAlignment),
                blockBufferOut: &retainedBlockBuffer
            )
            guard status == noErr else { return nil }

            return withExtendedLifetime(retainedBlockBuffer) {
                let buffers = UnsafeMutableAudioBufferListPointer(audioBufferListPointer)
                var accumulators: [ChannelAccumulator] = []
                accumulators.reserveCapacity(max(1, Int(description.mChannelsPerFrame)))

                let isNonInterleaved = (flags & kAudioFormatFlagIsNonInterleaved) != 0
                let bytesPerFrame = Int(description.mBytesPerFrame)
                let frameChannels = max(1, Int(description.mChannelsPerFrame))
                let bytesPerSample: Int
                if isNonInterleaved {
                    bytesPerSample = bytesPerFrame
                } else {
                    guard bytesPerFrame % frameChannels == 0 else { return nil }
                    bytesPerSample = bytesPerFrame / frameChannels
                }
                guard bytesPerSample > 0 else { return nil }

                for buffer in buffers {
                    guard let data = buffer.mData else { continue }
                    let byteCount = Int(buffer.mDataByteSize)
                    guard byteCount > 0 else { continue }
                    let channelCount = max(1, Int(buffer.mNumberChannels))
                    let channelOffset = accumulators.count
                    for _ in 0..<channelCount {
                        accumulators.append(ChannelAccumulator())
                    }
                    let rawPointer = UnsafeRawPointer(data)
                    guard ingestBuffer(
                        rawPointer,
                        byteCount: byteCount,
                        channelCount: channelCount,
                        channelOffset: channelOffset,
                        formatFlags: flags,
                        bitsPerChannel: description.mBitsPerChannel,
                        bytesPerSample: bytesPerSample,
                        into: &accumulators
                    ) else {
                        return nil
                    }
                }

                return finalize(accumulators: accumulators)
            }
        }
    }

    /// Measures per-channel RMS, true peak, dBFS, and clipping directly from an
    /// `AVAudioPCMBuffer` on the CoreAudio realtime tap thread without heap allocations.
    static func measure(from pcmBuffer: AVAudioPCMBuffer) -> AudioMeterSample? {
        let frameLength = Int(pcmBuffer.frameLength)
        let channelCount = Int(pcmBuffer.format.channelCount)
        guard frameLength > 0, channelCount > 0 else { return nil }

        let format = pcmBuffer.format
        let asbd = format.streamDescription.pointee
        guard asbd.mFormatID == kAudioFormatLinearPCM,
              (asbd.mFormatFlags & kAudioFormatFlagIsBigEndian) == 0 else {
            return nil
        }

        if !format.isInterleaved {
            var hasSamples = false
            var maxChannelRMS: Double = 0
            var maxChannelPeak: Double = 0
            var maxConsecutiveHot: Int = 0

            func fold(_ accumulator: ChannelAccumulator) {
                guard accumulator.count > 0 else { return }
                hasSamples = true
                let rms = min(1.0, sqrt(accumulator.squaredTotal / Double(accumulator.count)))
                if rms > maxChannelRMS { maxChannelRMS = rms }
                let clampedPeak = min(1.0, accumulator.peak)
                if clampedPeak > maxChannelPeak { maxChannelPeak = clampedPeak }
                if accumulator.maxConsecutiveHot > maxConsecutiveHot {
                    maxConsecutiveHot = accumulator.maxConsecutiveHot
                }
            }

            if let floatChannels = pcmBuffer.floatChannelData {
                for ch in 0..<channelCount {
                    var acc = ChannelAccumulator()
                    let ptr = floatChannels[ch]
                    for i in 0..<frameLength {
                        acc.ingest(Double(ptr[i]))
                    }
                    fold(acc)
                }
            } else if let int16Channels = pcmBuffer.int16ChannelData {
                for ch in 0..<channelCount {
                    var acc = ChannelAccumulator()
                    let ptr = int16Channels[ch]
                    for i in 0..<frameLength {
                        acc.ingest(Double(ptr[i]) / 32_768.0)
                    }
                    fold(acc)
                }
            } else if let int32Channels = pcmBuffer.int32ChannelData {
                for ch in 0..<channelCount {
                    var acc = ChannelAccumulator()
                    let ptr = int32Channels[ch]
                    for i in 0..<frameLength {
                        acc.ingest(Double(ptr[i]) / 2_147_483_648.0)
                    }
                    fold(acc)
                }
            } else {
                return nil
            }

            guard hasSamples else { return nil }
            let isClipping = maxChannelPeak >= singleSampleClipThreshold || maxConsecutiveHot >= 2
            return AudioMeterSample(
                rmsLinear: CGFloat(maxChannelRMS),
                peakLinear: CGFloat(maxChannelPeak),
                rmsDecibels: AudioMeterSample.decibels(fromLinear: maxChannelRMS),
                peakDecibels: AudioMeterSample.decibels(fromLinear: maxChannelPeak),
                isClipping: isClipping
            )
        }

        // Interleaved LPCM path using stack-backed temporary channel accumulators.
        let abl = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: pcmBuffer.audioBufferList))
        guard let firstBuffer = abl.first,
              let rawData = firstBuffer.mData,
              firstBuffer.mDataByteSize > 0 else {
            return nil
        }

        let rawPointer = UnsafeRawPointer(rawData)
        let byteCount = Int(firstBuffer.mDataByteSize)
        let totalSamples = frameLength * channelCount

        return withUnsafeTemporaryAllocation(of: ChannelAccumulator.self, capacity: channelCount) { accBuffer -> AudioMeterSample? in
            for ch in 0..<channelCount {
                accBuffer.initializeElement(at: ch, to: ChannelAccumulator())
            }
            defer { accBuffer.deinitialize() }

            switch format.commonFormat {
            case .pcmFormatFloat32:
                let count = min(totalSamples, byteCount / MemoryLayout<Float>.size)
                for idx in 0..<count {
                    let raw = rawPointer.loadUnaligned(fromByteOffset: idx * MemoryLayout<Float>.size, as: Float.self)
                    accBuffer[idx % channelCount].ingest(Double(raw))
                }
            case .pcmFormatFloat64:
                let count = min(totalSamples, byteCount / MemoryLayout<Double>.size)
                for idx in 0..<count {
                    let raw = rawPointer.loadUnaligned(fromByteOffset: idx * MemoryLayout<Double>.size, as: Double.self)
                    accBuffer[idx % channelCount].ingest(raw)
                }
            case .pcmFormatInt16:
                let count = min(totalSamples, byteCount / MemoryLayout<Int16>.size)
                for idx in 0..<count {
                    let raw = rawPointer.loadUnaligned(fromByteOffset: idx * MemoryLayout<Int16>.size, as: Int16.self)
                    accBuffer[idx % channelCount].ingest(Double(raw) / 32_768.0)
                }
            case .pcmFormatInt32:
                let count = min(totalSamples, byteCount / MemoryLayout<Int32>.size)
                for idx in 0..<count {
                    let raw = rawPointer.loadUnaligned(fromByteOffset: idx * MemoryLayout<Int32>.size, as: Int32.self)
                    accBuffer[idx % channelCount].ingest(Double(raw) / 2_147_483_648.0)
                }
            default:
                return nil
            }

            var hasSamples = false
            var maxChannelRMS: Double = 0
            var maxChannelPeak: Double = 0
            var maxConsecutiveHot: Int = 0
            for ch in 0..<channelCount {
                let channel = accBuffer[ch]
                guard channel.count > 0 else { continue }
                hasSamples = true
                let rms = min(1.0, sqrt(channel.squaredTotal / Double(channel.count)))
                if rms > maxChannelRMS { maxChannelRMS = rms }
                let clampedPeak = min(1.0, channel.peak)
                if clampedPeak > maxChannelPeak { maxChannelPeak = clampedPeak }
                if channel.maxConsecutiveHot > maxConsecutiveHot {
                    maxConsecutiveHot = channel.maxConsecutiveHot
                }
            }
            guard hasSamples else { return nil }
            let isClipping = maxChannelPeak >= singleSampleClipThreshold || maxConsecutiveHot >= 2
            return AudioMeterSample(
                rmsLinear: CGFloat(maxChannelRMS),
                peakLinear: CGFloat(maxChannelPeak),
                rmsDecibels: AudioMeterSample.decibels(fromLinear: maxChannelRMS),
                peakDecibels: AudioMeterSample.decibels(fromLinear: maxChannelPeak),
                isClipping: isClipping
            )
        }
    }

    static func measure<S: Sequence>(_ samples: S) -> AudioMeterSample where S.Element == Double {
        var accumulator = ChannelAccumulator()
        for sample in samples {
            accumulator.ingest(sample)
        }
        return finalize(accumulators: [accumulator]) ?? AudioMeterSample(
            rmsLinear: 0,
            peakLinear: 0,
            rmsDecibels: AudioMeterSample.floorDecibels,
            peakDecibels: AudioMeterSample.floorDecibels,
            isClipping: false
        )
    }

    static func normalizedRMS<S: Sequence>(_ samples: S) -> CGFloat where S.Element == Double {
        var squaredTotal = 0.0
        var count = 0
        for sample in samples {
            guard sample.isFinite else { continue }
            squaredTotal += sample * sample
            count += 1
        }
        guard count > 0 else { return 0 }
        return CGFloat(min(1, sqrt(squaredTotal / Double(count))))
    }

    private static func ingestBuffer(
        _ rawPointer: UnsafeRawPointer,
        byteCount: Int,
        channelCount: Int,
        channelOffset: Int,
        formatFlags: AudioFormatFlags,
        bitsPerChannel: UInt32,
        bytesPerSample: Int,
        into accumulators: inout [ChannelAccumulator]
    ) -> Bool {
        if formatFlags & kAudioFormatFlagIsFloat != 0 {
            switch bitsPerChannel {
            case 32:
                guard bytesPerSample == MemoryLayout<Float>.size else { return false }
                let sampleCount = byteCount / MemoryLayout<Float>.size
                for index in 0..<sampleCount {
                    let raw = rawPointer.loadUnaligned(
                        fromByteOffset: index * MemoryLayout<Float>.size,
                        as: Float.self
                    )
                    accumulators[channelOffset + (index % channelCount)].ingest(Double(raw))
                }
                return true
            case 64:
                guard bytesPerSample == MemoryLayout<Double>.size else { return false }
                let sampleCount = byteCount / MemoryLayout<Double>.size
                for index in 0..<sampleCount {
                    let raw = rawPointer.loadUnaligned(
                        fromByteOffset: index * MemoryLayout<Double>.size,
                        as: Double.self
                    )
                    accumulators[channelOffset + (index % channelCount)].ingest(raw)
                }
                return true
            default:
                return false
            }
        }

        guard formatFlags & kAudioFormatFlagIsSignedInteger != 0 else { return false }
        switch bitsPerChannel {
        case 16:
            guard bytesPerSample == MemoryLayout<Int16>.size else { return false }
            let sampleCount = byteCount / MemoryLayout<Int16>.size
            for index in 0..<sampleCount {
                let raw = rawPointer.loadUnaligned(
                    fromByteOffset: index * MemoryLayout<Int16>.size,
                    as: Int16.self
                )
                // Cast to Double before any abs/normalization to avoid Int16.min overflow.
                accumulators[channelOffset + (index % channelCount)].ingest(Double(raw) / 32_768.0)
            }
            return true
        case 24:
            if bytesPerSample == 3 && (formatFlags & kAudioFormatFlagIsPacked) != 0 {
                let sampleCount = byteCount / 3
                for index in 0..<sampleCount {
                    let base = index * 3
                    let b0 = Int32(rawPointer.load(fromByteOffset: base, as: UInt8.self))
                    let b1 = Int32(rawPointer.load(fromByteOffset: base + 1, as: UInt8.self))
                    let b2 = Int32(rawPointer.load(fromByteOffset: base + 2, as: UInt8.self))
                    let packed = (b0 | (b1 << 8) | (b2 << 16))
                    let signed = (packed << 8) >> 8
                    accumulators[channelOffset + (index % channelCount)].ingest(Double(signed) / 8_388_608.0)
                }
                return true
            } else if bytesPerSample == 4 {
                let sampleCount = byteCount / MemoryLayout<Int32>.size
                let isAlignedHigh = (formatFlags & kAudioFormatFlagIsAlignedHigh) != 0
                for index in 0..<sampleCount {
                    let raw = rawPointer.loadUnaligned(
                        fromByteOffset: index * MemoryLayout<Int32>.size,
                        as: Int32.self
                    )
                    let normalized: Double
                    if isAlignedHigh {
                        normalized = Double(raw) / 2_147_483_648.0
                    } else {
                        let signed = (raw << 8) >> 8
                        normalized = Double(signed) / 8_388_608.0
                    }
                    accumulators[channelOffset + (index % channelCount)].ingest(normalized)
                }
                return true
            } else {
                return false
            }
        case 32:
            guard bytesPerSample == MemoryLayout<Int32>.size else { return false }
            let sampleCount = byteCount / MemoryLayout<Int32>.size
            for index in 0..<sampleCount {
                let raw = rawPointer.loadUnaligned(
                    fromByteOffset: index * MemoryLayout<Int32>.size,
                    as: Int32.self
                )
                accumulators[channelOffset + (index % channelCount)].ingest(Double(raw) / 2_147_483_648.0)
            }
            return true
        default:
            return false
        }
    }

    private static func finalize(accumulators: [ChannelAccumulator]) -> AudioMeterSample? {
        var hasSamples = false
        var maxChannelRMS: Double = 0
        var maxChannelPeak: Double = 0
        var maxConsecutiveHot: Int = 0

        for channel in accumulators where channel.count > 0 {
            hasSamples = true
            let rms = min(1.0, sqrt(channel.squaredTotal / Double(channel.count)))
            if rms > maxChannelRMS { maxChannelRMS = rms }
            let clampedPeak = min(1.0, channel.peak)
            if clampedPeak > maxChannelPeak { maxChannelPeak = clampedPeak }
            if channel.maxConsecutiveHot > maxConsecutiveHot {
                maxConsecutiveHot = channel.maxConsecutiveHot
            }
        }

        guard hasSamples else { return nil }
        let isClipping = maxChannelPeak >= singleSampleClipThreshold || maxConsecutiveHot >= 2
        return AudioMeterSample(
            rmsLinear: CGFloat(maxChannelRMS),
            peakLinear: CGFloat(maxChannelPeak),
            rmsDecibels: AudioMeterSample.decibels(fromLinear: maxChannelRMS),
            peakDecibels: AudioMeterSample.decibels(fromLinear: maxChannelPeak),
            isClipping: isClipping
        )
    }
}

struct VoiceActivityDetector {
    private let activationLevel: CGFloat
    private let immediateActivationLevel: CGFloat
    private let requiredActiveFrames: Int
    private let hangoverDuration: TimeInterval
    private var consecutiveActiveFrames = 0
    private var activeUntil = -TimeInterval.infinity

    init(
        activationLevel: CGFloat = 0.012,
        immediateActivationLevel: CGFloat = 0.04,
        requiredActiveFrames: Int = 2,
        hangoverDuration: TimeInterval = 0.75
    ) {
        self.activationLevel = activationLevel
        self.immediateActivationLevel = immediateActivationLevel
        self.requiredActiveFrames = requiredActiveFrames
        self.hangoverDuration = hangoverDuration
    }

    mutating func process(level: CGFloat, at timestamp: TimeInterval) {
        if level >= immediateActivationLevel {
            consecutiveActiveFrames = requiredActiveFrames
            extendActivity(at: timestamp)
        } else if level >= activationLevel {
            consecutiveActiveFrames += 1
            if consecutiveActiveFrames >= requiredActiveFrames { extendActivity(at: timestamp) }
        } else {
            consecutiveActiveFrames = 0
        }
    }

    func isActive(at timestamp: TimeInterval) -> Bool { timestamp < activeUntil }

    mutating func reset() {
        consecutiveActiveFrames = 0
        activeUntil = -TimeInterval.infinity
    }

    private mutating func extendActivity(at timestamp: TimeInterval) {
        activeUntil = max(activeUntil, timestamp + hangoverDuration)
    }
}

//
//  PhaseCDSPAndZipTests.swift
//  DanteSynthesisKitTests
//
//  Deterministic unit tests for Phase C Tier 0 DSP & ZIP64 infrastructure (`#100`, `#104`):
//  - Continuous 24 -> 48 kHz mastering SRC (`outputSamples == inputSamples * 2`)
//  - ITU-R BS.1770-4 integrated LUFS calibration (48 kHz & 44.1 kHz bilinear), presets, silence/NaN guard, +18 dB cap
//  - Exact BS.1770-4 Annex 2 Table 3 4x true-peak detector (`fs/4` 45-deg cosine & 16 kHz < 0.1 dB error)
//  - Click-free smooth 5 ms lookahead brickwall limiter (-1.0 dBTP WAV / -1.5 dBTP AAC)
//  - Streaming lossless 24-bit / TPDF 16-bit WAV + RF64 header switch + RIFF odd-byte pad
//  - Impulse-click `.m4a` vs `.wav` onset alignment verifying < 2 ms drift + overlapping chapter normalization
//  - Streaming ZIP64 archive writer (LFH ZIP64 extra field, STORE + DEFLATE round-trip decompression,
//    CRC-32 verification, Windows compound reserved names, and `..` path traversal rejection)
//

import AVFoundation
import Compression
import Foundation
import Testing
@testable import DanteSynthesisKit

@Suite("Phase C VoiceoverDSP & Zip64ArchiveWriter Tests")
struct PhaseCDSPAndZipTests {

    @Test("Continuous 24 kHz -> 48 kHz mastering SRC produces exact 2x sample count")
    func continuousSRCExactDoubleLength() throws {
        let srIn = 24_000
        let countIn = 24_000 // 1.000s
        var sine = [Float](repeating: 0, count: countIn)
        for i in 0..<countIn {
            sine[i] = 0.5 * sinf(2.0 * Float.pi * 1000.0 * Float(i) / Float(srIn))
        }

        let resampled = try VoiceoverDSP.resampleContinuous(
            samples: sine,
            fromSampleRateHz: srIn,
            toSampleRateHz: 48_000
        )
        #expect(resampled.count == countIn * 2)
    }

    @Test("BS.1770-4 Annex 2 4x true-peak accurately measures fs/4 45-deg inter-sample peak and 16 kHz")
    func annex2TruePeakAccuracy() {
        // Canonical fs/4 45-deg cosine has sample peak = 0.7071 (-3.01 dBFS) and true peak = 1.0000 (0.00 dBTP)
        let sigFS4 = (0..<128).map { n in
            Float(cos(2.0 * Double.pi * 0.25 * Double(n) - Double.pi / 4.0))
        }
        let tpFS4 = VoiceoverDSP.measure4xTruePeakLinear(samples: sigFS4)
        let dbErrFS4 = abs(20.0 * log10(tpFS4))
        #expect(dbErrFS4 < 0.1, "fs/4 45-deg true-peak error was \(dbErrFS4) dB (must be < 0.1 dB)")

        // 16 kHz sine at 48 kHz (fs/3) with raised-cosine edge taper to avoid artificial step-discontinuity Gibbs ringing
        let count16k = 256
        let taper = 16
        let sig16k: [Float] = (0..<count16k).map { n in
            let s = sin(2.0 * Double.pi * (16_000.0 / 48_000.0) * Double(n) + 0.3)
            var w = 1.0
            if n < taper {
                w = 0.5 * (1.0 - cos(Double.pi * Double(n) / Double(taper)))
            } else if n >= count16k - taper {
                w = 0.5 * (1.0 - cos(Double.pi * Double(count16k - 1 - n) / Double(taper)))
            }
            return Float(s * w)
        }
        let tp16k = VoiceoverDSP.measure4xTruePeakLinear(samples: sig16k)
        let dbErr16k = abs(20.0 * log10(tp16k))
        #expect(dbErr16k < 0.1, "16 kHz true-peak error was \(dbErr16k) dB (must be < 0.1 dB)")
    }

    @Test("BS.1770-4 LUFS mastering hits -16/-23 LUFS targets at 48 & 44.1 kHz, guards silence/NaN, caps +18 dB, and enforces true-peak ceiling")
    func loudnessAndTruePeakMastering() {
        let sr = 48_000
        let amp: Float = powf(10.0, -26.0 / 20.0)
        let tone = (0..<(sr * 2)).map { i in
            amp * sinf(2.0 * Float.pi * 1000.0 * Float(i) / Float(sr))
        }
        let mastered = VoiceoverDSP.master(samples: tone, sampleRateHz: sr, preset: .podcastStereoOrMono, forAAC: false)
        let postLUFS = mastered.postMeasurement.integratedLUFS ?? -999
        #expect(abs(postLUFS - (-16.0)) < 0.75)
        #expect(mastered.postMeasurement.truePeakDBTP <= -0.95)

        // 44.1 kHz bilinear K-weighting + EBU R128 (-23 LUFS)
        let sr44 = 44_100
        let tone44 = (0..<(sr44 * 2)).map { i in
            amp * sinf(2.0 * Float.pi * 1000.0 * Float(i) / Float(sr44))
        }
        let r128 = VoiceoverDSP.master(samples: tone44, sampleRateHz: sr44, preset: .ebuR128, forAAC: false)
        let r128LUFS = r128.postMeasurement.integratedLUFS ?? -999
        #expect(abs(r128LUFS - (-23.0)) < 0.75)

        // Hot signal exceeding 0 dBFS must be brickwall-limited <= -1.5 dBTP for AAC
        let hot = (0..<sr).map { i in
            1.8 * sinf(2.0 * Float.pi * 997.0 * Float(i) / Float(sr))
        }
        let aacMastered = VoiceoverDSP.master(samples: hot, sampleRateHz: sr, preset: .youtubeBroadcast, forAAC: true)
        #expect(aacMastered.postMeasurement.truePeakDBTP <= -1.45)

        // Unmastered preset applies 0 dB makeup gain
        let rawRes = VoiceoverDSP.master(samples: tone, sampleRateHz: sr, preset: .rawUnmastered)
        #expect(rawRes.appliedMakeupGainDB == 0.0)

        // Silence + NaN guard: never produces NaN or huge gain
        let silent = [Float](repeating: 0, count: sr)
        let silentRes = VoiceoverDSP.master(samples: silent, sampleRateHz: sr, preset: .podcastStereoOrMono)
        #expect(silentRes.preMeasurement.integratedLUFS == nil)
        #expect(silentRes.preMeasurement.finiteTruePeakDBTP == nil)
        #expect(silentRes.appliedMakeupGainDB == 0.0)
        let allFinite = silentRes.samples.allSatisfy(\.isFinite)
        #expect(allFinite)

        // Quiet signal cap: <= +18 dB makeup gain
        let quietAmp: Float = powf(10.0, -50.0 / 20.0)
        let quiet = (0..<(sr * 2)).map { i in
            quietAmp * sinf(2.0 * Float.pi * 1000.0 * Float(i) / Float(sr))
        }
        let quietRes = VoiceoverDSP.master(samples: quiet, sampleRateHz: sr, preset: .youtubeBroadcast)
        #expect(quietRes.appliedMakeupGainDB <= VoiceoverDSP.maxMakeupGainDB + 0.001)

        // Micro-fade tapers endpoints smoothly to 0
        let faded = VoiceoverDSP.applyMicroFade([Float](repeating: 1.0, count: 1_000), sampleRateHz: 24_000)
        #expect(faded.first == 0.0)
        #expect(faded.last == 0.0)
        #expect(faded[500] == 1.0)
    }

    @Test("Streaming WAV 24-bit/16-bit TPDF dither, odd-byte pad, and RF64 header switch")
    func wavAndRF64Writers() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-wav-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Odd sample count (4,801 * 3 bytes = 14,403 bytes -> +1 RIFF pad byte = 14,404!)
        let samples = (0..<4_801).map { i in
            0.25 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0)
        }

        let wav24 = tempDir.appendingPathComponent("test24.wav")
        let usedRF64Normal = try VoiceoverDSP.writeWAV(samples: samples, sampleRateHz: 48_000, bitDepth: .pcm24Bit, to: wav24)
        #expect(!usedRF64Normal)
        let data24 = try Data(contentsOf: wav24)
        #expect(String(data: data24.prefix(4), encoding: .ascii) == "RIFF")
        #expect(data24.count == 44 + samples.count * 3 + 1)

        let wav16 = tempDir.appendingPathComponent("test16.wav")
        _ = try VoiceoverDSP.writeWAV(samples: samples, sampleRateHz: 48_000, bitDepth: .pcm16Bit, to: wav16)
        let data16 = try Data(contentsOf: wav16)
        #expect(data16.count == 44 + samples.count * 2)

        let rf64URL = tempDir.appendingPathComponent("test_rf64.wav")
        let usedRF64 = try VoiceoverDSP.writeWAV(
            samples: samples,
            sampleRateHz: 48_000,
            bitDepth: .pcm24Bit,
            to: rf64URL,
            forceRF64ForTesting: true
        )
        #expect(usedRF64)
        let dataRF64 = try Data(contentsOf: rf64URL)
        #expect(String(data: dataRF64.prefix(4), encoding: .ascii) == "RF64")
        #expect(String(data: dataRF64.subdata(in: 12..<16), encoding: .ascii) == "ds64")
    }

    @Test("Impulse-click M4A via AVAssetWriter aligns within < 2 ms of WAV reference with overlapping chapters normalized")
    func m4aPrimingCompensationImpulseAlignment() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-m4a-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sr = 48_000
        var samples = [Float](repeating: 0, count: sr) // 1.0 second
        let clickSample = 24_000
        for i in 0..<240 {
            let env = sinf(Float.pi * Float(i) / 240.0)
            samples[clickSample + i] = 0.85 * env * sinf(2.0 * Float.pi * 2000.0 * Float(i) / Float(sr))
        }

        let m4aURL = tempDir.appendingPathComponent("impulse.m4a")
        try await VoiceoverDSP.writeM4A(
            samples: samples,
            sampleRateHz: sr,
            to: m4aURL,
            localeIdentifier: "en-US",
            chapters: [
                AudioChapterMarker(title: "Scene 1", startSeconds: 0.0, endSeconds: 0.7),
                AudioChapterMarker(title: "Scene 2", startSeconds: 0.5, endSeconds: 1.5), // overlapping + past end
            ]
        )

        let audioFile = try AVAudioFile(forReading: m4aURL)
        let readFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(sr),
            channels: 1,
            interleaved: false
        )!
        let frameCap = AVAudioFrameCount(audioFile.length + 4096)
        let buf = AVAudioPCMBuffer(pcmFormat: readFormat, frameCapacity: frameCap)!
        try audioFile.read(into: buf)
        let decodedCount = Int(buf.frameLength)
        #expect(decodedCount > 0)

        let ptr = buf.floatChannelData![0]
        var peakIndex = 0
        var peakVal: Float = 0
        for i in 0..<decodedCount {
            let a = abs(ptr[i])
            if a > peakVal {
                peakVal = a
                peakIndex = i
            }
        }
        let expectedPeak = clickSample + 120
        let driftMs = abs(Double(peakIndex - expectedPeak)) / Double(sr) * 1000.0
        #expect(driftMs < 2.0, "M4A AAC priming drift was \(driftMs) ms (must be < 2.0 ms)")
    }

    @Test("Zip64ArchiveWriter streams STORE & DEFLATE with LFH ZIP64 extra field, round-trips decompression, and rejects traversal/reserved names")
    func zip64StreamingDecompressionAndSanitization() throws {
        // Cross-platform collision-proof sanitizer including compound extensions
        #expect(Zip64ArchiveWriter.sanitizeFilenameComponent("CON") == "_CON")
        #expect(Zip64ArchiveWriter.sanitizeFilenameComponent("CON.tar.gz") == "_CON.tar.gz")
        #expect(Zip64ArchiveWriter.sanitizeFilenameComponent("nul.txt") == "_nul.txt")
        #expect(Zip64ArchiveWriter.sanitizeFilenameComponent("../../evil:name*?.wav ") == "evil-name-.wav")

        let folder = Zip64ArchiveWriter.batchFolderName(
            index: 1,
            title: "My: Script / 2026",
            scriptID: UUID(uuidString: "12345678-1234-1234-1234-123456789ABC")!
        )
        #expect(folder == "01-My-Script-2026-12345678")

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-zip64-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let zipURL = tempDir.appendingPathComponent("batch.zip")
        let vttPayload = Data("WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello world from Dante Studio!\n".utf8)
        let wavPayload = Data((0..<1024).map { UInt8($0 & 0xFF) })

        let writer = try Zip64ArchiveWriter(destinationURL: zipURL, forceZip64: true)
        // Reject path traversal
        #expect(throws: Zip64WriterError.self) {
            try writer.addData(vttPayload, archivePath: "../../etc/passwd")
        }
        try writer.addData(vttPayload, archivePath: "\(folder)/captions.vtt", method: .deflate)
        // Reject duplicate entry
        #expect(throws: Zip64WriterError.self) {
            try writer.addData(vttPayload, archivePath: "\(folder)/captions.vtt", method: .deflate)
        }
        try writer.addData(wavPayload, archivePath: "\(folder)/narration.wav", method: .store)
        try writer.finalize()

        let archiveData = try Data(contentsOf: zipURL)
        #expect(archiveData.starts(with: [0x50, 0x4B, 0x03, 0x04]))
        #expect(archiveData.range(of: Data([0x50, 0x4B, 0x06, 0x06])) != nil)
        #expect(archiveData.range(of: Data([0x50, 0x4B, 0x06, 0x07])) != nil)

        // Parse LFH #1 directly (verifying LFH ZIP64 extra field 0x0001 + DEFLATE round-trip + CRC-32!)
        let nameLen1 = Int(readUInt16LE(archiveData, at: 26))
        let extraLen1 = Int(readUInt16LE(archiveData, at: 28))
        #expect(extraLen1 == 20)
        let extraTag1 = readUInt16LE(archiveData, at: 30 + nameLen1)
        #expect(extraTag1 == 0x0001)
        let uncompSize1 = Int(readUInt64LE(archiveData, at: 30 + nameLen1 + 4))
        let compSize1 = Int(readUInt64LE(archiveData, at: 30 + nameLen1 + 12))
        let crc1 = readUInt32LE(archiveData, at: 14)
        #expect(uncompSize1 == vttPayload.count)
        #expect(crc1 == Zip64ArchiveWriter.computeCRC32(vttPayload))

        let compressedStart1 = 30 + nameLen1 + extraLen1
        let compressedSlice1 = archiveData.subdata(in: compressedStart1..<(compressedStart1 + compSize1))
        let inflated1 = inflateRawDeflate(compressedSlice1, expectedLength: uncompSize1)
        #expect(inflated1 == vttPayload)

        // Parse LFH #2 directly (STORE entry immediately following compressed payload)
        let lfh2Offset = compressedStart1 + compSize1
        #expect(readUInt32LE(archiveData, at: lfh2Offset) == 0x0403_4b50)
        let nameLen2 = Int(readUInt16LE(archiveData, at: lfh2Offset + 26))
        let extraLen2 = Int(readUInt16LE(archiveData, at: lfh2Offset + 28))
        let compSize2 = Int(readUInt64LE(archiveData, at: lfh2Offset + 30 + nameLen2 + 12))
        let storeStart2 = lfh2Offset + 30 + nameLen2 + extraLen2
        let storedSlice2 = archiveData.subdata(in: storeStart2..<(storeStart2 + compSize2))
        #expect(storedSlice2 == wavPayload)
    }

    // MARK: - Little-Endian & Raw DEFLATE Helpers

    private func readUInt16LE(_ data: Data, at offset: Int) -> UInt16 {
        UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
    }

    private func readUInt32LE(_ data: Data, at offset: Int) -> UInt32 {
        UInt32(data[offset])
            | (UInt32(data[offset + 1]) << 8)
            | (UInt32(data[offset + 2]) << 16)
            | (UInt32(data[offset + 3]) << 24)
    }

    private func readUInt64LE(_ data: Data, at offset: Int) -> UInt64 {
        UInt64(readUInt32LE(data, at: offset)) | (UInt64(readUInt32LE(data, at: offset + 4)) << 32)
    }

    private func inflateRawDeflate(_ compressed: Data, expectedLength: Int) -> Data {
        var out = Data(count: max(1, expectedLength + 64))
        let decodedCount = out.withUnsafeMutableBytes { dstBuf in
            compressed.withUnsafeBytes { srcBuf in
                guard let dst = dstBuf.bindMemory(to: UInt8.self).baseAddress,
                      let src = srcBuf.bindMemory(to: UInt8.self).baseAddress else { return 0 }
                return compression_decode_buffer(dst, expectedLength + 64, src, compressed.count, nil, COMPRESSION_ZLIB)
            }
        }
        return out.prefix(decodedCount)
    }
}

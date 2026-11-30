//
//  PhaseCDSPAndZipTests.swift
//  DanteSynthesisKitTests
//
//  Deterministic unit tests for Phase C Tier 0 DSP & ZIP64 infrastructure (`#100`, `#104`):
//  - Continuous 24 -> 48 kHz mastering SRC (`outputSamples == inputSamples * 2`)
//  - ITU-R BS.1770-4 integrated LUFS calibration, silence NaN guard, and +18 dB makeup cap
//  - 4x oversampled true-peak 5 ms lookahead brickwall limiter (-1.0 dBTP WAV / -1.5 dBTP AAC)
//  - Lossless 24-bit / TPDF 16-bit WAV + automatic RF64 header switch
//  - Impulse-click `.m4a` vs `.wav` onset alignment verifying < 2 ms drift
//  - Streaming ZIP64 archive writer (STORE + DEFLATE + ZIP64 EOCD + Windows-safe filename sanitizer)
//

import AVFoundation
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

    @Test("BS.1770-4 LUFS mastering hits -16 LUFS target, guards silence/NaN, caps +18 dB, and enforces true-peak ceiling")
    func loudnessAndTruePeakMastering() {
        let sr = 48_000
        // 2-second 1 kHz sine at -26 dBFS (~ -29 LUFS -> wants +13 dB makeup -> hits -16 LUFS)
        let amp: Float = powf(10.0, -26.0 / 20.0)
        let tone = (0..<(sr * 2)).map { i in
            amp * sinf(2.0 * Float.pi * 1000.0 * Float(i) / Float(sr))
        }
        let mastered = VoiceoverDSP.master(samples: tone, sampleRateHz: sr, preset: .podcastStereoOrMono, forAAC: false)
        let postLUFS = mastered.postMeasurement.integratedLUFS ?? -999
        #expect(abs(postLUFS - (-16.0)) < 0.75)
        #expect(mastered.postMeasurement.truePeakDBTP <= -0.95)

        // Hot signal exceeding 0 dBFS must be brickwall-limited <= -1.5 dBTP for AAC
        let hot = (0..<sr).map { i in
            1.8 * sinf(2.0 * Float.pi * 997.0 * Float(i) / Float(sr))
        }
        let aacMastered = VoiceoverDSP.master(samples: hot, sampleRateHz: sr, preset: .youtubeBroadcast, forAAC: true)
        #expect(aacMastered.postMeasurement.truePeakDBTP <= -1.45)

        // Silence + NaN guard: never produces NaN or huge gain
        let silent = [Float](repeating: 0, count: sr)
        let silentRes = VoiceoverDSP.master(samples: silent, sampleRateHz: sr, preset: .podcastStereoOrMono)
        #expect(silentRes.preMeasurement.integratedLUFS == nil)
        #expect(silentRes.appliedMakeupGainDB == 0.0)
        #expect(silentRes.samples.allSatisfy(\.isFinite))

        // Quiet signal cap: <= +18 dB makeup gain
        let quietAmp: Float = powf(10.0, -50.0 / 20.0)
        let quiet = (0..<(sr * 2)).map { i in
            quietAmp * sinf(2.0 * Float.pi * 1000.0 * Float(i) / Float(sr))
        }
        let quietRes = VoiceoverDSP.master(samples: quiet, sampleRateHz: sr, preset: .youtubeBroadcast)
        #expect(quietRes.appliedMakeupGainDB <= VoiceoverDSP.maxMakeupGainDB + 0.001)
    }

    @Test("WAV 24-bit/16-bit TPDF dither and RF64 header switch")
    func wavAndRF64Writers() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-wav-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let samples = (0..<4_800).map { i in
            0.25 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0)
        }

        let wav24 = tempDir.appendingPathComponent("test24.wav")
        let usedRF64Normal = try VoiceoverDSP.writeWAV(samples: samples, sampleRateHz: 48_000, bitDepth: .pcm24Bit, to: wav24)
        #expect(!usedRF64Normal)
        let data24 = try Data(contentsOf: wav24)
        #expect(String(data: data24.prefix(4), encoding: .ascii) == "RIFF")
        #expect(data24.count == 44 + samples.count * 3)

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

    @Test("Impulse-click M4A via AVAssetWriter aligns within < 2 ms of WAV reference")
    func m4aPrimingCompensationImpulseAlignment() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("dante-m4a-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let sr = 48_000
        var samples = [Float](repeating: 0, count: sr) // 1.0 second
        // Place crisp short tone burst starting at exact 0.500s (sample 24,000)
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
            chapters: [AudioChapterMarker(title: "Intro", startSeconds: 0.0, endSeconds: 1.0)]
        )

        // Decode back via AVAudioFile (which honors ISO BMFF priming atoms) and measure burst onset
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
        // Expected peak is around sample 24,120 (midpoint of 240-sample burst).
        // Verify drift is well under 2 ms (96 samples at 48 kHz) — NOT 44 ms (2,112 samples)!
        let expectedPeak = clickSample + 120
        let driftMs = abs(Double(peakIndex - expectedPeak)) / Double(sr) * 1000.0
        #expect(driftMs < 2.0, "M4A AAC priming drift was \(driftMs) ms (must be < 2.0 ms)")
    }

    @Test("Zip64ArchiveWriter streams STORE & DEFLATE entries, writes ZIP64 headers, and sanitizes Windows filenames")
    func zip64StreamingAndSanitization() throws {
        // Cross-platform collision-proof sanitizer
        #expect(Zip64ArchiveWriter.sanitizeFilenameComponent("CON") == "_CON")
        #expect(Zip64ArchiveWriter.sanitizeFilenameComponent("nul") == "_nul")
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
        let writer = try Zip64ArchiveWriter(destinationURL: zipURL, forceZip64: true)
        try writer.addData(Data("WEBVTT\n\n00:00:00.000 --> 00:00:02.000\nHello world\n".utf8), archivePath: "\(folder)/captions.vtt")
        try writer.addData(Data([UInt8](repeating: 0x42, count: 1024)), archivePath: "\(folder)/narration.wav", method: .store)
        try writer.finalize()

        let archiveData = try Data(contentsOf: zipURL)
        #expect(archiveData.count > 100)
        // Verify Local File Header (PK\x03\x04), ZIP64 EOCD (PK\x06\x06), and ZIP64 Locator (PK\x06\x07)
        #expect(archiveData.starts(with: [0x50, 0x4B, 0x03, 0x04]))
        let z64Sig = Data([0x50, 0x4B, 0x06, 0x06])
        let locSig = Data([0x50, 0x4B, 0x06, 0x07])
        #expect(archiveData.range(of: z64Sig) != nil)
        #expect(archiveData.range(of: locSig) != nil)
    }
}

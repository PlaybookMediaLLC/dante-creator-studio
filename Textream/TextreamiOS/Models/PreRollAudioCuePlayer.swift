//
//  PreRollAudioCuePlayer.swift
//  Dante for Creators (iOS)
//
//  Plays gentle synthesized studio pre-roll countdown cues via AudioServices
//  (never touching AVAudioSession, so AVCaptureSession and Speech capture are
//  undisturbed) alongside subtle prepared haptic ticks.
//

import AudioToolbox
import Foundation
import UIKit

@MainActor
final class PreRollAudioCuePlayer {
    private let beatHaptic = UIImpactFeedbackGenerator(style: .light)
    private let goHaptic = UIImpactFeedbackGenerator(style: .medium)

    nonisolated(unsafe) private var beatSoundID: SystemSoundID = 0
    nonisolated(unsafe) private var finalBeatSoundID: SystemSoundID = 0
    nonisolated(unsafe) private var tempDirectoryURL: URL?

    private static var isSuppressedEnvironment: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    deinit {
        if beatSoundID != 0 {
            AudioServicesDisposeSystemSoundID(beatSoundID)
        }
        if finalBeatSoundID != 0 {
            AudioServicesDisposeSystemSoundID(finalBeatSoundID)
        }
        if let tempDirectoryURL {
            try? FileManager.default.removeItem(at: tempDirectoryURL)
        }
    }

    func prepareHaptics(audioEnabled: Bool = false) {
        guard !Self.isSuppressedEnvironment else { return }
        beatHaptic.prepare()
        goHaptic.prepare()
        if audioEnabled {
            ensureSoundIDsLoaded()
        }
    }

    func playBeat(remaining: Int, audioEnabled: Bool) {
        guard !Self.isSuppressedEnvironment else { return }
        beatHaptic.impactOccurred()
        beatHaptic.prepare()

        guard audioEnabled else { return }
        ensureSoundIDsLoaded()
        let soundID = remaining <= 1 ? finalBeatSoundID : beatSoundID
        if soundID != 0 {
            AudioServicesPlaySystemSound(soundID)
        }
    }

    /// Silent tactile "GO" confirmation fired at t=0 so no sound can bleed into
    /// the start of an active video recording.
    func playGoHaptic() {
        guard !Self.isSuppressedEnvironment else { return }
        goHaptic.impactOccurred()
    }

    private func ensureSoundIDsLoaded() {
        guard beatSoundID == 0 || finalBeatSoundID == 0 else { return }

        let fileManager = FileManager.default
        let directory: URL
        if let existing = tempDirectoryURL {
            directory = existing
        } else {
            let created = fileManager.temporaryDirectory
                .appendingPathComponent("dante-preroll-\(UUID().uuidString)", isDirectory: true)
            do {
                try fileManager.createDirectory(
                    at: created,
                    withIntermediateDirectories: true,
                    attributes: [.posixPermissions: 0o700]
                )
                tempDirectoryURL = created
                directory = created
            } catch {
                return
            }
        }

        if beatSoundID == 0 {
            let beatURL = directory.appendingPathComponent("beat.wav")
            let wav = PreRollAudioCueSynthesizer.makeCueWAV(
                frequencyHz: PreRollAudioCueSynthesizer.standardBeatFrequencyHz,
                amplitude: 0.16
            )
            if (try? wav.write(to: beatURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                var soundID: SystemSoundID = 0
                if AudioServicesCreateSystemSoundID(beatURL as CFURL, &soundID) == kAudioServicesNoError {
                    beatSoundID = soundID
                }
            }
        }

        if finalBeatSoundID == 0 {
            let finalURL = directory.appendingPathComponent("final_beat.wav")
            let wav = PreRollAudioCueSynthesizer.makeCueWAV(
                frequencyHz: PreRollAudioCueSynthesizer.finalBeatFrequencyHz,
                amplitude: 0.16
            )
            if (try? wav.write(to: finalURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])) != nil {
                var soundID: SystemSoundID = 0
                if AudioServicesCreateSystemSoundID(finalURL as CFURL, &soundID) == kAudioServicesNoError {
                    finalBeatSoundID = soundID
                }
            }
        }
    }
}

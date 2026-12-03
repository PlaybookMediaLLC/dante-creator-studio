import AVFoundation
import Foundation
@preconcurrency import Photos
@preconcurrency import Speech
import SwiftUI
import UIKit

private enum IOSOnboardingPermissionState: Equatable {
    case authorized
    case notDetermined
    case denied

    var badgeLabel: String {
        switch self {
        case .authorized:    return "Allowed"
        case .notDetermined: return "Not Set"
        case .denied:        return "Denied"
        }
    }
}

struct CreatorOnboardingSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Bindable var model: AppModel
    @State private var step = 0
    @State private var selectedPresetID: CreatorPresetID = .shortsReels
    @State private var cameraStatus: IOSOnboardingPermissionState = .notDetermined
    @State private var micStatus: IOSOnboardingPermissionState = .notDetermined
    @State private var speechStatus: IOSOnboardingPermissionState = .notDetermined
    @State private var photosStatus: IOSOnboardingPermissionState = .notDetermined
    @State private var preferClassicFallback = false
    @State private var tryItActive = false
    @State private var tryItCompleted = false
    @State private var tryItWordIndex = 0
    @State private var tryItTask: Task<Void, Never>?

    private static let tryItWords: [String] = [
        "Welcome", "to", "Dante.", "Speak", "at", "your", "natural", "pace,",
        "pause", "whenever", "you", "want,", "and", "stay", "right", "on", "script."
    ]

    private var palette: DantePalette {
        DantePalette(colorScheme: colorScheme)
    }

    private var canUseVoiceTryIt: Bool {
        !preferClassicFallback && micStatus == .authorized && speechStatus == .authorized
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                stepProgressHeader

                ScrollView {
                    switch step {
                    case 0:
                        welcomeContent
                    case 1:
                        permissionsContent
                    default:
                        tryItContent
                    }
                }
                .scrollIndicators(.hidden)

                footerBar
            }
            .background(palette.canvasBackground.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    if step > 0 {
                        Button("Back") {
                            stopTryIt()
                            withAnimation(.snappy) { step = max(0, step - 1) }
                        }
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip") {
                        stopTryIt()
                        model.markOnboardingCompleted()
                        dismiss()
                    }
                    .foregroundStyle(palette.textSecondary)
                }
            }
        }
        .preferredColorScheme(model.appAppearance.colorScheme)
        .onAppear {
            refreshPermissionStates()
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active {
                refreshPermissionStates()
            }
        }
        .onDisappear {
            stopTryIt()
        }
    }

    private var stepProgressHeader: some View {
        HStack(spacing: 6) {
            ForEach(0..<3, id: \.self) { index in
                Capsule()
                    .fill(index <= step ? palette.accent : palette.borderSubtle)
                    .frame(height: 4)
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 8)
        .padding(.bottom, 4)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Onboarding step \(step + 1) of 3")
    }

    private var footerBar: some View {
        VStack(spacing: 10) {
            if step < 2 {
                Button {
                    withAnimation(.snappy) { step += 1 }
                } label: {
                    Text(step == 0 ? "Continue" : "Next: Try It")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.glassProminent)
                .tint(palette.accent)
                .accessibilityIdentifier("iosOnboardingContinueButton")
            } else {
                Button {
                    completeOnboarding()
                } label: {
                    Text(tryItCompleted ? "Start Creating" : "Finish Setup")
                        .font(.headline)
                        .frame(maxWidth: .infinity, minHeight: 48)
                }
                .buttonStyle(.glassProminent)
                .tint(palette.accent)
                .accessibilityIdentifier("iosOnboardingFinishButton")
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(palette.surface)
        .overlay(alignment: .top) {
            Rectangle().fill(palette.borderSubtle).frame(height: 1)
        }
    }

    private var welcomeContent: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(spacing: 10) {
                Image("DanteLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 68, height: 68)
                    .accessibilityHidden(true)

                Text(DanteAppLinks.appName)
                    .font(.title2.bold())
                    .foregroundStyle(palette.textPrimary)

                Text("Smart voice-following teleprompter built for creators on iPhone, iPad, and Mac.")
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
                    .multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.top, 8)

            VStack(alignment: .leading, spacing: 8) {
                Label("Smart Follow Recovery", systemImage: "waveform.path.ecg")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                Text("Pause naturally, ad-lib a thought, skip ahead, or re-read a sentence—Dante realigns automatically without losing your place.")
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            VStack(alignment: .leading, spacing: 10) {
                Text("CHOOSE YOUR FORMAT PRESET")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(palette.textTertiary)

                ForEach(CreatorPreset.all) { preset in
                    let isSelected = selectedPresetID == preset.id
                    Button {
                        withAnimation(.snappy) { selectedPresetID = preset.id }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: preset.systemImage)
                                .font(.title3)
                                .foregroundStyle(isSelected ? palette.accentText : palette.textSecondary)
                                .frame(width: 30)

                            VStack(alignment: .leading, spacing: 2) {
                                HStack {
                                    Text(preset.name)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(palette.textPrimary)
                                    Spacer()
                                    Text(preset.badgeLabel(forBaseline: model.calibratedBaselineWPM))
                                        .font(.caption2.monospacedDigit())
                                        .foregroundStyle(palette.textTertiary)
                                }
                                Text(preset.tagline)
                                    .font(.caption)
                                    .foregroundStyle(palette.textSecondary)
                                    .multilineTextAlignment(.leading)
                            }

                            if isSelected {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(palette.accentText)
                            }
                        }
                        .padding(14)
                        .background(
                            isSelected ? palette.accentSubtle : palette.surface,
                            in: RoundedRectangle(cornerRadius: 12, style: .continuous)
                        )
                        .overlay {
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .strokeBorder(isSelected ? palette.accent.opacity(0.6) : palette.borderSubtle, lineWidth: 1)
                        }
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(20)
    }

    private var permissionsContent: some View {
        VStack(alignment: .leading, spacing: 16) {
            VStack(alignment: .leading, spacing: 6) {
                Text("Permissions & Voice Setup")
                    .font(.title2.bold())
                    .foregroundStyle(palette.textPrimary)
                Text("Grant access now for Smart Follow and camera recording, or switch to Classic Auto-Scroll with zero microphone access.")
                    .font(.subheadline)
                    .foregroundStyle(palette.textSecondary)
            }
            .padding(.top, 8)

            interactivePermissionRow(
                icon: "mic.fill",
                title: "Microphone",
                detail: "Used for Smart Follow voice pacing and video recording audio.",
                status: micStatus,
                actionTitle: micStatus == .denied ? "Open Settings" : "Allow",
                action: { requestOrOpenMicrophone() }
            )

            interactivePermissionRow(
                icon: "text.bubble.fill",
                title: "Apple Speech Recognition",
                detail: "Tracks each spoken word on-device in Smart Follow mode.",
                status: speechStatus,
                actionTitle: speechStatus == .denied ? "Open Settings" : "Allow",
                action: { requestOrOpenSpeech() }
            )

            interactivePermissionRow(
                icon: "camera.fill",
                title: "Camera",
                detail: "Used in Film mode when recording directly from iPhone or iPad. Your script never appears in saved video.",
                status: cameraStatus,
                actionTitle: cameraStatus == .denied ? "Open Settings" : "Allow",
                action: { requestOrOpenCamera() }
            )

            interactivePermissionRow(
                icon: "photo.on.rectangle.angled",
                title: "Photos Library",
                detail: "Add-only access saves takes directly to Photos without reading your existing library.",
                status: photosStatus,
                actionTitle: photosStatus == .denied ? "Open Settings" : "Allow",
                action: { requestOrOpenPhotos() }
            )

            Button {
                preferClassicFallback = true
                model.followMode = .classic
                withAnimation(.snappy) { step = 2 }
            } label: {
                Label("Use Classic Auto-Scroll (No Mic Needed)", systemImage: "play.circle")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(palette.textPrimary)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(palette.borderSubtle, lineWidth: 1)
                    )
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("iosOnboardingClassicFallbackButton")
        }
        .padding(20)
    }

    private var tryItContent: some View {
        VStack(alignment: .leading, spacing: 18) {
            VStack(alignment: .leading, spacing: 6) {
                Text("10-Second Prompter Preview")
                    .font(.title2.bold())
                    .foregroundStyle(palette.textPrimary)
                Text(
                    canUseVoiceTryIt
                        ? "See how Dante paces your script in real time. Tap Start Preview to follow along."
                        : "Classic Auto-Scroll glides at your chosen pace with zero microphone access required."
                )
                .font(.subheadline)
                .foregroundStyle(palette.textSecondary)
            }
            .padding(.top, 8)

            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Label(
                        canUseVoiceTryIt ? "Smart Follow Ready" : "Classic Auto-Scroll",
                        systemImage: canUseVoiceTryIt ? "waveform" : "play.circle.fill"
                    )
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(palette.accentText)
                    Spacer()
                    if tryItCompleted {
                        Label("Ready", systemImage: "checkmark.circle.fill")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(palette.statusSuccess)
                    }
                }

                tryItTextView
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.92), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                HStack(spacing: 10) {
                    Button {
                        if tryItActive {
                            stopTryIt()
                        } else {
                            startTryItPreview()
                        }
                    } label: {
                        Label(
                            tryItActive ? "Stop Preview" : (tryItCompleted ? "Replay Preview" : "Start 10s Preview"),
                            systemImage: tryItActive ? "stop.fill" : "play.fill"
                        )
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity, minHeight: 44)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(palette.accent)
                    .accessibilityIdentifier("iosOnboardingTryItButton")
                }
            }
            .padding(14)
            .background(palette.surface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(palette.borderSubtle, lineWidth: 1)
            )

            Text("Tip: You can calibrate your exact WPM anytime from the Rehearse tab.")
                .font(.caption)
                .foregroundStyle(palette.textTertiary)
        }
        .padding(20)
    }

    private var tryItTextView: some View {
        let words = Self.tryItWords
        let darkAccent = DantePalette(colorScheme: .dark).accentText
        var attributed = AttributedString()
        for (index, word) in words.enumerated() {
            var part = AttributedString(index == 0 ? word : " \(word)")
            if index < tryItWordIndex {
                part.foregroundColor = .white.opacity(0.45)
            } else if index == tryItWordIndex && tryItActive {
                part.foregroundColor = Color(darkAccent)
            } else {
                part.foregroundColor = .white
            }
            attributed.append(part)
        }
        return Text(attributed)
            .font(.title3.weight(.semibold))
            .lineSpacing(6)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func interactivePermissionRow(
        icon: String,
        title: String,
        detail: String,
        status: IOSOnboardingPermissionState,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(status == .authorized ? palette.statusSuccess : palette.accentText)
                .frame(width: 38, height: 38)
                .background(
                    (status == .authorized ? palette.statusSuccess : palette.accent).opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 10, style: .continuous)
                )

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(palette.textPrimary)
                    Text(status.badgeLabel)
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(status == .authorized ? palette.statusSuccess : (status == .denied ? palette.statusWarningText : palette.textTertiary))
                }
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(palette.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 4)

            if status != .authorized {
                Button(actionTitle, action: action)
                    .font(.caption.weight(.semibold))
                    .buttonStyle(.bordered)
                    .frame(minWidth: 44, minHeight: 44)
            } else {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(palette.statusSuccess)
                    .accessibilityLabel("\(title) allowed")
            }
        }
        .padding(14)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(palette.surface, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(palette.borderSubtle, lineWidth: 1)
        )
    }

    private func refreshPermissionStates() {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized: cameraStatus = .authorized
        case .notDetermined: cameraStatus = .notDetermined
        case .denied, .restricted: cameraStatus = .denied
        @unknown default: cameraStatus = .denied
        }

        switch AVAudioApplication.shared.recordPermission {
        case .granted: micStatus = .authorized
        case .undetermined: micStatus = .notDetermined
        case .denied: micStatus = .denied
        @unknown default: micStatus = .denied
        }

        switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: speechStatus = .authorized
        case .notDetermined: speechStatus = .notDetermined
        case .denied, .restricted: speechStatus = .denied
        @unknown default: speechStatus = .denied
        }

        switch PHPhotoLibrary.authorizationStatus(for: .addOnly) {
        case .authorized, .limited: photosStatus = .authorized
        case .notDetermined: photosStatus = .notDetermined
        case .denied, .restricted: photosStatus = .denied
        @unknown default: photosStatus = .denied
        }
    }

    private func requestOrOpenMicrophone() {
        if micStatus == .denied {
            openAppSettings()
            return
        }
        Task {
            _ = await AVAudioApplication.requestRecordPermission()
            refreshPermissionStates()
        }
    }

    private func requestOrOpenSpeech() {
        if speechStatus == .denied {
            openAppSettings()
            return
        }
        Task {
            _ = await Self.requestSpeechAuthorization()
            refreshPermissionStates()
        }
    }

    private func requestOrOpenCamera() {
        if cameraStatus == .denied {
            openAppSettings()
            return
        }
        Task {
            _ = await AVCaptureDevice.requestAccess(for: .video)
            refreshPermissionStates()
        }
    }

    private func requestOrOpenPhotos() {
        if photosStatus == .denied {
            openAppSettings()
            return
        }
        Task {
            _ = await Self.requestPhotosAddOnlyAuthorization()
            refreshPermissionStates()
        }
    }

    nonisolated private static func requestSpeechAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }

    nonisolated private static func requestPhotosAddOnlyAuthorization() async -> PHAuthorizationStatus {
        await withCheckedContinuation { continuation in
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                continuation.resume(returning: status)
            }
        }
    }

    private func openAppSettings() {
        if let url = URL(string: UIApplication.openSettingsURLString) {
            UIApplication.shared.open(url)
        }
    }

    private func startTryItPreview() {
        stopTryIt()
        tryItWordIndex = 0
        tryItActive = true
        tryItCompleted = false
        let wordsCount = Self.tryItWords.count
        tryItTask = Task { @MainActor in
            for idx in 0..<wordsCount {
                guard !Task.isCancelled else { return }
                tryItWordIndex = idx
                try? await Task.sleep(for: .milliseconds(420))
            }
            guard !Task.isCancelled else { return }
            tryItWordIndex = wordsCount
            tryItActive = false
            tryItCompleted = true
        }
    }

    private func stopTryIt() {
        tryItTask?.cancel()
        tryItTask = nil
        tryItActive = false
    }

    private func completeOnboarding() {
        stopTryIt()
        model.apply(preset: CreatorPreset.preset(for: selectedPresetID))
        if preferClassicFallback || (micStatus == .denied || speechStatus == .denied) {
            model.followMode = .classic
        }
        model.markOnboardingCompleted()
        dismiss()
    }
}

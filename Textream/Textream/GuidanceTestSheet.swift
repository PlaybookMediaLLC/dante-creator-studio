import SwiftUI

struct GuidanceTestSheet: View {
    let engine: SpeechEngine

    @Environment(\.dismiss) private var dismiss
    @State private var dictation = DictationManager()
    @State private var transcript = ""
    @State private var didStart = false
    @State private var isDismissingAfterFinalization = false

    private var isActive: Bool {
        dictation.isStarting || dictation.isRecording
    }

    private var statusTitle: String {
        if dictation.error != nil { return "Couldn't Listen" }
        if dictation.isFinalizing { return "Finishing…" }
        if dictation.isStarting {
            return engine == .local ? "Loading the Model…" : "Getting Ready…"
        }
        if dictation.isRecording { return "Say Something" }
        return "Listening Stopped"
    }

    private var statusMessage: String {
        if let error = dictation.error { return error }
        if dictation.isFinalizing {
            return "Writing the last words from the recording."
        }
        if dictation.isRecording {
            return "Speak naturally—Smart Follow keeps up with ad-libs, skips, and re-reads. Dante will transcribe below."
        }
        if dictation.isStarting {
            return engine == .local
                ? "The first start can take a moment while the model loads."
                : "Starting Apple Speech and the selected microphone."
        }
        return "Start listening to try the guidance engine again."
    }

    var body: some View {
        VStack(spacing: 0) {
            VStack(spacing: 16) {
                ZStack {
                    Circle()
                        .fill(Color.accentColor.opacity(0.12))
                        .frame(width: 52, height: 52)

                    Image(systemName: dictation.isRecording ? "mic.fill" : "mic")
                        .font(.system(size: 22, weight: .medium))
                        .foregroundStyle(dictation.error == nil ? Color.accentColor : Color.red)
                }

                VStack(spacing: 5) {
                    Text(statusTitle)
                        .font(.title3.weight(.semibold))

                    Text(statusMessage)
                        .font(.callout)
                        .foregroundStyle(dictation.error == nil ? .secondary : Color.red)
                        .multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)

                    if dictation.permissionSettingsURL != nil {
                        Button("Open System Settings") {
                            dictation.openPermissionSettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .padding(.top, 4)
                    }
                }

                AudioWaveformView(
                    levels: dictation.audioLevels,
                    color: dictation.isRecording ? .accentColor : .secondary
                )
                .frame(height: 34)
                .opacity(dictation.error == nil ? 1 : 0.45)

                GroupBox("Transcription") {
                    ScrollViewReader { proxy in
                        ScrollView {
                            Text(transcript.isEmpty ? "Your words will appear here." : transcript)
                                .font(.body)
                                .foregroundStyle(transcript.isEmpty ? .tertiary : .primary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .topLeading)
                                .padding(.vertical, 4)

                            Color.clear
                                .frame(height: 1)
                                .id("transcript-end")
                        }
                        .onChange(of: transcript) { _, _ in
                            proxy.scrollTo("transcript-end", anchor: .bottom)
                        }
                    }
                    .frame(height: 88)
                }
            }
            .padding(24)
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            HStack {
                Label(
                    engine.label,
                    systemImage: engine == .local ? "cpu" : "apple.logo"
                )
                .font(.callout)
                .foregroundStyle(.secondary)

                Spacer()

                Button(
                    dictation.isFinalizing
                        ? "Finishing…"
                        : (isActive ? "Stop Listening" : "Listen Again")
                ) {
                    if dictation.isFinalizing {
                        return
                    } else if isActive {
                        stopListening()
                    } else {
                        startListening(resetTranscript: true)
                    }
                }
                .disabled(dictation.isFinalizing)

                Button("Done") {
                    stopAndDismiss()
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(dictation.isFinalizing || isDismissingAfterFinalization)
            }
            .padding(12)
        }
        .frame(width: 480, height: 390)
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            guard !didStart else { return }
            didStart = true
            startListening(resetTranscript: true)
        }
        .onDisappear {
            tearDown()
        }
    }

    private func startListening(resetTranscript: Bool) {
        dictation.stop()
        if resetTranscript { transcript = "" }
        dictation.onTextUpdate = { transcript = $0 }
        dictation.start(engine: engine)
    }

    private func stopListening() {
        dictation.stopAndFinalize {}
    }

    private func stopAndDismiss() {
        guard !isDismissingAfterFinalization else { return }
        isDismissingAfterFinalization = true
        dictation.stopAndFinalize { dismiss() }
    }

    private func tearDown() {
        dictation.stop()
        dictation.onTextUpdate = nil
    }
}

@preconcurrency import AVFoundation
import CoreAudio
import CoreMedia
import DanteSynthesisKit
import Foundation
import Observation
import Speech

nonisolated struct AudioFormatFingerprint: Equatable, Sendable {
    let sampleRate: Double
    let channels: UInt32
    let formatFlags: UInt32
    let bitsPerChannel: UInt32

    static func from(sampleBuffer: CMSampleBuffer) -> AudioFormatFingerprint? {
        guard let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let asbd = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription)?.pointee else {
            return nil
        }
        return AudioFormatFingerprint(
            sampleRate: asbd.mSampleRate,
            channels: asbd.mChannelsPerFrame,
            formatFlags: asbd.mFormatFlags,
            bitsPerChannel: asbd.mBitsPerChannel
        )
    }

    static func from(audioFormat: AVAudioFormat) -> AudioFormatFingerprint {
        let asbd = audioFormat.streamDescription.pointee
        return AudioFormatFingerprint(
            sampleRate: asbd.mSampleRate,
            channels: asbd.mChannelsPerFrame,
            formatFlags: asbd.mFormatFlags,
            bitsPerChannel: asbd.mBitsPerChannel
        )
    }

    static func requiresRestart(
        current: AudioFormatFingerprint?,
        incoming: AudioFormatFingerprint?
    ) -> Bool {
        guard let current, let incoming else { return false }
        return current != incoming
    }
}

@Observable
@MainActor
final class SpeechFollower {
    private(set) var recognizedCharacterCount = 0
    private(set) var isListening = false
    private(set) var isStarting = false
    private(set) var isSpeaking = false
    private(set) var audioLevels: [CGFloat] = Array(repeating: 0, count: 30)
    private(set) var lastSpokenText = ""
    private(set) var errorMessage: String?
    private(set) var lastMatchEvent: PromptMatchEvent = .unchanged
    private(set) var retakeCount = 0
    private(set) var retakeBannerRevision = 0

    @ObservationIgnored private var source = PromptScript("")
    @ObservationIgnored private var matcher = PromptMatcher(source: PromptScript(""), smartRetakeEnabled: true)
    @ObservationIgnored private(set) var smartRetakeEnabled = true
    @ObservationIgnored private(set) var activeSpeechAliases: [String: [String]] = [:]
    @ObservationIgnored private(set) var activeContextualTerms: [String] = []
    @ObservationIgnored private var mode: FollowMode = .classic
    @ObservationIgnored private var localeIdentifier = "en-US"
    @ObservationIgnored private var fallbackLocaleIdentifier: String?
    @ObservationIgnored private(set) var activeLocaleIdentifier = "en-US"
    @ObservationIgnored private var recognizer: SFSpeechRecognizer?
    @ObservationIgnored private var recognitionTask: SFSpeechRecognitionTask?
    @ObservationIgnored private var voiceActivityDetector = VoiceActivityDetector()
    @ObservationIgnored private var restartTimer: Timer?
    @ObservationIgnored private var restartPolicy = RecognitionRestartPolicy()
    @ObservationIgnored private var pendingRestart: DispatchWorkItem?
    @ObservationIgnored private var retryCount = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var shouldFollow = false
    @ObservationIgnored private var spokenAnchorPrefix = ""
    @ObservationIgnored private var lastJumpAt = Date.distantPast
    @ObservationIgnored private var liveASRLease: SpeechResourceLease?
    @ObservationIgnored private let audioRoutingCoordinator: AudioRoutingCoordinator
    @ObservationIgnored nonisolated private let inputGate: AudioInputGate
    @ObservationIgnored private let resourceArbiter: SpeechResourceArbiter

    @ObservationIgnored nonisolated private let requestLock = NSLock()
    @ObservationIgnored nonisolated(unsafe) private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    @ObservationIgnored nonisolated(unsafe) private var activeFormatFingerprint: AudioFormatFingerprint?

    init(audioRoutingCoordinator: AudioRoutingCoordinator = .shared) {
        self.audioRoutingCoordinator = audioRoutingCoordinator
        self.inputGate = audioRoutingCoordinator.inputGate
        self.resourceArbiter = audioRoutingCoordinator.resourceArbiter
    }

    var hasActiveLiveASRLease: Bool {
        liveASRLease != nil
    }

    static func makeIsolatedForTesting() -> (follower: SpeechFollower, coordinator: AudioRoutingCoordinator) {
        let coordinator = AudioRoutingCoordinator(
            inputGate: AudioInputGate(),
            resourceArbiter: SpeechResourceArbiter()
        )
        return (SpeechFollower(audioRoutingCoordinator: coordinator), coordinator)
    }

    /// Resolves an Apple `SFSpeechRecognizer` for `localeIdentifier`, trying direct O(1) initialization
    /// first, then closest supported same-language locale (preserving script/region), and finally
    /// optional `fallbackGlobalLocale` (mirroring macOS parity for synced Whisper-only locales `#43`).
    internal static func makeSpeechRecognizer(
        for localeIdentifier: String,
        fallbackGlobalLocale: String? = nil,
        supportedLocalesProvider: () -> [Locale] = {
            SFSpeechRecognizer.supportedLocales().sorted { $0.identifier < $1.identifier }
        }
    ) -> (recognizer: SFSpeechRecognizer, resolvedLocale: String)? {
        let normalized = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier) ?? localeIdentifier
        if let direct = SFSpeechRecognizer(locale: Locale(identifier: normalized)) {
            return (direct, direct.locale.identifier)
        }
        let supported = supportedLocalesProvider()
        let targetLanguage = Locale.Language(identifier: normalized)
        let preferredRegion = Locale(identifier: normalized).region ?? Locale.current.region
        if let closest = SpeechLocaleSupport.closestSupportedLocale(
            for: targetLanguage,
            preferredRegion: preferredRegion,
            supportedLocales: supported
        ),
        let resolved = SFSpeechRecognizer(locale: closest) {
            return (resolved, resolved.locale.identifier)
        }
        if let fallbackGlobalLocale {
            let normalizedFallback = ScriptLanguageVariants.normalizeLocaleIdentifier(fallbackGlobalLocale) ?? fallbackGlobalLocale
            if normalizedFallback.caseInsensitiveCompare(normalized) != .orderedSame {
                if let fallbackDirect = SFSpeechRecognizer(locale: Locale(identifier: normalizedFallback)) {
                    return (fallbackDirect, fallbackDirect.locale.identifier)
                }
                let fallbackLanguage = Locale.Language(identifier: normalizedFallback)
                let fallbackRegion = Locale(identifier: normalizedFallback).region ?? Locale.current.region
                if let fallbackClosest = SpeechLocaleSupport.closestSupportedLocale(
                    for: fallbackLanguage,
                    preferredRegion: fallbackRegion,
                    supportedLocales: supported
                ),
                let fallbackResolved = SFSpeechRecognizer(locale: fallbackClosest) {
                    return (fallbackResolved, fallbackResolved.locale.identifier)
                }
            }
        }
        return nil
    }

    func prepare(
        source: PromptScript,
        mode: FollowMode,
        localeIdentifier: String,
        fallbackGlobalLocale: String? = nil,
        smartRetakeEnabled: Bool = true,
        speechAliases: [String: [String]] = [:],
        contextualTerms: [String] = []
    ) async -> Bool {
        stop(resetProgress: true)
        self.recognizer = nil
        self.source = source
        self.smartRetakeEnabled = smartRetakeEnabled
        self.activeSpeechAliases = speechAliases
        self.activeContextualTerms = contextualTerms
        self.matcher = PromptMatcher(
            source: source,
            smartRetakeEnabled: smartRetakeEnabled,
            speechAliases: speechAliases
        )
        self.mode = mode
        let normalizedLocale = ScriptLanguageVariants.normalizeLocaleIdentifier(localeIdentifier) ?? localeIdentifier
        self.localeIdentifier = normalizedLocale
        self.fallbackLocaleIdentifier = fallbackGlobalLocale
        self.activeLocaleIdentifier = normalizedLocale
        recognizedCharacterCount = matcher.recognizedCharacterCount
        lastMatchEvent = .unchanged
        retakeCount = 0
        errorMessage = nil

        guard mode == .wordTracking else { return true }
        let authorization = await Self.requestAuthorization()
        guard authorization == .authorized else {
            errorMessage = "Speech Recognition access is required for Word Tracking."
            return false
        }
        guard let resolved = Self.makeSpeechRecognizer(
            for: normalizedLocale,
            fallbackGlobalLocale: fallbackGlobalLocale
        ) else {
            errorMessage = "Speech recognition is not supported for the selected language."
            return false
        }
        self.recognizer = resolved.recognizer
        self.activeLocaleIdentifier = resolved.resolvedLocale
        return true
    }

    func updateSource(
        _ newSource: PromptScript,
        preservingCharacterCount preserved: Int,
        smartRetakeEnabled: Bool? = nil,
        speechAliases: [String: [String]]? = nil,
        contextualTerms: [String]? = nil
    ) {
        let wasFollowing = shouldFollow
        cleanupRecognition()
        self.source = newSource
        if let smartRetakeEnabled {
            self.smartRetakeEnabled = smartRetakeEnabled
        }
        if let speechAliases {
            self.activeSpeechAliases = speechAliases
        }
        if let contextualTerms {
            self.activeContextualTerms = contextualTerms
        }
        let clamped = max(0, min(preserved, newSource.characterCount))
        self.matcher = PromptMatcher(
            source: newSource,
            smartRetakeEnabled: self.smartRetakeEnabled,
            speechAliases: self.activeSpeechAliases
        )
        recognizedCharacterCount = matcher.jump(to: clamped)
        lastMatchEvent = .unchanged
        spokenAnchorPrefix = ""
        lastSpokenText = ""
        voiceActivityDetector.reset()
        isSpeaking = false
        lastJumpAt = Date.distantPast
        if wasFollowing && !newSource.text.isEmpty {
            switch mode {
            case .classic:
                isStarting = false
                isListening = false
            case .voiceActivated:
                if audioRoutingCoordinator.isMicCaptureAllowed {
                    acquireLiveASRLeaseIfNeeded()
                    isStarting = false
                    isListening = true
                } else {
                    isStarting = false
                    isListening = false
                    releaseLiveASRLease()
                }
            case .wordTracking:
                beginRecognition()
            }
        } else {
            isStarting = false
            isListening = false
            retryCount = 0
            if newSource.text.isEmpty {
                releaseLiveASRLease()
            }
        }
    }

    func start() {
        guard !source.text.isEmpty else { return }
        if mode != .classic, !audioRoutingCoordinator.isMicCaptureAllowed {
            cleanupRecognition()
            isStarting = false
            isListening = false
            releaseLiveASRLease()
            return
        }
        shouldFollow = true
        errorMessage = nil
        voiceActivityDetector.reset()
        isSpeaking = false
        retryCount = 0

        switch mode {
        case .classic:
            isStarting = false
            isListening = false
        case .voiceActivated:
            acquireLiveASRLeaseIfNeeded()
            isStarting = false
            isListening = true
        case .wordTracking:
            acquireLiveASRLeaseIfNeeded()
            beginRecognition()
        }
    }

    func pause() {
        shouldFollow = false
        isListening = false
        isStarting = false
        isSpeaking = false
        voiceActivityDetector.reset()
        cleanupRecognition()
        releaseLiveASRLease()
    }

    func resume(preservingOffset: Bool = false) {
        guard !source.text.isEmpty else { return }
        if mode != .classic, !audioRoutingCoordinator.isMicCaptureAllowed {
            cleanupRecognition()
            isStarting = false
            isListening = false
            releaseLiveASRLease()
            return
        }
        if preservingOffset {
            recognizedCharacterCount = matcher.jump(to: recognizedCharacterCount)
        } else {
            recognizedCharacterCount = matcher.restartFromCurrentProgress()
        }
        start()
    }

    private func acquireLiveASRLeaseIfNeeded() {
        guard liveASRLease == nil else { return }
        liveASRLease = resourceArbiter.acquireLease(
            priority: .liveASR,
            label: "ios-speech-follower"
        )
    }

    private func releaseLiveASRLease() {
        if let lease = liveASRLease {
            liveASRLease = nil
            resourceArbiter.releaseLease(lease)
        }
    }

    func clearError() {
        errorMessage = nil
    }

    func stop(resetProgress: Bool = false) {
        pause()
        if resetProgress {
            activeSpeechAliases = [:]
            activeContextualTerms = []
            matcher = PromptMatcher(source: source, smartRetakeEnabled: smartRetakeEnabled)
            recognizedCharacterCount = matcher.recognizedCharacterCount
            lastMatchEvent = .unchanged
            retakeCount = 0
            lastSpokenText = ""
            audioLevels = Array(repeating: 0, count: 30)
        }
    }

    /// Switches to a new page's `PromptScript` mid-session without tearing down audio capture.
    func updateSource(
        _ newSource: PromptScript,
        speechAliases: [String: [String]]? = nil,
        contextualTerms: [String]? = nil
    ) {
        let wasFollowing = shouldFollow
        cleanupRecognition()
        source = newSource
        if let speechAliases {
            activeSpeechAliases = speechAliases
        }
        if let contextualTerms {
            activeContextualTerms = contextualTerms
        }
        matcher = PromptMatcher(
            source: newSource,
            smartRetakeEnabled: smartRetakeEnabled,
            speechAliases: activeSpeechAliases
        )
        recognizedCharacterCount = matcher.recognizedCharacterCount
        lastMatchEvent = .unchanged
        spokenAnchorPrefix = ""
        lastSpokenText = ""
        voiceActivityDetector.reset()
        isSpeaking = false
        if wasFollowing && !newSource.text.isEmpty {
            switch mode {
            case .classic:
                isStarting = false
                isListening = false
            case .voiceActivated:
                if audioRoutingCoordinator.isMicCaptureAllowed {
                    acquireLiveASRLeaseIfNeeded()
                    isStarting = false
                    isListening = true
                } else {
                    isStarting = false
                    isListening = false
                    releaseLiveASRLease()
                }
            case .wordTracking:
                beginRecognition()
            }
        } else {
            isStarting = false
            isListening = false
            retryCount = 0
            if newSource.text.isEmpty {
                releaseLiveASRLease()
            }
        }
    }

    func jump(to characterOffset: Int, forceRestart: Bool = false) {
        let previous = recognizedCharacterCount
        recognizedCharacterCount = matcher.jump(to: characterOffset)
        let distance = abs(recognizedCharacterCount - previous)
        if mode == .wordTracking, shouldFollow {
            if forceRestart || distance > 500 {
                beginRecognition()
            } else {
                spokenAnchorPrefix = lastSpokenText
                lastJumpAt = Date()
            }
        }
    }

    func rewindSentence() {
        let previous = recognizedCharacterCount
        let target = matcher.rewindSentence()
        recognizedCharacterCount = target
        if target < previous {
            lastMatchEvent = .retake(from: previous, to: target)
            retakeCount += 1
            retakeBannerRevision &+= 1
        }
        if mode == .wordTracking, shouldFollow {
            spokenAnchorPrefix = lastSpokenText
            lastJumpAt = Date()
        }
    }

    func processAudioLevel(_ level: CGFloat, at timestamp: TimeInterval? = nil) {
        let now = timestamp ?? ProcessInfo.processInfo.systemUptime
        var nextLevels = audioLevels
        nextLevels.append(level)
        if nextLevels.count > 30 {
            nextLevels.removeFirst(nextLevels.count - 30)
        }
        // Publish one snapshot per coalesced sample. Mutating the observed
        // array twice caused two SwiftUI invalidations for every meter tick.
        audioLevels = nextLevels
        voiceActivityDetector.process(level: level, at: now)
        let speaking = voiceActivityDetector.isActive(at: now)
        if isSpeaking != speaking { isSpeaking = speaking }
        // Restart recognition in a pause near its ~1 min limit rather than mid-word.
        if restartTimer != nil, shouldFollow, mode == .wordTracking,
           restartPolicy.shouldRestart(level: level, at: now) {
            restartTimer?.invalidate()
            restartTimer = nil
            beginRecognition()
        }
    }

    nonisolated func consumeAudioSampleBuffer(_ sampleBuffer: CMSampleBuffer) {
        guard inputGate.isOpen else { return }
        let incomingFingerprint = AudioFormatFingerprint.from(sampleBuffer: sampleBuffer)
        var shouldRestartForFormatChange = false
        requestLock.lock()
        if let request = recognitionRequest {
            if AudioFormatFingerprint.requiresRestart(
                current: activeFormatFingerprint,
                incoming: incomingFingerprint
            ) {
                request.endAudio()
                recognitionRequest = nil
                activeFormatFingerprint = nil
                shouldRestartForFormatChange = true
            } else {
                if activeFormatFingerprint == nil {
                    activeFormatFingerprint = incomingFingerprint
                }
                request.appendAudioSampleBuffer(sampleBuffer)
            }
        }
        requestLock.unlock()

        if shouldRestartForFormatChange {
            Task { @MainActor [weak self] in
                self?.handleAudioRouteOrFormatChanged()
            }
        }
    }

    func handleAudioRouteOrFormatChanged() {
        guard shouldFollow, mode == .wordTracking, !source.text.isEmpty else { return }
        retryCount = 0
        beginRecognition()
    }

    private func beginRecognition() {
        guard shouldFollow, mode == .wordTracking else { return }
        guard !source.text.isEmpty else {
            cleanupRecognition()
            isStarting = false
            isListening = false
            releaseLiveASRLease()
            return
        }
        guard audioRoutingCoordinator.isMicCaptureAllowed else {
            cleanupRecognition()
            isStarting = false
            isListening = false
            releaseLiveASRLease()
            return
        }
        acquireLiveASRLeaseIfNeeded()
        cleanupRecognition()
        generation &+= 1
        let currentGeneration = generation
        recognizedCharacterCount = smartRetakeEnabled
            ? matcher.restartFromCurrentProgress()
            : matcher.jump(to: recognizedCharacterCount)
        spokenAnchorPrefix = ""
        lastSpokenText = ""
        isStarting = true
        isListening = false

        let resolvedPair = recognizer.map { ($0, activeLocaleIdentifier) }
            ?? Self.makeSpeechRecognizer(for: localeIdentifier, fallbackGlobalLocale: fallbackLocaleIdentifier)
        guard let (activeRecognizer, resolvedLocale) = resolvedPair else {
            fail("Speech recognition is not supported for the selected language.")
            return
        }
        recognizer = activeRecognizer
        activeLocaleIdentifier = resolvedLocale
        guard activeRecognizer.isAvailable else {
            scheduleRestart(message: "Speech recognizer is temporarily unavailable.")
            return
        }

        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.taskHint = .dictation
        request.contextualStrings = resolvedContextualStrings(limit: 50)

        requestLock.lock()
        recognitionRequest = request
        activeFormatFingerprint = nil
        requestLock.unlock()

        recognitionTask = activeRecognizer.recognitionTask(with: request) { [weak self] result, error in
            let transcript = result?.bestTranscription.formattedString
            let isFinal = result?.isFinal == true
            let speechError = error as NSError?
            let errorCode = speechError?.code
            let errorMessage = speechError?.localizedDescription
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration, self.shouldFollow else { return }
                if let transcript, self.inputGate.isOpen {
                    self.retryCount = 0
                    self.handleTranscript(transcript)
                }
                if let errorCode, let errorMessage {
                    let isExpectedTimeout = errorCode == 1110 || errorCode == 216
                    if isExpectedTimeout {
                        self.retryCount = 0
                        self.beginRecognition()
                    } else {
                        self.scheduleRestart(message: errorMessage)
                    }
                } else if isFinal {
                    self.retryCount = 0
                    self.beginRecognition()
                }
            }
        }

        isStarting = false
        isListening = true
        startPreemptiveRestartTimer()
    }

    internal func resolvedContextualStrings(limit: Int = 50) -> [String] {
        guard limit > 0 else { return [] }
        var seenContextual = Set<String>()
        var contextualWords: [String] = []
        contextualWords.reserveCapacity(limit)

        for term in activeContextualTerms {
            let cleaned = PronunciationEntryLimits.sanitizeText(
                term,
                maxLength: PronunciationEntryLimits.maxContextualStringLength
            )
            guard !cleaned.isEmpty else { continue }
            let key = cleaned.lowercased()
            if seenContextual.insert(key).inserted {
                contextualWords.append(cleaned)
                if contextualWords.count >= limit { return contextualWords }
            }
        }

        for word in source.words where !word.isAnnotation && word.characterRange.lowerBound >= matcher.matchStartOffset {
            let cleaned = word.text.lowercased().filter { $0.isLetter || $0.isNumber }
            if cleaned.count >= 5, seenContextual.insert(cleaned).inserted {
                contextualWords.append(cleaned)
                if contextualWords.count >= limit { break }
            }
        }
        return contextualWords
    }

    private func handleTranscript(_ fullTranscript: String) {
        lastSpokenText = fullTranscript
        guard Date().timeIntervalSince(lastJumpAt) > 0.3 else { return }
        var transcript = fullTranscript
        if !spokenAnchorPrefix.isEmpty {
            let commonPrefixLength = zip(spokenAnchorPrefix, fullTranscript)
                .prefix(while: { $0 == $1 })
                .count
            let trimLength = min(
                fullTranscript.count,
                max(commonPrefixLength, spokenAnchorPrefix.count - 24)
            )
            transcript = String(fullTranscript.dropFirst(trimLength))
        }
        guard !transcript.isEmpty else { return }
        let event = matcher.matchWithEvent(transcript: transcript)
        recognizedCharacterCount = matcher.recognizedCharacterCount
        if event != .unchanged {
            lastMatchEvent = event
            if event.isRetake {
                retakeCount += 1
                retakeBannerRevision &+= 1
            }
        }
    }

    private func scheduleRestart(message: String) {
        guard shouldFollow, mode == .wordTracking else { return }
        if retryCount >= 10 {
            fail("Speech recognition stopped: \(message)")
            return
        }
        retryCount += 1
        isListening = false
        isStarting = true
        pendingRestart?.cancel()
        let expectedGeneration = generation
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.shouldFollow, self.generation == expectedGeneration else { return }
            self.beginRecognition()
        }
        pendingRestart = work
        DispatchQueue.main.asyncAfter(deadline: .now() + min(Double(retryCount) * 0.35, 1.5), execute: work)
    }

    /// Called whenever a recognition task starts. `RecognitionRestartPolicy` restarts in the first
    /// pause after 45 s (from audio levels); this timer is only the backstop if levels stop.
    private func startPreemptiveRestartTimer() {
        restartTimer?.invalidate()
        restartPolicy.sessionStarted(at: ProcessInfo.processInfo.systemUptime)
        restartTimer = Timer.scheduledTimer(withTimeInterval: 58, repeats: false) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.shouldFollow else { return }
                self.beginRecognition()
            }
        }
    }

    private func cleanupRecognition() {
        pendingRestart?.cancel()
        pendingRestart = nil
        restartTimer?.invalidate()
        restartTimer = nil
        generation &+= 1
        requestLock.lock()
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        activeFormatFingerprint = nil
        requestLock.unlock()
        recognitionTask?.cancel()
        recognitionTask = nil
    }

    private func fail(_ message: String) {
        shouldFollow = false
        isListening = false
        isStarting = false
        isSpeaking = false
        errorMessage = message
        cleanupRecognition()
        releaseLiveASRLease()
    }

    // Speech invokes its authorization completion on an arbitrary queue. Keep
    // the continuation bridge nonisolated so Swift does not attach MainActor
    // preconditions to the imported callback closure.
    nonisolated private static func requestAuthorization() async -> SFSpeechRecognizerAuthorizationStatus {
        let current = SFSpeechRecognizer.authorizationStatus()
        guard current == .notDetermined else { return current }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status)
            }
        }
    }
}

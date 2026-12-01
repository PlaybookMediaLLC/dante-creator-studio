import Foundation
import Speech
import SwiftUI
import AppKit

private final class FakeTask: DictationRecognitionTask {
    var cancellations = 0
    var finishes = 0
    func cancel() { cancellations += 1 }
    func finish() { finishes += 1 }
}

@main
private enum DictationChecks {
    static func pump() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.01))
    }

    @MainActor static func main() throws {
        var insertion = DictationInsertion(text: "😀hello", caret: 2)!
        assert(insertion.update("world", in: "😀hello") == "😀 world hello")
        assert(insertion.range == NSRange(location: 2, length: 6))
        let old = insertion.expectedText
        assert(insertion.update("world again", in: old) == "😀 world again hello")
        assert(insertion.update("overwrite", in: "manual edit") == nil)
        assert(DictationInsertion(text: "😀hello", caret: 1) == nil)
        assert(DictationInsertion(text: "short", caret: 999) == nil)

        var corrected = DictationInsertion(text: "Before:  after", caret: 8)!
        assert(corrected.update("I scream", in: "Before:  after") == "Before: I scream after")
        assert(corrected.update("ice cream today", in: corrected.expectedText) == "Before: ice cream today after")
        assert(corrected.update("ice cream", in: corrected.expectedText) == "Before: ice cream after")

        var transcript = DictationTranscript()
        transcript.update("I scream")
        transcript.update("ice cream")
        assert(transcript.text == "ice cream")
        transcript.beginSegment()
        transcript.update("today.")
        assert(transcript.text == "ice cream today.")
        transcript.beginSegment(overlapping: true)
        transcript.update("today. Tomorrow too.", overlapPrefix: "today.")
        assert(transcript.text == "ice cream today. Tomorrow too.")
        transcript.update("today. Tomorrow, too!", overlapPrefix: "today.")
        assert(transcript.text == "ice cream today. Tomorrow, too!")
        transcript.beginSegment(overlapping: true)
        transcript.update("too too", overlapPrefix: "")
        assert(transcript.text.hasSuffix("too too"))
        assert(DictationTranscript.joined("你好", "世界") == "你好世界")
        assert(DictationTranscript.joined("Hello", ", world") == "Hello, world")
        var utterances = DictationTranscript()
        utterances.updateApple("I scream", audioRange: 0...1)
        utterances.updateApple("ice cream", audioRange: 0...1.1)
        assert(utterances.text == "ice cream")
        utterances.updateApple("today", audioRange: 2...2.5)
        assert(utterances.text == "ice cream today")
        utterances.updateApple("")
        assert(utterances.text == "ice cream today")
        var number = DictationTranscript()
        number.updateApple("one hundred and fifty")
        number.updateApple("150")
        assert(number.text == "150")
        for (spoken, corrected) in [("w w w dot example dot com", "www.example.com"), ("new york police department", "NYPD")] {
            var revision = DictationTranscript()
            revision.updateApple(spoken)
            revision.updateApple(corrected)
            assert(revision.text == corrected)
        }
        utterances.updateApple("Tomorrow")
        utterances.updateApple("Tomorrow morning", audioRange: 3...4)
        assert(utterances.text == "ice cream today Tomorrow morning")
        var local = DictationTranscript()
        local.update("Keep these words")
        local.update("")
        local.update("  ")
        assert(local.text == "Keep these words")
        local.beginSegment(overlapping: true)
        local.update("words and these", overlapPrefix: "words")
        local.update("")
        local.update("words", overlapPrefix: "words")
        assert(local.text == "Keep these words and these")

        var ownership = SpeechModelOwnership()
        let editorOwner = ownership.claim()
        let nextOwner = ownership.claim()
        assert(!ownership.isCurrent(editorOwner), "A delayed capture restart must reject its old model token")
        assert(ownership.release(ownedBy: editorOwner) == nil)
        assert(ownership.isCurrent(nextOwner))
        let queuedRelease = ownership.release(ownedBy: nextOwner)!
        let latestOwner = ownership.claim()
        assert(!ownership.isCurrent(queuedRelease) && ownership.isCurrent(latestOwner))
        print("PASS: model ownership fences old consumers and queued releases")
        try checkEditorSelection()
        print("PASS: Unicode positions, revised hypotheses, manual edits, local overlap and repeated words")

        var tasks: [FakeTask] = []
        var handlers: [AppleDictationSession.ResultHandler] = []
        var requests: [SFSpeechAudioBufferRecognitionRequest] = []
        let session = AppleDictationSession(finalizationTimeout: 0.02) { request, handler in
            let task = FakeTask()
            tasks.append(task)
            handlers.append(handler)
            requests.append(request)
            return task
        }
        var delivered: [String] = []
        var assembled = DictationTranscript()
        var editor = DictationInsertion(text: "Intro: ", caret: 7)!
        session.onSegment = { assembled.beginSegment() }
        session.onText = { text, audioRange in
            assembled.updateApple(text, audioRange: audioRange)
            delivered.append(assembled.text)
            _ = editor.update(assembled.text, in: editor.expectedText)
        }
        session.start()
        assert(requests[0].shouldReportPartialResults && requests[0].addsPunctuation)
        assert(!requests[0].requiresOnDeviceRecognition, "Default AppleDictationSession keeps requiresOnDeviceRecognition = false")
        handlers[0]("First phrase.", true, nil, nil)
        pump()
        assert(tasks.count == 2 && tasks[0].cancellations == 1)
        handlers[0]("stale callback", false, nil, nil)
        handlers[1]("Last", false, nil, nil)
        pump()
        assert(delivered.last == "First phrase. Last")
        var completed = false
        session.finish { completed = true }
        assert(tasks[1].finishes == 1 && tasks[1].cancellations == 0 && !completed)
        handlers[1]("Last words.", true, nil, nil)
        pump()
        assert(completed && delivered.last == "First phrase. Last words.")
        assert(editor.expectedText == "Intro: First phrase. Last words.")
        let count = delivered.count
        handlers[1]("late result", true, nil, nil)
        pump()
        assert(delivered.count == count && tasks.count == 2)
        print("PASS: request-only rollover, final words before completion, stale callback fencing")

        // Verify opt-in offline requiresOnDeviceRecognition + explicit rollover()
        var offlineTasks: [FakeTask] = []
        var offlineRequests: [SFSpeechAudioBufferRecognitionRequest] = []
        var offlineSegments = 0
        let offlineSession = AppleDictationSession(
            finalizationTimeout: 0.02,
            requiresOnDeviceRecognition: true
        ) { request, _ in
            let task = FakeTask()
            offlineTasks.append(task)
            offlineRequests.append(request)
            return task
        }
        offlineSession.onSegment = { offlineSegments += 1 }
        offlineSession.start()
        assert(offlineRequests.count == 1 && offlineRequests[0].requiresOnDeviceRecognition)
        offlineSession.rollover()
        assert(offlineTasks.count == 2 && offlineTasks[0].cancellations == 1 && offlineSegments == 2)
        assert(offlineRequests[1].requiresOnDeviceRecognition)
        offlineSession.cancel()
        print("PASS: requiresOnDeviceRecognition opt-in and explicit rollover()")

        var failure: String?
        session.onFailure = { failure = $0 }
        session.start()
        completed = false
        session.finish { completed = true }
        for _ in 0..<5 { pump() }
        assert(completed && failure?.contains("too long") == true)
        session.start()
        let firstRetry = handlers.count - 1
        let error = NSError(domain: "test", code: 1)
        failure = nil
        for n in 0..<10 {
            handlers[firstRetry + n](nil, false, error, nil)
            pump()
        }
        assert(failure?.contains("stopped") == true)
        print("PASS: bounded finalization and repeated recognition errors")
        try checkRecordedDictation(root: URL(fileURLWithPath: CommandLine.arguments[1]))
        print("Dictation regression checks passed")
    }

    @MainActor private static func checkEditorSelection() throws {
        _ = NSApplication.shared
        var userSelections = 0
        let editor = HighlightingTextEditor(
            text: .constant("Hello world"), caretPosition: .constant(nil),
            editorCaretPosition: .constant(0), onUserSelectionChange: { userSelections += 1 }
        )
        let coordinator = HighlightingTextEditor.Coordinator(editor)
        let view = NSTextView()
        view.string = "Hello world"
        view.setSelectedRange(NSRange(location: 11, length: 0))
        view.delegate = coordinator
        coordinator.textView = view
        coordinator.applyBumpHighlight(view, range: NSRange(location: 0, length: 5))
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        assert(userSelections == 0, "Highlight fade must not stop dictation")
        view.setSelectedRange(NSRange(location: 2, length: 0))
        pump()
        assert(userSelections == 1)
        print("PASS: actual AppKit highlight timer preserves recording; user selection is detected")
        var document = "A document with a long tail"
        var caret = 20
        func makeEditor() -> HighlightingTextEditor {
            HighlightingTextEditor(text: Binding(get: { document }, set: { document = $0 }),
                caretPosition: .constant(nil),
                editorCaretPosition: Binding(get: { caret }, set: { caret = $0 }))
        }
        let host = NSHostingView(rootView: makeEditor())
        host.frame = NSRect(x: 0, y: 0, width: 400, height: 200)
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.contentView = host
        defer { window.contentView = nil }
        host.layoutSubtreeIfNeeded()
        pump()
        func textView(in view: NSView) -> NSTextView? {
            if let view = view as? NSTextView { return view }
            return view.subviews.compactMap { textView(in: $0) }.first
        }
        let native = textView(in: host)!
        native.setSelectedRange(NSRange(location: 20, length: 0))
        pump()
        document = "short"
        host.rootView = makeEditor()
        host.layoutSubtreeIfNeeded()
        for _ in 0..<5 { pump() }
        assert(caret == native.selectedRange().location && caret <= document.utf16.count)
        assert(DictationInsertion(text: document, caret: caret) != nil)
        print("PASS: navigation to a shorter document synchronizes the native cursor")
    }

    private struct Partial: Decodable { let text: String; let session: Int }
    private struct Truth: Decodable {
        struct Token: Decodable { let text: String }
        let tokens: [Token]
    }

    private static func tokens(_ text: String) -> [String] {
        PromptMatcher.canonicalTokens(text)
    }

    private static func editDistance(_ expected: [String], _ actual: [String]) -> Int {
        var row = Array(0...actual.count)
        for (i, word) in expected.enumerated() {
            var next = [i + 1]
            for (j, candidate) in actual.enumerated() {
                next.append(min(next[j] + 1, row[j + 1] + 1, row[j] + (word == candidate ? 0 : 1)))
            }
            row = next
        }
        return row.last!
    }

    private static func checkRecordedDictation(root: URL) throws {
        // These are recorded human ASR outputs, not a live microphone or new engine benchmark.
        let fixtures = root.appendingPathComponent("benchmarks/speech-tracking/fixtures")
        for name in ["human-1673-straight", "human-174-babble10"] {
            let directory = fixtures.appendingPathComponent(name)
            let truth = try JSONDecoder().decode(Truth.self, from: Data(contentsOf: directory.appendingPathComponent("truth.json")))
            let expected = tokens(truth.tokens.map(\.text).joined(separator: " "))
            for engine in ["apple-on-device", "local-nemotron"] {
                let data = try String(contentsOf: directory.appendingPathComponent(engine + ".jsonl"), encoding: .utf8)
                var transcript = DictationTranscript()
                var lastSession: Int?
                var lastWords: [String] = []
                var insertion = DictationInsertion(text: "", caret: 0)!
                for line in data.split(separator: "\n") {
                    let partial = try JSONDecoder().decode(Partial.self, from: Data(line.utf8))
                    guard !partial.text.isEmpty else { continue }
                    let words = tokens(partial.text)
                    // Legacy recordings omit word timestamps. Their boundaries are inferred only for
                    // this offline accuracy report; live boundary behavior has separate timed tests.
                    if partial.session != lastSession || (engine == "apple-on-device" && PromptMatcher.startsOver(words, after: lastWords)) {
                        transcript.beginSegment()
                        lastSession = partial.session
                    }
                    transcript.update(partial.text)
                    lastWords = words
                    assert(insertion.update(transcript.text, in: insertion.expectedText) == transcript.text)
                }
                let wer = Double(editDistance(expected, tokens(insertion.expectedText))) / Double(expected.count)
                // Preserve measured fixture accuracy; a separate 10% product target is reported explicitly.
                let ceiling = engine == "local-nemotron" ? 0.05 : (name == "human-1673-straight" ? 0.07 : 0.36)
                assert(wer <= ceiling, "Dictation assembly regressed for \(name)/\(engine): \(wer)")
                print(String(format: "RECORDED DICTATION: %@ / %@ — WER %.1f%%; 10%% target %@", name, engine, wer * 100, wer <= 0.1 ? "met" : "NOT MET"))
            }
        }
    }
}

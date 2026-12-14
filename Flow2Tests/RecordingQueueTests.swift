import AppKit
import XCTest

@testable import Flow2

@MainActor
final class RecordingQueueTests: XCTestCase {
    private final class Recorder: RecordingAudio {
        let directory: URL
        var count = 0
        var currentDuration: TimeInterval { Double(count) }
        var file: URL { directory.appendingPathComponent("take-\(count).m4a") }

        init(directory: URL) { self.directory = directory }

        func start() async throws -> URL {
            count += 1
            try Data().write(to: file)
            return file
        }

        func stop() async throws -> FinishedRecording {
            FinishedRecording(fileURL: file, duration: currentDuration)
        }

        func currentLevel() -> Float { 0 }
        func discard() { RecordingFileStore.delete(at: file) }
    }

    private var directory: URL!
    private var recorder: Recorder!
    private var model: AppViewModel!
    private var stats: DictationStatisticsStore!
    private var preview: TranscriptPreviewController!
    private var events: [String] = []
    private var target: NSRunningApplication?
    private var duringTranscription: (() async throws -> Void)?
    private var duringTranslation: (() async throws -> Void)?
    private var duringInsertion: (() async throws -> Void)?

    override func setUp() async throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        recorder = Recorder(directory: directory)
        preview = TranscriptPreviewController()
        stats = DictationStatisticsStore(fileURL: directory.appendingPathComponent("stats.jsonl"))
        model = AppViewModel(
            historyStore: TranscriptHistoryStore(fileURL: directory.appendingPathComponent("history.json")),
            statisticsStore: stats, recorder: recorder, frontmostApp: { [unowned self] in target },
            transcribe: { [unowned self] url, _, terms, _ in
                XCTAssertTrue(FileManager.default.fileExists(atPath: url.path))
                let text = url.deletingPathExtension().lastPathComponent
                events.append("transcribe \(text) \(terms.joined())")
                let hook = duringTranscription
                duringTranscription = nil
                try await hook?()
                return text
            }, preview: preview,
            translate: { [unowned self] request, _ in
                events.append("translate \(request.text) \(request.targetLanguage.rawValue)")
                let hook = duringTranslation
                duringTranslation = nil
                try await hook?()
                return "translated"
            },
            performInsertion: { [unowned self] text, app in
                XCTAssertNil(app, "The first take must keep its own target")
                events.append("insert \(text)")
                let hook = duringInsertion
                duringInsertion = nil
                try await hook?()
                events.append("done \(text)")
                return "Simulated insertion"
            }
        )
        model.configuration.apiKey = "test"
        model.configuration.preferredTerms = ["A"]
    }

    override func tearDown() async throws {
        preview.hide()
        model = nil
        try FileManager.default.removeItem(at: directory)
    }

    private func record(_ mode: DictationMode) async {
        XCTAssertTrue(model.canStartRecording)
        await model.toggleRecording(mode: mode)
        XCTAssertEqual(model.recordingMode, mode)
        await model.toggleRecording(mode: mode)
    }

    func testRecordDuringTranscriptionAndTranslationPreservesOrderAndSettings() async throws {
        duringTranscription = { [unowned self] in
            model.configuration.preferredTerms = ["B"]
            model.configuration.translationTargetLanguage = .german
            await record(.translate)
            XCTAssertTrue(model.statusText.contains("1 queued"))
        }
        duringTranslation = { [unowned self] in
            model.configuration.preferredTerms = ["C"]
            await record(.dictate)
            XCTAssertTrue(model.statusText.contains("2 queued"))
        }
        await record(.translate)
        XCTAssertEqual(events, [
            "transcribe take-1 A", "translate take-1 en", "insert translated", "done translated",
            "transcribe take-2 B", "translate take-2 de", "insert translated", "done translated",
            "transcribe take-3 C", "insert take-3", "done take-3"
        ])
        XCTAssertEqual(model.transcriptHistory.map(\.text), ["take-3", "translated", "translated"])
        XCTAssertEqual(try stats.load().map(\.mode), [.translate, .translate, .dictate])
        XCTAssertEqual(try stats.load().map(\.seconds), [1, 2, 3])
        XCTAssertFalse(model.isBusy)
    }

    func testInsertionFinishingCannotResetNextHotKeyRecordingOrChangeItsTarget() async throws {
        duringInsertion = { [unowned self] in
            target = NSRunningApplication.current
            await model.startRecordingFromHotKey(HotKeyBinding(shortcut: .rightCommand, mode: .translate))
            XCTAssertTrue(model.statusText.hasPrefix("Recording"))
            target = nil
        }
        await record(.dictate)
        XCTAssertEqual(model.recordingMode, .translate)
        XCTAssertTrue(model.statusText.hasPrefix("Recording"))
        await model.stopRecordingFromHotKey(.rightCommand, discard: false)
        XCTAssertEqual(events, [
            "transcribe take-1 A", "insert take-1", "done take-1",
            "transcribe take-2 A", "translate take-2 en"
        ])
        XCTAssertEqual(model.transcriptHistory.map(\.text), ["translated", "take-1"])
        XCTAssertTrue(model.canStartRecording)
    }

    func testInsertionCannotOverlapNextInsertionEvenIfSecondRecordingAlreadyStopped() async {
        duringInsertion = { [unowned self] in await record(.dictate) }
        await record(.dictate)
        XCTAssertEqual(events, [
            "transcribe take-1 A", "insert take-1", "done take-1",
            "transcribe take-2 A", "insert take-2", "done take-2"
        ])
    }

    func testFailedTranscriptionKeepsCorrectAudioAndDoesNotBlockQueue() async {
        duringTranscription = { [unowned self] in
            await record(.dictate)
            throw OpenAITranscriptionError.invalidResponse
        }
        await record(.dictate)
        XCTAssertEqual(model.transcriptHistory.last?.failedRecordingFileName, "take-1.m4a")
        XCTAssertTrue(FileManager.default.fileExists(atPath: directory.appendingPathComponent("take-1.m4a").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: recorder.file.path))
        XCTAssertEqual(events.last, "done take-2")
        XCTAssertFalse(model.isBusy)
    }

    func testLanguageIsFixedWhenRecordingStarts() async {
        model.configuration.translationTargetLanguage = .french
        await model.toggleRecording(mode: .translate)
        model.configuration.translationTargetLanguage = .german
        await model.toggleRecording(mode: .translate)
        XCTAssertTrue(events.contains("translate take-1 fr"))
    }

    func testSupersededTranslationFailureKeepsOriginalAndDoesNotReplaceNewPreview() async {
        duringTranslation = { [unowned self] in
            await record(.smart)
            throw OpenAITranslationError.timedOut
        }
        await record(.translate)
        XCTAssertEqual(model.transcriptHistory.map(\.text), ["take-2", "take-1"])
        XCTAssertTrue(preview.isShowing)
        XCTAssertFalse(preview.hasKeyboardFocus)
        XCTAssertFalse(preview.model.isTranslationFailure)
        XCTAssertEqual(preview.model.text, "take-2")
        await model.retryTranslation()
        XCTAssertFalse(events.contains { $0.hasPrefix("insert") })
    }

    func testSupersededSmartPreviewOnlyGoesToHistory() async {
        duringTranscription = { [unowned self] in await record(.dictate) }
        await record(.smart)
        XCTAssertEqual(model.transcriptHistory.map(\.text), ["take-2", "take-1"])
        XCTAssertFalse(preview.isShowing)
        XCTAssertEqual(events.filter { $0.hasPrefix("insert") }, ["insert take-2"])
    }

    func testSyntheticInsertionCannotCancelHeldModifier() throws {
        let source = try XCTUnwrap(CGEventSource(stateID: .privateState))
        source.userData = TextInsertionService.insertionEventTag
        let key = try XCTUnwrap(CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true))
        let event = try XCTUnwrap(NSEvent(cgEvent: key))
        var discarded: [Bool] = []
        let monitor = ModifierHotKeyMonitor(bindings: model.configuration.hotKeyBindings,
                                           onPress: { _ in }, onRelease: { _, cancel in discarded.append(cancel) })
        monitor.handle(.down(.rightControl))
        monitor.handle(event)
        monitor.handle(.up(.rightControl))
        XCTAssertEqual(discarded, [false])
    }
}

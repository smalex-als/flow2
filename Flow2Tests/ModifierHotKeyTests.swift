import AppKit
import Carbon
import IOKit.hidsystem
import XCTest

@testable import Flow2

@MainActor
final class ModifierHotKeyTests: XCTestCase {
    private func flags(_ code: Int, _ flags: NSEvent.ModifierFlags) -> NSEvent {
        NSEvent.keyEvent(with: .flagsChanged, location: .zero, modifierFlags: flags,
                         timestamp: 0, windowNumber: 0, context: nil, characters: "",
                         charactersIgnoringModifiers: "", isARepeat: false, keyCode: UInt16(code))!
    }

    func testOnlyUnaccompaniedRightModifiersQualify() {
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightControl, .control)), .down(.rightControl))
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightCommand, [.command, .capsLock])), .down(.rightCommand))
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightCommand, [])), .up(.rightCommand))
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightControl, [])), .up(.rightControl))
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_Shift, .shift)), .interrupted)
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightShift, .shift)), .interrupted)
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightShift, [])), .interrupted)
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_Command, .command)), .interrupted)
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_Control, .control)), .interrupted)
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightCommand, [.shift, .command])), .interrupted)
        let left = NSEvent.ModifierFlags(rawValue: UInt(NX_DEVICELCMDKEYMASK))
        XCTAssertEqual(ModifierKeyEvent(flags(kVK_RightCommand, [.command, left])), .interrupted)
    }

    func testPressStartsImmediatelyAndChordCancelsOnce() {
        var presses: [DictationMode] = []
        var releases: [HotKeyShortcut] = []
        var discarded: [Bool] = []
        let monitor = ModifierHotKeyMonitor(bindings: AppConfiguration().hotKeyBindings,
                                            onPress: { presses.append($0.mode) },
                                            onRelease: { releases.append($0); discarded.append($1) })
        monitor.handle(.down(.rightControl))
        XCTAssertEqual(presses, [.dictate])
        monitor.handle(.down(.rightControl))
        monitor.handle(.up(.rightControl))
        monitor.handle(flags(kVK_RightShift, .shift))
        monitor.handle(flags(kVK_RightShift, []))
        XCTAssertEqual(presses, [.dictate])
        monitor.handle(flags(kVK_RightCommand, .command))
        XCTAssertEqual(presses, [.dictate, .translate])
        monitor.handle(.interrupted)
        monitor.handle(.up(.rightCommand))
        XCTAssertEqual(releases, [.rightControl, .rightCommand])
        XCTAssertEqual(discarded, [false, true])
    }

    private final class Recorder: RecordingAudio {
        var currentDuration: TimeInterval = 0.18
        var discards = 0
        var starts = 0
        var duringStartup: (() async -> Void)?

        func start() async throws -> URL {
            starts += 1
            await duringStartup?()
            return URL(fileURLWithPath: "/tmp/simulated.m4a")
        }

        func currentLevel() -> Float { 0 }
        func discard() { discards += 1 }
        func stop() async throws -> FinishedRecording {
            XCTFail("An incomplete press must never start transcription")
            throw AudioRecorderError.noActiveRecording
        }
    }

    func testShortTapLeavesIndicatorVisibleUntilTimeoutWithMicrophoneOff() async throws {
        let recorder = Recorder()
        let indicator = RecordingIndicatorController()
        defer { indicator.hide() }
        let model = AppViewModel(recorder: recorder, recordingIndicator: indicator)
        recorder.duringStartup = {
            XCTAssertTrue(indicator.isShowing, "The panel must be visible before recorder startup returns")
        }
        await model.startRecordingFromHotKey(HotKeyBinding(shortcut: .rightControl, mode: .dictate))
        await model.stopRecordingFromHotKey(.rightControl, discard: false)
        XCTAssertEqual(model.recordingPhase, .idle)
        XCTAssertEqual(recorder.discards, 1)
        XCTAssertTrue(model.transcriptHistory.isEmpty)
        XCTAssertTrue(indicator.isShowing)
        try await Task.sleep(for: .milliseconds(450))
        XCTAssertFalse(indicator.isShowing)
    }

    func testQuickRepressCancelsPreviousDismissalAndChordHidesImmediately() async throws {
        let recorder = Recorder()
        let indicator = RecordingIndicatorController()
        defer { indicator.hide() }
        let model = AppViewModel(recorder: recorder, recordingIndicator: indicator)
        let binding = HotKeyBinding(shortcut: .rightControl, mode: .dictate)
        await model.startRecordingFromHotKey(binding)
        await model.stopRecordingFromHotKey(.rightControl, discard: false)
        XCTAssertTrue(indicator.isShowing)
        try await Task.sleep(for: .milliseconds(50))
        await model.startRecordingFromHotKey(binding)
        XCTAssertEqual(recorder.starts, 2)
        try await Task.sleep(for: .milliseconds(400))
        XCTAssertTrue(indicator.isShowing)
        XCTAssertEqual(model.recordingPhase, .recording)
        await model.stopRecordingFromHotKey(.rightControl, discard: true)
        XCTAssertFalse(indicator.isShowing)
        XCTAssertEqual(recorder.discards, 2)
    }

    func testAnAlternateShortcutReleaseCannotStopTheOriginalShortcut() async {
        let recorder = Recorder()
        let model = AppViewModel(recorder: recorder)
        await model.startRecordingFromHotKey(HotKeyBinding(shortcut: .controlOptionSpace, mode: .dictate))
        await model.stopRecordingFromHotKey(.rightControl, discard: true)
        XCTAssertEqual(model.recordingPhase, .recording)
        XCTAssertEqual(recorder.discards, 0)
        await model.stopRecordingFromHotKey(.controlOptionSpace, discard: true)
        XCTAssertEqual(model.recordingPhase, .idle)
        XCTAssertEqual(recorder.discards, 1)
    }

    func testReleaseAndRepressDuringStartupKeepsSecondMode() async {
        let recorder = Recorder()
        let model = AppViewModel(recorder: recorder)
        recorder.duringStartup = { [unowned model] in
            await model.stopRecordingFromHotKey(.rightControl, discard: false)
            await model.startRecordingFromHotKey(HotKeyBinding(shortcut: .rightCommand, mode: .translate))
        }
        await model.startRecordingFromHotKey(HotKeyBinding(shortcut: .rightControl, mode: .dictate))
        XCTAssertEqual(recorder.starts, 1)
        XCTAssertEqual(model.recordingMode, .translate)
        await model.stopRecordingFromHotKey(.rightControl, discard: true)
        XCTAssertEqual(model.recordingPhase, .recording)
        recorder.currentDuration = 2
        await model.stopRecordingFromHotKey(.rightCommand, discard: true)
        XCTAssertEqual(recorder.discards, 1)
        XCTAssertEqual(model.recordingPhase, .idle)
    }
}

import AppKit
import Foundation
import ServiceManagement
import SwiftUI

extension Notification.Name {
    static let flow2ConfigurationDidChange = Notification.Name("flow2ConfigurationDidChange")
}

struct TranscriptHistoryItem: Identifiable, Codable {
    let id: UUID
    let createdAt: Date
    let text: String
    let failedRecordingFilePath: String?
    let failedRecordingFileName: String?
    let failureReason: String?

    var isFailedRecording: Bool {
        failedRecordingFilePath != nil
    }

    init(id: UUID = UUID(), createdAt: Date = Date(), text: String, failedRecordingFilePath: String? = nil, failedRecordingFileName: String? = nil, failureReason: String? = nil) {
        self.id = id
        self.createdAt = createdAt
        self.text = text
        self.failedRecordingFilePath = failedRecordingFilePath
        self.failedRecordingFileName = failedRecordingFileName
        self.failureReason = failureReason
    }

    static func failedRecording(fileURL: URL, reason: String, id: UUID = UUID(), createdAt: Date = Date()) -> TranscriptHistoryItem {
        TranscriptHistoryItem(
            id: id,
            createdAt: createdAt,
            text: "",
            failedRecordingFilePath: fileURL.path,
            failedRecordingFileName: fileURL.lastPathComponent,
            failureReason: reason
        )
    }
}

/// What a recording is for. The mode is fixed the moment the user presses a shortcut, because
/// push-to-talk gives no later opportunity to state the intent.
enum DictationMode: String, Codable, CaseIterable, Identifiable, Equatable {
    /// Insert what was said, in the language it was said.
    case dictate
    /// Insert a translation of what was said, into the language chosen in Settings.
    case translate
    /// Show the transcript first and insert nothing until asked, so it can be reshaped beforehand.
    case smart

    var id: String { rawValue }

    var title: String {
        switch self {
        case .dictate:
            return "Dictate"
        case .translate:
            return "Dictate & Translate"
        case .smart:
            return "Smart Dictate"
        }
    }

    /// Deliberately names no language: the pair is configurable and lives in Settings.
    var shortDescription: String {
        switch self {
        case .dictate:
            return "as spoken"
        case .translate:
            return "with translation"
        case .smart:
            return "with a preview"
        }
    }

    var systemImage: String {
        switch self {
        case .dictate:
            return "mic.circle.fill"
        case .translate:
            return "globe"
        case .smart:
            return "wand.and.stars"
        }
    }

    /// Whether the transcript goes straight into the target app. Smart Dictate is the one mode that
    /// waits: nothing is inserted until the preview is accepted, which is what makes reshaping it
    /// safe — there is nothing in anybody's document yet to get wrong.
    var insertsImmediately: Bool {
        self != .smart
    }
}

enum RecordingPhase: Equatable {
    case idle
    case startingRecording
    case recording
    case finalizingRecording
}

@MainActor
final class AppViewModel: ObservableObject {
    private static let maxHistoryItems = 12

    @Published var configuration = AppConfiguration()
    @Published var transcript = ""
    @Published private var lastStatus = "Ready"
    @Published private var pendingWork: [() async -> Void] = []
    @Published private(set) var recordingPhase: RecordingPhase = .idle
    @Published var isShowingMissingKeyAlert = false
    @Published var settingsError: String?
    @Published var hotKeyStatus = "Hotkey not registered"
    @Published var failedHotKeyModes: Set<DictationMode> = []
    @Published var insertionStatus = "Auto-paste after transcription is enabled"
    @Published var accessibilityStatus = "Accessibility status unknown"
    @Published private(set) var isAccessibilityTrusted = false
    @Published private(set) var microphoneAccess = MicrophoneAccess.notRequested
    @Published var appBundlePath = Bundle.main.bundleURL.path
    @Published var debugLog: [String] = []
    @Published var transcriptHistory: [TranscriptHistoryItem] = []
    @Published private(set) var statistics = DictationStatistics.empty

    private let configStore = ConfigurationStore()
    private let historyStore: TranscriptHistoryStore
    private let translate: (TranslationRequest, String) async throws -> String
    private let performInsertion: (String, NSRunningApplication?) async throws -> String
    private let statisticsStore: DictationStatisticsStore
    private let frontmostApp: () -> NSRunningApplication?
    private let transcribe: Transcription
    private var statisticsRecords: [DictationRecord] = []
    private let recorder: any RecordingAudio
    private let textInsertionService = TextInsertionService()
    private let launchAtLoginService = LaunchAtLoginService()
    private let recordingIndicator: RecordingIndicatorController
    private let preview: TranscriptPreviewController
    private var previewSessionID = UUID()
    private var previewTargetApp: NSRunningApplication?
    @Published private var currentRecording: DictationContext?
    private var cancelledDuringStart = false
    private var hotKeyOwner: HotKeyShortcut?

    private struct PendingTranslation {
        let historyItemID: UUID
        let request: TranslationRequest
        let targetApp: NSRunningApplication?
        let shouldInsertExternally: Bool
    }

    private var pendingTranslation: PendingTranslation?

    typealias Transcription = (URL, String, [String], @escaping @Sendable (String) -> Void) async throws -> String

    init(historyStore: TranscriptHistoryStore = TranscriptHistoryStore(),
         statisticsStore: DictationStatisticsStore = DictationStatisticsStore(),
         recorder: any RecordingAudio = AudioRecorder(),
         recordingIndicator: RecordingIndicatorController = RecordingIndicatorController(),
         frontmostApp: @escaping () -> NSRunningApplication? = { NSWorkspace.shared.frontmostApplication },
         transcribe: @escaping Transcription = { url, key, terms, log in
             try await OpenAITranscriptionClient().transcribe(
                 audioFileURL: url, apiKey: key, keywords: terms,
                 onAttempt: { attempt, total in log("Transcription attempt \(attempt)/\(total)") },
                 onLog: log
             )
         },
         preview: TranscriptPreviewController = TranscriptPreviewController(),
         translate: @escaping (TranslationRequest, String) async throws -> String = { request, key in
             try await request.perform(apiKey: key)
         },
         performInsertion: @escaping (String, NSRunningApplication?) async throws -> String = { text, app in
             try await TextInsertionService().insert(text, targetApp: app)
         }) {
        self.historyStore = historyStore
        self.statisticsStore = statisticsStore
        self.frontmostApp = frontmostApp
        self.transcribe = transcribe
        self.recorder = recorder
        self.recordingIndicator = recordingIndicator
        self.preview = preview
        self.translate = translate
        self.performInsertion = performInsertion
    }

    var isRecording: Bool {
        recordingPhase == .startingRecording || recordingPhase == .recording
    }

    var canStartRecording: Bool { recordingPhase == .idle }
    var isBusy: Bool { !pendingWork.isEmpty || recordingPhase == .finalizingRecording }
    var recordingMode: DictationMode? { currentRecording?.mode }

    var statusText: String {
        switch recordingPhase {
        case .startingRecording:
            return "Starting recording..."
        case .recording:
            let background = pendingWork.isEmpty ? "" : " · \(pendingWork.count) in progress"
            let mode = recordingMode.map { " " + $0.shortDescription } ?? ""
            return "Recording" + mode + "..." + background
        case .finalizingRecording:
            return "Finishing recording..."
        case .idle:
            return pendingWork.count > 1 ? "\(lastStatus) · \(pendingWork.count - 1) queued" : lastStatus
        }
    }

    /// The first caller drains the queue. Leave its operation at the front across every await
    /// so a second release can append work without racing the clipboard or translation context.
    private func processInOrder(_ operation: @escaping () async -> Void) async {
        pendingWork.append(operation)
        guard pendingWork.count == 1 else { return }
        while let next = pendingWork.first {
            await next()
            pendingWork.removeFirst()
        }
    }

    func loadConfiguration() async {
        do {
            configuration = try configStore.load()
            appendLog("Config loaded: transcriptionModel=\(OpenAITranscriptionClient.model), translationModel=\(configuration.translationModel.rawValue), dictate=\(configuration.dictateHotKey.displayName), translate=\(configuration.translateHotKey.displayName)")
        } catch {
            lastStatus = "Could not load config: \(error.localizedDescription)"
        }

        do {
            transcriptHistory = try historyStore.load()
        } catch {
            appendLog("History load failed: \(error.localizedDescription)")
        }

        do {
            statisticsRecords = try statisticsStore.load()
            statistics = DictationStatistics(records: statisticsRecords)
        } catch {
            appendLog("Statistics load failed: \(error.localizedDescription)")
        }

        await syncLaunchAtLoginFromSystem()
        refreshPermissionStatus()
    }

    /// Settings apply as they are edited, so every change funnels through here instead of a Save
    /// button. Identical values are dropped: they would otherwise rewrite the file and re-register
    /// the hotkeys for nothing.
    func updateConfiguration(_ mutate: (inout AppConfiguration) -> Void) async {
        var next = configuration
        mutate(&next)
        guard next != configuration else { return }
        await saveConfiguration(next)
    }

    private func saveConfiguration(_ next: AppConfiguration) async {
        let launchAtLoginChanged = next.launchAtLogin != configuration.launchAtLogin

        do {
            try configStore.save(next)
            configuration = next
            NotificationCenter.default.post(name: .flow2ConfigurationDidChange, object: nil)
            appendLog("Settings saved: translationModel=\(next.translationModel.rawValue), dictate=\(next.dictateHotKey.displayName), translate=\(next.translateHotKey.displayName)")
        } catch {
            settingsError = "Could not save settings: \(error.localizedDescription)"
            appendLog("Settings save failed: \(error.localizedDescription)")
            return
        }

        guard launchAtLoginChanged else {
            settingsError = nil
            return
        }

        do {
            try launchAtLoginService.setEnabled(next.launchAtLogin)
            settingsError = nil
        } catch {
            // The system refused, so the stored value is rolled back to what it actually is rather
            // than left claiming something the user would not get at the next login.
            var resolved = next
            resolved.launchAtLogin = launchAtLoginService.currentValue()
            configuration = resolved
            try? configStore.save(resolved)
            settingsError = "Launch at login could not be changed: \(error.localizedDescription)"
            appendLog("Launch at login update failed: \(error.localizedDescription)")
        }
    }

    func toggleRecording(mode: DictationMode) async {
        switch recordingPhase {
        case .startingRecording, .recording:
            await stopRecording()
        case .idle:
            await startRecording(mode: mode)
        case .finalizingRecording:
            break
        }
    }

    func startRecordingFromHotKey(_ binding: HotKeyBinding) async {
        let mode = binding.mode
        // A tap released during microphone startup has no audio to finish. Let the new
        // hold take over that startup, including its own mode and insertion target.
        if recordingPhase == .startingRecording && cancelledDuringStart {
            cancelledDuringStart = false
            hotKeyOwner = binding.shortcut
            beginHold(mode: mode)
            return
        }
        if recordingPhase == .idle { hotKeyOwner = binding.shortcut }
        await startRecording(mode: mode)
    }

    func stopRecordingFromHotKey(_ shortcut: HotKeyShortcut, discard: Bool) async {
        // A declined press must never stop a recording started by a button or another shortcut.
        guard hotKeyOwner == shortcut else { return }
        await stopRecording(discard: discard)
    }

    func updateHotKeyStatus(_ text: String, failedModes: Set<DictationMode>) {
        hotKeyStatus = text
        failedHotKeyModes = failedModes
    }

    func copyTranscript() {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(transcript, forType: .string)
        lastStatus = "Transcript copied"
        appendLog("Transcript copied to pasteboard from app window")
    }

    func copyHistoryItem(_ item: TranscriptHistoryItem) {
        guard !item.isFailedRecording else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(item.text, forType: .string)
        lastStatus = "History item copied"
        appendLog("History item copied to pasteboard")
    }

    func deleteHistoryItem(_ item: TranscriptHistoryItem) {
        if pendingTranslation?.historyItemID == item.id {
            dismissTranslationFailure()
        }
        transcriptHistory.removeAll { $0.id == item.id }
        discardRecording(for: item)

        do {
            try historyStore.save(transcriptHistory)
            lastStatus = "History item deleted"
            appendLog("History item deleted")
        } catch {
            lastStatus = "Could not delete history item: \(error.localizedDescription)"
            appendLog("History delete failed: \(error.localizedDescription)")
        }
    }

    func retryHistoryItem(_ item: TranscriptHistoryItem) async {
        guard canStartRecording && !isBusy else { return }
        guard let path = item.failedRecordingFilePath else { return }

        let fileURL = URL(fileURLWithPath: path)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            deleteHistoryItem(item)
            lastStatus = "Failed recording is no longer available"
            appendLog("Manual transcription retry aborted: missing file \(fileURL.lastPathComponent)")
            return
        }

        let context = DictationContext(mode: .dictate, targetApp: nil, configuration: configuration,
                                       sessionID: previewSessionID)
        await processInOrder { [self] in
            appendLog("Manual transcription retry started: \(fileURL.lastPathComponent)")
            await processAudio(fileURL: fileURL, duration: nil, context: context, replacing: item.id)
        }
    }

    func copyDebugLog() {
        let joined = debugLog.reversed().joined(separator: "\n")
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(joined, forType: .string)
        lastStatus = "Debug log copied"
        appendLog("Debug log copied to pasteboard")
    }

    func requestAccessibilityAccess() {
        textInsertionService.requestAccessibilityAccess()
        appendLog("Requested Accessibility access prompt")
        refreshPermissionStatus()
    }

    func refreshPermissionStatus() {
        let trusted = textInsertionService.isAccessibilityTrusted()
        isAccessibilityTrusted = trusted
        accessibilityStatus = trusted ? "Accessibility trusted" : "Accessibility not trusted"
        microphoneAccess = AudioRecorder.currentMicrophoneAccess()
        appBundlePath = Bundle.main.bundleURL.path
    }

    /// The system asks once and never again, so this is only worth offering while the answer is
    /// still undetermined. Afterwards System Settings is the only place it can change.
    func requestMicrophoneAccess() async {
        await AudioRecorder.ensureMicrophonePermission()
        appendLog("Requested Microphone access prompt")
        refreshPermissionStatus()
    }

    func openMicrophonePrivacySettings() {
        guard let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") else { return }
        NSWorkspace.shared.open(url)
        appendLog("Opened Microphone privacy settings")
    }

    func revealAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
        appendLog("Revealed current app bundle in Finder")
    }

    private func startRecording(mode: DictationMode) async {
        guard recordingPhase == .idle else {
            declineRecording(mode: mode)
            return
        }

        // Starting to speak again answers whatever the last preview was asking.
        discardPreview()

        recordingPhase = .startingRecording
        cancelledDuringStart = false
        beginHold(mode: mode)

        do {
            let url = try await recorder.start()
            if cancelledDuringStart {
                // Release already scheduled the indicator dismissal. Don't restart its timer.
                recorder.discard()
                releaseMicrophone()
                return
            }
            guard let context = currentRecording else { return }
            recordingPhase = .recording
            let targetAppName = context.targetApp?.localizedName ?? "unknown"
            appendLog("Recording started: \(url.lastPathComponent), targetApp=\(targetAppName), mode=\(context.mode.rawValue)")
        } catch {
            recordingIndicator.hide()
            releaseMicrophone()
            lastStatus = "Failed to start recording: \(error.localizedDescription)"
            appendLog("Recording failed to start: \(error.localizedDescription)")
        }
    }

    private func declineRecording(mode: DictationMode) {
        NSSound.beep()
        appendLog("Hotkey ignored: \(mode.rawValue) while microphone is \(recordingPhase)")
        if recordingPhase == .finalizingRecording {
            recordingIndicator.showBusy(message: "Finishing")
        }
    }

    private struct DictationContext {
        let mode: DictationMode
        let targetApp: NSRunningApplication?
        let configuration: AppConfiguration
        let sessionID: UUID
    }

    private func beginHold(mode: DictationMode) {
        currentRecording = DictationContext(mode: mode, targetApp: frontmostApp(),
                                            configuration: configuration, sessionID: previewSessionID)
        recordingIndicator.show(
            mode: mode,
            sourceLanguage: configuration.translationSourceLanguage,
            targetLanguage: configuration.translationTargetLanguage,
            level: { [weak self] in self?.recorder.currentLevel() ?? 0 }
        )
    }

    private func releaseMicrophone() {
        currentRecording = nil
        cancelledDuringStart = false
        hotKeyOwner = nil
        recordingPhase = .idle
    }

    private func stopRecording(discard: Bool = false) async {
        guard isRecording, let context = currentRecording else { return }
        let shortTap = !discard && (recordingPhase == .startingRecording || recorder.currentDuration < 0.25)
        if shortTap {
            recordingIndicator.lingerAfterTap()
        } else {
            recordingIndicator.hide()
        }

        if recordingPhase == .startingRecording {
            cancelledDuringStart = true
            hotKeyOwner = nil
            lastStatus = "Recording cancelled"
            return
        }

        recordingPhase = .finalizingRecording
        if discard || shortTap {
            recorder.discard()
            releaseMicrophone()
            if !isBusy { lastStatus = "Recording cancelled" }
            return
        }

        do {
            let recording = try await recorder.stop()
            releaseMicrophone()
            appendLog("Recording stopped: \(recording.fileURL.lastPathComponent), duration=\(String(format: "%.1fs", recording.duration))")
            await processInOrder { [self] in
                await processAudio(fileURL: recording.fileURL, duration: recording.duration, context: context)
            }
        } catch {
            releaseMicrophone()
            lastStatus = "Failed: \(error.localizedDescription)"
            appendLog("Stop failed: \(error.localizedDescription)")
        }
    }

    private func processAudio(fileURL: URL, duration: TimeInterval?, context: DictationContext,
                              replacing historyID: UUID? = nil) async {
        let rawText: String
        do {
            rawText = try await transcribeRecordedFile(fileURL: fileURL, configuration: context.configuration)
        } catch {
            if let historyID {
                updateFailedHistoryItem(historyID, fileURL: fileURL, reason: error.localizedDescription)
            } else {
                insertFailedHistoryItem(fileURL: fileURL, reason: error.localizedDescription)
            }
            lastStatus = "Failed: \(error.localizedDescription)"
            appendLog("Transcription failed: \(error.localizedDescription)")
            return
        }

        appendLog("Transcription complete: \(rawText.count) chars")
        RecordingFileStore.delete(at: fileURL)
        if let historyID {
            transcriptHistory.removeAll { $0.id == historyID }
            saveHistory()
        }
        recordStatistics(spokenText: rawText, duration: duration, mode: context.mode)
        await finishTranscript(rawText, context: context, shouldInsertExternally: historyID == nil)
    }

    private func transcribeRecordedFile(fileURL: URL, configuration: AppConfiguration) async throws -> String {
        lastStatus = "Uploading and transcribing audio..."
        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            isShowingMissingKeyAlert = true
            appendLog("Insertion aborted: missing API key")
            throw OpenAITranscriptionError.requestFailed("API key required")
        }

        appendLog("Transcription started: \(fileURL.lastPathComponent)")
        return try await transcribe(fileURL, apiKey, configuration.preferredTerms) { [weak self] message in
            Task { @MainActor [weak self] in self?.appendLog(message) }
        }
    }

    /// A translation failure ends this flow before insertion. The already recognized words remain
    /// available in history and in a nonactivating recovery panel; audio need not be uploaded again.
    func finishTranscript(_ rawText: String, mode: DictationMode, targetApp: NSRunningApplication?,
                          shouldInsertExternally: Bool) async {
        let context = DictationContext(mode: mode, targetApp: targetApp, configuration: configuration,
                                       sessionID: previewSessionID)
        await processInOrder { [self] in
            await finishTranscript(rawText, context: context, shouldInsertExternally: shouldInsertExternally)
        }
    }

    private func finishTranscript(_ rawText: String, context: DictationContext, shouldInsertExternally: Bool) async {
        let mode = context.mode
        let targetApp = context.targetApp
        let configuration = context.configuration
        var finalText = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
        if mode == .translate, !finalText.isEmpty {
            let request = translationRequest(for: finalText, configuration: configuration)
            lastStatus = "Translating transcript..."
            do {
                finalText = try await translate(request, configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
                appendLog("Translation complete: \(finalText.count) chars")
            } catch {
                transcript = finalText
                let item = TranscriptHistoryItem(text: finalText)
                transcriptHistory.insert(item, at: 0)
                trimHistory()
                saveHistory()
                appendLog("Translation failed: \(error.localizedDescription)")
                guard context.sessionID == previewSessionID else {
                    lastStatus = "Translation failed. Original saved in history."
                    insertionStatus = "Original transcript kept in the Flow2 window"
                    return
                }
                pendingTranslation = PendingTranslation(historyItemID: item.id, request: request,
                                                        targetApp: targetApp,
                                                        shouldInsertExternally: shouldInsertExternally)
                previewSessionID = UUID()
                lastStatus = "Translation failed. Original saved; nothing inserted."
                insertionStatus = "Waiting for translation recovery"
                let caret = textInsertionService.caretScreenRect(for: targetApp)
                preview.show(text: finalText, near: caret, isTranslationFailure: true, onAction: previewAction())
                preview.model.note = "Original saved. Nothing inserted."
                return
            }
        }
        transcript = finalText
        lastStatus = "Transcription complete"
        addTranscriptToHistory(finalText)

        guard shouldInsertExternally else {
            insertionStatus = "Transcript kept in the Flow2 window"
            appendLog("Insertion skipped: manual retry")
            return
        }

        if shouldSkipExternalInsertion(for: targetApp) {
            insertionStatus = "Transcript kept in the Flow2 window"
            appendLog("Insertion skipped: targetApp=Flow2")
            return
        }

        guard mode.insertsImmediately else {
            // A new recording dismisses the previous preview, even if its response was late.
            guard context.sessionID == previewSessionID else {
                insertionStatus = "Earlier preview saved in history"
                return
            }
            presentPreview(finalText, targetApp: targetApp)
            return
        }

        await insert(finalText, targetApp: targetApp)
    }

    private func insert(_ text: String, targetApp: NSRunningApplication?) async {
        lastStatus = "Inserting transcript..."
        do {
            let details = try await performInsertion(text, targetApp)
            lastStatus = "Transcription complete"
            insertionStatus = "Insertion requested in the target app"
            refreshPermissionStatus()
            appendLog(details)
        } catch {
            insertionStatus = "Insertion failed. Check Accessibility/Input Monitoring permissions."
            lastStatus = "Transcript ready, but insertion failed: \(error.localizedDescription)"
            refreshPermissionStatus()
            appendLog("Insertion failed: \(error.localizedDescription)")
        }
    }

    /// Shows what was heard and inserts nothing yet.
    ///
    /// Reshaping is safe here for one reason: the text is not in anybody's document. Nothing has to
    /// be located, verified, or written over, which is what made doing this after insertion fail.
    private func presentPreview(_ text: String, targetApp: NSRunningApplication?) {
        previewTargetApp = targetApp
        lastStatus = "Waiting for you to accept the transcript"
        appendLog("Preview shown: \(text.count) chars, targetApp=\(targetApp?.localizedName ?? "none")")

        // Read while the target app still has the keyboard, which is the only moment the caret can
        // be found — and the panel never takes that away, so it stays findable afterwards too.
        let caret = textInsertionService.caretScreenRect(for: targetApp)

        let placement = preview.show(text: text, near: caret, onAction: previewAction())
        appendLog("Preview panel: \(placement), caret=\(caret.map { "(\(Int($0.minX)), \(Int($0.minY)))" } ?? "unknown")")
    }

    private func previewAction() -> (TranscriptPreviewAction) -> Void {
        let session = previewSessionID
        return { [weak self] action in
            Task { @MainActor [weak self] in
                guard let self, self.previewSessionID == session else { return }
                await self.handlePreview(action)
            }
        }
    }

    private func handlePreview(_ action: TranscriptPreviewAction) async {
        switch action {
        case .discard:
            if pendingTranslation != nil {
                dismissTranslationFailure()
                return
            }
            appendLog("Preview discarded")
            lastStatus = "Transcript discarded"
            discardPreview()

        case .insert:
            let text = preview.model.text
            let targetApp = previewTargetApp
            discardPreview()
            transcript = text
            replaceLatestHistoryText(with: text)
            await processInOrder { [self] in await insert(text, targetApp: targetApp) }

        case .rewrite(let style):
            await reshapePreview(describedAs: style.title.lowercased()) { text, apiKey in
                try await OpenAIRewriteClient().rewrite(text, style: style, model: self.configuration.translationModel.rawValue, apiKey: apiKey)
            }

        case .translate:
            let target = configuration.translationTargetLanguage
            await reshapePreview(describedAs: "translated into \(target.displayName)") { text, apiKey in
                try await OpenAITranslationClient().translateLatestMessage(
                    latestMessage: text,
                    previousMessages: [],
                    preferredTerms: self.configuration.preferredTerms,
                    model: self.configuration.translationModel.rawValue,
                    sourceLanguage: self.configuration.translationSourceLanguage,
                    targetLanguage: target,
                    apiKey: apiKey
                )
            }

        case .retryTranslation:
            await retryTranslation()

        case .copyOriginal:
            copyOriginalTranscript()
        }
    }

    func copyOriginalTranscript(to pasteboard: NSPasteboard = .general) {
        guard let pendingTranslation else { return }
        pasteboard.clearContents()
        pasteboard.setString(pendingTranslation.request.text, forType: .string)
        preview.model.note = "Original copied"
        lastStatus = "Original transcript copied"
    }

    func retryTranslation() async {
        guard canStartRecording, !isBusy, let pending = pendingTranslation else { return }
        await processInOrder { [self] in await retryTranslation(pending) }
    }

    private func retryTranslation(_ pending: PendingTranslation) async {
        preview.model.isWorking = true
        preview.model.note = "Retrying translation..."
        lastStatus = "Retrying translation..."
        defer { preview.model.isWorking = false }

        do {
            let translated = try await translate(pending.request, configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines))
            // Dismissed recovery must never insert a late response into somebody's document.
            guard pendingTranslation?.historyItemID == pending.historyItemID else { return }
            appendLog("Translation retry complete: \(translated.count) chars")
            discardPreview()
            transcript = translated
            if let index = transcriptHistory.firstIndex(where: { $0.id == pending.historyItemID }) {
                let existing = transcriptHistory[index]
                transcriptHistory[index] = TranscriptHistoryItem(id: existing.id, createdAt: existing.createdAt,
                                                                text: translated)
                saveHistory()
            }
            lastStatus = "Translation complete"
            if pending.shouldInsertExternally, !shouldSkipExternalInsertion(for: pending.targetApp) {
                await insert(translated, targetApp: pending.targetApp)
            } else {
                insertionStatus = "Translated transcript kept in the Flow2 window"
            }
        } catch {
            guard pendingTranslation?.historyItemID == pending.historyItemID else { return }
            preview.model.note = "Retry failed. Original saved."
            lastStatus = "Translation failed. Original saved; nothing inserted."
            appendLog("Translation retry failed: \(error.localizedDescription)")
        }
    }

    func dismissTranslationFailure() {
        discardPreview()
        lastStatus = "Translation dismissed. Original kept in history."
        insertionStatus = "Original transcript kept in the Flow2 window"
    }

    /// Every reshape leaves the panel showing something: the new text, or the old text and a note
    /// saying why it did not change. Silently keeping the old wording would look like a dead button.
    private func reshapePreview(describedAs description: String,
                                using transform: @escaping (String, String) async throws -> String) async {
        let apiKey = configuration.apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !apiKey.isEmpty else {
            preview.model.note = "Add an API key in Settings"
            return
        }

        let original = preview.model.text
        let sessionID = previewSessionID
        preview.model.isWorking = true
        preview.model.note = nil
        appendLog("Preview reshape started: \(description), \(original.count) chars")

        do {
            let reshaped = try await transform(original, apiKey)
            guard previewSessionID == sessionID else { return }
            preview.model.text = reshaped
            appendLog("Preview reshaped: \(description), \(reshaped.count) chars")
        } catch {
            guard previewSessionID == sessionID else { return }
            preview.model.note = "Could not reshape"
            appendLog("Preview reshape failed: \(error.localizedDescription)")
        }

        preview.model.isWorking = false
    }

    private func discardPreview() {
        previewSessionID = UUID()
        preview.hide()
        previewTargetApp = nil
        pendingTranslation = nil
    }

    /// History should hold what actually ended up in the document, so a rewrite replaces the entry
    /// rather than adding a second one next to it.
    private func replaceLatestHistoryText(with text: String) {
        guard let index = transcriptHistory.firstIndex(where: { !$0.isFailedRecording }) else { return }

        let existing = transcriptHistory[index]
        transcriptHistory[index] = TranscriptHistoryItem(id: existing.id, createdAt: existing.createdAt, text: text)
        saveHistory()
    }

    /// A retried recording has no duration to report — the recorder that measured it is long gone —
    /// so it contributes its words but, at zero seconds, falls below the threshold for the rate.
    private func recordStatistics(spokenText: String, duration: TimeInterval?, mode: DictationMode) {
        let words = WordCount.of(spokenText)
        guard words > 0 else { return }

        let record = DictationRecord(at: Date(), seconds: duration ?? 0, words: words, mode: mode)
        statisticsRecords.append(record)
        statistics = DictationStatistics(records: statisticsRecords)

        do {
            try statisticsStore.append(record)
        } catch {
            appendLog("Statistics save failed: \(error.localizedDescription)")
        }
    }

    private func insertFailedHistoryItem(fileURL: URL, reason: String) {
        transcriptHistory.insert(TranscriptHistoryItem.failedRecording(fileURL: fileURL, reason: reason), at: 0)
        trimHistory()
        saveHistory()
        appendLog("Saved failed recording for manual retry: \(fileURL.lastPathComponent)")
    }

    private func updateFailedHistoryItem(_ id: UUID, fileURL: URL, reason: String) {
        guard let index = transcriptHistory.firstIndex(where: { $0.id == id }) else { return }
        transcriptHistory[index] = TranscriptHistoryItem.failedRecording(fileURL: fileURL, reason: reason, id: id, createdAt: transcriptHistory[index].createdAt)
        saveHistory()
    }

    private func appendLog(_ message: String) {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        let line = "\(formatter.string(from: Date()))  \(message)"
        debugLog.insert(line, at: 0)
        if debugLog.count > 20 {
            debugLog.removeLast(debugLog.count - 20)
        }
    }

    private func addTranscriptToHistory(_ text: String) {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }

        transcriptHistory.insert(TranscriptHistoryItem(text: trimmed), at: 0)
        trimHistory()
        saveHistory()
    }

    /// Drops the oldest entries past the cap, taking any recording they were still holding with them.
    private func trimHistory() {
        let overflow = transcriptHistory.count - Self.maxHistoryItems
        guard overflow > 0 else { return }

        let dropped = transcriptHistory.suffix(overflow)
        transcriptHistory.removeLast(overflow)
        dropped.forEach(discardRecording(for:))
    }

    private func discardRecording(for item: TranscriptHistoryItem) {
        guard let path = item.failedRecordingFilePath else { return }
        RecordingFileStore.delete(at: URL(fileURLWithPath: path))
    }

    /// Clears recordings left behind by earlier versions, crashes, or force quits. Only entries still
    /// offering `Retry` are kept, so a run that ends normally leaves nothing on disk.
    func pruneOrphanedRecordings() {
        guard canStartRecording && !isBusy else { return }

        let retainedPaths = Set(transcriptHistory.compactMap(\.failedRecordingFilePath))
        let removed = RecordingFileStore.pruneOrphans(keeping: retainedPaths)
        guard removed.count > 0 else { return }

        let freed = ByteCountFormatter.string(fromByteCount: removed.bytes, countStyle: .file)
        appendLog("Removed \(removed.count) orphaned recording(s), freed \(freed)")
    }

    private func saveHistory() {
        do {
            try historyStore.save(transcriptHistory)
        } catch {
            appendLog("History save failed: \(error.localizedDescription)")
        }
    }

    private func syncLaunchAtLoginFromSystem() async {
        var next = configuration
        next.launchAtLogin = launchAtLoginService.currentValue()
        configuration = next
    }

    private func translationRequest(for text: String, configuration: AppConfiguration) -> TranslationRequest {
        // Failed recordings carry no text and would arrive as blank numbered lines of context.
        let previousMessages = transcriptHistory
            .lazy
            .filter { !$0.isFailedRecording }
            .prefix(8)
            .map(\.text)
            .reversed()

        let sourceLanguage = configuration.translationSourceLanguage
        let targetLanguage = configuration.translationTargetLanguage
        appendLog("Translation started: previousMessages=\(previousMessages.count), model=\(configuration.translationModel.rawValue), from=\(sourceLanguage?.displayName ?? "any"), to=\(targetLanguage.displayName)")

        return TranslationRequest(text: text, previousMessages: Array(previousMessages),
                                  preferredTerms: configuration.preferredTerms,
                                  model: configuration.translationModel.rawValue,
                                  sourceLanguage: sourceLanguage, targetLanguage: targetLanguage)
    }

    private func shouldSkipExternalInsertion(for targetApp: NSRunningApplication?) -> Bool {
        guard let targetApp else { return false }
        return targetApp.processIdentifier == ProcessInfo.processInfo.processIdentifier
    }
}

@MainActor
final class RecordingLevelModel: ObservableObject {
    @Published fileprivate(set) var level: Float = 0

    /// Rises immediately but falls back gradually, so the meter tracks speech instead of flickering
    /// through every pause between syllables.
    fileprivate func apply(_ newLevel: Float) {
        level = max(newLevel, level * 0.82)
    }

    fileprivate func reset() {
        level = 0
    }
}

@MainActor
final class RecordingIndicatorController {
    private static let meteringInterval = Duration.milliseconds(50)

    private static let tapGracePeriod = Duration.milliseconds(300)
    private static let busyNoticeDuration = Duration.milliseconds(1100)

    private var panel: NSPanel?
    private let levelModel = RecordingLevelModel()
    private var meteringTask: Task<Void, Never>?
    private var dismissTask: Task<Void, Never>?

    var isShowing: Bool { panel?.isVisible == true }

    func show(
        mode: DictationMode,
        sourceLanguage: TranslationLanguage?,
        targetLanguage: TranslationLanguage,
        level: @escaping @MainActor () -> Float
    ) {
        let panel = panel ?? makePanel()
        self.panel = panel
        dismissTask?.cancel()
        dismissTask = nil
        levelModel.reset()
        let view = RecordingIndicatorView(mode: mode, sourceLanguage: sourceLanguage,
                                          targetLanguage: targetLanguage, levelModel: levelModel)
        if let host = panel.contentView as? NSHostingView<RecordingIndicatorView> {
            host.rootView = view
        } else {
            panel.contentView = NSHostingView(rootView: view)
        }
        if !panel.isVisible {
            position(panel)
            panel.orderFrontRegardless()
        }
        panel.displayIfNeeded()

        meteringTask?.cancel()
        meteringTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.levelModel.apply(level())
                try? await Task.sleep(for: Self.meteringInterval)
            }
        }
    }

    /// Shows, briefly, that a shortcut arrived while Flow2 was still working — and what it is doing.
    func showBusy(message: String) {
        meteringTask?.cancel()
        meteringTask = nil

        let panel = panel ?? makePanel()
        self.panel = panel
        panel.contentView = NSHostingView(rootView: BusyIndicatorView(message: message))
        position(panel)
        panel.orderFrontRegardless()

        dismiss(after: Self.busyNoticeDuration)
    }

    /// Keep the same panel on screen for a re-press, with the microphone and meter stopped.
    func lingerAfterTap() {
        meteringTask?.cancel()
        meteringTask = nil
        levelModel.reset()
        dismiss(after: Self.tapGracePeriod)
    }

    private func dismiss(after duration: Duration) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            self?.hide()
        }
    }

    func hide() {
        meteringTask?.cancel()
        meteringTask = nil
        dismissTask?.cancel()
        dismissTask = nil
        levelModel.reset()
        panel?.orderOut(nil)
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 132, height: 132),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient]
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.ignoresMouseEvents = true
        return panel
    }

    private func position(_ panel: NSPanel) {
        guard let screen = NSScreen.main ?? NSScreen.screens.first else { return }
        let visibleFrame = screen.visibleFrame
        let x = visibleFrame.midX - (panel.frame.width / 2)
        let y = visibleFrame.midY - (panel.frame.height / 2)
        panel.setFrameOrigin(NSPoint(x: x, y: y))
    }
}

/// Spells out what this recording will produce. Which shortcut was pressed is the only thing that
/// decides it, and that is easy to get wrong mid-sentence.
/// The crossed-out microphone is the point: Flow2 is awake and working, but it is not listening,
/// so anything said right now is not being captured.
private struct BusyIndicatorView: View {
    let message: String

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.82))

            VStack(spacing: 8) {
                Image(systemName: "mic.slash.fill")
                    .font(.system(size: 34, weight: .semibold))

                Text(message.uppercased())
                    .font(.system(size: 10, weight: .bold))
                    .kerning(0.5)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            .padding(.horizontal, 16)
        }
        .frame(width: 132, height: 132)
        .overlay {
            Circle()
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        }
    }
}

private struct RecordingIndicatorView: View {
    private static let meterWidth: CGFloat = 74

    let mode: DictationMode
    let sourceLanguage: TranslationLanguage?
    let targetLanguage: TranslationLanguage
    @ObservedObject var levelModel: RecordingLevelModel

    var body: some View {
        ZStack {
            Circle()
                .fill(Color.black.opacity(0.82))

            VStack(spacing: 8) {
                Image(systemName: "mic.fill")
                    .font(.system(size: 34, weight: .semibold))

                levelMeter

                Text(caption)
                    .font(.system(size: mode == .translate ? 13 : 9, weight: .bold))
                    .kerning(0.5)
            }
            .foregroundStyle(.white)
        }
        .frame(width: 132, height: 132)
        .overlay {
            Circle()
                .stroke(Color.white.opacity(0.14), lineWidth: 1)
        }
    }

    /// A dead microphone and a silent room look the same on a static icon. The meter is the one
    /// thing here that proves audio is actually arriving.
    private var levelMeter: some View {
        ZStack(alignment: .leading) {
            Capsule()
                .fill(Color.white.opacity(0.2))
                .frame(width: Self.meterWidth, height: 4)

            Capsule()
                .fill(Color.white)
                .frame(width: Self.meterWidth * CGFloat(levelModel.level), height: 4)
        }
        .animation(.linear(duration: 0.06), value: levelModel.level)
    }

    private var caption: String {
        switch mode {
        case .dictate:
            return "AS SPOKEN"
        case .translate:
            return "\(sourceLanguage?.shortCode ?? "ANY") → \(targetLanguage.shortCode)"
        case .smart:
            return "PREVIEW"
        }
    }
}

enum LaunchAtLoginError: LocalizedError {
    case unsupported

    var errorDescription: String? {
        switch self {
        case .unsupported:
            return "Launch at login is unavailable on this macOS version."
        }
    }
}

@MainActor
final class LaunchAtLoginService {
    func currentValue() -> Bool {
        if #available(macOS 13.0, *) {
            return SMAppService.mainApp.status == .enabled
        } else {
            return false
        }
    }

    func setEnabled(_ enabled: Bool) throws {
        guard #available(macOS 13.0, *) else {
            throw LaunchAtLoginError.unsupported
        }

        if enabled {
            try SMAppService.mainApp.register()
        } else {
            try SMAppService.mainApp.unregister()
        }
    }
}

final class TranscriptHistoryStore {
    private let fileURL: URL

    init(fileURL: URL = AppStoragePaths.baseDirectory.appendingPathComponent("history.json")) {
        self.fileURL = fileURL
    }

    func load() throws -> [TranscriptHistoryItem] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            return []
        }

        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode([TranscriptHistoryItem].self, from: data)
    }

    func save(_ history: [TranscriptHistoryItem]) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(history)
        try data.write(to: fileURL, options: Data.WritingOptions.atomic)
    }
}

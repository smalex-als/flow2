import AVFoundation
import Foundation

enum AudioRecorderError: LocalizedError {
    case microphonePermissionDenied
    case recorderCreationFailed
    case noActiveRecording
    case recordingFinalizationFailed
    case recordingTooShort

    var errorDescription: String? {
        switch self {
        case .microphonePermissionDenied:
            return "Microphone permission was denied."
        case .recorderCreationFailed:
            return "Could not create an audio recorder."
        case .noActiveRecording:
            return "There is no active recording."
        case .recordingFinalizationFailed:
            return "The recording could not be finalized."
        case .recordingTooShort:
            return "The recording was too short to transcribe."
        }
    }
}

/// Owns the on-disk lifetime of recorded audio. A recording is only kept while something can still
/// consume it: until transcription succeeds, or until the failed-recording entry offering `Retry`
/// is gone from history.
enum RecordingFileStore {
    static let directory: URL = {
        let base = AppStoragePaths.baseDirectory.appendingPathComponent("Recordings", isDirectory: true)
        try? FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        return base
    }()

    static func delete(at url: URL) {
        try? FileManager.default.removeItem(at: url)
    }

    /// Deletes every recording no history entry can still retry, including leftovers from earlier
    /// runs that crashed or were killed mid-flow.
    @discardableResult
    static func pruneOrphans(keeping retainedPaths: Set<String>) -> (count: Int, bytes: Int64) {
        let contents = (try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        )) ?? []

        var count = 0
        var bytes: Int64 = 0

        for url in contents where !retainedPaths.contains(url.path) {
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]))?.fileSize ?? 0
            do {
                try FileManager.default.removeItem(at: url)
                count += 1
                bytes += Int64(size)
            } catch {
                continue
            }
        }

        return (count, bytes)
    }
}

/// Whether Flow2 may use the microphone, in the three states that call for different UI: one that
/// can still be asked for, one that can only be changed in System Settings, and one that is fine.
enum MicrophoneAccess {
    case granted
    case notRequested
    case denied

    var summary: String {
        switch self {
        case .granted:
            return "Microphone allowed"
        case .notRequested:
            return "Not requested yet"
        case .denied:
            return "Microphone denied"
        }
    }
}

/// A finished recording and how long it ran. The duration is measured from the moment the shortcut
/// went down, so it includes whatever silence the user left at each end.
struct FinishedRecording {
    let fileURL: URL
    let duration: TimeInterval
}

@MainActor
protocol RecordingAudio: AnyObject {
    var currentDuration: TimeInterval { get }
    func start() async throws -> URL
    func currentLevel() -> Float
    func stop() async throws -> FinishedRecording
    func discard()
}

@MainActor
final class AudioRecorder: NSObject, AVAudioRecorderDelegate, RecordingAudio {
    /// Measured on this machine: an idle room sits near -38 dB and speech peaks near -7 dB. A -45 dB
    /// floor leaves room tone as a visible sliver rather than a half-full bar, so the meter still
    /// proves the microphone is live but only speech moves it far.
    nonisolated private static let silenceFloorDecibels: Float = -45

    private var recorder: AVAudioRecorder?
    private var currentFileURL: URL?
    private var finishContinuation: CheckedContinuation<Bool, Never>?

    var currentDuration: TimeInterval { recorder?.currentTime ?? 0 }

    func start() async throws -> URL {
        let granted = await Self.ensureMicrophonePermission()
        guard granted else {
            throw AudioRecorderError.microphonePermissionDenied
        }

        let fileURL = RecordingFileStore.directory
            .appendingPathComponent("recording-\(UUID().uuidString).m4a")

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 16_000,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 48_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        let recorder = try AVAudioRecorder(url: fileURL, settings: settings)
        recorder.delegate = self
        recorder.isMeteringEnabled = true
        recorder.prepareToRecord()
        guard recorder.record() else {
            throw AudioRecorderError.recorderCreationFailed
        }

        self.recorder = recorder
        self.currentFileURL = fileURL
        return fileURL
    }

    /// Current input loudness as `0...1`, or `0` when nothing is being recorded.
    ///
    /// `averagePower` is in decibels, where silence sits near -160 and speech spends most of its
    /// time in the top 55 dB. Mapping that window linearly keeps normal speech in the middle of the
    /// range instead of pinning the meter to either end.
    func currentLevel() -> Float {
        guard let recorder, recorder.isRecording else { return 0 }

        recorder.updateMeters()
        return Self.normalizedLevel(decibels: recorder.averagePower(forChannel: 0))
    }

    /// Pure arithmetic, deliberately free of the recorder's isolation so it can be reasoned about
    /// — and tested — without an audio session.
    nonisolated static func normalizedLevel(decibels: Float) -> Float {
        guard decibels > silenceFloorDecibels else { return 0 }
        return min(1, (decibels - silenceFloorDecibels) / -silenceFloorDecibels)
    }

    /// A cancelled take must never finish a later take's continuation.
    func discard() {
        recorder?.delegate = nil
        recorder?.stop()
        recorder = nil
        if let currentFileURL { RecordingFileStore.delete(at: currentFileURL) }
        currentFileURL = nil
    }

    func stop() async throws -> FinishedRecording {
        guard let recorder, let currentFileURL else {
            throw AudioRecorderError.noActiveRecording
        }

        let duration = recorder.currentTime
        guard duration >= 0.15 else {
            discard()
            throw AudioRecorderError.recordingTooShort
        }

        let finished = await withCheckedContinuation { continuation in
            finishContinuation = continuation
            recorder.stop()
        }

        self.recorder = nil
        self.currentFileURL = nil

        guard finished else {
            throw AudioRecorderError.recordingFinalizationFailed
        }

        return FinishedRecording(fileURL: currentFileURL, duration: duration)
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let finishedID = ObjectIdentifier(recorder)
        Task { @MainActor in
            guard let current = self.recorder, ObjectIdentifier(current) == finishedID else { return }
            finishContinuation?.resume(returning: flag)
            finishContinuation = nil
        }
    }

    nonisolated static func currentMicrophoneAccess() -> MicrophoneAccess {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return .granted
        case .notDetermined:
            return .notRequested
        case .denied, .restricted:
            return .denied
        @unknown default:
            return .denied
        }
    }

    /// The system prompt only ever appears once. After that the answer can only be changed in
    /// System Settings, which is why the UI has to tell those two states apart.
    @discardableResult
    static func ensureMicrophonePermission() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        case .denied, .restricted:
            return false
        @unknown default:
            return false
        }
    }
}

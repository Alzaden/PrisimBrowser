import AVFoundation
import Foundation
import Speech
import UIKit

/// Handles hands-free and push-to-talk voice input using Apple's SFSpeechRecognizer and AVAudioEngine.
@MainActor
final class SpeechRecognizerManager: ObservableObject {
    @Published var isRecording: Bool = false
    @Published var transcript: String = ""
    @Published var errorMessage: String?

    private let speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: "en-US")) ?? SFSpeechRecognizer()
    private let audioEngine = AVAudioEngine()
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var isStoppingIntentionally = false
    /// The audio session's setup before voice input took it over (nil when voice input doesn't hold it), so stopping
    /// puts it back: left in `.playAndRecord` / `.measurement`, page audio played through the voice-processing path
    /// and Background Keep-Alive found a category it had to replace.
    private var savedAudioSession: (category: AVAudioSession.Category, mode: AVAudioSession.Mode,
                                    options: AVAudioSession.CategoryOptions)?
    /// Bumped by every start and stop. A start that finished its permission prompts after a stop (push-to-talk
    /// released early) bails out, and a cancelled task's late error/final callback can't stop the newer session.
    private var sessionGeneration = 0
    /// Lives as long as the manager (owned by `BrowserView` for the app's lifetime); the block holds `self` weakly.
    private var backgroundObserver: NSObjectProtocol?

    init() {
        // The app has the `audio` background mode, so the mic tap would keep recording after the app leaves the
        // screen. Voice input never continues in the background.
        backgroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.stopRecording() }
        }
    }

    func toggleRecording(onTranscriptUpdate: @escaping (String) -> Void) {
        if isRecording {
            stopRecording()
        } else {
            Task {
                await startRecording(onTranscriptUpdate: onTranscriptUpdate)
            }
        }
    }

    func startRecording(onTranscriptUpdate: @escaping (String) -> Void) async {
        errorMessage = nil
        sessionGeneration &+= 1
        let generation = sessionGeneration

        let speechAuthorized = await requestSpeechPermission()
        guard generation == sessionGeneration else { return }
        guard speechAuthorized else {
            errorMessage = "Speech recognition permission denied. Enable it in Settings."
            return
        }

        let micAuthorized = await requestMicrophonePermission()
        guard generation == sessionGeneration else { return }
        guard micAuthorized else {
            errorMessage = "Microphone permission denied. Enable it in Settings."
            return
        }

        guard let speechRecognizer, speechRecognizer.isAvailable else {
            errorMessage = "Speech recognizer is currently unavailable on this device."
            return
        }

        tearDown()
        isStoppingIntentionally = false

        do {
            let audioSession = AVAudioSession.sharedInstance()
            if savedAudioSession == nil {
                savedAudioSession = (audioSession.category, audioSession.mode, audioSession.categoryOptions)
            }
            try audioSession.setCategory(.playAndRecord, mode: .measurement, options: [.duckOthers, .defaultToSpeaker, .allowBluetoothHFP])
            try audioSession.setActive(true, options: .notifyOthersOnDeactivation)

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if #available(iOS 16.0, *) { request.addsPunctuation = true }
            self.recognitionRequest = request

            let inputNode = audioEngine.inputNode
            let inputFormat = inputNode.inputFormat(forBus: 0)
            let recordingFormat = (inputFormat.channelCount > 0 && inputFormat.sampleRate > 0)
                ? inputFormat
                : inputNode.outputFormat(forBus: 0)

            guard recordingFormat.channelCount > 0, recordingFormat.sampleRate > 0 else {
                errorMessage = "No active microphone input available."
                stopRecording()
                return
            }

            inputNode.removeTap(onBus: 0)
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: recordingFormat) { [weak request] buffer, _ in
                request?.append(buffer)
            }

            audioEngine.prepare()
            try audioEngine.start()
            isRecording = true

            recognitionTask = speechRecognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    // A callback from a task this manager already cancelled (stop, or a newer start) is stale.
                    guard let self, generation == self.sessionGeneration else { return }
                    if let result {
                        let text = result.bestTranscription.formattedString
                        self.transcript = text
                        onTranscriptUpdate(text)
                    }
                    if let error {
                        let nsErr = error as NSError
                        // Ignore intentional cancellation errors (216 / 301)
                        if !self.isStoppingIntentionally && nsErr.code != 216 && nsErr.code != 301 {
                            if error.localizedDescription.localizedCaseInsensitiveContains("initialize recognizer") {
                                self.errorMessage = "Speech recognizer unavailable (enable Dictation in iOS Settings, or test on a physical iPhone)."
                            } else {
                                self.errorMessage = error.localizedDescription
                            }
                        }
                        self.stopRecording()
                    } else if result?.isFinal ?? false {
                        self.stopRecording()
                    }
                }
            }
        } catch {
            errorMessage = "Could not start audio recording: \(error.localizedDescription)"
            stopRecording()
        }
    }

    func stopRecording() {
        sessionGeneration &+= 1
        tearDown()
    }

    /// Releases the mic, tap, request and task, and hands back the audio session (without invalidating a start).
    private func tearDown() {
        isStoppingIntentionally = true
        if audioEngine.isRunning {
            audioEngine.stop()
        }
        // Also after a failed `audioEngine.start()`, whose tap was installed but never removed.
        if recognitionRequest != nil {
            audioEngine.inputNode.removeTap(onBus: 0)
        }
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil

        if isRecording {
            isRecording = false
        }
        // Only a session voice input set up is handed back. `stopRecording()` also runs before every start and on
        // errors; deactivating unconditionally there interrupted media a page was playing.
        guard let saved = savedAudioSession else { return }
        savedAudioSession = nil
        let session = AVAudioSession.sharedInstance()
        try? session.setActive(false, options: .notifyOthersOnDeactivation)
        try? session.setCategory(saved.category, mode: saved.mode, options: saved.options)
    }

    private func requestSpeechPermission() async -> Bool {
        await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { status in
                continuation.resume(returning: status == .authorized)
            }
        }
    }

    private func requestMicrophonePermission() async -> Bool {
        await withCheckedContinuation { continuation in
            AVAudioSession.sharedInstance().requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
    }
}

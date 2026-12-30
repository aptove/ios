import Foundation
import AVFoundation
import Speech
import os

enum RecordingState {
    case idle
    case requestingPermission
    case recording
    case paused
    case processing
    case error(String)

    var isActiveRecording: Bool {
        switch self {
        case .recording, .paused: return true
        default: return false
        }
    }
}

@MainActor
class VoiceInputViewModel: ObservableObject {
    @Published var recordingState: RecordingState = .idle
    @Published var waveformSamples: [Float] = Array(repeating: 0, count: 40)
    @Published var elapsedSeconds: Int = 0
    @Published var onDeviceUnavailable: Bool = false

    var onTranscriptReady: ((String) -> Void)?
    /// Fires on each non-empty partial recognition result. Used by hands-free for barge-in detection.
    var onPartialTranscript: ((String) -> Void)?

    /// When true, skip audio session deactivation on stop (hands-free keeps session alive between turns).
    var skipAudioSessionDeactivation: Bool = false
    /// When true, skip audio session activation on start (coordinator manages the session category).
    var skipAudioSessionActivation: Bool = false
    /// Allows coordinator to intercept recognition errors (e.g. timeout code 209).
    var onRecognitionError: ((Error) -> Void)?
    /// When set (seconds), auto-calls stopRecording() after this much silence following speech.
    /// Used by hands-free mode so the user doesn't need to tap a button.
    var autoStopSilenceInterval: TimeInterval? = nil

    private var audioEngine: AVAudioEngine?
    private var recognitionRequest: SFSpeechAudioBufferRecognitionRequest?
    private var recognitionTask: SFSpeechRecognitionTask?
    private var speechRecognizer: SFSpeechRecognizer? = SFSpeechRecognizer(locale: Locale.current)
    private var silenceTimer: Timer?
    private var hasReceivedSpeech = false
    private var lastPartialTranscript: String = ""

    func updateLocale(_ identifier: String) {
        speechRecognizer = SFSpeechRecognizer(locale: Locale(identifier: identifier))
    }
    private var recordingTimer: Timer?

    func startRecording() {
        recordingState = .requestingPermission

        SFSpeechRecognizer.requestAuthorization { [weak self] authStatus in
            Task { @MainActor in
                guard let self = self else { return }
                switch authStatus {
                case .authorized:
                    self.requestMicrophonePermission()
                default:
                    self.recordingState = .error("Speech recognition permission denied")
                }
            }
        }
    }

    private func requestMicrophonePermission() {
        AVAudioApplication.requestRecordPermission { [weak self] granted in
            Task { @MainActor in
                guard let self = self else { return }
                if granted {
                    await self.beginRecording()
                } else {
                    self.recordingState = .error("Microphone permission denied")
                }
            }
        }
    }

    // Runs AVAudioSession setup off the main actor to avoid UI stalls.
    nonisolated private static func activateAudioSession() async throws {
        let audioSession = AVAudioSession.sharedInstance()
        try audioSession.setCategory(.record, mode: .measurement, options: .duckOthers)
        try audioSession.setActive(true, options: .notifyOthersOnDeactivation)
    }

    private func beginRecording() async {
        elapsedSeconds = 0
        waveformSamples = Array(repeating: 0, count: 40)
        recordingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            DispatchQueue.main.async { self?.elapsedSeconds += 1 }
        }
        do {
            if !skipAudioSessionActivation {
                try await Self.activateAudioSession()
            }

            let audioSession = AVAudioSession.sharedInstance()
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(handleAudioSessionInterruption),
                name: AVAudioSession.interruptionNotification,
                object: audioSession
            )

            let engine = AVAudioEngine()
            audioEngine = engine

            let request = SFSpeechAudioBufferRecognitionRequest()
            request.shouldReportPartialResults = true
            if speechRecognizer?.supportsOnDeviceRecognition == true {
                request.requiresOnDeviceRecognition = true
                onDeviceUnavailable = false
            } else {
                onDeviceUnavailable = true
            }
            recognitionRequest = request

            let inputNode = engine.inputNode
            // Use nil format to let AVAudioEngine pick the native hardware format.
            // Explicitly querying outputFormat(forBus:0) can return an invalid format
            // (0 sample rate) when the audio session category was changed externally
            // (e.g. hands-free .playAndRecord mode).
            inputNode.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak self] buffer, _ in
                request.append(buffer)
                guard let channelData = buffer.floatChannelData?[0] else { return }
                let frameLen = Int(buffer.frameLength)
                let rms = sqrt((0..<frameLen).reduce(0.0) { $0 + channelData[$1] * channelData[$1] } / Float(frameLen))
                let level = min(rms * 15, 1.0)
                DispatchQueue.main.async {
                    self?.waveformSamples.removeFirst()
                    self?.waveformSamples.append(level)
                }
            }

            engine.prepare()
            try engine.start()

            guard let recognizer = speechRecognizer, recognizer.isAvailable else {
                recordingState = .error("Speech recognizer not available")
                return
            }

            recognitionTask = recognizer.recognitionTask(with: request) { [weak self] result, error in
                Task { @MainActor in
                    guard let self = self else { return }

                    if let error = error {
                        Logger.handsFree.error("Recognition error: \(error.localizedDescription) (domain=\((error as NSError).domain) code=\((error as NSError).code))")
                        // Ignore cancellation errors (happen when stopRecording is called)
                        let nsError = error as NSError
                        if nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 216 {
                            return
                        }
                        // Let coordinator handle errors (e.g. timeout restart)
                        if let handler = self.onRecognitionError {
                            self.stopEngine()
                            handler(error)
                            return
                        }
                        self.stopEngine()
                        self.recordingState = .error(error.localizedDescription)
                        return
                    }

                    if let result = result {
                        let text = result.bestTranscription.formattedString
                        Logger.handsFree.debug("Recognition result (isFinal=\(result.isFinal)): \"\(text)\"")

                        if !result.isFinal {
                            // Track last non-empty partial for fallback
                            if !text.isEmpty {
                                self.lastPartialTranscript = text
                                self.onPartialTranscript?(text)
                            }
                            // Reset silence timer for auto-stop
                            if let interval = self.autoStopSilenceInterval {
                                self.hasReceivedSpeech = !text.isEmpty
                                self.silenceTimer?.invalidate()
                                if self.hasReceivedSpeech {
                                    self.silenceTimer = Timer.scheduledTimer(withTimeInterval: interval, repeats: false) { [weak self] _ in
                                        DispatchQueue.main.async { self?.stopRecording() }
                                    }
                                }
                            }
                        } else {
                            // isFinal — use last partial as fallback if final is empty
                            let transcript = text.isEmpty ? self.lastPartialTranscript : text
                            self.stopEngine()
                            self.onTranscriptReady?(transcript)
                        }
                    }
                }
            }

            recordingState = .recording
        } catch {
            stopEngine()
            recordingState = .error(error.localizedDescription)
        }
    }

    func pauseRecording() {
        guard case .recording = recordingState else { return }
        audioEngine?.pause()
        recordingTimer?.invalidate()
        recordingTimer = nil
        recordingState = .paused
    }

    func resumeRecording() {
        guard case .paused = recordingState else { return }
        do {
            try audioEngine?.start()
            recordingTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
                DispatchQueue.main.async { self?.elapsedSeconds += 1 }
            }
            recordingState = .recording
        } catch {
            stopEngine()
            recordingState = .error(error.localizedDescription)
        }
    }

    func stopRecording() {
        switch recordingState {
        case .recording, .paused:
            recordingState = .processing
            recognitionRequest?.endAudio()
            // recognitionTask will fire isFinal after endAudio
        default:
            return
        }
    }

    func cancelRecording() {
        stopEngine()
        recordingState = .idle
    }

    private func stopEngine() {
        onDeviceUnavailable = false
        recordingTimer?.invalidate()
        recordingTimer = nil
        silenceTimer?.invalidate()
        silenceTimer = nil
        hasReceivedSpeech = false
        lastPartialTranscript = ""
        audioEngine?.inputNode.removeTap(onBus: 0)
        audioEngine?.stop()
        audioEngine = nil
        recognitionRequest?.endAudio()
        recognitionRequest = nil
        recognitionTask?.cancel()
        recognitionTask = nil
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        if !skipAudioSessionDeactivation {
            Task.detached {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    @objc private func handleAudioSessionInterruption(notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        if type == .began {
            Task { @MainActor in
                self.stopEngine()
                self.recordingState = .error("Recording interrupted")
            }
        }
    }
}

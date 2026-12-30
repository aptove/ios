import Foundation
import AVFoundation
import Combine
import MediaPlayer
import os

enum HandsFreeState: Equatable {
    case idle
    case listening
    case processing
    case correcting
    case sending
    case speaking
    case paused
    case error(String)
}

@MainActor
class HandsFreeCoordinator: ObservableObject {
    @Published var state: HandsFreeState = .idle
    @Published var turnCount: Int = 0

    var isActive: Bool { state != .idle }

    private weak var chatViewModel: ChatViewModel?
    private weak var voiceInputViewModel: VoiceInputViewModel?
    private weak var agentManager: AgentManager?
    private var agentId: String?

    // Store original callbacks to restore on stop
    private var originalOnTranscriptReady: ((String) -> Void)?
    private var originalOnRecognitionError: ((Error) -> Void)?
    private var recordingStateCancellable: AnyCancellable?

    // Barge-in echo suppression: timestamp when TTS started speaking
    private var ttsStartTime: Date?

    // Streaming TTS: speak sentences as they arrive instead of waiting for full response
    private var streamBuffer = ""
    private var sentenceQueue: [String] = []
    private var isStreamingSpeech = false
    private var isTTSPlaying = false
    private var hasSpokenInCurrentStream = false

    private static let sentenceEndRegex = try! NSRegularExpression(pattern: "[.!?]\\s|\\n\\n")
    // Matches a sentence-ending punctuation at the very end of the buffer (no trailing whitespace needed)
    private static let bufferEndSentenceRegex = try! NSRegularExpression(pattern: "[a-zA-Z\\u00C0-\\u024F][.!?]$")

    // MARK: - Session lifecycle

    func startSession(
        agentId: String,
        chatViewModel: ChatViewModel,
        voiceInputViewModel: VoiceInputViewModel,
        agentManager: AgentManager
    ) {
        guard state == .idle else { return }

        self.agentId = agentId
        self.chatViewModel = chatViewModel
        self.voiceInputViewModel = voiceInputViewModel
        self.agentManager = agentManager
        self.turnCount = 0

        // Tell AgentManager to keep connection alive in background
        agentManager.isHandsFreeActive = true
        agentManager.handsFreeAgentId = agentId

        // Tell ChatViewModel to route streamed chunks and response completion to us
        chatViewModel.isHandsFreeMode = true
        chatViewModel.onStreamChunk = { [weak self] chunk in
            Task { @MainActor in self?.handleStreamChunk(chunk) }
        }
        chatViewModel.onResponseComplete = { [weak self] text in
            Task { @MainActor in self?.handleResponseComplete(text) }
        }

        // Configure voice input — keep session alive between turns
        originalOnTranscriptReady = voiceInputViewModel.onTranscriptReady
        originalOnRecognitionError = voiceInputViewModel.onRecognitionError
        voiceInputViewModel.skipAudioSessionDeactivation = true
        voiceInputViewModel.autoStopSilenceInterval = 2.0
        voiceInputViewModel.onRecognitionError = { [weak self] error in
            Task { @MainActor in self?.handleRecognitionError(error) }
        }

        // Configure TTS completion callback — routes through sentence handler
        // which plays the next queued sentence or finishes the turn
        SpeechSynthesisManager.shared.onSpeechFinished = { [weak self] in
            Task { @MainActor in self?.handleSentenceFinished() }
        }

        // Register for audio interruptions and route changes
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleInterruption),
            name: AVAudioSession.interruptionNotification, object: nil
        )
        NotificationCenter.default.addObserver(
            self, selector: #selector(handleRouteChange),
            name: AVAudioSession.routeChangeNotification, object: nil
        )

        Logger.handsFree.info("Starting hands-free session for agent \(agentId)")

        // Pre-activate .playAndRecord so TTS can start instantly without async delay.
        // The session stays active for the entire hands-free session.
        Task {
            await Self.activatePlayAndRecordSession()
            self.setupNowPlaying()
            self.beginListening()
        }
    }

    func stopSession() {
        let wasActive = isActive
        Logger.handsFree.info("Stopping hands-free session (wasActive: \(wasActive))")

        // Stop any in-progress recording or speech
        voiceInputViewModel?.cancelRecording()
        SpeechSynthesisManager.shared.stop()

        // Restore voice input state
        if let vm = voiceInputViewModel {
            vm.skipAudioSessionDeactivation = false
            vm.skipAudioSessionActivation = false
            vm.autoStopSilenceInterval = nil
            vm.onTranscriptReady = originalOnTranscriptReady
            vm.onRecognitionError = originalOnRecognitionError
            vm.onPartialTranscript = nil
            vm.recordingState = .idle
        }
        originalOnTranscriptReady = nil
        originalOnRecognitionError = nil
        recordingStateCancellable = nil

        // Restore ChatViewModel state
        if let cvm = chatViewModel {
            cvm.isHandsFreeMode = false
            cvm.onStreamChunk = nil
            cvm.onResponseComplete = nil
        }

        // Clear streaming state
        streamBuffer = ""
        sentenceQueue.removeAll()
        isStreamingSpeech = false
        isTTSPlaying = false
        hasSpokenInCurrentStream = false

        // Clear TTS callback
        SpeechSynthesisManager.shared.onSpeechFinished = nil

        // Clear AgentManager flags
        if let am = agentManager {
            am.isHandsFreeActive = false
            am.handsFreeAgentId = nil
        }

        // Tear down Now Playing
        teardownNowPlaying()

        // Remove observers
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.interruptionNotification, object: nil)
        NotificationCenter.default.removeObserver(self, name: AVAudioSession.routeChangeNotification, object: nil)

        // Deactivate audio session. Always safe to call — no-op if session wasn't active.
        // Session may have been activated for AVSpeechSynthesizer (iOS) or for barge-in
        // mic input with headphones (Mac Catalyst).
        if wasActive {
            Task.detached {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }

        state = .idle
        ttsStartTime = nil
        agentId = nil
        chatViewModel = nil
        voiceInputViewModel = nil
        agentManager = nil
    }

    func pauseSession() {
        guard isActive, state != .paused else { return }
        Logger.handsFree.debug("Pausing hands-free session")
        voiceInputViewModel?.cancelRecording()
        SpeechSynthesisManager.shared.stop()
        state = .paused
        updateNowPlayingInfo()
    }

    func resumeSession() {
        guard state == .paused else { return }
        Logger.handsFree.debug("Resuming hands-free session")
        beginListening()
    }

    // MARK: - Conversation loop

    private func beginListening() {
        guard let vm = voiceInputViewModel else {
            Logger.handsFree.error("beginListening: voiceInputViewModel is nil — stopping")
            stopSession()
            return
        }

        state = .listening
        updateNowPlayingInfo()
        Logger.handsFree.debug("beginListening: starting speech recognition")

        // Show "Converting speech to text..." when voice VM enters .processing
        recordingStateCancellable = vm.$recordingState
            .sink { [weak self] recordingState in
                guard let self, self.state == .listening,
                      case .processing = recordingState else { return }
                self.state = .processing
                self.updateNowPlayingInfo()
            }

        vm.onPartialTranscript = nil
        // Audio session is pre-activated in startSession() — skip per-recording activation
        vm.skipAudioSessionActivation = true
        vm.onTranscriptReady = { [weak self] transcript in
            Logger.handsFree.debug("onTranscriptReady fired: \"\(transcript)\"")
            Task { @MainActor in self?.handleTranscript(transcript) }
        }
        vm.startRecording()
    }

    private func handleTranscript(_ text: String) {
        guard isActive, let cvm = chatViewModel else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            // Empty transcript — just listen again
            beginListening()
            return
        }

        Logger.handsFree.debug("Transcript: \(trimmed)")

        let correctionEnabled = UserDefaults.standard.bool(forKey: "isVoiceCorrectionEnabled")
        if correctionEnabled {
            state = .correcting
            updateNowPlayingInfo()
            Task {
                await cvm.sendVoiceCorrectionRequest(trimmed)
                guard self.isActive else { return }
                let corrected = cvm.voiceCorrectedText ?? trimmed
                cvm.voiceCorrectedText = nil
                self.sendMessage(corrected)
            }
        } else {
            sendMessage(trimmed)
        }
    }

    private func sendMessage(_ text: String) {
        guard let cvm = chatViewModel else { return }
        state = .sending
        updateNowPlayingInfo()
        Logger.handsFree.debug("Sending: \(text)")
        Task {
            await cvm.sendMessage(text)
        }
    }

    // MARK: - Streaming TTS

    /// Called for each streamed chunk from ChatViewModel. Accumulates text, extracts
    /// complete sentences, and starts speaking them immediately — so TTS begins while
    /// the response is still streaming rather than waiting for the full response.
    private func handleStreamChunk(_ chunk: String) {
        guard isActive else { return }
        if !isStreamingSpeech {
            isStreamingSpeech = true
            streamBuffer = ""
            sentenceQueue.removeAll()
            hasSpokenInCurrentStream = false
        }
        streamBuffer += chunk
        extractCompleteSentences()

        // Check if the buffer ends with a complete sentence (e.g. "Hello." with no trailing space).
        // This handles single-sentence responses where the mid-stream regex won't match.
        if sentenceQueue.isEmpty && !streamBuffer.isEmpty {
            let ns = streamBuffer as NSString
            if Self.bufferEndSentenceRegex.firstMatch(in: streamBuffer, range: NSRange(location: 0, length: ns.length)) != nil {
                let sentence = streamBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                streamBuffer = ""
                if !sentence.isEmpty {
                    sentenceQueue.append(sentence)
                }
            }
        }

        // Eager flush: if we haven't spoken yet and have 5+ words, start speaking
        // immediately instead of waiting for a sentence boundary. This reduces the
        // perceived delay between text appearing in chat and TTS starting.
        if sentenceQueue.isEmpty && !hasSpokenInCurrentStream && !streamBuffer.isEmpty {
            let wordCount = streamBuffer.split(separator: " ").count
            if wordCount >= 5 {
                let text = streamBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
                streamBuffer = ""
                if !text.isEmpty {
                    sentenceQueue.append(text)
                }
            }
        }

        if !isTTSPlaying && !sentenceQueue.isEmpty {
            speakNextSentence(isFirst: true)
        }
    }

    /// Called when the full response has been received. Flushes any remaining buffered
    /// text and signals that no more chunks will arrive.
    private func handleResponseComplete(_ text: String) {
        guard isActive else { return }

        // Flush remaining buffer as the final sentence
        let remaining = streamBuffer.trimmingCharacters(in: .whitespacesAndNewlines)
        streamBuffer = ""
        if !remaining.isEmpty {
            sentenceQueue.append(remaining)
        }
        isStreamingSpeech = false

        if !isTTSPlaying {
            if !sentenceQueue.isEmpty {
                // Streaming didn't produce any complete sentences (short response)
                // — start speaking now
                speakNextSentence(isFirst: true)
            } else {
                // Nothing to speak (empty response or everything already spoken)
                handleTTSComplete()
            }
        }
        // else: TTS is playing; handleSentenceFinished will handle the rest
    }

    private func extractCompleteSentences() {
        while true {
            let ns = streamBuffer as NSString
            guard let match = Self.sentenceEndRegex.firstMatch(
                in: streamBuffer,
                range: NSRange(location: 0, length: ns.length)
            ) else { break }

            let splitAt = match.range.location + match.range.length
            let sentence = ns.substring(to: splitAt).trimmingCharacters(in: .whitespacesAndNewlines)
            streamBuffer = ns.substring(from: splitAt)
            if !sentence.isEmpty {
                sentenceQueue.append(sentence)
            }
        }
    }

    /// Speaks the next sentence from the queue. On first call, sets up state and barge-in.
    /// Audio session is already pre-activated in startSession() — no async delay here.
    private func speakNextSentence(isFirst: Bool) {
        guard !sentenceQueue.isEmpty else { return }
        let sentence = sentenceQueue.removeFirst()
        Logger.handsFree.debug("Speaking sentence (\(sentence.count) chars, queue: \(self.sentenceQueue.count) remaining)")

        if isFirst {
            state = .speaking
            updateNowPlayingInfo()
            ttsStartTime = Date()
        }

        SpeechSynthesisManager.shared.speak(sentence)
        isTTSPlaying = true
        hasSpokenInCurrentStream = true

        if isFirst && Self.isHeadphonesConnected() {
            startBargeInListening()
        }
    }

    /// Called when TTS finishes speaking one sentence. Plays the next queued sentence
    /// or, if streaming is done and the queue is empty, finishes the turn.
    private func handleSentenceFinished() {
        guard isActive else { return }
        isTTSPlaying = false

        if !sentenceQueue.isEmpty {
            speakNextSentence(isFirst: false)
        } else if !isStreamingSpeech {
            // All sentences spoken and streaming is done — turn complete
            handleTTSComplete()
        }
        // else: queue empty but still streaming — wait for more chunks
    }

    /// Returns true when audio output is routed through headphones or an external device,
    /// meaning the device microphone won't pick up TTS speaker output.
    nonisolated private static func isHeadphonesConnected() -> Bool {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        return outputs.contains { output in
            switch output.portType {
            case .headphones, .bluetoothA2DP, .bluetoothHFP, .bluetoothLE,
                 .airPlay, .carAudio:
                return true
            default:
                return false
            }
        }
    }

    /// Activates a .playAndRecord audio session for simultaneous TTS and mic input.
    nonisolated private static func activatePlayAndRecordSession() async {
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default,
                                    options: [.defaultToSpeaker, .allowBluetoothA2DP, .duckOthers])
            try session.setActive(true, options: .notifyOthersOnDeactivation)
        } catch {
            Logger.handsFree.error("Failed to activate .playAndRecord session: \(error.localizedDescription)")
        }
    }

    /// Start speech recognition during TTS so the user can interrupt by speaking.
    private func startBargeInListening() {
        guard let vm = voiceInputViewModel else { return }

        // Observe .processing state for banner update after barge-in
        recordingStateCancellable = vm.$recordingState
            .sink { [weak self] recordingState in
                guard let self, self.state == .listening,
                      case .processing = recordingState else { return }
                self.state = .processing
                self.updateNowPlayingInfo()
            }

        // Skip audio session activation — we already set .playAndRecord above
        vm.skipAudioSessionActivation = true

        vm.onPartialTranscript = { [weak self] partialText in
            guard let self, self.state == .speaking else { return }

            // Grace period: ignore partial transcripts in the first 1.5s after TTS starts.
            // AEC needs time to calibrate; early recognitions are likely echo artifacts.
            if let start = self.ttsStartTime, Date().timeIntervalSince(start) < 1.5 {
                Logger.handsFree.debug("Barge-in suppressed (grace period): \"\(partialText)\"")
                return
            }

            // Minimum length: require 3+ words to trigger barge-in.
            // Echo artifacts from AEC leakage tend to be short, fragmented text.
            let words = partialText.split(separator: " ")
            guard words.count >= 3 else {
                Logger.handsFree.debug("Barge-in suppressed (too short, \(words.count) words): \"\(partialText)\"")
                return
            }

            Logger.handsFree.debug("Barge-in detected: \"\(partialText)\" — stopping TTS")
            SpeechSynthesisManager.shared.stop()
            vm.onPartialTranscript = nil
            // Discard any queued sentences — the user is taking over
            self.sentenceQueue.removeAll()
            self.streamBuffer = ""
            self.isStreamingSpeech = false
            self.isTTSPlaying = false
            self.hasSpokenInCurrentStream = false
            self.state = .listening
            self.updateNowPlayingInfo()
            // Recognition continues — silence timer and onTranscriptReady handle the rest
        }

        vm.onTranscriptReady = { [weak self] transcript in
            Logger.handsFree.debug("onTranscriptReady fired: \"\(transcript)\"")
            Task { @MainActor in self?.handleTranscript(transcript) }
        }
        vm.startRecording()
    }

    private func handleTTSComplete() {
        guard isActive else { return }
        turnCount += 1
        Logger.handsFree.debug("Turn \(self.turnCount) complete — listening again")

        // If barge-in already started recognition, just update state
        if let vm = voiceInputViewModel, vm.recordingState.isActiveRecording {
            vm.onPartialTranscript = nil
            state = .listening
            updateNowPlayingInfo()
        } else {
            beginListening()
        }
    }

    // MARK: - Error handling

    private func handleRecognitionError(_ error: Error) {
        let nsError = error as NSError
        // Speech recognition timeout (~60s) — restart transparently
        if nsError.domain == "kAFAssistantErrorDomain" && nsError.code == 209 {
            Logger.handsFree.debug("Recognition timed out — restarting")
            beginListening()
            return
        }
        Logger.handsFree.error("Recognition error: \(error.localizedDescription)")
        state = .error(error.localizedDescription)
        updateNowPlayingInfo()
        // Auto-retry after a brief delay
        Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard self.state == .error(error.localizedDescription) else { return }
            self.beginListening()
        }
    }

    // MARK: - Audio interruptions

    @objc nonisolated private func handleInterruption(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let typeValue = userInfo[AVAudioSessionInterruptionTypeKey] as? UInt,
              let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }

        Task { @MainActor in
            if type == .began {
                Logger.handsFree.debug("Audio interrupted — pausing")
                self.pauseSession()
            } else if type == .ended {
                let options = userInfo[AVAudioSessionInterruptionOptionKey] as? UInt ?? 0
                if AVAudioSession.InterruptionOptions(rawValue: options).contains(.shouldResume) {
                    Logger.handsFree.debug("Interruption ended — resuming")
                    self.resumeSession()
                } else {
                    Logger.handsFree.debug("Interruption ended — not resumable, stopping")
                    self.stopSession()
                }
            }
        }
    }

    @objc nonisolated private func handleRouteChange(_ notification: Notification) {
        guard let userInfo = notification.userInfo,
              let reasonValue = userInfo[AVAudioSessionRouteChangeReasonKey] as? UInt,
              let reason = AVAudioSession.RouteChangeReason(rawValue: reasonValue) else { return }

        if reason == .oldDeviceUnavailable {
            Task { @MainActor in
                Logger.handsFree.debug("Audio route lost (headphones removed?) — pausing")
                self.pauseSession()
            }
        }
    }

    // MARK: - Now Playing / Lock Screen

    private func setupNowPlaying() {
        let commandCenter = MPRemoteCommandCenter.shared()

        commandCenter.pauseCommand.isEnabled = true
        commandCenter.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.pauseSession() }
            return .success
        }

        commandCenter.playCommand.isEnabled = true
        commandCenter.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.resumeSession() }
            return .success
        }

        commandCenter.togglePlayPauseCommand.isEnabled = true
        commandCenter.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in
                if let self {
                    if self.state == .paused {
                        self.resumeSession()
                    } else {
                        self.pauseSession()
                    }
                }
            }
            return .success
        }

        commandCenter.stopCommand.isEnabled = true
        commandCenter.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.stopSession() }
            return .success
        }

        updateNowPlayingInfo()
    }

    private func teardownNowPlaying() {
        let commandCenter = MPRemoteCommandCenter.shared()
        commandCenter.pauseCommand.isEnabled = false
        commandCenter.playCommand.isEnabled = false
        commandCenter.togglePlayPauseCommand.isEnabled = false
        commandCenter.stopCommand.isEnabled = false
        commandCenter.pauseCommand.removeTarget(nil)
        commandCenter.playCommand.removeTarget(nil)
        commandCenter.togglePlayPauseCommand.removeTarget(nil)
        commandCenter.stopCommand.removeTarget(nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    private func updateNowPlayingInfo() {
        let agentName = agentManager?.agents.first { $0.id == agentId }?.name ?? "Agent"
        var info = [String: Any]()
        info[MPMediaItemPropertyTitle] = agentName
        info[MPMediaItemPropertyArtist] = stateLabel
        info[MPNowPlayingInfoPropertyIsLiveStream] = true
        info[MPNowPlayingInfoPropertyPlaybackRate] = (state == .paused) ? 0.0 : 1.0
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    var stateLabel: String {
        switch state {
        case .idle: return ""
        case .listening: return String(localized: "hands_free_listening")
        case .processing: return String(localized: "hands_free_processing")
        case .correcting: return String(localized: "hands_free_correcting")
        case .sending: return String(localized: "hands_free_sending")
        case .speaking: return String(localized: "hands_free_speaking")
        case .paused: return String(localized: "hands_free_paused")
        case .error: return String(localized: "hands_free_error")
        }
    }
}

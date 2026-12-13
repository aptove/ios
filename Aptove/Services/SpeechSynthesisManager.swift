import Foundation
import AVFoundation
import os

final class SpeechSynthesisManager: NSObject, @unchecked Sendable, AVSpeechSynthesizerDelegate {
    static let shared = SpeechSynthesisManager()

    private let synthesizer = AVSpeechSynthesizer()

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        guard !text.isEmpty else { return }

        let voiceId = UserDefaults.standard.string(forKey: "ttsVoiceIdentifier")

        if synthesizer.isSpeaking {
            synthesizer.stopSpeaking(at: .immediate)
        }

        Task.detached { [weak self] in
            guard let self else { return }
            do {
                try await Self.activatePlaybackSession()
            } catch {
                Logger.chat.error("TTS: Failed to activate audio session: \(error.localizedDescription)")
                return
            }

            let voice: AVSpeechSynthesisVoice? = if let voiceId, !voiceId.isEmpty {
                AVSpeechSynthesisVoice(identifier: voiceId)
            } else {
                nil
            }

            await MainActor.run {
                let utterance = AVSpeechUtterance(string: text)
                utterance.voice = voice
                self.synthesizer.speak(utterance)
            }
        }
    }

    func stop() {
        guard synthesizer.isSpeaking else { return }
        synthesizer.stopSpeaking(at: .immediate)
    }

    nonisolated private static func activatePlaybackSession() async throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.duckOthers])
        try session.setActive(true, options: .notifyOthersOnDeactivation)
    }

    // MARK: - AVSpeechSynthesizerDelegate

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                           didFinish utterance: AVSpeechUtterance) {
        Task.detached {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

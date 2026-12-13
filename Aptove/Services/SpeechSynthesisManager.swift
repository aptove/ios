import Foundation
import AVFoundation
import os

final class SpeechSynthesisManager: NSObject, @unchecked Sendable, AVSpeechSynthesizerDelegate {
    static let shared = SpeechSynthesisManager()

    // All access to synthesizer must go through `queue` to avoid priority
    // inversions — AVSpeechSynthesizer's internal locks run at default QoS,
    // so calling from the main thread (user-interactive QoS) causes a hang risk.
    private let synthesizer = AVSpeechSynthesizer()
    private let queue = DispatchQueue(label: "com.aptove.tts", qos: .default)

    private override init() {
        super.init()
        synthesizer.delegate = self
    }

    func speak(_ text: String) {
        guard !text.isEmpty else { return }

        let voiceId = UserDefaults.standard.string(forKey: "ttsVoiceIdentifier")
        let language = UserDefaults.standard.string(forKey: "voiceLanguage") ?? "en-US"

        queue.async { [self] in
            synthesizer.stopSpeaking(at: .immediate)

            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playback, mode: .default, options: [.duckOthers])
                try session.setActive(true, options: .notifyOthersOnDeactivation)
            } catch {
                Logger.chat.error("TTS: Failed to activate audio session: \(error.localizedDescription)")
                return
            }

            let voice: AVSpeechSynthesisVoice? = if let voiceId, !voiceId.isEmpty {
                AVSpeechSynthesisVoice(identifier: voiceId)
            } else {
                Self.bestVoice(for: language)
            }

            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = voice
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        queue.async { [self] in
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// Returns the highest-quality voice available for the given language.
    /// Prefers Premium > Enhanced > Default.
    private static func bestVoice(for language: String) -> AVSpeechSynthesisVoice? {
        let langPrefix = String(language.prefix(2))
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(langPrefix) }
            .max { $0.quality.rawValue < $1.quality.rawValue }
    }

    // MARK: - AVSpeechSynthesizerDelegate

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.global(qos: .default).async {
            try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
        }
    }
}

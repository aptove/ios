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

    /// When set (hands-free mode), didFinish calls this callback instead of
    /// deactivating the audio session, keeping the session alive between turns.
    var onSpeechFinished: (() -> Void)?

    // MARK: - AppKit bridge (Mac Catalyst only)

    /// NSSpeechSynthesizer wrapper loaded from AppKitSpeech.bundle on Mac Catalyst.
    /// Bypasses the AVSpeechSynthesizer sandbox bug where Enhanced/Premium voices produce no audio.
    /// Stored as NSObject — Swift protocol conformance can't cross dynamic bundle boundaries,
    /// so all method calls use Objective-C selector dispatch.
    private var appKitBridge: NSObject?
    private var appKitBridgeClass: NSObject.Type?

    /// True when TTS is routed through NSSpeechSynthesizer (Mac Catalyst only).
    var isUsingAppKitBridge: Bool { appKitBridge != nil }

    // Selectors for AppKitSpeechProvider methods
    private static let speakSel = NSSelectorFromString("speak:voiceIdentifier:")
    private static let stopSel = NSSelectorFromString("stop")
    private static let voicesSel = NSSelectorFromString("availableVoicesForLanguage:")

    private override init() {
        super.init()
        synthesizer.delegate = self
        loadAppKitBridgeIfNeeded()
    }

    private func loadAppKitBridgeIfNeeded() {
        #if targetEnvironment(macCatalyst)
        Logger.handsFree.info("TTS: Mac Catalyst detected — attempting to load AppKitSpeech.bundle")
        guard let plugInsURL = Bundle.main.builtInPlugInsURL else {
            Logger.handsFree.warning("TTS: No builtInPlugInsURL — AppKit bridge unavailable")
            return
        }
        let bundleURL = plugInsURL.appendingPathComponent("AppKitSpeech.bundle")
        guard let bundle = Bundle(url: bundleURL), bundle.load() else {
            Logger.handsFree.warning("TTS: Failed to load AppKitSpeech.bundle — falling back to AVSpeechSynthesizer")
            return
        }
        guard let principalClass = bundle.principalClass as? NSObject.Type else {
            Logger.handsFree.warning("TTS: AppKitSpeech.bundle has no valid principal class")
            return
        }
        let instance = principalClass.init()
        // Verify the instance responds to our selectors (don't use Swift protocol cast — it can't cross bundle boundaries)
        guard instance.responds(to: Self.speakSel), instance.responds(to: Self.stopSel) else {
            Logger.handsFree.warning("TTS: Principal class missing required methods")
            return
        }
        appKitBridge = instance
        appKitBridgeClass = principalClass
        Logger.handsFree.info("TTS: AppKit bridge loaded — using NSSpeechSynthesizer")
        #else
        Logger.handsFree.debug("TTS: Not Mac Catalyst — using AVSpeechSynthesizer")
        #endif
    }

    func speak(_ text: String) {
        guard !text.isEmpty else {
            Logger.handsFree.debug("TTS: speak() called with empty text — skipping")
            return
        }

        let voiceId = UserDefaults.standard.string(forKey: "ttsVoiceIdentifier")
        let language = UserDefaults.standard.string(forKey: "voiceLanguage") ?? "en-US"
        Logger.handsFree.debug("TTS: speak() called (\(text.count) chars, voice=\(voiceId ?? "auto"), lang=\(language))")

        if let bridge = appKitBridge {
            let callback: @convention(block) () -> Void = { [weak self] in
                guard let self else { return }
                Logger.handsFree.debug("TTS: AppKit bridge didFinish (hasCallback=\(self.onSpeechFinished != nil))")
                if let callback = self.onSpeechFinished {
                    Task { @MainActor in callback() }
                }
            }
            bridge.setValue(callback, forKey: "finishedCallback")
            bridge.setValue(language, forKey: "language")
            bridge.perform(Self.speakSel, with: text, with: voiceId)
            return
        }

        queue.async { [self] in
            synthesizer.stopSpeaking(at: .immediate)

            // In hands-free mode the coordinator manages the audio session (e.g. .playAndRecord for barge-in).
            if onSpeechFinished == nil {
                let session = AVAudioSession.sharedInstance()
                do {
                    try session.setCategory(.playback, mode: .default, options: [.duckOthers])
                    try session.setActive(true, options: .notifyOthersOnDeactivation)
                } catch {
                    Logger.handsFree.error("TTS: Failed to activate audio session: \(error.localizedDescription)")
                    return
                }
            }

            let voice: AVSpeechSynthesisVoice? = if let voiceId, !voiceId.isEmpty {
                AVSpeechSynthesisVoice(identifier: voiceId)
            } else {
                Self.bestVoice(for: language)
            }

            Logger.handsFree.debug("TTS: Starting utterance (voice=\(voice?.name ?? "nil"))")
            let utterance = AVSpeechUtterance(string: text)
            utterance.voice = voice
            synthesizer.speak(utterance)
        }
    }

    func stop() {
        if let bridge = appKitBridge {
            bridge.perform(Self.stopSel)
            return
        }
        queue.async { [self] in
            synthesizer.stopSpeaking(at: .immediate)
        }
    }

    /// Returns available voices for the given language. On Mac Catalyst with AppKit bridge,
    /// returns NSSpeechSynthesizer voices; otherwise AVSpeechSynthesisVoice voices.
    func availableVoices(forLanguage language: String) -> [VoiceInfo] {
        if let bridgeClass = appKitBridgeClass {
            let selector = NSSelectorFromString("availableVoicesForLanguage:")
            guard bridgeClass.responds(to: selector),
                  let result = bridgeClass.perform(selector, with: language)?.takeUnretainedValue(),
                  let dicts = result as? [[String: String]] else {
                Logger.handsFree.warning("TTS: AppKit bridge availableVoices failed for language=\(language)")
                return []
            }
            let voices = dicts.compactMap { VoiceInfo(dict: $0) }
            Logger.handsFree.debug("TTS: availableVoices via NSSpeechSynthesizer — \(voices.count) voices for \(language)")
            return voices
        }

        let langPrefix = String(language.prefix(2)).lowercased()
        return AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.lowercased().hasPrefix(langPrefix) }
            .map { voice in
                let quality: String
                switch voice.quality {
                case .premium: quality = "premium"
                case .enhanced: quality = "enhanced"
                default: quality = "default"
                }
                return VoiceInfo(
                    identifier: voice.identifier,
                    name: voice.name,
                    language: voice.language,
                    quality: quality
                )
            }
            .sorted { lhs, rhs in
                let lq = qualityRank(lhs.quality)
                let rq = qualityRank(rhs.quality)
                if lq != rq { return lq > rq }
                return lhs.name < rhs.name
            }
    }

    private func qualityRank(_ quality: String) -> Int {
        switch quality {
        case "premium": return 2
        case "enhanced": return 1
        default: return 0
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
        Logger.handsFree.debug("TTS: didFinish (hasCallback=\(self.onSpeechFinished != nil))")
        if let callback = onSpeechFinished {
            // Hands-free mode: coordinator owns the audio session — don't deactivate
            Task { @MainActor in callback() }
        } else {
            DispatchQueue.global(qos: .default).async {
                try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            }
        }
    }

    nonisolated func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer,
                                       didCancel utterance: AVSpeechUtterance) {
        Logger.handsFree.debug("TTS: didCancel")
    }
}

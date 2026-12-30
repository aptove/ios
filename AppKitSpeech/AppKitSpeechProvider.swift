import AppKit

/// NSSpeechSynthesizer wrapper loaded as a bundle plugin by Mac Catalyst apps.
/// Bypasses the AVSpeechSynthesizer sandbox bug where Enhanced/Premium voices produce no audio.
@objc(AppKitSpeechProvider)
class AppKitSpeechProvider: NSObject, NSSpeechSynthesizerDelegate {
    private var synthesizer = NSSpeechSynthesizer()
    @objc var finishedCallback: (() -> Void)?
    @objc var language: String = "en-US"

    override init() {
        super.init()
        synthesizer.delegate = self
    }

    /// Speak text with an optional voice identifier. Set `language` property first for auto-selection fallback.
    /// Split from 3-arg version so NSObject.perform(_:with:with:) can reach it across the bundle boundary.
    @objc func speak(_ text: String, voiceIdentifier: String?) {
        synthesizer.stopSpeaking()

        if let voiceId = voiceIdentifier, !voiceId.isEmpty {
            NSLog("[AppKitSpeech] speak: setting voice to %@", voiceId)
            synthesizer.setVoice(NSSpeechSynthesizer.VoiceName(rawValue: voiceId))
        } else if let best = Self.bestVoice(forLanguage: language) {
            NSLog("[AppKitSpeech] speak: auto-selected voice %@ for language %@", best, language)
            synthesizer.setVoice(NSSpeechSynthesizer.VoiceName(rawValue: best))
        }

        NSLog("[AppKitSpeech] startSpeaking (%d chars)", text.count)
        synthesizer.startSpeaking(text)
    }

    @objc func stop() {
        NSLog("[AppKitSpeech] stop")
        synthesizer.stopSpeaking()
    }

    @objc static func availableVoices(forLanguage language: String) -> [[String: String]] {
        let langPrefix = String(language.prefix(2)).lowercased()
        return NSSpeechSynthesizer.availableVoices
            .compactMap { voiceName -> [String: String]? in
                let attrs = NSSpeechSynthesizer.attributes(forVoice: voiceName)
                guard let name = attrs[.name] as? String,
                      let voiceLang = attrs[.localeIdentifier] as? String,
                      voiceLang.lowercased().hasPrefix(langPrefix) else { return nil }
                let identifier = voiceName.rawValue
                let quality = inferQuality(from: identifier)
                return [
                    "identifier": identifier,
                    "name": name,
                    "language": voiceLang,
                    "quality": quality
                ]
            }
            .sorted { lhs, rhs in
                let lq = qualityRank(lhs["quality"] ?? "default")
                let rq = qualityRank(rhs["quality"] ?? "default")
                if lq != rq { return lq > rq }
                return (lhs["name"] ?? "") < (rhs["name"] ?? "")
            }
    }

    // MARK: - NSSpeechSynthesizerDelegate

    func speechSynthesizer(_ sender: NSSpeechSynthesizer, didFinishSpeaking finishedNormally: Bool) {
        NSLog("[AppKitSpeech] didFinishSpeaking (normal=%d, hasCallback=%d)", finishedNormally ? 1 : 0, finishedCallback != nil ? 1 : 0)
        finishedCallback?()
    }

    // MARK: - Private

    private static func bestVoice(forLanguage language: String) -> String? {
        let voices = availableVoices(forLanguage: language)
        // Already sorted by quality descending — first entry is best
        return voices.first?["identifier"]
    }

    private static func inferQuality(from identifier: String) -> String {
        let lower = identifier.lowercased()
        if lower.contains(".premium.") || lower.contains("premium") {
            return "premium"
        } else if lower.contains(".enhanced.") || lower.contains("enhanced") {
            return "enhanced"
        }
        return "default"
    }

    private static func qualityRank(_ quality: String) -> Int {
        switch quality {
        case "premium": return 2
        case "enhanced": return 1
        default: return 0
        }
    }
}

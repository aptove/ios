import Foundation

/// Protocol for cross-bundle TTS communication. `@objc` is required because the AppKit bundle
/// is loaded dynamically at runtime — Swift protocols alone can't cross that boundary.
@objc protocol SpeechBridge: AnyObject {
    func speak(_ text: String, voiceIdentifier: String?, language: String)
    func stop()
    var finishedCallback: (() -> Void)? { get set }
    @objc static func availableVoices(forLanguage language: String) -> [[String: String]]
}

/// Platform-agnostic voice descriptor used by the voice picker and SpeechSynthesisManager.
struct VoiceInfo: Identifiable {
    let identifier: String
    let name: String
    let language: String
    let quality: String  // "default", "enhanced", "premium"

    var id: String { identifier }

    init(identifier: String, name: String, language: String, quality: String) {
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
    }

    init?(dict: [String: String]) {
        guard let identifier = dict["identifier"],
              let name = dict["name"],
              let language = dict["language"],
              let quality = dict["quality"] else { return nil }
        self.identifier = identifier
        self.name = name
        self.language = language
        self.quality = quality
    }
}

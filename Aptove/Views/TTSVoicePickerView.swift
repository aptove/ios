import SwiftUI
import AVFoundation

struct TTSVoicePickerView: View {
    @Binding var selectedVoiceId: String
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @AppStorage("voiceLanguage") private var voiceLanguage: String = "en-US"
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tabBarHeight) private var tabBarHeight

    private var voices: [AVSpeechSynthesisVoice] {
        let langPrefix = String(voiceLanguage.prefix(2))
        let filtered = AVSpeechSynthesisVoice.speechVoices()
            .filter { $0.language.hasPrefix(langPrefix) }
            .sorted { lhs, rhs in
                if lhs.quality.rawValue != rhs.quality.rawValue {
                    return lhs.quality.rawValue > rhs.quality.rawValue
                }
                return lhs.name < rhs.name
            }
        if filtered.isEmpty {
            return AVSpeechSynthesisVoice.speechVoices().sorted { $0.name < $1.name }
        }
        return filtered
    }

    private func qualityBadge(_ quality: AVSpeechSynthesisVoiceQuality) -> String? {
        switch quality {
        case .premium: return "Premium"
        case .enhanced: return "Enhanced"
        default: return nil
        }
    }

    var body: some View {
        List {
            HStack {
                Text("tts_voice_default")
                Spacer()
                if selectedVoiceId.isEmpty {
                    Image(systemName: "checkmark")
                        .foregroundColor(.blue)
                }
            }
            .contentShape(Rectangle())
            .onTapGesture {
                selectedVoiceId = ""
                dismiss()
            }

            ForEach(voices, id: \.identifier) { voice in
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(voice.name)
                        if let badge = qualityBadge(voice.quality) {
                            Text(badge)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                    }
                    Spacer()
                    if selectedVoiceId == voice.identifier {
                        Image(systemName: "checkmark")
                            .foregroundColor(.blue)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    selectedVoiceId = voice.identifier
                    dismiss()
                }
            }

            Color.clear
                .frame(height: tabBarHeight)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        }
        .navigationTitle(Bundle.localized("tts_voice_picker_title", language: appLanguage))
        .navigationBarTitleDisplayMode(.inline)
    }
}

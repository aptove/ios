import SwiftUI

struct TTSVoicePickerView: View {
    @Binding var selectedVoiceId: String
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @AppStorage("voiceLanguage") private var voiceLanguage: String = "en-US"
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tabBarHeight) private var tabBarHeight

    private var voices: [VoiceInfo] {
        let result = SpeechSynthesisManager.shared.availableVoices(forLanguage: voiceLanguage)
        if result.isEmpty {
            return SpeechSynthesisManager.shared.availableVoices(forLanguage: "en")
        }
        return result
    }

    private func qualityBadge(_ quality: String) -> String? {
        switch quality {
        case "premium": return "Premium"
        case "enhanced": return "Enhanced"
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

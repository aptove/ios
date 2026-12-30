import SwiftUI
import Speech
import LocalAuthentication


struct SettingsView: View {
    @AppStorage("isDarkMode") private var isDarkMode: Bool = true
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @AppStorage("voiceLanguage") private var voiceLanguage: String = "en-US"
    @AppStorage("isVerboseMode") private var isVerboseMode: Bool = false
    @AppStorage("isBiometricLockEnabled") private var isBiometricLockEnabled = false
    @AppStorage("chatTextSize") private var chatTextSize: String = "medium"
    @AppStorage("isTTSEnabled") private var isTTSEnabled: Bool = false
    @AppStorage("ttsVoiceIdentifier") private var ttsVoiceIdentifier: String = ""
    @AppStorage("isVoiceCorrectionEnabled") private var isVoiceCorrectionEnabled: Bool = true
    @Environment(\.tabBarHeight) private var tabBarHeight

    private var themeSubtitle: LocalizedStringKey {
        isDarkMode ? "settings_dark_theme_active" : "settings_light_theme_active"
    }

    private var verboseModeSubtitle: LocalizedStringKey {
        isVerboseMode ? "settings_verbose_messages_on" : "settings_verbose_messages_off"
    }

    private var chatTextSizeLabel: LocalizedStringKey {
        switch chatTextSize {
        case "small": return "text_size_small"
        case "large": return "text_size_large"
        default: return "text_size_medium"
        }
    }

    private var currentLanguageName: String {
        let code = appLanguage.isEmpty
            ? (Locale.current.language.languageCode?.identifier ?? "en")
            : appLanguage
        return code == "tr" ? "Türkçe" : "English"
    }

    private func verifyAndEnable() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return }
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: NSLocalizedString("biometric_lock_reason", comment: "")
        ) { success, _ in
            guard success else { return }
            Task { @MainActor in isBiometricLockEnabled = true }
        }
    }

    private func verifyAndDisable() {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else { return }
        context.evaluatePolicy(
            .deviceOwnerAuthentication,
            localizedReason: NSLocalizedString("biometric_disable_reason", comment: "")
        ) { success, _ in
            guard success else { return }
            Task { @MainActor in isBiometricLockEnabled = false }
        }
    }

    private var currentTTSVoiceName: String {
        guard !ttsVoiceIdentifier.isEmpty else {
            return NSLocalizedString("tts_voice_default", comment: "")
        }
        let language = UserDefaults.standard.string(forKey: "voiceLanguage") ?? "en-US"
        let voices = SpeechSynthesisManager.shared.availableVoices(forLanguage: language)
        if let match = voices.first(where: { $0.identifier == ttsVoiceIdentifier }) {
            return match.name
        }
        return NSLocalizedString("tts_voice_default", comment: "")
    }

    private var currentVoiceLanguageName: String {
        let langCode = Locale(identifier: voiceLanguage).language.languageCode?.identifier ?? voiceLanguage
        return Locale.current.localizedString(forLanguageCode: langCode) ?? voiceLanguage
    }

    var body: some View {
        NavigationStack {
            List {
                Section(header: Text("security_settings_section")) {
                    HStack(spacing: 14) {
                        Image(systemName: "faceid")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.green)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        Text("biometric_lock_toggle")
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)

                        Spacer()

                        Toggle("", isOn: Binding(
                            get: { isBiometricLockEnabled },
                            set: { newValue in
                                if newValue {
                                    verifyAndEnable()
                                } else {
                                    verifyAndDisable()
                                }
                            }
                        ))
                        .labelsHidden()
                    }
                    .padding(.vertical, 4)
                }

                Section(header: Text("Appearance")) {
                    HStack(spacing: 14) {
                        Image(systemName: isDarkMode ? "moon.fill" : "sun.max.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(isDarkMode ? Color.blue : Color.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Dark Mode")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text(themeSubtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Toggle("", isOn: $isDarkMode)
                            .labelsHidden()
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 14) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.purple)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("Verbose Messages")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text(verboseModeSubtitle)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Toggle("", isOn: $isVerboseMode)
                            .labelsHidden()
                    }
                    .padding(.vertical, 4)

                    HStack(spacing: 14) {
                        Image(systemName: "textformat.size")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.indigo)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("text_size_label")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text(chatTextSizeLabel)
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Picker("", selection: $chatTextSize) {
                            Text("text_size_small").tag("small")
                            Text("text_size_medium").tag("medium")
                            Text("text_size_large").tag("large")
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 180)
                    }
                    .padding(.vertical, 4)
                }

                Section(header: Text("tts_section_header")) {
                    HStack(spacing: 14) {
                        Image(systemName: "speaker.wave.2.fill")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.teal)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("tts_read_aloud")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text(isTTSEnabled ? "tts_enabled_subtitle" : "tts_disabled_subtitle")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Toggle("", isOn: $isTTSEnabled)
                            .labelsHidden()
                    }
                    .padding(.vertical, 4)

                    if isTTSEnabled {
                        NavigationLink(destination: TTSVoicePickerView(
                            selectedVoiceId: $ttsVoiceIdentifier
                        )) {
                            HStack(spacing: 14) {
                                Image(systemName: "person.wave.2.fill")
                                    .font(.system(size: 18))
                                    .foregroundColor(.white)
                                    .frame(width: 32, height: 32)
                                    .background(Color.teal)
                                    .clipShape(RoundedRectangle(cornerRadius: 8))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text("tts_voice")
                                    Text(currentTTSVoiceName)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                }

                Section(header: Text("stt_section_header")) {
                    HStack(spacing: 14) {
                        Image(systemName: "waveform.badge.mic")
                            .font(.system(size: 18))
                            .foregroundColor(.white)
                            .frame(width: 32, height: 32)
                            .background(Color.orange)
                            .clipShape(RoundedRectangle(cornerRadius: 8))

                        VStack(alignment: .leading, spacing: 2) {
                            Text("stt_ai_correction")
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                            Text(isVoiceCorrectionEnabled ? "stt_correction_enabled_subtitle" : "stt_correction_disabled_subtitle")
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }

                        Spacer()

                        Toggle("", isOn: $isVoiceCorrectionEnabled)
                            .labelsHidden()
                    }
                    .padding(.vertical, 4)

                    NavigationLink(destination: VoiceLanguagePickerView(voiceLanguage: $voiceLanguage)) {
                        HStack(spacing: 14) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 18))
                                .foregroundColor(.white)
                                .frame(width: 32, height: 32)
                                .background(Color.orange)
                                .clipShape(RoundedRectangle(cornerRadius: 8))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Voice Language")
                                Text(currentVoiceLanguageName)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section(header: Text("Language")) {
                    NavigationLink(destination: LanguagePickerView(appLanguage: $appLanguage)) {
                        HStack(spacing: 14) {
                            Image(systemName: "globe")
                                .font(.system(size: 18))
                                .foregroundColor(.white)
                                .frame(width: 32, height: 32)
                                .background(Color.blue)
                                .clipShape(RoundedRectangle(cornerRadius: 8))

                            VStack(alignment: .leading, spacing: 2) {
                                Text("Language")
                                Text(currentLanguageName)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }

                Section(header: Text("About")) {
                    Link(destination: URL(string: "https://aptove.com")!) {
                        HStack {
                            Spacer()
                            Image("AptoveLockup")
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(height: 36)
                                .foregroundStyle(.primary)
                                .opacity(0.7)
                            Spacer()
                        }
                        .padding(.vertical, 8)
                    }

                    Link(destination: URL(string: "https://aptove.com/terms")!) {
                        HStack {
                            Text("Terms of Service")
                                .foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .foregroundColor(.secondary)
                        }
                    }

                    Link(destination: URL(string: "https://aptove.com/privacy")!) {
                        HStack {
                            Text("Privacy Policy")
                                .foregroundColor(.primary)
                            Spacer()
                            Image(systemName: "arrow.up.right.square")
                                .foregroundColor(.secondary)
                        }
                    }

                    HStack {
                        Text("Version")
                        Spacer()
                        Text(Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "—")
                            .foregroundColor(.secondary)
                    }
                }

                // Spacer row so content scrolls above the floating tab bar.
                // safeAreaInset on the parent ZStack does not propagate through
                // this view's nested NavigationStack (UIKit limitation).
                Color.clear
                    .frame(height: tabBarHeight)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets())
                    .listRowSeparator(.hidden)
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(Bundle.localized("Settings", language: appLanguage))
                        .font(.title3.bold())
                        .foregroundStyle(.primary)
                }
            }
        }
    }
}

struct LanguagePickerView: View {
    @Binding var appLanguage: String
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tabBarHeight) private var tabBarHeight

    private let languages: [(code: String, name: String)] = [
        ("en", "English"),
        ("tr", "Türkçe")
    ]

    private var selectedCode: String {
        appLanguage.isEmpty
            ? (Locale.current.language.languageCode?.identifier ?? "en")
            : appLanguage
    }

    var body: some View {
        List {
            ForEach(languages, id: \.code) { lang in
                HStack {
                    Text(lang.name)
                    Spacer()
                    if selectedCode == lang.code {
                        Image(systemName: "checkmark")
                            .foregroundColor(.blue)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    appLanguage = lang.code
                    dismiss()
                }
            }
            Color.clear
                .frame(height: tabBarHeight)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        }
        .navigationTitle(Bundle.localized("Language", language: appLanguage))
        .navigationBarTitleDisplayMode(.inline)
    }
}

struct VoiceLanguagePickerView: View {
    @Binding var voiceLanguage: String
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @Environment(\.dismiss) private var dismiss
    @Environment(\.tabBarHeight) private var tabBarHeight

    // Preferred canonical locale per language when multiple country variants exist
    private static let preferredLocale: [String: String] = [
        "en": "en-US", "zh": "zh-Hans", "pt": "pt-BR"
    ]

    private static let languages: [(code: String, name: String)] = {
        let allIds = Set(SFSpeechRecognizer.supportedLocales().map { $0.identifier })
        var seen = Set<String>()
        return SFSpeechRecognizer.supportedLocales()
            .sorted { $0.identifier < $1.identifier }
            .compactMap { locale -> (code: String, name: String)? in
                guard let langCode = locale.language.languageCode?.identifier,
                      seen.insert(langCode).inserted,
                      let name = Locale.current.localizedString(forLanguageCode: langCode)
                else { return nil }
                let code = preferredLocale[langCode].flatMap { allIds.contains($0) ? $0 : nil }
                    ?? locale.identifier
                return (code: code, name: name)
            }
            .sorted { $0.name < $1.name }
    }()

    var body: some View {
        List {
            ForEach(Self.languages, id: \.code) { lang in
                HStack {
                    Text(lang.name)
                    Spacer()
                    if voiceLanguage == lang.code {
                        Image(systemName: "checkmark")
                            .foregroundColor(.blue)
                    }
                }
                .contentShape(Rectangle())
                .onTapGesture {
                    voiceLanguage = lang.code
                    dismiss()
                }
            }
            Color.clear
                .frame(height: tabBarHeight)
                .listRowBackground(Color.clear)
                .listRowInsets(EdgeInsets())
                .listRowSeparator(.hidden)
        }
        .navigationTitle(Bundle.localized("Voice Language", language: appLanguage))
        .navigationBarTitleDisplayMode(.inline)
    }
}

#Preview {
    SettingsView()
}

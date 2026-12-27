import SwiftUI
import Speech

/// Sheet that lets the user add a memory entry (text or voice) and send it to the bridge.
/// Voice dictation uses the AI agent for transcript correction, same as the chat input.
struct MemoryEntryView: View {
    let agentId: String
    @EnvironmentObject private var agentManager: AgentManager
    @Environment(\.dismiss) private var dismiss
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @AppStorage("voiceLanguage") private var voiceLanguage: String = "en-US"
    @AppStorage("isVoiceCorrectionEnabled") private var isVoiceCorrectionEnabled: Bool = true

    @State private var text = ""
    @State private var isSending = false
    @State private var isCorrectingTranscript = false
    @StateObject private var voiceViewModel = VoiceInputViewModel()
    @FocusState private var isTextFocused: Bool

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TextEditor(text: $text)
                    .focused($isTextFocused)
                    .padding(12)
                    .frame(minHeight: 160)
                    .overlay(alignment: .topLeading) {
                        if text.isEmpty {
                            Text("What do you want the AI to remember?")
                                .foregroundStyle(.secondary)
                                .padding(.top, 20)
                                .padding(.leading, 16)
                                .allowsHitTesting(false)
                        }
                    }

                Divider()

                // Voice input row
                HStack(spacing: 16) {
                    voiceStatusView
                    Spacer()
                    recordButton
                }
                .padding(.horizontal, 20)
                .padding(.vertical, 14)
                .background(Color(.systemGroupedBackground))
            }
            .navigationTitle(Bundle.localized("Add Memory", language: appLanguage))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { saveMemory() }
                        .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSending || isCorrectingTranscript)
                        .fontWeight(.semibold)
                }
            }
            .onAppear { isTextFocused = true }
        }
    }

    // MARK: - Sub-views

    @ViewBuilder
    private var voiceStatusView: some View {
        if isCorrectingTranscript {
            HStack(spacing: 6) {
                ProgressView().scaleEffect(0.8)
                Text("memory_correcting")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        } else {
            switch voiceViewModel.recordingState {
            case .recording:
                HStack(spacing: 6) {
                    Image(systemName: "waveform")
                        .foregroundStyle(.red)
                        .symbolEffect(.variableColor.iterative)
                    Text("memory_recording")
                        .font(.subheadline)
                        .foregroundStyle(.red)
                }
            case .processing:
                HStack(spacing: 6) {
                    ProgressView().scaleEffect(0.8)
                    Text("memory_transcribing")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            case .error(let msg):
                Text(msg)
                    .font(.caption)
                    .foregroundStyle(.red)
            default:
                Text("memory_tap_to_dictate")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var recordButton: some View {
        let isRecording = voiceViewModel.recordingState.isActiveRecording
        return Button {
            if isRecording {
                voiceViewModel.stopRecording()
            } else {
                voiceViewModel.onTranscriptReady = { transcript in
                    voiceViewModel.recordingState = .idle
                    if isVoiceCorrectionEnabled {
                        isCorrectingTranscript = true
                        Task {
                            let corrected = await agentManager.correctVoiceTranscript(
                                transcript, for: agentId, language: voiceLanguage)
                            text += (text.isEmpty ? "" : " ") + corrected
                            isCorrectingTranscript = false
                        }
                    } else {
                        text += (text.isEmpty ? "" : " ") + transcript
                    }
                }
                voiceViewModel.startRecording()
            }
        } label: {
            Image(systemName: isRecording ? "stop.circle.fill" : "mic.circle.fill")
                .font(.system(size: 36))
                .foregroundStyle(isRecording ? .red : .blue)
        }
        .disabled(isCorrectingTranscript)
    }

    // MARK: - Actions

    private func saveMemory() {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isSending = true
        Task {
            await agentManager.sendMemoryEntry(trimmed, for: agentId)
            await MainActor.run {
                isSending = false
                dismiss()
            }
        }
    }
}

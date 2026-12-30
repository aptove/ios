import SwiftUI
import MarkdownUI
import PhotosUI
import ACPModel
import UniformTypeIdentifiers
import AVFoundation
import os

struct ChatView: View {
    @EnvironmentObject var agentManager: AgentManager
    @StateObject private var viewModel: ChatViewModel
    @StateObject private var voiceViewModel = VoiceInputViewModel()
    @StateObject private var handsFreeCoordinator = HandsFreeCoordinator()
    @AppStorage("voiceLanguage") private var voiceLanguage: String = "en-US"
    @AppStorage("isVerboseMode") private var isVerboseMode: Bool = false
    @AppStorage("isVoiceCorrectionEnabled") private var isVoiceCorrectionEnabled: Bool = true
    @AppStorage("chatTextSize") private var chatTextSize: String = "medium"

    let agentId: String
    let threadId: String
    let scrollToMessageId: String?
    @Binding var isInChat: Bool
    let onDismiss: (() -> Void)?
    @Binding var sidebarAction: SidebarAction?

    @State private var showThreadSwitcher = false
    @State private var messageText = ""
    @State private var isInputFocused: Bool = false
    @State private var selectedImages: [UIImage] = []
    @State private var showPhotoPicker = false
    @State private var pickerItems: [PhotosPickerItem] = []
    @State private var selectedFiles: [FileAttachment] = []
    @State private var showFilePicker = false
    @State private var documentPickerCoordinator: DocumentPickerCoordinator?
    @State private var showCamera = false
    @State private var showCameraPermissionDenied = false
    @State private var fileErrorMessage: String? = nil
    @State private var showingFileError = false
    @State private var commandQuery: String? = nil // nil = picker hidden
    @State private var showAttachmentPanel = false
    @State private var showMemoryEntry = false
    @State private var showTaskCreate = false
    @State private var showComputerFileBrowser = false
    @StateObject private var computerFileService = ComputerFileService()
    @State private var showClearSessionAlert = false
    @State private var showNotConnectedAlert = false
    @State private var showingAgentConfig = false
    @State private var loadedAvatarImage: UIImage?
    @State private var replyingToMessage: Message? = nil
    @State private var isForwardMode = false
    @State private var selectedForwardIds = Set<String>()
    @State private var showForwardAgentPicker = false
    @State private var chatAreaWidth: CGFloat = UIScreen.main.bounds.width

    @Environment(\.dismiss) private var dismiss

    init(agentId: String, threadId: String, scrollToMessageId: String? = nil, isInChat: Binding<Bool>, onDismiss: (() -> Void)? = nil, sidebarAction: Binding<SidebarAction?> = .constant(nil)) {
        self.agentId = agentId
        self.threadId = threadId
        self.scrollToMessageId = scrollToMessageId
        self._isInChat = isInChat
        self.onDismiss = onDismiss
        self._sidebarAction = sidebarAction
        self._viewModel = StateObject(wrappedValue: ChatViewModel(agentId: agentId, threadId: threadId))
    }

    private var inputFontSize: CGFloat {
        let base = UIFont.preferredFont(forTextStyle: .body).pointSize
        switch chatTextSize {
        case "small": return base * 0.75
        case "large": return base * 1.25
        default: return base
        }
    }

    private var isAgentConnected: Bool {
        agentManager.agents.first { $0.id == agentId }?.status == .connected
    }

    private var displayedMessages: [Message] {
        guard !isVerboseMode else {
            return viewModel.messages.filter { !($0.sender == .agent && $0.type == .text && $0.text.isEmpty) }
        }
        return viewModel.messages.filter { $0.type != .thought && $0.type != .toolStatus && !($0.sender == .agent && $0.type == .text && $0.text.isEmpty) }
    }

    private var newMessageStartId: String? {
        agentManager.newMessageStartIds[agentId]
    }

    // Extracted so chatWithObservers can observe a simple Int rather than a
    // complex optional-chained expression that causes type-checker timeouts.
    private var conversationMessageCount: Int {
        agentManager.conversations[threadId]?.messages.count ?? 0
    }

    // Extracted so chatLayoutView's VStack content is all opaque some View types,
    // avoiding deeply nested ModifiedContent<...> in the VStack TupleView.
    @ViewBuilder
    private var bridgeMismatchBanner: some View {
        if let warning = agentManager.bridgeMismatchWarnings[agentId], !warning.isEmpty {
            Text(warning)
                .font(.caption)
                .foregroundStyle(.yellow)
                .padding(.horizontal)
                .padding(.vertical, 6)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.yellow.opacity(0.12))
        }
    }

    @ViewBuilder
    private var authWarningBanner: some View {
        if let agent = agentManager.agents.first(where: { $0.id == agentId }),
           agent.isAuthenticated == false {
            HStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 2) {
                    Text("agent_auth_required")
                        .font(.subheadline).fontWeight(.semibold)
                    if let msg = agent.authMessage {
                        Text(msg)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("agent_auth_required_subtitle")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                Spacer()
            }
            .padding(12)
            .background(Color.orange.opacity(0.12))
            .padding(.horizontal)
        }
    }

    @ViewBuilder
    private var messageScrollView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // Use VStack on Mac Catalyst to prevent scroll position jumping
                // on window resize. LazyVStack recycles views during resize, and
                // when message bubbles reflow to the new width, the scroll offset
                // becomes invalid. Mac has ample memory for a non-lazy stack.
                #if targetEnvironment(macCatalyst)
                let useLazy = false
                #else
                let useLazy = true
                #endif
                ChatMessageList(lazy: useLazy, spacing: 12) {
                    ForEach(Array(displayedMessages.enumerated()), id: \.element.id) { idx, message in
                        if idx == 0 || !Calendar.current.isDate(displayedMessages[idx - 1].timestamp, inSameDayAs: message.timestamp) {
                            ChatDateSeparator(date: message.timestamp)
                        }
                        if message.id == newMessageStartId {
                            NewMessagesSeparator()
                        }
                        messageRow(for: message)
                    }
                    if viewModel.isAgentThinking {
                        ThinkingIndicatorView()
                            .id("thinking-indicator")
                            .transition(.opacity)
                    }
                }
                .padding()
                // Always-rendered anchor outside LazyVStack so scrollTo works
                // even when the user is scrolled far up.
                Color.clear.frame(height: 1).id("bottom-anchor")
            }
            .defaultScrollAnchor(.bottom)
            .onChange(of: viewModel.messages.count) { oldCount, _ in
                if oldCount == 0 {
                    // Initial load — jump to searched message if set, otherwise last
                    if let target = scrollToMessageId {
                        proxy.scrollTo(target, anchor: .center)
                    } else {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                } else {
                    withAnimation {
                        proxy.scrollTo("bottom-anchor", anchor: .bottom)
                    }
                }
            }
            .onChange(of: viewModel.isAgentThinking) { _, thinking in
                if thinking {
                    withAnimation { proxy.scrollTo("bottom-anchor", anchor: .bottom) }
                }
            }
            .background(ChatPatternBackground())
            .background(GeometryReader { geo in
                Color.clear.preference(key: ChatAreaWidthKey.self, value: geo.size.width)
            })
            .onPreferenceChange(ChatAreaWidthKey.self) { if $0 > 0 { chatAreaWidth = $0 } }
            .scrollDismissesKeyboard(.interactively)
            .simultaneousGesture(TapGesture().onEnded { isInputFocused = false; showAttachmentPanel = false; commandQuery = nil })
        }
    }

    // Split into three layers to keep each modifier chain short enough for
    // the Swift type-checker (deeply nested ModifiedContent<...> causes timeouts).

    private var chatLayoutView: some View {
        VStack(spacing: 0) {
            // Custom navigation header — hidden on iPad/Mac split view where the
            // sidebar already provides back button + avatar.
            if horizontalSizeClass == .compact {
                chatHeaderView
                Divider()
            }
            bridgeMismatchBanner
            authWarningBanner
            if handsFreeCoordinator.isActive {
                HandsFreeStatusBanner(
                    state: handsFreeCoordinator.state,
                    turnCount: handsFreeCoordinator.turnCount,
                    stateLabel: handsFreeCoordinator.stateLabel,
                    onStop: { handsFreeCoordinator.stopSession() }
                )
                .padding(.vertical, 4)
            }
            messageScrollView
            Divider()
            inputPanelView
        }
        .background(Color(.systemBackground).ignoresSafeArea(.container, edges: .bottom))
        .onChange(of: messageText) { _, text in
            if !text.isEmpty { showAttachmentPanel = false }
            if text.hasPrefix("/"), !text.contains(" ") {
                commandQuery = String(text.dropFirst())
            } else {
                commandQuery = nil
            }
        }
    }

    // inputAreaView + all its sheet/picker/alert modifiers, extracted so the
    // VStack in chatLayoutView doesn't accumulate deeply nested ModifiedContent types.
    private var inputPanelView: some View {
        inputAreaView
            .photosPicker(isPresented: $showPhotoPicker,
                          selection: $pickerItems,
                          maxSelectionCount: 10,
                          matching: .images)
            .alert("file_error_title", isPresented: $showingFileError) {
                Button("OK", role: .cancel) { fileErrorMessage = nil }
            } message: {
                Text(fileErrorMessage ?? "")
            }
            .alert("not_connected_title", isPresented: $showNotConnectedAlert) {
                Button("OK", role: .cancel) {}
            } message: {
                Text("not_connected_message")
            }
            .alert("Clear Session?", isPresented: $showClearSessionAlert) {
                Button("Cancel", role: .cancel) { }
                Button("Clear", role: .destructive) {
                    Task {
                        await agentManager.clearSession(for: agentId)
                        // Dismiss so ContentView reopens ChatView with the new thread
                        if let onDismiss { onDismiss() } else { dismiss() }
                    }
                }
            } message: {
                Text("Clear Session will delete all conversation history and start a fresh session.")
            }
            .sheet(isPresented: $showForwardAgentPicker) {
                ForwardAgentPickerView(
                    agents: agentManager.agents,
                    currentAgentId: agentId
                ) { destAgentId in
                    forwardSelectedMessages(to: destAgentId)
                }
            }
            .sheet(isPresented: $showMemoryEntry) {
                MemoryEntryView(agentId: agentId)
                    .environmentObject(agentManager)
            }
            .sheet(isPresented: $showTaskCreate) {
                TaskCreateView(agentId: agentId)
                    .environmentObject(agentManager)
            }
            .sheet(isPresented: $showComputerFileBrowser, onDismiss: {
                viewModel.acpClient?.onFileBrowseNotification = nil
            }) {
                ComputerFileBrowserView(
                    fileService: computerFileService,
                    onAddImage: { image in selectedImages.append(image) },
                    onAddFile: { file in selectedFiles.append(file) },
                    onRemoveImage: { image in selectedImages.removeAll { $0 === image } },
                    onRemoveFile: { file in selectedFiles.removeAll { $0.name == file.name } }
                )
            }
            .onChange(of: pickerItems) { _, items in
                guard !items.isEmpty else { return }
                Task {
                    var loaded: [UIImage] = []
                    for item in items {
                        if let data = try? await item.loadTransferable(type: Data.self),
                           let img = UIImage(data: data) {
                            loaded.append(img)
                        }
                    }
                    selectedImages += loaded
                    pickerItems = []
                }
            }
    }

    // chatLayoutView + 5 lifecycle/observer modifiers
    private var chatWithObservers: some View {
        chatLayoutView
            .onAppear {
                isInChat = true
                agentManager.activeChatAgentId = agentId
                agentManager.activeChatThreadId = threadId
                agentManager.clearUnreadCount(threadId: threadId)
                viewModel.setAgentManager(agentManager)
                // Skip reload if a live tool-approval card is showing — loadMessages()
                // strips all unanswered approval cards, which would destroy a live prompt.
                if !viewModel.hasActiveApproval {
                    viewModel.loadMessages()
                }
                voiceViewModel.updateLocale(voiceLanguage)
                viewModel.voiceLanguage = voiceLanguage
                loadedAvatarImage = AvatarStore.load(for: agentId)
            }
            .onChange(of: viewModel.isClientReady) { _, ready in
                // Send pending forward text once the client is pre-warmed.
                // Cannot send in onAppear because the pre-warm is async.
                guard ready,
                      let pending = agentManager.pendingForwardText.removeValue(forKey: agentId)
                else { return }
                Task { await viewModel.sendMessage(pending) }
            }
            .onChange(of: voiceLanguage) { _, newLang in
                voiceViewModel.updateLocale(newLang)
                viewModel.voiceLanguage = newLang
            }
            .onChange(of: agentManager.agents) { _, agents in
                // If a pending forward arrived before the connection was ready, send it now
                // that the agent has become connected. No-op if pendingForwardText is empty.
                guard agents.first(where: { $0.id == agentId })?.status == .connected,
                      let pending = agentManager.pendingForwardText.removeValue(forKey: agentId)
                else { return }
                Task { await viewModel.sendMessage(pending) }
            }
            .onChange(of: conversationMessageCount) { oldCount, newCount in
                // Sync ChatViewModel when AgentManager's conversation grows from outside
                // (e.g. cold-start replay after foregrounding into an open chat).
                guard newCount > oldCount else { return }
                // Don't reload while a streaming response is in flight. Cold-start previews
                // appended by AgentManager during streaming would land after agentMessageIndex,
                // triggering the bubble-seal/split logic and duplicating the response content.
                // updateConversation() calls during streaming keep AgentManager in sync anyway.
                guard !viewModel.isSending else { return }
                // Don't reload while a live tool-approval card is showing. loadMessages()
                // strips all unanswered approval cards, which would destroy the visible prompt.
                // Note: isSending becomes false before streaming completes (sendMessage() fires
                // a background Task and returns), so this guard is the reliable protection.
                guard !viewModel.hasActiveApproval else { return }
                viewModel.loadMessages()
            }
            .onDisappear {
                isInChat = false
                if handsFreeCoordinator.isActive { handsFreeCoordinator.stopSession() }
                viewModel.cleanup()
                // Do NOT clear activeChatAgentId here — onDisappear fires when the app
                // backgrounds (not just on navigation). Keeping it set lets
                // onColdStartReplayComplete place the separator correctly on foreground.
                // activeChatAgentId is cleared in ContentView when activeChatDestination
                // becomes nil (user actually navigated back to the agent list).
                agentManager.newMessageStartIds.removeValue(forKey: agentId)
            }
            .onChange(of: sidebarAction) { _, action in
                guard let action else { return }
                Task { @MainActor in sidebarAction = nil }
                guard isAgentConnected else { showNotConnectedAlert = true; return }
                switch action {
                case .memory: showMemoryEntry = true
                case .task: showTaskCreate = true
                case .clearSession: showClearSessionAlert = true
                case .computer: openComputerFileBrowser()
                case .handsFree: toggleHandsFree()
                }
            }
    }

    // chatWithObservers + cover/alert/voice/fileImporter modifiers
    // NOTE: .fileImporter is placed here (not on inputPanelView) because on
    // Mac Catalyst the UIDocumentPickerViewController needs a presentation
    // context close to the window root. Nesting it inside NavigationSplitView
    // detail → VStack → inputPanelView causes the picker to silently fail.
    private var chatLifecycleView: some View {
        chatWithObservers
            .fullScreenCover(isPresented: $showCamera) {
                CameraCapture(isPresented: $showCamera) { image in
                    selectedImages.append(image)
                }
                .ignoresSafeArea()
            }
            .alert("camera_permission_denied_title", isPresented: $showCameraPermissionDenied) {
                Button("Open Settings") {
                    if let url = URL(string: UIApplication.openSettingsURLString) {
                        UIApplication.shared.open(url)
                    }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("camera_chat_permission_denied_message")
            }
            .onChange(of: viewModel.voiceCorrectedText) { _, correctedText in
                if let text = correctedText {
                    messageText = text
                    isInputFocused = true
                    Task { @MainActor in viewModel.voiceCorrectedText = nil }
                    // Always reset recording state when text is ready — handles both
                    // successful AI correction and immediate fallback (no/lost connection).
                    voiceViewModel.recordingState = .idle
                }
            }
            .onChange(of: viewModel.isVoiceCorrectionPending) { _, pending in
                if !pending {
                    voiceViewModel.recordingState = .idle
                }
            }
    }

    var body: some View {
        chatLifecycleView
            .toolbar(.hidden, for: .navigationBar)
            .toolbarBackground(.hidden, for: .navigationBar)
            .navigationBarTitleDisplayMode(.inline)
            .navigationTitle("")
            .navigationBarBackButtonHidden(true)
            .navigationDestination(isPresented: $showingAgentConfig) {
                AgentConfigurationView(agentId: agentId)
            }
    }
    
    private func timeString(_ seconds: Int) -> String {
        String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var agentName: String {
        agentManager.agents.first { $0.id == agentId }?.name ?? String(localized: "chat_default_title")
    }

    private var agentColorHue: Float {
        agentManager.agents.first { $0.id == agentId }?.colorHue ?? 0.625
    }

    private var agentStatusColor: Color {
        guard let agent = agentManager.agents.first(where: { $0.id == agentId }) else { return .gray }
        if agent.isAuthenticated == false { return .orange }
        if agent.agentCommandError != nil { return .orange }
        switch agent.status {
        case .connected:    return .green
        case .reconnecting: return .orange
        default:            return .gray
        }
    }

    @ViewBuilder
    private func messageRow(for message: Message) -> some View {
        let selected = selectedForwardIds.contains(message.id)
        HStack(spacing: 0) {
            if isForwardMode {
                Button {
                    if selected {
                        selectedForwardIds.remove(message.id)
                    } else {
                        selectedForwardIds.insert(message.id)
                    }
                } label: {
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .foregroundStyle(selected ? .green : Color(.tertiaryLabel))
                        .font(.title2)
                        .padding(.leading, 4)
                        .padding(.trailing, 8)
                }
                .buttonStyle(.plain)
            }
            MessageBubble(
                message: message,
                viewModel: viewModel,
                chatAreaWidth: chatAreaWidth,
                isForwardMode: isForwardMode,
                isSelected: selected,
                onToggleStar: { viewModel.toggleStar(messageId: message.id) },
                onReply: { replyingToMessage = message; isInputFocused = true },
                onForward: { isForwardMode = true; selectedForwardIds = [message.id] }
            )
        }
        .id(message.id)
        // On Mac Catalyst, .contentShape(Rectangle()) makes the full row (including the
        // transparent spacer beside user bubbles) hittable at the SwiftUI level.  This
        // intercepts pointer events before UITextView can receive them, breaking text
        // selection for user (right-side) messages.  Skip it on Mac Catalyst — forward-
        // mode selection is a touch-only interaction and doesn't need spacer coverage there.
        #if !targetEnvironment(macCatalyst)
        .contentShape(Rectangle())
        #endif
        .onTapGesture {
            guard isForwardMode else { return }
            if selected {
                selectedForwardIds.remove(message.id)
            } else {
                selectedForwardIds.insert(message.id)
            }
        }
    }

    // MARK: - Custom header

    private var chatHeaderView: some View {
        HStack(spacing: 4) {
            Button { if let onDismiss { onDismiss() } else { dismiss() } } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 44, height: 44)
            }

            Button { showingAgentConfig = true } label: {
                HStack(spacing: 10) {
                    agentAvatarCircle(size: 36)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(agentName)
                            .font(.headline)
                            .foregroundColor(.primary)
                        if viewModel.showSessionIndicator {
                            Text(viewModel.sessionWasResumed == true
                                 ? String(localized: "chat_session_resumed")
                                 : String(localized: "chat_new_session"))
                                .font(.caption)
                                .foregroundColor(viewModel.sessionWasResumed == true ? .blue : .secondary)
                        }
                    }
                    Spacer(minLength: 0)
                }
            }
            .buttonStyle(.plain)

            handsFreeButton
            // Thread switcher — only shown on compact (iPhone) width; iPad uses sidebar
            threadSwitcherButton
        }
        .padding(.horizontal, 4)
        .frame(height: 52)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
        .background(Color(.systemBackground))
        .simultaneousGesture(TapGesture().onEnded { isInputFocused = false })
    }

    private var handsFreeButton: some View {
        Button { toggleHandsFree() } label: {
            Image(systemName: handsFreeCoordinator.isActive ? "headphones.circle.fill" : "headphones.circle")
                .font(.system(size: 22))
                .foregroundColor(handsFreeCoordinator.isActive ? .green : .accentColor)
                .frame(width: 44, height: 44)
        }
    }

    private func toggleHandsFree() {
        if handsFreeCoordinator.isActive {
            handsFreeCoordinator.stopSession()
        } else {
            handsFreeCoordinator.startSession(
                agentId: agentId,
                chatViewModel: viewModel,
                voiceInputViewModel: voiceViewModel,
                agentManager: agentManager
            )
        }
    }

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    @ViewBuilder
    private var threadSwitcherButton: some View {
        if horizontalSizeClass == .compact {
            Button {
                showThreadSwitcher = true
            } label: {
                Image(systemName: "square.stack")
                    .font(.system(size: 20))
                    .foregroundColor(.accentColor)
                    .frame(width: 44, height: 44)
            }
            .popover(isPresented: $showThreadSwitcher) {
                ThreadSwitcherView(
                    agentId: agentId,
                    currentThreadId: threadId,
                    onDismiss: { showThreadSwitcher = false }
                )
                .environmentObject(agentManager)
            }
        }
    }

    @ViewBuilder
    private func agentAvatarCircle(size: CGFloat) -> some View {
        ZStack {
            Circle().fill(agentStatusColor)
            if let img = loadedAvatarImage {
                Image(uiImage: img)
                    .resizable()
                    .scaledToFill()
                    .clipShape(Circle())
            } else {
                AgentIdenticon(name: agentName, colorHue: agentColorHue)
                    .frame(width: size, height: size)
            }
        }
        .frame(width: size, height: size)
    }
    
    private func applyCommand(_ command: AvailableCommand) {
        let hasInput = command.input != nil
        // Always include a trailing space so onChange(of: messageText) sees a space
        // and keeps commandQuery = nil. Without it, "/command" (no space) triggers
        // the onChange to re-open the picker immediately after we close it.
        messageText = "/\(command.name) "
        commandQuery = nil
        if hasInput { isInputFocused = true }
    }

    @ViewBuilder
    private func attachmentItem(icon: String?, slashLabel: String? = nil, label: String, color: Color, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                ZStack {
                    Circle().fill(color).frame(width: 56, height: 56)
                    if let icon {
                        Image(systemName: icon).foregroundColor(.white).font(.title2)
                    } else if let slashLabel {
                        Text(slashLabel).foregroundColor(.white).font(.system(.title2, design: .monospaced))
                    }
                }
                Text(LocalizedStringKey(label)).font(.caption).foregroundColor(.primary)
            }
            .frame(maxWidth: .infinity)
        }
    }

    @ViewBuilder
    private var commandPickerView: some View {
        let suggestions = viewModel.filteredCommands(for: commandQuery ?? "")
        if commandQuery != nil && !suggestions.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    ForEach(suggestions, id: \.name) { command in
                        Button {
                            applyCommand(command)
                        } label: {
                            HStack(spacing: 8) {
                                Text("/")
                                    .font(.system(.body, design: .monospaced))
                                    .foregroundColor(.blue)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(command.name)
                                        .font(.system(.body, design: .monospaced))
                                        .foregroundColor(.primary)
                                    Text(command.description)
                                        .font(.caption)
                                        .foregroundColor(.secondary)
                                        .lineLimit(1)
                                }
                                Spacer()
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                        }
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 280)
            .background(Color(.systemBackground))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .stroke(Color(.separator), lineWidth: 0.5)
            )
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .padding(.horizontal)
            .padding(.top, 4)
        }
    }

    private func handleCameraAction() {
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else { return }
        let status = AVCaptureDevice.authorizationStatus(for: .video)
        switch status {
        case .authorized:
            showCamera = true
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { granted in
                DispatchQueue.main.async {
                    if granted { showCamera = true } else { showCameraPermissionDenied = true }
                }
            }
        case .denied, .restricted:
            showCameraPermissionDenied = true
        @unknown default:
            break
        }
    }

    private func sendMessage() {
        let text = messageText.trimmingCharacters(in: .whitespacesAndNewlines)
        Logger.chat.debug("FILE-DEBUG: sendMessage called — text=\(text.isEmpty ? "(empty)" : "(has text)"), images=\(selectedImages.count), files=\(selectedFiles.count)")
        guard !text.isEmpty || !selectedImages.isEmpty || !selectedFiles.isEmpty else { return }
        let images = selectedImages
        let files = selectedFiles
        let replyContext = replyingToMessage
        messageText = ""
        selectedImages = []
        selectedFiles = []
        replyingToMessage = nil
        isInputFocused = false
        let finalText: String
        if let reply = replyContext, !reply.text.isEmpty {
            finalText = "> \(reply.text)\n\n\(text)"
        } else {
            finalText = text
        }
        Task {
            await viewModel.sendMessage(finalText, images: images, files: files)
        }
    }

    @ViewBuilder
    private var inputAreaView: some View {
        VStack(spacing: 0) {
            if handsFreeCoordinator.isActive {
                // Input is managed by HandsFreeCoordinator — hide the normal input bar
                EmptyView()
            } else if isForwardMode {
                forwardModeToolbar
            } else if voiceViewModel.recordingState.isActiveRecording {
                voiceRecordingView
            } else if case .processing = voiceViewModel.recordingState {
                HStack(spacing: 8) {
                    ProgressView().scaleEffect(0.8)
                    Text("Converting speech to text...")
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity)
                .padding()
            } else {
                normalInputView
            }
        }
    }

    @ViewBuilder
    private var voiceRecordingView: some View {
        let isPaused = { if case .paused = voiceViewModel.recordingState { return true }; return false }()
        VStack(spacing: 8) {
            HStack(spacing: 10) {
                Image(systemName: "play.fill")
                    .foregroundColor(.secondary)
                    .font(.caption)
                WaveformView(samples: voiceViewModel.waveformSamples)
                Text(timeString(voiceViewModel.elapsedSeconds))
                    .font(.subheadline.monospacedDigit())
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity)
            .background(Color(.systemGray5).opacity(0.8))
            .clipShape(Capsule())
            .padding(.horizontal)
            .padding(.top, 8)

            if voiceViewModel.onDeviceUnavailable {
                Text("voice_cloud_recognition_note")
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal)
            }

            HStack {
                Button { voiceViewModel.cancelRecording() } label: {
                    Image(systemName: "trash").font(.title2).foregroundColor(.red)
                }
                Spacer()
                Button {
                    if isPaused { voiceViewModel.resumeRecording() } else { voiceViewModel.pauseRecording() }
                } label: {
                    Image(systemName: isPaused ? "mic.fill" : "pause.fill")
                        .font(.title2)
                        .foregroundColor(.red)
                        .scaleEffect(isPaused ? 1.0 : 1.0 + CGFloat(voiceViewModel.waveformSamples.last ?? 0) * 0.4)
                        .animation(.easeOut(duration: 0.08), value: voiceViewModel.waveformSamples.last)
                }
                Spacer()
                Button { voiceViewModel.stopRecording() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.largeTitle).foregroundColor(.green)
                }
            }
            .padding(.horizontal, 32)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private var normalInputView: some View {
        VStack(spacing: 0) {
            if !selectedImages.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(selectedImages.indices, id: \.self) { i in
                            ZStack(alignment: .topTrailing) {
                                Image(uiImage: selectedImages[i])
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 64, height: 64)
                                    .clipped()
                                    .cornerRadius(8)
                                Button { selectedImages.remove(at: i) } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundColor(.white)
                                        .background(Color.black.opacity(0.4).clipShape(Circle()))
                                }
                                .padding(4)
                            }
                        }
                    }
                    .padding(.horizontal)
                }
                .frame(height: 80)
                .background(Color(.systemGroupedBackground))
            }
            if !selectedFiles.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(selectedFiles.indices, id: \.self) { i in
                            fileChip(for: selectedFiles[i]) { selectedFiles.remove(at: i) }
                        }
                    }
                    .padding(.horizontal)
                }
                .padding(.vertical, 6)
                .background(Color(.systemGroupedBackground))
                .onAppear { Logger.chat.debug("FILE-DEBUG: file chips bar VISIBLE with \(selectedFiles.count) file(s)") }
            }
            if let reply = replyingToMessage {
                replyPreviewBar(reply: reply)
            }
            commandPickerView
            if showAttachmentPanel {
                attachmentPanelView
            }
            inputBarView
        }
    }

    @ViewBuilder
    private func replyPreviewBar(reply: Message) -> some View {
        HStack(spacing: 8) {
            Image(systemName: "arrowshape.turn.up.left.fill")
                .foregroundStyle(.secondary)
                .font(.caption)
            VStack(alignment: .leading, spacing: 2) {
                Text(reply.sender == .user ? "reply_from_you" : "reply_from_agent")
                    .font(.caption2)
                    .fontWeight(.semibold)
                    .foregroundStyle(.secondary)
                Text(reply.text.isEmpty ? "reply_image_placeholder" : reply.text)
                    .font(.caption)
                    .lineLimit(2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Button { replyingToMessage = nil } label: {
                Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(.regularMaterial)
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .padding(.horizontal, 12)
        .padding(.bottom, 4)
    }

    @ViewBuilder
    private var attachmentPanelView: some View {
        Grid(horizontalSpacing: 8, verticalSpacing: 16) {
            GridRow {
                attachmentItem(icon: "photo", label: "attachment_photos", color: .blue) {
                    showAttachmentPanel = false; showPhotoPicker = true
                }
                attachmentItem(icon: "camera", label: "camera_label", color: .indigo) {
                    showAttachmentPanel = false; handleCameraAction()
                }
                attachmentItem(icon: "paperclip", label: "files_label", color: .green) {
                    showAttachmentPanel = false
                    Logger.chat.debug("FILE-DEBUG: presenting UIDocumentPicker via UIKit")
                    presentDocumentPickerViaUIKit()
                }
                attachmentItem(icon: nil, slashLabel: "/", label: "attachment_commands", color: .purple) {
                    guard isAgentConnected else { showNotConnectedAlert = true; return }
                    showAttachmentPanel = false; commandQuery = ""
                }
            }
            if horizontalSizeClass == .compact {
                GridRow {
                    attachmentItem(icon: "brain", label: "attachment_memory", color: .orange) {
                        guard isAgentConnected else { showNotConnectedAlert = true; return }
                        showAttachmentPanel = false; showMemoryEntry = true
                    }
                    attachmentItem(icon: "clock", label: "attachment_task", color: .cyan) {
                        guard isAgentConnected else { showNotConnectedAlert = true; return }
                        showAttachmentPanel = false; showTaskCreate = true
                    }
                    attachmentItem(icon: "arrow.counterclockwise", label: "attachment_clear_session", color: .red) {
                        guard isAgentConnected else { showNotConnectedAlert = true; return }
                        showAttachmentPanel = false; showClearSessionAlert = true
                    }
                    attachmentItem(icon: "desktopcomputer", label: "attachment_computer", color: .teal) {
                        guard isAgentConnected else { showNotConnectedAlert = true; return }
                        showAttachmentPanel = false
                        openComputerFileBrowser()
                    }
                }
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 16)
        .background(Color(.systemBackground))
        .transition(.move(edge: .bottom).combined(with: .opacity))
    }

    private func openComputerFileBrowser() {
        computerFileService.client = viewModel.acpClient
        viewModel.acpClient?.onFileBrowseNotification = { [weak computerFileService] notif in
            Task { @MainActor in computerFileService?.handleNotification(notif) }
        }
        showComputerFileBrowser = true
    }

    @ViewBuilder
    private var inputBarView: some View {
        HStack(spacing: 12) {
            Button {
                withAnimation(.easeInOut(duration: 0.2)) {
                    showAttachmentPanel.toggle()
                    if showAttachmentPanel { commandQuery = nil }
                }
            } label: {
                Image(systemName: "plus")
                    .font(.system(size: 25))
                    .foregroundColor(showAttachmentPanel ? .accentColor : .blue)
            }
            MessageTextField(text: $messageText, isFocused: $isInputFocused, onSend: sendMessage, fontSize: inputFontSize) { transcript in
                if isVoiceCorrectionEnabled {
                    voiceViewModel.recordingState = .processing
                    Task { await viewModel.sendVoiceCorrectionRequest(transcript) }
                } else {
                    messageText = transcript
                    isInputFocused = true
                }
            }
            if messageText.isEmpty {
                Button {
                    voiceViewModel.onTranscriptReady = { transcript in
                        if isVoiceCorrectionEnabled {
                            Task { await viewModel.sendVoiceCorrectionRequest(transcript) }
                        } else {
                            viewModel.voiceCorrectedText = transcript
                        }
                    }
                    voiceViewModel.startRecording()
                } label: {
                    Image(systemName: "mic").font(.system(size: 25)).foregroundColor(.blue)
                }
                .disabled(viewModel.isVoiceCorrectionPending)
            } else {
                Button { sendMessage() } label: {
                    Image(systemName: "arrow.up.circle.fill").font(.system(size: 25)).foregroundColor(.blue)
                }
                .disabled(viewModel.isSending)
            }
        }
        .padding()
    }

    private var forwardModeToolbar: some View {
        HStack {
            Button("Cancel") {
                isForwardMode = false
                selectedForwardIds = []
            }
            .foregroundStyle(.secondary)
            Spacer()
            Text(selectedForwardIds.isEmpty
                 ? String(localized: "forward_none_selected")
                 : String(format: String(localized: "forward_count_selected"), selectedForwardIds.count))
                .font(.subheadline)
                .foregroundStyle(.primary)
            Spacer()
            Button {
                showForwardAgentPicker = true
            } label: {
                Label("forward_send_button", systemImage: "arrowshape.turn.up.right.fill")
            }
            .disabled(selectedForwardIds.isEmpty)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
        .background(Color(.systemBackground))
    }

    private func forwardSelectedMessages(to destAgentId: String) {
        let ordered = displayedMessages.filter { selectedForwardIds.contains($0.id) }
        guard !ordered.isEmpty else { return }
        let combinedText = ordered.map(\.text).filter { !$0.isEmpty }.joined(separator: "\n\n")
        isForwardMode = false
        selectedForwardIds = []
        if destAgentId == agentId {
            Task { await viewModel.sendMessage(combinedText) }
        } else {
            agentManager.pendingForwardText[destAgentId] = combinedText
            agentManager.forwardNavigationRequest = destAgentId
        }
    }

    private func presentDocumentPickerViaUIKit() {
        guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
              let rootVC = scene.keyWindow?.rootViewController else {
            Logger.chat.error("FILE-DEBUG: no rootViewController found")
            return
        }
        // Walk up to the top-most presented VC
        var topVC = rootVC
        while let presented = topVC.presentedViewController { topVC = presented }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: [.item], asCopy: true)
        picker.allowsMultipleSelection = true
        let coordinator = DocumentPickerCoordinator { [self] urls in
            Task { await handleFileImporterResult(.success(urls)) }
            self.documentPickerCoordinator = nil
        }
        picker.delegate = coordinator
        documentPickerCoordinator = coordinator  // prevent ARC from releasing the delegate

        Logger.chat.debug("FILE-DEBUG: presenting UIDocumentPicker from \(String(describing: type(of: topVC)))")
        topVC.present(picker, animated: true)
    }

    private func handleFileImporterResult(_ result: Result<[URL], Error>) async {
        Logger.chat.debug("FILE-DEBUG: handleFileImporterResult called")
        switch result {
        case .failure(let error):
            Logger.chat.error("FILE-DEBUG: fileImporter FAILURE: \(error.localizedDescription)")
            fileErrorMessage = error.localizedDescription
            showingFileError = true
        case .success(let urls):
            Logger.chat.debug("FILE-DEBUG: fileImporter SUCCESS, \(urls.count) URL(s) selected")
            for (i, url) in urls.enumerated() {
                Logger.chat.debug("FILE-DEBUG: URL[\(i)]: \(url.path), isFileURL: \(url.isFileURL)")
            }
            var newFiles: [FileAttachment] = []
            var errorMessages: [String] = []
            for url in urls {
                let gotAccess = url.startAccessingSecurityScopedResource()
                Logger.chat.debug("FILE-DEBUG: securityScopedAccess for \(url.lastPathComponent): \(gotAccess)")
                defer { if gotAccess { url.stopAccessingSecurityScopedResource() } }
                do {
                    let data = try Data(contentsOf: url)
                    Logger.chat.debug("FILE-DEBUG: read \(data.count) bytes from \(url.lastPathComponent)")
                    guard data.count <= 10 * 1024 * 1024 else {
                        Logger.chat.warning("FILE-DEBUG: file too large: \(data.count) bytes")
                        errorMessages.append(String(format: String(localized: "file_too_large_error"), url.lastPathComponent))
                        continue
                    }
                    let mimeType = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
                    Logger.chat.debug("FILE-DEBUG: mimeType=\(mimeType), creating FileAttachment for \(url.lastPathComponent)")
                    newFiles.append(FileAttachment(name: url.lastPathComponent, data: data, mimeType: mimeType))
                } catch {
                    Logger.chat.error("FILE-DEBUG: Data(contentsOf:) FAILED for \(url.lastPathComponent): \(error.localizedDescription)")
                    errorMessages.append(String(format: String(localized: "file_load_error"), url.lastPathComponent))
                }
            }
            Logger.chat.debug("FILE-DEBUG: appending \(newFiles.count) file(s) to selectedFiles (was \(selectedFiles.count))")
            selectedFiles.append(contentsOf: newFiles)
            Logger.chat.debug("FILE-DEBUG: selectedFiles now has \(selectedFiles.count) file(s)")
            if !errorMessages.isEmpty {
                fileErrorMessage = errorMessages.joined(separator: "\n")
                showingFileError = true
            }
        }
    }

    private func fileChip(for file: FileAttachment, onRemove: @escaping () -> Void) -> some View {
        HStack(spacing: 4) {
            Image(systemName: fileIconName(mimeType: file.mimeType))
                .font(.caption)
                .foregroundColor(.secondary)
            Text(file.name)
                .font(.caption)
                .lineLimit(1)
                .frame(maxWidth: 120)
            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color(.systemGray5))
        .cornerRadius(8)
    }
}

private func fileIconName(mimeType: String) -> String {
    if mimeType.contains("pdf") { return "doc.fill" }
    if mimeType.hasPrefix("text/") { return "doc.text.fill" }
    return "doc.fill"
}

// MARK: - DocumentPickerCoordinator

/// Presents UIDocumentPickerViewController directly via UIKit, bypassing
/// SwiftUI's broken `.fileImporter` and `.sheet` on Mac Catalyst.
private final class DocumentPickerCoordinator: NSObject, UIDocumentPickerDelegate {
    let onPick: ([URL]) -> Void
    init(onPick: @escaping ([URL]) -> Void) { self.onPick = onPick }

    func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Logger.chat.debug("FILE-DEBUG: documentPicker didPickDocumentsAt: \(urls.count) file(s)")
        for (i, url) in urls.enumerated() {
            Logger.chat.debug("FILE-DEBUG: picked[\(i)]: \(url.lastPathComponent)")
        }
        onPick(urls)
    }

    func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Logger.chat.debug("FILE-DEBUG: documentPicker cancelled")
    }
}

// MARK: - MessageTextField

class DictationTextView: UITextView {
    var onDictationResult: ((String) -> Void)?
    var onSend: (() -> Void)?

    // Clear partial live-transcription text, route final transcript to AI.
    override func insertDictationResult(_ dictationResult: [UIDictationPhrase]) {
        text = ""
        let transcript = dictationResult.map(\.text).joined()
        onDictationResult?(transcript)
    }

    // On Mac Catalyst plain Return sends; on iOS Cmd+Return sends (Return inserts newline).
    override var keyCommands: [UIKeyCommand]? {
        #if targetEnvironment(macCatalyst)
        return [UIKeyCommand(title: "Send", action: #selector(handleSendCommand), input: "\r", modifierFlags: [])]
        #else
        return [UIKeyCommand(title: "Send", action: #selector(handleSendCommand), input: "\r", modifierFlags: .command)]
        #endif
    }

    @objc private func handleSendCommand() {
        onSend?()
    }
}

struct MessageTextField: UIViewRepresentable {
    @Binding var text: String
    @Binding var isFocused: Bool
    var onSend: (() -> Void)? = nil
    var fontSize: CGFloat? = nil
    let onDictationResult: (String) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> DictationTextView {
        let view = DictationTextView()
        view.onDictationResult = onDictationResult
        view.onSend = onSend
        view.delegate = context.coordinator
        view.font = .preferredFont(forTextStyle: .body)
        view.isScrollEnabled = false
        view.backgroundColor = UIColor.secondarySystemBackground
        view.layer.cornerRadius = 8
        view.layer.borderWidth = 0.5
        view.layer.borderColor = UIColor.separator.cgColor
        view.textContainerInset = UIEdgeInsets(top: 12, left: 6, bottom: 12, right: 6)
        view.textContainer.lineFragmentPadding = 0
        return view
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: DictationTextView, context: Context) -> CGSize? {
        let width = max(proposal.width ?? uiView.bounds.width, 1)
        let lineHeight = uiView.font?.lineHeight ?? 20
        let insets = uiView.textContainerInset
        let maxHeight = lineHeight * 5 + insets.top + insets.bottom
        let fitting = uiView.sizeThatFits(CGSize(width: width, height: .greatestFiniteMagnitude))
        return CGSize(width: width, height: min(fitting.height, maxHeight))
    }

    func updateUIView(_ view: DictationTextView, context: Context) {
        // Apply font size setting
        if let fontSize {
            let newFont = UIFont.systemFont(ofSize: fontSize)
            if view.font?.pointSize != fontSize { view.font = newFont }
        }
        // Sync text (skip when showing placeholder)
        if view.textColor != .placeholderText && view.text != text {
            view.text = text
        } else if view.textColor == .placeholderText && !text.isEmpty {
            view.text = text
            view.textColor = .label
        }
        // Enable scrolling once content exceeds 5-line cap
        let insets = view.textContainerInset
        let maxHeight = (view.font?.lineHeight ?? 20) * 5 + insets.top + insets.bottom
        let needed = view.sizeThatFits(CGSize(width: max(view.bounds.width, 1), height: .greatestFiniteMagnitude)).height
        view.isScrollEnabled = needed > maxHeight
        // Focus
        if isFocused && !view.isFirstResponder { view.becomeFirstResponder() }
        else if !isFocused && view.isFirstResponder {
            // Defer resignFirstResponder to the next run-loop turn so it fires
            // outside SwiftUI's current render pass. Resigning synchronously here
            // triggers the keyboard-dismiss notification mid-render, causing the
            // keyboard safe-area inset to clear before the layout re-pass runs —
            // which leaves the input bar floating at the keyboard's old position.
            DispatchQueue.main.async { view.resignFirstResponder() }
        }
    }

    class Coordinator: NSObject, UITextViewDelegate {
        var parent: MessageTextField
        init(_ parent: MessageTextField) { self.parent = parent }

        func textViewDidChange(_ textView: UITextView) {
            if textView.textColor != .placeholderText {
                parent.text = textView.text
            }
        }

        func textViewDidBeginEditing(_ textView: UITextView) {
            if textView.textColor == .placeholderText {
                textView.text = ""
                textView.textColor = .label
            }
            // Defer the binding write — UIKit can call this synchronously during its own
            // layout pass; mutating a @Binding mid-render triggers "Modifying state during
            // view update". Same pattern as textViewDidEndEditing.
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = true
            }
        }

        func textViewDidEndEditing(_ textView: UITextView) {
            if textView.text.isEmpty {
                textView.text = String(localized: "Message")
                textView.textColor = .placeholderText
            }
            // Defer the binding write — UIKit fires this delegate synchronously inside
            // UIView.resignFirstResponder(), which can be called from SwiftUI's updateUIView
            // pass. Mutating a @Binding mid-render triggers the "Modifying state during view
            // update" warning, so schedule it for the next run-loop turn instead.
            DispatchQueue.main.async { [weak self] in
                self?.parent.isFocused = false
            }
        }
    }
}

struct WaveformView: View {
    let samples: [Float]
    var body: some View {
        HStack(alignment: .center, spacing: 2) {
            ForEach(samples.indices, id: \.self) { i in
                RoundedRectangle(cornerRadius: 2)
                    .fill(Color.green)
                    .frame(width: 3, height: max(4, CGFloat(samples[i]) * 36 + 4))
                    .animation(.easeOut(duration: 0.08), value: samples[i])
            }
        }
        .frame(height: 44)
    }
}

struct MessageBubble: View {
    let message: Message
    let viewModel: ChatViewModel
    let chatAreaWidth: CGFloat
    let isForwardMode: Bool
    let isSelected: Bool
    let onToggleStar: () -> Void
    let onReply: () -> Void
    let onForward: () -> Void

    @AppStorage("chatTextSize") private var chatTextSize: String = "medium"
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var maxBubbleWidth: CGFloat {
        // Use actual chat area width (passed from GeometryReader) instead of
        // screen width — on Mac Catalyst / iPad with sidebar, the screen width
        // is much larger than the chat pane.
        let baseWidth = chatAreaWidth
        return baseWidth * (horizontalSizeClass == .regular ? 0.80 : 0.85)
    }

    /// Measures the text to determine how wide the bubble needs to be.
    /// Short messages get a compact bubble; long messages fill maxBubbleWidth.
    /// Cached as @State because NSString.boundingRect is expensive — without
    /// caching, every keystroke in the input field triggers SwiftUI to
    /// re-evaluate all bubble bodies and re-measure text.
    /// The cache is keyed by text count so it invalidates during streaming
    /// (where message.text grows with each chunk).
    @State private var _cachedBubbleWidth: CGFloat?
    @State private var _cachedBubbleTextCount: Int = -1
    @State private var _cachedChatAreaWidth: CGFloat = -1
    private var bubbleContentWidth: CGFloat {
        if let cached = _cachedBubbleWidth,
           message.text.count == _cachedBubbleTextCount,
           chatAreaWidth == _cachedChatAreaWidth { return cached }
        let width = computeBubbleContentWidth()
        let count = message.text.count
        let areaW = chatAreaWidth
        DispatchQueue.main.async { _cachedBubbleWidth = width; _cachedBubbleTextCount = count; _cachedChatAreaWidth = areaW }
        return width
    }
    private func computeBubbleContentWidth() -> CGFloat {
        // Agent messages always use full width — avoids jarring width
        // growth during streaming as text arrives chunk by chunk.
        if message.sender == .agent { return maxBubbleWidth }
        // Messages with attachments always use full width
        if message.images?.isEmpty == false || message.files?.isEmpty == false {
            return maxBubbleWidth
        }
        guard !message.text.isEmpty else { return maxBubbleWidth }
        let font = UIFont.systemFont(ofSize: bodyFontSize)
        let bubblePadding: CGFloat = 24 // 12pt padding on each side
        let maxTextWidth = maxBubbleWidth - bubblePadding
        let boundingRect = (message.text as NSString).boundingRect(
            with: CGSize(width: maxTextWidth, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            attributes: [.font: font],
            context: nil
        )
        return min(ceil(boundingRect.size.width) + bubblePadding + 16, maxBubbleWidth)
    }

    private var textSizeScale: CGFloat {
        switch chatTextSize {
        case "small": return 0.75
        case "large": return 1.25
        default: return 1.0
        }
    }

    private var bodyFontSize: CGFloat {
        UIFont.preferredFont(forTextStyle: .body).pointSize * textSizeScale
    }

    private var subheadlineFontSize: CGFloat {
        UIFont.preferredFont(forTextStyle: .subheadline).pointSize * textSizeScale
    }

    #if targetEnvironment(macCatalyst)
    @State private var isHovered = false
    #endif

    var body: some View {
        let isAgent = message.sender == .agent

        // On Mac Catalyst, UIViewRepresentable hit-testing is broken for
        // VStack(alignment: .trailing): the UITextView's hit rect is computed in
        // an incorrect coordinate space, making user-bubble text unselectable.
        // Fix: always use .leading on Mac Catalyst and right-align the timestamp
        // row explicitly with a leading Spacer inside the HStack.
        #if targetEnvironment(macCatalyst)
        let vStackAlignment: HorizontalAlignment = .leading
        #else
        let vStackAlignment: HorizontalAlignment = isAgent ? .leading : .trailing
        #endif

        HStack {
            if !isAgent { Spacer(minLength: 0) }
            VStack(alignment: isAgent ? .leading : .trailing, spacing: 4) {
                if message.type == .toolApprovalRequest {
                    toolApprovalView
                } else if message.type == .thought {
                    thoughtBubbleView
                } else if message.type == .toolStatus {
                    toolStatusBubbleView
                } else if message.type == .slashCommand {
                    slashCommandBubbleView
                } else {
                    textBubbleView
                }

                HStack(spacing: 4) {
                    #if targetEnvironment(macCatalyst)
                    if !isAgent { Spacer(minLength: 0) }
                    #endif
                    Text(timeString)
                        .font(.caption2)
                        .foregroundColor(.secondary)

                    if message.sender == .user {
                        statusIcon
                    }

                    if message.isStarred {
                        Image(systemName: "star.fill")
                            .font(.caption2)
                            .foregroundColor(.yellow)
                    }
                }
            }
            .frame(maxWidth: bubbleContentWidth, alignment: isAgent ? .leading : .trailing)
            if isAgent { Spacer(minLength: 0) }
        }
    }
    
    @ViewBuilder
    private var textBubbleView: some View {
        // On Mac Catalyst, .contextMenu wraps the UIViewRepresentable container with
        // NSContextMenuInteraction, which intercepts right-click (and can swallow left-click)
        // before UITextView can handle its own native selection menu.  Removing the modifier
        // on Catalyst lets UITextView handle right-click natively (Copy, Select All appear
        // in the system menu), which fixes both link tapping and text selection for all
        // message bubbles — including user (blue) bubbles where the UITextView fills the
        // entire bubble area and no click would otherwise escape to UITextView.
        #if targetEnvironment(macCatalyst)
        withBubbleMenu { textBubbleCore }
        #else
        textBubbleCore
            .contextMenu {
                if !isForwardMode {
                    Button {
                        onReply()
                    } label: {
                        Label("reply_message", systemImage: "arrowshape.turn.up.left")
                    }
                    Button {
                        onForward()
                    } label: {
                        Label("forward_message", systemImage: "arrowshape.turn.up.right")
                    }
                    Button {
                        onToggleStar()
                    } label: {
                        Label(message.isStarred ? "unstar_message" : "star_message",
                              systemImage: message.isStarred ? "star.slash.fill" : "star.fill")
                    }
                    .tint(.yellow)
                    if !message.text.isEmpty {
                        Button {
                            UIPasteboard.general.string = message.text
                        } label: {
                            Label("Copy", systemImage: "doc.on.doc")
                        }
                    }
                }
            }
        #endif
    }

    @ViewBuilder
    private var textBubbleCore: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let images = message.images, !images.isEmpty {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 6) {
                        ForEach(images.indices, id: \.self) { i in
                            if let uiImage = UIImage(data: images[i]) {
                                Image(uiImage: uiImage)
                                    .resizable()
                                    .scaledToFill()
                                    .frame(width: 80, height: 80)
                                    .clipped()
                                    .cornerRadius(8)
                            }
                        }
                    }
                }
            }
            if let files = message.files, !files.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(files.indices, id: \.self) { i in
                        HStack(spacing: 6) {
                            Image(systemName: fileIconName(mimeType: files[i].mimeType))
                                .font(.caption)
                            Text(files[i].name)
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 5)
                        .background(Color.white.opacity(0.15))
                        .cornerRadius(6)
                    }
                }
            }
            if !message.text.isEmpty {
                #if targetEnvironment(macCatalyst)
                // When the entire message is wrapped in a ```markdown fence,
                // unwrap and render via Markdown() directly. parseCodeBlocks
                // can't handle nested fences (inner ```bash etc.) and would
                // split the content incorrectly.
                if message.sender == .agent,
                   let unwrapped = Self.unwrapMarkdownFence(message.text) {
                    Markdown(unwrapped)
                        .markdownBlockStyle(\.codeBlock) { CodeBlockView(config: $0) }
                        .markdownTextStyle(\.text) { FontSize(bodyFontSize) }
                        .textSelection(.enabled)
                }
                // For agent messages with fenced code blocks, split into segments
                // so code blocks get Splash syntax highlighting while text segments
                // keep native UITextView selection via SelectableMessageText.
                else if message.sender == .agent && message.text.contains("```") {
                    let segments = parseCodeBlocks(message.text)
                    ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                        switch segment {
                        case .text(let text):
                            SelectableMessageText(
                                text: text,
                                textColor: textColor,
                                fontSize: bodyFontSize,
                                isUserBubble: false,
                                onToggleStar: onToggleStar,
                                onReply: onReply,
                                onForward: onForward,
                                isStarred: message.isStarred,
                                isForwardMode: isForwardMode
                            )
                        case .codeBlock(let language, let code):
                            if CodeBlockView.isMarkdownLanguage(language) {
                                Markdown(code)
                                    .markdownBlockStyle(\.codeBlock) { CodeBlockView(config: $0) }
                                    .markdownTextStyle(\.text) { FontSize(bodyFontSize) }
                                    .textSelection(.enabled)
                            } else {
                                CatalystCodeBlockView(language: language, code: code)
                            }
                        }
                    }
                } else {
                    SelectableMessageText(
                        text: message.text,
                        textColor: textColor,
                        fontSize: bodyFontSize,
                        isUserBubble: message.sender == .user,
                        onToggleStar: onToggleStar,
                        onReply: onReply,
                        onForward: onForward,
                        isStarred: message.isStarred,
                        isForwardMode: isForwardMode
                    )
                }
                #else
                Markdown(message.text)
                    .markdownBlockStyle(\.codeBlock) { CodeBlockView(config: $0) }
                    .markdownTextStyle(\.text) { FontSize(bodyFontSize) }
                    .textSelection(.enabled)
                #endif
            }
        }
        .padding(12)
        .background(backgroundColor)
        .foregroundColor(textColor)
        .cornerRadius(16)
    }

    @ViewBuilder
    private var slashCommandBubbleView: some View {
        HStack(spacing: 4) {
            Text("/")
                .font(.system(size: subheadlineFontSize, design: .monospaced))
                .foregroundColor(.accentColor)
            Text(message.text.drop(while: { $0 == "/" }).trimmingCharacters(in: .whitespaces))
                .font(.system(size: subheadlineFontSize, design: .monospaced))
                .foregroundColor(.primary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Color(.systemGray5))
        .clipShape(Capsule())
    }

    @ViewBuilder
    private var thoughtBubbleView: some View {
        #if targetEnvironment(macCatalyst)
        withBubbleMenu {
            SelectableMessageText(
                text: message.text,
                textColor: .purple,
                fontSize: subheadlineFontSize,
                isItalic: true,
                onToggleStar: onToggleStar,
                onReply: onReply,
                onForward: onForward,
                isStarred: message.isStarred,
                isForwardMode: isForwardMode
            )
            .padding(10)
            .background(Color.purple.opacity(0.12))
            .background(Color(.systemBackground))
            .cornerRadius(12)
        }
        #else
        Text(message.text)
            .font(.system(size: subheadlineFontSize))
            .italic()
            .textSelection(.enabled)
            .padding(10)
            .background(Color.purple.opacity(0.12))
            .background(Color(.systemBackground))
            .foregroundColor(.purple)
            .cornerRadius(12)
        #endif
    }

    @ViewBuilder
    private var toolStatusBubbleView: some View {
        #if targetEnvironment(macCatalyst)
        withBubbleMenu {
            toolStatusBubbleCore
        }
        #else
        toolStatusBubbleCore
        #endif
    }

    @ViewBuilder
    private var toolStatusBubbleCore: some View {
        HStack(spacing: 8) {
            Image(systemName: "gear")
            #if targetEnvironment(macCatalyst)
            SelectableMessageText(
                text: message.text,
                textColor: .blue,
                fontSize: subheadlineFontSize,
                onToggleStar: onToggleStar,
                onReply: onReply,
                onForward: onForward,
                isStarred: message.isStarred,
                isForwardMode: isForwardMode
            )
            #else
            Text(message.text)
                .font(.system(size: subheadlineFontSize))
                .textSelection(.enabled)
            #endif
        }
        .padding(10)
        .background(Color.blue.opacity(0.12))
        .background(Color(.systemBackground))
        .foregroundColor(.blue)
        .cornerRadius(12)
    }

    @ViewBuilder
    private var toolApprovalView: some View {
        VStack(alignment: .leading, spacing: 12) {
            // Show the tool request text
            Text(message.text)
                .font(.system(size: bodyFontSize))
                .padding(12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.orange.opacity(0.12))
                .background(Color(.systemBackground))
                .cornerRadius(12)
            
            // Show approval buttons if not yet decided
            if let toolApproval = message.toolApproval, toolApproval.approved == nil {
                // Show dynamic options if available
                if !toolApproval.options.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(toolApproval.options) { option in
                            Button {
                                Task {
                                    await viewModel.approveTool(messageId: message.id, optionId: option.optionId)
                                }
                            } label: {
                                HStack {
                                    Image(systemName: option.kind.hasPrefix("allow") ? "checkmark.circle.fill" : "xmark.circle.fill")
                                    Text(option.name)
                                }
                                .padding(.horizontal, 16)
                                .padding(.vertical, 8)
                                .frame(maxWidth: .infinity)
                                .background(option.kind.hasPrefix("allow") ? Color.green : Color.red)
                                .foregroundColor(.white)
                                .cornerRadius(8)
                            }
                        }
                    }
                } else {
                    // Fallback to simple approve/reject if no options provided
                    HStack(spacing: 12) {
                        Button {
                            Task {
                                await viewModel.approveTool(messageId: message.id)
                            }
                        } label: {
                            HStack {
                                Image(systemName: "checkmark.circle.fill")
                                Text("Approve")
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.green)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                        }
                        
                        Button {
                            Task {
                                await viewModel.rejectTool(messageId: message.id)
                            }
                        } label: {
                            HStack {
                                Image(systemName: "xmark.circle.fill")
                                Text("Reject")
                            }
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(Color.red)
                            .foregroundColor(.white)
                            .cornerRadius(8)
                        }
                    }
                }
            } else if let toolApproval = message.toolApproval {
                // Show approval status
                HStack {
                    Image(systemName: toolApproval.approved == true ? "checkmark.circle.fill" : "xmark.circle.fill")
                    Text(toolApproval.approved == true ? "Approved" : "Rejected")
                }
                .font(.caption)
                .foregroundColor(toolApproval.approved == true ? .green : .red)
                .padding(.horizontal, 12)
                .padding(.vertical, 6)
                .background(Color.secondary.opacity(0.1))
                .cornerRadius(8)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(Color.orange.opacity(0.05))
        .cornerRadius(16)
        .overlay(
            RoundedRectangle(cornerRadius: 16)
                .stroke(Color.orange.opacity(0.3), lineWidth: 2)
        )
    }
    
    private var backgroundColor: Color {
        message.sender == .user ? .blue : Color(UIColor { traits in
            traits.userInterfaceStyle == .dark ? UIColor(white: 0.15, alpha: 1) : .systemGray6
        })
    }
    
    private var textColor: Color {
        message.sender == .user ? .white : .primary
    }
    
    /// If the text is entirely wrapped in a ```markdown or ```md fence,
    /// returns the inner content with the outer fences stripped. Returns nil otherwise.
    static func unwrapMarkdownFence(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()
        guard lower.hasPrefix("```markdown") || lower.hasPrefix("```md") else { return nil }
        guard trimmed.hasSuffix("```") else { return nil }
        // Strip the opening fence line and closing ```
        let lines = trimmed.components(separatedBy: "\n")
        guard lines.count >= 2 else { return nil }
        let inner = lines.dropFirst().dropLast().joined(separator: "\n")
        // Verify the closing ``` is on its own line (last line after dropLast is not the content)
        let lastLine = lines.last!.trimmingCharacters(in: .whitespaces)
        guard lastLine == "```" else { return nil }
        return inner
    }

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.timeStyle = .short
        return f
    }()

    private var timeString: String {
        Self.timeFormatter.string(from: message.timestamp)
    }
    
    @ViewBuilder
    private var statusIcon: some View {
        switch message.status {
        case .sending:
            Image(systemName: "clock")
                .font(.caption2)
                .foregroundColor(.secondary)
        case .sent:
            Image(systemName: "checkmark")
                .font(.caption2)
                .foregroundColor(.secondary)
        case .error:
            Image(systemName: "exclamationmark.circle")
                .font(.caption2)
                .foregroundColor(.red)
        }
    }

    // MARK: - Mac Catalyst hover chevron menu

    #if targetEnvironment(macCatalyst)
    /// Wraps a bubble view with a hover-reveal chevron dropdown menu (WhatsApp-style).
    private func withBubbleMenu<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        content()
            .overlay(alignment: .topTrailing) {
                if isHovered && !isForwardMode {
                    Menu {
                        Button { onReply() } label: {
                            Label("reply_message", systemImage: "arrowshape.turn.up.left")
                        }
                        Button { onForward() } label: {
                            Label("forward_message", systemImage: "arrowshape.turn.up.right")
                        }
                        Button { onToggleStar() } label: {
                            Label(message.isStarred ? "unstar_message" : "star_message",
                                  systemImage: message.isStarred ? "star.slash.fill" : "star.fill")
                        }
                        if !message.text.isEmpty {
                            Button {
                                UIPasteboard.general.string = message.text
                            } label: {
                                Label("Copy", systemImage: "doc.on.doc")
                            }
                        }
                    } label: {
                        Image(systemName: "chevron.down")
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.primary)
                            .padding(8)
                            .background(.ultraThinMaterial)
                            .clipShape(Circle())
                    }
                    .padding(6)
                }
            }
            .onHover { isHovered = $0 }
    }
    #endif

}

private struct ChatDateSeparator: View {
    let date: Date

    private static let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        f.doesRelativeDateFormatting = true   // auto "Today" / "Yesterday" in user's locale
        return f
    }()

    var body: some View {
        Text(Self.formatter.string(from: date))
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color(.secondarySystemBackground)))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 4)
    }
}

private struct NewMessagesSeparator: View {
    var body: some View {
        HStack {
            VStack { Divider() }
            Text("new_messages_separator")
                .font(.caption)
                .foregroundColor(.accentColor)
                .padding(.horizontal, 8)
                .fixedSize()
            VStack { Divider() }
        }
        .padding(.vertical, 4)
    }
}

private struct ThinkingIndicatorView: View {
    var body: some View {
        HStack(spacing: 0) {
            HStack(spacing: 8) {
                ProgressView()
                    .scaleEffect(0.8)
                Text("thinking_indicator")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
            .background(Color(.secondarySystemBackground))
            .cornerRadius(16)

            Spacer(minLength: 60)
        }
    }
}

private struct ForwardAgentPickerView: View {
    let agents: [Agent]
    let currentAgentId: String
    let onSelect: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List(agents) { agent in
                Button {
                    dismiss()
                    onSelect(agent.id)
                } label: {
                    HStack {
                        Circle()
                            .fill(agent.status == .connected ? Color.green : Color.gray)
                            .frame(width: 10, height: 10)
                        Text(agent.name)
                            .foregroundStyle(.primary)
                        if agent.id == currentAgentId {
                            Spacer()
                            Text("forward_current_agent")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("forward_to_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }
}

// MARK: - Mac Catalyst text view

#if targetEnvironment(macCatalyst)
/// Renders message text as a selectable UITextView on Mac Catalyst.
///
/// SwiftUI's `.textSelection(.enabled)` on `Text`/`Markdown` views loses the
/// click-drag selection gesture to the enclosing `ScrollView` on Mac Catalyst —
/// the scroll view's pan recogniser fires first.  UITextView registers its own
/// gesture recognisers internally and wins, restoring native click-drag selection.
///
/// Inline markdown (bold, italic, inline code, links) is rendered via
/// `AttributedString(markdown:)`.  Bare URLs are detected with `NSDataDetector`
/// and given a `.link` attribute so they are tappable too.
private struct SelectableMessageText: UIViewRepresentable {
    let text: String
    let textColor: Color
    var textStyle: UIFont.TextStyle = .body
    var fontSize: CGFloat? = nil
    var isItalic: Bool = false
    /// True when this view is inside a user (blue) bubble — links get a yellow
    /// tint so they remain readable against the blue background.
    var isUserBubble: Bool = false
    /// Actions for the right-click context menu. When non-nil, a
    /// UIContextMenuInteraction is added to the UITextView so that
    /// Ctrl+click / right-click shows Reply, Forward, Star alongside
    /// the system Copy/Select All items.
    var onToggleStar: (() -> Void)?
    var onReply: (() -> Void)?
    var onForward: (() -> Void)?
    var isStarred: Bool = false
    var isForwardMode: Bool = false

    private static let linkDetector = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.isEditable = false
        tv.isSelectable = true
        tv.isScrollEnabled = false
        tv.backgroundColor = .clear
        tv.textContainerInset = .zero
        tv.textContainer.lineFragmentPadding = 0
        if isUserBubble { tv.tintColor = .white }
        // Add right-click context menu for Reply/Forward/Star when actions are provided.
        if onToggleStar != nil || onReply != nil || onForward != nil {
            let interaction = UIContextMenuInteraction(delegate: context.coordinator)
            tv.addInteraction(interaction)
            context.coordinator.textView = tv
        }
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        context.coordinator.parent = self
        // Skip expensive attributed string rebuild if inputs haven't changed.
        // Setting attributedText invalidates layout, which triggers sizeThatFits,
        // which triggers another updateUIView — causing 100% CPU on Mac Catalyst.
        let key = "\(text)\(textColor)\(textStyle)\(fontSize ?? 0)\(isItalic)\(isUserBubble)"
        if tv.tag != 0 && context.coordinator.lastKey == key {
            return
        }
        context.coordinator.lastKey = key
        context.coordinator.cachedHeight = nil
        tv.tag = 1
        let base: UIFont = if let fontSize {
            UIFont.systemFont(ofSize: fontSize)
        } else {
            UIFont.preferredFont(forTextStyle: textStyle)
        }
        let font: UIFont = {
            if isItalic, let d = base.fontDescriptor.withSymbolicTraits(.traitItalic) {
                return UIFont(descriptor: d, size: 0)
            }
            return base
        }()

        tv.linkTextAttributes = [
            .foregroundColor: isUserBubble ? UIColor.systemYellow : UIColor.link,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]

        // Pre-process blockquote lines: strip the "> " prefix and record which lines
        // were blockquotes. AttributedString(.inlineOnlyPreservingWhitespace) is
        // inline-only — "> " lines appear as literal "> " text without this step.
        let rawLines = text.components(separatedBy: "\n")
        var processedLines = rawLines
        var blockquoteLineIndices: Set<Int> = []
        for (i, line) in rawLines.enumerated() {
            if line.hasPrefix("> ") {
                processedLines[i] = String(line.dropFirst(2))
                blockquoteLineIndices.insert(i)
            } else if line == ">" {
                processedLines[i] = ""
                blockquoteLineIndices.insert(i)
            }
        }
        let processedText = blockquoteLineIndices.isEmpty
            ? text
            : processedLines.joined(separator: "\n")

        // Parse inline markdown (bold, italic, code spans, [text](url) links).
        let ns: NSMutableAttributedString
        if let attrStr = try? AttributedString(
            markdown: processedText,
            options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        ) {
            ns = NSMutableAttributedString(attrStr)
        } else {
            ns = NSMutableAttributedString(string: processedText)
        }

        let fullRange = NSRange(location: 0, length: ns.length)

        // Capture bold/italic traits set by AttributedString(markdown:) before
        // overwriting with the base font. addAttribute(_:value:range:) over the
        // full range replaces all font objects, wiping formatting traits.
        var markdownTraits: [(NSRange, UIFontDescriptor.SymbolicTraits)] = []
        ns.enumerateAttribute(.font, in: fullRange, options: []) { val, range, _ in
            guard let mf = val as? UIFont else { return }
            let t = mf.fontDescriptor.symbolicTraits
            if !t.isEmpty { markdownTraits.append((range, t)) }
        }

        // Apply base font (size, style) to the entire string.
        ns.addAttribute(.font, value: font, range: fullRange)

        // Restore bold/italic traits on their specific ranges.
        for (range, traits) in markdownTraits {
            let merged = font.fontDescriptor.symbolicTraits.union(traits)
            if let desc = font.fontDescriptor.withSymbolicTraits(merged) {
                ns.addAttribute(.font, value: UIFont(descriptor: desc, size: 0), range: range)
            }
        }

        // Detect bare URLs not already marked by markdown parsing.
        // Run detector on ns.string (the parsed plain text) so match ranges
        // align with positions in ns — raw markdown text is longer than the
        // parsed attributed string due to stripped syntax characters.
        if let detector = Self.linkDetector {
            let plainText = ns.string
            let detectRange = NSRange(location: 0, length: (plainText as NSString).length)
            for match in detector.matches(in: plainText, range: detectRange) {
                guard let url = match.url else { continue }
                var alreadyLinked = false
                ns.enumerateAttribute(.link, in: match.range, options: []) { val, _, stop in
                    if val != nil { alreadyLinked = true; stop.pointee = true }
                }
                if !alreadyLinked {
                    ns.addAttribute(.link, value: url, range: match.range)
                }
            }
        }

        // Foreground color on non-link ranges; link ranges use linkTextAttributes.
        ns.enumerateAttribute(.link, in: fullRange, options: []) { val, range, _ in
            if val == nil {
                ns.addAttribute(.foregroundColor, value: UIColor(textColor), range: range)
            }
        }

        // Apply blockquote style: indent + muted color (overrides foreground set above).
        //
        // Charoffsets are computed from ns.string's actual lines (post-markdown-parse),
        // NOT from processedLines. processedLines still contains raw markdown markers
        // (e.g. **bold**) in non-blockquote lines, making those lines longer than the
        // corresponding ns.string lines. Using processedLines lengths would shift all
        // subsequent blockquote ranges forward by the number of stripped marker chars,
        // causing the first blockquote to miss its range entirely.
        if !blockquoteLineIndices.isEmpty {
            let bqStyle: NSMutableParagraphStyle = {
                let s = NSMutableParagraphStyle()
                s.firstLineHeadIndent = 16
                s.headIndent = 16
                return s
            }()
            let nsLines = (ns.string as NSString).components(separatedBy: "\n")
            var charOffset = 0
            for (i, nsLine) in nsLines.enumerated() {
                let lineLen = (nsLine as NSString).length
                if blockquoteLineIndices.contains(i) {
                    let range = NSRange(location: charOffset, length: lineLen)
                    guard range.location + range.length <= ns.length else { break }
                    ns.addAttribute(.paragraphStyle, value: bqStyle, range: range)
                    // Mute color on non-link spans so links stay readable.
                    ns.enumerateAttribute(.link, in: range, options: []) { val, r, _ in
                        if val == nil {
                            ns.addAttribute(.foregroundColor, value: UIColor.secondaryLabel, range: r)
                        }
                    }
                }
                charOffset += lineLen + 1   // +1 for the "\n" separator
            }
        }

        tv.attributedText = ns
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        let width = proposal.width ?? UIScreen.main.bounds.width
        // Return cached height immediately. SwiftUI proposes different widths
        // on each layout pass; if we recompute each time, the varying heights
        // cause an infinite oscillation loop at 100% CPU on Mac Catalyst.
        // Cache clears only when text changes (in updateUIView).
        if let h = context.coordinator.cachedHeight {
            return CGSize(width: width, height: h)
        }
        guard let attributedText = uiView.attributedText, attributedText.length > 0 else {
            return nil
        }
        let boundingRect = attributedText.boundingRect(
            with: CGSize(width: width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin, .usesFontLeading],
            context: nil
        )
        let h = ceil(boundingRect.height)
        context.coordinator.cachedHeight = h
        return CGSize(width: width, height: h)
    }

    final class Coordinator: NSObject, UIContextMenuInteractionDelegate {
        var parent: SelectableMessageText
        weak var textView: UITextView?
        var lastKey: String?
        var cachedHeight: CGFloat?

        init(parent: SelectableMessageText) {
            self.parent = parent
        }

        func contextMenuInteraction(
            _ interaction: UIContextMenuInteraction,
            configurationForMenuAtLocation location: CGPoint
        ) -> UIContextMenuConfiguration? {
            guard !parent.isForwardMode else { return nil }
            return UIContextMenuConfiguration(actionProvider: { [weak self] _ in
                guard let self else { return UIMenu(children: []) }
                var actions: [UIAction] = []

                if let onReply = self.parent.onReply {
                    actions.append(UIAction(
                        title: NSLocalizedString("reply_message", comment: ""),
                        image: UIImage(systemName: "arrowshape.turn.up.left")
                    ) { _ in onReply() })
                }
                if let onForward = self.parent.onForward {
                    actions.append(UIAction(
                        title: NSLocalizedString("forward_message", comment: ""),
                        image: UIImage(systemName: "arrowshape.turn.up.right")
                    ) { _ in onForward() })
                }
                if let onToggleStar = self.parent.onToggleStar {
                    let starTitle = self.parent.isStarred
                        ? NSLocalizedString("unstar_message", comment: "")
                        : NSLocalizedString("star_message", comment: "")
                    let starImage = self.parent.isStarred ? "star.slash.fill" : "star.fill"
                    actions.append(UIAction(
                        title: starTitle,
                        image: UIImage(systemName: starImage)
                    ) { _ in onToggleStar() })
                }
                if let tv = self.textView, let text = tv.attributedText?.string, !text.isEmpty {
                    actions.append(UIAction(
                        title: NSLocalizedString("Copy", comment: ""),
                        image: UIImage(systemName: "doc.on.doc")
                    ) { _ in UIPasteboard.general.string = text })
                }
                return UIMenu(children: actions)
            })
        }
    }
}
#endif

/// Switches between VStack and LazyVStack based on the `lazy` flag.
/// Mac Catalyst uses VStack to prevent scroll jumps on window resize.
private struct ChatMessageList<Content: View>: View {
    let lazy: Bool
    let spacing: CGFloat
    @ViewBuilder let content: Content

    var body: some View {
        if lazy {
            LazyVStack(spacing: spacing) { content }
        } else {
            VStack(spacing: spacing) { content }
        }
    }
}

private struct ChatAreaWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) { value = nextValue() }
}

#Preview {
    NavigationStack {
        ChatView(agentId: "preview-agent", threadId: "preview-thread", isInChat: .constant(true))
            .environmentObject(AgentManager())
    }
}

import SwiftUI

/// Thread list sidebar shown on iPad and Mac Catalyst in the split-view chat layout.
struct ThreadSidebarView: View {
    @EnvironmentObject private var agentManager: AgentManager

    let agentId: String
    let onDismiss: (() -> Void)?
    @Binding var activeThreadId: String?
    @Binding var sidebarAction: SidebarAction?

    init(agentId: String, onDismiss: (() -> Void)?, activeThreadId: Binding<String?>, sidebarAction: Binding<SidebarAction?> = .constant(nil)) {
        self.agentId = agentId
        self.onDismiss = onDismiss
        self._activeThreadId = activeThreadId
        self._sidebarAction = sidebarAction
    }

    @State private var threadToDelete: ConversationThread? = nil
    @State private var showDeleteConfirm = false
    @State private var renamingThreadId: String? = nil
    @State private var renameText: String = ""
    @FocusState private var renameFieldFocused: Bool
    @State private var hoveredThreadId: String? = nil
    @State private var showingAgentConfig = false
    @State private var showUnsupportedAlert = false

    private var threads: [ConversationThread] {
        agentManager.threadsByAgent[agentId] ?? []
    }

    private var agent: Agent? {
        agentManager.agents.first { $0.id == agentId }
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sidebarHeader
                Divider()
                // Outside the List so Mac Catalyst row selection doesn't swallow clicks
                Button {
                    if agent?.supportsLoadSession == true {
                        Task {
                            let newThread = await agentManager.createNewThread(for: agentId)
                            if let newThread {
                                activeThreadId = newThread.id
                            } else {
                                showUnsupportedAlert = true
                            }
                        }
                    } else {
                        showUnsupportedAlert = true
                    }
                } label: {
                    Label("thread_new", systemImage: "plus")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("sidebar_new_thread")
                Divider()
                List {
                ForEach(threads) { thread in
                    threadRow(thread)
                        .onTapGesture {
                            Task {
                                await agentManager.switchThread(to: thread.id, for: agentId)
                                agentManager.clearUnreadCount(threadId: thread.id)
                                activeThreadId = thread.id
                            }
                        }
                        .listRowBackground(
                            activeThreadId == thread.id
                                ? Color(.systemGray4)
                                : Color.clear
                        )
                }
            }
            .listStyle(.plain)
                Divider()
                VStack(spacing: 0) {
                    sidebarActionButton(icon: "brain", label: "attachment_memory", forAction: .memory) {
                        sidebarAction = .memory
                    }
                    sidebarDivider
                    sidebarActionButton(icon: "clock", label: "attachment_task", forAction: .task) {
                        sidebarAction = .task
                    }
                    sidebarDivider
                    sidebarActionButton(icon: "arrow.counterclockwise", label: "attachment_clear_session", forAction: .clearSession) {
                        sidebarAction = .clearSession
                    }
                    sidebarDivider
                    sidebarActionButton(icon: "desktopcomputer", label: "attachment_computer", forAction: .computer) {
                        sidebarAction = .computer
                    }
                }
                .padding(.vertical, 4)
        }
        .toolbar(.hidden, for: .navigationBar)
        .navigationDestination(isPresented: $showingAgentConfig) {
            AgentConfigurationView(agentId: agentId)
        }
        .alert("thread_delete_confirm", isPresented: $showDeleteConfirm, presenting: threadToDelete) { thread in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task {
                    await agentManager.deleteThread(threadId: thread.id, for: agentId)
                    // Switch to first remaining visible thread if the deleted one was active
                    if activeThreadId == thread.id {
                        activeThreadId = threads.first(where: { $0.id != thread.id })?.id
                    }
                }
            }
        } message: { _ in
            Text("thread_delete_message")
        }
        .alert("thread_unsupported_title", isPresented: $showUnsupportedAlert) {
            Button("OK", role: .cancel) {}
        } message: {
            Text("thread_unsupported_message")
        }
        }
    }

    private func threadLabel(for thread: ConversationThread) -> String {
        thread.displayTitle
    }

    private func commitRename(for thread: ConversationThread) {
        let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        renamingThreadId = nil
        guard !trimmed.isEmpty else { return }
        Task { await agentManager.renameThread(threadId: thread.id, title: trimmed, for: agentId) }
    }

    private func threadRow(_ thread: ConversationThread) -> some View {
        HStack {
            if renamingThreadId == thread.id {
                TextField("thread_rename_placeholder", text: $renameText, onCommit: {
                    commitRename(for: thread)
                })
                .font(.body)
                .textFieldStyle(.plain)
                .focused($renameFieldFocused)
                .onAppear { renameFieldFocused = true }
                .onChange(of: renameFieldFocused) { _, focused in
                    if !focused { commitRename(for: thread) }
                }
            } else {
                Text(threadLabel(for: thread))
                    .font(.body)
                    .lineLimit(2)
            }
            Spacer()
            let unread = agentManager.conversations[thread.id]?.unreadCount ?? 0
            if unread > 0 {
                Text("\(unread)")
                    .font(.caption2.bold())
                    .foregroundStyle(.white)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(Color.accentColor, in: Capsule())
            }
            if renamingThreadId != thread.id {
                Menu {
                    Button {
                        renameText = thread.title ?? thread.displayTitle
                        renamingThreadId = thread.id
                    } label: {
                        Label("thread_rename", systemImage: "pencil")
                    }
                    Button(role: .destructive) {
                        threadToDelete = thread
                        showDeleteConfirm = true
                    } label: {
                        Label("thread_delete_confirm", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.body.weight(.semibold))
                        .foregroundStyle(.primary)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                        .background(
                            hoveredThreadId == thread.id
                                ? Color(.systemGray4)
                                : Color.clear,
                            in: RoundedRectangle(cornerRadius: 8)
                        )
                        .contentShape(Rectangle())
                }
                .buttonStyle(.borderless)
                .opacity(hoveredThreadId == thread.id || activeThreadId == thread.id ? 1 : 0)
            }
        }
        .contentShape(Rectangle())
        .onHover { hovering in
            hoveredThreadId = hovering ? thread.id : nil
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                threadToDelete = thread
                showDeleteConfirm = true
            } label: {
                Label("thread_delete_confirm", systemImage: "trash")
            }
        }
    }

    private var sidebarDivider: some View {
        Divider().padding(.leading, 48)
    }

    private func sidebarActionButton(icon: String, label: String, forAction: SidebarAction, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundColor(.blue)
                Text(LocalizedStringKey(label))
                    .foregroundColor(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .contentShape(Rectangle())
            .background(
                sidebarAction == forAction ? Color(.systemGray4) : Color.clear,
                in: RoundedRectangle(cornerRadius: 8)
            )
            .padding(.horizontal, 8)
        }
        .buttonStyle(.plain)
    }

    private var sidebarHeader: some View {
        HStack(spacing: 4) {
            Button { onDismiss?() } label: {
                Image(systemName: "chevron.left")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundColor(.accentColor)
                    .frame(width: 44, height: 44)
            }

            if let agent {
                Button { showingAgentConfig = true } label: {
                    HStack(spacing: 10) {
                        AgentIdenticon(name: agent.name, colorHue: agent.colorHue)
                            .frame(width: 36, height: 36)
                            .clipShape(Circle())

                        Text(agent.name)
                            .font(.headline)
                            .foregroundColor(.primary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }

            Spacer(minLength: 0)

            Button { sidebarAction = .handsFree } label: {
                Image(systemName: agentManager.isHandsFreeActive ? "headphones.circle.fill" : "headphones.circle")
                    .font(.system(size: 22))
                    .foregroundColor(agentManager.isHandsFreeActive ? .green : .accentColor)
                    .frame(width: 44, height: 44)
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 52)
        .background(Color(.systemBackground))
    }
}

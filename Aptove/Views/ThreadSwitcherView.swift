import SwiftUI

/// Popover displayed on iPhone for switching threads within an agent chat.
/// On iPad the sidebar (ThreadSidebarView) replaces this.
struct ThreadSwitcherView: View {
    @EnvironmentObject private var agentManager: AgentManager
    @AppStorage("appLanguage") private var appLanguage: String = ""

    let agentId: String
    let currentThreadId: String
    let onDismiss: () -> Void

    @State private var isCreatingThread = false
    @State private var threadToDelete: ConversationThread? = nil
    @State private var showDeleteConfirm = false
    @State private var showUnsupportedAlert = false

    private var agent: Agent? {
        agentManager.agents.first { $0.id == agentId }
    }

    private var threads: [ConversationThread] {
        agentManager.threadsByAgent[agentId] ?? []
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(threads) { thread in
                    Button {
                        onDismiss()
                        Task {
                            await agentManager.switchThread(to: thread.id, for: agentId)
                        }
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(thread.displayTitle)
                                    .font(.body)
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text(Self.relativeDate(thread.lastActivity))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if thread.id == currentThreadId {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                                    .font(.system(size: 14, weight: .semibold))
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button(role: .destructive) {
                            threadToDelete = thread
                            showDeleteConfirm = true
                        } label: {
                            Label("thread_delete_confirm", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle("thread_switcher_title")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { onDismiss() }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        if agent?.supportsLoadSession == true {
                            Task {
                                let newThread = await agentManager.createNewThread(for: agentId)
                                if newThread != nil {
                                    onDismiss()
                                } else {
                                    showUnsupportedAlert = true
                                }
                            }
                        } else {
                            showUnsupportedAlert = true
                        }
                    } label: {
                        Label("thread_new", systemImage: "square.and.pencil")
                    }
                    .disabled(isCreatingThread)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .alert("thread_delete_confirm", isPresented: $showDeleteConfirm, presenting: threadToDelete) { thread in
            Button("Cancel", role: .cancel) {}
            Button("Delete", role: .destructive) {
                Task {
                    await agentManager.deleteThread(threadId: thread.id, for: agentId)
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

    private static let relativeDateFormatter: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.unitsStyle = .abbreviated
        return f
    }()

    private static func relativeDate(_ date: Date) -> String {
        relativeDateFormatter.localizedString(for: date, relativeTo: Date())
    }
}

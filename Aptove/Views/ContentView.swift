import SwiftUI
import UIKit
import os

enum BottomTab: Hashable { case chat, starred, tasks, settings }

// MARK: - Tab bar height (kept for sub-views that add bottom padding)

private struct TabBarHeightKey: EnvironmentKey {
    static let defaultValue: CGFloat = 0
}

extension EnvironmentValues {
    var tabBarHeight: CGFloat {
        get { self[TabBarHeightKey.self] }
        set { self[TabBarHeightKey.self] = newValue }
    }
}

// MARK: -

extension Bundle {
    /// Loads a localized string from the `.lproj` bundle for `language`, bypassing the
    /// UIKit navigation bar's inability to respect SwiftUI's `\.locale` environment.
    static func localized(_ key: String, language: String) -> String {
        let lang = language.isEmpty ? "en" : language
        guard let path = main.path(forResource: lang, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return key }
        return bundle.localizedString(forKey: key, value: key, table: nil)
    }
}

enum SidebarAction: Equatable {
    case memory, task, clearSession, computer, handsFree
}

struct ChatDestination: Hashable {
    let agentId: String
    let threadId: String?
    let scrollToMessageId: String?
    var returnsToStarred: Bool = false
}

struct ContentView: View {
    @EnvironmentObject private var agentManager: AgentManager
    @EnvironmentObject private var pushManager: PushNotificationManager
    @AppStorage("appLanguage") private var appLanguage: String = ""
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @State private var selectedTab: BottomTab = .chat
    @State private var isInChat = false
    @State private var showingQRScanner = false
    @State private var hasGoneToBackground = false
    @State private var searchText = ""
    @State private var isSearchActive = false
    @State private var activeChatDestination: ChatDestination?
    @State private var activeThreadId: String?
    @State private var sidebarAction: SidebarAction?
    @State private var splitColumnVisibility: NavigationSplitViewVisibility = .all

    init() {
        Logger.app.debug("ContentView initializing...")
    }

    private var isChatOpen: Bool { activeChatDestination != nil }

    @ViewBuilder
    private var chatTabContent: some View {
        NavigationStack {
            Group {
                if agentManager.agents.isEmpty {
                    EmptyStateView()
                } else {
                    AgentListView(
                        isInChat: $isInChat,
                        searchText: searchText,
                        isSearchActive: $isSearchActive,
                        activeChatDestination: $activeChatDestination
                    )
                }
            }
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .always), prompt: Text("search_conversations_prompt"))
            .toolbar {
                ToolbarItem(placement: .principal) {
                    Text(Bundle.localized("Agents", language: appLanguage))
                        .font(.title3.bold())
                        .foregroundStyle(.primary)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button {
                        showingQRScanner = true
                    } label: {
                        Image(systemName: "plus")
                            .font(.system(size: 16, weight: .bold))
                            .foregroundColor(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.blue)
                            .clipShape(Circle())
                    }
                }
            }
            .sheet(isPresented: $showingQRScanner) {
                QRScannerView(isPresented: $showingQRScanner)
                    .frame(minWidth: horizontalSizeClass == .regular ? 500 : nil)
            }
        }
    }

    private func tabSidebarButton(_ tab: BottomTab, icon: String, label: String) -> some View {
        Button {
            selectedTab = tab
        } label: {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .foregroundColor(.blue)
                Text(Bundle.localized(label, language: appLanguage))
                    .foregroundColor(.primary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .buttonStyle(.plain)
        .background(
            selectedTab == tab ? Color(.systemGray4) : Color.clear,
            in: RoundedRectangle(cornerRadius: 8)
        )
        .padding(.horizontal, 8)
    }

    private var tabSidebar: some View {
        VStack(spacing: 0) {
            tabSidebarButton(.chat, icon: "bubble.left.and.bubble.right.fill", label: "Chat")
            Divider().padding(.leading, 48)
            tabSidebarButton(.starred, icon: "star.fill", label: "Starred")
            Divider().padding(.leading, 48)
            tabSidebarButton(.tasks, icon: "clock.fill", label: "Tasks")
            Divider().padding(.leading, 48)
            tabSidebarButton(.settings, icon: "gearshape.fill", label: "Settings")
            Spacer()
        }
        .padding(.top, 8)
        .frame(width: 200)
        .background(Color(.systemBackground))
    }

    @ViewBuilder
    private var selectedTabContent: some View {
        switch selectedTab {
        case .chat: chatTabContent
        case .starred: StarredMessagesView(selectedTab: $selectedTab, activeChatDestination: $activeChatDestination)
        case .tasks: TasksListView(selectedTab: $selectedTab)
        case .settings: SettingsView()
        }
    }

    @ViewBuilder
    private var mainContent: some View {
        ZStack {
            if horizontalSizeClass == .regular {
                // iPad / Mac Catalyst — custom sidebar with blue icons, gray selection, dividers
                HStack(spacing: 0) {
                    tabSidebar
                    Divider()
                    selectedTabContent
                        .frame(maxWidth: .infinity)
                }
            } else {
                // iPhone — standard tab bar
                TabView(selection: $selectedTab) {
                    chatTabContent
                        .toolbar((isChatOpen || isSearchActive) ? .hidden : .visible, for: .tabBar)
                        .tabItem {
                            Label(Bundle.localized("Chat", language: appLanguage), systemImage: "bubble.left.and.bubble.right.fill")
                        }
                        .tag(BottomTab.chat)

                    StarredMessagesView(selectedTab: $selectedTab, activeChatDestination: $activeChatDestination)
                        .tabItem {
                            Label(Bundle.localized("Starred", language: appLanguage), systemImage: "star.fill")
                        }
                        .tag(BottomTab.starred)

                    TasksListView(selectedTab: $selectedTab)
                        .tabItem {
                            Label(Bundle.localized("Tasks", language: appLanguage), systemImage: "clock.fill")
                        }
                        .tag(BottomTab.tasks)

                    SettingsView()
                        .tabItem {
                            Label(Bundle.localized("Settings", language: appLanguage), systemImage: "gearshape.fill")
                        }
                        .tag(BottomTab.settings)
                }
            }

            // Full-screen chat overlay — sits above the TabView, completely hides tab bar.
            // Animation is scoped to this Group so the TabView's navigation bar doesn't
            // shift when the overlay appears/disappears.
            Group {
                if let dest = activeChatDestination {
                    let resolvedThreadId = activeThreadId
                        ?? dest.threadId
                        ?? agentManager.activeThreadIds[dest.agentId]
                        ?? ""
                    let onDismiss = {
                        activeChatDestination = nil
                        activeThreadId = nil
                        if dest.returnsToStarred {
                            selectedTab = .starred
                        }
                    }
                    if horizontalSizeClass == .regular {
                        // iPad / Mac Catalyst — split view with thread sidebar
                        NavigationSplitView(columnVisibility: $splitColumnVisibility) {
                            ThreadSidebarView(
                                agentId: dest.agentId,
                                onDismiss: onDismiss,
                                activeThreadId: Binding(
                                    get: { activeThreadId ?? agentManager.activeThreadIds[dest.agentId] ?? resolvedThreadId },
                                    set: { activeThreadId = $0 }
                                ),
                                sidebarAction: $sidebarAction
                            )
                            .environmentObject(agentManager)
                        } detail: {
                            let threadForView = activeThreadId ?? agentManager.activeThreadIds[dest.agentId] ?? resolvedThreadId
                            let chatViewId = activeThreadId ?? dest.threadId ?? dest.agentId
                            ChatView(
                                agentId: dest.agentId,
                                threadId: threadForView,
                                scrollToMessageId: dest.scrollToMessageId,
                                isInChat: $isInChat,
                                onDismiss: onDismiss,
                                sidebarAction: $sidebarAction
                            )
                            .id(chatViewId)
                            .toolbar(.hidden, for: .navigationBar)
                            .navigationBarBackButtonHidden(true)
                        }
                        .navigationSplitViewStyle(.balanced)
                        .navigationTitle("")
                        .transition(.move(edge: .trailing))
                    } else {
                        // iPhone — full-screen overlay
                        // Use agentId as the stable identity; only switch to threadId
                        // when explicitly set (user picked a thread) so the initial
                        // "" → real-thread-id transition doesn't destroy the view.
                        let chatViewId = activeThreadId ?? dest.threadId ?? dest.agentId
                        NavigationStack {
                            ChatView(
                                agentId: dest.agentId,
                                threadId: resolvedThreadId,
                                scrollToMessageId: dest.scrollToMessageId,
                                isInChat: $isInChat,
                                onDismiss: onDismiss
                            )
                            .id(chatViewId)
                            .toolbar(.hidden, for: .navigationBar)
                            .navigationBarBackButtonHidden(true)
                        }
                        .transition(.move(edge: .trailing))
                    }
                }
            }
            .animation(.easeInOut(duration: 0.3), value: isChatOpen)
        }
    }

    var body: some View {
        mainContent
        .onAppear {
            Logger.app.debug("ContentView: View appeared and rendered")
            #if targetEnvironment(macCatalyst)
            for scene in UIApplication.shared.connectedScenes {
                (scene as? UIWindowScene)?.titlebar?.titleVisibility = .hidden
            }
            #endif
        }
        .onChange(of: activeChatDestination) { _, dest in
            if dest == nil {
                // Clear unread for the thread the user was viewing
                if let threadId = agentManager.activeChatThreadId {
                    agentManager.clearUnreadCount(threadId: threadId)
                }
                agentManager.activeChatAgentId = nil
                agentManager.activeChatThreadId = nil
                activeThreadId = nil
            } else {
                splitColumnVisibility = .all
                // When navigating to a specific thread (e.g. from starred messages),
                // switch the active thread so the sidebar highlights correctly and
                // ChatView loads the right conversation. Only switch if the thread
                // still exists — it may have been remapped after a session reconnect.
                if let threadId = dest?.threadId, let agentId = dest?.agentId,
                   agentManager.threadsByAgent[agentId]?.contains(where: { $0.id == threadId }) == true {
                    agentManager.activeThreadIds[agentId] = threadId
                }
                activeThreadId = dest?.threadId
            }
        }
        .onChange(of: agentManager.activeThreadIds) { _, newIds in
            guard let dest = activeChatDestination,
                  let current = newIds[dest.agentId] else { return }
            activeThreadId = current
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                if activeChatDestination != nil {
                    isInChat = true
                }
                guard hasGoneToBackground else {
                    Logger.push.debug("App became ACTIVE (initial launch — skipping reconnect)")
                    break
                }
                if agentManager.isHandsFreeActive {
                    Logger.push.debug("App became ACTIVE — hands-free active, connections intact")
                } else {
                    Logger.push.debug("App became ACTIVE — reconnecting agents (0.5s delay for in-flight disconnect)")
                    Task {
                        try? await Task.sleep(nanoseconds: 500_000_000)
                        agentManager.autoConnectAllAgents()
                        agentManager.recheckAuthStatusForAllAgents()
                    }
                }
            case .inactive:
                Logger.push.debug("App became INACTIVE (transitioning)")
            case .background:
                hasGoneToBackground = true
                if agentManager.isHandsFreeActive {
                    Logger.push.debug("App entered BACKGROUND — hands-free active, keeping connection alive")
                } else {
                    Logger.push.debug("App entered BACKGROUND — closing WebSocket so bridge detects disconnect and pushes")
                    final class BGTaskBox: @unchecked Sendable { var id = UIBackgroundTaskIdentifier.invalid }
                    let bgTask = BGTaskBox()
                    bgTask.id = UIApplication.shared.beginBackgroundTask(withName: "ws-background-disconnect") {
                        UIApplication.shared.endBackgroundTask(bgTask.id)
                    }
                    Task {
                        await agentManager.disconnectAll()
                        UIApplication.shared.endBackgroundTask(bgTask.id)
                    }
                }
            @unknown default:
                break
            }
        }
        .onChange(of: pushManager.backgroundPushAgentName) { _, agentName in
            guard let agentName else { return }
            Task { @MainActor in pushManager.backgroundPushAgentName = nil }
            guard let agent = agentManager.agents.first(where: { $0.name == agentName }) else { return }
            Task {
                _ = await agentManager.connectAgent(agentId: agent.id)
            }
        }
        .onChange(of: pushManager.tappedAgentName) { _, agentName in
            guard let agentName else { return }
            Task { @MainActor in pushManager.tappedAgentName = nil }
            Logger.push.debug("Navigating to agent: \(agentName)")

            guard let agent = agentManager.agents.first(where: { $0.name == agentName }) else {
                Logger.push.debug("No agent found with name '\(agentName)'")
                return
            }

            selectedTab = .chat
            activeChatDestination = ChatDestination(agentId: agent.id, threadId: nil, scrollToMessageId: nil)
        }
        .onChange(of: agentManager.forwardNavigationRequest) { _, agentId in
            guard let agentId else { return }
            Task { @MainActor in agentManager.forwardNavigationRequest = nil }
            selectedTab = .chat
            activeChatDestination = ChatDestination(agentId: agentId, threadId: nil, scrollToMessageId: nil)
        }
    }
}

struct EmptyStateView: View {
    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "person.2.slash")
                .font(.system(size: 64))
                .foregroundColor(.gray)

            Text("No Agents Connected")
                .font(.title2)
                .fontWeight(.semibold)

            Text("Tap the + button to scan a QR code\nand connect to an agent")
                .multilineTextAlignment(.center)
                .foregroundColor(.secondary)
        }
        .padding()
    }
}

#Preview {
    ContentView()
        .environmentObject(AgentManager())
}

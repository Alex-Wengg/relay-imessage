import SwiftUI
import RelayCore

@main
struct RelayApp: App {
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onOpenURL { model.handle(url: $0) }
        }
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            Tab("Setup", systemImage: "checklist") { NavigationStack { SetupView() } }
            Tab("Chats", systemImage: "bubble.left.and.bubble.right") { NavigationStack { ChatsView() } }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    let store = AppStore.shared
    @Published var conversations: [Conversation] = []
    @Published var stats = (conversations: 0, messages: 0, mine: 0)
    @Published var syncLog: [MessageStore.SyncLogEntry] = []
    @Published var lastPayload = ""
    @Published var lastRejected = ""
    @Published var lastCallback = ""

    init() {
        reload()
        NotificationCenter.default.addObserver(forName: .relayStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
    }

    func reload() {
        conversations = (try? store.conversations()) ?? []
        stats = (try? store.stats()) ?? (0, 0, 0)
        syncLog = (try? store.syncLog()) ?? []
        lastPayload = (try? store.state("debug.lastPayload")) ?? ""
        lastRejected = (try? store.state("debug.lastRejected")) ?? ""
    }

    func handle(url: URL) {
        lastCallback = url.absoluteString
        reload()
    }
}

struct SetupView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List {
            Section("On this iPhone") {
                LabeledContent("Conversations", value: "\(model.stats.conversations)")
                LabeledContent("Messages", value: "\(model.stats.messages)")
                LabeledContent("Sent by you", value: "\(model.stats.mine)")
            }
            Section("Recent syncs") {
                if model.syncLog.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(model.syncLog) { e in
                    VStack(alignment: .leading) {
                        Text("\(e.source): \(e.inserted) new, \(e.duplicates) duplicates, \(e.rejected) unreadable")
                        Text(e.at, style: .relative).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            if !model.lastPayload.isEmpty {
                Section("Last items the Shortcut sent") {
                    Text(model.lastPayload).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            if !model.lastRejected.isEmpty {
                Section("Unreadable items") {
                    Text(model.lastRejected).font(.caption.monospaced()).textSelection(.enabled)
                }
            }
            if !model.lastCallback.isEmpty {
                Section("Last callback") { Text(model.lastCallback).font(.caption.monospaced()) }
            }
        }
        .navigationTitle("Relay")
        .refreshable { model.reload() }
    }
}

struct ChatsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List(model.conversations) { c in
            NavigationLink {
                ConversationView(conversation: c)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(c.name.isEmpty ? c.id : c.name).font(.headline)
                        if c.isGroup { Image(systemName: "person.3").font(.caption) }
                        Spacer()
                        Text("\(c.messageCount)").font(.caption).foregroundStyle(.secondary)
                    }
                    Text(c.lastMessagePreview ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .overlay { if model.conversations.isEmpty { ContentUnavailableView("No messages yet", systemImage: "tray") } }
        .navigationTitle("Chats")
        .refreshable { model.reload() }
    }
}

struct ConversationView: View {
    @EnvironmentObject var model: AppModel
    let conversation: Conversation
    @State private var messages: [Message] = []

    var body: some View {
        List(messages) { m in
            VStack(alignment: m.isFromMe ? .trailing : .leading, spacing: 2) {
                Text(m.senderLabel).font(.caption).foregroundStyle(.secondary)
                Text(m.text)
                    .padding(8)
                    .background(m.isFromMe ? Color.blue.opacity(0.2) : Color.gray.opacity(0.15), in: .rect(cornerRadius: 10))
                Text(m.date, format: .dateTime.month().day().hour().minute()).font(.caption2).foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: m.isFromMe ? .trailing : .leading)
            .listRowSeparator(.hidden)
        }
        .listStyle(.plain)
        .navigationTitle(conversation.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { messages = (try? model.store.messages(conversationID: conversation.id, limit: 50)) ?? [] }
    }
}

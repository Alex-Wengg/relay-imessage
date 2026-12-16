import SwiftUI
import RelayCore
import UserNotifications

@main
struct RelayApp: App {
    @UIApplicationDelegateAdaptor private var delegate: AppDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        WindowGroup {
            RootView()
                .environmentObject(model)
                .onOpenURL { model.handle(url: $0) }
        }
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate {
    let presenter = NotificationPresenter()
    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = presenter
        return true
    }
}

struct RootView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        TabView {
            Tab("Assistant", systemImage: "sparkles") { NavigationStack { AssistantView() } }
            Tab("Chats", systemImage: "bubble.left.and.bubble.right") { NavigationStack { ChatsView() } }
            Tab("Setup", systemImage: "checklist") { NavigationStack { SetupView() } }
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shortcutName = "Relay Messages"
    let store = AppStore.shared
    @Published var conversations: [Conversation] = []
    @Published var stats = (conversations: 0, messages: 0, mine: 0)
    @Published var syncLog: [MessageStore.SyncLogEntry] = []
    @Published var lastPayload = ""
    @Published var lastRejected = ""
    @Published var lastCallback = ""
    @Published var lastImportAt: Date?
    @Published var notifications: UNAuthorizationStatus = .notDetermined
    @Published var hasKey = Keychain.read() != nil
    @Published var modelID = UserDefaults.standard.string(forKey: "relay.model") ?? OpenRouterClient.defaultModel {
        didSet { UserDefaults.standard.set(modelID, forKey: "relay.model") }
    }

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
        lastImportAt = (try? store.state("setup.lastImportAt")).flatMap { ISO8601DateFormatter().date(from: $0) }
        hasKey = Keychain.read() != nil
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notifications = settings.authorizationStatus
        }
    }

    var shortcutFile: URL? { Bundle.main.url(forResource: Self.shortcutName, withExtension: "shortcut") }

    /// Runs the Shortcut in the Shortcuts app, which comes back to Relay when it's done.
    /// Used for the first sync, so the one-time "Allow" prompts are seen.
    func runShortcut() {
        var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: Self.shortcutName),
                        URLQueryItem(name: "x-success", value: "relay://synced"),
                        URLQueryItem(name: "x-error", value: "relay://sync-failed"),
                        URLQueryItem(name: "x-cancel", value: "relay://sync-cancelled")]
        if let url = c.url { UIApplication.shared.open(url) }
    }

    func requestNotifications() {
        Task {
            if notifications == .denied {
                if let url = URL(string: UIApplication.openNotificationSettingsURLString) { await UIApplication.shared.open(url) }
            } else {
                _ = try? await UNUserNotificationCenter.current().requestAuthorization(options: [.alert])
            }
            reload()
        }
    }

    func saveKey(_ key: String) {
        Keychain.write(key)
        reload()
    }

    func handle(url: URL) {
        lastCallback = url.absoluteString
        reload()
    }

    func makeAgent() -> Agent? {
        guard let key = Keychain.read() else { return nil }
        return Agent(store: store, model: OpenRouterClient(apiKey: key, model: modelID), sender: NotificationSender())
    }
}

struct SetupView: View {
    @EnvironmentObject var model: AppModel
    @State private var key = ""

    var body: some View {
        List {
            Section {
                Step(number: 1, title: "Add the Relay Messages shortcut", done: model.lastImportAt != nil,
                     detail: "In the share sheet, tap Shortcuts, then Add Shortcut. If Shortcuts isn't listed, tap Save to Files and open the file from Files.") {
                    if let file = model.shortcutFile {
                        ShareLink(item: file) { Label("Add Shortcut", systemImage: "square.and.arrow.down") }
                    }
                }
                Step(number: 2, title: "Run it once", done: model.lastImportAt != nil,
                     detail: "Shortcuts asks to share your messages with Relay. Tap Always Allow on each prompt. It asks only once. If you tapped Don't Allow, open the shortcut in Shortcuts, tap ⓘ → Privacy, and allow Relay and Messages.") {
                    Button("Run first sync", systemImage: "arrow.triangle.2.circlepath") { model.runShortcut() }
                    if let at = model.lastImportAt {
                        Text("Last sync \(at, style: .relative) ago").font(.caption).foregroundStyle(.secondary)
                    }
                }
                Step(number: 3, title: "Turn on its automations", done: false,
                     detail: "In Shortcuts → Automation, turn on both Relay Messages automations and set each to Run Immediately. They sync new texts as they arrive and send the texts you approve, without opening Shortcuts.") {
                    Button("Open Shortcuts", systemImage: "arrow.up.forward.app") {
                        if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
                    }
                }
                Step(number: 4, title: "Allow notifications", done: model.notifications == .authorized,
                     detail: model.notifications == .denied
                        ? "Notifications are off for Relay. Relay sends a notification to hand a text to the shortcut, so sending won't work until they're on."
                        : "Relay hands each text to the shortcut with a notification. It only says \"Sending your text…\", never what the text says.") {
                    if model.notifications != .authorized {
                        Button(model.notifications == .denied ? "Open Settings" : "Allow notifications", systemImage: "bell") { model.requestNotifications() }
                    }
                }
                Step(number: 5, title: "Add an OpenRouter key", done: model.hasKey,
                     detail: "Relay asks a small model to write each text, with zero data retention. The key stays in this iPhone's Keychain.") {
                    HStack {
                        SecureField(model.hasKey ? "Key saved" : "sk-or-…", text: $key).textContentType(.password)
                        Button("Save") { model.saveKey(key); key = "" }.disabled(key.isEmpty)
                    }
                    Picker("Model", selection: $model.modelID) {
                        Text("DeepSeek V4.1 Flash").tag(OpenRouterClient.defaultModel)
                        Text("Inkling 2 Small").tag(OpenRouterClient.alternativeModel)
                    }
                }
            } header: { Text("Set up") }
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
                Section("Last items the shortcut sent") {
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
        .navigationTitle("Setup")
        .refreshable { model.reload() }
        .onAppear { model.reload() }
    }
}

struct Step<Content: View>: View {
    let number: Int
    let title: String
    let done: Bool
    let detail: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: done ? "checkmark.circle.fill" : "\(number).circle")
                    .foregroundStyle(done ? .green : .secondary)
                Text(title).font(.headline)
            }
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
            content
        }
        .padding(.vertical, 4)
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

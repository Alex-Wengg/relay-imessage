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
        .fullScreenCover(isPresented: Binding(get: { !model.onboarded }, set: { model.onboarded = !$0 })) {
            OnboardingView()
        }
    }
}

@MainActor
final class AppModel: ObservableObject {
    static let shortcutName = "Relay Messages"
    let store = AppStore.shared

    enum SyncCallback: Equatable { case none, success, failed(String), cancelled }

    @Published var conversations: [Conversation] = []
    @Published var stats = (conversations: 0, messages: 0, mine: 0)
    @Published var syncLog: [MessageStore.SyncLogEntry] = []
    @Published var lastPayload = ""
    @Published var lastRejected = ""
    @Published var lastCallback = ""
    @Published var syncCallback = SyncCallback.none
    /// Setup's test text to yourself, once queued.
    @Published var setupTest: OutboxItem?
    @Published var lastImportAt: Date?
    @Published var automationVerifiedAt: Date?
    @Published var notifications: UNAuthorizationStatus = .notDetermined
    @Published var hasKey = false
    /// How far back to import chats, and how far the import has got.
    @Published var importRange = ShortcutBridge.ImportRange.month
    @Published var importStatus = ""
    /// Duplicate or numbered copies of the shortcut, as the shortcut last reported them.
    @Published var shortcutProblem: String?
    @Published var onboarded = UserDefaults.standard.bool(forKey: "relay.onboarded") {
        didSet { UserDefaults.standard.set(onboarded, forKey: "relay.onboarded") }
    }
    @Published var modelID = UserDefaults.standard.string(forKey: "relay.model") ?? OpenRouterClient.defaultModel {
        didSet { UserDefaults.standard.set(modelID, forKey: "relay.model") }
    }

    /// When Relay last came to the front. Opening Relay starts the "Relay is opened"
    /// automation, and the test must not mistake that run for the notification's.
    private var activeSince = Date()

    /// The automation test: a notification scheduled a few seconds out while the phone is
    /// locked, checked when the user comes back. iOS doesn't run "notification from Relay"
    /// automations while Relay is on screen, so the test has to happen with Relay away.
    enum BackgroundTest: Equatable {
        case idle, waiting(Date), passed, failed, tooEarly, notificationsOff
        var isWaiting: Bool { if case .waiting = self { true } else { false } }
    }
    @Published var backgroundTest = BackgroundTest.idle

    init() {
        reload()
        NotificationCenter.default.addObserver(forName: .relayStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.activeSince = Date()
                self?.checkBackgroundTest()
            }
        }
    }

    func reload() {
        conversations = (try? store.conversations()) ?? []
        stats = (try? store.stats()) ?? (0, 0, 0)
        syncLog = (try? store.syncLog()) ?? []
        lastPayload = (try? store.state("debug.lastPayload")) ?? ""
        lastRejected = (try? store.state("debug.lastRejected")) ?? ""
        lastImportAt = date("setup.lastImportAt")
        automationVerifiedAt = date("setup.automationVerifiedAt")
        hasKey = apiKey != nil
        shortcutProblem = ShortcutBridge.copiesProblem(store: store)
        importRange = ShortcutBridge.range(store: store)
        importStatus = ShortcutBridge.importStatus(store: store)
        if let id = setupTest?.id { setupTest = try? store.outboxItem(id: id) }
        Task {
            let settings = await UNUserNotificationCenter.current().notificationSettings()
            notifications = settings.authorizationStatus
        }
    }

    private func date(_ key: String) -> Date? {
        (try? store.state(key)).flatMap { ISO8601DateFormatter().date(from: $0) }
    }

    /// A key typed in Setup, else the one the demo build carries.
    var apiKey: String? {
        Keychain.read() ?? (Bundle.main.object(forInfoDictionaryKey: "RelayOpenRouterKey") as? String)?.nonEmpty
    }

    var shortcutFile: URL? { Bundle.main.url(forResource: Self.shortcutName, withExtension: "shortcut") }

    /// Runs the shortcut in the Shortcuts app, which comes back to Relay when it's done.
    /// Used for the first import, so the one-time "Allow" prompts are seen.
    func runShortcut() {
        syncCallback = .none
        var c = URLComponents(string: "shortcuts://x-callback-url/run-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: Self.shortcutName),
                        URLQueryItem(name: "x-success", value: "relay://synced"),
                        URLQueryItem(name: "x-error", value: "relay://sync-failed"),
                        URLQueryItem(name: "x-cancel", value: "relay://sync-cancelled")]
        if let url = c.url { UIApplication.shared.open(url) }
    }

    /// The shortcut that last ran is the one this build ships.
    var shortcutUpToDate: Bool {
        ((try? store.state("bridge.shortcutVersion")) ?? nil) == String(ShortcutBridge.shortcutVersion)
    }

    var ownerHandle: String { ((try? store.state("owner.handle")) ?? nil) ?? "" }

    // MARK: Sample chats

    var hasSamples: Bool { conversations.contains { $0.id.hasPrefix(SampleChats.prefix) } }

    /// The lab's made-up chats, every member being you: whatever Relay sends to one of them
    /// really goes out, to your own number, and nobody else is texted.
    func addSamples() {
        guard !ownerHandle.isEmpty, let url = Bundle.main.url(forResource: "mock_payloads", withExtension: "json"),
              let json = try? Data(contentsOf: url) else { return }
        do {
            try SampleChats.install(json: json, store: store, mine: ownerHandle)
            relayLog.notice("sample chats added")
        } catch {
            relayLog.error("sample chats: \(error.localizedDescription, privacy: .public)")
        }
        reload()
    }

    func removeSamples() {
        try? SampleChats.remove(store: store)
        reload()
    }

    /// The chat's newest text is theirs: it's waiting on a reply.
    func isWaiting(_ c: Conversation) -> Bool {
        (try? store.messages(conversationID: c.id, limit: 1))?.last?.isFromMe == false
    }

    /// The first run: queues a test text to yourself, then runs the shortcut, so it
    /// sends and imports in one go and Shortcuts asks for every permission now.
    func startFirstRun(handle: String) {
        let h = handle.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
        try? store.setState("owner.handle", h)
        setupTest = h.flatMap { try? ShortcutBridge.queueSetupTest(store: store, to: $0) }
        relayLog.notice("first run: test text \(self.setupTest == nil ? "skipped" : "queued", privacy: .public)")
        runShortcut()
    }

    func openShortcutsApp() {
        if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
    }

    /// Opens the Relay Messages shortcut itself, where its automations' switches are.
    func openRelayShortcut() {
        var c = URLComponents(string: "shortcuts://open-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: "Relay Messages")]
        if let url = c.url { UIApplication.shared.open(url) }
    }

    func openNotificationSettings() {
        if let url = URL(string: UIApplication.openNotificationSettingsURLString) { UIApplication.shared.open(url) }
    }

    /// Asks for notifications if never asked. Returns whether they're allowed.
    func ensureNotifications() async -> Bool {
        let center = UNUserNotificationCenter.current()
        if await center.notificationSettings().authorizationStatus == .notDetermined {
            _ = try? await center.requestAuthorization(options: [.alert])
        }
        let status = await center.notificationSettings().authorizationStatus
        notifications = status
        return status == .authorized
    }

    /// Posts a notification and waits for the shortcut's automation to run because of it.
    /// That's the same path a real send takes, so a pass means sending will work.
    /// Schedules the test notification 5 s out, for the user to lock the phone meanwhile.
    func startBackgroundTest() {
        Task {
            guard await ensureNotifications() else { backgroundTest = .notificationsOff; return }
            let content = UNMutableNotificationContent()
            content.title = "Relay"
            content.body = "Checking that the automation runs…"
            let fireAt = Date().addingTimeInterval(5)
            try? await UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "relay-test-background", content: content,
                trigger: UNTimeIntervalNotificationTrigger(timeInterval: 5, repeats: false)))
            backgroundTest = .waiting(fireAt)
            relayLog.notice("automation test (background): notification scheduled")
        }
    }

    /// On coming back: did the shortcut run while Relay was away, after the notification
    /// fired? Coming back starts the "Relay is opened" automation too, so only runs that
    /// finished more than a second before Relay came back count.
    func checkBackgroundTest() {
        guard case .waiting(let fireAt) = backgroundTest else { return }
        let center = UNUserNotificationCenter.current()
        if Date() < fireAt.addingTimeInterval(2) {
            center.removePendingNotificationRequests(withIdentifiers: ["relay-test-background"])
            backgroundTest = .tooEarly
            return
        }
        center.removeDeliveredNotifications(withIdentifiers: ["relay-test-background"])
        let back = Date()
        let runs = (try? store.syncLog(limit: 20)) ?? []
        if runs.contains(where: { $0.source == "shortcut" && $0.at > fireAt.addingTimeInterval(-1) && $0.at < back.addingTimeInterval(-1) }) {
            try? store.setState("setup.automationVerifiedAt", ISO8601DateFormatter().string(from: Date()))
            backgroundTest = .passed
            relayLog.notice("automation test (background): passed")
        } else {
            backgroundTest = .failed
            relayLog.error("automation test (background): the shortcut didn't run")
        }
        reload()
    }

    func setImportRange(_ r: ShortcutBridge.ImportRange) {
        try? ShortcutBridge.setRange(r, store: store)
        reload()
    }

    func saveKey(_ key: String) {
        Keychain.write(key)
        reload()
    }

    func handle(url: URL) {
        lastCallback = url.absoluteString
        relayLog.notice("callback: \(url.host ?? "", privacy: .public) \(url.query ?? "", privacy: .public)")
        let message = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "errorMessage" })?.value
        // Kept for Diagnostics: Shortcuts' own error text, never message content.
        try? store.setState("bridge.lastCallback", "\(ISO8601DateFormatter().string(from: Date())) \(url.host ?? "") \(message ?? "")")
        switch url.host {
        case "synced": syncCallback = .success
        case "sync-failed": syncCallback = .failed(message ?? "The shortcut stopped with an error.")
        case "sync-cancelled": syncCallback = .cancelled
        case "ran-failed":
            // A send run directly from Relay failed (e.g. no shortcut by that name): fail the
            // text now instead of waiting out the timeout.
            if let id = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first(where: { $0.name == "id" })?.value {
                try? store.markFailed(outboxID: id, error: message ?? "the shortcut stopped with an error")
            }
        default: break
        }
        reload()
    }

    func makeModelClient() -> ModelClient? {
        apiKey.map { OpenRouterClient(apiKey: $0, model: modelID) }
    }

    func makeAgent() -> Agent? {
        guard let key = apiKey else { return nil }
        return Agent(store: store, model: OpenRouterClient(apiKey: key, model: modelID), sender: NotificationSender())
    }
}

/// Setup after onboarding: each requirement with a live check and one fix.
struct SetupView: View {
    @EnvironmentObject var model: AppModel
    @State private var key = ""

    var automationDetail: String {
        switch model.backgroundTest {
        case .waiting: "Lock your phone now. Unlock and come back after about 10 seconds."
        case .failed: "Didn't run. In Shortcuts, open Relay Messages: turn both automations on and Confirm Before Run off."
        case .tooEarly: "You came back too soon. Tap Test, lock your phone, and wait about 10 seconds."
        case .notificationsOff: "Notifications are off for Relay, so it can't hand texts to the shortcut."
        case .idle, .passed: "Sync new texts and send the ones you approve, without opening Shortcuts. To test: tap Test, then lock your phone."
        }
    }

    var body: some View {
        List {
            Section {
                Check(title: "Relay Messages shortcut", ok: model.lastImportAt != nil && model.shortcutProblem == nil,
                      detail: model.shortcutProblem
                          ?? model.lastImportAt.map { "Last sync \(RelativeTime.describe($0, now: Date()))" } ?? "Not run yet") {
                    HStack {
                        Button("Sync now") { model.runShortcut() }
                        if model.shortcutProblem != nil { Button("Open Shortcuts") { model.openShortcutsApp() } }
                    }
                }
                Check(title: "Automations", ok: model.automationVerifiedAt != nil && model.backgroundTest != .failed,
                      detail: automationDetail) {
                    HStack {
                        Button(model.backgroundTest.isWaiting ? "Lock your phone now…" : "Test") { model.startBackgroundTest() }
                            .disabled(model.backgroundTest.isWaiting)
                        if model.backgroundTest == .failed { Button("Open Shortcuts") { model.openShortcutsApp() } }
                    }
                }
                Check(title: "Notifications", ok: model.notifications == .authorized,
                      detail: model.notifications == .denied ? "Off. Relay can't hand texts to the shortcut until they're on." : "How Relay hands a text to the shortcut.") {
                    if model.notifications == .denied {
                        Button("Open Settings") { model.openNotificationSettings() }
                    } else if model.notifications != .authorized {
                        Button("Allow") { Task { _ = await model.ensureNotifications() } }
                    }
                }
                Check(title: "Model", ok: model.hasKey, detail: model.hasKey ? "Writes each text through OpenRouter, zero data retention." : "Add an OpenRouter key.") {
                    Picker("Model", selection: $model.modelID) {
                        Text("DeepSeek V4.1 Flash").tag(OpenRouterClient.defaultModel)
                        Text("Inkling 2 Small").tag(OpenRouterClient.alternativeModel)
                    }
                    HStack {
                        SecureField("Your own key (optional)", text: $key).textContentType(.password)
                        Button("Save") { model.saveKey(key); key = "" }.disabled(key.isEmpty)
                    }
                }
            }
            Section("On this iPhone") {
                LabeledContent("Chats", value: "\(model.stats.conversations)")
                LabeledContent("Messages", value: "\(model.stats.messages)")
                LabeledContent("Sent by you", value: "\(model.stats.mine)")
            }
            Section {
                Picker("Import chats from", selection: Binding(get: { model.importRange }, set: { model.setImportRange($0) })) {
                    ForEach(ShortcutBridge.ImportRange.allCases, id: \.self) { Text($0.label).tag($0) }
                }
            } footer: {
                Text(model.importStatus)
            }
            Section {
                Button("Run setup again") { model.onboarded = false }
                NavigationLink("Diagnostics") { DiagnosticsView() }
            }
        }
        .navigationTitle("Setup")
        .refreshable { model.reload() }
        .onAppear { model.reload() }
    }
}

struct Check<Content: View>: View {
    let title: String
    let ok: Bool
    let detail: String
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label {
                Text(title).font(.headline)
            } icon: {
                Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.circle.fill")
                    .foregroundStyle(ok ? .green : .orange)
            }
            Text(detail).font(.subheadline).foregroundStyle(.secondary)
            content
        }
        .padding(.vertical, 4)
    }
}

/// What the shortcut sent and how syncs went. Only on this iPhone.
struct DiagnosticsView: View {
    @EnvironmentObject var model: AppModel

    var body: some View {
        List {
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
            Section {
                if model.hasSamples {
                    Button("Remove sample chats", role: .destructive) { model.removeSamples() }
                } else {
                    Button("Add sample chats") { model.addSamples() }.disabled(model.ownerHandle.isEmpty)
                }
            } header: {
                Text("Sample chats")
            } footer: {
                Text(model.ownerHandle.isEmpty
                     ? "Finish setup first: sample chats text your own number."
                     : "18 made-up chats to try Relay on. Every member is you, so a text Relay sends to one comes to your own number. While they're in, Chats shows only them.")
            }
        }
        .navigationTitle("Diagnostics")
    }
}

/// Reactive: the chats waiting on you (their text is the newest), to reply to. Proactive:
/// every chat, to start a text in. While sample chats are in, only they are listed.
struct ChatsView: View {
    @EnvironmentObject var model: AppModel
    @State private var unread = true

    var shown: [Conversation] {
        let samples = model.conversations.filter { $0.id.hasPrefix(SampleChats.prefix) }
        let all = samples.isEmpty ? model.conversations : samples
        return unread ? all.filter(model.isWaiting) : all
    }

    var body: some View {
        List(shown) { c in
            NavigationLink {
                ConversationView(conversation: c)
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(c.name.isEmpty ? c.id : c.name).font(.headline)
                        if c.isGroup { Image(systemName: "person.3").font(.caption) }
                        Spacer()
                        if let d = c.lastMessageAt { Text(d, style: .relative).font(.caption).foregroundStyle(.secondary) }
                    }
                    Text(c.lastMessagePreview ?? "").font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                }
            }
        }
        .overlay {
            if shown.isEmpty {
                ContentUnavailableView(unread ? "No unread texts" : "No messages yet", systemImage: "tray")
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Chats", selection: $unread) {
                    Text("Unread").tag(true)
                    Text("All").tag(false)
                }
                .pickerStyle(.segmented)
                .frame(width: 200)
            }
        }
        .navigationTitle("Chats")
        .navigationBarTitleDisplayMode(.inline)
        .refreshable { model.reload() }
    }
}

/// A chat, with Relay at the bottom: Reply when their text is the newest, or say what
/// to send and Relay writes it for this chat.
struct ConversationView: View {
    @EnvironmentObject var model: AppModel
    let conversation: Conversation
    @State private var messages: [Message] = []
    @State private var say = ""
    @State private var running = false
    @State private var result: AgentResult?

    var waiting: Bool { messages.last.map { !$0.isFromMe } ?? false }
    var request: String { say.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? (waiting ? "reply" : "") }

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
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                if running {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let result {
                    ResultView(result: result) { draft in
                        Task { await finish(model.makeAgent()?.approve(draft)) }
                    } cancel: {
                        self.result = nil
                    }
                }
                HStack {
                    TextField(waiting ? "Reply, or say what to send" : "What to say, e.g. I'm running late",
                              text: $say, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                    Button(say.trimmingCharacters(in: .whitespaces).isEmpty ? "Reply" : "Send", action: run)
                        .buttonStyle(.borderedProminent)
                        .disabled(request.isEmpty || running || !model.hasKey)
                }
            }
            .padding()
            .background(.bar)
        }
        .navigationTitle(conversation.name)
        .navigationBarTitleDisplayMode(.inline)
        .task { load() }
    }

    func load() {
        messages = ((try? model.store.messages(conversationID: conversation.id, limit: 50)) ?? [])
    }

    func run() {
        let text = request
        guard !text.isEmpty, let agent = model.makeAgent() else { return }
        say = ""
        running = true
        result = nil
        Task { await finish(await agent.run(request: text, to: conversation)) }
    }

    func finish(_ r: AgentResult?) async {
        result = r
        running = false
        load()
        model.reload()
    }
}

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
            Tab("Setup", systemImage: "checklist") { NavigationStack { SetupView() } }
        }
        // A reset starts the tabs over too: nothing on screen from before stays.
        .id(model.resets)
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
    @Published var requestLog: [MessageStore.RequestLogEntry] = []
    /// How many times everything was reset: the tabs start over each time.
    @Published var resets = 0
    @Published var lastPayload = ""
    @Published var lastRejected = ""
    @Published var lastCallback = ""
    @Published var syncCallback = SyncCallback.none
    /// Setup's test text to yourself, once queued.
    @Published var setupTest: OutboxItem?
    /// When Setup's Start was tapped, and when the shortcut last ran and was last handed a
    /// date range to read: the first run's progress, step by step.
    @Published var firstRunStartedAt: Date?
    /// Setup is running the shortcut again, batch after batch, until every chat in the
    /// range is in (see ShortcutBridge.setCatchUp).
    @Published var catchingUp = false
    private var catchUpRunsLeft = 0
    /// At most this many extra runs in setup; a long range (a year, everything) that needs
    /// more finishes in later syncs.
    static let catchUpRuns = 12
    @Published var lastRunAt: Date?
    @Published var lastWindowAt: Date?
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

    /// The automation test (see AutomationTest): armed by Test, started when the user
    /// leaves Relay (another app, the Home Screen or locked), checked when they come back.
    /// iOS doesn't run "notification from Relay" automations while Relay is on screen, so
    /// the test has to happen with Relay away.
    enum BackgroundTest: Equatable {
        case idle, armed, waiting(Date), passed, failed, tooEarly, notificationsOff
        var isRunning: Bool { if case .waiting = self { true } else { false } }
        /// The Test button: tapped while armed, it cancels.
        var testLabel: String { switch self { case .armed: "Cancel test"; case .waiting: "Testing…"; default: "Test" } }
    }
    @Published var backgroundTest = BackgroundTest.idle
    /// Relay went to the background while the test waited. A system alert (the
    /// notifications prompt on the first Test) or Control Center only makes it inactive,
    /// and coming back from those isn't the user coming back.
    private var leftDuringTest = false
    /// Relay was in the background (or not running) since it was last on screen: becoming
    /// active then is the user opening it, not an alert closing.
    private var wasAway = true

    init() {
        reload()
        NotificationCenter.default.addObserver(forName: .relayStoreChanged, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in self?.reload() }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                if case .waiting = self?.backgroundTest { self?.leftDuringTest = true }
                if case .armed = self?.backgroundTest { self?.startTestAway() }
                self?.wasAway = true
            }
        }
        NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                self?.activeSince = Date()
                if let self, self.wasAway {
                    self.wasAway = false
                    if !NotificationSender.backFromSend() { try? ShortcutBridge.noteOpened(store: self.store) }
                }
                self?.reload()
                self?.checkBackgroundTest()
            }
        }
    }

    func reload() {
        conversations = (try? store.conversations()) ?? []
        stats = (try? store.stats()) ?? (0, 0, 0)
        syncLog = (try? store.syncLog()) ?? []
        requestLog = (try? store.requestLog()) ?? []
        lastPayload = (try? store.state("debug.lastPayload")) ?? ""
        lastRejected = (try? store.state("debug.lastRejected")) ?? ""
        lastImportAt = date("setup.lastImportAt")
        lastRunAt = date("bridge.lastRunAt")
        lastWindowAt = date("bridge.lastWindowAt")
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
        firstRunStartedAt = Date()
        catchUpRunsLeft = Self.catchUpRuns
        try? ShortcutBridge.setCatchUp(true, store: store)
        setupTest = h.flatMap { try? ShortcutBridge.queueSetupTest(store: store, to: $0) }
        relayLog.notice("first run: test text \(self.setupTest == nil ? "skipped" : "queued", privacy: .public)")
        runShortcut()
    }

    /// The first run, since Start was tapped, one line per Shortcuts ask: the shortcut
    /// started, the test text went, the messages were read, then saved. Seen live: each
    /// step tells Relay as it happens. Asks 3 and 4 can't be told apart from here (nothing
    /// reports in between them), so reading shows as under way until the save.
    enum Stage { case waiting, active, done, failed }
    func firstRunStages() -> [(String, Stage)] {
        // Before Start: the same list, greyed out, so what's coming is clear.
        guard let start = firstRunStartedAt?.addingTimeInterval(-2) else {
            return [("Starting Shortcuts (ask 1 of 4)", .waiting), ("Sending you a test text (ask 2 of 4)", .waiting),
                    ("Reading your messages (ask 3 of 4)", .waiting), ("Saving them to Relay (ask 4 of 4)", .waiting),
                    ("Catching up older chats", .waiting)]
        }
        let ran = (lastRunAt ?? .distantPast) >= start
        let reading = (lastWindowAt ?? .distantPast) >= start
        let saved = (lastImportAt ?? .distantPast) >= start
        let covered = ShortcutBridge.olderBefore(store: store) == nil
        var stages: [(String, Stage)] = [(ran ? "Shortcuts started" : "Starting Shortcuts (ask 1 of 4)", ran ? .done : .active)]
        switch setupTest?.status {
        case .sent?: stages.append(("Test text sent to you", .done))
        case .failed?: stages.append(("Test text not sent: \(setupTest?.error ?? "unknown error")", .failed))
        case nil: break
        default: stages.append(("Sending you a test text (ask 2 of 4)", ran ? .active : .waiting))
        }
        stages.append((saved ? "Messages read" : "Reading your messages (ask 3 of 4)", saved ? .done : reading ? .active : .waiting))
        stages.append((saved ? "Saved \(stats.messages) messages from \(stats.conversations) chats" : "Saving them to Relay (ask 4 of 4)",
                       saved ? .done : .waiting))
        // The first read takes the newest chats; the rest of the range comes in batches.
        if saved && covered {
            stages.append((importRange == .all ? "Every chat is in" : "Every chat from the \(importRange.label.lowercased())", .done))
        } else if saved && !catchingUp && syncCallback == .success {
            stages.append(("Older chats keep coming in as Relay syncs", .done))
        } else {
            stages.append(("Catching up older chats", catchingUp ? .active : .waiting))
        }
        return stages
    }

    /// Step 2 is done: the first import is saved and every chat in the range is in (or setup
    /// ran out of catch-up runs, and later syncs finish it).
    var setupImportDone: Bool {
        syncCallback == .success || (firstRunSaved && !catchingUp && ShortcutBridge.olderBefore(store: store) == nil)
    }

    /// Back from a setup run: if older chats are still missing, run the shortcut again.
    private func continueCatchUp() -> Bool {
        guard !onboarded, firstRunStartedAt != nil, catchUpRunsLeft > 0,
              ShortcutBridge.olderBefore(store: store) != nil else {
            stopCatchUp()
            return false
        }
        catchUpRunsLeft -= 1
        catchingUp = true
        try? ShortcutBridge.setCatchUp(true, store: store)
        relayLog.notice("setup catch-up: running again, \(self.catchUpRunsLeft, privacy: .public) left")
        Task {
            try? await Task.sleep(for: .milliseconds(500))
            runShortcut()
        }
        return true
    }

    /// Picks the catch-up up again after a stop (Shortcuts came back with an error, or the
    /// user came back before it did).
    func resumeCatchUp() {
        catchUpRunsLeft = Self.catchUpRuns
        catchingUp = true
        try? ShortcutBridge.setCatchUp(true, store: store)
        runShortcut()
    }

    /// Later syncs finish what's left, alternating with new texts as usual.
    func stopCatchUp() {
        catchingUp = false
        catchUpRunsLeft = 0
        try? ShortcutBridge.setCatchUp(false, store: store)
    }

    /// The first run saved messages, whether or not Shortcuts has come back yet.
    var firstRunSaved: Bool {
        guard let start = firstRunStartedAt?.addingTimeInterval(-2), let at = lastImportAt else { return false }
        return at >= start
    }

    func openShortcutsApp() {
        disarmTest()
        if let url = URL(string: "shortcuts://") { UIApplication.shared.open(url) }
    }

    /// Opens the Relay Messages shortcut itself, where its automations' switches are.
    func openRelayShortcut() {
        disarmTest()
        var c = URLComponents(string: "shortcuts://open-shortcut")!
        c.queryItems = [URLQueryItem(name: "name", value: "Relay Messages")]
        if let url = c.url { UIApplication.shared.open(url) }
    }

    func openNotificationSettings() {
        disarmTest()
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

    /// Arms the test: it starts when the user leaves Relay, however long that takes. Tapped
    /// again before they leave, it's cancelled.
    func startBackgroundTest() {
        if backgroundTest == .armed { backgroundTest = .idle; return }
        Task {
            guard await ensureNotifications() else { backgroundTest = .notificationsOff; return }
            leftDuringTest = false
            backgroundTest = .armed
        }
    }

    /// The user left with the test armed: its notifications go out from here. iOS gives a
    /// moment in the background to schedule them.
    private func startTestAway() {
        let task = UIApplication.shared.beginBackgroundTask(withName: "automation test")
        backgroundTest = .waiting(Date().addingTimeInterval(AutomationTest.delay))
        leftDuringTest = true
        Task {
            backgroundTest = .waiting(await AutomationTest.start(store: store))
            UIApplication.shared.endBackgroundTask(task)
        }
    }

    /// Leaving for Shortcuts or Settings from Relay's own buttons isn't the test.
    private func disarmTest() {
        if backgroundTest == .armed { backgroundTest = .idle }
    }

    /// On coming back: did the test notification's run happen while Relay was away? If not,
    /// the user came back too soon, unless the time for it is up.
    func checkBackgroundTest() {
        guard case .waiting(let fireAt) = backgroundTest, leftDuringTest else { return }
        let back = Date()
        let runs = (try? store.syncLog(limit: 20)) ?? []
        // The run marks itself (AutomationTest.noteRun). The sync log is the fallback: a run
        // after the notification that finished more than a second before Relay came back,
        // since coming back runs the shortcut too.
        let ran = AutomationTest.ranAt(store: store).map { $0 > fireAt.addingTimeInterval(-1) } ?? false
            || runs.contains(where: { $0.source == "shortcut" && $0.at > fireAt.addingTimeInterval(-1) && $0.at < back.addingTimeInterval(-1) })
        AutomationTest.clear(store: store)
        if ran {
            try? store.setState("setup.automationVerifiedAt", ISO8601DateFormatter().string(from: Date()))
            backgroundTest = .passed
            relayLog.notice("automation test (background): passed")
        } else if back < fireAt.addingTimeInterval(AutomationTest.giveUp) {
            backgroundTest = .tooEarly
        } else {
            backgroundTest = .failed
            relayLog.error("automation test (background): the shortcut didn't run")
        }
        reload()
    }

    /// Keeps how long a request took, for Diagnostics: timings and the outcome only.
    func logRequest(_ r: AgentResult) {
        try? store.logRequest(outcome: r.outcome.rawValue, totalMs: r.timings.totalMs, modelMs: r.timings.modelMs,
                              sendMs: r.timings.sendMs)
    }

    /// Back to a fresh install: Relay's data and settings on this iPhone gone, and setup
    /// from the start. The shortcut stays in Shortcuts (Relay can't delete it), so the
    /// confirmation asks the user to. Their own OpenRouter key, if any, stays in the Keychain,
    /// as it does through a reinstall.
    func resetEverything() {
        try? store.resetAll()
        if let id = Bundle.main.bundleIdentifier { UserDefaults.standard.removePersistentDomain(forName: id) }
        let center = UNUserNotificationCenter.current()
        center.removeAllPendingNotificationRequests()
        center.removeAllDeliveredNotifications()
        syncCallback = .none
        setupTest = nil
        firstRunStartedAt = nil
        catchingUp = false
        catchUpRunsLeft = 0
        backgroundTest = .idle
        leftDuringTest = false
        lastCallback = ""
        modelID = OpenRouterClient.defaultModel
        reload()
        resets += 1
        onboarded = false
        relayLog.notice("reset everything")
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
        case "synced": if !continueCatchUp() { syncCallback = .success }
        case "sync-failed":
            stopCatchUp()
            syncCallback = .failed(message ?? "The shortcut stopped with an error.")
        case "sync-cancelled":
            stopCatchUp()
            syncCallback = .cancelled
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
    @State private var confirmReset = false

    var automationDetail: String {
        switch model.backgroundTest {
        case .armed: "Now leave Relay (not for Messages). The test starts when you do."
        case .waiting: "Testing. Come back when the notification says so."
        case .failed: "Didn't run. In Shortcuts, tap the arrow on each automation and turn Enabled on."
        case .tooEarly: "Not done yet. Tap Test and wait for the notification."
        case .notificationsOff: "Notifications are off, so Relay can't hand texts to the shortcut."
        case .idle, .passed: "Syncs and sends in the background. To test, tap Test and leave Relay."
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
                        Button(model.backgroundTest.testLabel) { model.startBackgroundTest() }
                            .disabled(model.backgroundTest.isRunning)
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
                Toggle("Sample chats", isOn: Binding(get: { model.hasSamples },
                                                     set: { $0 ? model.addSamples() : model.removeSamples() }))
                    .disabled(model.ownerHandle.isEmpty)
            } footer: {
                Text(model.ownerHandle.isEmpty
                     ? "Finish setup first: sample chats text your own number."
                     : "18 made-up chats for demos, listed with your real ones: formal (Daniel Price, Morgan Ellis) and casual (Jordan Reyes, José). Every member is you, so a text Relay sends to one comes to your own number.")
            }
            Section {
                NavigationLink("Diagnostics") { DiagnosticsView() }
                Button("Reset everything", role: .destructive) { confirmReset = true }
            }
        }
        .alert("Reset everything?", isPresented: $confirmReset) {
            Button("Reset", role: .destructive) { model.resetEverything() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Deletes Relay's messages, chats and settings on this iPhone, and starts setup again.\n\nAlso delete the Relay Messages shortcut in Shortcuts. Only you can do this step.")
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
            Section {
                if model.requestLog.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(model.requestLog) { r in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(Self.outcome(r.outcome))
                            Spacer()
                            Text(Self.seconds(r.totalMs)).monospacedDigit()
                                .foregroundStyle(r.totalMs > 2000 ? Color.orange : .primary)
                        }
                        Text(Self.split(r)).font(.caption).foregroundStyle(.secondary)
                    }
                }
            } header: {
                Text("Requests")
            } footer: {
                Text(Self.summary(model.requestLog))
            }
            Section("Recent syncs") {
                if model.syncLog.isEmpty { Text("None yet").foregroundStyle(.secondary) }
                ForEach(model.syncLog) { e in
                    VStack(alignment: .leading) {
                        Text("\(e.source): \(e.inserted) new, \(e.duplicates) duplicates, \(e.rejected) unreadable\(e.note.map { ", " + $0 } ?? "")")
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
        .navigationTitle("Diagnostics")
    }

    static func seconds(_ ms: Double) -> String { String(format: "%.1f s", ms / 1000) }

    static func outcome(_ o: String) -> String {
        switch o { case "sent": "Sent"; case "draft": "Draft"; case "reply": "Asked or answered"; case "failed": "Failed"; default: o }
    }

    /// Where the time went: the model's calls, then the send through the shortcut.
    static func split(_ r: MessageStore.RequestLogEntry) -> String {
        var parts: [String] = []
        if r.modelCalls > 0 { parts.append("model \(seconds(r.modelMs)) (\(r.modelCalls) call\(r.modelCalls == 1 ? "" : "s"))") }
        if let send = r.sendMs { parts.append("send \(seconds(send))") }
        parts.append(r.at.formatted(.relative(presentation: .numeric, unitsStyle: .abbreviated)))
        return parts.joined(separator: " · ")
    }

    static func summary(_ log: [MessageStore.RequestLogEntry]) -> String {
        let times = log.map(\.totalMs).sorted()
        guard let slowest = times.last else { return "From each request to the text sent, or the answer shown." }
        let over = times.filter { $0 > 2000 }.count
        return "From each request to the text sent, or the answer shown. Last \(times.count): median \(seconds(times[times.count / 2])), slowest \(seconds(slowest)), \(over) over 2 s."
    }
}

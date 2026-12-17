import RelayCore
import SwiftUI

/// Mock messages: made-up chats and texts from anyone you like, to try Relay without
/// anyone else. Texts made here go straight into Relay through the same import as a
/// sync; nothing is received for real. When Relay texts a mock person, the text really
/// goes out, to your own number.
struct MockView: View {
    @EnvironmentObject var model: AppModel
    @AppStorage("relay.sampleSecond") private var second = ""
    @State private var chatID = MockView.newPerson
    @State private var sender = ""
    @State private var newName = ""
    @State private var text = ""
    @State private var error: String?
    @State private var playing: Task<Void, Never>?
    @State private var played = 0
    @State private var total = 0
    static let newPerson = "new"

    var chats: [Conversation] {
        model.conversations.filter { $0.id.hasPrefix(SampleChats.prefix) }.sorted { $0.name < $1.name }
    }
    var chat: Conversation? { chats.first { $0.id == chatID } }
    var from: String { chatID == Self.newPerson ? newName : (chat?.isGroup == true ? sender : chat?.name ?? "") }

    var body: some View {
        Form {
            Section {
                if model.hasSamples {
                    LabeledContent("Mock chats", value: "\(chats.count)")
                    Button("Remove mock chats and texts", role: .destructive) {
                        playing?.cancel()
                        model.removeSamples()
                        chatID = Self.newPerson
                    }
                } else if model.ownerHandle.isEmpty {
                    Text("Finish setup first: mock chats send to your number.").foregroundStyle(.secondary)
                } else {
                    TextField("Another address of yours (optional)", text: $second)
                        .textContentType(.emailAddress).keyboardType(.emailAddress).textInputAutocapitalization(.never)
                    Button("Add mock chats") { run { try model.addSamples(second: second) } }
                }
            } header: {
                Text("Mock chats")
            } footer: {
                Text("20 made-up chats, 1 to 12 texts each: Mom, Work crew, two Sams, Jonathan (say Johnny), a family group in Chinese, a number that isn't in Contacts… Every member is you: when Relay texts them, the text goes to \(model.ownerHandle.isEmpty ? "your number" : model.ownerHandle)\(second.isEmpty ? "" : " (Dana: \(second))"). While they're in, Setup → Your voice uses two of them, with their voice guides. Your own picks come back when you remove them.")
            }

            if model.hasSamples {
                Section {
                    Picker("Chat", selection: $chatID) {
                        Text("New person…").tag(Self.newPerson)
                        ForEach(chats, id: \.id) { Text($0.name).tag($0.id) }
                    }
                    if chatID == Self.newPerson {
                        TextField("Their name", text: $newName).textInputAutocapitalization(.words)
                    } else if let chat, chat.isGroup {
                        Picker("From", selection: $sender) {
                            ForEach(chat.participants.compactMap(\.name), id: \.self) { Text($0).tag($0) }
                        }
                    }
                    TextField("Their text", text: $text, axis: .vertical)
                    Button("Receive it") {
                        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
                        let isNew = chatID == Self.newPerson
                        let name = from.trimmingCharacters(in: .whitespaces)
                        run { try model.receiveMock(text: t, from: name, chat: isNew ? nil : chat?.name) }
                        text = ""
                        if isNew { chatID = SampleChats.prefix + "name:" + name; newName = "" }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || from.trimmingCharacters(in: .whitespaces).isEmpty)
                } header: {
                    Text("Fake a text")
                } footer: {
                    Text("Write as anyone: it lands in Relay as if they'd texted you and a sync brought it in. Nothing shows up in Messages.")
                }
                .onChange(of: chatID) { _, _ in sender = chat?.participants.compactMap(\.name).first ?? "" }

                Section {
                    Button(playing == nil ? "Play: 10 people text you (1 min)" : "Stop") {
                        if let playing { playing.cancel(); self.playing = nil } else { play() }
                    }
                    Button("All at once") { run { try model.deliverMock(model.mockScenario().map(\.message)) } }
                        .disabled(playing != nil)
                    if total > 0 {
                        ProgressView(value: Double(played), total: Double(total)) {
                            Text("\(played) of \(total) texts arrived")
                        }
                    }
                } header: {
                    Text("Scenario")
                } footer: {
                    Text("Mom, Jordan, the work group, Dana, both Sams, the brunch group, Grandpa, José, Marco and someone new (Leah) text you over a minute. Watch them arrive in Chats, then ask the Assistant things like \"what did dana say\" or \"reply to jordan\".")
                }
            }
            if let error {
                Section { Text(error).foregroundStyle(.orange) }
            }
        }
        .navigationTitle("Mock messages")
        .onAppear { model.reload() }
    }

    private func run(_ action: () throws -> Void) {
        do { try action(); error = nil } catch { self.error = error.localizedDescription }
    }

    private func play() {
        let steps = (try? model.mockScenario()) ?? []
        total = steps.count
        played = 0
        playing = Task { @MainActor in
            var at = 0.0
            for step in steps {
                try? await Task.sleep(nanoseconds: UInt64(max(0, step.delay - at) * 1_000_000_000))
                if Task.isCancelled { break }
                at = step.delay
                do { try model.deliverMock([step.message]) } catch { self.error = error.localizedDescription; break }
                played += 1
            }
            playing = nil
        }
    }
}

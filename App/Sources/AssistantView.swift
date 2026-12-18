import RelayCore
import SwiftUI

/// Relay's two modes. Reactive: a queue of the chats waiting on you (their text is the
/// newest); the bar answers the next one, or skip it to answer later. Proactive: every
/// chat. In both, tap a chat to see its latest messages and pick it, then Full chat for every
/// text Relay has from it; in Proactive with none
/// picked, Relay finds the chat from your words. Sample chats, when on, are listed with the
/// real ones.
struct AssistantView: View {
    @EnvironmentObject var model: AppModel
    enum Mode: String, CaseIterable { case reactive = "Reactive", proactive = "Proactive" }
    @State private var mode = Mode.reactive
    /// Reactive: the chats answered this session, with their text and what Relay did.
    @State private var answers: [String: Answer] = [:]
    /// The chat being run, or "" for a request with no chat picked.
    @State private var busy: String?
    @State private var selected: String?
    @State private var say = ""
    @State private var last: AgentResult?
    /// Counts results shown in the bar, so a "Sent" line only fades if no newer one replaced it.
    @State private var shown = 0
    @FocusState private var typing: Bool
    /// The chat open in full.
    @State private var fullChat: Conversation?
    /// Skipped chats, by the time of the text that was skipped: a newer text brings it back.
    @AppStorage("relay.skipped") private var skippedJSON = "{}"

    struct Answer {
        var theirs: String
        var result: AgentResult?
    }

    /// Every chat but your own: sample texts go to your number and would fill it.
    var chats: [Conversation] { model.conversations.filter { !$0.isOwnChat(ownerHandle: model.ownerHandle) } }
    /// Chats waiting on you; codes and service alerts (`isNoReply`) stay in Proactive only.
    var waiting: [Conversation] { chats.filter { answers[$0.id] != nil || (!$0.isNoReply && model.isWaiting($0)) } }
    var toAnswer: [Conversation] { waiting.filter { answers[$0.id] != nil || !isSkipped($0) } }
    var later: [Conversation] { waiting.filter { answers[$0.id] == nil && isSkipped($0) } }

    var body: some View {
        Group {
            switch mode {
            case .reactive: reactive
            case .proactive: proactive
            }
        }
        // Tapping or scrolling outside the bar puts the keyboard away.
        .scrollDismissesKeyboard(.immediately)
        .simultaneousGesture(TapGesture().onEnded { typing = false })
        .safeAreaInset(edge: .bottom) { bar }
        .onChange(of: mode) { selected = nil; last = nil }
        .navigationDestination(item: $fullChat) { ChatView(conversation: $0) }
        .safeAreaInset(edge: .top) {
            if !model.hasKey {
                Text("Add an OpenRouter key in Setup first.").font(.subheadline).foregroundStyle(.secondary)
            }
        }
        .toolbar {
            ToolbarItem(placement: .principal) {
                Picker("Mode", selection: $mode) {
                    ForEach(Mode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
                .pickerStyle(.segmented)
                .frame(width: 240)
            }
        }
        .navigationTitle("Relay")
        .navigationBarTitleDisplayMode(.inline)
    }

    // MARK: Reactive

    var reactive: some View {
        List {
            Section {
                ForEach(toAnswer) { c in
                    row(c, text: answers[c.id]?.theirs)
                        .swipeActions { Button("Skip") { skip(c) }.tint(.orange) }
                }
            }
            if !later.isEmpty {
                Section("Later") {
                    ForEach(later) { c in
                        row(c)
                            .swipeActions { Button("Back") { unskip(c) }.tint(.blue) }
                    }
                }
            }
        }
        .overlay {
            if waiting.isEmpty {
                ContentUnavailableView("No unread texts", systemImage: "tray",
                                       description: Text("Chats waiting on your reply show up here."))
            }
        }
        .refreshable { model.reload() }
    }

    var skipped: [String: Double] {
        (try? JSONDecoder().decode([String: Double].self, from: Data(skippedJSON.utf8))) ?? [:]
    }

    func isSkipped(_ c: Conversation) -> Bool {
        guard let at = skipped[c.id] else { return false }
        return (c.lastMessageAt?.timeIntervalSince1970 ?? 0) <= at
    }

    func skip(_ c: Conversation) {
        var s = skipped
        s[c.id] = c.lastMessageAt?.timeIntervalSince1970 ?? 0
        save(s)
        if selected == c.id { selected = nil }
    }

    func unskip(_ c: Conversation) {
        var s = skipped
        s[c.id] = nil
        save(s)
    }

    func save(_ s: [String: Double]) {
        skippedJSON = (try? String(decoding: JSONEncoder().encode(s), as: UTF8.self)) ?? "{}"
    }

    // MARK: Proactive

    var selectedChat: Conversation? { chats.first { $0.id == selected } }
    /// Reactive: the next chat in the queue (top of the list, not answered yet).
    var next: Conversation? { toAnswer.first { answers[$0.id] == nil } }
    /// Who the bar talks to: the picked chat; in Reactive, else the next in the queue.
    /// With none, Relay finds the chat from the words.
    var target: Conversation? { selectedChat ?? (mode == .reactive ? next : nil) }

    var proactive: some View {
        List(chats) { c in row(c) }
            .overlay { if chats.isEmpty { ContentUnavailableView("No chats yet", systemImage: "tray") } }
            .refreshable { model.reload() }
    }

    // MARK: A chat: its newest text, or its latest messages once picked

    func row(_ c: Conversation, text: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                header(c)
                pickMark(c)
            }
            if selected == c.id {
                preview(c)
                HStack {
                    Button("Full chat (\(c.messageCount))") { fullChat = c }.buttonStyle(.bordered).controlSize(.small)
                    Spacer()
                    if mode == .reactive, answers[c.id] == nil, !isSkipped(c) {
                        Button("Skip for now") { skip(c) }.buttonStyle(.bordered).controlSize(.small)
                    }
                }
            } else {
                Text(text ?? c.lastMessageLine ?? "")
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(mode == .reactive ? 3 : 1)
            }
            if let r = answers[c.id]?.result {
                ResultView(result: r) { draft in
                    approve(draft) { answers[c.id]?.result = $0 }
                } cancel: {
                    answers[c.id]?.result = nil
                }
            } else if busy == c.id {
                ProgressView().frame(maxWidth: .infinity, alignment: .trailing)
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { pick(c) }
        .listRowBackground(target?.id == c.id ? Color.accentColor.opacity(0.08) : nil)
    }

    /// The chat's latest messages, as Messages shows them.
    func preview(_ c: Conversation) -> some View {
        let messages = (try? model.store.messages(conversationID: c.id, limit: 8)) ?? []
        return VStack(spacing: 4) {
            ForEach(messages) { m in Bubble(message: m, group: c.isGroup) }
        }
    }

    // MARK: The bar: say what to send, to the picked chat or to whoever your words name

    var bar: some View {
            VStack(alignment: .leading, spacing: 8) {
                if busy == "" {
                    ProgressView().frame(maxWidth: .infinity)
                } else if let last {
                    ResultView(result: last) { draft in
                        approve(draft) { self.last = $0 }
                    } cancel: {
                        self.last = nil
                    }
                }
                HStack {
                    TextField(target.map { "Tell \($0.name)…" } ?? "Tell Relay what to send, e.g. ask johnny…",
                              text: $say, axis: .vertical)
                        .textFieldStyle(.roundedBorder)
                        .lineLimit(1...4)
                        .focused($typing)
                        .onSubmit(send)
                    Button(action: send) { Image(systemName: "arrow.up.circle.fill").font(.title) }
                        .disabled(say.trimmingCharacters(in: .whitespaces).isEmpty || busy != nil || !model.hasKey)
                }
            }
            .padding()
            .background(.bar)
    }

    func pick(_ c: Conversation) {
        withAnimation(.snappy) { selected = selected == c.id ? nil : c.id }
    }

    /// A disclosure chevron: down while the chat's messages are showing.
    func pickMark(_ c: Conversation) -> some View {
        Image(systemName: "chevron.right")
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .rotationEffect(.degrees(selected == c.id ? 90 : 0))
    }

    func send() {
        let text = say.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, busy == nil, let agent = model.makeAgent() else { return }
        say = ""
        last = nil
        busy = ""
        let chat = target
        let inRow = mode == .reactive && chat != nil
        if inRow, let chat {
            answers[chat.id] = Answer(theirs: answers[chat.id]?.theirs ?? chat.lastMessageLine ?? "")
            busy = chat.id
        }
        Task {
            let r = await agent.run(request: text, to: chat)
            model.logRequest(r)
            if inRow, let chat, r.conversation.map({ $0.id == chat.id }) ?? true {
                answers[chat.id]?.result = r
                if selected == chat.id { selected = nil }
                // Sent: the line shows a moment, then the chat leaves the queue. Drafts,
                // questions and failures stay until dealt with.
                if r.outcome == .sent { fade { answers[chat.id] = nil } }
            } else {
                // It went to another chat ("tell chris…" with Jordan's open): this one still waits.
                if inRow, let chat, answers[chat.id]?.result == nil { answers[chat.id] = nil }
                last = r
                shown += 1
                let mine = shown
                if r.outcome == .sent { fade { if shown == mine { last = nil } } }
            }
            busy = nil
            model.reload()
        }
    }

    /// Runs `clear` after a "Sent" line has been up long enough to read.
    func fade(_ clear: @escaping () -> Void) {
        Task {
            try? await Task.sleep(for: .seconds(4))
            withAnimation(.easeOut) { clear() }
        }
    }

    // MARK: Shared

    func header(_ c: Conversation) -> some View {
        HStack {
            Text(c.name.isEmpty ? c.id : c.name).font(.headline)
            if c.isGroup { Image(systemName: "person.3").font(.caption) }
            Spacer()
            if let d = c.lastMessageAt {
                Text(d, format: .relative(presentation: .numeric, unitsStyle: .abbreviated)).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    func approve(_ draft: Draft, then done: @escaping (AgentResult) -> Void) {
        guard let agent = model.makeAgent() else { return }
        Task {
            let r = await agent.approve(draft)
            model.logRequest(r)
            done(r)
            model.reload()
        }
    }
}

struct ResultView: View {
    let result: AgentResult
    let approve: (Draft) -> Void
    let cancel: () -> Void

    var body: some View {
        if result.outcome == .sent {
            // One line: who it went to, what, and how long it took.
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                Text("\(Text("\(result.conversation?.name ?? "chat"):").foregroundStyle(.secondary)) \(result.message ?? result.text)")
                    .lineLimit(1)
                Spacer(minLength: 4)
                Text(timing).font(.caption2).foregroundStyle(.secondary)
            }
            .font(.subheadline)
            .transition(.opacity)
        } else {
            details
        }
    }

    var timing: String {
        String(format: "%.1f s", result.timings.totalMs / 1000)
    }

    var details: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch result.outcome {
            case .sent:
                EmptyView()
            case .draft:
                if let d = result.draft {
                    Label("Draft for \(d.conversationName)", systemImage: "pencil.circle").foregroundStyle(.orange)
                    Text(d.text).padding(8).background(.orange.opacity(0.12), in: .rect(cornerRadius: 10))
                    HStack {
                        Button("Send") { approve(d) }.buttonStyle(.borderedProminent)
                        Button("Cancel", role: .cancel, action: cancel).buttonStyle(.bordered)
                    }
                }
            case .reply:
                Text(result.text)
                if let d = result.draft {
                    Button("Send to \(d.conversationName)") { approve(d) }.buttonStyle(.bordered)
                }
            case .failed:
                Label(result.text.isEmpty ? (result.error ?? "Something went wrong") : result.text, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
            Text(String(format: "%.1f s · %d model call%@", result.timings.totalMs / 1000, result.modelCalls, result.modelCalls == 1 ? "" : "s"))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

/// One text, as Messages shows it.
struct Bubble: View {
    let message: Message
    let group: Bool

    var body: some View {
        VStack(alignment: message.isFromMe ? .trailing : .leading, spacing: 1) {
            if group && !message.isFromMe {
                Text(message.senderLabel).font(.caption2).foregroundStyle(.secondary)
            }
            Text(message.text)
                .font(.subheadline)
                .padding(.horizontal, 10).padding(.vertical, 6)
                .background(message.isFromMe ? Color.blue.opacity(0.2) : Color.gray.opacity(0.15), in: .rect(cornerRadius: 12))
        }
        .frame(maxWidth: .infinity, alignment: message.isFromMe ? .trailing : .leading)
    }
}

/// Every text Relay has from a chat, oldest first, opening at the newest. Relay keeps each
/// chat's newest 10 from the import and every text since, so older ones aren't here.
struct ChatView: View {
    @EnvironmentObject var model: AppModel
    let conversation: Conversation

    var body: some View {
        let messages = (try? model.store.messages(conversationID: conversation.id, limit: 5_000)) ?? []
        ScrollView {
            LazyVStack(spacing: 4) {
                Text("Relay has \(messages.count) texts from this chat: its newest 10 when it was imported, and every text since.")
                    .font(.caption).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    .padding(.vertical, 8)
                ForEach(Array(messages.enumerated()), id: \.element.id) { i, m in
                    if i == 0 || !Calendar.current.isDate(m.date, inSameDayAs: messages[i - 1].date) {
                        Text(m.date.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption2).foregroundStyle(.secondary).padding(.top, 8)
                    }
                    Bubble(message: m, group: conversation.isGroup)
                }
            }
            .padding(.horizontal)
        }
        .defaultScrollAnchor(.bottom)
        .navigationTitle(conversation.name)
        .navigationBarTitleDisplayMode(.inline)
    }
}

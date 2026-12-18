import RelayCore
import RelayMock
import SwiftUI

struct LabView: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        VStack(spacing: 0) {
            header
            if let error = lab.error {
                HStack {
                    Text(error).foregroundStyle(.red)
                    Spacer()
                    Button("Dismiss") { lab.error = nil }
                }
                .padding(.horizontal, 12).padding(.vertical, 6)
                .background(.red.opacity(0.08))
            }
            Divider()
            HStack(spacing: 0) {
                ChatList().frame(width: 230)
                Divider()
                ChatPane().frame(minWidth: 300, maxWidth: .infinity)
                Divider()
                TryPane().frame(width: 470)
            }
        }
    }

    private var header: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Relay Lab").font(.headline)
                Text(lab.modelName).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if let busy = lab.busy {
                ProgressView().controlSize(.small)
                Text(busy).font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Button("Reset chats") { Task { await lab.reset() } }
            if lab.mode == .reply {
                Button("Reply to all") { Task { await lab.replyAll() } }
                    .disabled(lab.waiting.isEmpty)
            } else {
                Button("Run all tests") { Task { await lab.runAllCases() } }
            }
        }
        .disabled(lab.busy != nil)
        .padding(.horizontal, 14).padding(.vertical, 10)
    }
}

// MARK: Chats

struct ChatList: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        VStack(spacing: 0) {
            Picker("Kind", selection: $lab.mode) {
                ForEach(Try.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding([.horizontal, .top], 8)
            Picker("Sort", selection: $lab.sort) {
                ForEach(Lab.Sort.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented).labelsHidden()
            .padding(8)
            Text(lab.mode == .reply ? "Unread · \(lab.shown.count)" : "All chats · \(lab.shown.count)")
                .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 12).padding(.bottom, 6)
            Divider()
            list
        }
        .onChange(of: lab.mode) { lab.keepSelectionShown() }
    }

    private var list: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 0) {
                if lab.shown.isEmpty {
                    Text(lab.mode == .reply ? "No unread texts." : "No chats.")
                        .foregroundStyle(.secondary).padding(12)
                }
                ForEach(lab.shown) { c in
                    Button { lab.select(c.id) } label: { row(c) }
                        .buttonStyle(.plain)
                        .background(lab.selected == c.id ? Color.accentColor.opacity(0.15) : .clear)
                    Divider()
                }
            }
        }
    }

    private func row(_ c: Conversation) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 6) {
                Text(c.name).font(.body.weight(.medium)).lineLimit(1)
                if c.isGroup { Image(systemName: "person.3").font(.caption2).foregroundStyle(.secondary) }
                Spacer()
                if let at = c.lastMessageAt { Text(RelativeTime.describe(at, now: Date())).font(.caption).foregroundStyle(.secondary) }
            }
            HStack(spacing: 6) {
                register(c.name)
                Text(c.lastMessagePreview ?? "").font(.caption).foregroundStyle(.secondary).lineLimit(1)
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func register(_ name: String) -> some View {
        if MockChats.formal.contains(name) { Tag(text: "formal", color: .purple) }
        else { Tag(text: "casual", color: .gray) }
    }
}

struct ChatPane: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        let chat = lab.chats.first { $0.id == lab.selected }
        VStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 2) {
                Text(chat?.name ?? "No chat").font(.headline)
                if let chat {
                    Text(chat.participants.map(\.label).joined(separator: ", ")).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(spacing: 6) {
                        let now = Date()
                        ForEach(Array(lab.messages.enumerated()), id: \.element.id) { i, m in
                            // A time line wherever the label the model sees changes ("2d ago", "1h ago").
                            let label = RelativeTime.describe(m.date, now: now)
                            if i == 0 || RelativeTime.describe(lab.messages[i - 1].date, now: now) != label {
                                Text(Self.timeLine(m.date, label: label))
                                    .font(.caption).foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity).padding(.top, i == 0 ? 0 : 8)
                            }
                            bubble(m, group: chat?.isGroup ?? false).id(m.id)
                        }
                    }
                    .padding(12)
                }
                .onChange(of: lab.messages.last?.id) { _, id in if let id { proxy.scrollTo(id, anchor: .bottom) } }
                .onAppear { if let id = lab.messages.last?.id { proxy.scrollTo(id, anchor: .bottom) } }
            }
        }
    }

    /// "2d ago · Tue Dec 15, 2:10 PM": what the model sees, then the date itself.
    static func timeLine(_ date: Date, label: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "EEE MMM d, h:mm a"
        let absolute = f.string(from: date)
        return absolute.contains(label) ? absolute : "\(label) · \(absolute)"
    }

    private func bubble(_ m: Message, group: Bool) -> some View {
        HStack {
            if m.isFromMe { Spacer(minLength: 40) }
            VStack(alignment: m.isFromMe ? .trailing : .leading, spacing: 2) {
                if group && !m.isFromMe { Text(m.senderLabel).font(.caption2).foregroundStyle(.secondary) }
                Text(m.text.isEmpty ? "(no text)" : m.text)
                    .textSelection(.enabled)
                    .padding(.horizontal, 10).padding(.vertical, 6)
                    .background(m.isFromMe ? Color.blue : Color.gray.opacity(0.18), in: RoundedRectangle(cornerRadius: 14))
                    .foregroundStyle(m.isFromMe ? .white : .primary)
            }
            if !m.isFromMe { Spacer(minLength: 40) }
        }
    }
}

// MARK: Try a request

struct TryPane: View {
    @EnvironmentObject var lab: Lab

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if lab.mode == .reply {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(title: "Reactive", note: "to \(lab.selectedChat?.name ?? "the chat you pick")")
                HStack {
                    TextField(Lab.replyDefault, text: $lab.replyRequest)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await lab.runReply() } }
                    Button("Run") { Task { await lab.runReply() } }
                        .disabled(lab.busy != nil || lab.replyRequest.trimmingCharacters(in: .whitespaces).isEmpty
                                  || lab.alreadyReplied != nil)
                }
                if let c = lab.alreadyReplied {
                    Text("Already replied to \(c.name). Undo it to try again.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .padding(10)
            } else {
            VStack(alignment: .leading, spacing: 8) {
                SectionTitle(title: "Proactive", note: "Relay finds the chat from your words")
                HStack {
                    TextField("e.g. tell mom I'm running late", text: $lab.request)
                        .textFieldStyle(.roundedBorder)
                        .onSubmit { Task { await lab.runStart() } }
                    Button("Run") { Task { await lab.runStart() } }
                        .disabled(lab.busy != nil || lab.request.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Picker("Finds the chat", selection: $lab.identify) {
                    Text("A · phone decides").tag(AgentConfig.Identify.matcher)
                    Text("B · model picks from shortlist").tag(AgentConfig.Identify.candidates)
                    Text("C · model searches").tag(AgentConfig.Identify.search)
                }
                .pickerStyle(.menu)
                DisclosureGroup("Test requests · \(labCases.count)") {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(labCases.enumerated()), id: \.offset) { _, k in
                            Button { Task { await lab.runCase(k) } } label: {
                                HStack(alignment: .firstTextBaseline) {
                                    Text(k.request).lineLimit(1)
                                    Spacer(minLength: 8)
                                    Text("→ " + k.expected).foregroundStyle(.secondary).lineLimit(1)
                                }
                                .font(.callout)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .padding(.vertical, 2)
                        }
                    }
                    .disabled(lab.busy != nil)
                }
                .font(.callout)
            }
            .padding(10)
            }
            HStack {
                Spacer()
                Button("Undo all sends") { lab.undoAll() }
                    .disabled(lab.busy != nil || !lab.tries.contains { !$0.undone && !$0.sentIDs.isEmpty })
            }
            .padding(.horizontal, 10).padding(.bottom, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if lab.tries.isEmpty {
                        Text("Reactive: pick an unread chat on the left and Relay answers its newest text; Reply to all does that in every chat waiting on you. Proactive: type a request as you'd say it to the glasses and Relay finds the chat; the test requests check it reaches the right one, and the menu picks how it finds it. Each result shows what Relay did, how long it took and the exact prompt the model got. Texts go nowhere: sent ones land in the mock chat. Undo takes one back; Run again undoes it and asks the model again.")
                            .foregroundStyle(.secondary).padding(.top, 4)
                    }
                    ForEach(lab.tries) { t in TryCard(t: t) }
                }
                .padding(10)
            }
        }
    }
}

struct SectionTitle: View {
    let title: String
    let note: String

    var body: some View {
        HStack(spacing: 6) {
            Text(title).font(.headline)
            Text(note).font(.callout).foregroundStyle(.secondary)
        }
    }
}

struct TryCard: View {
    @EnvironmentObject var lab: Lab
    let t: Try

    var body: some View {
        let r = t.result
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text(t.kind.rawValue.uppercased()).foregroundStyle(.secondary)
                // How the agent read the words; orange when that isn't the section it came from.
                let read = t.result.kind
                let matches = (t.kind == .reply) == (read == .reply)
                Text("· Relay read it as " + (read == .reply ? "a reply" : read == .start ? "a new text" : "a question"))
                    .foregroundStyle(matches || read == .question ? Color.secondary : Color.orange)
            }
            .font(.caption2.weight(.semibold))
            Text(t.request).font(.body.weight(.semibold))
            if let v = t.verdict, let want = t.expected {
                HStack(spacing: 6) {
                    Tag(text: v == "right" ? "Right" : v == "wrong" ? "Wrong chat" : v == "asked" ? "Asked instead" : "Failed",
                        color: v == "right" ? .green : v == "wrong" ? .red : .orange)
                    Text("should reach: " + want).font(.caption).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 6) {
                Tag(text: t.undone ? "Undone" : label(r), color: t.undone ? .gray : color(r))
                if let name = r.conversation?.name ?? r.draft?.conversationName { Text(name).font(.callout) }
                Spacer()
                Text(String(format: "%.2f s · %d model call%@", r.timings.totalMs / 1000, r.modelCalls, r.modelCalls == 1 ? "" : "s"))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text(r.outcome == .reply ? r.text : (r.message ?? r.text))
                .strikethrough(t.undone)
                .foregroundStyle(t.undone ? .secondary : .primary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
                .background(.gray.opacity(0.08), in: RoundedRectangle(cornerRadius: 8))
            HStack {
                if t.draftOpen {
                    Button("Send") { Task { await lab.send(t) } }
                    Button("Discard") { lab.discard(t) }
                }
                if !t.sentIDs.isEmpty && !t.undone { Button("Undo") { lab.undo(t) } }
                Button("Run again") { Task { await lab.again(t) } }
            }
            .disabled(lab.busy != nil)
            DisclosureGroup("Prompt") {
                ScrollView {
                    Text(t.prompt).font(.system(.caption, design: .monospaced)).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(height: 260)
            }
            .font(.callout)
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).strokeBorder(.gray.opacity(0.25)))
    }

    private func label(_ r: AgentResult) -> String {
        switch r.outcome {
        case .sent: "Sent"
        case .draft: "Draft"
        case .reply: Resolver.isQuestion(t.request) ? "Answer" : "Asked you"
        case .failed: "Failed"
        }
    }

    private func color(_ r: AgentResult) -> Color {
        switch r.outcome {
        case .sent: .green
        case .draft: .orange
        case .reply: .blue
        case .failed: .red
        }
    }
}

struct Tag: View {
    let text: String
    let color: Color
    var body: some View {
        Text(text).font(.caption2.bold())
            .padding(.horizontal, 6).padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
            .foregroundStyle(color)
    }
}

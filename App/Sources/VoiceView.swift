import RelayCore
import SwiftUI

/// The two chats whose texts are the user's voices: one casual (a friend, Mom), one
/// professional (a recruiter, a client). Relay guesses both; the user can change either.
@MainActor final class VoicePicks: ObservableObject {
    @Published private(set) var casual: Conversation?
    @Published private(set) var professional: Conversation?
    @Published private(set) var cards: [Register: [String]] = [:]
    @Published private(set) var counts: [Register: Int] = [:]
    /// The AI-written guide to each voice, for the chat picked now.
    @Published private(set) var guides: [Register: String] = [:]
    @Published var previews: [Register: String] = [:]
    @Published var previewing = false
    @Published var previewError: String?
    private var loaded = false

    static let previewRequest = "running 10 min late"

    /// The saved picks, or Relay's guesses when there are none.
    func load(_ model: AppModel) {
        guard !loaded else { return }
        loaded = true
        let guess = Register.guess(store: model.store, knows: PhoneDictionary.check)
        set(.casual, Register.reference(.casual, store: model.store) ?? guess.casual, model)
        set(.professional, Register.reference(.professional, store: model.store) ?? guess.professional, model)
    }

    func conversation(_ r: Register) -> Conversation? { r == .casual ? casual : professional }

    func set(_ r: Register, _ conv: Conversation?, _ model: AppModel) {
        if r == .casual { casual = conv } else { professional = conv }
        let mine = texts(r, model)
        cards[r] = Register.card(mine)
        counts[r] = mine.count
        guides[r] = conv.flatMap { Register.guide(r, from: $0.id, store: model.store) }
        previews = [:]
    }

    /// Saves the picks, and has the AI write the guide for any pick that has none yet.
    func save(_ model: AppModel) {
        try? Register.setReferences(casual: casual?.id, professional: professional?.id, store: model.store)
        let missing = Register.allCases.filter { conversation($0) != nil && guides[$0] == nil && !texts($0, model).isEmpty }
        if !missing.isEmpty, !previewing { Task { await write(model, preview: false) } }
    }

    /// The user's own texts in the picked chat, newest first.
    func texts(_ r: Register, _ model: AppModel) -> [String] {
        Self.texts(conversation(r), model.store)
    }

    static func texts(_ conv: Conversation?, _ store: MessageStore) -> [String] {
        guard let c = conv else { return [] }
        let msgs = (try? store.messages(conversationID: c.id, limit: 200)) ?? []
        return msgs.reversed().filter { $0.isFromMe }.map(\.text)
            .filter { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    /// The AI reads up to 20 of the user's texts from each picked chat (zero data
    /// retention) and writes a guide to that voice, saved on the phone; every reply in
    /// that register gets it in its system prompt. Then the same text in both voices,
    /// from the guides.
    func write(_ model: AppModel, preview: Bool = true) async {
        guard let client = model.makeModelClient() else {
            previewError = "Add an OpenRouter key in Setup to see this."
            return
        }
        previewing = true
        previewError = nil
        defer { previewing = false }
        let casualTexts = texts(.casual, model), proTexts = texts(.professional, model)
        let picked: [Register: String] = [.casual: casual?.id, .professional: professional?.id].compactMapValues { $0 }
        do {
            async let cg = Self.guide(.casual, casualTexts, Self.names(casual), client)
            async let pg = Self.guide(.professional, proTexts, Self.names(professional), client)
            let written: [Register: String?] = try await [.casual: cg, .professional: pg]
            for (r, text) in written {
                // Skip a guide for a chat the user changed away from while it was being written.
                guard let text, let id = picked[r], conversation(r)?.id == id else { continue }
                try? Register.setGuide(text, for: r, from: id, store: model.store)
                guides[r] = text
            }
            guard preview else { return }
            async let c = Register.preview(Self.previewRequest, register: .casual, examples: casualTexts, guide: guides[.casual], model: client)
            async let p = Register.preview(Self.previewRequest, register: .professional, examples: proTexts, guide: guides[.professional], model: client)
            previews = try await [.casual: c, .professional: p]
        } catch {
            previewError = "Couldn't reach the model: \(error.localizedDescription)"
        }
    }

    nonisolated static func guide(_ r: Register, _ texts: [String], _ names: [String], _ client: ModelClient) async throws -> String? {
        texts.isEmpty ? nil : try await Register.writeGuide(register: r, examples: texts, names: names, model: client)
    }

    /// A chat's name and its people's names, kept out of the guide's samples.
    static func names(_ conv: Conversation?) -> [String] {
        guard let conv else { return [] }
        return [conv.name] + conv.participants.compactMap(\.name)
    }
}

/// Pick (or confirm) the casual and professional chats, see what Relay learned from
/// each, and the same text written both ways.
struct VoiceStepView: View {
    @EnvironmentObject var model: AppModel
    @ObservedObject var picks: VoicePicks
    /// Called after the user changes a pick (settings save right away; setup saves on Continue).
    var onPick: () -> Void = {}
    @State private var choosing: Register?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.conversations.isEmpty {
                Text("No chats yet. Once Relay has imported your chats, pick them in Setup → Your voice.")
                    .foregroundStyle(.secondary)
            } else {
                VoiceCard(register: .casual, picks: picks) { choosing = .casual }
                VoiceCard(register: .professional, picks: picks) { choosing = .professional }
                preview
            }
        }
        .onAppear { picks.load(model) }
        .sheet(isPresented: Binding(get: { choosing != nil }, set: { if !$0 { choosing = nil } })) {
            if let r = choosing {
                ChatPicker(register: r, selected: picks.conversation(r)) { conv in
                    picks.set(r, conv, model)
                    onPick()
                    choosing = nil
                }
            }
        }
    }

    @ViewBuilder var preview: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Your voice guides").font(.headline)
            Button(picks.previewing ? "Writing…" : picks.guides.isEmpty ? "Write my voice guides" : "Rewrite them") {
                Task { await picks.write(model) }
            }
            .buttonStyle(.bordered).disabled(picks.previewing)
            Text("The AI reads up to \(Register.guideTextLimit) of your texts from each chat and writes a guide to how you text there. "
                 + "The guides stay on this phone and steer every reply in that voice. The model keeps nothing.")
                .font(.caption).foregroundStyle(.secondary)
            if !picks.previews.isEmpty {
                Text("“\(VoicePicks.previewRequest)”, both ways").font(.subheadline.weight(.semibold)).padding(.top, 4)
            }
            ForEach(Register.allCases, id: \.self) { r in
                if let text = picks.previews[r] {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("To \(picks.conversation(r)?.name ?? (r == .casual ? "a friend" : "a recruiter"))")
                            .font(.caption).foregroundStyle(.secondary)
                        Text(text).padding(10).background(.blue.opacity(0.15), in: .rect(cornerRadius: 14))
                    }
                }
            }
            if let e = picks.previewError { Text(e).font(.caption).foregroundStyle(.red) }
        }
    }
}

private struct VoiceCard: View {
    let register: Register
    @ObservedObject var picks: VoicePicks
    let change: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(register == .casual ? "Casual" : "Professional").font(.caption.weight(.semibold))
                        .foregroundStyle(register == .casual ? .green : .indigo)
                    Text(picks.conversation(register)?.name ?? "None").font(.title3.bold())
                }
                Spacer()
                Button("Change", action: change).buttonStyle(.bordered)
            }
            if picks.conversation(register) == nil {
                Text(register == .professional
                     ? "No professional chats found. Relay will write professional texts in your voice, cleaned up."
                     : "Pick a chat where you text casually.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else if let guide = picks.guides[register] {
                Text(guide).font(.subheadline)
                Text("Written by the AI from your texts in this chat").font(.caption).foregroundStyle(.secondary)
            } else if let card = picks.cards[register], !card.isEmpty {
                Text(card.joined(separator: " · ")).font(.subheadline)
                Text("From \(picks.counts[register] ?? 0) of your texts").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("None of your texts in this chat yet.").font(.subheadline).foregroundStyle(.secondary)
            }
            Text(register == .casual ? "Casual chats: short texts send right away." : "Professional chats: always a draft for you to check.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .padding(14)
        .background(.gray.opacity(0.1), in: .rect(cornerRadius: 14))
    }
}

private struct ChatPicker: View {
    @EnvironmentObject var model: AppModel
    let register: Register
    let selected: Conversation?
    let pick: (Conversation?) -> Void

    var body: some View {
        NavigationStack {
            List {
                if register == .professional {
                    Button("None") { pick(nil) }
                }
                ForEach(model.conversations.filter { $0.id != "setup-test" }) { c in
                    Button { pick(c) } label: {
                        HStack {
                            VStack(alignment: .leading) {
                                Text(c.name).foregroundStyle(.primary)
                                Text("\(c.messageCount) messages").font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            if c.id == selected?.id { Image(systemName: "checkmark").foregroundStyle(.blue) }
                        }
                    }
                }
            }
            .navigationTitle(register == .casual ? "Casual chat" : "Professional chat")
            .navigationBarTitleDisplayMode(.inline)
        }
    }
}

/// Setup → Your voice: the same picks, saved as soon as they change.
struct VoiceSettingsView: View {
    @EnvironmentObject var model: AppModel
    @StateObject private var picks = VoicePicks()

    var body: some View {
        ScrollView {
            VoiceStepView(picks: picks) { picks.save(model) }.padding()
        }
        .navigationTitle("Your voice")
        .navigationBarTitleDisplayMode(.inline)
    }
}

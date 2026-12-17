import RelayCore
import SwiftUI

/// One request in, one text out. Short texts to a clearly named chat are sent at once;
/// anything else comes back as a draft to approve.
struct AssistantView: View {
    @EnvironmentObject var model: AppModel
    @State private var request = ""
    @State private var running = false
    @State private var turns: [Turn] = []

    struct Turn: Identifiable {
        let id = UUID()
        var request: String
        var result: AgentResult?
    }

    var body: some View {
        List {
            if !model.hasKey {
                Text("Add an OpenRouter key in Setup first.").foregroundStyle(.secondary)
            }
            ForEach($turns) { $turn in
                VStack(alignment: .leading, spacing: 8) {
                    Text(turn.request).font(.headline)
                    if let r = turn.result {
                        ResultView(result: r) { draft in
                            Task {
                                guard let agent = model.makeAgent() else { return }
                                turn.result = await agent.approve(draft)
                                model.reload()
                            }
                        } cancel: {
                            turn.result?.outcome = .reply
                            turn.result?.text = "Not sent."
                            turn.result?.draft = nil
                        }
                    } else {
                        ProgressView()
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .overlay {
            if turns.isEmpty {
                ContentUnavailableView("Tell Relay what to send", systemImage: "text.bubble",
                                       description: Text("For example: \"tell mom I'm running 10 minutes late\"."))
            }
        }
        .safeAreaInset(edge: .bottom) {
            HStack {
                TextField("Tell Relay what to send", text: $request, axis: .vertical)
                    .textFieldStyle(.roundedBorder)
                    .lineLimit(1...4)
                    .onSubmit(run)
                Button(action: run) { Image(systemName: "arrow.up.circle.fill").font(.title) }
                    .disabled(request.trimmingCharacters(in: .whitespaces).isEmpty || running || !model.hasKey)
            }
            .padding()
            .background(.bar)
        }
        .navigationTitle("Relay")
    }

    func run() {
        let text = request.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let agent = model.makeAgent() else { return }
        request = ""
        running = true
        let turn = Turn(request: text)
        turns.append(turn)
        Task {
            let result = await agent.run(request: text)
            if let i = turns.firstIndex(where: { $0.id == turn.id }) { turns[i].result = result }
            running = false
            model.reload()
        }
    }
}

struct ResultView: View {
    let result: AgentResult
    let approve: (Draft) -> Void
    let cancel: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            switch result.outcome {
            case .sent:
                Label("Sent to \(result.conversation?.name ?? "chat")", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                Text(result.message ?? result.text).padding(8).background(.blue.opacity(0.15), in: .rect(cornerRadius: 10))
            case .draft:
                if let d = result.draft {
                    Label("Draft for \(d.conversationName)", systemImage: "pencil.circle").foregroundStyle(.orange)
                    if result.register == .professional {
                        Text("Professional contact: check it before it goes.").font(.caption).foregroundStyle(.secondary)
                    }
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

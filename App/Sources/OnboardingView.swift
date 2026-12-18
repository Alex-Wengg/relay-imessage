import RelayCore
import SwiftUI

/// First launch: one step per screen. Each step checks itself and moves on, and says
/// what to do when it doesn't work. Shortcuts opens twice (to add the shortcut and for
/// the first import); after that, nothing leaves Relay.
struct OnboardingView: View {
    @EnvironmentObject var model: AppModel
    @Environment(\.scenePhase) private var scenePhase
    @State private var step = Step.welcome
    @State private var leftToAdd = false
    @State private var importing = false
    @State private var myNumber = ""

    enum Step: Int, CaseIterable { case welcome, add, allow, automate, done }

    var body: some View {
        VStack(spacing: 0) {
            if step != .welcome { nav }
            if step != .welcome && step != .done {
                ProgressView(value: Double(step.rawValue), total: Double(Step.allCases.count - 2))
                    .padding(.horizontal).padding(.top)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 20) { content }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .scrollBounceBehavior(.basedOnSize)
            footer.padding(24)
        }
        .animation(.default, value: step)
        .onChange(of: scenePhase) { _, phase in
            // Back from Shortcuts after adding it: go straight on to the import.
            if phase == .active, step == .add, leftToAdd { step = .allow }
        }
        .onChange(of: model.syncCallback) { _, _ in importing = false }
        .onAppear {
            if myNumber.isEmpty { myNumber = model.ownerHandle }
            // Setup left half done (Relay closed or updated): pick up where it stopped.
            if step == .welcome, model.lastImportAt != nil, model.shortcutUpToDate { step = .automate }
        }
    }

    /// Back and Next on every step: Next moves on without the step being done, so a step
    /// can be left for later and come back to.
    var nav: some View {
        HStack {
            Button {
                leftToAdd = false
                step = Step(rawValue: step.rawValue - 1) ?? .welcome
            } label: {
                Label("Back", systemImage: "chevron.left")
            }
            Spacer()
            if step != .done {
                Button {
                    step = Step(rawValue: step.rawValue + 1) ?? .done
                } label: {
                    HStack(spacing: 4) { Text("Next"); Image(systemName: "chevron.right") }
                }
            }
        }
        .padding(.horizontal).padding(.top, 8)
    }

    /// Where to go while the automation test runs: anywhere but Relay and Messages.
    static let leave = "go to the Home Screen or another app (not Messages), or lock your phone"

    /// Step 2 needs your own number: the test text to it is what front-loads the
    /// Send Message permission.
    var numberIsValid: Bool { myNumber.filter(\.isNumber).count >= 10 }

    // MARK: Steps

    @ViewBuilder var content: some View {
        switch step {
        case .welcome:
            Image(systemName: "text.bubble.fill").font(.system(size: 56)).foregroundStyle(.blue).padding(.top, 40)
            Text("Relay").font(.largeTitle.bold())
            Text("Tell Relay what to say. It writes the text the way you'd write it to that person, and sends it.")
                .font(.title3)
            Point(icon: "lock.iphone", title: "Your messages stay on this iPhone",
                  text: "Relay copies them into a database on this iPhone. No server, no backup, no logs.")
            Point(icon: "sparkles", title: "Only the chat you're replying to is used",
                  text: "To write a text, its recent messages go to the model with zero data retention. Nothing is kept.")
            Point(icon: "clock", title: "About two minutes to set up",
                  text: "Apple lets apps read and send messages only through Shortcuts, so you'll add one shortcut.")

        case .add:
            Header(number: 1, title: "Add the Relay Messages shortcut",
                   text: "It's how Relay reads and sends your messages. It runs only on this iPhone.")
            Instruction(items: ["Tap **Add Shortcut** below.",
                                "Choose **Shortcuts** in the list. (Not there? Tap **Save to Files**, then open the file in Files.)",
                                "Tap **Add Shortcut**, then come back to Relay."])
            Text("Added it before? Delete **every** Relay Messages shortcut in Shortcuts first (numbered ones too), then tap Add Shortcut **once**. Otherwise Shortcuts names the new one Relay Messages 1 and Relay can't find it.")
                .font(.subheadline).foregroundStyle(.secondary)

        case .allow:
            Header(number: 2, title: "Allow reading and sending",
                   text: "Relay opens Shortcuts once to import your messages and send you one test text, then comes back by itself.")
            VStack(alignment: .leading, spacing: 6) {
                TextField("Your phone number", text: $myNumber)
                    .textContentType(.telephoneNumber)
                    .keyboardType(.phonePad)
                    .textFieldStyle(.roundedBorder)
                Text(numberIsValid || myNumber.isEmpty
                     ? "Needed: Relay texts this number once, so Shortcuts asks for sending now and never interrupts you later."
                     : "Enter your full number, with area code.")
                    .font(.caption).foregroundStyle(numberIsValid || myNumber.isEmpty ? .secondary : Color.orange)
            }
            VStack(alignment: .leading, spacing: 6) {
                Text("Import chats from").font(.subheadline.weight(.semibold))
                Picker("Import chats from", selection: Binding(get: { model.importRange }, set: { model.setImportRange($0) })) {
                    ForEach(ShortcutBridge.ImportRange.allCases, id: \.self) { Text($0.shortLabel).tag($0) }
                }
                .pickerStyle(.segmented)
                Text(model.importRange == .week || model.importRange == .month
                     ? "10 messages from each chat, kept on this iPhone."
                     : "Your newest chats come in now; older ones fill in as Relay syncs. 10 messages from each chat, kept on this iPhone.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Shortcuts asks up to three times: to send a text, to share Relay's dates with Messages, and to share your messages with Relay. Tap **Always Allow** each time; it asks only this once.")
            PromptPreview()
            if model.syncCallback != .success, !model.firstRunStages().isEmpty {
                FirstRunProgress(stages: model.firstRunStages(), saved: model.firstRunSaved) { model.openShortcutsApp() }
            }
            switch model.syncCallback {
            case .success:
                Result(ok: true, text: "Imported \(model.stats.messages) messages from \(model.stats.conversations) chats.")
                if let problem = model.shortcutProblem { CopiesWarning(text: problem) }
                switch model.setupTest?.status {
                case .sent?: Result(ok: true, text: "Sent you a test text.")
                case .failed?: Result(ok: false, text: "The test text wasn't sent: \(model.setupTest?.error ?? "unknown error").")
                default: EmptyView()
                }
            case .failed(let message):
                Result(ok: false, text: message)
                if message.localizedCaseInsensitiveContains("out of date") {
                    Button("Add it again") { step = .add }
                } else if message.localizedCaseInsensitiveContains("find") || message.localizedCaseInsensitiveContains("not found") {
                    // Usually a numbered copy: adding it while an old one exists makes
                    // "Relay Messages 1". Adding it again only makes "Relay Messages 2".
                    if let problem = model.shortcutProblem { CopiesWarning(text: problem) }
                    Text("Relay runs the shortcut named exactly **Relay Messages**. If one already existed, Shortcuts named the new one **Relay Messages 1**, 2, and so on.")
                        .font(.subheadline)
                    Instruction(items: ["Open **Shortcuts** and delete **every** Relay Messages shortcut, numbered ones too.",
                                        "Come back and tap **Add it again**, once."])
                    HStack {
                        Button("Open Shortcuts") { model.openShortcutsApp() }.buttonStyle(.bordered)
                        Button("Add it again") { step = .add }.buttonStyle(.bordered)
                    }
                } else if message.localizedCaseInsensitiveContains("in Settings") {
                    Instruction(items: ["Open **Settings → Apps → Shortcuts → Advanced**.",
                                        "Turn on **Allow Sharing Large Amounts of Data**.",
                                        "Come back and tap **Start** again."])
                } else {
                    Recovery()
                }
            case .cancelled:
                Result(ok: false, text: "The import was stopped before it finished.")
                Recovery()
            case .none:
                EmptyView()
            }

        case .automate:
            Header(number: 3, title: "Let it run on its own",
                   text: "Two automations keep Relay up to date and send the texts Relay writes, without opening Shortcuts.")
            if let problem = model.shortcutProblem { CopiesWarning(text: problem) }
            Instruction(items: ["Tap **Open Shortcut** below. It opens **Relay Messages** in Shortcuts.",
                                "At the top are its two automations. For each, turn **Enabled** on and **Notify** off (or you'll see a banner every time it runs). If you see **Confirm Before Run**, turn it off.",
                                "Don't add filters. If one says **Configure \"Title\" to enable this automation**, tap **⊖** next to the filter to remove it."])
            Example()
            Instruction(items: ["Come back and tap **Test**, then \(Self.leave). Take your time: the test starts when you leave.",
                                "Wait for Relay's notification that says the test is done (about 10 seconds), then come back."],
                        start: 4)
            Text("How the test works: a few seconds after you leave, Relay posts a notification, the same way it hands over a real text. That should run the automation, and when it has, a second notification says the test passed. iOS runs the automation only while Relay isn't on screen, which is why you leave. Not for Messages: opening Messages runs the shortcut too, so the test couldn't tell. Allow notifications when asked.")
                .font(.subheadline).foregroundStyle(.secondary)
            switch model.backgroundTest {
            case .passed: Result(ok: true, text: "The automation ran. Sending works.")
            case .armed: Pending(text: "Now \(Self.leave). The test starts when you leave.")
            case .waiting: Pending(text: "Testing. Come back when Relay's notification says the test is done.")
            case .tooEarly: Result(ok: false, text: "The automation hadn't run yet. Tap Test, leave Relay, and come back when Relay's notification says the test is done.")
            case .failed:
                Result(ok: false, text: "The notification automation didn't run.")
                Instruction(items: ["Tap **Open Shortcut**. Look at the first automation, **When I receive a notification**.",
                                    "If it says **Configure… to enable this automation**, tap **⊖** next to the filter.",
                                    "Check **Enabled** is on, and **Confirm Before Run** is off if you see it. Compare with the picture above.",
                                    "Come back, tap **Test** and leave Relay again."])
            case .notificationsOff:
                Result(ok: false, text: "Notifications are off for Relay, so it can't hand texts to the shortcut.")
                Button("Open Settings") { model.openNotificationSettings() }
            case .idle: EmptyView()
            }

        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green).padding(.top, 40)
            Text("You're set").font(.largeTitle.bold())
            Text("Try: \"tell mom I'm running 10 minutes late\".").font(.title3)
            Text("Relay writes each text in the voice that fits the chat, casual or professional, and sends it.")
                .foregroundStyle(.secondary)
        }
    }

    @ViewBuilder var footer: some View {
        switch step {
        case .welcome:
            Primary("Set up") { step = .add }
        case .add:
            if let file = model.shortcutFile {
                ShareLink(item: file) {
                    Label("Add Shortcut", systemImage: "plus.square.on.square").frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent).controlSize(.large)
                .simultaneousGesture(TapGesture().onEnded { leftToAdd = true })
            }
            Button("I've added it") { step = .allow }.padding(.top, 8)
        case .allow:
            if model.syncCallback == .success || model.firstRunSaved {
                Primary("Continue") { step = .automate }
            } else {
                Primary(importing ? "Waiting for Shortcuts…" : "Start") {
                    UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                    importing = true
                    model.startFirstRun(handle: myNumber)
                }
                .disabled(importing || !numberIsValid)
            }
        case .automate:
            HStack {
                Button("Open Shortcut") { model.openRelayShortcut() }
                    .buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
                Button(model.backgroundTest.testLabel) { model.startBackgroundTest() }
                .buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity)
                .disabled(model.backgroundTest.isRunning)
            }
            Button(model.backgroundTest == .passed || model.automationVerifiedAt != nil ? "Continue" : "Skip for now") { step = .done }.padding(.top, 8)
        case .done:
            Primary("Start") { model.onboarded = true }
        }
    }
}

// MARK: Pieces

/// The first run, live: what has happened and what's still going on, so "Waiting for
/// Shortcuts…" is never the only thing on screen.
private struct FirstRunProgress: View {
    let stages: [(String, AppModel.Stage)]
    let saved: Bool
    let openShortcuts: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(stages.enumerated()), id: \.offset) { _, s in
                HStack(spacing: 10) {
                    switch s.1 {
                    case .done: Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    case .active: ProgressView().controlSize(.small)
                    case .failed: Image(systemName: "xmark.circle.fill").foregroundStyle(.red)
                    case .waiting: Image(systemName: "circle").foregroundStyle(.secondary)
                    }
                    Text(s.0).foregroundStyle(s.1 == .waiting ? .secondary : .primary)
                }
            }
            if !saved {
                Text("Shortcuts is still working, or waiting for you to tap **Always Allow**. Relay comes back by itself when it's done.")
                    .font(.subheadline).foregroundStyle(.secondary)
                Button("Back to Shortcuts", action: openShortcuts).buttonStyle(.bordered)
            }
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.gray.opacity(0.12), in: RoundedRectangle(cornerRadius: 12))
    }
}

private struct Primary: View {
    let title: String
    let action: () -> Void
    init(_ title: String, action: @escaping () -> Void) { self.title = title; self.action = action }
    var body: some View {
        Button(action: action) { Text(title).frame(maxWidth: .infinity) }
            .buttonStyle(.borderedProminent).controlSize(.large)
    }
}

private struct Header: View {
    let number: Int
    let title: String
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Step \(number) of 4").font(.subheadline.weight(.semibold)).foregroundStyle(.blue)
            Text(title).font(.title.bold())
            Text(text).font(.title3).foregroundStyle(.secondary)
        }
    }
}

private struct Point: View {
    let icon: String
    let title: String
    let text: String
    var body: some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: icon).font(.title2).foregroundStyle(.blue).frame(width: 32)
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.headline)
                Text(text).font(.subheadline).foregroundStyle(.secondary)
            }
        }
    }
}

private struct Instruction: View {
    let items: [LocalizedStringKey]
    var start = 1
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(i + start)").font(.subheadline.bold()).frame(width: 22, height: 22)
                        .background(.blue.opacity(0.15), in: .circle)
                    Text(item)
                }
            }
        }
    }
}

/// What the Shortcuts permission prompt looks like, so it isn't a surprise.
private struct PromptPreview: View {
    var body: some View {
        VStack(spacing: 0) {
            Text("Allow \"Relay Messages\" to share messages with \"Relay\"?")
                .font(.subheadline.weight(.semibold)).multilineTextAlignment(.center).padding(14)
            Divider()
            ForEach(["Don't Allow", "Allow Once", "Always Allow"], id: \.self) { title in
                Text(title)
                    .font(.subheadline.weight(title == "Always Allow" ? .bold : .regular))
                    .foregroundStyle(title == "Always Allow" ? .white : .blue)
                    .frame(maxWidth: .infinity).padding(10)
                    .background(title == "Always Allow" ? Color.blue : .clear)
                Divider()
            }
        }
        .background(.thinMaterial, in: .rect(cornerRadius: 14))
        .clipShape(.rect(cornerRadius: 14))
        .overlay(alignment: .topTrailing) {
            Text("Example").font(.caption2.bold()).padding(4).background(.yellow, in: .capsule).offset(x: 6, y: -8)
        }
        .padding(.horizontal, 24)
    }
}

/// What the automations look like when they're set up, from Shortcuts on iOS 27.
private struct Example: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Image("AutomationsExample").resizable().scaledToFit()
                .clipShape(.rect(cornerRadius: 14))
                .overlay(RoundedRectangle(cornerRadius: 14).stroke(.quaternary))
                .frame(maxWidth: 340)
                .accessibilityLabel("Both automations with Enabled on and Notify off")
            Text("Set up, they look like this: both Enabled, Notify off, no filters.")
                .font(.footnote).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
    }
}

/// A step under way: what the user should do while it runs.
private struct Pending: View {
    let text: String
    var body: some View {
        Label { Text(text) } icon: { ProgressView().controlSize(.small) }
            .foregroundStyle(.blue)
            .font(.headline)
    }
}

private struct Result: View {
    let ok: Bool
    let text: String
    var body: some View {
        Label(text, systemImage: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
            .foregroundStyle(ok ? .green : .orange)
            .font(.headline)
    }
}

/// More than one Relay Messages shortcut, or a numbered one: each copy runs its own
/// automations, and Relay opens the shortcut by its exact name.
private struct CopiesWarning: View {
    @EnvironmentObject var model: AppModel
    let text: String
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label(text, systemImage: "doc.on.doc").font(.subheadline.weight(.semibold)).foregroundStyle(.orange)
            Button("Open Shortcuts") { model.openShortcutsApp() }.buttonStyle(.bordered)
        }
        .padding()
        .background(.orange.opacity(0.08), in: .rect(cornerRadius: 12))
    }
}

/// If "Don't Allow" was tapped: Shortcuts remembers it, so it has to be undone there.
private struct Recovery: View {
    @EnvironmentObject var model: AppModel
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("If you tapped Don't Allow:").font(.subheadline.bold())
            Instruction(items: ["Open **Shortcuts** and press and hold **Relay Messages**.",
                                "Tap **Details**, then **Privacy**.",
                                "Allow **Messages** and **Relay**, or tap **Reset Privacy**.",
                                "Come back and tap **Start** again."])
            Button("Open Shortcuts") { model.openShortcutsApp() }.buttonStyle(.bordered)
        }
        .padding()
        .background(.orange.opacity(0.08), in: .rect(cornerRadius: 12))
    }
}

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
    @State private var test = TestState.idle
    @State private var myNumber = ""
    @StateObject private var voice = VoicePicks()

    enum Step: Int, CaseIterable { case welcome, add, allow, automate, voice, done }
    enum TestState { case idle, running, passed, failed, notificationsOff }

    var body: some View {
        VStack(spacing: 0) {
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
        .onChange(of: model.backgroundTest) { _, result in if result == .passed { test = .passed } }
        .onAppear {
            if myNumber.isEmpty { myNumber = model.ownerHandle }
            // Setup left half done (Relay closed or updated): pick up where it stopped.
            if step == .welcome, model.lastImportAt != nil, model.shortcutUpToDate { step = .automate }
        }
    }

    var isWaiting: Bool { if case .waiting = model.backgroundTest { true } else { false } }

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
            Text("Shortcuts will ask to share your messages with Relay and to send a text. Tap **Always Allow** each time; it asks only this once.")
            PromptPreview()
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
                   text: "Two automations keep Relay up to date and send the texts you approve, without opening Shortcuts.")
            if let problem = model.shortcutProblem { CopiesWarning(text: problem) }
            Instruction(items: ["Tap **Open Shortcut** below. It opens **Relay Messages** in Shortcuts.",
                                "At the top are its two automations. For each, turn **Enabled** on and **Confirm Before Run** off.",
                                "Turn **Notify** off too, or you'll see a banner every time it runs.",
                                "Don't add filters. If one says **Configure \"Title\" to enable this automation**, tap **⊖** next to the filter to remove it.",
                                "Come back and tap **Test**."])
            Text("The test sends Relay a notification, the same way a real text is handed over. Allow notifications when asked; they only ever say \"Sending your text…\".")
                .font(.subheadline).foregroundStyle(.secondary)
            switch test {
            case .passed: Result(ok: true, text: "The automation ran. Sending works.")
            case .failed:
                Result(ok: false, text: "The notification automation didn't run.")
                Instruction(items: ["Tap **Open Shortcut**. Look at the first automation, **When I receive a notification**.",
                                    "If it says **Configure… to enable this automation**, tap **⊖** next to the filter.",
                                    "Check **Enabled** is on and **Confirm Before Run** is off.",
                                    "Come back and tap **Test** again."])
                VStack(alignment: .leading, spacing: 8) {
                    Text("Or test it with Relay in the background").font(.subheadline.bold())
                    Text("Tap below, then lock your phone right away. Unlock and come back to Relay after about 10 seconds.")
                        .font(.subheadline).foregroundStyle(.secondary)
                    Button(isWaiting ? "Lock your phone now…" : "Test in the background") { model.startBackgroundTest() }
                        .buttonStyle(.bordered).disabled(isWaiting)
                    switch model.backgroundTest {
                    case .passed: Result(ok: true, text: "It ran with Relay in the background.")
                    case .failed: Result(ok: false, text: "It didn't run in the background either.")
                    case .tooEarly: Result(ok: false, text: "You came back too soon. Try again and wait about 10 seconds.")
                    case .idle, .waiting: EmptyView()
                    }
                }
                .padding().background(.gray.opacity(0.1), in: .rect(cornerRadius: 12))
            case .notificationsOff:
                Result(ok: false, text: "Notifications are off for Relay, so it can't hand texts to the shortcut.")
                Button("Open Settings") { model.openNotificationSettings() }
            case .idle, .running: EmptyView()
            }

        case .voice:
            Header(number: 4, title: "Teach Relay your voice",
                   text: "Relay picked a chat where you text casually and one where you're professional. Change either if it guessed wrong.")
            VoiceStepView(picks: voice)

        case .done:
            Image(systemName: "checkmark.circle.fill").font(.system(size: 56)).foregroundStyle(.green).padding(.top, 40)
            Text("You're set").font(.largeTitle.bold())
            Text("Try: \"tell mom I'm running 10 minutes late\".").font(.title3)
            Text("Casual texts Relay is sure about are sent right away. Professional ones, and anything long, are shown to you first.")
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
            if model.syncCallback == .success {
                Primary("Continue") { step = .automate }
            } else {
                Primary(importing ? "Waiting for Shortcuts…" : "Start") {
                    importing = true
                    model.startFirstRun(handle: myNumber)
                }
                .disabled(importing || !numberIsValid)
            }
        case .automate:
            HStack {
                Button("Open Shortcut") { model.openRelayShortcut() }
                    .buttonStyle(.bordered).controlSize(.large).frame(maxWidth: .infinity)
                Button(test == .running ? "Testing…" : "Test") {
                    test = .running
                    Task {
                        let passed = await model.testAutomation()
                        test = passed ? .passed : (model.notifications == .authorized ? .failed : .notificationsOff)
                    }
                }
                .buttonStyle(.borderedProminent).controlSize(.large).frame(maxWidth: .infinity)
                .disabled(test == .running)
            }
            Button(test == .passed ? "Continue" : "Skip for now") { step = .voice }.padding(.top, 8)
        case .voice:
            Primary("Continue") { voice.save(model); step = .done }
        case .done:
            Primary("Start") { model.onboarded = true }
        }
    }
}

// MARK: Pieces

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
    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(items.enumerated()), id: \.offset) { i, item in
                HStack(alignment: .top, spacing: 10) {
                    Text("\(i + 1)").font(.subheadline.bold()).frame(width: 22, height: 22)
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

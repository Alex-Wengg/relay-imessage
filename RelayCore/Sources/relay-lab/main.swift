import AppKit
import RelayCore
import RelayMock
import SwiftUI

// relay-lab: a Mac app for trying requests on the mock chats, with the exact prompt each
// request sent.
//
//   swift run relay-lab
//
// The OpenRouter key comes from OPENROUTER_API_KEY or ~/.config/relay-openrouter-key.
// `--snapshot out.png [--important] [--pick "Chat name"] [--reply "reply"] [--try "what to say"]... [--again] [--reply-all]`
// renders the window to a PNG without showing it.

struct RelayLabApp: App {
    @StateObject private var lab = Lab()

    init() {
        // Run from Terminal, it's not a bundled app: give it a Dock icon and the keyboard.
        NSApplication.shared.setActivationPolicy(.regular)
        DispatchQueue.main.async { NSApp.activate() }
    }

    var body: some Scene {
        Window("Relay Lab", id: "lab") {
            LabView()
                .environmentObject(lab)
                .frame(minWidth: 1100, minHeight: 680)
                .task { await lab.reset() }
        }
    }
}

@MainActor
func snapshot(to path: String, again: Bool, important: Bool) async {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let lab = Lab()
    await lab.reset()
    if important { lab.sort = .important }
    // --pick "Chat name" selects it; then --reply runs a reply and each --try a new text, to it.
    if let name = value(after: "--pick"), let c = lab.chats.first(where: { $0.name == name }) { lab.select(c.id) }
    if let reply = value(after: "--reply") {
        lab.mode = .reply
        lab.replyRequest = reply
        await lab.runReply()
    }
    for (i, arg) in args.enumerated() where arg == "--try" && i + 1 < args.count {
        lab.mode = .start
        lab.request = args[i + 1]
        await lab.runStart()
        if again, let t = lab.tries.first { await lab.again(t) }
    }
    if args.contains("--reply-all") {
        await lab.replyAll()
        for t in lab.tries.reversed() {
            let to = lab.chats.first { $0.id == t.to }?.name ?? "?"
            print("\(to) → \(t.result.outcome): \((t.result.message ?? t.result.text).replacingOccurrences(of: "\n", with: " / "))")
        }
    }
    if args.contains("--prompt"), let t = lab.tries.first { print(t.prompt) }
    if args.contains("--usage"), let r = lab.tries.first?.result {
        print("tokens in \(r.usage.prompt) out \(r.usage.completion) · calls \(r.modelCalls) · resolve \(Int(r.timings.resolveMs)) ms · model \(r.timings.modelMs.map { Int($0) }) ms · send \(Int(r.timings.sendMs ?? 0)) ms · total \(Int(r.timings.totalMs)) ms · \(r.message ?? r.text)")
    }
    if let error = lab.error { FileHandle.standardError.write(Data("lab error: \(error)\n".utf8)) }
    let size = NSSize(width: 1320, height: 820)
    let host = NSHostingView(rootView: LabView().environmentObject(lab).frame(width: size.width, height: size.height)
        .background(Color(nsColor: .windowBackgroundColor)))
    host.appearance = NSAppearance(named: .aqua)
    host.frame = NSRect(origin: .zero, size: size)
    // Never ordered front: drawn offscreen, nothing appears on the screen.
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    try? await Task.sleep(for: .milliseconds(400))
    host.layoutSubtreeIfNeeded()
    guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { exit(1) }
    host.cacheDisplay(in: host.bounds, to: rep)
    try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
}

let args = CommandLine.arguments
func value(after flag: String) -> String? { args.firstIndex(of: flag).flatMap { $0 + 1 < args.count ? args[$0 + 1] : nil } }

// `--picks store.sqlite`: step 4's voice picks on a copy of a phone's store, and the
// habit card for each, every chat's card and all your texts' card. Names and habits, no texts.
if let path = value(after: "--picks") {
    do {
        let store = try MessageStore(path: path)
        let (casual, pro) = Register.guess(store: store, knows: MockChats.knows)
        for (label, c) in [("casual", casual), ("professional", pro)] {
            guard let c else { print("\(label): none"); continue }
            let mine = try store.messages(conversationID: c.id, limit: 10).filter(\.isFromMe).map(\.text)
            print("\(label): \(c.name) · \(mine.count) of your texts · \(Register.card(mine).joined(separator: ", "))")
        }
        // Every chat's card, and all of your texts together, to compare with the picks.
        for c in try store.conversations(limit: 1000) {
            let mine = try store.messages(conversationID: c.id, limit: 10).filter(\.isFromMe).map(\.text)
            if mine.count >= 3 { print("  \(c.name) · \(mine.count) · \(Register.card(mine).joined(separator: ", "))") }
        }
        let all = try store.myMessages(limit: 1000).map(\.text)
        print("all \(all.count) of your texts · \(Register.card(all).joined(separator: ", "))")
    } catch { print("error: \(error)") }
    exit(0)
}

if let out = value(after: "--snapshot") {
    // AppKit's own run loop, so the main actor's work runs on the main thread.
    DispatchQueue.main.async {
        Task { @MainActor in
            await snapshot(to: out, again: args.contains("--again"), important: args.contains("--important"))
            exit(0)
        }
    }
    NSApplication.shared.run()
} else {
    RelayLabApp.main()
}

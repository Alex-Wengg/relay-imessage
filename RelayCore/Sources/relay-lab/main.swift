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
// `--snapshot out.png [--important] [--pick "Chat name"] [--reply "reply"] [--try "request"]... [--again] [--reply-all]
//  [--tests [--identify matcher|candidates|search]]`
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
    if let m = value(after: "--identify").flatMap(AgentConfig.Identify.init(rawValue:)) { lab.identify = m }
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
    if args.contains("--tests") {
        lab.mode = .start
        await lab.runAllCases()
        for t in lab.tries.reversed() {
            print("\(t.verdict ?? "?") · \(t.request) → \(t.result.conversation?.name ?? t.result.outcome.rawValue)")
        }
    }
    if args.contains("--reply-all") {
        await lab.replyAll()
        for t in lab.tries.reversed() {
            let to = lab.chats.first { $0.id == t.to }?.name ?? "?"
            print("\(to) → \(t.result.outcome): \((t.result.message ?? t.result.text).replacingOccurrences(of: "\n", with: " / "))")
        }
    }
    if args.contains("--prompt"), let t = lab.tries.first { print(t.prompt) }
    if args.contains("--waiting") {
        print("waiting: " + lab.waiting.map(\.name).joined(separator: ", "))
        for c in lab.chats.prefix(4) { print("all: \(c.name) · \(c.lastMessageAt.map { RelativeTime.describe($0, now: Date()) } ?? "-") · \(c.lastMessagePreview ?? "")") }
    }
    if args.contains("--usage"), let r = lab.tries.first?.result {
        print("tokens in \(r.usage.prompt) out \(r.usage.completion) · calls \(r.modelCalls) · resolve \(Int(r.timings.resolveMs)) ms · model \(r.timings.modelMs.map { Int($0) }) ms · send \(Int(r.timings.sendMs ?? 0)) ms · total \(Int(r.timings.totalMs)) ms · \(r.outcome) → \(r.conversation?.name ?? "-") · \(r.message ?? r.text)")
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

// `--identify-eval [repeats] [out.tsv]`: the three ways of picking the chat, compared.
// `--search-eval [repeats] [out.tsv]`: the requests only the messages' words can place, in
// the app's default mode.
if let i = args.firstIndex(where: { $0 == "--identify-eval" || $0 == "--search-eval" }) {
    let repeats = args.dropFirst(i + 1).first.flatMap { Int($0) } ?? 3
    let out = args.dropFirst(i + 2).first.flatMap { $0.hasSuffix(".tsv") ? $0 : nil }
    let search = args[i] == "--search-eval"
    DispatchQueue.main.async {
        Task { @MainActor in
            if search { await identifyEval(cases: searchCases, modes: [AgentConfig().identify], repeats: repeats, out: out) }
            else { await identifyEval(repeats: repeats, out: out) }
            exit(0)
        }
    }
    dispatchMain()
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

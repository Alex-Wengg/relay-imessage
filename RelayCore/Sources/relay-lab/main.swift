import AppKit
import SwiftUI

// relay-lab: a Mac app for trying requests on the mock chats and running the reference
// evals, with the exact prompt each request sent.
//
//   swift run relay-lab
//
// The OpenRouter key comes from OPENROUTER_API_KEY or ~/.config/relay-openrouter-key.
// `--snapshot out.png [--important] [--try "request"]... [--again] [--reply "Chat name: their text"] [--eval core|phone]`
// renders the window to a PNG
// without showing it.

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
func snapshot(to path: String, again: Bool, important: Bool, eval: String?) async {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let lab = Lab()
    await lab.reset()
    if important { lab.sort = .important }
    // Each --try runs in order, as a new text.
    for (i, arg) in args.enumerated() where arg == "--try" && i + 1 < args.count {
        lab.mode = .start
        lab.request = args[i + 1]
        await lab.runStart()
        if again, let t = lab.tries.first { await lab.again(t) }
    }
    if let reply = value(after: "--reply"), let colon = reply.firstIndex(of: ":") {
        let name = String(reply[..<colon]).trimmingCharacters(in: .whitespaces)
        lab.arriveFrom = lab.chats.first { $0.name == name }?.id
        lab.mode = .reply
        lab.arriveText = String(reply[reply.index(after: colon)...])
        lab.textArrives()
        await lab.runReply()
    }
    if eval == "core" { await lab.runCore() }
    if eval == "phone" { await lab.runPhone() }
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

if let out = value(after: "--snapshot") {
    // AppKit's own run loop, so the main actor's work runs on the main thread.
    DispatchQueue.main.async {
        Task { @MainActor in
            await snapshot(to: out, again: args.contains("--again"), important: args.contains("--important"), eval: value(after: "--eval"))
            exit(0)
        }
    }
    NSApplication.shared.run()
} else {
    RelayLabApp.main()
}

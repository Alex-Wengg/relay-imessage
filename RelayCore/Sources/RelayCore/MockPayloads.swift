import Foundation

/// Renders Fixtures/mock_payloads.json into the exact text the Relay Messages Shortcut
/// hands Relay (one JSON object per line, members as text, dates as seconds), so a
/// mock sync goes through the same parsing and import as a real one.
public enum MockPayloads {
    public struct File {
        public let ownerName: String
        public let ownerNumber: String
        public let firstImport: [[String: Any]]
        /// Each runs `atMinutes` after the first import.
        public let laterSyncs: [(label: String, atMinutes: Double, messages: [[String: Any]])]
        /// New texts arriving one by one, each `delay_s` seconds after the start.
        public var scenario: (label: String, messages: [[String: Any]]) = ("", [])
    }

    public static func load(_ data: Data) throws -> File {
        guard let o = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let owner = o["owner"] as? [String: String],
              let first = o["first_import"] as? [[String: Any]],
              let later = o["later_syncs"] as? [[String: Any]] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        var file = File(ownerName: owner["name"] ?? "", ownerNumber: owner["number"] ?? "", firstImport: first,
                        laterSyncs: later.map { ($0["label"] as? String ?? "", ($0["at_minutes"] as? NSNumber)?.doubleValue ?? 0,
                                                 $0["messages"] as? [[String: Any]] ?? []) })
        if let s = o["scenario"] as? [String: Any] {
            file.scenario = (s["label"] as? String ?? "", s["messages"] as? [[String: Any]] ?? [])
        }
        return file
    }

    /// The payload text for these messages, dated relative to `now`. `mapHandle`
    /// rewrites every number and email (e.g. to the user's own, for sample chats).
    public static func render(_ messages: [[String: Any]], now: Date = Date(), mapHandle: (String) -> String = { $0 }) -> String {
        messages.map { m -> String in
            var obj: [String: String] = [:]
            for k in ["text", "from", "chatId", "chatName"] { obj[k] = m[k] as? String ?? "" }
            let ago = (m["minutes_ago"] as? NSNumber)?.doubleValue ?? 0
            obj["date"] = String(format: "%.3f", now.addingTimeInterval(-ago * 60).timeIntervalSince1970)
            if let people = m["members"] as? [[String: String]] {
                obj["members"] = people.map { p -> String in
                    var q = p
                    for k in ["phones", "emails"] {
                        q[k] = (p[k] ?? "").split(separator: "\n").map { mapHandle(String($0)) }.joined(separator: "\n")
                    }
                    return line(q)
                }.joined(separator: "\n")
            } else {
                obj["members"] = ""
            }
            return line(obj)
        }.joined(separator: "\n")
    }

    static func line(_ obj: [String: String]) -> String {
        String(decoding: (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data(), as: UTF8.self)
    }
}

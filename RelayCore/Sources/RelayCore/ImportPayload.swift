import Foundation

/// Parses what the Shortcut hands the app: one JSON object per message (a Shortcuts
/// Dictionary turns into JSON text when passed to a text parameter), or one JSON array.
/// Key names are matched loosely, because Shortcuts users (and iOS versions) differ.
public enum ImportPayload {
    public struct Parsed {
        public var messages: [IncomingMessage] = []
        public var rejected: [String] = []
    }

    /// `ownerNames` are the names and handles that mean "me" when no explicit flag is sent.
    public static func parse(_ items: [String], ownerNames: Set<String> = []) -> Parsed {
        var out = Parsed()
        for item in items {
            guard let data = item.data(using: .utf8),
                  let json = try? JSONSerialization.jsonObject(with: data, options: [.fragmentsAllowed]) else {
                out.rejected.append(item)
                continue
            }
            let objects: [[String: Any]]
            if let arr = json as? [[String: Any]] {
                objects = arr
            } else if let obj = json as? [String: Any] {
                objects = [obj]
            } else {
                out.rejected.append(item)
                continue
            }
            for obj in objects {
                if let msg = message(from: obj, ownerNames: ownerNames) {
                    out.messages.append(msg)
                } else {
                    out.rejected.append(String(describing: obj))
                }
            }
        }
        return out
    }

    static func message(from raw: [String: Any], ownerNames: Set<String>) -> IncomingMessage? {
        let obj = Dictionary(raw.map { (normalize($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
        func str(_ keys: String...) -> String? {
            for k in keys {
                if let v = obj[k] {
                    if let s = v as? String, let t = s.nonEmpty { return t }
                    if let n = v as? NSNumber { return n.stringValue }
                }
            }
            return nil
        }
        guard let guid = str("id", "guid", "messageguid", "messageid") else { return nil }
        let text = str("text", "body", "content", "message") ?? ""
        guard let dateString = str("date", "sentat", "time", "timestamp"), let date = parseDate(dateString) else { return nil }

        let senderName = str("from", "author", "sender", "sendername", "authorname")
        let senderHandle = str("fromhandle", "senderhandle", "authorhandle", "handle")
        let participants = parseParticipants(obj["participants"] ?? obj["recipients"] ?? obj["members"])
        let convName = str("chatname", "conversationname", "displayname", "chat", "conversation")
        var convID = str("chatid", "conversationid", "conversationguid", "chatguid", "chatidentifier")
        if convID == nil { convID = convName.map { "name:\($0)" } ?? senderHandle.map { "handle:\($0)" } }
        guard let conversationID = convID else { return nil }

        let isFromMe: Bool
        if let flag = bool(obj["isfromme"] ?? obj["fromme"] ?? obj["outgoing"] ?? obj["sent"]) {
            isFromMe = flag
        } else {
            let who = [senderName, senderHandle].compactMap { $0?.lowercased() }
            let owners = Set(ownerNames.map { $0.lowercased() } + ["me"])
            isFromMe = who.isEmpty || who.contains(where: owners.contains)
        }
        var isGroup = bool(obj["isgroup"] ?? obj["group"])
        if isGroup == nil, !participants.isEmpty { isGroup = participants.count > 1 }

        return IncomingMessage(guid: guid, conversationID: conversationID, conversationName: convName,
                               isGroup: isGroup, participants: participants,
                               senderName: isFromMe ? nil : senderName, senderHandle: isFromMe ? nil : senderHandle,
                               isFromMe: isFromMe, text: text, date: date, service: str("service"))
    }

    static func normalize(_ key: String) -> String {
        key.lowercased().filter { $0.isLetter || $0.isNumber }
    }

    static func bool(_ v: Any?) -> Bool? {
        switch v {
        case let b as Bool: return b
        case let n as NSNumber: return n.boolValue
        case let s as String:
            switch s.lowercased().trimmingCharacters(in: .whitespaces) {
            case "yes", "true", "1": return true
            case "no", "false", "0": return false
            default: return nil
            }
        default: return nil
        }
    }

    static func parseParticipants(_ v: Any?) -> [Participant] {
        if let arr = v as? [Any] {
            return arr.compactMap { item in
                if let s = item as? String, let t = s.nonEmpty { return Participant(name: t, handle: nil) }
                if let d = item as? [String: Any] {
                    let n = Dictionary(d.map { (normalize($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
                    return Participant(name: (n["name"] as? String)?.nonEmpty, handle: (n["handle"] as? String)?.nonEmpty)
                }
                return nil
            }
        }
        if let s = v as? String {
            return s.split(whereSeparator: { $0 == "\n" || $0 == "," }).compactMap {
                String($0).nonEmpty.map { Participant(name: $0, handle: nil) }
            }
        }
        return []
    }

    public static func parseDate(_ s: String) -> Date? {
        if let n = Double(s) {
            // Unix seconds, milliseconds, or Apple reference-date seconds.
            if n > 1e12 { return Date(timeIntervalSince1970: n / 1000) }
            if n > 1e9 { return Date(timeIntervalSince1970: n) }
            return Date(timeIntervalSinceReferenceDate: n)
        }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = iso.date(from: s) { return d }
        iso.formatOptions = [.withInternetDateTime]
        if let d = iso.date(from: s) { return d }
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        for format in ["yyyy-MM-dd HH:mm:ss Z", "yyyy-MM-dd'T'HH:mm:ssZ", "yyyy-MM-dd HH:mm:ss",
                       "MMM d, yyyy 'at' h:mm:ss a", "MMM d, yyyy 'at' h:mm a", "MMM d, yyyy, h:mm a",
                       "MMMM d, yyyy 'at' h:mm:ss a zzz", "M/d/yy, h:mm a", "M/d/yyyy, h:mm a"] {
            f.dateFormat = format
            if let d = f.date(from: s.replacingOccurrences(of: "\u{202F}", with: " ")) { return d }
        }
        return nil
    }
}

import CryptoKit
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
                // The shortcut sends every message in one text, one object per line.
                let many = jsonObjects(in: item)
                if many.isEmpty { out.rejected.append(item) }
                for obj in many {
                    if let msg = message(from: obj, ownerNames: ownerNames) { out.messages.append(msg) }
                    else { out.rejected.append(String(describing: obj)) }
                }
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
        let text = str("text", "body", "content", "message") ?? ""
        guard let dateString = str("date", "sentat", "time", "timestamp"), let date = parseDate(dateString) else { return nil }

        let senderName = str("from", "author", "sender", "sendername", "authorname")
        let senderHandle = str("fromhandle", "senderhandle", "authorhandle", "handle")
        var participants = parseMembers(obj["members"])
        if participants.isEmpty { participants = parseParticipants(obj["participants"] ?? obj["recipients"]) }
        let convName = str("chatname", "conversationname", "displayname", "chat", "conversation")
        var convID = str("chatid", "conversationid", "conversationguid", "chatguid", "chatidentifier")
        if convID == nil { convID = convName.map { "name:\($0)" } ?? senderHandle.map { "handle:\($0)" } }
        guard let conversationID = convID else { return nil }
        // Shortcuts doesn't expose a message's ID, so one is derived from what can't change.
        let guid = str("id", "guid", "messageguid", "messageid")
            ?? derivedID(conversationID: conversationID, date: date, sender: senderName ?? "", text: text)

        var isFromMe: Bool
        if let flag = bool(obj["isfromme"] ?? obj["fromme"] ?? obj["outgoing"] ?? obj["sent"]) {
            isFromMe = flag
        } else {
            let who = [senderName, senderHandle].compactMap { $0?.lowercased() }
            let owners = Set(ownerNames.map { $0.lowercased() } + ["me"])
            isFromMe = who.isEmpty || who.contains(where: owners.contains)
            // Shortcuts gives no sender for a number not in Contacts, so "no sender" can be
            // them. In a short-code chat (a bank, a login service) it is: nobody texts those.
            if who.isEmpty, let chat = convName, Conversation.isShortCode(chat) { isFromMe = false }
        }
        var isGroup = bool(obj["isgroup"] ?? obj["group"])
        if isGroup == nil, !participants.isEmpty { isGroup = participants.count > 1 }

        return IncomingMessage(guid: guid, conversationID: conversationID, conversationName: convName,
                               isGroup: isGroup, participants: participants,
                               senderName: isFromMe ? nil : senderName, senderHandle: isFromMe ? nil : senderHandle,
                               isFromMe: isFromMe, text: text, date: date, service: str("service"))
    }

    /// A stable ID for a message: the same message, read again, gives the same ID.
    public static func derivedID(conversationID: String, date: Date, sender: String, text: String) -> String {
        let ms = Int64((date.timeIntervalSince1970 * 1000).rounded())
        let digest = SHA256.hash(data: Data("\(conversationID)\u{1F}\(ms)\u{1F}\(sender)\u{1F}\(text)".utf8))
        return "h:" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// The Shortcut's "members": one dictionary per person (name, phones, emails). It can
    /// arrive as a list, or as text holding the dictionaries one after another.
    static func parseMembers(_ v: Any?) -> [Participant] {
        var dicts: [[String: Any]] = []
        if let arr = v as? [Any] {
            for x in arr {
                if let d = x as? [String: Any] { dicts.append(d) }
                if let s = x as? String { dicts += jsonObjects(in: s) }
            }
        } else if let s = v as? String {
            dicts = jsonObjects(in: s)
        }
        var seen = Set<String>()
        return dicts.compactMap { d in
            let n = Dictionary(d.map { (normalize($0.key), $0.value) }, uniquingKeysWith: { a, _ in a })
            func lines(_ k: String) -> [String] {
                let raw = (n[k] as? [Any])?.compactMap { $0 as? String }.joined(separator: "\n") ?? (n[k] as? String) ?? ""
                return raw.split(whereSeparator: \.isNewline).compactMap { String($0).trimmingCharacters(in: .whitespaces).nonEmpty }
            }
            let name = (n["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty
            let handle = lines("phones").first ?? lines("emails").first
            guard name != nil || handle != nil else { return nil }
            let key = (handle ?? name ?? "").lowercased()
            guard seen.insert(key).inserted else { return nil }
            return Participant(name: name, handle: handle)
        }
    }

    /// Top-level JSON objects in text, however they're separated.
    static func jsonObjects(in s: String) -> [[String: Any]] {
        var out: [[String: Any]] = []
        let chars = Array(s.utf8)
        var depth = 0, start = -1, inString = false, escaped = false
        for (i, c) in chars.enumerated() {
            if inString {
                if escaped { escaped = false } else if c == UInt8(ascii: "\\") { escaped = true } else if c == UInt8(ascii: "\"") { inString = false }
                continue
            }
            if c == UInt8(ascii: "\"") { inString = true }
            else if c == UInt8(ascii: "{") { if depth == 0 { start = i }; depth += 1 }
            else if c == UInt8(ascii: "}"), depth > 0 {
                depth -= 1
                if depth == 0, start >= 0,
                   let obj = try? JSONSerialization.jsonObject(with: Data(chars[start...i])) as? [String: Any] {
                    out.append(obj)
                }
            }
        }
        return out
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

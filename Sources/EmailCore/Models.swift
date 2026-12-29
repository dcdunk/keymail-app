import Foundation

public struct Message: Codable, Identifiable, Hashable {
    public var id: String
    public var threadId: String
    public var account: String
    public var from: String
    public var to: String
    public var cc: String
    public var subject: String
    public var snippet: String
    public var date: Date
    public var labelIds: [String]
    public var messageIdHeader: String
    public var references: String
    public var listUnsubscribe: String
    public var listUnsubscribePost: Bool
    public var html: String?
    public var text: String?
    public var attachments: [AttachmentRef] = []
    public var replyTo: String?        // Reply-To header, if any
    public var authFailed: Bool?       // the sender's domain failed SPF/DKIM/DMARC (from Authentication-Results)
    public var bcc: String?            // Bcc header: only your own drafts and sent mail have one
    public var calendar: String?       // a calendar invite carried inside the email (text/calendar part), if any

    public init(id: String, threadId: String, account: String, from: String, to: String = "", cc: String = "",
                subject: String = "", snippet: String = "", date: Date = Date(), labelIds: [String] = [],
                messageIdHeader: String = "", references: String = "", listUnsubscribe: String = "",
                listUnsubscribePost: Bool = false, html: String? = nil, text: String? = nil, attachments: [AttachmentRef] = []) {
        self.id = id; self.threadId = threadId; self.account = account; self.from = from; self.to = to
        self.cc = cc; self.subject = subject; self.snippet = snippet; self.date = date; self.labelIds = labelIds
        self.messageIdHeader = messageIdHeader; self.references = references; self.listUnsubscribe = listUnsubscribe
        self.listUnsubscribePost = listUnsubscribePost; self.html = html; self.text = text; self.attachments = attachments
    }

    /// Cache key: Gmail ids are only unique within one account.
    public var key: String { account + "|" + id }

    /// Best-effort plain text of the body, for quoting and for the AI prompt.
    public var plainText: String {
        let out: String
        if let text, !text.isEmpty { out = text } else if let html { out = cachedPlainText(html) } else { out = snippet }
        return out.replacingOccurrences(of: "\u{FFFC}", with: "")   // an object placeholder (an "OBJ" box), never real text
    }
}

/// Word search reads the text of every email on each search, and turning HTML into text is the slow part.
/// Keyed by the HTML itself, so edited content can never get stale text. NSCache evicts under memory pressure.
private let plainTextCache: NSCache<NSString, NSString> = {
    let c = NSCache<NSString, NSString>()
    c.totalCostLimit = 64_000_000
    return c
}()
private func cachedPlainText(_ html: String) -> String {
    let key = html as NSString
    if let hit = plainTextCache.object(forKey: key) { return hit as String }
    let text = plainFromHTML(html)
    plainTextCache.setObject(text as NSString, forKey: key, cost: text.utf8.count)
    return text
}

/// Strips tags, scripts and styles; keeps line breaks.
/// Linear-time on hostile input: no backtracking regex, and the input is capped (an email's text is never this long).
public func plainFromHTML(_ html: String) -> String {
        var s = removeBlocks(String(html.prefix(2_000_000)), tags: ["style", "script", "head"])
        s = s.replacingOccurrences(of: "(?i)<br\\s*/?>|</p>|</div>|</tr>", with: "\n", options: .regularExpression)
        s = s.replacingOccurrences(of: "<[^<>]*>", with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression)
        return decodeEntities(s).trimmingCharacters(in: .whitespacesAndNewlines)
}

/// Removes <tag ...>...</tag> blocks. An unclosed block drops the rest of the text.
/// Reads bytes: case-insensitive string searches here were nearly all of the time a search took.
func removeBlocks(_ html: String, tags: [String]) -> String {
    var s = Array(html.utf8)
    /// Where `word` (lowercase) next starts at or after `i`, ignoring case.
    func find(_ word: [UInt8], from i: Int) -> Int? {
        var i = i
        while i + word.count <= s.count {
            if s[i] == word[0], (1..<word.count).allSatisfy({ s[i + $0] == word[$0] || (65...90).contains(s[i + $0]) && s[i + $0] + 32 == word[$0] }) { return i }
            i += 1
        }
        return nil
    }
    for tag in tags {
        let opening = Array("<\(tag)".utf8), closing = Array("</\(tag)".utf8)
        var out: [UInt8] = [], pos = 0
        while let open = find(opening, from: pos) {
            let after = open + opening.count
            // "<head" must not match "<header": the tag name has to end there.
            if after < s.count, ![62, 47, 32, 9, 10, 11, 12, 13].contains(s[after]) { out += s[pos..<after]; pos = after; continue }
            out += s[pos..<open]
            guard let close = find(closing, from: after), let end = s[close...].firstIndex(of: 62) else { pos = s.count; break }
            pos = end + 1
        }
        if pos > 0 { s = out + s[pos...] }
    }
    return String(decoding: s, as: UTF8.self)
}

public struct AttachmentRef: Codable, Hashable {
    public var id: String, name: String, mimeType: String, size: Int
    public var contentId: String?   // set for images embedded in the body (<img src="cid:...">)
    public init(id: String, name: String, mimeType: String, size: Int, contentId: String? = nil) {
        self.id = id; self.name = name; self.mimeType = mimeType; self.size = size; self.contentId = contentId
    }
    public var isInline: Bool { contentId != nil }
}

/// Turns bare http(s) links in already-escaped plain text into clickable links.
public func linkify(_ escaped: String) -> String {
    escaped.replacingOccurrences(of: "(https?://[^\\s<>\"]+[^\\s<>\".,;:!?)\\]])", with: "<a href=\"$1\">$1</a>", options: .regularExpression)
}

/// The same for an HTML email: web addresses written as plain text become links, as Apple Mail and Gmail show them.
/// Only text between tags changes; text already inside a link, or in style, script, title or head, is left alone.
public func linkifyHTML(_ html: String) -> String {
    guard html.range(of: "http", options: .caseInsensitive) != nil else { return html }
    let ns = html as NSString
    var out = "", pos = 0, skip: String? = nil   // the closing tag we're waiting for, while inside <a>, <style>…
    func text(_ r: NSRange) {
        let t = ns.substring(with: r)
        out += skip == nil && t.range(of: "http", options: .caseInsensitive) != nil ? linkify(t) : t
    }
    func find(_ s: String, from i: Int) -> Int? {
        guard i < ns.length else { return nil }
        let r = ns.range(of: s, options: .literal, range: NSRange(location: i, length: ns.length - i))
        return r.location == NSNotFound ? nil : r.location
    }
    // Plain searches that stop for good at the first miss: a regex reread the rest of the email for every "<" that
    // never closes, which froze the app for seconds on a broken email.
    var commentsClose = true
    while let start = find("<", from: pos) {
        var end: Int?
        if commentsClose, ns.length - start >= 4, ns.substring(with: NSRange(location: start, length: 4)) == "<!--" {
            end = find("-->", from: start + 4).map { $0 + 3 }
            commentsClose = end != nil
        }
        guard let end = end ?? find(">", from: start + 1).map({ $0 + 1 }) else { break }
        if start > pos { text(NSRange(location: pos, length: start - pos)) }
        let t = ns.substring(with: NSRange(location: start, length: end - start))
        let name = t.dropFirst().prefix { $0.isLetter || $0 == "/" }.lowercased()
        if let s = skip { if name == "/" + s { skip = nil } }
        else if ["a", "style", "script", "title", "head", "textarea"].contains(name) { skip = name }
        out += t
        pos = end
    }
    if pos < ns.length { text(NSRange(location: pos, length: ns.length - pos)) }
    return out
}

/// Swaps `cid:` image references for data URLs. `images` maps content id → data URL.
/// Bounded: only image data URLs and plain-token ids are used, and an image is skipped when inlining it
/// would grow the email past `limit` bytes (a tiny email repeating one reference could otherwise need gigabytes).
public func inlineImages(_ html: String, _ images: [String: String], limit: Int = 30_000_000) -> String {
    var out = html, size = html.utf8.count
    let token = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._@$%+-=")
    for (cid, url) in images.sorted(by: { $0.key.count > $1.key.count }) { // longest first, so "a" never eats "ab"
        guard !cid.isEmpty, cid.unicodeScalars.allSatisfy(token.contains), url.hasPrefix("data:image/") else { continue }
        let uses = out.components(separatedBy: "cid:" + cid).count - 1
        guard uses > 0, size + uses * url.utf8.count <= limit else { continue }
        out = out.replacingOccurrences(of: "cid:" + cid, with: url)
        size += uses * url.utf8.count
    }
    return out
}

/// Index into a palette from any hash, including Int.min (abs(Int.min) would crash).
public func paletteIndex(_ hash: Int, count: Int) -> Int { Int(UInt(bitPattern: hash) % UInt(max(count, 1))) }

public struct Conversation: Identifiable, Hashable {
    public var account: String
    public var threadId: String
    public var messages: [Message] // oldest first
    public var bumped: Date?       // set when a snooze or follow-up returns it to the inbox

    public var id: String { account + "|" + threadId }
    public var latest: Message { messages[messages.count - 1] }
    /// The newest email you can answer: your own unsent draft in the thread doesn't count.
    public var replyTarget: Message { messages.last { !$0.labelIds.contains("DRAFT") } ?? latest }
    public var labels: Set<String> { Set(messages.flatMap(\.labelIds)) }
    // Lists check these for every thread on every redraw; no need to build a Set of all its labels each time.
    private func hasLabel(_ l: String) -> Bool { messages.contains { $0.labelIds.contains(l) } }
    public var isUnread: Bool { hasLabel("UNREAD") }
    public var isStarred: Bool { hasLabel("STARRED") }
    public var inInbox: Bool { hasLabel("INBOX") }
    /// In Trash or Spam as a whole: an older email of the thread being there doesn't count while the thread is in the inbox
    /// (1.0.49 refused to delete an inbox email because an earlier one in its thread was in Trash).
    public var inTrash: Bool { !inInbox && hasLabel("TRASH") }
    public var inSpam: Bool { !inInbox && hasLabel("SPAM") }
    public var sortDate: Date { max(latest.date, bumped ?? .distantPast) }
}

/// Groups messages into threads, newest thread first.
public func conversations(from messages: [Message], bumped: [String: Date] = [:]) -> [Conversation] {
    let groups = Dictionary(grouping: messages) { $0.account + "|" + $0.threadId }
    return groups.map { id, msgs in
        let sorted = msgs.sorted { $0.date < $1.date }
        return Conversation(account: sorted[0].account, threadId: sorted[0].threadId, messages: sorted, bumped: bumped[id])
    }.sorted { $0.sortDate > $1.sortDate }
}

public struct Address: Hashable {
    public var name: String
    public var email: String
    public init(name: String, email: String) { self.name = name; self.email = email }
    public var display: String { name.isEmpty ? email : name }
    public var firstName: String { name.isEmpty ? "" : String(name.split(separator: " ").first ?? "") }
    /// For To/Cc/From headers (RFC 5322). A name that is just the address is dropped; names with special characters
    /// (@ , . ( ) : ; < > [ ] \ ") are quoted; non-ASCII names are encoded. Unquoted "erico@trugolf.com <erico@…>"
    /// made Gmail reject the whole email with "Invalid To header" (issue #5).
    public var formatted: String {
        let n = name.replacingOccurrences(of: "\"", with: "").replacingOccurrences(of: "\\", with: "").trimmingCharacters(in: .whitespaces)
        if n.isEmpty || n.lowercased() == email.lowercased() { return email }
        if n.unicodeScalars.contains(where: { !$0.isASCII }) { return "\(encodeHeader(n)) <\(email)>" }
        let specials = CharacterSet(charactersIn: "@,.()<>[]:;")
        return n.rangeOfCharacter(from: specials) != nil ? "\"\(n)\" <\(email)>" : "\(n) <\(email)>"
    }
}

/// Lists and side panels ask for the same headers on every redraw, for the whole mailbox. Each header is read once;
/// keyed by its text, so a changed header can't get an old answer.
private final class ParsedHeader { let list: [Address]; init(_ list: [Address]) { self.list = list } }
private let parsedHeaders: NSCache<NSString, ParsedHeader> = {
    let c = NSCache<NSString, ParsedHeader>()
    c.countLimit = 50_000
    return c
}()

/// Parses a header like `"Chen, Maya" <maya@x.com>, bob@y.com`.
public func parseAddresses(_ header: String) -> [Address] {
    if header.isEmpty { return [] }
    let key = header as NSString
    if let hit = parsedHeaders.object(forKey: key) { return hit.list }
    let list = readAddresses(header)
    parsedHeaders.setObject(ParsedHeader(list), forKey: key)
    return list
}

private func readAddresses(_ header: String) -> [Address] {
    var parts: [String] = [], cur = "", inQuote = false, inAngle = false
    for ch in header {
        if ch == "\"" { inQuote.toggle() }
        if ch == "<" { inAngle = true }
        if ch == ">" { inAngle = false }
        // Commas, and the semicolons Outlook puts between recipients (pasted lists sent Gmail "Invalid To header", #5).
        if ch == "," || ch == ";", !inQuote, !inAngle { parts.append(cur); cur = ""; continue }
        cur.append(ch)
    }
    parts.append(cur)
    return parts.flatMap { raw -> [Address] in
        let p = raw.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: "\u{200B}\u{FEFF}")))
        guard !p.isEmpty else { return [] }
        // A bare address (no <…>): drop a pasted "mailto:", split "a@x.com b@y.com", and close up "erico @trugolf.com".
        if !p.contains("<"), !p.contains("\""), p.contains("@") {
            let bare = p.replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive)
            let words = bare.split(whereSeparator: \.isWhitespace).map(String.init)
            if words.filter({ $0.contains("@") }).count > 1 { return words.filter { $0.contains("@") }.map { Address(name: "", email: $0) } }
            return [Address(name: "", email: words.joined())]
        }
        return [parseOne(p)]
    }
}

private func parseOne(_ p: String) -> Address {
    do {
        // RFC 5322: the address is the <...> outside quotes and (comments). A "<x@y>" inside a quoted name or a
        // comment is display text, the same way Gmail and DMARC read it, so it can't stand in for the real sender.
        var plain = "", angle: String?, inQ = false, depth = 0, cur: String?
        for ch in p {
            if ch == "\"" && depth == 0 { inQ.toggle(); plain.append(ch); continue }
            if !inQ && ch == "(" { depth += 1; continue }
            if !inQ && ch == ")" && depth > 0 { depth -= 1; continue }
            if depth > 0 { continue }
            if !inQ && ch == "<" { cur = ""; continue }
            if !inQ && ch == ">", let c = cur { angle = c; cur = nil; continue }
            if cur != nil { cur!.append(ch) } else { plain.append(ch) }
        }
        // Encoded names inside quotes ("=?UTF-8?B?…?=") are left raw by Gmail; RFC 2047 forbids them but senders do it (issue #10).
        let name = decodeEncodedWords(plain.trimmingCharacters(in: CharacterSet(charactersIn: " \""))).trimmingCharacters(in: CharacterSet(charactersIn: " \""))
        if let a = angle { return Address(name: name, email: a.replacingOccurrences(of: "mailto:", with: "", options: .caseInsensitive).trimmingCharacters(in: .whitespaces)) }
        return Address(name: "", email: name)
    }
}

/// Recipients that can't be a real address (no "@", spaces, stray punctuation). Checked before every send, so a
/// typo gets a clear message in Keymail instead of the provider rejecting the whole email.
public func invalidRecipients(_ d: Draft) -> [String] {
    let ok = try! NSRegularExpression(pattern: #"^[^@\s<>(),;:"\[\]]+@[^@\s<>(),;:"\[\]]+\.[^@\s<>(),;:"\[\]]+$"#)
    return [d.to, d.cc, d.bcc].flatMap(parseAddresses).map(\.email)
        .filter { ok.firstMatch(in: $0, range: NSRange(location: 0, length: ($0 as NSString).length)) == nil }
}

/// Who's in a thread, by who wrote in it: "Corrie, You". Other people first (by first name, the newest 3), then You.
/// One other person and no reply from you shows their full name.
public func participantsLabel(_ c: Conversation, me: Set<String>) -> String {
    var others: [String] = [], mine = false
    for m in c.messages {
        guard let a = parseAddresses(m.from).first else { continue }
        if me.contains(a.email.lowercased()) { mine = true; continue }
        if !others.contains(a.display) { others.append(a.display) }
    }
    if others.isEmpty { return mine ? "You" : "" }
    if others.count == 1, !mine { return others[0] }
    return (others.suffix(mine ? 2 : 3).map(shortName) + (mine ? ["You"] : [])).joined(separator: ", ")
}

/// A sender's first name: "Jim Brown" and "Brown, Jim" → "Jim", "Laura-Beth Fitzpatrick, Psy.D." → "Laura-Beth",
/// "noreply@x.com" → "noreply".
public func shortName(_ display: String) -> String {
    let n = display.trimmingCharacters(in: CharacterSet(charactersIn: " \"'"))
    if n.contains("@"), !n.contains(" ") { return String(n.split(separator: "@").first ?? Substring(n)) }
    let parts = n.split(separator: ",", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
    // "Last, First" puts the first name after the comma; "Name, Ph.D." or "Name, Jr" puts a title there.
    if parts.count == 2, let after = parts[1].split(separator: " ").first {
        let title = after.contains(".") || after == after.uppercased() || ["Jr", "Sr", "Esq"].contains(String(after))
        if !title { return String(after) }
    }
    return parts.first.flatMap { $0.split(separator: " ").first.map(String.init) } ?? n
}

/// "9:46 am" for today, "12 Oct" otherwise.
public func shortDate(_ date: Date, now: Date = Date(), calendar: Calendar = .current) -> String {
    let f = DateFormatter()
    f.calendar = calendar; f.timeZone = calendar.timeZone; f.locale = Locale(identifier: "en_GB")
    if calendar.isDate(date, inSameDayAs: now) {
        f.dateFormat = "h:mm a"; f.amSymbol = "am"; f.pmSymbol = "pm"
    } else {
        f.dateFormat = calendar.isDate(date, equalTo: now, toGranularity: .year) ? "d MMM" : "d MMM yyyy"
    }
    return f.string(from: date)
}

public func decodeEntities(_ s: String) -> String {
    guard s.contains("&") else { return s }
    var out = s
    let named = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&#39;", "'"), ("&#x27;", "'"), ("&apos;", "'"),
                 ("&middot;", "·"), ("&bull;", "•"), ("&ndash;", "–"), ("&mdash;", "—"), ("&hellip;", "…"), ("&copy;", "©"),
                 ("&reg;", "®"), ("&trade;", "™"), ("&rsquo;", "’"), ("&lsquo;", "‘"), ("&rdquo;", "”"), ("&ldquo;", "“"), ("&zwnj;", ""),
                 ("&emsp;", " "), ("&ensp;", " "), ("&thinsp;", " "), ("&zwj;", ""), ("&shy;", ""), ("&lrm;", ""), ("&rlm;", ""),
                 ("&euro;", "€"), ("&pound;", "£"), ("&eacute;", "é")]
    for (k, v) in named { out = out.replacingOccurrences(of: k, with: v) }
    // Numeric entities: &#183; and &#xB7;
    if let re = try? NSRegularExpression(pattern: "&#(x?)([0-9a-fA-F]+);") {
        for m in re.matches(in: out, range: NSRange(out.startIndex..., in: out)).reversed() {
            let ns = out as NSString
            let hex = ns.substring(with: m.range(at: 1)) == "x"
            if let n = UInt32(ns.substring(with: m.range(at: 2)), radix: hex ? 16 : 10), let u = Unicode.Scalar(n),
               let r = Range(m.range, in: out) { out.replaceSubrange(r, with: String(Character(u))) }
        }
    }
    return out.replacingOccurrences(of: "&amp;", with: "&")
}

/// One line of readable text: "&amp;" becomes "&", and runs of spaces, line breaks and the invisible characters
/// senders pad previews with become a single space. Line breaks must go: a reply puts this subject in a mail header.
public func oneLine(_ s: String) -> String {
    decodeEntities(s).components(separatedBy: .whitespacesAndNewlines)
        .filter { !$0.unicodeScalars.allSatisfy(\.properties.isDefaultIgnorableCodePoint) }.joined(separator: " ")
}

/// The preview line for an email. Some senders put HTML in the plain-text version, so its tags go too (even one cut off
/// at the end); "<sam@x.com>" and "<https://…>" stay.
public func previewText(_ s: String) -> String {
    let tags = "(?i)</?(a|b|i|u|p|br|hr|h[1-6]|em|strong|div|span|font|img|table|tbody|tr|td|ul|ol|li)(\\s[^<>]*|/)?(>|$)"
    return String(oneLine(String(s.prefix(20_000)).replacingOccurrences(of: tags, with: " ", options: .regularExpression)).prefix(200))
}

extension Message {
    /// Cleans the subject and preview of mail saved before they were cleaned on arrival. Your own drafts stay as you typed them.
    public func withReadableSubjectAndPreview() -> Message {
        guard !labelIds.contains("DRAFT") else { return self }
        var m = self
        m.subject = oneLine(subject)
        // A preview saved with raw codes was cut short by them, so make it again from the text.
        let raw = snippet.range(of: "&#?[A-Za-z0-9]+;|<[A-Za-z/]", options: .regularExpression) != nil
        m.snippet = previewText(raw ? text.flatMap { $0.isEmpty ? nil : $0 } ?? snippet : snippet)
        return m
    }
}

public func escapeHTML(_ s: String) -> String {
    s.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
        .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
}

/// The "to … · cc …" line under a sender. Short: names only. Full (clicked open): every name with its address.
public func recipientLine(to: String, cc: String, me: Set<String>, full: Bool) -> String {
    func show(_ a: Address) -> String {
        if me.contains(a.email.lowercased()) { return "me (\(a.email))" }
        return full && !a.name.isEmpty ? "\(a.name) <\(a.email)>" : a.display
    }
    let t = parseAddresses(to).map(show).joined(separator: ", "), c = parseAddresses(cc).map(show).joined(separator: ", ")
    return "to \(t.isEmpty ? "undisclosed recipients" : t)" + (c.isEmpty ? "" : " · cc \(c)")
}

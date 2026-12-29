import Foundation

/// Formatting from the compose box, kept inside the plain-text body so drafts, AI, snippets and agents keep working
/// with a String: **bold**, *italic* and [text](https://link). A star only counts when it hugs a word and has a
/// partner later on the same line, so "5 * 3" or a lone "*" stays as typed.
public enum Markup {
    public struct Span: Equatable {
        public var range: NSRange          // UTF-16, into the text without markers
        public var bold = false, italic = false
        public var link: String?
        public init(range: NSRange, bold: Bool = false, italic: Bool = false, link: String? = nil) {
            self.range = range; self.bold = bold; self.italic = italic; self.link = link
        }
        func sameStyle(_ o: Span) -> Bool { bold == o.bold && italic == o.italic && link == o.link }
    }

    /// True when sending needs an HTML part: bold, italic, links, lists or indents.
    public static func has(_ s: String) -> Bool {
        (s.contains("*") || s.contains("](") ? !parse(s).spans.isEmpty : false) || ListFormat.has(s)
    }

    /// The text without markers, plus how each stretch of it is formatted (unformatted stretches have no span).
    public static func parse(_ s: String) -> (text: String, spans: [Span]) {
        let c = Array(s)
        var out = "", spans: [Span] = []
        var bold = false, italic = false, link: String?, linkEnd = 0, linkClose = 0
        func ws(_ i: Int) -> Bool { i < 0 || i >= c.count || c[i].isWhitespace }
        func stars(at i: Int) -> Int { i + 1 < c.count && c[i + 1] == "*" ? 2 : 1 }
        // A closing run of `n` stars later on this line, right after a non-space.
        func closer(after i: Int, _ n: Int) -> Bool {
            var j = i
            while j < c.count, c[j] != "\n" {
                if c[j] == "*", !ws(j - 1), n == 1 || (j + 1 < c.count && c[j + 1] == "*") { return true }
                j += 1
            }
            return false
        }
        // [text](scheme:url) starting at i: where the text ends, the URL, and the closing parenthesis.
        func linkAt(_ i: Int) -> (end: Int, url: String, close: Int)? {
            guard let j = c[(i + 1)...].firstIndex(where: { $0 == "]" || $0 == "\n" }), c[j] == "]", j > i + 1,
                  j + 1 < c.count, c[j + 1] == "(",
                  let k = c[(j + 2)...].firstIndex(where: { $0 == ")" || $0.isWhitespace }), c[k] == ")" else { return nil }
            let url = String(c[(j + 2)..<k])
            guard ["http://", "https://", "mailto:"].contains(where: { url.lowercased().hasPrefix($0) }), url.count > 8 else { return nil }
            return (j, url, k)
        }
        func emit(_ ch: Character) {
            let span = Span(range: NSRange(location: out.utf16.count, length: ch.utf16.count), bold: bold, italic: italic, link: link)
            out.append(ch)
            guard bold || italic || link != nil else { return }
            if let last = spans.last, last.sameStyle(span), NSMaxRange(last.range) == span.range.location {
                spans[spans.count - 1].range.length += span.range.length
            } else { spans.append(span) }
        }
        var i = 0
        while i < c.count {
            if link != nil, i == linkEnd { link = nil; i = linkClose + 1; continue }
            if link == nil, c[i] == "[", let l = linkAt(i) { link = l.url; linkEnd = l.end; linkClose = l.close; i += 1; continue }
            if c[i] == "\n" { bold = false; italic = false }
            if c[i] == "*" {
                let n = stars(at: i)
                if n == 2, bold, !ws(i - 1) { bold = false; i += 2; continue }
                if n == 2, !bold, !ws(i + 2), c[i + 2] != "*" || !ws(i + 3), closer(after: i + 2, 2) { bold = true; i += 2; continue }
                if n == 2 { emit("*"); emit("*"); i += 2; continue }   // an unmatched "**" is just two stars
                if italic, !ws(i - 1) { italic = false; i += 1; continue }
                if !italic, !ws(i + 1), closer(after: i + 1, 1) { italic = true; i += 1; continue }
            }
            emit(c[i]); i += 1
        }
        return (out, spans)
    }

    /// The reverse of `toHTML`: a saved draft's HTML back to text with markers, so reopening it keeps bold, italic,
    /// links and lists. Other styling (fonts, colors) has no marker and is left out.
    public static func fromHTML(_ html: String) -> String {
        let ns = removeBlocks(html, tags: ["style", "script", "head", "title"]) as NSString
        var out = "", spans: [Span] = [], bold = 0, italic = 0, link: String?, pos = 0
        var lists: [Int?] = []   // open lists: nil is bullets, a number is the next item's
        func add(_ s: String) {
            guard !s.isEmpty else { return }
            let sp = Span(range: NSRange(location: out.utf16.count, length: s.utf16.count), bold: bold > 0, italic: italic > 0, link: link)
            out += s
            guard sp.bold || sp.italic || sp.link != nil else { return }
            if let l = spans.last, l.sameStyle(sp), NSMaxRange(l.range) == sp.range.location { spans[spans.count - 1].range.length += sp.range.length }
            else { spans.append(sp) }
        }
        func newLine() { if !out.isEmpty, !out.hasSuffix("\n") { out += "\n" } }
        func text(_ end: Int) {
            guard end > pos else { return }
            var s = ns.substring(with: NSRange(location: pos, length: end - pos))
                .replacingOccurrences(of: "&nbsp;&nbsp;&nbsp;&nbsp;", with: "\t")   // how toHTML writes a tab
                .replacingOccurrences(of: "[ \r\n]+", with: " ", options: .regularExpression)
            if out.isEmpty || out.hasSuffix("\n") { s = String(s.drop { $0 == " " }) }
            add(decodeEntities(s).replacingOccurrences(of: "\u{A0}", with: " "))
        }
        while pos < ns.length {
            let rest = NSRange(location: pos, length: ns.length - pos)
            let open = ns.range(of: "<", options: .literal, range: rest)
            guard open.location != NSNotFound else { break }
            let close = ns.range(of: ">", options: .literal, range: NSRange(location: open.location, length: ns.length - open.location))
            guard close.location != NSNotFound else { break }
            text(open.location)
            let tag = ns.substring(with: NSRange(location: open.location + 1, length: close.location - open.location - 1))
            pos = close.location + 1
            func number(_ name: String) -> Int? { attribute(name, tag).flatMap { Int($0) } }
            switch tag.prefix(while: { $0.isLetter || $0.isNumber || $0 == "/" }).lowercased() {
            case "b", "strong": bold += 1
            case "/b", "/strong": bold = max(0, bold - 1)
            case "i", "em": italic += 1
            case "/i", "/em": italic = max(0, italic - 1)
            case "a": link = attribute("href", tag).map(decodeEntities).flatMap { u in
                ["http://", "https://", "mailto:"].contains { u.lowercased().hasPrefix($0) } && !u.contains(where: { $0.isWhitespace || $0 == ")" }) ? u : nil }
            case "/a":
                // An address that is its own label was a plain web address, made clickable for sending.
                if let l = link, let s = spans.last, s.link == l, (out as NSString).substring(with: s.range) == l {
                    if s.bold || s.italic { spans[spans.count - 1].link = nil } else { spans.removeLast() }
                }
                link = nil
            case "br", "br/": out += "\n"
            case "ul": newLine(); lists.append(nil)
            case "ol": newLine(); lists.append(number("start") ?? 1)
            case "/ul", "/ol": newLine(); _ = lists.popLast()
            case "li":
                newLine()
                let kind: ListFormat.Kind = lists.last.flatMap { $0 }.map { .number($0) } ?? .bullet
                out += ListFormat.prefix(max(0, lists.count - 1), kind)
                if case .number(let n) = kind { lists[lists.count - 1] = n + 1 }
            case "p", "/p", "div", "/div", "/li", "tr", "/tr", "blockquote", "/blockquote", "h1", "h2", "h3", "/h1", "/h2", "/h3": newLine()
            default: break
            }
        }
        text(ns.length)
        return render(out, spans)
    }

    /// One attribute's value from inside a tag.
    private static func attribute(_ name: String, _ tag: String) -> String? {
        let ns = tag as NSString
        guard let re = try? NSRegularExpression(pattern: "\\s\(name)\\s*=\\s*(?:\"([^\"]*)\"|'([^']*)'|([^\\s>]+))", options: .caseInsensitive),
              let m = re.firstMatch(in: tag, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (1...3).map { m.range(at: $0) }.first { $0.location != NSNotFound }.map(ns.substring)
    }

    /// The reverse of `parse`: markers around each formatted stretch. Styles close before a line break and never
    /// start or end on a space, so what this writes always parses back the same.
    public static func render(_ text: String, _ spans: [Span]) -> String {
        var out = "", pos = 0
        var cur = Span(range: NSRange()), si = 0
        let chars = Array(text)
        func style(at p: Int) -> Span {
            while si < spans.count, NSMaxRange(spans[si].range) <= p { si += 1 }
            if si < spans.count, spans[si].range.location <= p { return spans[si] }
            return Span(range: NSRange())
        }
        func close() {
            if cur.italic { out += "*" }
            if cur.bold { out += "**" }
            cur.bold = false; cur.italic = false
        }
        var styles = [Span]()
        for ch in chars { styles.append(style(at: pos)); pos += ch.utf16.count }
        for (n, ch) in chars.enumerated() {
            var want = ch == "\n" ? Span(range: NSRange()) : styles[n]
            if ch.isWhitespace {   // a space stays inside bold/italic only when the next character continues it
                let next = n + 1 < chars.count && chars[n + 1] != "\n" ? styles[n + 1] : Span(range: NSRange())
                let same = next.link == want.link && cur.link == want.link
                want.bold = want.bold && cur.bold && next.bold && same
                want.italic = want.italic && cur.italic && next.italic && same
            }
            if want.link != cur.link {
                close()
                if let l = cur.link { out += "](\(l))" }
                if want.link != nil { out += "[" }
                cur.link = want.link
            }
            if cur.italic, !want.italic { out += "*"; cur.italic = false }
            if cur.bold, !want.bold { out += "**"; cur.bold = false }
            if !cur.bold, want.bold { out += "**"; cur.bold = true }
            if !cur.italic, want.italic { out += "*"; cur.italic = true }
            out.append(ch)
        }
        close()
        if let l = cur.link { out += "](\(l))" }
        return out
    }

    /// For the plain-text part of an email: no stars, and a link reads "text (url)".
    public static func toPlain(_ s: String) -> String {
        guard has(s) else { return s }
        let (text, spans) = parse(s)
        let ns = NSMutableString(string: text)
        for (range, url) in links(spans).reversed() {
            let label = ns.substring(with: range)
            if label == url || "mailto:" + label == url { continue }
            ns.insert(" (\(url.hasPrefix("mailto:") ? String(url.dropFirst(7)) : url))", at: NSMaxRange(range))
        }
        return ns as String
    }

    /// For the HTML part: <b>, <i> and <a>, with plain web addresses still made clickable.
    public static func toHTML(_ s: String) -> String {
        let (text, spans) = parse(s)
        let ns = text as NSString
        var html = "", pos = 0
        func plain(_ end: Int) {
            if end > pos { html += linkify(escapeHTML(ns.substring(with: NSRange(location: pos, length: end - pos)))) }
        }
        for sp in spans {
            plain(sp.range.location)
            var part = escapeHTML(ns.substring(with: sp.range))
            if sp.link == nil { part = linkify(part) }
            if sp.italic { part = "<i>\(part)</i>" }
            if sp.bold { part = "<b>\(part)</b>" }
            if let l = sp.link { part = "<a href=\"\(escapeHTML(l))\">\(part)</a>" }
            html += part
            pos = NSMaxRange(sp.range)
        }
        plain(ns.length)
        return blocks(text, html)
    }

    /// Lines joined with <br>, except that list items become <ul>/<ol> (nested by indent) and tabs stay visible.
    /// `html` is `text` with inline formatting; neither escaping nor <b>/<i>/<a> crosses a line break.
    static func blocks(_ text: String, _ html: String) -> String {
        let raw = text.components(separatedBy: "\n"), lines = html.components(separatedBy: "\n")
        guard raw.count == lines.count, ListFormat.has(text) else { return html.replacingOccurrences(of: "\n", with: "<br>\n") }
        let tab = "&nbsp;&nbsp;&nbsp;&nbsp;"
        var out = "", para: [String] = [], open: [String] = []
        func flush() { if !para.isEmpty { out += para.joined(separator: "<br>\n"); para = [] } }
        func close(to n: Int) { while open.count > n { out += "</\(open.removeLast())>" } }
        for (r, h) in zip(raw, lines) {
            let l = ListFormat.line(r)
            let marker = String(r.prefix(l.prefixLength))   // ASCII and "•": the same in the HTML
            guard let k = l.kind, h.hasPrefix(marker) else {
                if !open.isEmpty { close(to: 0); out += "\n" }
                para.append(h.replacingOccurrences(of: "\t", with: tab))
                continue
            }
            flush()
            let tag = k == .bullet ? "ul" : "ol", depth = l.level + 1
            close(to: open.count >= depth && open[depth - 1] != tag ? depth - 1 : depth)
            while open.count < depth {
                var start = ""
                if open.count == depth - 1, case .number(let n) = k, n != 1 { start = " start=\"\(n)\"" }
                out += "<\(tag)\(start) style=\"margin:0;padding-left:1.6em\">"
                open.append(tag)
            }
            out += "<li>\(String(h.dropFirst(marker.count)).replacingOccurrences(of: "\t", with: tab))</li>"
        }
        close(to: 0)
        flush()
        return out
    }

    /// Each link once, even when part of its text is bold.
    static func links(_ spans: [Span]) -> [(NSRange, String)] {
        var out: [(NSRange, String)] = []
        for sp in spans {
            guard let l = sp.link else { continue }
            if let last = out.last, last.1 == l, NSMaxRange(last.0) == sp.range.location {
                out[out.count - 1].0.length += sp.range.length
            } else { out.append((sp.range, l)) }
        }
        return out
    }
}

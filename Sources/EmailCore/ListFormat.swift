import Foundation

/// Bullets, numbered lists and indents in the compose box (issue #14). Like bold and italic, they live in the plain
/// draft String, as text: a tab per indent level, then "• " or "1. ". Drafts, AI, snippets and agents keep working
/// with a String, the plain-text part reads naturally, and sending turns them into <ul>/<ol> (see Markup.toHTML).
///
/// The editing helpers return edits instead of changing the text, so the compose box can apply them to its styled
/// text without losing bold or links, and so they can be tested without a window.
public enum ListFormat {
    public enum Kind: Equatable { case bullet, number(Int) }

    public struct Line: Equatable {
        public var range: NSRange      // the line without its "\n", UTF-16
        public var level: Int          // leading tabs
        public var kind: Kind?
        public var prefixLength: Int   // tabs + marker, UTF-16
        public var isEmpty: Bool       // nothing after the prefix
        public var start: Int { range.location }
    }

    public struct Edit: Equatable {
        public var range: NSRange
        public var text: String
        public init(_ range: NSRange, _ text: String) { self.range = range; self.text = text }
    }

    public enum Op { case indent, outdent, bullets, numbers }

    public static let indentWidth: CGFloat = 28   // points per tab in the compose box

    public static func marker(_ k: Kind?) -> String {
        switch k {
        case .bullet: return "• "
        case .number(let n): return "\(n). "
        case nil: return ""
        }
    }
    public static func prefix(_ level: Int, _ k: Kind?) -> String { String(repeating: "\t", count: level) + marker(k) }

    // MARK: Reading

    public static func line(_ s: String, at start: Int = 0) -> Line {
        let u = Array(s.utf16)
        var i = 0
        while i < u.count, u[i] == 9 { i += 1 }
        let level = i
        var kind: Kind?
        func gap(_ j: Int) -> Bool { j < u.count && (u[j] == 32 || u[j] == 9) }
        if i < u.count, u[i] == 0x2022, gap(i + 1) {
            kind = .bullet; i += 2
        } else {
            var j = i
            while j < u.count, j - i < 3, (48...57).contains(u[j]) { j += 1 }
            // "1. " to "999. "; "2024. was a year" stays prose.
            if j > i, j < u.count, u[j] == 46, gap(j + 1),
               let n = Int(String(decoding: u[i..<j], as: UTF16.self)) {
                kind = .number(n); i = j + 2
            }
        }
        let empty = u[i...].allSatisfy { $0 == 32 || $0 == 9 }
        return Line(range: NSRange(location: start, length: u.count), level: level, kind: kind, prefixLength: i, isEmpty: empty)
    }

    public static func lines(_ text: String) -> [Line] {
        let ns = text as NSString
        var out: [Line] = [], start = 0
        while true {
            let nl = ns.range(of: "\n", options: .literal, range: NSRange(location: start, length: ns.length - start))
            let end = nl.location == NSNotFound ? ns.length : nl.location
            out.append(line(ns.substring(with: NSRange(location: start, length: end - start)), at: start))
            if nl.location == NSNotFound { return out }
            start = end + 1
        }
    }

    /// True when the text has a list or an indented line, so it needs an HTML part to look right.
    public static func has(_ text: String) -> Bool {
        (text.contains("\t") || text.contains("•") || text.contains(". ")) && lines(text).contains { $0.kind != nil || $0.level > 0 }
    }

    // MARK: Editing

    /// Indent, outdent, or turn bullets or numbers on or off for every line the selection touches.
    public static func edits(_ op: Op, in text: String, selection sel: NSRange) -> [Edit] {
        let all = lines(text)
        let lastPos = sel.length > 0 ? NSMaxRange(sel) - 1 : sel.location   // a selection ending at a line's start leaves that line out
        var touched = all.indices.filter { i in
            let l = all[i]
            return NSMaxRange(l.range) >= sel.location && l.start <= max(lastPos, sel.location)
        }
        if touched.count > 1 { touched = touched.filter { !(all[$0].isEmpty && all[$0].kind == nil) } }   // skip blank lines
        guard !touched.isEmpty else { return [] }
        var new = all
        switch op {
        case .indent:
            for i in touched {
                new[i].level += 1
                if case .number = new[i].kind { new[i].kind = .number(1) }   // renumbered under its new parent
            }
        case .outdent:
            for i in touched where new[i].level > 0 {
                new[i].level -= 1
                if case .number = new[i].kind { new[i].kind = .number(1) }
            }
        case .bullets, .numbers:
            let isOn: (Kind?) -> Bool = { k in
                if op == .bullets { return k == .bullet }
                if case .number = k { return true }
                return false
            }
            let off = touched.allSatisfy { isOn(all[$0].kind) }
            for i in touched { new[i].kind = off ? nil : (op == .bullets ? .bullet : .number(1)) }
        }
        return diff(all, new)
    }

    /// Return in a list: the next line gets the same marker (the next number). Return on an empty item steps out one
    /// level, or ends the list. Nil when the caret isn't in a list item, so Return works as usual.
    public static func newline(in text: String, at caret: Int) -> [Edit]? {
        let all = lines(text)
        guard let i = all.lastIndex(where: { $0.start <= caret }) else { return nil }
        let l = all[i]
        guard let k = l.kind, caret >= l.start + l.prefixLength else { return nil }
        if l.isEmpty {
            var new = all
            if l.level > 0 { new[i].level -= 1 } else { new[i].kind = nil }
            return diff(all, new)
        }
        let next: Kind
        if case .number(let n) = k { next = .number(n + 1) } else { next = .bullet }
        return [Edit(NSRange(location: caret, length: 0), "\n" + prefix(l.level, next))]
    }

    /// Delete right after a marker removes the marker (the text stays). Nil otherwise.
    public static func backspace(in text: String, at caret: Int) -> [Edit]? {
        let all = lines(text)
        guard let l = all.last(where: { $0.start <= caret }), l.kind != nil, caret == l.start + l.prefixLength else { return nil }
        return [Edit(NSRange(location: l.start + l.level, length: l.prefixLength - l.level), "")]
    }

    /// Typing a space after "-" or "*" at the start of a line starts a bulleted list. Nil otherwise.
    public static func autoBullet(in text: String, at caret: Int) -> [Edit]? {
        let ns = text as NSString
        guard caret > 0, caret <= ns.length else { return nil }
        let start = ns.lineRange(for: NSRange(location: caret - 1, length: 0)).location
        let before = ns.substring(with: NSRange(location: start, length: caret - start))
        guard before.range(of: #"^\t*[-*]$"#, options: .regularExpression) != nil else { return nil }
        return [Edit(NSRange(location: caret - 1, length: 1), "• ")]
    }

    /// Numbers each run of numbered items 1, 2, 3 per level (a list that starts at another number keeps its start).
    public static func renumber(_ text: String) -> [Edit] {
        let all = lines(text)
        var new = all, counters: [Int: Int] = [:]
        for i in all.indices {
            let l = all[i]
            guard let k = l.kind else { counters = [:]; continue }
            counters = counters.filter { $0.key <= l.level }
            if case .number(let n) = k {
                let want = counters[l.level].map { $0 + 1 } ?? n
                new[i].kind = .number(want); counters[l.level] = want
            } else {
                counters[l.level] = nil
            }
        }
        return diff(all, new)
    }

    /// Where a position ends up after `edits` (all in the original text's coordinates). Inside a replaced marker it
    /// moves to the end of the new one.
    public static func map(_ p: Int, through edits: [Edit]) -> Int {
        var d = 0
        for e in edits where e.range.location <= p {
            let n = (e.text as NSString).length
            if p >= NSMaxRange(e.range) { d += n - e.range.length } else { d += e.range.location + n - p }
        }
        return p + d
    }

    /// For tests and plain strings: the text with the edits made.
    public static func applying(_ edits: [Edit], to text: String) -> String {
        let s = NSMutableString(string: text)
        for e in edits.sorted(by: { $0.range.location > $1.range.location }) { s.replaceCharacters(in: e.range, with: e.text) }
        return s as String
    }

    /// One edit per line whose prefix changed, last line first so applying them in order keeps ranges valid.
    static func diff(_ old: [Line], _ new: [Line]) -> [Edit] {
        zip(old, new).compactMap { o, n in
            let p = prefix(n.level, n.kind)
            if n.level == o.level, n.kind == o.kind, o.prefixLength == (prefix(o.level, o.kind) as NSString).length { return nil }
            return Edit(NSRange(location: o.start, length: o.prefixLength), p)
        }.reversed()
    }
}

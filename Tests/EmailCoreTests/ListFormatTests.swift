import XCTest
@testable import EmailCore

/// Bullets, numbered lists and indents typed in the compose box (issue #14).
final class ListFormatTests: XCTestCase {
    func run(_ edits: [ListFormat.Edit]?, _ text: String) -> String {
        let once = ListFormat.applying(edits ?? [], to: text)
        return ListFormat.applying(ListFormat.renumber(once), to: once)
    }

    func testReadsLines() {
        let ls = ListFormat.lines("Hi\n• one\n\t2. two\n\tplain\n2024. was a year\n1.5 apples")
        XCTAssertEqual(ls.map(\.kind), [nil, .bullet, .number(2), nil, nil, nil])
        XCTAssertEqual(ls.map(\.level), [0, 0, 1, 1, 0, 0])
        XCTAssertEqual(ls[2].prefixLength, 4)
        XCTAssertFalse(ListFormat.has("plain text\nwith * stars and 5. things"))
        XCTAssertTrue(ListFormat.has("• a"))
        XCTAssertTrue(ListFormat.has("x\n\tindented"))
    }

    func testToggleBulletsAndNumbers() {
        let t = "milk\neggs\n\nbread"
        let all = NSRange(location: 0, length: (t as NSString).length)
        let bullets = run(ListFormat.edits(.bullets, in: t, selection: all), t)
        XCTAssertEqual(bullets, "• milk\n• eggs\n\n• bread", "blank lines stay blank")
        XCTAssertEqual(run(ListFormat.edits(.bullets, in: bullets, selection: NSRange(location: 0, length: (bullets as NSString).length)), bullets), t,
                       "pressing again turns them off")
        XCTAssertEqual(run(ListFormat.edits(.numbers, in: t, selection: NSRange(location: 0, length: 9)), t), "1. milk\n2. eggs\n\nbread")
        XCTAssertEqual(run(ListFormat.edits(.numbers, in: bullets, selection: NSRange(location: 0, length: 0)), bullets), "1. milk\n• eggs\n\n• bread",
                       "a caret alone changes its own line")
    }

    func testReturnContinuesAndEndsLists() {
        XCTAssertEqual(run(ListFormat.newline(in: "• one", at: 5), "• one"), "• one\n• ")
        XCTAssertEqual(run(ListFormat.newline(in: "1. one\n2. two", at: 6), "1. one\n2. two"), "1. one\n2. \n3. two", "numbers after it move up")
        XCTAssertEqual(run(ListFormat.newline(in: "• one\n• ", at: 8), "• one\n• "), "• one\n", "Return on an empty item ends the list")
        XCTAssertEqual(run(ListFormat.newline(in: "• one\n\t• ", at: 9), "• one\n\t• "), "• one\n• ", "an empty nested item steps out a level")
        XCTAssertNil(ListFormat.newline(in: "plain", at: 5))
        XCTAssertNil(ListFormat.newline(in: "• one", at: 0), "before the bullet, Return works as usual")
    }

    func testIndentOutdentAndRenumber() {
        let t = "1. a\n2. b\n3. c"
        let indented = run(ListFormat.edits(.indent, in: t, selection: NSRange(location: 6, length: 0)), t)
        XCTAssertEqual(indented, "1. a\n\t1. b\n2. c", "an indented item starts its own numbering, the rest close up")
        XCTAssertEqual(run(ListFormat.edits(.outdent, in: indented, selection: NSRange(location: 7, length: 0)), indented), t)
        XCTAssertEqual(run(ListFormat.edits(.indent, in: "a\nb", selection: NSRange(location: 0, length: 3)), "a\nb"), "\ta\n\tb", "plain lines indent too")
        XCTAssertEqual(ListFormat.edits(.outdent, in: "a", selection: NSRange(location: 0, length: 0)), [], "nothing to outdent")
        XCTAssertEqual(run(nil, "5. e\n1. f"), "5. e\n6. f", "a list that starts at 5 keeps its start")
    }

    func testBackspaceAndAutoBullet() {
        XCTAssertEqual(run(ListFormat.backspace(in: "• one\n\t• two", at: 9), "• one\n\t• two"), "• one\n\ttwo")
        XCTAssertNil(ListFormat.backspace(in: "• one", at: 3))
        XCTAssertEqual(ListFormat.autoBullet(in: "x\n-", at: 3), [ListFormat.Edit(NSRange(location: 2, length: 1), "• ")])
        XCTAssertNil(ListFormat.autoBullet(in: "a-", at: 2), "a dash inside a word stays")
    }

    func testCaretFollowsEdits() {
        let e = ListFormat.edits(.bullets, in: "abc", selection: NSRange(location: 1, length: 0))
        XCTAssertEqual(ListFormat.map(1, through: e), 3)
    }

    func testListsSendAsHTMLAndReadAsPlainText() {
        let body = "Plan:\n• **milk**\n\t• oat\n• eggs\n\nSteps\n1. go\n2. buy\n\tindented note"
        XCTAssertTrue(Markup.has(body))
        let html = Markup.toHTML(body)
        XCTAssertTrue(html.contains("Plan:<ul style=\"margin:0;padding-left:1.6em\"><li><b>milk</b></li><ul"), html)
        XCTAssertTrue(html.contains("<li>oat</li></ul><li>eggs</li></ul>"), html)
        XCTAssertTrue(html.contains("<ol style=\"margin:0;padding-left:1.6em\"><li>go</li><li>buy</li></ol>"), html)
        XCTAssertTrue(html.contains("&nbsp;&nbsp;&nbsp;&nbsp;indented note"), html)
        XCTAssertFalse(html.contains("•"), "the bullet is drawn by the list, not typed twice")
        XCTAssertTrue(Markup.toHTML("3. c\n4. d").contains("<ol start=\"3\""))
        XCTAssertEqual(Markup.toPlain(body), body.replacingOccurrences(of: "**", with: ""), "plain text keeps bullets and tabs")

        var d = Draft(from: "me@x.com"); d.to = "bob@y.com"; d.subject = "List"; d.body = "• one\n• two"
        XCTAssertTrue(composeHTML(d)?.contains("<li>one</li><li>two</li>") == true, "a list alone still sends an HTML part")
        XCTAssertTrue(fullBody(d).hasPrefix("• one\n• two"))
    }
}

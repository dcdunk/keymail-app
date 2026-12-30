import XCTest
import AppKit
import SwiftUI
import Combine
import EmailCore
@testable import Email

/// Bugs found in the QA pass on 1.0.62 (2026-12-28). Each test failed on that release. Windows are laid out but never put on screen, as in ResponsivenessTests.
@MainActor
final class QAFindingsTests: XCTestCase {
    let me = "you@gmail.com"
    var store: AppStore!
    var win: NSWindow?

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)   // never takes focus from whoever is using this Mac
        reset()
        UserDefaults.standard.set("split", forKey: "inboxLayout")
        UserDefaults.standard.set(true, forKey: "foldersPinned")
        UserDefaults.standard.set(false, forKey: "contextPinned")
        UserDefaults.standard.set(false, forKey: "splitImportance")
        UserDefaults.standard.set(false, forKey: "loadSenderLogos")   // the made-up senders' websites are never contacted
        store = AppStore()
        store.state = SavedState(); store.state.accounts = [me]; store.state.onboarded = true
        store.messages = [:]
    }
    override func tearDown() async throws { win?.close(); win = nil; store.composing = nil; store.selectedID = nil; reset() }
    func reset() { UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "xctest") }
    func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    /// Newsletters of about 20 KB each, the first 119 in the inbox.
    func fillMailbox(_ n: Int) {
        let rows = (0..<75).map { #"<table width="600"><tr><td style="padding:8px 16px;font-family:Helvetica,Arial;font-size:14px"><a href="https://news.example.com/r/\#($0)?utm_source=mail">Story \#($0)</a> A short summary &amp; more text here, enough to look like a newsletter.</td></tr></table>"# }.joined()
        var all: [String: Message] = [:]
        for i in 0..<n {
            let m = Message(id: "m\(i)", threadId: "t\(i)", account: me, from: "Person \(i % 400) <p\(i % 400)@news.example.com>", to: me,
                            subject: "Subject \(i)", snippet: "Preview \(i)", date: Date().addingTimeInterval(-Double(i) * 900),
                            labelIds: i < 119 ? ["INBOX"] : ["CATEGORY_UPDATES"], html: "<html><body><p>Issue \(UUID().uuidString)</p>" + rows + "</body></html>")
            all[m.key] = m
        }
        store.messages = all; store.goTab(inboxTab)
    }
    func showWindow() {
        let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1800, height: 1046), styleMask: [.titled], backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.contentView = NSHostingView(rootView: RootView().environmentObject(store).environmentObject(store.calendar))
        w.contentView!.layoutSubtreeIfNeeded()
        win = w; pump(0.7)
    }
    /// The longest the main thread went without coming up for air, in ms.
    func longestBlock(for seconds: Double, _ change: () -> Void) -> Double {
        var last = Date(), worst = 0.0
        let t = Timer(timeInterval: 0.005, repeats: true) { _ in worst = max(worst, Date().timeIntervalSince(last)); last = Date() }
        RunLoop.main.add(t, forMode: .common); defer { t.invalidate() }
        change(); pump(seconds)
        return max(worst, Date().timeIntervalSince(last)) * 1000
    }

    // MARK: Freezes

    /// Typing a word few emails contain turned every email on this Mac into text on the main thread, one after another.
    func testTypingInSearchDoesNotFreezeTheApp() {
        fillMailbox(600); showWindow()
        store.searchOpen = true; pump(0.4)
        let stuck = longestBlock(for: 0.5) { store.searchText = "invoice" }
        print("QA typing in search: stuck \(Int(stuck)) ms with 600 emails")
        XCTAssertLessThan(stuck, 500, "ms the app was frozen while a word was typed in search")
    }

    func openThread(messages n: Int) {
        var all: [String: Message] = [:]
        for k in 0..<n {
            let m = Message(id: "c\(k)", threadId: "long", account: me, from: "Person \(k % 3) <p\(k % 3)@x.com>", to: me, subject: "Long conversation", snippet: "Preview \(k)",
                            date: Date().addingTimeInterval(-Double(n - k) * 900), labelIds: ["INBOX"], html: "<div style='height:\(150 + k % 5 * 180)px'>Email \(k)</div>")
            all[m.key] = m
        }
        store.messages = all; store.goTab(inboxTab); showWindow()
        store.open(store.visible[0]); pump(0.8)
    }
    /// The scroll area holding the open conversation: the one with emails in it.
    func threadScroll() -> NSScrollView? {
        func find<T: NSView>(_ v: NSView, _: T.Type) -> [T] { (v as? T).map { [$0] } ?? v.subviews.flatMap { find($0, T.self) } }
        return find(win!.contentView!, PassThroughWebView.self).first?.enclosingScrollView
    }

    /// The freeze recording from the user's work Mac (1.0.63, 2026-12-29) shows the open email's scroll area laying itself
    /// out again and again. It was a lazy stack, which guesses the height of emails out of sight and corrects the guess later.
    /// The freeze itself doesn't reproduce in tests; this guards what fed it: the height must be right from the start.
    func testAnOpenConversationsHeightIsNeverAGuess() throws {
        openThread(messages: 12); store.toggleAllMessages(); pump(1.5)
        let s = try XCTUnwrap(threadScroll()), doc = try XCTUnwrap(s.documentView), before = doc.frame.height
        XCTAssertGreaterThan(before, s.contentView.bounds.height * 2, "long enough to have emails out of sight")
        for y in stride(from: 0, through: before, by: 400) { s.contentView.scroll(to: NSPoint(x: 0, y: y)); s.reflectScrolledClipView(s.contentView); pump(0.05) }
        pump(0.8)
        XCTAssertEqual(doc.frame.height, before, accuracy: 2, "scrolling through the emails must not change the conversation's height")
    }

    /// Every email is laid out up front now, so long conversations must stay quick to open and to open in full (⇧O).
    func testLongConversationsStayQuick() {
        openThread(messages: 60); store.selectedID = nil; pump(0.2)
        let opening = longestBlock(for: 0.6) { store.open(store.visible[0]) }
        let all = longestBlock(for: 1.5) { store.toggleAllMessages() }
        print("QA 60-email conversation: opening \(Int(opening)) ms, opening every email \(Int(all)) ms")
        XCTAssertLessThan(opening, 500, "ms stuck opening a 60-email conversation")
        XCTAssertLessThan(all, 3000, "ms stuck opening all 60 emails at once")
    }

    /// The same for pressing Return, which didn't use the text already worked out for type-ahead either.
    func testRunningASearchDoesNotFreezeTheApp() {
        fillMailbox(600)
        store.searchText = "invoice"
        let stuck = longestBlock(for: 0.05) { store.runSearch() }
        print("QA running a search: stuck \(Int(stuck)) ms with 600 emails")
        XCTAssertLessThan(stuck, 500, "ms the app was frozen by one search")
    }

    /// With more split tabs than fit, the top bar and the open email pushed each other sideways about 50 times per
    /// change of width, redrawing the whole window each time.
    func testManySplitTabsDoNotMakeTheWindowLayItselfOutOverAndOver() throws {
        fillMailbox(150)
        store.state.splits = (0..<8).map { Split(name: "Split name \($0)", query: "from:corp\($0).com") }
        store.goTab(inboxTab)
        showWindow(); store.open(store.visible[2]); pump(0.3)
        var moves = 0
        let watch = store.$threadRightEdge.dropFirst().sink { _ in moves += 1 }
        defer { watch.cancel() }
        try XCTUnwrap(win).setContentSize(NSSize(width: 1700, height: 1046)); pump(0.5)
        print("QA layout rounds for one resize: \(moves)")
        XCTAssertLessThanOrEqual(moves, 5, "layout rounds for one change of width")
    }

    /// Making bare web addresses clickable reread the rest of the email for every link that never closes.
    func testAnEmailFullOfUnclosedLinksOpensQuickly() {
        let html = String(repeating: "<a href='http://a.b", count: 100 * 1024 / 19)   // 100 KB
        let start = Date()
        _ = EmailFacts.of(html)
        let ms = Date().timeIntervalSince(start) * 1000
        print("QA unclosed links: \(Int(ms)) ms for 100 KB")
        XCTAssertLessThan(ms, 500, "ms the app was frozen opening it")
    }

    // MARK: Lost writing

    private func draft(_ body: String) -> Draft { var d = Draft(from: me, account: me); d.to = "ann@example.com"; d.subject = body; d.body = body; return d }
    /// Every place Keymail could still be holding an unsent email.
    private var heldBodies: [String] { [store.composing?.draft.body].compactMap { $0 } + store.pendingSends.map(\.draft.body) + store.state.scheduled.map(\.draft.body) + store.state.unsent.map(\.draft.body) + store.state.outbox.map(\.draft.body) }

    /// Tests have no sign-in, so every send fails, as it does offline.
    func testAFailedSendDoesNotReplaceTheEmailYouAreWriting() async throws {
        store.state.undoSendSeconds = 0
        store.sendWithUndo(draft("first"), remindDays: nil)
        store.openCompose(draft("second"), context: nil)
        for _ in 0..<100 where store.composing?.draft.body == "second" { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.composing?.draft.body, "second", "what you're writing stays on screen")
    }

    func testTwoFailedSendsKeepBothEmails() async throws {
        store.state.undoSendSeconds = 0
        store.sendWithUndo(draft("first"), remindDays: nil)
        store.sendWithUndo(draft("second"), remindDays: nil)
        for _ in 0..<100 where !store.pendingSends.isEmpty || store.state.outbox.count < 2 { try await Task.sleep(for: .milliseconds(20)) }
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(Set(heldBodies), ["first", "second"], "neither unsent email is lost")
    }

    func testUndoSendDoesNotReplaceTheEmailYouAreWriting() {
        store.state.undoSendSeconds = 30
        store.sendWithUndo(draft("first"), remindDays: nil)
        store.openCompose(draft("second"), context: nil)
        store.undo()
        XCTAssertEqual(Set(heldBodies), ["first", "second"], "taking back one email keeps the other")
        store.pendingSends.forEach { $0.task.cancel() }
    }

    func testAnUnsentEmailOpensWhenTheOpenDraftCloses() async throws {
        store.openCompose(draft("second"), context: nil)
        store.giveBack(draft("first"), remindDays: 3, error: "Not sent: offline")
        XCTAssertEqual(store.composing?.draft.body, "second")
        XCTAssertTrue(store.banner?.contains("wasn't sent") == true, "and Keymail says so")
        store.flushState()
        XCTAssertEqual(AppStore().state.unsent.map(\.draft.body), ["first"], "it survives a restart")
        store.composing = nil
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(store.composing?.draft.body, "first", "its turn")
        XCTAssertEqual(store.composing?.error, "Not sent: offline"); XCTAssertEqual(store.composing?.remindDays, 3)
        XCTAssertTrue(store.state.unsent.isEmpty)
    }

    // MARK: Search

    /// Matches a big mailbox can't show at once still arrive, and leaving the search drops them.
    func testABigSearchFinishesInTheBackground() async throws {
        fillMailbox(400)
        var old = try XCTUnwrap(store.messages["\(me)|m399"]); old.html! += "<p>zebra</p>"; store.messages[old.key] = old
        store.searchText = "zebra"; store.runSearch()
        for _ in 0..<500 where store.searchResults?.isEmpty ?? true { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.searchResults, [me + "|t399"], "the oldest email is found")
        old.html = "<p>nothing</p>"; store.messages[old.key] = old
        XCTAssertFalse(store.searchTexts.hay(old).contains("zebra"), "an email that changed is read again")
        XCTAssertTrue(store.freezeSnapshot.contains("search=open") == store.searchOpen, "the freeze log says whether search was open")
        store.searchOpen = true; XCTAssertTrue(store.freezeSnapshot.contains("search=open"))
        fillMailbox(400); store.searchText = "Issue"; store.runSearch(); store.clearSearch()
        try await Task.sleep(for: .milliseconds(1500))
        XCTAssertNil(store.searchResults, "late matches don't replace the inbox")
    }

    // MARK: Mail and drafts

    /// The "up to here" bookmark is saved at once, the emails only by a slower background write that quitting doesn't
    /// wait for. A bookmark ahead of the emails means Gmail never sends them again.
    func testQuittingRightAfterNewMailKeepsIt() async throws {
        store.saveCache(); await store.cacheWrite?.value
        let m = Message(id: "new", threadId: "new", account: me, from: "Ann <ann@example.com>", subject: "Hello", labelIds: ["INBOX"], text: "hi")
        store.messages[m.key] = m            // what a Gmail check does with a new email…
        store.state.historyIds[me] = "200"   // …followed by its new bookmark
        AppDelegate().applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))
        store.flushState()                   // what quitting runs
        let next = AppStore()
        XCTAssertTrue(next.state.historyIds[me] != "200" || next.messages[m.key] != nil,
                      "after reopening, Keymail either has the email or asks Gmail for it again")
    }

    func testReopeningADraftKeepsItsBcc() throws {
        let raw = "From: \(me)\r\nTo: ann@example.com\r\nBcc: boss@example.com\r\nSubject: Plan\r\nMessage-ID: <d1@x>\r\nContent-Type: text/plain\r\n\r\nHello\r\n"
        var m = messageFromRaw(Data(raw.utf8), uid: 1, flags: [], account: me, inInbox: false)
        m.labelIds = ["DRAFT"]
        store.messages = [m.key: m]
        store.openDraft(try XCTUnwrap(store.allConversations.first))
        XCTAssertEqual(store.composing?.draft.bcc, "boss@example.com", "the Bcc comes back with the draft")
    }

    func testReopeningADraftKeepsBoldAndLinks() throws {
        var d = draft("x"); d.body = "This is **important**, see [the plan](https://example.com/plan)"; d.messageId = "<d2@x>"
        var m = messageFromRaw(Data(buildRaw(d).utf8), uid: 2, flags: [], account: me, inInbox: false)
        m.labelIds = ["DRAFT"]
        store.messages = [m.key: m]
        store.openDraft(try XCTUnwrap(store.allConversations.first))
        let body = store.composing?.draft.body ?? ""
        XCTAssertTrue(body.contains("**important**"), "bold survives: \(body)")
        XCTAssertTrue(body.contains("[the plan](https://example.com/plan)"), "the link survives: \(body)")
    }

    // MARK: Accounts and calendar

    func testSigningOutForgetsRepliesWrittenForThatAccount() throws {
        var s = SavedState(); s.accounts = [me]
        s.readyDrafts = [me + "|t": ReadyDraft(messageId: "m", text: "Private reply", why: [], written: .now)]
        s.packageAIRead = [me + "|m"]
        s.forget(me)
        let json = String(data: try JSONEncoder().encode(s), encoding: .utf8)!
        XCTAssertFalse(json.contains("Private reply"), "the reply Keymail wrote is gone")
        XCTAssertFalse(json.contains(me), "and nothing else names the account")
    }

    /// The link between an event and its email was only refreshed when the number of emails changed.
    func testAnInviteThatReplacesAnotherEmailLinksToItsEvent() throws {
        let invite = try XCTUnwrap(store.demoMessages(me).first { $0.calendar != nil }), uid = try XCTUnwrap(invite.calendar.flatMap(parseInvite)?.uid)
        let old = Message(id: "old", threadId: "old", account: me, from: "Ann <ann@example.com>", labelIds: ["INBOX"], text: "x")
        store.messages = [old.key: old]
        XCTAssertNil(store.inviteIndex[uid])
        store.messages = [invite.key: invite]   // one email left, one arrived
        XCTAssertNotNil(store.inviteIndex[uid], "the event finds its email")
    }
}

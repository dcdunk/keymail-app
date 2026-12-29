import XCTest
import AppKit
import SwiftUI
import Combine
import EmailCore
@testable import Email

/// Opening emails back to back, and answering an invite, froze the app with the spinning wheel: every redraw re-read the
/// addresses of every email in the mailbox. Draws the real window over a full mailbox and times the main thread.
@MainActor
final class ResponsivenessTests: XCTestCase {
    let me = "you@gmail.com"
    var store: AppStore!

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)   // never takes focus from whoever is using this Mac
        reset()
        UserDefaults.standard.set("split", forKey: "inboxLayout")
        UserDefaults.standard.set(true, forKey: "contextPinned")
        UserDefaults.standard.set(false, forKey: "splitImportance")
        store = AppStore()
        store.state = SavedState(); store.state.accounts = [me]; store.state.onboarded = true
        store.messages = [:]
    }
    override func tearDown() async throws { store.selectedID = nil; reset() }
    func reset() { UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "xctest") }
    func pump(_ s: Double) { RunLoop.main.run(until: Date().addingTimeInterval(s)) }

    func fillMailbox() {
        var all: [String: Message] = [:]
        for i in 0..<3000 {
            let m = Message(id: "m\(i)", threadId: "t\(i)", account: me, from: "Person \(i % 400) <p\(i % 400)@corp\(i % 60).com>",
                            to: "\(me), Other \(i) <o\(i)@x.com>",
                            cc: (0..<10).map { "Teammate \($0) <team\($0).\(i)@z.com>" }.joined(separator: ", "),   // work threads carry a crowd
                            subject: "Subject \(i)", snippet: "Preview \(i)", date: Date().addingTimeInterval(-Double(i) * 1800),
                            labelIds: i < 150 ? ["INBOX", "UNREAD"] : ["CATEGORY_UPDATES"], html: "<p>Hello \(i)</p>")
            all[m.key] = m
        }
        for m in store.demoMessages(me) where m.calendar != nil { all[m.key] = m }
        store.messages = all
        store.goTab(inboxTab)
    }

    func testFastClicksAndAnsweringAnInviteDoNotFreeze() throws {
        fillMailbox()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1500, height: 900), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: RootView().environmentObject(store).environmentObject(store.calendar))
        win.contentView!.layoutSubtreeIfNeeded()   // laid out but never put on screen: even an invisible window slowed the whole Mac
        defer { win.close() }
        pump(1)
        func stuck(_ change: () -> Void) -> Double {
            let t = DispatchTime.now().uptimeNanoseconds
            change(); win.contentView!.layoutSubtreeIfNeeded(); pump(0.001)
            return Double(DispatchTime.now().uptimeNanoseconds - t) / 1e6
        }
        let clicks = store.visible.filter { $0.latest.calendar == nil }.prefix(12).map { c in stuck { store.open(c) } }.sorted()

        let c = try XCTUnwrap(store.allConversations.first { $0.latest.calendar != nil }, "the sample inbox has an invite")
        let inv = try XCTUnwrap(c.latest.calendar.flatMap(parseInvite))
        store.open(c); pump(0.5)
        var answer = stuck { store.respondToInvite(inv, .accepted, message: c.latest) }
        for _ in 0..<50 where store.inviteSending != nil { answer += stuck {} }
        XCTAssertEqual(store.inviteAnswers[inv.uid], .accepted, "and the answer went through")

        print("responsiveness: click \(clicks.map { Int($0) }) ms, invite answer \(Int(answer)) ms")
        XCTAssertLessThan(clicks[clicks.count / 2], 250, "ms stuck per email opened (typical)")
        XCTAssertLessThan(answer, 400, "ms stuck answering an invite")
    }

    /// Gmail answers every opened email with a copy of its thread, nearly always the one already here.
    func testMailThatIsAlreadyHereChangesNothing() {
        let a = Message(id: "a", threadId: "t", account: me, from: "Ann <ann@x.com>", labelIds: ["INBOX"], text: "one")
        let b = Message(id: "b", threadId: "t", account: me, from: "Bob <bob@x.com>", labelIds: ["INBOX"], text: "two")
        store.keep([a], asked: Date())
        XCTAssertEqual(store.messages[a.key], a, "a new email arrives")
        var changes = 0
        let watch = store.$messages.dropFirst().sink { _ in changes += 1 }
        defer { watch.cancel() }
        store.keep([a], asked: Date())
        store.setLabels(["INBOX"], on: a)
        XCTAssertEqual(changes, 0, "same mail, same flags: nothing redraws")

        var edited = a; edited.text = "edited"
        store.keep([edited, b], asked: Date())
        XCTAssertEqual(changes, 1, "a whole thread is one change")
        XCTAssertEqual(store.messages[a.key]?.text, "edited"); XCTAssertEqual(store.messages[b.key], b)
        store.setLabels(["INBOX", "UNREAD"], on: edited)
        XCTAssertEqual(store.allConversations.first?.isUnread, true, "marked unread on another device still shows here")
    }
}

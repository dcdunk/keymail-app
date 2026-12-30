import XCTest
import AppKit
import SwiftUI
import EmailCore
import UniformTypeIdentifiers
@testable import Email

/// BULLETPROOF: the flows that must never break. Every change must keep these green (./build.sh runs them, and the
/// pre-push hook refuses to push if they fail). If you add a keyboard command, add it here.
///  1. Send and receive email.
///  2. Every keyboard command and the mouse actions on rows work.
///  3. ⌘K puts the cursor straight into the palette's text box.
///  4. The calendar: G C / G I and the top-bar button switch views, and every calendar key works.
///  5. Clean up senders and Insights open from ⌘K, and their keys work; ready drafts send, edit and go away.
///  6. Packages opens from ⌘K and G P (from the inbox, the calendar and the other tools), and every Packages key works,
///     including refreshing, adding and editing a package.
/// Runs against an isolated store (temp folder, throwaway Keymail key; see AppFlavor.isTesting), never real mail.
@MainActor
final class CoreFlowsTests: XCTestCase {
    let me = "you@gmail.com"
    var store: AppStore!

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)   // never takes focus from whoever is using this Mac
        UserDefaults.standard.removePersistentDomain(forName: Bundle.main.bundleIdentifier ?? "xctest")
        store = AppStore()
        store.messages = [:]
        store.agentPlans = [:]   // plans are saved to disk; don't carry one test's into the next
        store.state = SavedState()
        store.state.accounts = [me]; store.state.onboarded = true
        store.state.undoSendSeconds = 5
        for m in store.demoMessages(me) { store.messages[m.key] = m }
        store.goTab(store.shownTabs.first ?? "")
        store.selectedID = store.visible.first?.id
    }

    func testTopBarButtonsCanBeHiddenAndShownFromPalette() {
        XCTAssertTrue(AppStore.topBarButtons.allSatisfy(store.showsTopBarButton))
        func run(_ t: String) { store.commands.first { $0.title == t }!.run() }
        run("Top bar: hide Search")
        XCTAssertFalse(store.showsTopBarButton("Search"))
        XCTAssertTrue(store.commands.contains { $0.title == "Top bar: show Search" })
        run("Top bar: show Search")
        XCTAssertTrue(store.showsTopBarButton("Search"))
        run("Top bar: hide Packages")
        XCTAssertFalse(store.showsTopBarButton("Packages"))
    }

    // MARK: Keyboard

    @discardableResult
    func press(_ ch: String, code: UInt16 = 0, _ mods: NSEvent.ModifierFlags = []) -> Bool {
        let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0, windowNumber: 0, context: nil,
                                 characters: ch, charactersIgnoringModifiers: ch, isARepeat: false, keyCode: code)!
        return store.handleKey(e)
    }
    func resetUI() {
        store.composing = nil; store.paletteOpen = false; store.searchOpen = false; store.closePopup()
        store.closeCalendar(); store.closeTool()
        store.sidebarOpen = false
        store.threadOpen = false; store.folder = nil; store.searchResults = nil; store.summary = nil
        store.goTab(store.shownTabs.first ?? ""); store.selectedID = store.visible.first?.id
    }

    func testNextAndPreviousEmail() {
        let v = store.visible
        XCTAssertGreaterThan(v.count, 2, "the inbox needs several emails for this test")
        store.selectedID = v[0].id
        press("j", code: 38); XCTAssertEqual(store.selectedID, v[1].id, "J moves down")
        press("", code: 125); XCTAssertEqual(store.selectedID, v[2].id, "↓ moves down")
        press("k", code: 40); XCTAssertEqual(store.selectedID, v[1].id, "K moves up")
        press("", code: 126); XCTAssertEqual(store.selectedID, v[0].id, "↑ moves up")
    }

    func testOpenAndCloseEmail() {
        press("\r", code: 36); XCTAssertTrue(store.threadOpen, "Return opens the email")
        press("\u{1b}", code: 53); XCTAssertFalse(store.threadOpen, "Esc goes back")
        press("o", code: 31); XCTAssertTrue(store.threadOpen, "O opens the email")
    }

    func testDoneAndUndo() {
        let c = store.selected!
        press("e", code: 14)
        XCTAssertFalse(store.allConversations.first { $0.id == c.id }!.inInbox, "E marks done (archives)")
        XCTAssertNotEqual(store.selectedID, c.id, "the next email is selected")
        press("z", code: 6, .command)
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }!.inInbox, "⌘Z puts it back")
    }

    func testTrashAndUndo() {
        let c = store.selected!
        press("#", code: 20, .shift)
        XCTAssertNil(store.allConversations.first { $0.id == c.id }, "# trashes")
        press("z", code: 6, .command)
        XCTAssertNotNil(store.allConversations.first { $0.id == c.id }, "⌘Z restores from trash")
    }

    func conv(_ id: String) -> Conversation? { store.allConversations.first { $0.id == id } }

    func testUndoingADeleteBringsItBackWhereItWas() {
        let c = store.selected!
        press("#", code: 20, .shift)
        press("z", code: 6, .command)
        XCTAssertEqual(conv(c.id)?.inInbox, true, "deleted from the inbox: ⌘Z puts it back in the inbox")
        XCTAssertEqual(conv(c.id)?.labels.contains("TRASH"), false)
        XCTAssertEqual(store.banner, "Restored from Trash.")
        // Deleted from Done: ⌘Z puts it back in Done, not the inbox.
        store.selectedID = c.id; press("e", code: 14)
        store.selectedID = c.id; press("#", code: 20, .shift)
        XCTAssertNil(conv(c.id))
        press("z", code: 6, .command)
        XCTAssertEqual(conv(c.id)?.inInbox, false, "back in Done")
    }

    func testGmailUndoPutsTheInboxLabelBack() {
        // Gmail drops INBOX when it trashes a thread, and untrash alone doesn't add it back (the email vanished into All Mail).
        let t = AppStore.gmailRestore(from: .trash, toInbox: true)
        XCTAssertTrue(t.untrash); XCTAssertEqual(t.add, ["INBOX"])
        XCTAssertEqual(AppStore.gmailRestore(from: .trash, toInbox: false).add, [], "deleted from Done: back to Done")
        let j = AppStore.gmailRestore(from: .junk, toInbox: true)
        XCTAssertFalse(j.untrash); XCTAssertEqual(j.add, ["INBOX"]); XCTAssertEqual(j.remove, ["SPAM"])
        XCTAssertEqual(AppStore.gmailRestore(from: .done, toInbox: true).add, ["INBOX"])
    }

    func testServerCallsForOneEmailRunInOrder() async {
        // ⌘Z right after # must reach the server after the delete, or the delete wins.
        var order: [String] = []
        store.serially("x") { try? await Task.sleep(nanoseconds: 50_000_000); order.append("trash") }
        store.serially("x") { order.append("undo") }
        await store.serverWork["x"]?.value
        XCTAssertEqual(order, ["trash", "undo"])
    }

    func testMoveToInboxFromTrashAndDone() {
        let c = store.selected!
        for m in c.messages { store.messages[m.key]?.labelIds = m.labelIds.filter { $0 != "INBOX" } + ["TRASH"] }
        let menu = store.conversationEntries(conv(c.id)!)
        XCTAssertTrue(menu.first { $0.title == "Move to" }?.submenu?.contains { $0.title == "Inbox" } == true)
        XCTAssertTrue(store.drop(c.id, on: "Inbox"))
        XCTAssertEqual(conv(c.id)?.inInbox, true, "Move to Inbox from Trash")
        XCTAssertEqual(conv(c.id)?.labels.contains("TRASH"), false, "and out of Trash, or Gmail keeps it there")
        store.selectedID = c.id; press("e", code: 14)
        XCTAssertTrue(store.drop(c.id, on: "Inbox"))
        XCTAssertEqual(conv(c.id)?.inInbox, true, "Move to Inbox from Done")
    }

    func testDeletingWhatsAlreadyInTrashSaysSo() {
        let c = store.selected!
        for m in c.messages { store.messages[m.key]?.labelIds = m.labelIds.filter { $0 != "INBOX" } + ["TRASH"] }
        store.undoStack.removeAll()
        store.trash()
        XCTAssertEqual(store.banner, "That email is already in Trash.")
        XCTAssertTrue(store.undoStack.isEmpty, "nothing for ⌘Z to push into the inbox")
        XCTAssertNotNil(conv(c.id), "still in Trash")
    }

    func testSearchResultsStayWhileOnScreen() throws {
        // An old archived email found by search used to be tidied out of the cache ~15s later and vanish from the results.
        var old = try XCTUnwrap(store.messages.values.first)
        old.id = "old-1"; old.threadId = "old-t"; old.labelIds = []; old.date = Date(timeIntervalSinceNow: -400 * 86400)
        store.messages[old.key] = old
        store.searchResults = [me + "|old-t"]
        store.pruneCache()
        XCTAssertNotNil(store.messages[old.key], "kept while the search is on screen")
        XCTAssertTrue(store.visible.contains { $0.id == me + "|old-t" })
        store.clearSearch()
        store.pruneCache()
        XCTAssertNil(store.messages[old.key], "tidied once the search is closed")
    }

    func testDeletingAnInboxEmailWhoseOlderReplyIsInTrash() throws {
        // Apple's emails share one thread: an earlier one in Trash made # refuse the new inbox one ("already in Trash").
        for bin in ["TRASH", "SPAM"] {
            resetUI()
            let c = try XCTUnwrap(store.selected)
            var old = c.latest; old.id = "old-\(bin)"; old.labelIds = [bin]; old.date = c.latest.date.addingTimeInterval(-86400)
            store.messages[old.key] = old
            XCTAssertEqual(conv(c.id)?.inTrash, false); XCTAssertEqual(conv(c.id)?.inSpam, false)
            if bin == "TRASH" { press("#", code: 20, .shift) } else { press("!", code: 18, .shift) }
            XCTAssertNil(conv(c.id), "\(bin): the inbox email goes, not 'already there'")
            press("z", code: 6, .command)
        }
    }

    func testShowMoreResultsAsksForTheNextPage() throws {
        store.search.words = "plan"; store.runSearch()
        XCTAssertEqual(store.searchLimit, AppStore.searchPage)
        let shown = try XCTUnwrap(store.searchResults)
        XCTAssertFalse(store.commands.contains { $0.title == "Show more results" }, "no full page yet: nothing to show more of")
        store.searchMayHaveMore = true   // a server answered with a full page
        let first = try XCTUnwrap(store.visible.first); store.selectedID = first.id
        let cmd = try XCTUnwrap(store.commands.first { $0.title == "Show more results" }, "in the ⌘K palette")
        cmd.run()
        XCTAssertEqual(store.searchLimit, AppStore.searchPage * 2, "asks for 50 more")
        XCTAssertEqual(store.selectedID, first.id, "keeps your place")
        XCTAssertTrue(shown.isSubset(of: store.searchResults ?? []), "what was shown stays while more load")
        store.clearSearch()
        XCTAssertFalse(store.searchMayHaveMore)
        XCTAssertFalse(store.commands.contains { $0.title == "Show more results" })
    }

    func testJunkAndUndo() {
        let c = store.selected!
        press("!", code: 18, .shift)
        XCTAssertNil(store.allConversations.first { $0.id == c.id }, "! marks it as junk: out of the inbox")
        XCTAssertEqual(store.banner, "Marked as junk. ⌘Z to undo.")
        press("z", code: 6, .command)
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }?.inInbox == true, "⌘Z puts it back in the inbox")
        XCTAssertTrue(store.commands.map(\.title).contains("Mark as junk"), "in the ⌘K palette")
        let menu = store.conversationEntries(c)
        XCTAssertTrue(menu.contains { $0.title == "Mark as junk" }, "in the right-click menu")
        XCTAssertTrue(menu.first { $0.title == "Move to" }?.submenu?.contains { $0.title == "Spam" } == true, "and under Move to")
        XCTAssertTrue(store.acceptsDrop("Spam"))
        XCTAssertTrue(store.drop(c.id, on: "Spam"))
        XCTAssertNil(store.allConversations.first { $0.id == c.id }, "dropped on Spam: junked")
    }

    func testNotJunkReturnsToInbox() {
        let c = store.selected!
        func putInSpam() {
            for m in c.messages { store.messages[m.key]?.labelIds = ["SPAM"] }
            store.folder = "Spam"; store.searchResults = [c.id]; store.selectedID = c.id
        }
        func assertBackInInbox(_ how: String) {
            let back = store.allConversations.first { $0.id == c.id }
            XCTAssertTrue(back?.inInbox == true, "\(how): back in the inbox")
            XCTAssertFalse(back?.labels.contains("SPAM") == true, "\(how): no longer spam")
            XCTAssertFalse(store.visible.contains { $0.id == c.id }, "\(how): gone from the Spam list")
            XCTAssertEqual(store.banner, "Not junk. Moved back to inbox.", how)
        }

        putInSpam()
        let titles = store.commands.map(\.title)
        XCTAssertTrue(titles.contains("Not junk"), "in the ⌘K palette")
        XCTAssertFalse(titles.contains("Mark as junk"), "spam can't be junked twice")
        let menu = store.conversationEntries(store.selected!)
        XCTAssertFalse(menu.contains { $0.title == "Mark as junk" })
        let moves = menu.first { $0.title == "Move to" }?.submenu ?? []
        XCTAssertTrue(moves.contains { $0.title == "Inbox" }, "Move to offers the inbox")
        XCTAssertFalse(moves.contains { $0.title == "Spam" }, "and not the folder it's already in")

        press("!", code: 18, .shift)
        assertBackInInbox("the ! key")

        putInSpam()
        store.commands.first { $0.title == "Not junk" }!.run()
        assertBackInInbox("the palette")

        putInSpam()
        store.conversationEntries(store.selected!).first { $0.title == "Not junk" }!.action()
        assertBackInInbox("the right-click menu")

        putInSpam()
        XCTAssertTrue(store.drop(c.id, on: "Inbox"))
        assertBackInInbox("dragging to Inbox")

        // Spam dropped on Spam stays spam: the junk action must not flip it back out.
        for m in c.messages { store.messages[m.key]?.labelIds = ["SPAM"] }
        store.drop(c.id, on: "Spam")
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }?.labels.contains("SPAM") == true)

        // Only what was in Spam moves: your sent reply in the same thread doesn't land in the inbox.
        resetUI()
        var sent = c.messages[0]; sent.id = "sent-copy"; sent.labelIds = ["SENT"]; sent.date = .distantPast
        store.messages[sent.key] = sent
        putInSpam()
        store.markNotJunk()
        XCTAssertEqual(store.messages[sent.key]?.labelIds, ["SENT"])
    }

    func testStarAndUnread() {
        let id = store.selectedID!
        let starred = store.selected!.isStarred, unread = store.selected!.isUnread
        press("s", code: 1); XCTAssertNotEqual(store.allConversations.first { $0.id == id }!.isStarred, starred, "S stars")
        press("u", code: 32); XCTAssertNotEqual(store.allConversations.first { $0.id == id }!.isUnread, unread, "U toggles unread")
    }

    func testComposeReplyReplyAllForward() {
        press("c", code: 8); XCTAssertNotNil(store.composing, "C composes"); resetUI()
        let subject = store.selected!.latest.subject
        press("r", code: 15); XCTAssertEqual(store.composing?.draft.subject.hasPrefix("Re:"), true, "R replies"); resetUI()
        press("a", code: 0); XCTAssertNotNil(store.composing, "A replies all"); resetUI()
        press("f", code: 3); XCTAssertEqual(store.composing?.draft.subject, "Fwd: \(subject)", "F forwards")
    }

    func testSearchRemindLabelPaletteAndGoTo() {
        press("/", code: 44); XCTAssertTrue(store.searchOpen, "/ opens search"); resetUI()
        press("h", code: 4); XCTAssertTrue(store.paletteOpen && store.paletteText.contains("remind"), "H opens Remind me"); resetUI()
        press("l", code: 37); XCTAssertTrue(store.paletteOpen && store.paletteText == "label", "L opens Label in the palette"); resetUI()
        press("k", code: 40, .command); XCTAssertTrue(store.paletteOpen, "⌘K opens the palette")
        press("k", code: 40, .command); XCTAssertFalse(store.paletteOpen, "⌘K closes it"); resetUI()
        press("g", code: 5); press("s", code: 1); XCTAssertEqual(store.folder, "Starred", "G then S goes to Starred")
    }

    func testTabSwitchesSplitAndAccountShortcuts() {
        let tabs = store.shownTabs
        if tabs.count > 1 { press("\t", code: 48); XCTAssertEqual(store.tabName, tabs[1], "Tab goes to the next split") }
        store.state.accounts.append("other@gmail.com")
        press("2", code: 19, .command); XCTAssertEqual(store.state.activeAccount, "other@gmail.com", "⌘2 switches account")
        press("0", code: 29, .command); XCTAssertNil(store.state.activeAccount, "⌘0 shows all accounts")
    }

    /// Fails when a command is added to Hotkeys without wiring it into the keyboard handler.
    func testEveryHotkeyIsHandled() {
        // B (calendar) and I (summarize) start outside work: Calendar permission and the AI app. They're checked as palette commands below.
        for (key, title) in Hotkeys.commands where !["b", "i"].contains(key) {
            resetUI()
            XCTAssertTrue(press(key), "\(title) (\(key)) isn't handled")
        }
        resetUI()
        let titles = store.commands.map(\.title)
        XCTAssertTrue(titles.contains("Create calendar event from email"))
        XCTAssertTrue(titles.contains { $0.hasPrefix("Summarize thread") })
    }

    func testRemappedKeyRunsTheCommandAndTheOldKeyDoesNot() {
        UserDefaults.standard.set("n", forKey: "hotkey.c")
        defer { UserDefaults.standard.removeObject(forKey: "hotkey.c") }
        press("c", code: 8); XCTAssertNil(store.composing, "the old key is free")
        press("n", code: 45); XCTAssertNotNil(store.composing, "the new key composes")
    }

    /// ⌘K must put the cursor in the palette's text box: typing right away has to land there, no click needed.
    func testCommandKPutsCursorInPaletteBox() {
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: PaletteHost().environmentObject(store)) // palette pops in over a live window, like MainView
        win.contentView!.layoutSubtreeIfNeeded()   // laid out but never put on screen
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        press("k", code: 40, .command); XCTAssertTrue(store.paletteOpen)
        RunLoop.main.run(until: Date().addingTimeInterval(0.4))
        XCTAssertTrue(win.firstResponder is NSTextView, "⌘K palette text box has the keyboard focus")
        win.close(); resetUI()
    }

    func testPaletteRunsWhatYouPick() {
        let id = store.selectedID!
        store.openPalette("mark done")
        XCTAssertEqual(store.filteredCommands.first?.title, "Mark done")
        press("\r", code: 36)
        XCTAssertFalse(store.allConversations.first { $0.id == id }!.inInbox, "Return runs the picked command")
    }

    func testPaletteShowsFreezeLog() {
        let log = FreezeRecorder.shared.log
        try? FileManager.default.removeItem(at: log)
        store.commands.first { $0.title == "Show freeze log" }!.run()
        XCTAssertEqual(store.banner, "No freezes recorded on this Mac.")
        store.banner = nil
        FileManager.default.createFile(atPath: log.path, contents: Data("x\n".utf8))
        defer { try? FileManager.default.removeItem(at: log) }
        store.commands.first { $0.title == "Show freeze log" }!.run()
        XCTAssertNil(store.banner, "with a log, it opens Finder instead of saying there's nothing")
    }

    // MARK: Mouse (row buttons and menus call these same store actions)

    func testRowButtonsActOnThatRowNotTheSelection() {
        let v = store.visible
        store.selectedID = v[0].id
        store.act(on: v[2]) { store.markDone() }
        XCTAssertFalse(store.allConversations.first { $0.id == v[2].id }!.inInbox, "the clicked row is done")
        XCTAssertTrue(store.allConversations.first { $0.id == v[0].id }!.inInbox, "the selected row is untouched")
        store.open(v[1]); XCTAssertTrue(store.threadOpen); XCTAssertEqual(store.selectedID, v[1].id, "clicking a row opens it")
    }

    // MARK: Formatting in a draft (bold, italic, links; issue #13)

    func testDraftBoldItalicAndLinkKeys() {
        var body = "Hi Bob see the plan"
        let fmt = BodyFormatter()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: ComposeBody(text: Binding(get: { body }, set: { body = $0 }), fmt: fmt).frame(width: 560, height: 300))
        win.contentView!.layoutSubtreeIfNeeded()   // laid out but never put on screen
        defer { win.close(); resetUI() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let tv = try! XCTUnwrap(fmt.textView)
        XCTAssertEqual(tv.string, "Hi Bob see the plan")
        win.makeFirstResponder(tv)
        @discardableResult func cmd(_ c: String) -> Bool {
            tv.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0,
                windowNumber: win.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: 0)!)
        }

        // ⌘K inside a draft is for links; it must not open the palette over it.
        store.composing = ComposeModel(draft: Draft(from: me), context: nil)
        XCTAssertFalse(press("k", code: 40, .command)); XCTAssertFalse(store.paletteOpen)

        tv.setSelectedRange(NSRange(location: 3, length: 3))   // "Bob"
        XCTAssertTrue(fmt.hasSelection, "selecting text shows the format bar")
        XCTAssertTrue(cmd("b")); XCTAssertEqual(body, "Hi **Bob** see the plan")
        XCTAssertTrue(cmd("i")); XCTAssertEqual(body, "Hi ***Bob*** see the plan")
        cmd("b"); cmd("i"); XCTAssertEqual(body, "Hi Bob see the plan", "pressing again turns it off")

        tv.setSelectedRange(NSRange(location: 11, length: 8))  // "the plan"
        XCTAssertTrue(cmd("k")); XCTAssertEqual(fmt.link?.text, "the plan", "⌘K opens the link card with the selected words")
        fmt.applyLink(text: "our plan", url: "x.com/p")
        XCTAssertEqual(body, "Hi Bob see [our plan](https://x.com/p)", "custom text, and https:// added")
        XCTAssertNil(fmt.link)

        tv.setSelectedRange(NSRange(location: 13, length: 0))  // caret inside the link
        cmd("k")
        XCTAssertEqual(fmt.link?.url, "https://x.com/p"); XCTAssertEqual(fmt.link?.existing, true, "⌘K on a link edits it")
        fmt.removeLink(); XCTAssertEqual(body, "Hi Bob see our plan")

        // Text written by AI, a snippet or an agent shows formatted.
        fmt.show("**Thanks** [Maya](mailto:maya@x.com)")
        XCTAssertEqual(tv.string, "Thanks Maya"); XCTAssertEqual(fmt.markup(), "**Thanks** [Maya](mailto:maya@x.com)")
    }

    // MARK: Lists and indents in a draft (issue #14)

    func testDraftListKeysTabAndReturn() {
        var body = "milk\neggs"
        let fmt = BodyFormatter()
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 600, height: 400), styleMask: [.titled], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.contentView = NSHostingView(rootView: ComposeBody(text: Binding(get: { body }, set: { body = $0 }), fmt: fmt).frame(width: 560, height: 300))
        win.contentView!.layoutSubtreeIfNeeded()   // laid out but never put on screen
        defer { win.close(); resetUI() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.2))
        let tv = try! XCTUnwrap(fmt.textView)
        win.makeFirstResponder(tv)
        @discardableResult func key(_ c: String, code: UInt16, _ mods: NSEvent.ModifierFlags = .command) -> Bool {
            tv.performKeyEquivalent(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: mods, timestamp: 0,
                windowNumber: win.windowNumber, context: nil, characters: c, charactersIgnoringModifiers: c, isARepeat: false, keyCode: code)!)
        }

        tv.setSelectedRange(NSRange(location: 0, length: 9))
        XCTAssertTrue(key("*", code: 28, [.command, .shift])); XCTAssertEqual(body, "• milk\n• eggs", "⇧⌘8 bullets the selected lines")
        XCTAssertTrue(key("&", code: 26, [.command, .shift])); XCTAssertEqual(body, "1. milk\n2. eggs", "⇧⌘7 numbers them")
        key("&", code: 26, [.command, .shift]); XCTAssertEqual(body, "milk\neggs", "pressing again turns them off")
        key("*", code: 28, [.command, .shift])

        // Return continues the list; Tab and ⇧Tab move an item in and out; Return on an empty item ends the list.
        tv.setSelectedRange(NSRange(location: (body as NSString).length, length: 0))
        tv.insertNewline(nil); XCTAssertEqual(body, "• milk\n• eggs\n• ")
        tv.insertTab(nil); XCTAssertEqual(body, "• milk\n• eggs\n\t• ")
        tv.insertText("oat", replacementRange: tv.selectedRange()); XCTAssertEqual(body, "• milk\n• eggs\n\t• oat")
        tv.insertBacktab(nil); XCTAssertEqual(body, "• milk\n• eggs\n• oat")
        XCTAssertTrue(key("]", code: 30)); XCTAssertEqual(body, "• milk\n• eggs\n\t• oat", "⌘] indents")
        XCTAssertTrue(key("[", code: 33)); XCTAssertEqual(body, "• milk\n• eggs\n• oat", "⌘[ outdents")
        // Each real keypress is its own event, so its own undo group; let the run loop turn between them like typing does.
        func nextEvent() { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        nextEvent(); tv.insertNewline(nil); nextEvent(); tv.insertNewline(nil); XCTAssertEqual(body, "• milk\n• eggs\n• oat\n", "an empty item ends the list")
        nextEvent(); tv.undoManager?.undo(); XCTAssertEqual(body, "• milk\n• eggs\n• oat\n• ", "undo puts the bullet back in one step")
        tv.undoManager?.redo(); XCTAssertEqual(body, "• milk\n• eggs\n• oat\n", "redo updates the draft too")
        tv.undoManager?.undo(); XCTAssertEqual(body, "• milk\n• eggs\n• oat\n• ")
        tv.setSelectedRange(NSRange(location: (body as NSString).length, length: 0))
        tv.deleteBackward(nil); XCTAssertEqual(body, "• milk\n• eggs\n• oat\n", "Delete after a bullet removes it")

        // "- " starts a list; Tab outside a list still types a tab.
        tv.insertText("-", replacementRange: tv.selectedRange()); tv.insertText(" ", replacementRange: tv.selectedRange())
        XCTAssertEqual(body, "• milk\n• eggs\n• oat\n• ")
        fmt.show("note"); tv.setSelectedRange(NSRange(location: 4, length: 0))
        tv.insertTab(nil); XCTAssertEqual(tv.string, "note\t")

        // Bold survives being bulleted.
        fmt.show("**big** day"); tv.setSelectedRange(NSRange(location: 0, length: 0))
        key("*", code: 28, [.command, .shift]); XCTAssertEqual(body, "• **big** day")

        // Select text, right-click: the format menu, and its items work.
        fmt.show("Hi Bob"); tv.setSelectedRange(NSRange(location: 3, length: 3))
        let click = NSEvent.mouseEvent(with: .rightMouseDown, location: .zero, modifierFlags: [], timestamp: 0,
                                       windowNumber: win.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
        let menu = try! XCTUnwrap(tv.menu(for: click))
        XCTAssertEqual(menu.items.prefix(8).map(\.title), ["Bold", "Italic", "Add Link…", "", "Bulleted List", "Numbered List", "Indent", "Outdent"])
        func choose(_ t: String) { let i = menu.items.first { $0.title == t }!; _ = (i.target as AnyObject).perform(i.action) }
        choose("Bold"); XCTAssertEqual(body, "Hi **Bob**", "right-click Bold formats the selection")
        choose("Bulleted List"); XCTAssertEqual(body, "• Hi **Bob**")
    }

    /// Typing a name in To/Cc/Bcc: Tab moves through the people suggested (and wraps), Return adds the highlighted one.
    func testRecipientTabCyclesSuggestionsAndReturnAddsTheHighlightedOne() {
        let ann = Address(name: "Ann Lee", email: "ann@x.com"), andy = Address(name: "Andy Roe", email: "andy@y.com")
        var pick = 0
        for want in [1, 0, 1] {
            let r = recipientKey(.tab, field: "an", suggestions: [ann, andy], pick: pick)
            XCTAssertEqual(r?.field, "an", "Tab doesn't add anyone"); XCTAssertEqual(r?.pick, want); pick = r?.pick ?? 0
        }
        XCTAssertEqual(recipientKey(.enter, field: "sam@z.com, an", suggestions: [ann, andy], pick: pick)?.field,
                       "sam@z.com, Andy Roe <andy@y.com>, ", "Return adds the second person after tabbing to them")
        XCTAssertEqual(recipientKey(.enter, field: "an", suggestions: [ann, andy], pick: 0)?.field, "Ann Lee <ann@x.com>, ")
        XCTAssertNil(recipientKey(.tab, field: "zz", suggestions: [], pick: 0), "nothing suggested: Tab moves on as usual")
        XCTAssertNil(recipientKey(.enter, field: "zz", suggestions: [], pick: 0), "and Return turns what's typed into a chip")
    }

    func testFormattedDraftSendsAsHTMLWithTheLink() {
        var d = Draft(from: me); d.to = "maya@northwind.co"; d.subject = "Plan"; d.body = "See **this** [plan](https://x.com/p)."
        let raw = buildRaw(d)
        XCTAssertTrue(raw.contains("multipart/alternative"))
        let html = composeHTML(d)!
        XCTAssertTrue(html.contains("See <b>this</b> <a href=\"https://x.com/p\">plan</a>."))
        XCTAssertEqual(fullBody(d), "See this plan (https://x.com/p).")
    }

    // MARK: Send and receive

    func testSendWithUndoThenUndoBringsTheDraftBack() {
        var d = Draft(from: me); d.to = "maya@northwind.co"; d.subject = "Plan"; d.body = "Looks good."
        store.composing = ComposeModel(draft: d, context: nil)
        store.sendWithUndo(d, remindDays: nil)
        XCTAssertNil(store.composing, "compose closes on send")
        XCTAssertEqual(store.pendingSends.count, 1, "the send waits out the undo window")
        store.undo()
        XCTAssertTrue(store.pendingSends.isEmpty, "undo cancels the send")
        XCTAssertEqual(store.composing?.draft.body, "Looks good.", "and the draft comes back intact")
    }

    func testReplyStaysInTheConversation() {
        let c = store.allConversations.first { $0.messages.count > 1 }!
        store.selectedID = c.id
        store.reply(all: false)
        let d = store.composing!.draft
        XCTAssertEqual(d.inReplyTo, c.latest.messageIdHeader, "In-Reply-To points at the latest message")
        XCTAssertTrue(d.references.contains(c.latest.messageIdHeader), "References carries the thread")
        let raw = buildRaw(d)
        XCTAssertTrue(raw.contains("In-Reply-To: \(c.latest.messageIdHeader)"), "the sent email carries the threading headers")
        XCTAssertTrue(raw.contains("To: "), "and a recipient")
    }

    func testReplyAndForwardAnEarlierEmailInTheThread() {
        let c = store.allConversations.first { $0.messages.count > 1 }!
        let older = c.messages.first { $0.id != c.latest.id && !$0.labelIds.contains("DRAFT") }!
        store.selectedID = c.id
        store.reply(all: false, to: older)
        XCTAssertEqual(store.composing?.draft.inReplyTo, older.messageIdHeader, "the reply answers the email you picked, not the newest")
        XCTAssertTrue(buildRaw(store.composing!.draft).contains("In-Reply-To: \(older.messageIdHeader)"))
        store.composing = nil
        store.forward(older)
        XCTAssertTrue(store.composing?.draft.quoted?.contains("From: \(older.from)\nDate: \(older.date)") ?? false, "forward carries the email you picked")
    }

    func testNamedFromAddressFindsItsAccount() {
        let a = store.state.accounts.first!
        XCTAssertEqual(store.account(for: "Danny Chait <\(a)>"), a, "a From with a name still belongs to its account")
        XCTAssertEqual(store.account(for: a.uppercased()), a)
    }

    func testAnAliasOnTwoAccountsSendsThroughTheOnePicked() {
        guard store.state.accounts.count >= 2 else { return }
        let a = store.state.accounts[0], b = store.state.accounts[1]
        store.state.aliases[a] = ["shared@alias.example"]; store.state.aliases[b] = ["shared@alias.example"]
        defer { store.state.aliases[a] = nil; store.state.aliases[b] = nil }
        let m = ComposeModel(draft: Draft(from: a, account: a), context: nil)
        store.changeFrom(m, to: "shared@alias.example", account: b)
        XCTAssertEqual(store.account(of: m.draft), b, "picked under the second account: saves and sends through it")
        store.changeFrom(m, to: "shared@alias.example", account: a)
        XCTAssertEqual(store.account(of: m.draft), a)
    }

    func testDroppingFilesOnComposeAttachesThem() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pdf = dir.appendingPathComponent("Invoice.pdf"), photo = dir.appendingPathComponent("photo.jpg")
        try Data("%PDF-1.4".utf8).write(to: pdf); try Data([0xFF, 0xD8, 0xFF]).write(to: photo)
        let folder = dir.appendingPathComponent("A folder"); try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        try Data("notes".utf8).write(to: folder.appendingPathComponent("notes.txt"))

        // What Finder puts on the drag: two files and a folder. The folder goes as a .zip, like Finder's Compress.
        let pb = NSPasteboard(name: .init("keymail-test-\(UUID().uuidString)")); defer { pb.releaseGlobally() }
        pb.clearContents(); pb.writeObjects([pdf, photo, folder] as [NSURL])
        let dropped = droppedFiles(pb)
        XCTAssertEqual(dropped.map(\.lastPathComponent), ["Invoice.pdf", "photo.jpg", "A folder"])

        // Dragged text is still just text, not an attachment.
        let text = NSPasteboard(name: .init("keymail-test-\(UUID().uuidString)")); defer { text.releaseGlobally() }
        text.clearContents(); text.setString("hello", forType: .string)
        XCTAssertTrue(droppedFiles(text).isEmpty)

        let m = ComposeModel(draft: Draft(from: me), context: nil)
        store.attach(dropped, to: m)
        XCTAssertEqual(m.draft.files.map(\.name), ["Invoice.pdf", "photo.jpg", "A folder.zip"], "dropped files become attachments")
        XCTAssertEqual(m.draft.files.map(\.mimeType), ["application/pdf", "image/jpeg", "application/zip"])
        XCTAssertEqual(m.draft.files.last?.data.prefix(2), Data("PK".utf8), "the folder really is a zip")
        XCTAssertNil(m.error)

        // Over the account's size limit: stops and says so, keeps what was already attached.
        let big = dir.appendingPathComponent("huge.mov"); try Data(count: 25_000_000).write(to: big)
        store.attach([big], to: m)
        XCTAssertEqual(m.draft.files.count, 3)
        XCTAssertTrue(m.error?.hasPrefix("Attachments are over") == true, m.error ?? "")
    }

    /// Every kind of file attaches: documents, media, archives, calendar files, unknown and extension-less files,
    /// and packages like a Pages document (a folder underneath, sent zipped).
    func testEveryKindOfFileAttaches() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let expected = ["Report.docx": "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
                        "Budget.xlsx": "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
                        "Deck.pptx": "application/vnd.openxmlformats-officedocument.presentationml.presentation",
                        "clip.mp4": "video/mp4", "song.mp3": "audio/mpeg", "IMG_1.heic": "image/heic", "logo.svg": "image/svg+xml",
                        "backup.zip": "application/zip", "invite.ics": "text/calendar", "data.csv": "text/csv",
                        "weird.xyz123": "application/octet-stream", "README": "application/octet-stream"]
        var urls: [URL] = []
        for name in expected.keys.sorted() { let u = dir.appendingPathComponent(name); try Data("x".utf8).write(to: u); urls.append(u) }
        let pages = dir.appendingPathComponent("Letter.pages")
        try FileManager.default.createDirectory(at: pages, withIntermediateDirectories: true)
        try Data("<xml/>".utf8).write(to: pages.appendingPathComponent("Index.xml"))
        urls.append(pages)

        let m = ComposeModel(draft: Draft(from: me), context: nil)
        store.attach(urls, to: m)
        XCTAssertNil(m.error)
        XCTAssertEqual(m.draft.files.count, expected.count + 1)
        for f in m.draft.files.dropLast() { XCTAssertEqual(f.mimeType, expected[f.name], f.name) }
        XCTAssertEqual(m.draft.files.last?.name, "Letter.pages.zip", "a Pages document goes zipped, like Finder's Compress")
        XCTAssertEqual(m.draft.files.last?.mimeType, "application/zip")
    }

    /// A picture dragged off a web page or out of Preview has no file behind it, only image data.
    func testDroppedPictureDataBecomesAnAttachment() throws {
        let img = NSImage(size: NSSize(width: 4, height: 4), flipped: false) { r in NSColor.red.setFill(); r.fill(); return true }
        let tiff = try XCTUnwrap(img.tiffRepresentation)
        let png = try XCTUnwrap(NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]))
        for (type, data) in [(NSPasteboard.PasteboardType.png, png), (.tiff, tiff)] {
            let pb = NSPasteboard(name: .init("keymail-test-\(UUID().uuidString)")); defer { pb.releaseGlobally() }
            pb.clearContents(); pb.setData(data, forType: type)
            let got = expectation(description: "saved")
            var urls: [URL] = []
            XCTAssertTrue(droppedPromisesAndImages(pb) { urls = $0; got.fulfill() })
            wait(for: [got], timeout: 5)
            let m = ComposeModel(draft: Draft(from: me), context: nil)
            store.attach(urls, to: m)
            XCTAssertEqual(m.draft.files.map(\.name), ["Image.png"], "\(type.rawValue) arrives as a PNG")
            XCTAssertEqual(m.draft.files.first?.mimeType, "image/png")
            XCTAssertNotNil(NSImage(data: m.draft.files.first?.data ?? Data()), "the attachment is a real picture")
        }
        // Plain dragged text is not an attachment.
        let text = NSPasteboard(name: .init("keymail-test-\(UUID().uuidString)")); defer { text.releaseGlobally() }
        text.clearContents(); text.setString("hello", forType: .string)
        XCTAssertFalse(droppedPromisesAndImages(text) { _ in XCTFail("text should not attach") })
    }

    /// Drops on the rest of the draft come through SwiftUI as item providers: files, folders and photos attach,
    /// keeping the name the other app gave them; dragged text doesn't.
    func testDroppedItemProvidersAttach() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let pdf = dir.appendingPathComponent("Lease.pdf"); try Data("%PDF-1.4".utf8).write(to: pdf)
        let file = try XCTUnwrap(NSItemProvider(contentsOf: pdf))
        let photo = NSItemProvider(item: Data([0xFF, 0xD8, 0xFF, 0xE0]) as NSData, typeIdentifier: UTType.jpeg.identifier)
        photo.suggestedName = "Beach"
        let text = NSItemProvider(object: "just words" as NSString)

        let got = expectation(description: "loaded")
        var urls: [URL] = []
        droppedProviders([file, photo, text]) { urls = $0; got.fulfill() }
        wait(for: [got], timeout: 5)
        let m = ComposeModel(draft: Draft(from: me), context: nil)
        store.attach(urls, to: m)
        XCTAssertEqual(Set(m.draft.files.map(\.name)), ["Lease.pdf", "Beach.jpeg"], "text isn't attached")
        XCTAssertEqual(Set(m.draft.files.map(\.mimeType)), ["application/pdf", "image/jpeg"])
    }

    func testUnreadOnlyKeepsTheOpenedEmailInPlace() {
        store.unreadOnly = true; defer { store.unreadOnly = false }
        let v = store.visible
        XCTAssertGreaterThanOrEqual(v.count, 2, "the sample inbox has unread mail")
        guard v.count >= 2 else { return }
        store.open(v[0])                                   // opening marks it read
        XCTAssertEqual(store.visible.first?.id, v[0].id, "the email you're reading keeps its row")
        press("j", code: 38)
        XCTAssertEqual(store.selectedID, v[1].id, "J goes to the next unread email, not past it")
    }

    func testDraggingAnEmailOntoSidebarFolders() {
        let c = store.allConversations.first { $0.inInbox && !$0.isStarred }!
        XCTAssertTrue(store.acceptsDrop("Done") && store.acceptsDrop("Trash") && store.acceptsDrop("Inbox") && store.acceptsDrop("Starred"))
        XCTAssertFalse(store.acceptsDrop("Sent"), "folders Keymail fills itself don't take drops")
        XCTAssertTrue(store.drop(c.id, on: "Starred"))
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }!.isStarred, "dropped on Starred: starred")
        XCTAssertTrue(store.drop(c.id, on: "Done"))
        XCTAssertFalse(store.allConversations.first { $0.id == c.id }!.inInbox, "dropped on Done: out of the inbox")
        XCTAssertTrue(store.drop(c.id, on: "Inbox"))
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }!.inInbox, "dropped on Inbox: back in")
        XCTAssertTrue(store.drop(c.id, on: "Trash"))
        XCTAssertNil(store.allConversations.first { $0.id == c.id }, "dropped on Trash: deleted")
        XCTAssertFalse(store.drop("no-such-email", on: "Done"))
    }

    func testRightClickMenuHasMoveTo() {
        let c = store.allConversations.first { $0.inInbox }!
        let move = store.conversationEntries(c).first { $0.title == "Move to" }
        XCTAssertNotNil(move, "right-click menu has Move to")
        let places = move?.submenu?.map(\.title) ?? []
        XCTAssertTrue(places.contains("Done") && places.contains("Trash"))
        XCTAssertFalse(places.contains("Inbox"), "an email already in the inbox isn't offered the inbox")
    }

    func testScheduledSendIsKept() {
        var d = Draft(from: me); d.to = "a@b.co"; d.subject = "Later"
        store.schedule(d, at: Date().addingTimeInterval(3600), remindDays: 2)
        XCTAssertEqual(store.state.scheduled.last?.draft.subject, "Later")
        XCTAssertEqual(store.state.scheduled.last?.remindDays, 2)
    }

    func testNewMailArrivesAtTheTopUnreadAndJoinsItsThread() {
        let thread = store.allConversations.first { $0.messages.count > 1 }!
        let before = thread.messages.count
        let fresh = Message(id: "new-1", threadId: thread.threadId, account: me, from: "Sam Okafor <sam@northwind.co>", to: me,
                            subject: "Re: \(thread.latest.subject)", snippet: "One more thing", date: Date().addingTimeInterval(60),
                            labelIds: ["INBOX", "UNREAD", "IMPORTANT"], messageIdHeader: "<new-1@x>", text: "One more thing")
        store.messages[fresh.key] = fresh
        let c = store.allConversations.first { $0.id == thread.id }!
        XCTAssertEqual(c.messages.count, before + 1, "a reply joins its conversation")
        XCTAssertTrue(c.isUnread, "and shows as unread")
        store.goTab(store.shownTabs.first ?? "")
        XCTAssertEqual(store.visible.first?.id, thread.id, "newest conversation is on top")
    }

    // MARK: Inbox modes

    func testSingleInboxShowsEverythingAndStillNavigates() {
        let inboxCount = store.allConversations.filter(\.inInbox).count
        store.setSplitImportance(false)
        defer { store.setSplitImportance(true) }
        XCTAssertEqual(store.shownTabs, [inboxTab], "one tab when Important and Other is off")
        XCTAssertEqual(store.visible.count, inboxCount, "every inbox conversation is in it")
        store.selectedID = store.visible[0].id
        press("j", code: 38); XCTAssertEqual(store.selectedID, store.visible[1].id, "J still works")
        XCTAssertFalse(store.commands.contains { $0.title.hasPrefix("Move to") }, "no Move to Important/Other in a single inbox")
        store.goTab(otherTab); store.goFolder("Inbox")
        XCTAssertEqual(store.tabName, inboxTab, "Go to Inbox lands on the one inbox, not an empty Important tab")
        XCTAssertEqual(AppStore().tabName, inboxTab, "and the app opens on it after a relaunch")
    }

    func testMovingImportanceMatchesTheRightMail() {
        let c = store.allConversations.first { $0.latest.from.contains("northwind.co") }!
        XCTAssertTrue(store.importanceKey("northwind.co", matches: c), "domain")
        XCTAssertTrue(store.importanceKey("maya@northwind.co", matches: store.allConversations.first { $0.messages[0].from.contains("maya@") }!), "sender")
        XCTAssertFalse(store.importanceKey("wind.co", matches: c), "a different domain that only ends the same way")
        XCTAssertTrue(store.importanceKey(c.id, matches: c)); XCTAssertFalse(store.importanceKey("x|y", matches: c))
        store.setImportance(c.id, important: false)
        XCTAssertTrue(store.tabMembers[otherTab]?.contains { $0.id == c.id } ?? false, "moved to Other")
    }

    // MARK: Finishing the last unread email

    func markAllRead(except keep: Set<String>) {
        for (k, m) in store.messages where !keep.contains(m.account + "|" + m.threadId) { store.messages[k]?.labelIds.removeAll { $0 == "UNREAD" } }
    }

    func testDoneOnTheLastUnreadEmailGoesBackToTheInbox() {
        let v = store.visible
        markAllRead(except: [v[0].id])
        store.selectedID = v[0].id; store.open(v[0])
        press("e", code: 14)
        XCTAssertFalse(store.threadOpen, "no unread left: back to the inbox")
    }

    func testDoneWithUnreadLeftOpensTheNextEmail() {
        let v = store.visible
        markAllRead(except: [v[0].id, v[2].id])
        store.selectedID = v[0].id; store.open(v[0])
        press("e", code: 14)
        XCTAssertTrue(store.threadOpen, "unread mail left: the next email opens")
    }

    func testTurningTheSettingOffKeepsOpeningTheNextEmail() {
        UserDefaults.standard.set(false, forKey: "backToInboxWhenDone")
        defer { UserDefaults.standard.removeObject(forKey: "backToInboxWhenDone") }
        let v = store.visible
        markAllRead(except: [v[0].id])
        store.selectedID = v[0].id; store.open(v[0])
        press("#", code: 20, .shift)
        XCTAssertTrue(store.threadOpen, "setting off: delete opens the next email as before")
    }

    /// Issue #4: mail you mark done must show in Done right away.
    func testDoneShowsJustArchivedMailRightAway() {
        let c = store.selected!
        press("e", code: 14)
        store.goFolder("Done")
        XCTAssertFalse(store.threadOpen, "Done leaves the open email at once")
        XCTAssertTrue(store.searchResults?.contains(c.id) ?? false, "the email you just marked done is listed")
        XCTAssertTrue(store.visible.contains { $0.id == c.id })
    }

    // MARK: Keyboard-only conversation actions

    func threadWithSeveral() -> Conversation {
        let c = store.allConversations.first { $0.messages.count > 2 }!
        store.selectedID = c.id; store.open(c); store.threadToggled = []
        return c
    }

    func testSpaceOpensTheNextCollapsedEmail() {
        let c = threadWithSeveral()
        let collapsed = c.messages.filter { !store.isOpen($0, in: c) }.count
        press(" ", code: 49)
        XCTAssertEqual(c.messages.filter { !store.isOpen($0, in: c) }.count, collapsed - 1, "Space opens one more")
    }

    func testShiftOOpensAndClosesAll() {
        let c = threadWithSeveral()
        press("O", code: 31, .shift)
        XCTAssertTrue(c.messages.allSatisfy { store.isOpen($0, in: c) }, "⇧O opens every email")
        press("O", code: 31, .shift)
        XCTAssertEqual(c.messages.filter { store.isOpen($0, in: c) }.map(\.key), [c.latest.key], "again: only the latest stays open")
    }

    func testDotTogglesEarlierMessages() {
        let c = threadWithSeveral()
        press(".", code: 47)
        XCTAssertTrue(store.quotedShown.contains(c.latest.key), ". shows earlier messages")
        press(".", code: 47)
        XCTAssertFalse(store.quotedShown.contains(c.latest.key), ". hides them again")
    }

    func testPaletteReachesAttachmentsAndPeople() {
        let c = store.allConversations.first { $0.messages.count > 1 }!
        var m = c.latest
        m.attachments = [AttachmentRef(id: "a1", name: "Q3 plan.pdf", mimeType: "application/pdf", size: 1000)]
        store.messages[m.key] = m
        store.selectedID = c.id
        let titles = store.commands.map(\.title)
        XCTAssertTrue(titles.contains("Open attachment: Q3 plan.pdf"))
        XCTAssertTrue(titles.contains("Save attachment: Q3 plan.pdf"))
        XCTAssertTrue(titles.contains { $0.hasPrefix("Copy sender address") })
        XCTAssertTrue(titles.contains("Show or hide earlier messages"))
    }

    func testCopyEmailAddressCopiesTheBareAddress() {
        let m = Message(id: "c1", threadId: "t-copy", account: me, from: "Jane Doe <jane@example.com>",
                        to: "Sam <sam@northwind.co>, JANE@example.com", cc: "lee@acme.com", subject: "Hi", date: Date(), labelIds: ["INBOX"], text: "x")
        XCTAssertEqual(store.copyableAddresses(m).map(\.email), ["jane@example.com", "sam@northwind.co", "lee@acme.com"],
                       "right-click on the header offers From, To and Cc once each, bare addresses only")
        store.copyAddress("jane@example.com")
        XCTAssertEqual(store.banner, "Copied jane@example.com.")
        let c = store.allConversations.first { $0.messages.count > 1 }!
        store.selectedID = c.id
        let sender = parseAddresses(c.latest.from).first!.email
        store.banner = nil
        store.commands.first { $0.title == "Copy sender address: \(sender)" }!.run()
        XCTAssertEqual(store.banner, "Copied \(sender).", "⌘K → Copy sender address")
    }

    func testRContinuesYourDraftInsteadOfStartingAnother() {
        let c = store.allConversations.first { $0.messages.count > 1 }!
        let draft = Message(id: "d1", threadId: c.threadId, account: me, from: me, to: "sam@northwind.co", subject: "Re: x",
                            date: Date().addingTimeInterval(120), labelIds: ["DRAFT"], text: "Half-written reply")
        store.messages[draft.key] = draft
        store.selectedID = c.id
        press("r", code: 15)
        XCTAssertEqual(store.composing?.draft.body.contains("Half-written reply"), true, "R opens the draft you started")
    }

    func testThreadStaysPutWhileYourReplyAutosaves() {
        let c = store.allConversations.first { $0.messages.count > 1 }!
        store.selectedID = c.id; store.open(c); store.threadToggled = []
        store.reply(all: false)
        let reading = c.replyTarget
        // The autosaved copy of the reply arrives with the next sync and becomes the thread's newest message.
        let saved = Message(id: "d2", threadId: c.threadId, account: c.account, from: me, to: "sam@northwind.co", subject: "Re: x",
                            date: Date().addingTimeInterval(120), labelIds: ["DRAFT"], text: "Reply in progress")
        store.messages[saved.key] = saved
        let now = store.allConversations.first { $0.id == c.id }!
        XCTAssertFalse(store.shownMessages(now).contains { $0.key == saved.key }, "the reply box already shows it, so the copy stays out")
        XCTAssertTrue(store.isOpen(reading, in: now), "the email you're reading stays open")
        store.composing = nil
        XCTAssertTrue(store.shownMessages(now).contains { $0.key == saved.key }, "after closing the reply, the saved draft shows again")
    }

    // MARK: Split layout

    func testSplitLayoutKeysOpenWhatYouMoveTo() {
        store.setInboxLayout("split")
        defer { store.setInboxLayout("list") }
        let v = store.visible
        store.selectedID = v[0].id
        press("j", code: 38)
        XCTAssertEqual(store.selectedID, v[1].id, "J moves down in the split list")
        XCTAssertFalse(store.allConversations.first { $0.id == v[1].id }!.isUnread, "and opens it in the reading pane (marked read)")
        press("e", code: 14)
        XCTAssertFalse(store.allConversations.first { $0.id == v[1].id }!.inInbox, "E still marks done")
    }

    // MARK: Where replies open

    func testReplyInsideTheConversationWhenTurnedOn() {
        UserDefaults.standard.set(true, forKey: "replyInline")
        defer { UserDefaults.standard.removeObject(forKey: "replyInline") }
        store.open(store.selected!)
        press("r", code: 15)
        XCTAssertEqual(store.composing?.inline, true, "R replies under the conversation")
        XCTAssertEqual(store.composing?.context?.id, store.selectedID)
        XCTAssertTrue(store.composing?.draft.subject.hasPrefix("Re:") ?? false)
    }

    func testReplyOpensItsOwnWindowByDefault() {
        store.open(store.selected!)
        press("r", code: 15)
        XCTAssertEqual(store.composing?.inline, false, "default: a separate window")
        XCTAssertFalse(store.modalOpen, "the inbox isn't dimmed behind a compose card anymore")
    }

    // MARK: Stream and Filmstrip layouts

    func testStreamAndFilmstripKeysMoveAndRead() {
        for layout in ["stream", "film"] {
            resetUI()
            store.setInboxLayout(layout)
            let v = store.visible
            store.selectedID = v[0].id
            press("j", code: 38)
            XCTAssertEqual(store.selectedID, v[1].id, "\(layout): J moves to the next email")
            XCTAssertFalse(store.allConversations.first { $0.id == v[1].id }!.isUnread, "\(layout): and reads it")
        }
        store.setInboxLayout("stream")
        press(" ", code: 49); XCTAssertTrue(store.streamExpanded.contains(store.selectedID!), "stream: Space shows the full email")
        press(" ", code: 49); XCTAssertFalse(store.streamExpanded.contains(store.selectedID!), "Space again collapses it")
        store.setInboxLayout("film")
        let v = store.visible
        store.selectedID = v[1].id
        press("", code: 124); XCTAssertEqual(store.selectedID, v[2].id, "filmstrip: → flips forward")
        press("", code: 123); XCTAssertEqual(store.selectedID, v[1].id, "filmstrip: ← flips back")
        store.setInboxLayout("list")
        press("", code: 123); XCTAssertTrue(store.sidebarOpen, "list: ← still opens folders")
    }

    // MARK: Agentic layout (preview)

    func testAgenticKeysMoveAndApproveRunsThePlan() {
        store.setInboxLayout("agent")
        defer { store.setInboxLayout("list") }
        let v = store.visible
        store.selectedID = v[0].id
        press("j", code: 38)
        XCTAssertEqual(store.selectedID, v[1].id, "agentic: J moves to the next email")
        XCTAssertFalse(store.allConversations.first { $0.id == v[1].id }!.isUnread, "and reads it")

        let c = store.selected!
        XCTAssertFalse(press("\r", code: 36, .command), "⌘↵ does nothing until there's a plan")
        store.agentPlans[store.instantKey(c)] = .ready(AgentPlan(headline: "Confirm Thursday", summary: "", steps: [
            .init(kind: .reply, detail: "Say yes", body: "Thursday works. See you then."),
            .init(kind: .star, detail: ""), .init(kind: .archive, detail: ""),
        ]))
        XCTAssertTrue(press("\r", code: 36, .command), "⌘↵ approves the plan")
        let sent = store.pendingSends.last?.draft
        XCTAssertEqual(sent?.body.hasPrefix("Thursday works. See you then."), true, "the planned reply goes out (with Undo Send)")
        XCTAssertFalse(sent?.inReplyTo.isEmpty ?? true, "as a reply in the same thread")
        let after = store.allConversations.first { $0.id == c.id }!
        XCTAssertTrue(after.isStarred, "star ran")
        XCTAssertFalse(after.inInbox, "archive ran last")
        store.undo()
        XCTAssertTrue(store.pendingSends.isEmpty, "⌘Z still cancels the send")
    }

    func testAgenticDeclineAndEditReply() {
        store.setInboxLayout("agent")
        defer { store.setInboxLayout("list") }
        let c = store.selected!, key = store.instantKey(c)
        let plan = AgentPlan(headline: "Reply", summary: "", steps: [.init(kind: .reply, detail: "", body: "Sounds good."), .init(kind: .archive, detail: "")])
        store.agentPlans[key] = .ready(plan)
        store.editAgentReply()
        XCTAssertEqual(store.composing?.draft.body.hasPrefix("Sounds good."), true, "Edit opens the reply to change")
        XCTAssertEqual(store.composing?.inline, false, "in its own window: the pane shows the plan, not the thread")
        XCTAssertEqual(store.agentPlan(c), .ready(AgentPlan(headline: "Reply", summary: "", steps: [.init(kind: .archive, detail: "")])),
                       "and Approve then does only the rest")
        store.composing = nil
        store.declineAgentPlan()
        XCTAssertEqual(store.agentPlan(c), .declined)
        XCTAssertFalse(press("\r", code: 36, .command), "a declined plan can't be approved")
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }!.inInbox, "declining leaves the email alone")
        store.openPalette("agentic")
        XCTAssertNotEqual(store.filteredCommands.first?.title.hasPrefix("Layout: agentic"), true, "the palette hides the layout you're on")
        store.paletteOpen = false
        store.setInboxLayout("list")
        store.openPalette("agentic")
        XCTAssertEqual(store.filteredCommands.first?.title.hasPrefix("Layout: agentic"), true, "⌘K reaches the Agentic layout")
        press("\r", code: 36)
        XCTAssertEqual(store.inboxLayout, "agent")
    }

    /// Mail saved by an older version (raw "&amp;" in the subject and preview) shows properly after updating.
    func testSavedMailWithRawCodesIsReadableAfterReopening() {
        defer { Disk.save(Cache(), "cache2.json") }
        let old = Message(id: "1", threadId: "t", account: me, from: "Vet <v@x.com>", subject: "Eve &amp; Day",
                          snippet: "Hours &zwnj; &zw", text: "Hours &zwnj; &zwnj; &amp; closures")
        var draft = old; draft.id = "2"; draft.labelIds = ["DRAFT"]
        Disk.save(Cache(messages: [old, draft]), "cache2.json")
        let reopened = AppStore()
        XCTAssertEqual(reopened.messages[old.key]?.subject, "Eve & Day")
        XCTAssertEqual(reopened.messages[old.key]?.snippet, "Hours & closures")
        XCTAssertEqual(reopened.messages[draft.key]?.subject, "Eve &amp; Day", "your own draft stays as you typed it")
    }

    /// A plan (or a declined one) survives quitting and reopening, so it isn't planned again; half-finished ones don't.
    func testAgenticPlansAreKeptAfterQuittingAndDroppedWhenTheEmailLeaves() {
        store.setInboxLayout("agent")
        defer { store.setInboxLayout("list") }
        let v = store.visible
        let plan = AgentPlan(headline: "Archive it", summary: "", steps: [.init(kind: .archive, detail: "")])
        let (k0, k1, k2) = (store.instantKey(v[0]), store.instantKey(v[1]), store.instantKey(v[2]))
        store.agentPlans = [k0: .ready(plan), k1: .declined, k2: .loading]
        let reopened = AppStore()
        XCTAssertEqual(reopened.agentPlans[k0], .ready(plan), "the plan is still there after reopening")
        XCTAssertEqual(reopened.agentPlans[k1], .declined, "so is a declined one")
        XCTAssertNil(reopened.agentPlans[k2], "one still being planned starts over")
        store.selectedID = v[0].id
        XCTAssertTrue(press("\r", code: 36, .command), "⌘↵ approves the saved plan")
        store.pruneAgentPlans()
        XCTAssertNil(store.agentPlans[k0], "archived: its plan is forgotten")
        XCTAssertEqual(store.agentPlans[k1], .declined, "still in the inbox: kept")
    }

    // MARK: Folders beside the inbox

    func testPinnedFoldersNeverCloseAndArrowsOnlyMoveTheKeyboard() {
        store.setInboxLayout("list"); store.setFoldersPinned(true)
        defer { store.setFoldersPinned(false) }
        let v = store.visible
        store.selectedID = v[0].id
        let folderBefore = store.folder
        press("", code: 123)
        XCTAssertTrue(store.foldersVisible && store.sidebarFocused, "← moves the keyboard to the folders")
        press("", code: 125); press("", code: 125)
        XCTAssertEqual(store.folder, folderBefore, "↑/↓ only move the highlight")
        XCTAssertEqual(store.selectedID, v[0].id, "and leave the email selection alone")
        press("", code: 124)
        XCTAssertFalse(store.sidebarFocused, "→ goes back to the inbox")
        XCTAssertTrue(store.foldersVisible, "pinned: the folders stay")
        XCTAssertEqual(store.folder, folderBefore, "nothing was opened")
        press("", code: 123); press("", code: 123)
        XCTAssertTrue(store.foldersVisible, "pinned: ← never closes them")
        press("", code: 125); press("\r", code: 36)
        XCTAssertNotEqual(store.folder, folderBefore, "Return opens the highlighted folder")
        XCTAssertTrue(store.foldersVisible, "pinned: still visible after picking")
        XCTAssertFalse(store.sidebarFocused)
    }

    func testManualFoldersOpenWithLeftAndCloseAfterPicking() {
        store.setInboxLayout("list"); store.setFoldersPinned(false)
        XCTAssertFalse(store.foldersVisible, "off: hidden until you open them")
        press("", code: 123)
        XCTAssertTrue(store.foldersVisible && store.sidebarFocused, "← opens them")
        press("", code: 124)
        XCTAssertFalse(store.foldersVisible, "→ closes them")
        press("", code: 123); press("", code: 125); press("\r", code: 36)
        XCTAssertFalse(store.foldersVisible, "picking a folder with Return closes them")
        press("", code: 123); press("", code: 123)
        XCTAssertFalse(store.foldersVisible, "← again closes them")
    }

    func testPinnedContextPanelIgnoresRightArrow() {
        store.setContextPinned(true)
        press("", code: 124); XCTAssertTrue(store.contextVisible, "pinned: → never hides the context panel")
        store.setContextPinned(false)
        XCTAssertFalse(store.contextVisible)
        press("", code: 124); XCTAssertTrue(store.contextVisible, "off: → opens it")
        press("", code: 124); XCTAssertFalse(store.contextVisible, "and closes it")
        store.setContextPinned(true)
    }

    // MARK: Sender name and aliases

    func testSentMailCarriesYourNameAndChosenAlias() {
        store.state.senderNames[me] = "Dan Chait"
        store.state.aliases[me] = ["danchait@icloud.com"]
        store.state.defaultFrom[me] = "danchait@icloud.com"
        XCTAssertEqual(store.sendAddress(me), "danchait@icloud.com", "new email comes from the alias you picked")
        XCTAssertEqual(store.label(me), "danchait@icloud.com", "and that's the address shown for the account")
        XCTAssertEqual(store.namedFrom("danchait@icloud.com"), "Dan Chait <danchait@icloud.com>", "recipients see your Name")
        XCTAssertEqual(store.namedFrom("Other <x@y.co>"), "Other <x@y.co>", "a From that already has a name is left alone")
        store.state.accountNames[me] = "Personal"
        XCTAssertEqual(store.label(me), "Personal", "a Description wins for the label")
    }

    // MARK: Sent and Archive copies from other mail apps

    func testFolderCopiesJoinTheirConversationAndShowInSent() {
        let c = store.allConversations.first { $0.messages.count > 1 }!
        var sent = Message(id: "sent:42", threadId: c.threadId, account: me, from: me, to: "sam@northwind.co",
                           subject: "Re: \(c.latest.subject)", date: Date().addingTimeInterval(300), labelIds: ["SENT"],
                           messageIdHeader: "<from-mac-mail@x>", text: "Sent from Mac Mail")
        sent.references = c.latest.messageIdHeader
        store.messages[sent.key] = sent
        let joined = store.allConversations.first { $0.id == c.id }!
        XCTAssertTrue(joined.messages.contains { $0.id == "sent:42" }, "a reply sent from another app joins its conversation")
    }
}


// MARK: Calendar (G C)

extension CoreFlowsTests {
    func openCalendarWithEvents() async {
        press("g", code: 5); press("c", code: 8)
        await store.loadCalendar()
    }

    func testGCOpensTheCalendarAndGIGoesBackToTheInbox() async {
        await openCalendarWithEvents()
        XCTAssertTrue(store.calendarOpen, "G then C opens the calendar")
        XCTAssertFalse(store.calEvents.isEmpty, "this week's events load")
        press("g", code: 5); press("i", code: 34)
        XCTAssertFalse(store.calendarOpen, "G then I goes back to mail")
        XCTAssertNil(store.folder, "to the inbox")
        await openCalendarWithEvents()
        press("g", code: 5); press("s", code: 1)
        XCTAssertFalse(store.calendarOpen); XCTAssertEqual(store.folder, "Starred", "other G keys still go to their folder")
    }

    func testTopBarButtonAndPaletteSwitchViews() async {
        XCTAssertTrue(store.commands.contains { $0.title == "Go to Calendar" }, "⌘K offers the calendar")
        store.commands.first { $0.title == "Go to Calendar" }!.run()
        XCTAssertTrue(store.calendarOpen)
        XCTAssertTrue(store.commands.contains { $0.title == "Go to Inbox" }, "and the way back")
        store.openCalendar(); store.closeCalendar()       // what the top-bar Calendar / Mail button runs
        XCTAssertFalse(store.calendarOpen)
    }

    func testCalendarKeysMoveBetweenEventsAndViews() async {
        await openCalendarWithEvents()
        let order = store.calShown.sorted { $0.start < $1.start }
        XCTAssertGreaterThan(order.count, 2)
        press("j", code: 38); XCTAssertEqual(store.calSelected, order[0].id, "J selects the first event and opens its card")
        press("j", code: 38); XCTAssertEqual(store.calSelected, order[1].id, "J moves to the next")
        press("", code: 125); XCTAssertEqual(store.calSelected, order[2].id, "↓ too")
        press("k", code: 40); XCTAssertEqual(store.calSelected, order[1].id, "K moves back")
        press("\u{1b}", code: 53); XCTAssertNil(store.calSelected, "Esc closes the card")
        XCTAssertTrue(store.calendarOpen, "but stays in the calendar")

        press("m", code: 46); XCTAssertEqual(store.calView, .month, "M: month")
        press("d", code: 2); XCTAssertEqual(store.calView, .day, "D: day")
        press("w", code: 13); XCTAssertEqual(store.calView, .week, "W: week")
        let start = store.calDate
        press("l", code: 37); XCTAssertEqual(store.calDate, stepDate(start, .week, by: 1), "L: next week")
        press("h", code: 4); press("h", code: 4); XCTAssertEqual(store.calDate, stepDate(start, .week, by: -1), "H: previous week")
        press("t", code: 17); XCTAssertTrue(Calendar.current.isDateInToday(store.calDate), "T: today")

        press("c", code: 8); XCTAssertTrue(store.quickAddOpen, "C: new event")
        store.quickAddOpen = false
        press("\u{1b}", code: 53); XCTAssertFalse(store.calendarOpen, "Esc with nothing open goes back to mail")
    }

    func testJoinEditAndDeleteFromTheKeyboard() async {
        await openCalendarWithEvents()
        let call = store.calShown.first { $0.conference != nil }!
        store.calSelected = call.id
        press("J", code: 38, .shift); XCTAssertEqual(store.banner, "Opening \(call.conference!.kind.rawValue)…", "Shift J joins the video call")
        press("e", code: 14); XCTAssertEqual(store.calEditing, call.id, "E edits the event right in its card")
        press("\u{1b}", code: 53); XCTAssertNil(store.calEditing, "Esc leaves editing first")
        XCTAssertEqual(store.calSelected, call.id, "and keeps the card open")
        press("", code: 51)
        XCTAssertFalse(store.calEvents.contains { $0.id == call.id }, "⌫ deletes the selected event")
        XCTAssertNil(store.calSelected)
        demoCalendarEvents.append(call)   // leave the shared sample week as it was
    }

    func testQuickAddPutsTheEventOnTheCalendar() async {
        await openCalendarWithEvents()
        store.quickAdd("Lunch with Priya tomorrow 1pm at Tartine")
        await store.loadCalendar()
        let added = store.calEvents.first { $0.title == "Lunch with Priya" }
        XCTAssertNotNil(added, "the typed event is added")
        XCTAssertEqual(added?.location, "Tartine")
        demoCalendarEvents.removeAll { $0.title == "Lunch with Priya" }
    }

    func testCalendarPanelsFollowTheSameArrows() async {
        await openCalendarWithEvents()
        store.setFoldersPinned(false)
        press("", code: 123); XCTAssertTrue(store.foldersVisible, "← opens the calendar list")
        press("", code: 123); XCTAssertFalse(store.foldersVisible, "← again closes it")
        store.setContextPinned(false)
        press("", code: 124); XCTAssertTrue(store.contextVisible, "→ opens the context panel")
        press("", code: 124); XCTAssertFalse(store.contextVisible)
        store.setContextPinned(true)
        press("", code: 124); XCTAssertTrue(store.contextVisible, "pinned in Settings: → never hides it")
    }

    func waitForInviteAnswer() async { for _ in 0..<50 where store.inviteSending != nil { await Task.yield() }; await Task.yield() }

    func testYMaybeNAnswerTheInviteYouAreReading() async throws {
        let c = try XCTUnwrap(store.allConversations.first { $0.latest.calendar != nil }, "the sample inbox has an invite")
        let m = c.latest, inv = try XCTUnwrap(m.calendar.flatMap(parseInvite))
        store.selectedID = c.id; store.open(c)
        await store.loadInviteDay(inv, message: m)
        XCTAssertEqual(store.inviteDay?.uid, inv.uid, "the invite's day loads for the strip")
        XCTAssertTrue(store.inviteDay!.events.contains { $0.start < inv.end! && $0.end > inv.start! }, "and shows what it clashes with")
        press("y", code: 16); await waitForInviteAnswer()
        XCTAssertEqual(store.inviteAnswers[inv.uid], .accepted, "Y says yes")
        press("?", code: 44, .shift); await waitForInviteAnswer()
        XCTAssertEqual(store.inviteAnswers[inv.uid], .tentative, "? says maybe")
        press("n", code: 45); await waitForInviteAnswer()
        XCTAssertEqual(store.inviteAnswers[inv.uid], .declined, "N says no")
    }

    func testAnswerKeysLeaveOtherEmailsAlone() {
        let c = store.allConversations.first { $0.latest.calendar == nil }!
        store.selectedID = c.id; store.open(c)
        store.openInvite = nil
        press("y", code: 16)
        XCTAssertTrue(store.inviteAnswers.isEmpty, "Y does nothing on an email without an invite")
    }

    func testAnsweringAnInviteInTheCalendar() async {
        await openCalendarWithEvents()
        let e = store.calShown.first { $0.unanswered }!
        store.calSelected = e.id
        press("y", code: 16)
        XCTAssertFalse(store.calEvents.first { $0.id == e.id }!.unanswered, "Y answers the selected invite in the calendar")
        for i in demoCalendarEvents.indices where demoCalendarEvents[i].id == e.id { demoCalendarEvents[i].unanswered = true }
    }

    func testInviteEventsLinkToTheirEmailAndOOpensIt() async {
        await openCalendarWithEvents()
        let e = store.calShown.first { $0.uid == "q4-roadmap@demo.keymail" }!
        let c = store.linkedConversation(e)
        XCTAssertNotNil(c, "an invite's event links to the invite email")
        store.calSelected = e.id
        press("o", code: 31)
        XCTAssertFalse(store.calendarOpen, "O opens the linked email")
        XCTAssertTrue(store.threadOpen); XCTAssertEqual(store.selectedID, c?.id)
    }

    func testBlockingTimeForAnEmailLinksTheNewEvent() async {
        let c = store.selected!
        store.startPlacing(c.id)
        XCTAssertTrue(store.calendarOpen); XCTAssertEqual(store.placingEmail, c.id, "the calendar waits for a time")
        press("\u{1b}", code: 53)
        XCTAssertNil(store.placingEmail, "Esc cancels"); XCTAssertTrue(store.calendarOpen)
        store.startPlacing(c.id)
        let when = Calendar.current.date(bySettingHour: 15, minute: 0, second: 0, of: Date())!
        store.placeEmail(at: when)
        await store.loadCalendar()
        let e = store.calEvents.first { $0.start == when && $0.title == c.latest.subject }
        XCTAssertNotNil(e, "clicking a time adds a 30-minute block")
        XCTAssertEqual(e.flatMap(store.linkedConversation)?.id, c.id, "linked to the email")
        store.calSelected = e?.id
        XCTAssertTrue(store.commands.contains { $0.title.hasPrefix("Open email:") }, "⌘K offers the email from the event")
        demoCalendarEvents.removeAll { $0.start == when && $0.title == c.latest.subject }
    }

    func testReturnHashAndTheOtherAnswerKeysInTheCalendar() async {
        await openCalendarWithEvents()
        press("\r", code: 36)
        XCTAssertEqual(store.calSelected, store.calShown.sorted { $0.start < $1.start }.first?.id, "Return opens the first event")
        let invite = store.calShown.first { $0.unanswered }!
        store.calSelected = invite.id
        press("?", code: 44, .shift)
        XCTAssertFalse(store.calEvents.first { $0.id == invite.id }!.unanswered, "? answers maybe")
        for i in demoCalendarEvents.indices where demoCalendarEvents[i].id == invite.id { demoCalendarEvents[i].unanswered = true }
        await store.loadCalendar()
        store.calSelected = invite.id
        press("n", code: 45)
        XCTAssertFalse(store.calEvents.first { $0.id == invite.id }!.unanswered, "N answers no")
        for i in demoCalendarEvents.indices where demoCalendarEvents[i].id == invite.id { demoCalendarEvents[i].unanswered = true }
        await store.loadCalendar()
        let victim = store.calShown.first { !$0.unanswered }!
        store.calSelected = victim.id
        press("#", code: 20, .shift)
        XCTAssertFalse(store.calEvents.contains { $0.id == victim.id }, "# deletes the selected event")
        demoCalendarEvents.append(victim)
    }

    func testBlockTimePaletteCommandWaitsForATime() {
        let cmd = store.commands.first { $0.title == "Block time on the calendar for this email" }
        XCTAssertNotNil(cmd, "⌘K offers blocking time for the selected email")
        cmd?.run()
        XCTAssertTrue(store.calendarOpen); XCTAssertEqual(store.placingEmail, store.selectedID)
    }

    func testOpenQuickAddNeverLetsKeysReachTheHiddenInbox() async {
        let c = store.selected!
        await openCalendarWithEvents()
        press("c", code: 8); XCTAssertTrue(store.quickAddOpen)
        press("e", code: 14)
        XCTAssertTrue(store.allConversations.first { $0.id == c.id }!.inInbox, "E while quick add is open doesn't mark the hidden email done")
        press("\u{1b}", code: 53)
        XCTAssertFalse(store.quickAddOpen, "Esc still closes quick add"); XCTAssertTrue(store.calendarOpen)
    }

    func testJPastTheLastEventMovesToTheNextWeek() async {
        await openCalendarWithEvents()
        let nextWeek = stepDate(store.calDate, .week, by: 1)
        let start = Calendar.current.date(bySettingHour: 10, minute: 0, second: 0, of: nextWeek)!
        let later = CalEvent(id: "demo:next-week", calendarId: "demo:work", title: "Next week thing", start: start, end: start.addingTimeInterval(3600))
        demoCalendarEvents.append(later)
        defer { demoCalendarEvents.removeAll { $0.id == later.id } }
        store.calSelected = store.calShown.sorted { $0.start < $1.start }.last?.id
        press("j", code: 38)
        for _ in 0..<20 where store.calSelected != later.id { await Task.yield() }
        XCTAssertEqual(store.calSelected, later.id, "J on the week's last event goes to next week's first")
    }

    func testMovingAnEventToAnotherCalendarAndChangingItsPlace() async {
        await openCalendarWithEvents()
        let e = store.calShown.first { $0.title == "Errands" }!
        let original = e.calendarId, place = e.location
        let dest = store.moveTargets(e).first { $0.id != e.calendarId }!
        store.calSelected = e.id
        let cmd = store.commands.first { $0.title == "Move Errands to \(dest.title)" }
        XCTAssertNotNil(cmd, "⌘K offers every calendar it can move to")
        cmd?.run()
        XCTAssertEqual(store.calEvents.first { $0.id == e.id }?.calendarId, dest.id, "the event moves")
        XCTAssertTrue(store.commands.contains { $0.title.hasPrefix("Directions to ") }, "and Apple Maps directions are offered for its place")
        store.setLocation(e, "Tartine, 18th St")
        XCTAssertEqual(store.calEvents.first { $0.id == e.id }?.location, "Tartine, 18th St", "the place changes")
        for i in demoCalendarEvents.indices where demoCalendarEvents[i].id == e.id {
            demoCalendarEvents[i].calendarId = original; demoCalendarEvents[i].location = place
        }
    }

    func testEditingAnEventInItsCardSavesIt() async {
        await openCalendarWithEvents()
        let e = store.calShown.first { $0.title == "Deep Work" }!
        let newStart = e.start.addingTimeInterval(3600)
        store.updateEvent(e, title: "Deep Work (moved)", start: newStart, end: newStart.addingTimeInterval(5400), notes: "No meetings")
        let saved = store.calEvents.first { $0.id == e.id }
        XCTAssertEqual(saved?.title, "Deep Work (moved)"); XCTAssertEqual(saved?.start, newStart); XCTAssertEqual(saved?.notes, "No meetings")
        store.updateEvent(e, title: "x", start: newStart, end: newStart, notes: "")
        XCTAssertEqual(store.calEvents.first { $0.id == e.id }?.title, "Deep Work (moved)", "an end before the start is refused")
        for i in demoCalendarEvents.indices where demoCalendarEvents[i].id == e.id { demoCalendarEvents[i] = e }
    }

    func testAnEventCanBeMadeAllDayAndBack() async {
        await openCalendarWithEvents()
        let e = store.calShown.first { $0.title == "Deep Work" && !$0.allDay }!
        let (s, end) = toggledAllDay(start: e.start, end: e.end, on: true)
        XCTAssertEqual(s, Calendar.current.startOfDay(for: e.start)); XCTAssertEqual(end, Calendar.current.date(byAdding: .day, value: 1, to: s))
        store.updateEvent(e, title: e.title, start: s, end: end, notes: e.notes, allDay: true)
        XCTAssertEqual(store.calEvents.first { $0.id == e.id }?.allDay, true, "the card's All day box saves")
        let (s2, end2) = toggledAllDay(start: s, end: end, on: false)
        XCTAssertEqual(Calendar.current.component(.hour, from: s2), 9); XCTAssertEqual(end2.timeIntervalSince(s2), 3600)
        store.updateEvent(e, title: e.title, start: s2, end: end2, notes: e.notes, allDay: false)
        XCTAssertEqual(store.calEvents.first { $0.id == e.id }?.allDay, false, "and unticking it gives a timed event again")
        XCTAssertTrue(EventDraft(title: "Trip", start: Date(), minutes: 30, notes: "", allDay: true).allDay, "new events can be all day")
        for i in demoCalendarEvents.indices where demoCalendarEvents[i].id == e.id { demoCalendarEvents[i] = e }
    }

    func testMonthViewScrollsToEachMonth() async {
        await openCalendarWithEvents()
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "America/Los_Angeles")!; cal.firstWeekday = 1
        let base = cal.date(from: DateComponents(year: 2026, month: 10, day: 25))!            // a Sunday
        let nov = monthRow(for: cal.date(from: DateComponents(year: 2026, month: 11, day: 18))!, base: base, calendar: cal)
        XCTAssertEqual(nov, 1, "November starts in the week of Nov 1 (row 1), across the clock change")
        XCTAssertEqual(monthRow(for: cal.date(from: DateComponents(year: 2026, month: 12, day: 5))!, base: base, calendar: cal), 5, "December: week of Nov 29")
        store.calView = .month
        let before = store.calDate
        store.calStep(1)
        XCTAssertEqual(Calendar.current.component(.month, from: store.calDate) % 12, (Calendar.current.component(.month, from: before) + 1) % 12)
        store.calStep(-1)   // Oct 31 → Nov 30 → Oct 30, so compare months, not days
        XCTAssertEqual(Calendar.current.dateComponents([.year, .month], from: store.calDate), Calendar.current.dateComponents([.year, .month], from: before))
    }

    func testChangingACalendarsColor() async {
        await openCalendarWithEvents()
        let src = store.calSources.first!
        store.setCalendarColor(src.id, "#EE6AA6")
        XCTAssertEqual(store.calSource(src.id)?.colorHex, "#EE6AA6", "the chosen color is used")
        await store.loadCalendar()
        XCTAssertEqual(store.calSource(src.id)?.colorHex, "#EE6AA6", "and kept after reloading")
    }

    func testHidingACalendarHidesItsEvents() async {
        await openCalendarWithEvents()
        let id = store.calShown.first!.calendarId
        store.toggleCalendarHidden(id)
        XCTAssertFalse(store.calShown.contains { $0.calendarId == id })
        store.toggleCalendarHidden(id)
        XCTAssertTrue(store.calShown.contains { $0.calendarId == id })
    }
}

/// Same shape as MainView: the palette is an overlay that appears when paletteOpen flips.
private struct PaletteHost: View {
    @EnvironmentObject var store: AppStore
    var body: some View { Color.clear.overlay(alignment: .top) { if store.paletteOpen { PaletteView() } } }

}

@MainActor
extension CoreFlowsTests {
    // MARK: Clean up senders, Insights, ready drafts

    func runCommand(_ title: String) {
        store.openPalette(title)
        guard let i = store.filteredCommands.firstIndex(where: { $0.title == title }) else { return XCTFail("⌘K has \"\(title)\"") }
        store.runPalette(i)
    }

    func testCleanUpAndInsightsOpenFromThePaletteAndEscGoesBack() {
        runCommand("Clean up senders")
        XCTAssertEqual(store.toolScreen, .cleanup, "⌘K → Clean up senders")
        press("\u{1b}", code: 53); XCTAssertNil(store.toolScreen, "Esc goes back to the inbox")
        runCommand("Insights")
        XCTAssertEqual(store.toolScreen, .insights, "⌘K → Insights")
        runCommand("Clean up senders"); XCTAssertEqual(store.toolScreen, .cleanup, "and from there to Clean up")
        press("c", code: 8); XCTAssertNil(store.composing, "inbox keys don't leak into Clean up")
        press("g", code: 5); press("c", code: 8)
        XCTAssertTrue(store.calendarOpen, "G C still goes to the calendar"); XCTAssertNil(store.toolScreen)
        store.closeCalendar(); store.openTool(.insights)
        press("g", code: 5); press("i", code: 34); XCTAssertNil(store.toolScreen, "G I goes back to the inbox")
    }

    func testCleanUpKeysSelectArchiveKeepAndUndo() {
        let news = "hello@productweekly.example"
        store.openTool(.cleanup)
        let list = store.cleanupSenders
        let i = try! XCTUnwrap(list.firstIndex { $0.email == news }, "the sample newsletter is listed")
        store.cleanupIndex = 0
        for _ in 0..<i { press("j", code: 38) }
        XCTAssertEqual(store.cleanupIndex, i, "J moves down the senders")
        press("k", code: 40); press("j", code: 38); XCTAssertEqual(store.cleanupIndex, i, "K moves up")
        press("x", code: 7); XCTAssertEqual(store.cleanupSelected, [news], "X selects")
        press("x", code: 7); XCTAssertTrue(store.cleanupSelected.isEmpty, "X again unselects")
        press("e", code: 14)
        XCTAssertTrue(store.inboxConversations(from: news).isEmpty, "E archives everything from the sender")
        press("z", code: 6, .command)
        XCTAssertFalse(store.inboxConversations(from: news).isEmpty, "⌘Z puts it back")
        press("u", code: 32)
        XCTAssertTrue(store.inboxConversations(from: news).isEmpty, "U unsubscribes and archives")
        XCTAssertEqual(store.cleanupDone[news]?.hasPrefix("Unsubscribed"), true)
        press("z", code: 6, .command)
        let sender = store.cleanupSenders[0].email
        store.cleanupIndex = 0
        press("s", code: 1)
        XCTAssertTrue(store.state.cleanupKept.contains(sender), "S keeps a sender")
        XCTAssertFalse(store.cleanupSenders.contains { $0.email == sender }, "kept senders leave the list")
        press("\t", code: 48); XCTAssertEqual(store.cleanupFilter, .never, "Tab switches the filter")
    }

    // MARK: Packages

    func testPackagesOpenFromThePaletteAndGPAndEscGoesBack() {
        runCommand("Packages"); XCTAssertEqual(store.toolScreen, .packages, "⌘K → Packages")
        press("\u{1b}", code: 53); XCTAssertNil(store.toolScreen, "Esc goes back to the inbox")
        press("g", code: 5); press("p", code: 35); XCTAssertEqual(store.toolScreen, .packages, "G P from the inbox")
        press("c", code: 8); XCTAssertNil(store.composing, "inbox keys don't leak into Packages")
        press("g", code: 5); press("i", code: 34); XCTAssertNil(store.toolScreen, "G I goes back to the inbox")
        store.openTool(.cleanup)
        press("g", code: 5); press("p", code: 35); XCTAssertEqual(store.toolScreen, .packages, "G P from Clean up")
        press("g", code: 5); press("c", code: 8); XCTAssertTrue(store.calendarOpen, "G C to the calendar")
        press("g", code: 5); press("p", code: 35)
        XCTAssertFalse(store.calendarOpen); XCTAssertEqual(store.toolScreen, .packages, "G P from the calendar")
    }

    func testOutboxOpensFromThePaletteTheKeyboardAndTheFolderPanel() throws {
        resetUI(); defer { store.state.outbox = []; store.closeTool(); resetUI() }
        runCommand("Outbox"); XCTAssertEqual(store.toolScreen, .outbox, "⌘K → Outbox")
        press("\u{1b}", code: 53); XCTAssertNil(store.toolScreen, "Esc goes back to the inbox")
        press("g", code: 5); press("o", code: 31); XCTAssertEqual(store.toolScreen, .outbox, "G O from the inbox")
        press("g", code: 5); press("i", code: 34); XCTAssertNil(store.toolScreen, "G I goes back")
        press("g", code: 5); press("c", code: 8); press("g", code: 5); press("o", code: 31)
        XCTAssertFalse(store.calendarOpen); XCTAssertEqual(store.toolScreen, .outbox, "G O from the calendar")
        store.closeTool()
        store.activatePanel(try XCTUnwrap(AppStore.panelFolders.firstIndex(of: "Outbox"))); XCTAssertEqual(store.toolScreen, .outbox, "the folder panel")
        store.activatePanel(try XCTUnwrap(AppStore.panelFolders.firstIndex(of: "Sent"))); XCTAssertNil(store.toolScreen, "another folder leaves it")
        XCTAssertEqual(store.folder, "Sent")

        for s in ["one", "two"] { var d = Draft(from: me); d.to = "maya@northwind.co"; d.subject = s; _ = store.addToOutbox(d, remindDays: nil) }
        for i in store.state.outbox.indices { store.state.outbox[i].status = .refused }
        store.openTool(.outbox)
        press("j", code: 38); XCTAssertEqual(store.currentOutboxItem?.draft.subject, "two", "J moves down")
        press("k", code: 40); XCTAssertEqual(store.currentOutboxItem?.draft.subject, "one", "K moves up")
        press("#", code: 20); XCTAssertEqual(store.state.outbox.map(\.draft.subject), ["two"], "# deletes")
        press("z", code: 6, .command); XCTAssertEqual(store.state.outbox.count, 2, "⌘Z brings it back")
        store.outboxIndex = 0
        press("s", code: 1); XCTAssertEqual(store.state.outbox.count, 2, "S tries again; with no sign-in it stays")
    }

    func testTopBarPackagesButtonOpensPackagesAndCountsTodaysDeliveries() {
        XCTAssertEqual(PackagesButton.arrivingToday(store), 2, "the badge counts the two sample packages due today")
        store.openTool(.packages)       // what the top-bar parcel button runs
        XCTAssertEqual(store.toolScreen, .packages)
    }

    func testPackagesListTheSampleShipmentsInTheRightSections() {
        store.openTool(.packages)
        let titles = store.packageSections.map(\.title)
        XCTAssertEqual(titles, ["Arriving today", "Running late", "On the way"], "On the way tab: today, late, the rest")
        let today = store.packageSections[0].packages.map(\.title)
        XCTAssertTrue(today.contains("Pegasus Trail 5"), "UPS package due today")
        XCTAssertTrue(today.contains("USB-C Charging Cable, 2 m"), "Amazon package out for delivery")
        XCTAssertEqual(store.packageSections[1].packages.first?.carrier, .fedex, "the FedEx package past its date is late")
        XCTAssertTrue(store.packageSections[2].packages.contains { $0.stage == .ordered }, "ordered but not shipped is on the way")
        press("\t", code: 48); XCTAssertEqual(store.packageFilter, .delivered, "Tab: Delivered")
        XCTAssertEqual(store.shownPackages.map(\.title), ["Throw pillows, set of 2"])
        press("\t", code: 48); XCTAssertEqual(store.packageFilter, .all, "Tab: All")
        press("\t", code: 48); XCTAssertEqual(store.packageFilter, .active, "Tab wraps around")
    }

    func testPackagesKeysMoveTrackCopyMarkReceivedAndOpenTheEmail() throws {
        store.openTool(.packages)
        let list = store.shownPackages
        XCTAssertGreaterThan(list.count, 2)
        press("j", code: 38); XCTAssertEqual(store.currentPackage?.id, list[1].id, "J moves down")
        press("", code: 125); XCTAssertEqual(store.currentPackage?.id, list[2].id, "↓ moves down")
        press("k", code: 40); XCTAssertEqual(store.currentPackage?.id, list[1].id, "K moves up")
        store.packageIndex = try XCTUnwrap(list.firstIndex { $0.carrier == .ups })
        press("t", code: 17); XCTAssertEqual(store.banner, "Opening UPS tracking in your browser.", "T opens the carrier's page")
        press("c", code: 8); XCTAssertEqual(store.banner, "Copied the UPS tracking number.", "C copies the tracking number")
        XCTAssertTrue(store.commands.contains { $0.title == "Track on UPS" }, "⌘K offers Track")
        XCTAssertTrue(store.commands.contains { $0.title == "Copy tracking number" })
        let p = try XCTUnwrap(store.currentPackage)
        press("e", code: 14)
        XCTAssertNotNil(store.state.packagesReceived[p.id], "E marks it received")
        XCTAssertFalse(store.shownPackages.contains { $0.id == p.id }, "and it leaves On the way")
        store.packageFilter = .delivered
        store.packageIndex = try XCTUnwrap(store.shownPackages.firstIndex { $0.id == p.id }, "it shows under Delivered")
        press("e", code: 14); XCTAssertNil(store.state.packagesReceived[p.id], "E again undoes it")
        store.packageFilter = .active
        store.packageIndex = try XCTUnwrap(store.shownPackages.firstIndex { $0.id == p.id })
        press("\r", code: 36)
        XCTAssertNil(store.toolScreen, "Return leaves Packages")
        XCTAssertTrue(store.threadOpen, "and opens the shipping email")
        XCTAssertTrue(store.selected?.messages.contains { $0.key == p.latest.messageKey } == true, "the package's own email")
    }

    func testPackagesAddEditAndRefreshFromKeysAndPalette() async throws {
        store.openTool(.packages)
        press("n", code: 45)
        XCTAssertEqual(store.packageForm?.id, nil); XCTAssertNotNil(store.packageForm, "N opens the add form")
        let at = store.packageIndex
        press("j", code: 38); XCTAssertEqual(store.packageIndex, at, "list keys don't leak through the form")
        XCTAssertEqual(store.toolScreen, .packages)
        store.packageForm = nil

        runCommand("Add a package"); XCTAssertNotNil(store.packageForm, "⌘K → Add a package")
        var f = try XCTUnwrap(store.packageForm)
        XCTAssertFalse(f.canSave, "nothing typed yet")
        f.name = "Standing desk"; f.store = "Fully"
        store.savePackage(f)
        XCTAssertNil(store.packageForm)
        let mine = try XCTUnwrap(store.currentPackage); XCTAssertEqual(mine.title, "Standing desk", "selected after adding")
        XCTAssertTrue(mine.isManual)
        XCTAssertFalse(store.commands.contains { $0.title == "Open email" }, "yours has no email to open")

        press("\r", code: 36); XCTAssertEqual(store.packageForm?.id, mine.id, "↵ edits it, since there's no email")
        store.packageForm = nil
        press("i", code: 34); XCTAssertEqual(store.packageForm?.id, mine.id, "I edits")
        store.packageForm = nil
        runCommand("Edit package"); XCTAssertEqual(store.packageForm?.id, mine.id, "⌘K → Edit package")
        store.deletePackage(mine.id); XCTAssertNil(store.packageForm)
        XCTAssertFalse(store.allPackages.contains { $0.id == mine.id })

        store.banner = nil
        press("r", code: 15)
        for _ in 0..<50 where store.banner == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertEqual(store.banner, "Checked your email.", "R refreshes")
        store.banner = nil
        runCommand("Refresh tracking")
        for _ in 0..<50 where store.banner == nil { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertNotNil(store.banner, "⌘K → Refresh tracking")
    }

    func testAddAPackageFromTheInboxPalette() {
        runCommand("Add a package")
        XCTAssertEqual(store.toolScreen, .packages); XCTAssertNotNil(store.packageForm)
    }

    func testEditingAnEmailPackageKeepsItsEmailAndUndoGoesBack() throws {
        store.openTool(.packages)
        let p = try XCTUnwrap(store.shownPackages.first { $0.carrier == .ups })
        var f = PackageForm(p)
        f.name = "Running shoes"
        store.savePackage(f)
        let q = try XCTUnwrap(store.allPackages.first { $0.id == p.id })
        XCTAssertEqual(q.title, "Running shoes"); XCTAssertEqual(q.tracking, p.tracking); XCTAssertEqual(q.eta, p.eta, "only what you changed")
        XCTAssertEqual(store.currentPackage?.id, p.id, "still selected")
        store.undoPackageEdits(q)
        XCTAssertEqual(store.allPackages.first { $0.id == p.id }?.title, p.title)
    }

    func testReadyDraftSendsEditsAndGoesAway() throws {
        let c = try XCTUnwrap(store.allConversations.first { needsReply($0, me: store.me) }, "the sample inbox has an email that needs a reply")
        store.state.readyDrafts[c.id] = ReadyDraft(messageId: c.latest.id, text: "Sounds good, see you then.", why: ["Your writing style"], written: Date())
        store.selectedID = c.id; store.open(c)
        XCTAssertNotNil(store.readyDraft(c))
        XCTAssertTrue(store.commands.contains { $0.title == "Send ready draft" }, "⌘K offers the ready draft")
        press("r", code: 15)
        XCTAssertEqual(store.composing?.draft.body.hasPrefix("Sounds good, see you then."), true, "R opens the ready draft to edit")
        XCTAssertNil(store.readyDraft(c), "and it moves into the reply")
        store.composing = nil
        store.state.readyDrafts[c.id] = ReadyDraft(messageId: c.latest.id, text: "On it.", why: [], written: Date())
        press("\r", code: 36, .command)
        XCTAssertEqual(store.pendingSends.last?.draft.body.hasPrefix("On it."), true, "⌘↵ sends it, with Undo Send")
        press("z", code: 6, .command); store.composing = nil
        store.state.readyDrafts[c.id] = ReadyDraft(messageId: c.latest.id, text: "Maybe.", why: [], written: Date())
        press("#", code: 20, .shift)
        XCTAssertNil(store.state.readyDrafts[c.id], "deleting the email deletes its ready draft")
        press("z", code: 6, .command)
        store.state.readyDrafts[c.id] = ReadyDraft(messageId: c.latest.id, text: "Maybe.", why: [], written: Date())
        store.selectedID = c.id
        runCommand("Throw away ready draft")
        XCTAssertNil(store.readyDraft(c), "Throw away removes it")
        XCTAssertTrue(store.state.readyDrafts[c.id]?.discarded == true, "and Keymail won't write another for this email")
    }

    func testAfterASearchArrowsBrowseResultsAndOpenPanels() async {
        press("/", code: 44); XCTAssertTrue(store.searchOpen, "/ opens search")
        store.searchText = "launch"
        store.runSearch()
        for _ in 0..<50 where store.busy != nil { await Task.yield() }
        let v = store.visible
        XCTAssertFalse(v.isEmpty, "the search finds the sample email")
        store.selectedID = v.first?.id
        if v.count > 1 { press("", code: 125); XCTAssertEqual(store.selectedID, v[1].id, "↓ browses the results") }
        press("", code: 126); XCTAssertEqual(store.selectedID, v.first?.id, "↑ goes back up")
        press("", code: 123); XCTAssertTrue(store.foldersVisible, "← opens the folders panel")
        press("", code: 124); store.sidebarFocused = false
        press("/", code: 44); XCTAssertTrue(store.searchOpen, "/ goes back to the search box")
        let before = store.searchFocus
        press("/", code: 44); XCTAssertEqual(store.searchFocus, before + 1, "/ with the bar already open puts the cursor back in it")
    }

    func testEmailsWithADraftStayInTheInbox() throws {
        let c = try XCTUnwrap(store.allConversations.first { needsReply($0, me: store.me) })
        let before = store.shownTabs.first { (store.tabMembers[$0] ?? []).contains { $0.id == c.id } }
        store.state.splits.append(Split(name: "Needs reply", query: "is:drafted"))   // as first shipped, without "also in inbox"
        store.state = try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(store.state))   // reload, like a relaunch
        store.state.readyDrafts[c.id] = ReadyDraft(messageId: c.latest.id, text: "Yes.", why: [], written: Date())
        XCTAssertTrue((store.tabMembers["Needs reply"] ?? []).contains { $0.id == c.id }, "it's in Needs reply")
        let tab = try XCTUnwrap(before)
        XCTAssertTrue((store.tabMembers[tab] ?? []).contains { $0.id == c.id }, "and still in \(tab)")
    }

    // MARK: Fixes from the Dec 2026 code review

    func testICloudAttachmentsOpenFromTheEmailsOwnFolder() {
        // Trash and Junk used to fall through to INBOX, which could hand back a different email's file with the same UID.
        XCTAssertNil(ICloud.mailbox(forUID: "12"), "a plain UID is an inbox email")
        XCTAssertEqual(ICloud.mailbox(forUID: "trash:12")?.fallback, "Deleted Messages")
        XCTAssertEqual(ICloud.mailbox(forUID: "junk:12")?.fallback, "Junk")
        XCTAssertEqual(ICloud.mailbox(forUID: "sent:12")?.fallback, "Sent Messages")
        XCTAssertEqual(ICloud.mailbox(forUID: "drafts:12")?.fallback, "Drafts")
        XCTAssertEqual(ICloud.mailbox(forUID: "archive:12")?.fallback, "Archive")
    }

    func testLateSearchResultsDontReplaceTheInbox() async throws {
        // A search's server answer arriving after Esc used to turn the Inbox into the old search's results.
        let ic = "t@icloud.com"
        store.state.accounts = [ic]; store.state.icloud = [ic]
        var m = try XCTUnwrap(store.messages.values.first)
        m.account = ic; m.id = "ic-1"; m.threadId = "ic-t"; m.labelIds = ["INBOX", "STARRED"]
        store.messages[m.key] = m
        store.runQuery("is:starred", title: "Starred")
        store.clearSearch()   // back to the Inbox before the answer comes in
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertNil(store.searchResults, "the Inbox stays the Inbox")
        XCTAssertNil(store.folder)
        // While the search is still on screen, its answers do show.
        store.runQuery("is:starred", title: "Starred")
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertEqual(store.searchResults?.contains(ic + "|ic-t"), true)
    }

    func testBackspaceOnlyRemovesARecipientWhenComposeHasTheKeyboard() throws {
        // Backspace in the main window used to delete the last recipient of a compose sitting behind it.
        let v = store.visible
        XCTAssertGreaterThan(v.count, 1)
        let model = ComposeModel(draft: Draft(from: me, account: me), context: v[0])
        model.inline = true
        store.composing = model
        store.selectedID = v[1].id   // reading another email: the reply isn't on screen
        var removed = 0
        store.chipBackspace = { removed += 1; return true }
        press("\u{7f}", code: 51)
        XCTAssertEqual(removed, 0, "the hidden reply keeps its recipients")
        store.selectedID = v[0].id   // its conversation is on screen again
        press("\u{7f}", code: 51)
        XCTAssertEqual(removed, 1, "Backspace in its empty To field still removes the last recipient")
        store.chipBackspace = nil; resetUI()
    }

    func testReopenedDraftHoldsSendUntilItsFilesAreBack() async throws {
        // Sending a reopened draft before its attachments came back sent it without them.
        let c = try XCTUnwrap(store.selected)
        store.openDraft(c)
        let model = try XCTUnwrap(store.composing)
        XCTAssertTrue(model.busy, "Send is off while the draft's ID and files load")
        for _ in 0..<100 where model.busy { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertFalse(model.busy, "and comes back once they're in")
        resetUI()
    }

    func testFailedDeleteOrJunkPutsTheEmailBack() async throws {
        // A Gmail delete the server refused used to hide the email for up to a week.
        // (Tests have no Gmail sign-in, so every server call here fails.)
        for action in ["trash", "junk"] {
            resetUI()
            let c = try XCTUnwrap(store.selected)
            store.undoStack.removeAll()
            action == "trash" ? store.trash() : store.markJunk()
            XCTAssertNil(conv(c.id), "\(action): gone from the list at once")
            for _ in 0..<100 where conv(c.id) == nil { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertNotNil(conv(c.id), "\(action): back once the server says no")
            XCTAssertFalse(store.undoStack.contains { $0.c.id == c.id }, "\(action): nothing left for ⌘Z to undo")
        }
    }

    func testRecipientSuggestionsFollowNewMail() throws {
        // Suggestions are built once per change to the mail, not on every keystroke; new people still show up.
        XCTAssertTrue(contactSuggestions("zed", index: store.contacts).isEmpty)
        var m = try XCTUnwrap(store.messages.values.first)
        m.id = "zed-1"; m.from = "Zed Quill <zed@example.com>"
        store.messages[m.key] = m
        XCTAssertEqual(contactSuggestions("zed", index: store.contacts).map(\.email), ["zed@example.com"])
        XCTAssertEqual(contactSuggestions("zed", index: store.contacts),
                       contactSuggestions("zed", messages: Array(store.messages.values), me: store.me), "same answer as scanning every email")
    }
}

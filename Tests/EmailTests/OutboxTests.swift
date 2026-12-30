import XCTest
import EmailCore
@testable import Email

/// Gmail as it really behaves (checked on a live account, 2026-12-30): sending a draft deletes it, so a draft that's gone was sent.
final class DraftGmail: URLProtocol {
    enum Fault { case none, offline, lostAnswer, lostBeforeGmail, serverError, refused, slowDown, draftVanished }
    nonisolated(unsafe) static var fault = Fault.none
    nonisolated(unsafe) static var drafts: Set<String> = []
    nonisolated(unsafe) static var made = 0
    nonisolated(unsafe) static var sent: [String] = []
    nonisolated(unsafe) static var asked: [String] = []
    static let lock = NSLock()
    static func reset() { lock.withLock { fault = .none; drafts = []; made = 0; sent = []; asked = [] } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let s = request.httpBodyStream {
            s.open(); var b = [UInt8](repeating: 0, count: 65536)
            while true { let n = s.read(&b, maxLength: b.count); if n <= 0 { break }; body.append(contentsOf: b[0..<n]) }
            s.close()
        }
        let path = request.url!.path, method = request.httpMethod ?? "GET"
        var status = 200, json: [String: Any] = ["historyId": "100"], error: URLError.Code?
        Self.lock.withLock {
            Self.asked.append("\(method) \(path) \(String(decoding: body, as: UTF8.self))")
            if Self.fault == .offline { error = .notConnectedToInternet; return }
            if path.hasSuffix("/drafts/send") {
                let id = (try? JSONSerialization.jsonObject(with: body) as? [String: Any])?["id"] as? String ?? ""
                switch Self.fault {
                case .lostBeforeGmail: error = .networkConnectionLost; return
                case .slowDown: status = 429; return
                case .draftVanished: Self.drafts.remove(id); status = 404; return
                case .refused: status = 400; json = ["error": ["message": "Bad address"]]; return
                default: break
                }
                guard Self.drafts.remove(id) != nil else { status = 404; return }
                Self.sent.append(id)
                if Self.fault == .lostAnswer { error = .networkConnectionLost }
                if Self.fault == .serverError { status = 503 }
            } else if path.hasSuffix("/drafts"), method == "POST" {
                Self.made += 1; let id = "d\(Self.made)"; Self.drafts.insert(id)
                json = ["id": id, "message": ["id": "m\(id)", "threadId": "t\(id)"]]
            } else if path.contains("/drafts/") {
                let id = String(path.split(separator: "/").last!)
                if !Self.drafts.contains(id) { status = 404 } else if method == "DELETE" { Self.drafts.remove(id) } else { json = ["id": id] }
            }
        }
        if let error { client?.urlProtocol(self, didFailWithError: URLError(error)); return }
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: json))
        client?.urlProtocolDidFinishLoading(self)
    }
}

@MainActor final class OutboxTests: XCTestCase {
    let me = "outbox@gmail.com", cloud = "outbox@icloud.com"
    var store: AppStore!, real: URLSession!

    override func setUp() async throws {
        NSApplication.shared.setActivationPolicy(.prohibited)   // never takes focus from whoever is using this Mac
        real = GoogleNet.session
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [DraftGmail.self]
        GoogleNet.session = URLSession(configuration: c)
        DraftGmail.reset()
        store = AppStore(); store.state = SavedState(); store.state.accounts = [me, cloud]; store.state.icloud = [cloud]
        store.state.onboarded = true; store.state.undoSendSeconds = 0; store.state.historyIds[me] = "100"
        store.auth.cache[me] = ("test", .distantFuture)
        store.cooldown[cloud] = .distantFuture   // these tests are about sending; never sign in to iCloud
        store.messages = [:]
        let m = Message(id: "m1", threadId: "t1", account: me, from: "Ann <ann@x.com>", to: me, subject: "Hi", labelIds: ["INBOX", "UNREAD"])
        store.messages[m.key] = m
    }
    override func tearDown() async throws { store.outboxRun?.cancel(); store.state = SavedState(); store.flushState(); GoogleNet.session = real }

    private func draft(from: String? = nil) -> Draft {
        var d = Draft(from: from ?? me, account: from ?? me); d.to = "ann@x.com"; d.subject = "Plan"; d.body = "Hello"; return d
    }
    private func sendIt(_ d: Draft? = nil, remindDays: Int? = nil) async {
        await store.deliver(store.addToOutbox(d ?? draft(), remindDays: remindDays))
    }
    /// What the timer does, with the wait between tries already over.
    private func laterTick() async {
        for i in store.state.outbox.indices { store.state.outbox[i].lastTry = .distantPast }
        await store.processDue(); await store.outboxRun?.value
    }

    // MARK: Sending

    func testSendGoesOutOnceAndLeavesTheOutbox() async throws {
        store.sendWithUndo(draft(), remindDays: 3)
        for _ in 0..<200 where DraftGmail.sent.isEmpty || !store.state.outbox.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(DraftGmail.sent, ["d1"]); XCTAssertTrue(store.state.outbox.isEmpty)
        XCTAssertTrue(DraftGmail.drafts.isEmpty, "no leftover draft")
        XCTAssertEqual(store.state.followUps.map(\.threadId), ["td1"], "remind me if no reply still works")
        XCTAssertTrue(DraftGmail.asked.contains { $0.contains("POST") && $0.contains("ann@x.com") }, "with the right recipient")
    }

    func testAnAutosavedDraftIsTheOneSent() async {
        DraftGmail.drafts = ["saved"]
        var d = draft(); d.draftId = "saved"
        await sendIt(d)
        XCTAssertEqual(DraftGmail.sent, ["saved"]); XCTAssertEqual(DraftGmail.made, 0, "no second copy in Drafts")
    }

    func testOfflineWaitsAndThenGoesOutByItself() async {
        DraftGmail.fault = .offline
        await sendIt()
        XCTAssertEqual(store.state.outbox.map(\.status), [.waiting]); XCTAssertNil(store.composing, "nothing pops up")
        XCTAssertTrue(store.banner?.contains("Outbox") == true, "and Keymail says where it is")
        await laterTick(); XCTAssertEqual(store.state.outbox.map(\.status), [.waiting])
        DraftGmail.fault = .none
        await laterTick()
        XCTAssertEqual(DraftGmail.sent.count, 1); XCTAssertTrue(store.state.outbox.isEmpty)
    }

    func testALostAnswerNeverSendsTwice() async {
        for fault in [DraftGmail.Fault.lostAnswer, .serverError] {
            DraftGmail.reset(); DraftGmail.fault = fault
            await sendIt(remindDays: 2)
            XCTAssertEqual(store.state.outbox.map(\.status), [.unconfirmed], "\(fault)")
            DraftGmail.fault = .offline; await laterTick()
            XCTAssertEqual(store.state.outbox.map(\.status), [.unconfirmed], "\(fault): can't ask Gmail yet, so still unknown")
            DraftGmail.fault = .none; await laterTick(); await laterTick()
            XCTAssertEqual(DraftGmail.sent.count, 1, "\(fault): one copy"); XCTAssertEqual(DraftGmail.made, 1, "\(fault)")
            XCTAssertTrue(store.state.outbox.isEmpty, "\(fault): Gmail no longer has the draft, so it was sent")
            XCTAssertEqual(store.state.followUps.count, 1, "\(fault): the reminder is kept"); store.state.followUps = []
        }
    }

    func testASendGmailNeverGotIsSentLater() async {
        DraftGmail.fault = .lostBeforeGmail
        await sendIt()
        XCTAssertEqual(store.state.outbox.map(\.status), [.unconfirmed])
        XCTAssertTrue(store.outboxDue().isEmpty, "gives Gmail a minute before asking")
        DraftGmail.fault = .none; await laterTick()
        XCTAssertEqual(DraftGmail.sent, ["d1"], "the same draft, not a new one"); XCTAssertTrue(store.state.outbox.isEmpty)
    }

    func testScheduledSendWithALostAnswerGoesOutOnce() async {
        DraftGmail.fault = .lostAnswer
        store.schedule(draft(), at: Date().addingTimeInterval(-1), remindDays: nil)
        await store.processDue(); await store.outboxRun?.value
        XCTAssertTrue(store.state.scheduled.isEmpty)
        for _ in 0..<3 { await laterTick() }
        XCTAssertEqual(DraftGmail.sent.count, 1); XCTAssertTrue(store.state.outbox.isEmpty)
    }

    func testARefusedEmailStaysWithTheReasonAndIsNotRetried() async {
        DraftGmail.fault = .refused
        await sendIt()
        XCTAssertEqual(store.state.outbox.map(\.status), [.refused])
        XCTAssertTrue(store.state.outbox[0].error?.contains("Bad address") == true)
        DraftGmail.fault = .none; await laterTick()
        XCTAssertTrue(DraftGmail.sent.isEmpty, "waits for you")
    }

    func testADraftThatVanishedAfterAClearNoIsNotCalledSent() async {
        for fault in [DraftGmail.Fault.slowDown, .draftVanished] {
            DraftGmail.reset(); DraftGmail.fault = fault
            await sendIt()
            XCTAssertEqual(store.state.outbox.map(\.status), [.waiting], "\(fault)")
            DraftGmail.drafts = []; DraftGmail.fault = .none   // deleted in Gmail on the web
            await laterTick()
            XCTAssertEqual(DraftGmail.sent.count, 1, "\(fault): it really goes out"); XCTAssertTrue(store.state.outbox.isEmpty)
        }
    }

    func testAnEmailBeingCheckedCantBeEditedIntoASecondCopy() async {
        DraftGmail.fault = .lostAnswer
        await sendIt()
        store.editOutbox(store.state.outbox[0])
        XCTAssertNil(store.composing); XCTAssertEqual(store.state.outbox.count, 1)
        store.sendNow(store.state.outbox[0])   // "Check now"
        DraftGmail.fault = .none
        for _ in 0..<200 where !store.state.outbox.isEmpty { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(DraftGmail.sent.count, 1); XCTAssertTrue(store.state.outbox.isEmpty)
    }

    func testQuittingWaitsForASendUnderWay() async {
        let id = UUID(); store.delivering.insert(id)
        Task { try? await Task.sleep(for: .milliseconds(150)); store.delivering.remove(id) }
        await store.flushPendingSends()
        XCTAssertTrue(store.delivering.isEmpty)
    }

    func testUnconfirmedICloudMailIsNeverResentByItself() async {
        let id = store.addToOutbox(draft(from: cloud), remindDays: nil)
        store.state.outbox[0].status = .unconfirmed; store.state.outbox[0].handedOver = true
        await laterTick()
        XCTAssertEqual(store.state.outbox.map(\.id), [id]); XCTAssertEqual(store.state.outbox[0].status, .unconfirmed)
        XCTAssertEqual(store.state.outbox[0].lastTry, .distantPast, "not even tried")
    }

    func testQuittingMidSendKeepsTheEmail() {
        _ = store.addToOutbox(draft(), remindDays: nil); _ = store.addToOutbox(draft(), remindDays: nil)
        store.state.outbox[0].status = .sending
        store.state.outbox[1].status = .sending; store.state.outbox[1].handedOver = true; store.state.outbox[1].draft.draftId = "d9"
        store.flushState()
        let back = AppStore().state.outbox
        XCTAssertEqual(back.map(\.status), [.waiting, .unconfirmed], "never handed over: send it. Handed over: ask Gmail first")
        XCTAssertEqual(back.last?.draft.draftId, "d9")
    }

    func testQuittingDuringUndoSendKeepsWhatCantGoOut() async {
        store.state.undoSendSeconds = 30; DraftGmail.fault = .offline
        store.sendWithUndo(draft(), remindDays: nil)
        await store.flushPendingSends()
        XCTAssertEqual(store.state.outbox.map(\.status), [.waiting])
    }

    func testTheSameEmailIsNotSentTwiceAtOnce() async {
        let id = store.addToOutbox(draft(), remindDays: nil)
        async let a: Void = store.deliver(id)
        async let b: Void = store.deliver(id)
        _ = await (a, b)
        XCTAssertEqual(DraftGmail.sent.count, 1); XCTAssertEqual(DraftGmail.made, 1)
    }

    /// Exit codes and messages copied from curl 8.14 against a server that failed at each step.
    func testWhatCurlSaysAboutAnEmail() {
        let seen: [(Int32, String, SendOutcome)] = [
            (6, "curl: (6) Could not resolve host: smtp.mail.me.com", .waiting),
            (7, "curl: (7) Failed to connect to 127.0.0.1 port 1 after 0 ms: Could not connect to server", .waiting),
            (28, "curl: (28) Connection timed out after 3002 milliseconds", .waiting),
            (55, "curl: (55) RCPT failed: 451", .waiting),
            (55, "curl: (55) RCPT failed: 550", .refused),
            (8, "curl: (8) Weird server reply", .refused),
            (67, "curl: (67) Login denied", .refused),
            (56, "curl: (56) response reading failed (errno: 36)", .unconfirmed),
            (28, "curl: (28) server response timeout", .unconfirmed),
            (55, "curl: (55) Send failure: Broken pipe", .unconfirmed)]
        for (code, said, want) in seen { XCTAssertEqual(smtpOutcome(exit: code, stderr: said, timedOut: false), want, said) }
        XCTAssertEqual(smtpOutcome(exit: 15, stderr: "", timedOut: true), .unconfirmed)
    }

    // MARK: The Outbox screen

    func testEditDeleteAndUndoFromTheOutbox() async throws {
        DraftGmail.fault = .refused; await sendIt(); DraftGmail.fault = .none
        store.openTool(.outbox)
        XCTAssertTrue(store.handleOutboxKey(code: 0, ch: "#"))
        XCTAssertTrue(store.state.outbox.isEmpty)
        for _ in 0..<100 where !DraftGmail.drafts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(DraftGmail.drafts.isEmpty, "its saved draft goes too")
        XCTAssertTrue(store.undoOutboxDelete()); XCTAssertEqual(store.state.outbox.map(\.draft.body), ["Hello"])
        XCTAssertTrue(store.outboxDue(.distantFuture).isEmpty, "undo brings it back without sending it")
        XCTAssertTrue(store.handleOutboxKey(code: 36, ch: "\r"))
        XCTAssertTrue(store.state.outbox.isEmpty); XCTAssertEqual(store.composing?.draft.body, "Hello", "Return opens it to edit")
        store.composing = nil
    }

    // MARK: Changes the server never got

    func testArchivingOfflinePutsTheEmailBack() async {
        DraftGmail.fault = .offline
        store.selectedID = me + "|t1"; store.markDone()
        await store.serverWork[me + "|t1"]?.value
        XCTAssertTrue(store.messages[me + "|m1"]?.labelIds.contains("INBOX") == true, "Gmail still has it in the inbox, so Keymail does too")
        XCTAssertTrue(store.banner?.contains("back in your inbox") == true)
        XCTAssertFalse(store.undoStack.contains { $0.c.id == me + "|t1" }, "nothing for ⌘Z to undo")
        DraftGmail.fault = .none
        store.modify(store.allConversations[0], remove: ["INBOX"])
        await store.serverWork[me + "|t1"]?.value
        XCTAssertFalse(store.messages[me + "|m1"]?.labelIds.contains("INBOX") == true, "online it archives as before")
    }

    func testAFailedChangeOnlyTakesItselfBack() {
        let c = store.allConversations[0]
        store.messages[me + "|m1"]?.labelIds = ["STARRED"]   // archived (failing) and starred since
        store.undoLabels(c, added: [], removed: ["INBOX"])
        XCTAssertEqual(Set(store.messages[me + "|m1"]!.labelIds), ["STARRED", "INBOX"], "the star is kept, and unread isn't touched")
    }

    func testAutoArchiveTriesAgainOnceTheAccountAnswers() async {
        store.state.muted = [me + "|t1"]; store.cooldown[me] = .distantFuture
        store.applyInboxRules()
        XCTAssertNil(store.serverWork[me + "|t1"], "not while its server isn't answering")
        store.cooldown[me] = nil; store.applyInboxRules()
        await store.serverWork[me + "|t1"]?.value
        XCTAssertTrue(DraftGmail.asked.contains { $0.contains("threads/t1/modify") })
    }

    // MARK: Signing out

    func testSigningOutReturnsRemindersToTheInbox() async throws {
        store.state.snoozes = [Snooze(account: me, threadId: "t1", until: .distantFuture, ifNoReply: false),
                               Snooze(account: me, threadId: "t2", until: .distantFuture, ifNoReply: false)]
        store.removeAccount(me)
        for _ in 0..<200 where store.state.accounts.contains(me) { try await Task.sleep(for: .milliseconds(10)) }
        for t in ["t1", "t2"] { XCTAssertTrue(DraftGmail.asked.contains { $0.contains("threads/\(t)/modify") && $0.contains("INBOX") }, t) }
        XCTAssertEqual(store.state.accounts, [cloud]); XCTAssertTrue(store.state.snoozes.isEmpty)
    }

    func testSigningOutOfflineStillSignsOutAndSaysWhereTheEmailsAre() async throws {
        DraftGmail.fault = .offline
        store.state.snoozes = [Snooze(account: me, threadId: "t1", until: .distantFuture, ifNoReply: false)]
        store.removeAccount(me)
        for _ in 0..<200 where store.state.accounts.contains(me) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(store.state.accounts, [cloud])
        XCTAssertTrue(store.banner?.contains(Gmail.snoozeLabel) == true, store.banner ?? "no banner")
    }

    // MARK: Damaged settings

    func testOneDamagedEntryDoesntWipeTheList() throws {
        var s = SavedState(); s.snippets = ["A", "B", "C"].map { Snippet(name: $0, body: $0) }
        s.outbox = [OutboxItem(draft: draft(), remindDays: nil), OutboxItem(draft: draft(), remindDays: nil)]
        var j = try JSONSerialization.jsonObject(with: JSONEncoder().encode(s)) as! [String: Any]
        for (key, field) in [("snippets", "body"), ("outbox", "draft")] {
            var list = j[key] as! [[String: Any]]; list[1][field] = nil; j[key] = list
        }
        let back = try JSONDecoder().decode(SavedState.self, from: JSONSerialization.data(withJSONObject: j))
        XCTAssertEqual(back.snippets.map(\.name), ["A", "C"]); XCTAssertEqual(back.outbox.count, 1)
        s.snippets = []
        XCTAssertTrue(try JSONDecoder().decode(SavedState.self, from: JSONEncoder().encode(s)).snippets.isEmpty, "deleting them all still sticks")
    }
}

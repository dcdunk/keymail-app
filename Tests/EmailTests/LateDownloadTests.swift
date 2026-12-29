import XCTest
import EmailCore
@testable import Email

/// Stands in for Gmail's servers: answers what `reply` says, and holds an answer back until the test lets it go.
final class FakeGoogle: URLProtocol {
    struct Answer { var json: [String: Any] = [:]; var status = 200; var hold: DispatchSemaphore? }
    nonisolated(unsafe) static var reply: (URLRequest) -> Answer = { _ in Answer() }
    nonisolated(unsafe) static var asked: [String] = []
    static let lock = NSLock()
    static func wasAsked(_ part: String) -> Bool { lock.lock(); defer { lock.unlock() }; return asked.contains { $0.contains(part) } }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        let a = Self.reply(request)
        Self.lock.lock(); Self.asked.append("\(request.httpMethod ?? "") \(request.url!.path)"); Self.lock.unlock()
        DispatchQueue.global().async { [self] in
            _ = a.hold?.wait(timeout: .now() + 10)
            client?.urlProtocol(self, didReceive: HTTPURLResponse(url: request.url!, statusCode: a.status, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: a.json))
            client?.urlProtocolDidFinishLoading(self)
        }
    }
}

/// Opening an email asks Gmail for the whole thread, and a check for new mail may be under way too. Delete the email before
/// the answer lands and the answer, written before the delete, used to put it back: you had to delete it twice.
@MainActor final class LateDownloadTests: XCTestCase {
    let me = "late@gmail.com"
    var store: AppStore!
    var realSession: URLSession!
    var id: String { me + "|t1" }

    override func setUp() async throws {
        realSession = GoogleNet.session
        let c = URLSessionConfiguration.ephemeral; c.protocolClasses = [FakeGoogle.self]
        GoogleNet.session = URLSession(configuration: c)
        FakeGoogle.asked = []; FakeGoogle.reply = { _ in .init() }
        store = AppStore(); store.state = SavedState(); store.state.accounts = [me]; store.state.onboarded = true
        store.auth.cache[me] = ("test", .distantFuture)
        store.messages = [:]
        store.keep([email("m1", "t1"), email("m2", "t2", ago: 7200)], asked: Date())
        store.goTab(inboxTab)
    }
    override func tearDown() async throws { GoogleNet.session = realSession }

    func gmailJSON(_ id: String, _ thread: String, labels: [String] = ["INBOX"], ago: Double = 3600) -> [String: Any] {
        ["id": id, "threadId": thread, "labelIds": labels, "snippet": "hi", "internalDate": String(Int((Date().timeIntervalSince1970 - ago) * 1000)),
         "payload": ["mimeType": "text/plain", "headers": [["name": "From", "value": "Ann <ann@x.com>"], ["name": "Subject", "value": "Hello"]],
                     "body": ["data": "aGk"]]]
    }
    func email(_ id: String, _ thread: String, ago: Double = 3600) -> Message { parseMessage(gmailJSON(id, thread, ago: ago), account: me)! }
    func until(_ what: String, _ ok: @escaping () -> Bool) async throws {
        for _ in 0..<500 { if ok() { return }; try await Task.sleep(for: .milliseconds(10)) }
        XCTFail("never happened: \(what)")
    }
    var onScreen: Bool { store.allConversations.contains { $0.id == id && $0.inInbox } }

    /// Opens t1 with Gmail's answer held back, runs `act`, waits until the server confirmed it, then lets the answer land.
    func openThen(_ act: @escaping () -> Void, confirmedBy path: String) async throws {
        let hold = DispatchSemaphore(value: 0)
        let thread: [String: Any] = ["messages": [gmailJSON("m0", "t1", ago: 9000), gmailJSON("m1", "t1")]]   // m0: an older one not on this Mac
        FakeGoogle.reply = { r in r.httpMethod == "GET" && r.url!.path.hasSuffix("/threads/t1") ? .init(json: thread, hold: hold) : .init() }
        store.open(store.allConversations.first { $0.id == id }!)
        try await until("thread asked for") { FakeGoogle.wasAsked("GET /gmail/v1/users/me/threads/t1") }
        act()
        try await until("server told") { FakeGoogle.wasAsked(path) }
        await store.serverWork[id]?.value
        XCTAssertFalse(onScreen)
        hold.signal()
        try await Task.sleep(for: .milliseconds(400))
    }

    func testDeletingWhileTheEmailIsStillLoadingTakesOneTry() async throws {
        try await openThen({ self.store.trash() }, confirmedBy: "/threads/t1/trash")
        XCTAssertFalse(onScreen, "Gmail's late answer must not bring a deleted email back")
    }

    func testJunkWhileTheEmailIsStillLoadingTakesOneTry() async throws {
        try await openThen({ self.store.markJunk() }, confirmedBy: "/threads/t1/modify")
        XCTAssertFalse(onScreen)
    }

    func testDoneWhileTheEmailIsStillLoadingTakesOneTry() async throws {
        try await openThen({ self.store.markDone() }, confirmedBy: "/threads/t1/modify")
        XCTAssertFalse(onScreen)
    }

    /// A check for new mail that started before the server handled the delete.
    func testMailCheckUnderWayDoesNotBringADeletedEmailBack() async throws {
        let hold = DispatchSemaphore(value: 0), one = gmailJSON("m1", "t1"), reply = gmailJSON("m3", "t1", ago: -60)
        store.state.historyIds[me] = "1"
        func added(_ id: String) -> [String: Any] { ["messagesAdded": [["message": ["id": id, "threadId": "t1", "labelIds": ["INBOX"]]]]] }
        let history: [String: Any] = ["historyId": "2", "history": [added("m1"), added("m3")]]
        FakeGoogle.reply = { r in
            let p = r.url!.path
            if p.hasSuffix("/history") { return .init(json: history, hold: hold) }
            if p.hasSuffix("/messages/m1") { return .init(json: one) }
            if p.hasSuffix("/messages/m3") { return .init(json: reply) }
            return .init()
        }
        store.selectedID = id
        let check = Task { try await store.sync(me) }
        try await until("history asked for") { FakeGoogle.wasAsked("/history") }
        store.trash()
        await store.serverWork[id]?.value
        hold.signal()
        try await check.value
        XCTAssertNil(store.messages[me + "|m1"], "the deleted email stays deleted")
        XCTAssertNotNil(store.messages[me + "|m3"], "a new reply in the same conversation still arrives")
    }

    func testUndoAndLaterDownloadsStillBringItBack() async throws {
        store.selectedID = id
        store.trash()
        await store.serverWork[id]?.value
        let before = Date.distantPast
        store.keep([email("m1", "t1")], asked: before)
        XCTAssertFalse(onScreen)
        store.keep([email("m1", "t1")], asked: Date())
        XCTAssertTrue(onScreen, "moved back to the inbox somewhere else: the next check shows it")

        store.selectedID = id
        store.trash(); store.undo()
        XCTAssertTrue(onScreen, "⌘Z")
        store.keep([email("m1", "t1")], asked: before)
        XCTAssertTrue(onScreen)
    }

    func testARefusedDeletePutsTheEmailBack() async throws {
        FakeGoogle.reply = { r in r.url!.path.hasSuffix("/trash") ? .init(status: 400) : .init() }
        store.selectedID = id
        store.trash()
        XCTAssertFalse(onScreen)
        await store.serverWork[id]?.value
        XCTAssertTrue(onScreen)
        store.keep([email("m1", "t1")], asked: .distantPast)
        XCTAssertTrue(onScreen)
    }
}

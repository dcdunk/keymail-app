import AppKit
import SwiftUI
import EmailCore
import CryptoKit

extension AppStore {
    // MARK: Triage actions (optimistic: update locally, then tell Gmail)

    func modify(_ c: Conversation, add: [String] = [], remove: [String] = []) {
        if add.contains("INBOX") { left[c.id] = nil } else if remove.contains("INBOX") { markLeft(c) }
        for m in c.messages {
            var labels = m.labelIds.filter { !remove.contains($0) }
            if m.id == c.latest.id || !add.contains("INBOX") { labels += add.filter { !labels.contains($0) } }
            messages[m.key]?.labelIds = labels
        }
        serially(c.id) { [self] in
            do {
                if isICloud(c.account) { try await icloudModify(c, add: add, remove: remove) }
                else if isMicrosoft(c.account) { try await graphModify(c, add: add, remove: remove) }
                else { try await gmail(c.account).modifyThread(c.threadId, add: add, remove: remove) }
                if remove.contains("INBOX") { confirmLeft(c) }
            } catch {
                if remove.contains("INBOX") { left[c.id] = nil }
                report(error); undoLabels(c, added: add, removed: remove); try? await sync(c.account)
            }
        }
    }

    /// The server never got a change, so take it back here too: an email archived offline stayed hidden in Keymail while
    /// it sat in the inbox everywhere else, because Gmail only reports what changed. Reverses just this change, so a
    /// later one that's still on its way isn't lost.
    func undoLabels(_ c: Conversation, added: [String], removed: [String]) {
        guard !AppFlavor.isDemo else { return }   // demo accounts have no server, so every change "fails"
        for m in c.messages {
            guard let now = messages[m.key]?.labelIds else { continue }
            messages[m.key]?.labelIds = now.filter { !added.contains($0) || m.labelIds.contains($0) }
                + removed.filter { m.labelIds.contains($0) && !now.contains($0) }
        }
        guard removed.contains("INBOX"), c.inInbox else { return }
        undoStack.removeAll { $0.c.id == c.id && $0.kind == .done }
        state.autoArchived.removeAll { $0 == c.id }   // Auto Archive tries again once the account answers
        banner = "Couldn't archive “\(c.latest.subject)”, so it's back in your inbox."
    }

    /// This conversation is on its way out of the inbox: downloads already under way must not bring it back (see `keep`).
    /// A reply that comes in later still arrives. The latest email counts too, for senders whose clock runs ahead.
    func markLeft(_ c: Conversation) { left[c.id] = (max(Date(), c.latest.date), .distantFuture) }
    /// The server has moved it, so whatever is asked for from now on is right.
    func confirmLeft(_ c: Conversation) { left[c.id]?.confirmed = Date() }

    /// Gmail labels → Microsoft Graph: UNREAD = isRead, STARRED = flag, INBOX = Inbox vs Archive folder.
    func graphModify(_ c: Conversation, add: [String], remove: [String]) async throws {
        let g = graph(c.account), ids = c.messages.map(\.id)
        if remove.contains("UNREAD") { for id in ids { try await g.setRead(id, true) } }
        if add.contains("UNREAD") { try await g.setRead(c.latest.id, false) }
        if add.contains("STARRED") { try await g.setFlagged(c.latest.id, true) }
        if remove.contains("STARRED") { for id in ids { try await g.setFlagged(id, false) } }
        // Your copies in Sent Items stay put: only the inbox emails move to Archive.
        if remove.contains("INBOX") { for m in c.messages where !m.labelIds.contains("SENT") { try await g.move(m.id, to: "archive") } }
        if add.contains("INBOX") { try await g.move(c.latest.id, to: "inbox") }
    }

    /// Gmail labels → IMAP: INBOX removal = archive, UNREAD = \Seen, STARRED = \Flagged.
    func icloudModify(_ c: Conversation, add: [String], remove: [String]) async throws {
        // Only INBOX UIDs (plain numbers): Sent/Archive copies carry prefixed ids from their own mailbox.
        let ic = icloud(c.account), uids = c.messages.map(\.id).filter { Int($0) != nil }
        guard let last = uids.last else { return }
        if remove.contains("UNREAD") { try await ic.setFlag(uids, "\\Seen", on: true) }
        if add.contains("UNREAD") { try await ic.setFlag([last], "\\Seen", on: false) }
        if add.contains("STARRED") { try await ic.setFlag([last], "\\Flagged", on: true) }
        if remove.contains("STARRED") { try await ic.setFlag(uids, "\\Flagged", on: false) }
        if remove.contains("INBOX") { try await ic.move(uids, to: "archive") }
    }

    /// Removes the selection from the list and picks the next row, like Superhuman.
    func advance(after c: Conversation) {
        let v = visible
        if let i = v.firstIndex(where: { $0.id == c.id }) {
            selectedID = i + 1 < v.count ? v[i + 1].id : (i > 0 ? v[i - 1].id : nil)
        } else { selectedID = nil } // opened from outside the list (context panel): back to the list
        if selectedID == nil { threadOpen = false }
        // Settings → General: finishing the last unread email (done, delete, remind…) goes back to the inbox
        // instead of opening the next, already-read one.
        if threadOpen, UserDefaults.standard.object(forKey: "backToInboxWhenDone") as? Bool ?? true,
           !v.contains(where: { $0.id != c.id && $0.isUnread }) { threadOpen = false }
    }

    // MARK: Undo (⌘Z) for delete and Done

    enum UndoKind { case trash, done, junk }

    /// Runs one conversation's server calls in the order they were made. ⌘Z right after # used to race the trash:
    /// if the undo reached the server first, the trash landed last and the email was gone.
    func serially(_ id: String, _ work: @escaping @MainActor () async -> Void) {
        let before = serverWork[id]
        serverWork[id] = Task { await before?.value; await work() }
    }

    /// Gmail's steps to take a conversation back out of Trash, Spam or Done. Gmail drops INBOX when it trashes a thread
    /// and untrash doesn't add it back, so without the INBOX step an undone delete landed in All Mail.
    static func gmailRestore(from kind: UndoKind, toInbox: Bool) -> (untrash: Bool, add: [String], remove: [String]) {
        let inbox = toInbox ? ["INBOX"] : []
        switch kind {
        case .trash: return (true, inbox, [])
        case .junk: return (false, inbox, ["SPAM"])
        case .done: return (false, inbox, [])
        }
    }

    // MARK: Undo send

    struct PendingSend { let id = UUID(); let draft: Draft; let remindDays: Int?; let task: Task<Void, Never> }

    /// Closes compose, waits the undo window, then sends through the Outbox, where it stays if it can't go out.
    func sendWithUndo(_ d: Draft, remindDays: Int?) {
        var d = d
        if d.messageId == nil {
            let domain = parseAddresses(d.from).first?.email.split(separator: "@").last.map(String.init) ?? "email.local"
            d.messageId = "<\(UUID().uuidString)@\(domain)>"
        }
        composing = nil
        let delay = state.undoSendSeconds
        let task = Task { [weak self] in
            if delay > 0 { try? await Task.sleep(nanoseconds: UInt64(delay) * 1_000_000_000) }
            guard let self, !Task.isCancelled else { return }
            self.pendingSends.removeAll { $0.draft.messageId == d.messageId }
            await self.deliver(self.addToOutbox(d, remindDays: remindDays))
            await self.tick()
        }
        pendingSends.append(PendingSend(draft: d, remindDays: remindDays, task: task))
        banner = delay > 0 ? "Sending in \(delay)s… ⌘Z to undo." : nil
    }

    /// Reopens an email that didn't go out (`error`) or that you took back (nil). While you're writing another one it
    /// waits, saved on this Mac, and opens when you close that one.
    func giveBack(_ d: Draft, remindDays: Int?, error: String?) {
        if let open = composing, !open.draft.isBlank || open.draftMessage != nil {
            state.unsent.append(UnsentEmail(draft: d, remindDays: remindDays, error: error))
            let name = "“\(d.subject.isEmpty ? "(no subject)" : d.subject)”"
            banner = "\(error == nil ? "Send cancelled." : "\(name) wasn't sent.") \(error == nil ? name : "It") opens when you close this draft."
            return
        }
        let m = ComposeModel(draft: d, context: nil); m.remindDays = remindDays; m.error = error
        composing = m
        if error == nil { banner = "Send cancelled. Your draft is back." }
    }

    /// The next email that was waiting for the compose window to be free.
    func openNextUnsent() {
        guard !state.unsent.isEmpty else { return }
        DispatchQueue.main.async { [self] in   // after whatever closed the last draft, which may open another right away
            guard composing == nil, !state.unsent.isEmpty else { return }
            let next = state.unsent.removeFirst()
            giveBack(next.draft, remindDays: next.remindDays, error: next.error)
        }
    }

    /// Quitting while an email waits out its undo window: send it now instead of dropping it. If it can't go out,
    /// it stays in the Outbox and goes out next time.
    func flushPendingSends() async {
        let waiting = pendingSends
        pendingSends.removeAll()
        for p in waiting {
            p.task.cancel()
            await deliver(addToOutbox(p.draft, remindDays: p.remindDays))
        }
        // One already on its way gets 20 seconds to finish, or it would read "may have been sent" next time.
        for _ in 0..<200 where !delivering.isEmpty { try? await Task.sleep(for: .milliseconds(100)) }
    }

    func undo() {
        if let p = pendingSends.popLast() {
            p.task.cancel()
            giveBack(p.draft, remindDays: p.remindDays, error: nil)
            return
        }
        guard let (c, kind) = undoStack.popLast() else { banner = "Nothing to undo."; return }
        // Put it back on screen right away, exactly as it was (an email deleted from Done goes back to Done), then tell the server.
        for m in c.messages { messages[m.key] = m }
        selectedID = c.id
        let place = c.inInbox ? "inbox" : "Done"
        banner = kind == .trash ? "Restored from Trash." : kind == .junk ? "Not junk. Moved back to \(place)." : "Moved back to inbox."
        moveToInboxOnServer(c, from: kind, toInbox: c.inInbox)
    }

    /// Tells the account's server to put these emails back in the inbox (or Done, `toInbox: false`).
    /// `notMoved` runs if the server refused the move.
    func moveToInboxOnServer(_ c: Conversation, from kind: UndoKind, toInbox: Bool = true, notMoved: @escaping () -> Void = {}) {
        left[c.id] = nil
        serially(c.id) { [self] in
            var moved = false
            do {
                if isICloud(c.account) {
                    try await icloud(c.account).restore(messageIds: c.messages.map(\.messageIdHeader),
                                                             from: kind == .trash ? "trash" : kind == .junk ? "junk" : "archive",
                                                             to: toInbox ? "inbox" : "archive")
                    moved = true
                    // UIDs change when iCloud moves mail, so drop the old copies and re-fetch.
                    for m in c.messages { messages[m.key] = nil }
                    try await syncICloud(c.account)
                } else if isMicrosoft(c.account) {
                    // IDs are immutable (see GraphMail), so the same IDs work after the move.
                    // Only what was in the inbox: your sent replies stay in Sent Items (Done and Trash skip them too).
                    for m in c.messages where !m.labelIds.contains("SENT") && !m.labelIds.contains("DRAFT") {
                        try await graph(c.account).move(m.id, to: toInbox ? "inbox" : "archive")
                    }
                } else {
                    let g = gmail(c.account), steps = Self.gmailRestore(from: kind, toInbox: toInbox)
                    if steps.untrash { try await g.untrashThread(c.threadId) }
                    if !steps.add.isEmpty || !steps.remove.isEmpty { try await g.modifyThread(c.threadId, add: steps.add, remove: steps.remove) }
                }
            } catch {
                if !moved { notMoved() }
                report(error); try? await sync(c.account)
            }
        }
    }

    func markDone() {
        guard let c = selected else { return }
        // Already out of the inbox (Done, Sent, Trash): nothing to do, and no undo that would push it into the inbox.
        guard c.inInbox else { banner = "That email is already out of your inbox."; return }
        advance(after: c)
        undoStack.append((c, .done))
        modify(c, remove: ["INBOX"])
        state.bumped[c.id] = nil
        if threadOpen, let s = selected { open(s) }
    }

    func trash() {
        guard let c = selected else { return }
        if c.messages.allSatisfy({ $0.labelIds.contains("DRAFT") }) { discardDrafts(c); return }
        // Gmail ignores trashing what's already there, so it would come back, and ⌘Z would push it into the inbox.
        guard !c.inTrash else { banner = "That email is already in Trash."; return }
        advance(after: c)
        undoStack.append((c, .trash))
        banner = "Moved to Trash. ⌘Z to undo."
        markLeft(c)
        for m in c.messages { messages[m.key] = nil }
        state.readyDrafts[c.id] = nil   // a reply Keymail wrote for it goes too
        if threadOpen, let s = selected { open(s) }   // like Done: the next email opens (read, fully loaded)
        serially(c.id) { [self] in
            do {
                if isICloud(c.account) { try await icloud(c.account).move(icloudMovable(c), to: "trash") }
                else if isMicrosoft(c.account) { for m in c.messages where !m.labelIds.contains("SENT") { try await graph(c.account).move(m.id, to: "deleteditems") } }
                else { try await gmail(c.account).trashThread(c.threadId) }
                confirmLeft(c)
            } catch { report(error); putBack(c) }
        }
    }

    /// Junk (!): moves the email to the account's spam folder, which also teaches the provider's spam filter
    /// (Gmail's Report spam, iCloud's and Outlook's Junk). ⌘Z puts it back.
    func markJunk() {
        guard let c = selected else { return }
        guard !c.inSpam else { banner = "That email is already in Spam."; return }
        advance(after: c)
        undoStack.append((c, .junk))
        banner = "Marked as junk. ⌘Z to undo."
        markLeft(c)
        for m in c.messages { messages[m.key] = nil }
        state.readyDrafts[c.id] = nil
        if threadOpen, let s = selected { open(s) }
        serially(c.id) { [self] in
            do {
                if isICloud(c.account) { try await icloud(c.account).move(icloudMovable(c), to: "junk") }
                else if isMicrosoft(c.account) { for m in c.messages where !m.labelIds.contains("SENT") { try await graph(c.account).move(m.id, to: "junkemail") } }
                else { try await gmail(c.account).modifyThread(c.threadId, add: ["SPAM"], remove: ["INBOX"]) }
                confirmLeft(c)
            } catch { report(error); putBack(c) }
        }
    }

    /// Delete or Junk failed on the server: show the emails again, as they still are there. Gmail's quick sync only
    /// reports changes, so without this they stayed hidden until a full resync (up to a week).
    func putBack(_ c: Conversation) {
        guard !AppFlavor.isDemo else { return }   // demo accounts have no server, so every move "fails"
        left[c.id] = nil
        for m in c.messages where messages[m.key] == nil { messages[m.key] = m }
        undoStack.removeAll { $0.c.id == c.id }   // nothing to undo; ⌘Z must not act on it
    }

    /// Not junk: the emails in the spam folder go back to the inbox. If the server refuses, they return to Spam on screen too.
    func markNotJunk() {
        guard let c = selected, c.inSpam else { return }
        undoStack.removeAll()   // ! junks it again; ⌘Z must not undo some older action instead
        let inSpamList = folder == "Spam"
        if inSpamList {
            advance(after: c)
            searchResults?.remove(c.id)   // the list is a saved set of ids, so it would stay on screen otherwise
        }
        let spam = c.messages.filter { $0.labelIds.contains("SPAM") }
        for var m in spam {
            m.labelIds = m.labelIds.filter { $0 != "SPAM" && $0 != "INBOX" } + ["INBOX"]
            messages[m.key] = m
        }
        banner = "Not junk. Moved back to inbox."
        if inSpamList, threadOpen, let s = selected { open(s) }
        var moving = c
        moving.messages = spam
        moveToInboxOnServer(moving, from: .junk) { [weak self] in
            guard let self, !AppFlavor.isDemo else { return }   // demo accounts have no server, so every move "fails"
            for m in spam { self.messages[m.key] = m }
            if inSpamList, self.folder == "Spam" { self.searchResults?.insert(c.id) }
        }
    }

    /// iCloud ids that can move: inbox UIDs ("12") and copies in Done or Junk ("archive:12"). Your Sent copies stay put,
    /// like Outlook's. Trashing a Done email used to skip it on the server, so it came back.
    func icloudMovable(_ c: Conversation) -> [String] {
        c.messages.map(\.id).filter { Int($0) != nil || $0.hasPrefix("archive:") || $0.hasPrefix("junk:") }
    }

    /// The ! key and the junk button: junk, or take it back out if it's already in Spam.
    func toggleJunk() {
        selected?.inSpam == true ? markNotJunk() : markJunk()
    }
}

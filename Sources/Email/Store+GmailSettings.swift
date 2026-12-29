import AppKit
import SwiftUI
import EmailCore
import CryptoKit

extension AppStore {
    // MARK: Gmail settings (out of office, signature sync, labels)

    var gmailAccounts: [String] { state.accounts.filter { isGmail($0) } }

    /// Runs a settings call; an account signed in before Keymail asked for settings access is flagged instead of erroring.
    /// A success doesn't clear the flag: Google lets you *read* settings without the permission, only saving needs it,
    /// so only the granted-scopes check (checkSettingsAccess) decides when the permission is really there.
    func settingsCall<T>(_ a: String, _ f: () async throws -> T) async -> T? {
        do { return try await f() }
        catch let e as HTTPError where e.needsMorePermission {
            AuthLog.log.notice("settings call 403 for \(a, privacy: .public): \(e.body.prefix(200), privacy: .public)")
            needsSettingsAccess.insert(a); return nil
        }
        catch { report(error); return nil }
    }

    /// Flags accounts whose sign-in predates the settings permission, so the Grant access button shows up front.
    func checkSettingsAccess(_ a: String) async {
        let scopes = await auth.grantedScopes(a)
        AuthLog.log.notice("tokeninfo \(a, privacy: .public): \(scopes.map { $0.components(separatedBy: "/").last ?? $0 }.sorted().joined(separator: ","), privacy: .public)")
        if !scopes.isEmpty, !scopes.contains(GoogleAuth.settingsScope) { needsSettingsAccess.insert(a) }
        else if scopes.contains(GoogleAuth.settingsScope) { needsSettingsAccess.remove(a) }
    }

    func loadVacations() async {
        for a in gmailAccounts { if let v = await settingsCall(a, { try await gmail(a).vacation() }) { vacations[a] = v } }
    }

    func saveVacation(_ v: Vacation, for a: String) async -> Bool {
        guard await settingsCall(a, { try await gmail(a).setVacation(v) }) != nil else { return false }
        vacations[a] = v
        banner = v.enabled ? "Out of office is on for \(label(a))." : "Out of office is off for \(label(a))."
        return true
    }

    /// Signs in again so Google can grant the settings permission (no mail reload needed).
    /// Asks Google again for `account` only, then trusts what Google says was granted in that same answer.
    func grantSettingsAccess(for account: String) {
        Task {
            busy = "Approve the new permission in your browser…"
            defer { busy = nil }
            do {
                let r = try await auth.signIn(hint: account)
                banner = settingsGrantOutcome(requested: account, signedIn: r.email, scopes: r.scopes)
                if r.email.lowercased() == account.lowercased() {
                    if r.scopes.contains(GoogleAuth.settingsScope) { needsSettingsAccess.remove(account) } else { needsSettingsAccess.insert(account) }
                }
                await loadVacations()
            } catch { report(error) }
        }
    }

    /// Email's signature → Gmail (so the phone app and gmail.com match).
    func pushSignature(_ address: String, account a: String) async -> String {
        let parts = signatureParts(signature(for: address))
        let html = parts.html ?? plainToHTML(parts.plain)
        if let problem = gmailSignatureProblem(html) { return problem }
        return await settingsCall(a, { try await gmail(a).setSignature(address, html: html) }) != nil ? "Sent to Gmail." : "Not synced."
    }

    /// Gmail's signature → Email.
    func pullSignature(_ address: String, account a: String) async -> String {
        guard let list = await settingsCall(a, { try await gmail(a).sendAs() }) else { return "Not synced." }
        guard let sig = list.first(where: { $0.email.lowercased() == address.lowercased() })?.signature, !sig.isEmpty else {
            return "Gmail has no signature for this address."
        }
        state.signatures[address.lowercased()] = sig
        return "Imported from Gmail."
    }

    func loadLabels(_ a: String) async {
        if let l = try? await gmail(a).userLabels() { gmailLabels[a] = l; labelNames.merge(Dictionary(l.map { ($0.id, $0.name) }) { $1 }) { $1 } }
    }

    func labelAction(_ a: String, _ f: @escaping () async throws -> Void) {
        Task { do { try await f(); await loadLabels(a) } catch { report(error) } }
    }

    /// Add or remove a Gmail label on a conversation.
    func setLabel(_ id: String, on c: Conversation, _ on: Bool) {
        on ? modify(c, add: [id]) : modify(c, remove: [id])
    }

    /// The folders and labels in the sidebar that accept a dragged email.
    func acceptsDrop(_ target: String) -> Bool {
        ["Inbox", "Starred", "Done", "Spam", "Trash"].contains(target) || panelLabels.contains(target)
    }

    /// An email dragged onto a sidebar folder or label: the same action its key or menu does, undo included.
    @discardableResult
    func drop(_ id: String, on target: String) -> Bool {
        guard let c = allConversations.first(where: { $0.id == id }) else { return false }
        switch target {
        case "Inbox":
            if c.inSpam { act(on: c) { markNotJunk() }; return true }
            guard !c.inInbox else { return false }
            // From Trash or Done: the same server move ⌘Z uses. Adding the INBOX label alone left Gmail's TRASH on
            // and did nothing on iCloud, so the email bounced back on the next sync.
            let fromTrash = c.inTrash
            for m in c.messages {
                var l = m.labelIds.filter { $0 != "TRASH" }
                if m.id == c.latest.id, !l.contains("INBOX") { l.append("INBOX") }
                messages[m.key]?.labelIds = l
            }
            if folder != nil { searchResults?.remove(c.id) }   // Trash and Done are saved lists of ids
            moveToInboxOnServer(c, from: fromTrash ? .trash : .done)
            banner = "Moved to Inbox."
        case "Starred": if !c.isStarred { modify(c, add: ["STARRED"]) }
        case "Done": act(on: c) { markDone() }
        case "Spam": act(on: c) { markJunk() }
        case "Trash": act(on: c) { trash() }
        default:
            guard panelLabels.contains(target) else { return false }
            guard let l = gmailLabels[c.account]?.first(where: { $0.name == target }) else {
                banner = "Labels work on Gmail emails, and \(label(c.account)) doesn't have “\(target)”."
                return false
            }
            setLabel(l.id, on: c, true); banner = "Labeled “\(target)”."
        }
        return true
    }

    /// Mouse actions on a specific row: select it, then run the same action the keyboard would.
    /// `reading: false` (star, done, label… from a right-click, drag or row button) puts you back on the email you were
    /// reading afterwards: acting on another row used to swap the reading pane to it (or its neighbour).
    /// Reply, Forward and Open pass true: those are about that email.
    func act(on c: Conversation, reading: Bool = false, _ f: () -> Void) {
        let before = selectedID
        selectedID = c.id
        f()
        guard !reading, let before, before != c.id, allConversations.contains(where: { $0.id == before }) else { return }
        selectedID = before
    }

    func toggleStar() { if let c = selected { c.isStarred ? modify(c, remove: ["STARRED"]) : modify(c, add: ["STARRED"]) } }
    func toggleUnread() { if let c = selected { c.isUnread ? modify(c, remove: ["UNREAD"]) : modify(c, add: ["UNREAD"]) } }

    func remind(until date: Date, ifNoReply: Bool) {
        guard let c = selected else { return }
        undoStack.removeAll()   // ⌘Z isn't how a reminder comes back (Reminders → Remove does); don't undo an older action
        advance(after: c)
        if threadOpen, let s = selected { open(s) }
        if !isGmail(c.account) {
            // iCloud and Microsoft reminders hide the thread locally; it stays in that account's inbox.
            state.snoozes.removeAll { $0.conversationId == c.id }
            state.snoozes.append(Snooze(account: c.account, threadId: c.threadId, until: date, ifNoReply: ifNoReply))
            state.bumped[c.id] = nil
            banner = "Reminder set for \(date.formatted(date: .abbreviated, time: .shortened))\(ifNoReply ? " if no one replies" : "")."
            return
        }
        Task {
            do {
                let label = try await gmail(c.account).snoozeLabelId(existing: await labelMap(c.account))
                labelNames[label] = Gmail.snoozeLabel
                state.snoozes.removeAll { $0.conversationId == c.id }
                state.snoozes.append(Snooze(account: c.account, threadId: c.threadId, until: date, ifNoReply: ifNoReply))
                state.bumped[c.id] = nil
                modify(c, add: [label], remove: ["INBOX"])
                banner = "Reminder set for \(date.formatted(date: .abbreviated, time: .shortened))\(ifNoReply ? " if no one replies" : "")."
            } catch { report(error) }
        }
    }

    /// This account's own label IDs. Gmail numbers labels per account (Label_1 means different labels in two
    /// accounts), so the app-wide name map could hand one account's ID to another and tag the wrong label.
    func labelMap(_ account: String) async -> [String: String] {
        if gmailLabels[account] == nil, let l = try? await gmail(account).userLabels() { gmailLabels[account] = l }
        return Dictionary((gmailLabels[account] ?? []).map { ($0.id, $0.name) }, uniquingKeysWith: { a, _ in a })
    }

    /// A label's name in this email's own account (two Gmail accounts can both have a "Label_3").
    func labelName(_ id: String, account: String) -> String? {
        gmailLabels[account]?.first { $0.id == id }?.name ?? labelNames[id]
    }

    func removeReminder() {
        guard let c = selected, state.snoozes.contains(where: { $0.conversationId == c.id }) else { return }
        state.snoozes.removeAll { $0.conversationId == c.id }
        if !isGmail(c.account) { return }
        // Only this account's snooze label, never another account's ID that happens to match.
        let snoozed = (gmailLabels[c.account] ?? []).first { $0.name == Gmail.snoozeLabel || Gmail.legacySnoozeLabels.contains($0.name) }?.id
            ?? c.labels.first { labelNames[$0] == Gmail.snoozeLabel || Gmail.legacySnoozeLabels.contains(labelNames[$0] ?? "") }
        modify(c, add: ["INBOX"], remove: snoozed.map { [$0] } ?? [])
    }

    /// Moves a conversation, sender or domain between Important and Other, in Keymail and at the provider,
    /// so Gmail and Outlook (and their phone apps) sort it the same way.
    func setImportance(_ key: String, important: Bool) {
        state.importance[key] = important
        banner = ("Moved \(key.contains("|") ? "conversation" : key) to \(important ? importantTab : otherTab).")
        let affected = allConversations.filter { importanceKey(key, matches: $0) }
        for c in affected where !isICloud(c.account) {   // iCloud and Yahoo have no importance to teach
            for m in c.messages {
                var l = m.labelIds.filter { $0 != "IMPORTANT" }
                if important { l.append("IMPORTANT") }
                messages[m.key]?.labelIds = l
            }
        }
        Task { await teachImportance(key, important: important, affected: affected) }
    }

    /// key is a conversation id ("account|thread"), a sender address, or a domain.
    func importanceKey(_ key: String, matches c: Conversation) -> Bool {
        if key.contains("|") { return c.id == key }
        let from = parseAddresses(c.messages.first?.from ?? "").first?.email.lowercased() ?? ""
        return key.contains("@") ? from == key.lowercased() : from.hasSuffix("@" + key.lowercased()) || from.hasSuffix("." + key.lowercased())
    }

    func teachImportance(_ key: String, important: Bool, affected: [Conversation]) async {
        // Existing mail: Gmail's Important label, Outlook's Focused/Other.
        // ponytail: capped at 50 conversations per move; older mail from a big domain keeps its old sorting.
        for c in affected.prefix(50) {
            do {
                if isGmail(c.account) {
                    try await gmail(c.account).modifyThread(c.threadId, add: important ? ["IMPORTANT"] : [], remove: important ? [] : ["IMPORTANT"])
                } else if isMicrosoft(c.account) {
                    for m in c.messages { try await graph(c.account).setFocused(m.id, important) }
                }
            } catch { log("importance \(c.account): \(error.localizedDescription.prefix(200))") }
        }
        guard !key.contains("|") else { return }
        // Future mail: a Gmail filter ("always/never mark as important") and an Outlook Focused rule for the sender.
        let accounts = Set(affected.map(\.account))
        for a in accounts where isGmail(a) {
            _ = await settingsCall(a) { try await self.gmail(a).setImportanceFilter(from: key, important: important) }
        }
        if key.contains("@") {
            for a in accounts where isMicrosoft(a) {
                do { try await graph(a).setFocusedOverride(sender: key, focused: important) }
                catch { log("focused rule \(a): \(error.localizedDescription.prefix(200))") }
            }
        }
    }

    func setSplitImportance(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "splitImportance")
        tabCache = nil
        objectWillChange.send()
        goTab(shownTabs.first ?? inboxTab)
    }

    func open(_ c: Conversation) {
        searchOpen = false; sidebarFocused = false
        // Only a standalone draft (nothing but unsent drafts) opens straight into compose. A reply you've started
        // inside a conversation must never block reading it: the thread opens and the draft shows as a card.
        if c.messages.allSatisfy({ $0.labelIds.contains("DRAFT") && !$0.labelIds.contains("SENT") }) { openDraft(c); return }
        if let i = visible.firstIndex(where: { $0.id == c.id }) { stickyRow = (tabName, c.id, i) }
        selectedID = c.id
        threadOpen = true
        recentlyOpened.removeAll { $0 == c.id }
        recentlyOpened.insert(c.id, at: 0)
        if c.isUnread { modify(c, remove: ["UNREAD"]) }
        Task {
            // Pull the whole thread, including older messages that already left the inbox.
            if !isGmail(c.account) { await loadInlineImages(c.messages); return }
            let asked = Date()
            if let msgs = try? await gmail(c.account).thread(c.threadId) {
                keep(msgs, asked: asked)
                await loadInlineImages(msgs)
            }
        }
    }

    /// Files emails from the server in one change, and none at all when they're already here: every change to `messages`
    /// rebuilds the lists and redraws the window.
    /// `asked`: when the request went out. An answer from before the server handled your delete, junk or Done still shows
    /// the email in the inbox, so those copies are skipped; filing them brought the email back and you had to delete it twice.
    func keep(_ msgs: [Message], asked: Date) {
        let new = msgs.filter { m in
            if let l = left[m.account + "|" + m.threadId], m.date <= l.upTo, asked <= l.confirmed { return false }
            return messages[m.key] != m
        }
        if !new.isEmpty { messages.merge(new.map { ($0.key, $0) }) { $1 } }
    }

    /// The same for read, star and folder changes: iCloud and Yahoo list every inbox email's flags on every check.
    func setLabels(_ labels: [String], on m: Message) {
        if Set(labels) != Set(m.labelIds) { messages[m.key]?.labelIds = labels }
    }

    func move(_ delta: Int) {
        searchOpen = false // leaving the search bar: Backspace deletes emails again
        let v = visible
        guard !v.isEmpty else { return }
        let i = v.firstIndex { $0.id == selected?.id } ?? 0
        let next = v[max(0, min(v.count - 1, i + delta))]
        selectedID = next.id
        if threadOpen || inboxLayout != "list" { open(next) }   // split, stream, filmstrip: reading follows J/K
    }

    func switchTab(_ delta: Int) {
        let t = shownTabs
        let i = t.firstIndex(of: tabName) ?? 0
        goTab(t[(i + delta + t.count) % t.count])
    }

    func goTab(_ name: String) {
        searchResults = nil; folder = nil; searchOpen = false
        tabName = name; selectedID = nil; threadOpen = false
    }

    func unsubscribe() {
        guard let m = selected?.messages.last(where: { !$0.listUnsubscribe.isEmpty && $0.authFailed != true }), unsubscribe(using: m) else {
            banner = selected?.messages.contains { !$0.listUnsubscribe.isEmpty } == true
                ? "This email may be forged, so Keymail won't follow its unsubscribe link." : "This sender has no unsubscribe link."
            return
        }
        banner = "Unsubscribed."
        markDone()
    }
}

/// What to tell the person after a Grant access round trip. nil = it worked.
func settingsGrantOutcome(requested: String, signedIn: String, scopes: Set<String>) -> String? {
    if signedIn.lowercased() != requested.lowercased() {
        return "You approved \(signedIn), not \(requested). Click Grant access again and pick \(requested) in Google's account list."
    }
    if !scopes.contains(GoogleAuth.settingsScope) {
        return "Google didn't include the settings permission. On Google's screen, tick \"See, edit, create, or change your email settings and filters in Gmail\" (or Select all) before you press Continue."
    }
    return "Settings access granted for \(requested)."
}

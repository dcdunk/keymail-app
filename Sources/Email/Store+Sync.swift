import AppKit
import SwiftUI
import EmailCore
import CryptoKit
import Network

extension AppStore {
    // MARK: Sync


    /// One sync at a time. Overlapping syncs multiplied Gmail requests and hit the per-minute quota.
    /// scheduled: the 15-second timer. ⌘R, Fetch now and after-send ticks check every account right away.
    func tick(scheduled: Bool = false) async {
        guard !ticking else { return }
        ticking = true; syncing = true
        defer { ticking = false; syncing = false }
        await processDue()
        let known = Set(messages.keys)
        for a in state.accounts where !AppFlavor.isDemo {
            if let until = cooldown[a], until > Date() { continue }
            if ICloud.isRejected(a) { continue }   // said once already; waits for a new app password
            // Gmail checks every 15s (one cheap "what changed" request). iCloud, Yahoo and Outlook stay at 30s:
            // each of their checks signs in again or lists the inbox, and providers throttle frequent polling.
            if scheduled, !isGmail(a), let last = lastSynced[a], Date().timeIntervalSince(last) < 28 { continue }
            lastSynced[a] = Date()
            do { try await sync(a); quotaHits[a] = 0 }
            catch where (error as? HTTPError)?.isTransient == true || error is URLError || error is NWError {
                // Rate limits, Google 5xx and network blips: sit this account out a minute, quietly.
                // Only speak up if it keeps happening.
                // A refused sign-in (iCloud, Yahoo) waits 5 minutes before the next try; everything else a minute.
                cooldown[a] = Date().addingTimeInterval((error as? URLError)?.code == .userAuthenticationRequired ? 300 : 65)
                quotaHits[a, default: 0] += 1
                log("\(a): temporary error, pausing 65s (\(quotaHits[a]!) in a row): \(error.localizedDescription.prefix(200))")
                if quotaHits[a]! >= 3 { report(error) }
            }
            catch { log("\(a): sync error: \(error.localizedDescription.prefix(300))"); report(error) }
        }
        // Today's events beside your mail stay current even when the calendar screen isn't open (every 10 minutes).
        if calendarEnabled, !calendarOpen, Date().timeIntervalSince(lastCalendarRefresh) > 600 {
            lastCalendarRefresh = Date(); Task { await loadCalendar() }
        }
        applyInboxRules()
        saveCache()
        notifyArrivals(known: known)
        if inboxLayout == "agent" { pruneAgentPlans() }
        Task { await writeReadyDrafts() }   // replies for new mail that needs one (Settings → AI); never blocks the sync
        Task { await refreshLiveTracking() } // your tracking server, at most every 30 minutes per package
        Notifier.shared.updateBadge() // also covers launches where nothing changed in this sync
    }

    /// Notifications for mail that arrived in this sync (still in the inbox after Mute and Auto Archive ran).
    func notifyArrivals(known: Set<String>) {
        guard !known.isEmpty, Notifier.notifyMode != "off" else { return } // first sync ever: everything is "new"
        let fresh = freshArrivals(Array(messages.values), knownKeys: known, me: me, muted: Set(state.muted))
        guard !fresh.isEmpty else { return }
        let all = allConversations, ctx = context(all)
        let byId = Dictionary(all.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        let picked = fresh.compactMap { m -> (message: Message, conversationId: String)? in
            let id = m.account + "|" + m.threadId
            guard let c = byId[id], c.inInbox else { return nil }
            if Notifier.notifyMode == "important", !isImportant(c, ctx) { return nil }
            return (m, id)
        }
        Notifier.shared.notify(picked)
    }

    /// Mute and Auto Archive: quietly archive matching new mail after each sync.
    func applyInboxRules() {
        let muted = Set(state.muted), since = state.autoArchiveSince ?? .distantFuture, cats = Set(state.autoArchive)
        for c in allConversations where c.inInbox && !c.isStarred && state.bumped[c.id] == nil {
            if muted.contains(c.id) { modify(c, remove: ["INBOX"]); continue }
            if !cats.isEmpty, c.latest.date > since, let cat = autoArchiveCategory(c.latest), cats.contains(cat),
               !state.autoArchived.contains(c.id) {
                modify(c, remove: ["INBOX"])
                state.autoArchived.append(c.id)
                if state.autoArchived.count > 500 { state.autoArchived.removeFirst(state.autoArchived.count - 500) }
            }
        }
    }

    func toggleMute() {
        guard let c = selected else { return }
        if state.muted.contains(c.id) {
            state.muted.removeAll { $0 == c.id }; banner = "Unmuted."
        } else {
            advance(after: c)
            state.muted.append(c.id)
            modify(c, remove: ["INBOX"])
            banner = "Muted. New replies in this thread will skip your inbox."
        }
    }

    func sync(_ a: String) async throws {
        if isICloud(a) { return try await syncICloud(a) }
        if isMicrosoft(a) { return try await syncMicrosoft(a) }
        let g = gmail(a), asked = Date()
        if let h = state.historyIds[a], let result = try await g.history(since: h) {
            let delta = parseHistory(result.pages)
            for id in delta.deleted { messages["\(a)|\(id)"] = nil }
            let cachedThreads = Set(messages.values.filter { $0.account == a }.map(\.threadId))
            var toFetch: [String] = []
            for (id, info) in delta.changed {
                if messages["\(a)|\(id)"] != nil { messages["\(a)|\(id)"]?.labelIds = info.labels }
                // New inbox mail, replies in threads already here, and mail you sent from anywhere (Gmail on the web,
                // your phone) so Sent matches Gmail.
                else if info.labels.contains("INBOX") || info.labels.contains("SENT") || cachedThreads.contains(info.threadId) { toFetch.append(id) }
            }
            let got = await g.fetch(toFetch)
            keep(got.messages, asked: asked)
            // Some new mail didn't download (Google busy): keep the old bookmark so the next check asks for it again.
            // Moving on anyway lost those emails until a full resync, about a week later.
            guard got.failed == 0 else { throw URLError(.cannotLoadFromNetwork) }
            state.historyIds[a] = result.latest
        } else {
            log("\(a): \(state.historyIds[a] == nil ? "no bookmark" : "bookmark expired"), full sync needed")
            try await fullSync(a)
        }
    }

    /// Reloads the inbox list, downloading only messages not already cached, then saves the history bookmark.
    func fullSync(_ a: String) async throws {
        let g = gmail(a), asked = Date()
        busy = "Loading \(a)…"
        defer { busy = nil }
        log("\(a): full sync start")
        let history = try await g.historyId()
        labelNames.merge(try await g.labels()) { $1 }
        let ids = try await g.listIds("in:inbox", max: 300)
        let have = Set(messages.values.filter { $0.account == a }.map(\.id))
        let got = await g.fetch(ids.filter { !have.contains($0) }), fetched = got.messages
        let inInbox = Set(ids)
        // Drop cached messages that left the inbox, unless they belong to a thread still in it.
        let inboxThreads = Set(messages.values.filter { $0.account == a && inInbox.contains($0.id) }.map(\.threadId) + fetched.map(\.threadId))
        let shown = searchResults ?? []   // a search or folder on screen keeps its emails
        messages = messages.filter { $0.value.account != a || inInbox.contains($0.value.id) || inboxThreads.contains($0.value.threadId)
            || shown.contains(a + "|" + $0.value.threadId) }
        keep(fetched, asked: asked)
        log("\(a): full sync done, \(ids.count) in inbox, \(fetched.count) new, \(got.failed) failed")
        // Some inbox mail didn't download (rate limit on a first sync of 300): no bookmark, so the next check runs a
        // full sync again and fetches just those. Saving it anyway skipped them until the bookmark next expired.
        guard got.failed == 0 else { throw URLError(.cannotLoadFromNetwork) }
        state.historyIds[a] = history
    }

    /// Plain-text sync log in Application Support/Email/sync.log. Never contains message content or secrets.
    func log(_ line: String) {
        let url = Disk.dir.appendingPathComponent("sync.log")
        let entry = "\(Date().formatted(.iso8601)) \(line)\n"
        if let h = try? FileHandle(forWritingTo: url) { _ = try? h.seekToEnd(); try? h.write(contentsOf: Data(entry.utf8)); try? h.close() }   // the throwing calls: a full disk mustn't crash the app
        else { try? Data(entry.utf8).write(to: url) }
    }

    /// iCloud has no change feed: compare the last 30 days of INBOX with the cache and fetch only new messages.
    func syncICloud(_ a: String) async throws {
        let mine = messages.values.filter { $0.account == a }, asked = Date()
        let result = try await icloud(a).syncInbox(cached: Set(mine.compactMap { Int($0.id) }))
        if result.reset {   // renumbered on the server: the old copies would get the wrong flags, archive the wrong email
            log("\(a): mailbox renumbered by the server, reloading the inbox")
            for m in mine where Int(m.id) != nil { messages[m.key] = nil }
        }
        for m in mine where !result.reset {
            guard let uid = Int(m.id) else { continue }   // a Sent/Archive copy ("sent:12"): not part of the inbox sync
            guard let flags = result.flags[uid] else {
                // Left the inbox, or an older inbox email a search found (beyond the newest 300): keep it while it's shown.
                if searchResults?.contains(a + "|" + m.threadId) != true { messages[m.key] = nil }
                continue
            }
            var labels = m.labelIds.filter { !["UNREAD", "STARRED"].contains($0) }
            if !flags.contains("\\Seen") { labels.append("UNREAD") }
            if flags.contains("\\Flagged") { labels.append("STARRED") }
            setLabels(labels, on: m)
        }
        keep(result.new, asked: asked)
    }

    /// Microsoft: the newest 300 inbox emails, however old. Read/flag/Focused changes come from the list;
    /// full bodies are fetched only for emails not cached yet; emails that left the inbox are dropped.
    func syncMicrosoft(_ a: String) async throws {
        let g = graph(a), asked = Date()
        let list = try await g.inbox()
        let byId = Dictionary(list.compactMap { j in (j["id"] as? String).map { ($0, j) } }, uniquingKeysWith: { x, _ in x })
        for m in messages.values where m.account == a && m.labelIds.contains("INBOX") {   // Sent/Archive copies stay
            guard let j = byId[m.id], let fresh = messageFromGraph(j, account: a, inInbox: true) else {
                // left the inbox (archived, deleted or moved anywhere), unless a search on screen found it
                if searchResults?.contains(a + "|" + m.threadId) != true { messages[m.key] = nil }
                continue
            }
            if messages[m.key]?.labelIds != fresh.labelIds { messages[m.key]?.labelIds = fresh.labelIds }
        }
        let missing = byId.keys.filter { messages[a + "|" + $0] == nil }
        // A few at a time: fast on first load without tripping Microsoft's rate limits.
        for chunk in stride(from: 0, to: missing.count, by: 8).map({ Array(missing[$0..<min($0 + 8, missing.count)]) }) {
            let fetched = await withTaskGroup(of: Message?.self) { group in
                for id in chunk { group.addTask { try? await g.message(id, inInbox: true) } }
                var out: [Message] = []
                for await m in group { if let m { out.append(m) } }
                return out
            }
            keep(fetched, asked: asked)
        }
    }

    // MARK: Timed jobs: snooze wake-ups, scheduled sends, follow-up reminders

    func processDue() async {
        let now = Date()
        for s in state.snoozes {
            let cached = messages.values.filter { $0.account == s.account && $0.threadId == s.threadId }
            let repliedEarly = s.ifNoReply && gotReply(Array(cached), me: s.account, after: s.setAt, mine: me)
            guard s.until <= now || repliedEarly else { continue }
            if !isGmail(s.account) {
                state.snoozes.removeAll { $0 == s }
                if !repliedEarly { state.bumped[s.conversationId] = now }
                continue
            }
            do {
                let g = gmail(s.account)
                let snoozedId = try await g.snoozeLabelId(existing: await labelMap(s.account))
                labelNames[snoozedId] = Gmail.snoozeLabel
                let msgs = try await g.thread(s.threadId)
                if s.ifNoReply && gotReply(msgs, me: s.account, after: s.setAt, mine: me) {
                    // Someone replied, so the reminder is cancelled; the reply already brought it back.
                    try await g.modifyThread(s.threadId, add: [], remove: [snoozedId])
                } else {
                    try await g.modifyThread(s.threadId, add: ["INBOX"], remove: [snoozedId])
                    state.bumped[s.conversationId] = now
                }
                state.snoozes.removeAll { $0 == s }
                left[s.conversationId] = nil   // it's back in the inbox
                let asked = Date()
                keep(try await g.thread(s.threadId), asked: asked)
            } catch let e as HTTPError where e.status == 404 {
                state.snoozes.removeAll { $0 == s }   // the email was deleted: nothing to bring back, so stop retrying
            } catch { report(error) }
        }
        for job in state.scheduled where job.at <= now {
            do {
                try await send(job.draft, remindDays: job.remindDays)
                state.scheduled.removeAll { $0.id == job.id }
            } catch {
                // A network blip retries quietly. An hour of failures, or a refusal that will never pass (bad address,
                // too large), stops retrying and hands the email back to you as a draft, instead of a banner every 15s.
                let transient = (error as? HTTPError)?.isTransient == true || error is URLError || error is NWError
                if transient && now.timeIntervalSince(job.at) < 3600 { continue }
                state.scheduled.removeAll { $0.id == job.id }
                giveBack(job.draft, remindDays: job.remindDays, error: "Your scheduled email wasn't sent: \(error.localizedDescription.prefix(160))")
            }
        }
        for f in state.followUps where f.due <= now {
            if !isGmail(f.account) {
                let msgs = messages.values.filter { $0.account == f.account && $0.threadId == f.threadId }
                if !gotReply(Array(msgs), me: f.account, after: f.sentAt, mine: me) { banner = "No reply yet to your email from \(f.account)." }
                state.followUps.removeAll { $0 == f }
                continue
            }
            do {
                let msgs = try await gmail(f.account).thread(f.threadId)
                if !gotReply(msgs, me: f.account, after: f.sentAt, mine: me) {
                    try await gmail(f.account).modifyThread(f.threadId, add: ["INBOX"], remove: [])
                    state.bumped["\(f.account)|\(f.threadId)"] = now
                    for var m in msgs { if m.id == msgs.last?.id { m.labelIds.append("INBOX") }; messages[m.key] = m }
                    banner = "No reply yet: \(msgs.last?.subject ?? "")"
                }
                state.followUps.removeAll { $0 == f }
            } catch let e as HTTPError where e.status == 404 {
                state.followUps.removeAll { $0 == f }   // the thread was deleted
            } catch { report(error) }
        }
    }
}

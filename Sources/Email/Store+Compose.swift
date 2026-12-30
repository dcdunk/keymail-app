import AppKit
import SwiftUI
import EmailCore
import CryptoKit
import UniformTypeIdentifiers

extension AppStore {
    // MARK: Compose / send

    var defaultAccount: String { selected?.account ?? state.activeAccount ?? state.accounts.first ?? "" }

    func signature(for address: String) -> String {
        (state.signatures[address.lowercased()] ?? state.signatures[account(for: address).lowercased()] ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Opens compose, adding the From address's signature if Settings says this kind of email gets one.
    @discardableResult
    func openCompose(_ d: Draft, context: Conversation?, isReply: Bool = false) -> ComposeModel {
        var d = d
        let use = state.signatureUse
        if use == "all" || (use == "new" && !isReply) || (use == "replies" && isReply) { applySignature(&d, from: d.from) }
        let m = ComposeModel(draft: d, context: context)
        composing = m
        return m
    }

    /// Sets the draft's signature to `address`'s, or removes it when nil.
    func applySignature(_ d: inout Draft, from address: String?) {
        guard let address else { d.signaturePlain = nil; d.signatureHTML = nil; return }
        let sig = signatureParts(signature(for: address))
        d.signaturePlain = sig.plain.isEmpty ? nil : sig.plain
        d.signatureHTML = sig.html
    }

    func plainSignature(for address: String) -> String { EmailCore.signatureParts(signature(for: address)).plain }

    /// Addresses that have a signature saved, for compose's Signature menu.
    var addressesWithSignatures: [String] { fromAddresses.filter { !signature(for: $0).isEmpty } }

    /// Changing From swaps to that address's signature, if the email has one.
    func changeFrom(_ model: ComposeModel, to address: String, account: String? = nil) {
        model.draft.from = address
        model.draft.account = account ?? self.account(for: address)
        if model.draft.signaturePlain != nil { applySignature(&model.draft, from: address) }
    }

    func compose() { openCompose(Draft(from: sendAddress(defaultAccount), account: defaultAccount), context: nil) }

    /// An email link clicked anywhere (Keymail is the Mac's email app, or a link inside an email): a new draft.
    func compose(mailto url: URL) {
        guard var d = draftFromMailto(url, from: sendAddress(defaultAccount)) else { return }
        d.account = defaultAccount
        NSApp.activate(ignoringOtherApps: true)
        openCompose(d, context: nil)
    }
    /// Replies to `message`, or to the newest email when nil. Any email in the thread can be answered (issue #7).
    func reply(all: Bool, to message: Message? = nil) {
        guard let c = selected else { return }
        let target = message ?? c.replyTarget
        var d = replyDraft(to: target, me: c.account, all: all, mine: me)
        let mine = me
        // Keep your own aliases out of the To/Cc of a reply-all.
        d.cc = parseAddresses(d.cc).filter { !mine.contains($0.email.lowercased()) }.map(\.formatted).joined(separator: ", ")
        d.from = replyFrom(target, account: c.account)
        // Settings → General → Reply inside the conversation: the reply sits under the thread you're reading.
        // Not in Agentic: its pane shows the plan, so a reply under the thread would be out of sight.
        let inline = UserDefaults.standard.bool(forKey: "replyInline") && inboxLayout != "agent" && (threadOpen || inboxLayout == "split" || inboxLayout == "film")
        if inline { threadOpen = true }
        let m = ComposeModel(draft: d, context: c); m.inline = inline
        var dd = d
        let use = state.signatureUse
        if use == "all" || use == "replies" { applySignature(&dd, from: dd.from); m.draft = dd }
        composing = m
    }
    func forward(_ message: Message? = nil) {
        guard let c = selected else { return }
        let m = message ?? c.replyTarget
        var fwd = forwardDraft(of: m, me: replyFrom(m, account: c.account)); fwd.account = c.account
        let model = openCompose(fwd, context: c, isReply: true)
        let files = m.attachments.filter { !$0.isInline }
        guard !files.isEmpty else { return }
        // Forwarding carries the original attachments along.
        Task {
            model.busy = true
            defer { model.busy = false }
            for a in files {
                do {
                    let data = try await fetchAttachment(account: m.account, messageId: m.id, id: a.id)
                    model.draft.files.append(OutgoingFile(name: a.name, mimeType: a.mimeType, data: data))
                } catch { model.error = "Couldn't attach \(a.name): \(error.localizedDescription)" }
            }
        }
    }

    /// "Dan Chait <danchait@icloud.com>": adds the account's Name (Settings → Accounts) when From is a bare address.
    func namedFrom(_ from: String) -> String {
        guard let a = parseAddresses(from).first, a.name.isEmpty else { return from }
        let n = state.senderNames[account(for: a.email)]?.trimmingCharacters(in: .whitespaces) ?? ""
        return n.isEmpty ? from : Address(name: n, email: a.email).formatted
    }

    /// `onHandOver` runs right before the server is told to send, the point after which the email may be out.
    /// `handedOver`: an earlier try got that far.
    func send(_ d: Draft, remindDays: Int?, handedOver: Bool = false, onHandOver: (Draft) -> Void = { _ in }) async throws {
        if let bad = invalidRecipients(d).first {
            throw AppError("\"\(bad)\" isn't a complete email address. Fix it and send again.")
        }
        var d = d
        d.from = namedFrom(d.from)
        let domain = parseAddresses(d.from).first?.email.split(separator: "@").last.map(String.init) ?? "email.local"   // not "x.com>" from "Name <a@x.com>"
        if d.messageId == nil { d.messageId = "<\(UUID().uuidString)@\(domain)>" }
        if AppFlavor.isDemo { demoSend(d); return }
        let acct = account(of: d)
        if isMicrosoft(acct) {
            // Save as a draft, then send it: the draft step tells us the conversation for "remind me if no reply".
            // The autosaved draft (if any) is replaced, not left behind.
            let g = graph(acct)
            let sent = try await g.createDraft(mime: buildRaw(d))
            onHandOver(d)
            do { try await g.sendDraft(sent.id) } catch {
                let e = afterHandOver(error)
                if sendOutcome(e) != .unconfirmed { try? await g.delete(sent.id) }   // the next try makes a new one
                throw e
            }
            if let old = d.draftId { try? await g.delete(old) }   // only once it's sent: a failed send keeps the draft
            if let days = remindDays, !sent.conversationId.isEmpty {
                state.followUps.append(FollowUp(account: acct, threadId: sent.conversationId, sentAt: Date().addingTimeInterval(-5),
                                                due: Date().addingTimeInterval(Double(days) * 86400)))
            }
            return
        }
        // The saved draft goes once the email is out. A failed send keeps it (it used to be deleted either way).
        if isICloud(acct) {
            onHandOver(d)
            try await icloud(acct).send(d)
            Task { await self.deleteDraft(d) }
            if let days = remindDays {
                let thread = d.references.split(separator: " ").first.map(String.init) ?? d.messageId!
                state.followUps.append(FollowUp(account: acct, threadId: thread, sentAt: Date().addingTimeInterval(-5),
                                                due: Date().addingTimeInterval(Double(days) * 86400)))
            }
            return
        }
        // Saved as a draft first, then sent: Gmail deletes the draft when it sends it, so if the answer gets lost the
        // draft says whether the email went out.
        do {
            let g = gmail(acct)
            if !handedOver || d.draftId == nil {
                let saved = try await g.saveDraft(d)
                guard !saved.id.isEmpty else { throw AppError("Gmail didn't accept the email. Try again.") }
                d.draftId = saved.id; d.threadId = d.threadId ?? saved.threadId
            }
            onHandOver(d)
            do { try await g.sendDraft(d.draftId!) }
            catch let e as HTTPError where e.status == 404 {   // no such draft
                guard handedOver else { throw SendError(outcome: .waiting, errorDescription: "Gmail lost the draft before sending it. Keymail will try again.") }
                // the earlier try did send it
            }
            catch { throw afterHandOver(error) }
        } catch let e as HTTPError where e.body.contains("Invalid To header") || e.body.contains("Invalid Cc header") {
            // Show exactly what Gmail refused, so a report can name the cause (issue #5).
            let line = buildRaw(d).components(separatedBy: "\r\n").filter { $0.hasPrefix("To:") || $0.hasPrefix("Cc:") }.joined(separator: " · ")
            throw AppError("Gmail rejected the recipients. It received: \(line)")
        }
        followUp(d, acct: acct, days: remindDays)
    }

    /// "Remind me if no reply" on a sent Gmail email.
    func followUp(_ d: Draft, acct: String, days: Int?) {
        guard let days, let thread = d.threadId else { return }
        state.followUps.append(FollowUp(account: acct, threadId: thread, sentAt: Date().addingTimeInterval(-5),
                                        due: Date().addingTimeInterval(Double(days) * 86400)))
    }

    // MARK: Drafts (synced to Gmail / iCloud Drafts)

    /// Debounced autosave: 2 seconds after the last edit.
    func scheduleDraftSave(_ model: ComposeModel) {
        model.saveTask?.cancel()
        model.saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            // A reopened draft still fetching its ID and files: wait for them, or the save would make a second draft.
            while model.busy, !Task.isCancelled { try? await Task.sleep(nanoseconds: 200_000_000) }
            guard !Task.isCancelled else { return }
            await self?.saveDraft(model)
        }
    }

    func saveDraft(_ model: ComposeModel) async {
        var d = model.draft
        d.from = namedFrom(d.from)
        guard !d.isBlank, !AppFlavor.isDemo else { return }
        if d.messageId == nil {
            let domain = parseAddresses(d.from).first?.email.split(separator: "@").last.map(String.init) ?? "email.local"   // not "x.com>" from "Name <a@x.com>"
            d.messageId = "<\(UUID().uuidString)@\(domain)>"; model.draft.messageId = d.messageId
        }
        let acct = account(of: d)
        do {
            if isMicrosoft(acct) {
                // Microsoft can't edit a draft's raw contents, so each save replaces the previous copy.
                let g = graph(acct)
                let saved = try await g.createDraft(mime: buildRaw(d))
                if let old = model.draft.draftId { try? await g.delete(old) }
                model.draft.draftId = saved.id
                model.savedNote = "Draft saved"
                return
            }
            if isICloud(acct) { try await icloud(acct).saveDraft(d) }
            else { model.draft.draftId = try await gmail(acct).saveDraft(d).id }
            model.savedNote = "Draft saved"
            log("\(acct): draft saved")
        } catch {
            model.savedNote = "Draft not saved: \(error.localizedDescription.prefix(80))"
            log("\(acct): draft not saved: \(error.localizedDescription.prefix(200))")
            // Closed with Save draft, so the draft's own note is gone: say it where you'll see it.
            if composing !== model { banner = "Couldn't save your draft “\(d.subject.isEmpty ? "(no subject)" : d.subject)”: \(error.localizedDescription.prefix(120))" }
        }
    }

    /// The compose trash can. Removes the draft from the screen at once (thread card and Drafts folder), then from
    /// the server, finding its ID first if a reopened draft's ID hadn't been looked up yet.
    func discardCompose(_ model: ComposeModel) {
        model.saveTask?.cancel()
        var d = model.draft
        let acct = account(of: d), shown = model.draftMessage
        if let shown { messages[shown.key] = nil }
        if isMicrosoft(acct), let id = d.draftId { messages[acct + "|" + id] = nil } // Microsoft draft IDs are message IDs
        banner = "Draft discarded."
        Task {
            if d.draftId == nil, let shown {
                if isMicrosoft(acct) { d.draftId = shown.id }
                else if isGmail(acct) { d.draftId = (try? await gmail(acct).draftIds())?[shown.id] }
            }
            if d.messageId == nil, let shown, !shown.messageIdHeader.isEmpty { d.messageId = shown.messageIdHeader } // iCloud finds drafts by Message-ID
            await deleteDraft(d)
        }
    }

    func deleteDraft(_ d: Draft) async {
        let acct = account(of: d)
        do {
            if isICloud(acct) { if let mid = d.messageId { try await icloud(acct).deleteDraft(messageId: mid) } }
            else if isMicrosoft(acct), let id = d.draftId { try await graph(acct).delete(id) }
            else if isGmail(acct), let id = d.draftId { try await gmail(acct).deleteDraft(id) }
        } catch let e as HTTPError where e.status == 404 {   // already gone
        } catch {
            // Silent before: the draft came back on the next sync with no explanation.
            log("\(acct): couldn't remove a draft: \(error.localizedDescription.prefix(160))")
            banner = "Couldn't remove the draft from \(label(acct)) Drafts. You can delete it there."
        }
    }

    /// Drafts can't go to Trash (Gmail answers 404), so they're discarded with the drafts API instead.
    /// Like Gmail's own "Discard draft", this can't be undone.
    func discardDrafts(_ c: Conversation) {
        undoStack.removeAll()   // can't be undone; ⌘Z must not restore some earlier email instead
        advance(after: c)
        for m in c.messages { messages[m.key] = nil }
        banner = "Draft discarded."
        Task {
            do {
                if isICloud(c.account) {
                    for m in c.messages where !m.messageIdHeader.isEmpty { try await icloud(c.account).deleteDraft(messageId: m.messageIdHeader) }
                } else if isMicrosoft(c.account) {
                    for m in c.messages { try await graph(c.account).delete(m.id) }
                } else if isGmail(c.account) {
                    let ids = try await gmail(c.account).draftIds()
                    for m in c.messages { if let d = ids[m.id] { try await gmail(c.account).deleteDraft(d) } }
                }
            } catch { report(error) }
        }
    }

    /// Opening a Gmail draft from the Drafts folder continues editing it.
    func openDraft(_ c: Conversation, message: Message? = nil) {
        let m = message ?? c.latest
        // Keep the address it was written from (an alias), not just the account.
        let fromAddr = parseAddresses(m.from).first?.email ?? ""
        var d = Draft(from: me.contains(fromAddr.lowercased()) ? fromAddr : m.account, account: m.account)
        d.to = m.to; d.cc = m.cc; d.bcc = m.bcc ?? ""; d.subject = m.subject; d.body = draftBody(m)
        d.threadId = c.messages.count > 1 ? m.threadId : nil
        d.messageId = m.messageIdHeader.isEmpty ? nil : m.messageIdHeader
        d.references = m.references
        d.inReplyTo = m.references.split(separator: " ").last.map(String.init) ?? ""   // the email it answers
        if isMicrosoft(m.account) { d.draftId = m.id }   // an Outlook draft's ID is its message ID: saves replace it
        let model = ComposeModel(draft: d, context: c.messages.count > 1 ? c : nil)
        model.draftMessage = m
        composing = model
        let files = m.attachments.filter { !$0.isInline }
        // Send stays off and autosave waits until the draft's ID and files are back: sending early used to drop the
        // attachments (and leave the old Gmail draft behind), and an early autosave made a second Gmail draft.
        model.busy = true
        Task {
            defer { model.busy = false }
            if isGmail(m.account) {
                model.draft.draftId = (try? await gmail(m.account).draftIds())?[m.id]
                // Drafts downloaded before Keymail kept Bcc: ask Gmail once more, or those people would be dropped.
                if m.bcc == nil, model.draft.bcc.isEmpty, let b = await gmail(m.account).fetch([m.id]).messages.first?.bcc { model.draft.bcc = b }
            }
            // Its attachments come back too: saving the reopened draft used to drop them.
            for a in files {
                do {
                    let data = try await fetchAttachment(account: m.account, messageId: m.id, id: a.id)
                    model.draft.files.append(OutgoingFile(name: a.name, mimeType: a.mimeType, data: data))
                } catch { model.error = "Couldn't reattach \(a.name): \(error.localizedDescription)" }
            }
        }
    }

    func schedule(_ d: Draft, at: Date, remindDays: Int?) {
        state.scheduled.append(ScheduledSend(draft: d, at: at, remindDays: remindDays))
        banner = "Scheduled for \(at.formatted(date: .abbreviated, time: .shortened))."
    }

    /// Adds files to a draft: from the Attach button, or dragged anywhere onto the compose window.
    /// Any kind of file works. Folders and packages (a Pages or Keynote document, an app) go as a .zip, like Finder's
    /// Compress. Stops at the account's size limit and says so, leaving the files already added.
    func attach(_ urls: [URL], to model: ComposeModel) {
        let acct = account(of: model.draft)
        let cap = attachmentLimit(provider: isMicrosoft(acct) ? "outlook" : isICloud(acct) ? "icloud" : "gmail")
        for url in urls {
            // Check the size before reading, so a 4 GB video is refused instead of loaded into memory.
            let have = model.draft.files.reduce(0) { $0 + $1.data.count }
            if (have + diskSize(url)) * 4 / 3 > cap.bytes { model.error = "Attachments are over \(cap.label)."; return }
            guard let file = readAttachment(url) else { model.error = "Couldn't read \(url.lastPathComponent)."; continue }
            let next = model.draft.files + [file]
            if attachmentsTooLarge(next, limit: cap.bytes) { model.error = "Attachments are over \(cap.label)."; return }
            model.draft.files = next
        }
    }
}

/// Bytes on disk: a file's size, or everything inside a folder or package.
/// ponytail: a folder is judged by its unzipped size, so one that would only fit once compressed is refused.
func diskSize(_ url: URL) -> Int {
    let keys: Set<URLResourceKey> = [.isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]
    guard let v = try? url.resourceValues(forKeys: keys) else { return 0 }
    if v.isDirectory != true { return v.fileSize ?? 0 }
    let all = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys))
    return (all?.allObjects as? [URL] ?? []).reduce(0) { $0 + ((try? $1.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0) }
}

/// One attachment from a file on disk. Through NSFileCoordinator so a file that's only in iCloud Drive downloads
/// first, and a folder or package comes back zipped (.forUploading).
func readAttachment(_ url: URL) -> OutgoingFile? {
    let folder = (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
    var data: Data?, err: NSError?
    NSFileCoordinator().coordinate(readingItemAt: url, options: folder ? .forUploading : [], error: &err) { data = try? Data(contentsOf: $0) }
    guard let data else { return nil }
    let name = folder ? url.lastPathComponent + ".zip" : url.lastPathComponent
    let mime = folder ? "application/zip" : UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
    return OutgoingFile(name: name, mimeType: mime, data: data)
}

/// Files and folders dragged from Finder or the desktop.
func droppedFiles(_ pb: NSPasteboard) -> [URL] {
    pb.readObjects(forClasses: [NSURL.self], options: [.urlReadingFileURLsOnly: true]) as? [URL] ?? []
}

/// Everything else a drag can carry, saved to a temporary folder so it attaches like a file:
/// photos from Photos and files from other apps arrive as file promises; a picture dragged off a web page or
/// out of Preview arrives as image data. `done` gets the saved files, on the main thread.
func droppedPromisesAndImages(_ pb: NSPasteboard, done: @escaping ([URL]) -> Void) -> Bool {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Keymail drops/\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    let promises = pb.readObjects(forClasses: [NSFilePromiseReceiver.self]) as? [NSFilePromiseReceiver] ?? []
    if !promises.isEmpty {
        let group = DispatchGroup(); var got: [URL] = []
        for p in promises {
            group.enter()
            var left = max(p.fileTypes.count, 1)   // the handler runs once per promised file
            p.receivePromisedFiles(atDestination: dir, options: [:], operationQueue: .main) { url, error in
                if error == nil { got.append(url) }
                left -= 1; if left == 0 { group.leave() }
            }
        }
        group.notify(queue: .main) { done(got) }
        return true
    }
    if let image = droppedImage(pb) {
        let url = dir.appendingPathComponent(image.name)
        guard (try? image.data.write(to: url)) != nil else { return false }
        done([url]); return true
    }
    return false
}

/// Picture data on a drag (no file behind it). Keeps the original format when it's one mail apps show inline.
func droppedImage(_ pb: NSPasteboard) -> (name: String, data: Data)? {
    for (type, ext) in [(NSPasteboard.PasteboardType.png, "png"), (.init(UTType.jpeg.identifier), "jpg"), (.init(UTType.gif.identifier), "gif")] {
        if let d = pb.data(forType: type) { return ("Image.\(ext)", d) }
    }
    guard let tiff = pb.data(forType: .tiff), let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) else { return nil }
    return ("Image.png", png)
}

/// SwiftUI's drop gives item providers rather than the pasteboard. Same rules: files and folders as they are,
/// anything else (a promised photo, image data) copied to a temporary file first. Plain dragged text is skipped.
func droppedProviders(_ providers: [NSItemProvider], done: @escaping ([URL]) -> Void) {
    let group = DispatchGroup(); var got: [URL] = []
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("Keymail drops/\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    for p in providers {
        if p.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = p.loadObject(ofClass: URL.self) { url, _ in DispatchQueue.main.async { if let url { got.append(url) }; group.leave() } }
            continue
        }
        let types = p.registeredTypeIdentifiers.compactMap { UTType($0) }
        guard let type = types.first(where: { $0.conforms(to: .data) && !$0.conforms(to: .text) }) else { continue }
        group.enter()
        _ = p.loadFileRepresentation(forTypeIdentifier: type.identifier) { tmp, _ in
            // The system deletes `tmp` when this returns, so copy it out now.
            var saved: URL?
            if let tmp {
                let base = p.suggestedName ?? tmp.deletingPathExtension().lastPathComponent
                let ext = tmp.pathExtension.isEmpty ? (type.preferredFilenameExtension ?? "") : tmp.pathExtension
                let dest = dir.appendingPathComponent(ext.isEmpty || base.hasSuffix("." + ext) ? base : base + "." + ext)
                if (try? FileManager.default.copyItem(at: tmp, to: dest)) != nil { saved = dest }
            }
            DispatchQueue.main.async { if let saved { got.append(saved) }; group.leave() }
        }
    }
    group.notify(queue: .main) { done(got) }
}

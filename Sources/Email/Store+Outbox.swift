import AppKit
import EmailCore
import Network

/// A send that failed, and whether the email could be out anyway.
struct SendError: LocalizedError { let outcome: SendOutcome; let errorDescription: String? }

/// An error from the call that tells the server "send it". A clear no, or never reaching the server, stays as it is;
/// anything else means the answer was lost and the email may be out.
func afterHandOver(_ e: Error) -> Error {
    if let h = e as? HTTPError, h.status < 500 { return e }
    let neverLeft: Set<URLError.Code> = [.notConnectedToInternet, .dataNotAllowed, .cannotFindHost, .cannotConnectToHost, .dnsLookupFailed,
                                         .secureConnectionFailed, .userAuthenticationRequired]
    if let u = e as? URLError, neverLeft.contains(u.code) { return e }
    guard e is HTTPError || e is URLError || e is CancellationError else { return e }
    return SendError(outcome: .unconfirmed, errorDescription: "The connection dropped before the mail server confirmed it.")
}

func sendOutcome(_ e: Error) -> SendOutcome {
    if let s = e as? SendError { return s.outcome }
    if (e as? URLError)?.code == .userAuthenticationRequired { return .refused }
    return (e as? HTTPError)?.isTransient == true || e is URLError || e is NWError || e is CancellationError ? .waiting : .refused
}

extension AppStore {
    // MARK: Outbox: every email from Send until the server says yes

    static let outboxRetry: TimeInterval = 60

    func addToOutbox(_ d: Draft, remindDays: Int?) -> UUID {
        let item = OutboxItem(draft: d, remindDays: remindDays)
        state.outbox.append(item)
        return item.id
    }

    private func updateOutbox(_ id: UUID, _ change: (inout OutboxItem) -> Void) {
        if let i = state.outbox.firstIndex(where: { $0.id == id }) { change(&state.outbox[i]) }
    }

    /// Sends one email from the Outbox. It leaves the Outbox only once it's known to be out.
    func deliver(_ id: UUID) async {
        guard let item = state.outbox.first(where: { $0.id == id }), !delivering.contains(id) else { return }
        delivering.insert(id)
        defer { delivering.remove(id) }
        let acct = account(of: item.draft), name = "“\(item.draft.subject.isEmpty ? "(no subject)" : item.draft.subject)”"
        updateOutbox(id) { $0.status = .sending; $0.lastTry = Date() }
        do {
            // Gmail deletes a draft when it sends it. So if an earlier try got no answer, the draft tells us what happened.
            if item.handedOver, isGmail(acct), let draft = item.draft.draftId, try await !unclear({ try await self.gmail(acct).draftExists(draft) }) {
                log("\(acct): send confirmed, Gmail no longer has the draft")
                followUp(item.draft, acct: acct, days: item.remindDays)
            } else {
                try await send(item.draft, remindDays: item.remindDays, handedOver: item.handedOver) { d in
                    self.updateOutbox(id) { $0.draft = d; $0.handedOver = true }
                }
                log("\(acct): sent")
            }
            state.outbox.removeAll { $0.id == id }
            banner = "Sent."
        } catch {
            let outcome = sendOutcome(error), why = friendlyNetworkError(error) ?? error.localizedDescription
            log("\(acct): send \(outcome.rawValue): \(why.prefix(160))")
            updateOutbox(id) {
                $0.status = .init(rawValue: outcome.rawValue)!; $0.error = why
                // A clear no means it isn't out, so a draft that's gone by the next try was deleted, not sent.
                if outcome != .unconfirmed { $0.handedOver = false }
            }
            guard item.status.rawValue != outcome.rawValue || item.lastTry == nil else { return }   // a retry that changed nothing stays quiet
            banner = switch outcome {
            case .waiting: "\(name) is in your Outbox. It goes out when Keymail can reach the mail server."
            case .refused: "\(name) wasn't sent. It's in your Outbox."
            case .unconfirmed: isGmail(acct) ? "\(name) is in your Outbox while Keymail checks whether it went out."
                : "\(name) may have been sent. It's in your Outbox."
            }
        }
    }

    /// Asking whether an email went out can fail too; until there's an answer it stays unconfirmed.
    private func unclear(_ ask: () async throws -> Bool) async throws -> Bool {
        do { return try await ask() }
        catch { throw SendError(outcome: .unconfirmed, errorDescription: "Keymail couldn't check yet whether this went out. It will try again.") }
    }

    /// Emails Keymail can send, or ask Gmail about, without you. iCloud, Yahoo and Outlook can't say whether an
    /// unconfirmed email went out, so those wait for you.
    func outboxDue(_ now: Date = Date()) -> [UUID] {
        state.outbox.filter { i in
            guard !delivering.contains(i.id), i.lastTry.map({ now.timeIntervalSince($0) >= Self.outboxRetry }) ?? true else { return false }
            return i.status == .waiting || beingChecked(i)
        }.map(\.id)
    }

    /// Runs beside the sync, not inside it: a mail server that hangs mustn't hold up new mail.
    func startOutbox() {
        guard outboxRun == nil else { return }
        let due = outboxDue()
        guard !due.isEmpty else { return }
        outboxRun = Task {
            for id in due { await deliver(id) }
            outboxRun = nil
        }
    }

    // MARK: Outbox screen

    /// It may be out, and Gmail can say.
    func beingChecked(_ i: OutboxItem) -> Bool {
        i.status == .unconfirmed && i.handedOver && i.draft.draftId != nil && isGmail(account(of: i.draft))
    }

    var currentOutboxItem: OutboxItem? { state.outbox[safe: min(outboxIndex, state.outbox.count - 1)] }

    func sendNow(_ i: OutboxItem) { Task { await deliver(i.id) } }

    /// Takes it out of the Outbox and opens it to change.
    func editOutbox(_ i: OutboxItem) {
        guard !delivering.contains(i.id) else { banner = "That email is being sent right now."; return }
        guard !beingChecked(i) else { banner = "Keymail is still checking whether this went out. Changing it now could send it twice."; return }
        state.outbox.removeAll { $0.id == i.id }
        giveBack(i.draft, remindDays: i.remindDays, error: i.error)
    }

    func deleteFromOutbox(_ i: OutboxItem) {
        guard !delivering.contains(i.id) else { banner = "That email is being sent right now."; return }
        state.outbox.removeAll { $0.id == i.id }
        var back = i; back.draft.draftId = nil; back.handedOver = false   // its saved draft goes now
        if back.status == .waiting { back.status = .refused; back.error = "You took this out of the Outbox." }   // ⌘Z brings it back; it doesn't send it
        outboxDeleted = back
        banner = "Deleted from the Outbox. ⌘Z to undo."
        if !AppFlavor.isDemo { Task { await deleteDraft(i.draft) } }
    }

    func undoOutboxDelete() -> Bool {
        guard let i = outboxDeleted else { return false }
        outboxDeleted = nil; state.outbox.append(i)
        return true
    }

    /// J/K move, Return edits, S sends now, # or Delete deletes.
    func handleOutboxKey(code: UInt16, ch: String) -> Bool {
        switch (code, ch) {
        case (125, _), (_, "j"): outboxIndex = min(outboxIndex + 1, max(state.outbox.count - 1, 0))
        case (126, _), (_, "k"): outboxIndex = max(min(outboxIndex, state.outbox.count - 1) - 1, 0)
        case (36, _), (76, _): if let i = currentOutboxItem { editOutbox(i) }
        case (_, "s"): if let i = currentOutboxItem { sendNow(i) }
        case (_, "#"), (51, _), (117, _): if let i = currentOutboxItem { deleteFromOutbox(i) }
        default: return false
        }
        return true
    }
}

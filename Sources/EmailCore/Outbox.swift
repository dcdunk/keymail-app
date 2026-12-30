import Foundation

/// How a send that didn't finish cleanly ended.
public enum SendOutcome: String, Codable, Sendable {
    case waiting       // it never left: safe to send again by itself
    case refused       // the server said no: needs you
    case unconfirmed   // the connection dropped before the server answered: it may have gone out
}

/// An email between pressing Send and the server's yes. Saved on this Mac, so quitting mid-send can't lose it.
public struct OutboxItem: Codable, Hashable, Identifiable {
    public enum Status: String, Codable, Sendable { case sending, waiting, refused, unconfirmed }
    public var id = UUID()
    public var draft: Draft
    public var remindDays: Int?
    public var status = Status.waiting
    public var error: String?
    public var lastTry: Date?
    /// The server has been told to send it at least once, so it may be out. Gmail is asked before it's sent again.
    public var handedOver = false
    public init(draft: Draft, remindDays: Int?) { self.draft = draft; self.remindDays = remindDays }

    /// What a send that was under way when Keymail quit means at the next launch.
    public var afterRestart: OutboxItem {
        guard status == .sending else { return self }
        var i = self; i.status = handedOver ? .unconfirmed : .waiting
        return i
    }
}

/// What curl's exit code says about an email sent over SMTP. Checked against a real curl 8.14 and a test server that
/// failed at each step: 8 is any "no" from the server, 56 is a connection lost before or after the email was taken.
/// Anything not known to be safe counts as unconfirmed, because sending again could deliver it twice.
public func smtpOutcome(exit: Int32, stderr: String, timedOut: Bool) -> SendOutcome {
    if timedOut { return .unconfirmed }
    switch exit {
    case 5, 6, 7, 35: return .waiting                 // couldn't find, reach or secure the server
    case 28 where stderr.contains("Connection timed out") || stderr.contains("Resolving timed out"): return .waiting   // never connected
    case 55:                                          // "RCPT failed: 550": 4xx is "try later", 5xx is no
        if stderr.range(of: #"failed: 4\d\d"#, options: .regularExpression) != nil { return .waiting }
        return stderr.range(of: #"failed: 5\d\d"#, options: .regularExpression) != nil ? .refused : .unconfirmed
    case 8, 60, 64, 67: return .refused               // the server said no, a bad certificate, no encryption, wrong password
    default: return .unconfirmed
    }
}

import Foundation
import Combine
public struct AccountLedgerNotificationLink: Sendable,Equatable {
    public let accountScope: String; public let bookID: String; public let scheduleID: String; public let dueDate: String; public let noticeID: String; public let budgetID: String
    public init(accountScope: String,bookID: String,scheduleID: String,dueDate: String,noticeID: String,budgetID: String = "") { self.accountScope = accountScope; self.bookID = bookID; self.scheduleID = scheduleID; self.dueDate = dueDate; self.noticeID = noticeID; self.budgetID = budgetID }
    public var url: URL? { var c = URLComponents(); c.scheme = "connor"; c.host = "open"; c.path = "/ledger"; c.queryItems = [URLQueryItem(name: "account",value: accountScope),.init(name: "book",value: bookID),.init(name: budgetID.isEmpty ? "schedule" : "budget",value: budgetID.isEmpty ? scheduleID : budgetID),.init(name: "date",value: dueDate),.init(name: "notice",value: noticeID)]; return c.url }
    public static func parse(_ url: URL) -> Self? {
        guard url.absoluteString.utf8.count <= 2048, let c = URLComponents(url: url,resolvingAgainstBaseURL: false), c.scheme == "connor", c.host == "open", c.path == "/ledger", c.user == nil, c.password == nil, c.port == nil, c.fragment == nil, let query = c.queryItems, query.count == 5 else { return nil }; var p: [String: String] = [:]
        for pair in query { guard ["account","book","schedule","budget","date","notice"].contains(pair.name), p[pair.name] == nil, let value = pair.value else { return nil }; p[pair.name] = value }
        func id(_ s: String) -> Bool { !s.isEmpty && s.utf8.count <= 128 && s.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95 } }
        guard (p["budget"] == nil) != (p["schedule"] == nil) else { return nil }; let target = p["budget"] == nil ? "schedule" : "budget"
        guard (target == "budget") == (p["notice"] ?? "").hasPrefix("alertnotice_"),["account","book",target,"notice"].allSatisfy({ id(p[$0] ?? "") }), let date = p["date"], AccountLedgerCSVMapping.validDate(date) else { return nil }; return .init(accountScope: p["account"]!,bookID: p["book"]!,scheduleID: p["schedule"] ?? "",dueDate: date,noticeID: p["notice"]!,budgetID: p["budget"] ?? "")
    }
}
/// Retains cold-launch notification clicks until the active profile has built its ledger model.
@MainActor public final class AccountLedgerNotificationInbox: ObservableObject {
    public static let shared = AccountLedgerNotificationInbox()
    @Published public private(set) var pendingURL: String?
    public func offer(_ raw: String) { guard let url = URL(string: raw), AccountLedgerNotificationLink.parse(url) != nil else { return }; pendingURL = raw }
    public func consume(_ raw: String) { if pendingURL == raw { pendingURL = nil } }
    public func replay() { if let raw = pendingURL { pendingURL = raw } }
}

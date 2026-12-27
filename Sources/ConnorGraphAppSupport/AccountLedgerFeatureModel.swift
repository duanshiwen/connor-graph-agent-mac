import Foundation
import Observation

private final class AccountLedgerObservation: @unchecked Sendable {
    var token: NSObjectProtocol?
    deinit { if let token { NotificationCenter.default.removeObserver(token) } }
}
private struct AccountLedgerSnapshot: Sendable {
    var books: [[String: ConnorJSONValue]]
    var selectedID: String? = nil
    var accounts: [[String: ConnorJSONValue]]
    var transactions: [[String: ConnorJSONValue]]
    var summary: [String: ConnorJSONValue]
    var conflicts: [[String: ConnorJSONValue]] = []
}
@MainActor @Observable public final class AccountLedgerFeatureModel {
    public let runtime: AccountLedgerRuntime
    public var books: [[String: ConnorJSONValue]] = []
    public var accounts: [[String: ConnorJSONValue]] = []
    public var transactions: [[String: ConnorJSONValue]] = []
    public var conflicts: [[String: ConnorJSONValue]] = []
    public var summary: [String: ConnorJSONValue] = [:]
    public var selectedBookID: String?
    public var selectedTransactionID: String?
    public var section = "总览"
    public var form = ""
    public var query = ""
    public var detailActive = false
    public var errorMessage: String?
    public var saving = false
    @ObservationIgnored private let observation = AccountLedgerObservation()
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var loadedScope = ""
    public init(runtime: AccountLedgerRuntime) {
        self.runtime = runtime
        observation.token = NotificationCenter.default.addObserver(forName: AccountLedgerRuntime.didChange, object: nil, queue: nil) { [weak self] _ in Task { @MainActor in self?.reload() } }
        reload()
    }
    public func open(_ section: String) { self.section = section; form = ""; selectedTransactionID = nil; detailActive = true; reload() }
    public func back() { if !form.isEmpty { form = "" } else if selectedTransactionID != nil { selectedTransactionID = nil } else { detailActive = false } }
    public var selectedBook: [String: ConnorJSONValue]? { books.first { AccountLedgerContract.text($0, "id") == selectedBookID } }
    public var currency: String { selectedBook.map { AccountLedgerContract.text($0, "currency") } ?? "CNY" }
    public func reload() {
        generation += 1; let expectedGeneration = generation; let scope = runtime.scope; let selectedID = selectedBookID; let service = runtime.service; let section = self.section
        if loadedScope != scope { loadedScope = scope; books = []; accounts = []; transactions = []; conflicts = []; summary = [:]; selectedBookID = nil; selectedTransactionID = nil; form = ""; detailActive = false }
        Task { [weak self] in
            do {
                let data = try await Task.detached(priority: .userInitiated) { () -> AccountLedgerSnapshot in
                    let books = try service.store.list(collection: "finance_books")
                    let selected = books.first { AccountLedgerContract.text($0, "id") == selectedID } ?? books.first
                    guard let selected else { return AccountLedgerSnapshot(books: books, accounts: [], transactions: [], summary: [:]) }
                    let id = AccountLedgerContract.text(selected, "id"); var calendar = Calendar(identifier: .gregorian); calendar.timeZone = TimeZone(identifier: AccountLedgerContract.text(selected, "timeZone")) ?? .current
                    let start = calendar.date(from: calendar.dateComponents([.year, .month], from: Date()))!; let end = calendar.date(byAdding: .month, value: 1, to: start)!
                    let formatter = DateFormatter(); formatter.calendar = calendar; formatter.timeZone = calendar.timeZone; formatter.locale = Locale(identifier: "en_US_POSIX"); formatter.dateFormat = "yyyy-MM-dd"
                    let conflicts = try service.store.conflicts(bookID: id).map { conflict in
                        var result = conflict
                        result["local"] = .object(try service.store.get(collection: AccountLedgerContract.text(conflict,"collection"),id: AccountLedgerContract.text(conflict,"id")) ?? [:])
                        return result
                    }
                    return AccountLedgerSnapshot(books: books, selectedID: id, accounts: try service.store.list(collection: "finance_accounts", bookID: id), transactions: try service.store.list(collection: "finance_transactions", bookID: id), summary: (try? service.summary(bookID: id, from: section == "待核对" ? "0001-01-01" : formatter.string(from: start), toExclusive: section == "待核对" ? "9999-12-31" : formatter.string(from: end))) ?? [:],conflicts: conflicts)
                }.value
                guard let self, self.generation == expectedGeneration, self.runtime.scope == scope else { return }
                self.books = data.books; self.selectedBookID = data.selectedID; self.accounts = data.accounts; self.transactions = data.transactions; self.summary = data.summary; self.conflicts = data.conflicts; self.errorMessage = nil
            } catch { if let self, self.generation == expectedGeneration, self.runtime.scope == scope { self.errorMessage = error.localizedDescription } }
        }
    }
    @discardableResult public func perform(_ action: @escaping @Sendable (AccountLedgerService) throws -> Void) async -> Bool {
        guard !saving else { return false }; saving = true; defer { saving = false }
        let service = runtime.service; let scope = runtime.scope
        do {
            try await Task.detached(priority: .userInitiated) { guard service.store.scope == scope else { throw AccountLedgerError.invalid("账号已切换。") }; try action(service) }.value
            guard runtime.scope == scope else { return false }; reload(); return true
        } catch { if runtime.scope == scope { errorMessage = error.localizedDescription }; return false }
    }
    public func createBook(name: String, currency: String, zone: String, request: String) async -> Bool {
        guard !saving else { return false }; saving = true; defer { saving = false }
        let service = runtime.service; let scope = runtime.scope
        do {
            let created = try await Task.detached { guard service.store.scope == scope else { throw AccountLedgerError.invalid("账号已切换。") }; return try service.createBook(name: name, currency: currency, timeZone: zone, requestID: request) }.value
            guard runtime.scope == scope else { return false }; selectedBookID = AccountLedgerContract.text(created, "id"); reload(); return true
        } catch { if runtime.scope == scope { errorMessage = error.localizedDescription }; return false }
    }
}

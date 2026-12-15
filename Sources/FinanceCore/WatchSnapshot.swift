import Foundation

struct WatchSnapshot: Codable, Equatable, Sendable {
    struct Quote: Codable, Equatable, Sendable {
        let date, price_minor, source: String
    }
    let id, instrument, market: String
    let currency: Currency
    let watch: Bool
    let note: String
    let quotes: [Quote]

    func validate() throws {
        func symbol(_ text: String) -> Bool {
            (1...32).contains(text.utf8.count) && text.utf8.allSatisfy {
                (65...90).contains($0) || (48...57).contains($0) || [45, 46, 95].contains($0)
            }
        }
        func singleLine(_ text: String, max: Int) -> Bool {
            text.unicodeScalars.count <= max && text.unicodeScalars.allSatisfy { $0.value >= 32 && $0.value != 127 }
        }
        guard let uuid = UUID(uuidString: id), uuid.uuidString.lowercased() == id,
              uuid.uuid.6 >> 4 == 4, uuid.uuid.8 >> 6 == 2,
              symbol(instrument), symbol(market), singleLine(note, max: 2000), quotes.count <= 4096
        else { throw FinanceError.invalid }
        var last = ""
        for quote in quotes {
            guard validDate(quote.date), quote.date > last, let n = Int64(quote.price_minor),
                  n > 0, String(n) == quote.price_minor, singleLine(quote.source, max: 80),
                  !quote.source.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            else { throw FinanceError.invalid }
            last = quote.date
        }
    }

    func quote(through date: String, confirmedPrior: Bool = false) throws -> Quote? {
        try validate()
        guard validDate(date) else { throw FinanceError.invalid }
        return quotes.last { $0.date == date || (confirmedPrior && $0.date < date) }
    }
}

struct WatchRevision: Codable, Equatable, Sendable {
    let snapshot: WatchSnapshot
    let parent: String?
}

extension Journal {
    func watchHistory(_ id: String) -> [Operation] {
        history.values.filter { $0.command.observation?.snapshot.id == id }
            .sorted { ($0.sequence ?? 0) < ($1.sequence ?? 0) }
    }

    func currentWatch(_ id: String) -> Operation? {
        watchRequests?[id].flatMap { history[$0] }
    }

    // Existing holdings have no market field. Require an explicit market
    // and revision instead of guessing from a ticker or the latest quote.
    func value(_ holding: Holding, market: String, watchID: String, version: String,
               through date: String, confirmedPrior: Bool = false) throws -> HoldingValue {
        guard let snapshot = watchHistory(watchID).first(where: { $0.id == version })?.command.observation?.snapshot,
              snapshot.market == market, snapshot.instrument == holding.key.instrument,
              snapshot.currency == holding.key.currency else { throw FinanceError.invalid }
        let quote = try snapshot.quote(through: date, confirmedPrior: confirmedPrior)
        let price = try quote.map { q -> Holding.Price in
            guard let minor = Int64(q.price_minor) else { throw FinanceError.invalid }
            return Holding.Price(date: q.date, source: q.source, minor: minor, confirmedPrior: confirmedPrior)
        }
        return try Holding(key: holding.key, unitScale: holding.unitScale, events: holding.events, price: price)
            .project(through: date)
    }
}

extension FinanceService {
    func prepareWatch(_ snapshot: WatchSnapshot, expectedHead: String?) throws -> Preview {
        let state = try self.snapshot()
        let revision = WatchRevision(snapshot: snapshot, parent: expectedHead)
        return try prepare(Mutation(requestID: financeID(), bookID: state.bookID, currency: state.ledger.currency,
                                    changes: [], observation: revision))
    }
}

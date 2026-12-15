import Foundation

// Only the single-book posting.create profile can be projected. Unsupported
// operations remain in the inbox and prevent exposure of a partial rebuild.
struct RecoveryPosting {
    struct Wire: Decodable {
        struct Body: Decodable {
            let currency: Currency
            let business_date: String
            let entries: [Entry]
            let note, strong_key, original_tx_id: String?
        }
        let op_id, entity_id, command_id, book_id: String
        let dependencies: [String]
        let body: Body
    }
    let wire: Wire
    let hashes: PostingDigests

    init(_ data: Data) throws {
        guard let object = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              object["kind"] as? String == "posting.create",
              object["rules_version"] as? String == "1", object["schema_version"] as? String == "1",
              let parents = object["parents"] as? [String], parents.isEmpty,
              let body = object["body"] as? [String: Any],
              Set(body.keys).isSubset(of: ["currency", "business_date", "entries", "note", "strong_key", "original_tx_id"])
        else { throw FinanceError.unsupported }
        hashes = try PostingDigests(json: data)
        wire = try JSONDecoder().decode(Wire.self, from: data)
        if let key = wire.body.strong_key {
            guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
            else { throw FinanceError.invalid }
        }
    }
}

struct PostingRecovery: Codable, Sendable {
    var journal: Journal
    private var operations = [String: String]()
    private var commands = [String: String]()

    private struct Claim: Codable, Sendable {
        let entity, op, digest: String
    }
    private var claims: [String: Claim]? = [:]
    private var entities: [String: String]? = [:]
    private var commandOwners: [String: String]? = [:]
    private var redirects: [String: String]? = [:]
    var aliases: [String: String] { redirects ?? [:] }

    init(journal: Journal) { self.journal = journal }

    mutating func consume(_ candidate: RecoveryPosting) throws -> Bool {
        let p = candidate.wire
        guard p.book_id == journal.bookID else { throw FinanceError.unsupported }
        if let existing = operations[p.op_id] {
            guard existing == candidate.hashes.operation else { throw FinanceError.corrupt }
            return true
        }
        guard p.dependencies.allSatisfy({ operations[$0] != nil }) else { return false }
        if let existing = commands[p.command_id] {
            guard existing == candidate.hashes.command, let owner = commandOwners?[p.command_id]
            else { throw FinanceError.corrupt }
            redirects?[p.op_id] = owner
        } else {
            let b = p.body
            guard entities?[p.entity_id] == nil else { throw FinanceError.corrupt }
            if let key = b.strong_key, let previous = claims?[key] {
                guard previous.digest == candidate.hashes.source else { throw FinanceError.corrupt }
                redirects?[p.op_id] = previous.op
                entities?[p.entity_id] = previous.entity
                commandOwners?[p.command_id] = previous.op
            } else {
                let original = b.original_tx_id.flatMap { entities?[$0] }
                if b.original_tx_id != nil && original == nil { return false }
                let tx = Posting(id: p.entity_id, business_date: b.business_date, entries: b.entries,
                                 original_tx_id: original, strong_key: b.strong_key,
                                 note: b.note?.precomposedStringWithCanonicalMapping)
                let mutation = Mutation(requestID: p.command_id, bookID: p.book_id, currency: b.currency,
                                        changes: [Revision(txID: p.entity_id, parent: nil, replacement: tx)])
                _ = try journal.apply(mutation, sync: false, operationID: p.op_id)
                entities?[p.entity_id] = p.entity_id
                commandOwners?[p.command_id] = p.op_id
                if let key = b.strong_key {
                    claims?[key] = Claim(entity: p.entity_id, op: p.op_id, digest: candidate.hashes.source)
                }
            }
            commands[p.command_id] = candidate.hashes.command
        }
        operations[p.op_id] = candidate.hashes.operation
        return true
    }
}

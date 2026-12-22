#if FINANCE_ISOLATED_TESTS
import Foundation

struct SourceRevision {
    let source: String
    let members: [ImportSourceReview.Member]
    let selected: String

    static func entity(_ key: String) throws -> String {
        guard key.utf8.count == 64, key.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) })
        else { throw FinanceError.invalid }
        var chars = Array(key.prefix(32))
        chars[12] = "4"
        chars[16] = "a"
        for i in [20,16,12,8] { chars.insert("-", at: i) }
        return String(chars)
    }

    init(_ value: String, id: String) throws {
        let raw = Data(value.utf8)
        guard try PostingDigests.entityCanonical(raw) == value,
              let data = try JSONSerialization.jsonObject(with: raw) as? [Any], data.count == 3,
              let key = data[0] as? String, try Self.entity(key) == id,
              let rows = data[1] as? [[String]], (2...2048).contains(rows.count),
              let choice = data[2] as? String else { throw FinanceError.invalid }
        func account(_ s: String) -> Bool {
            (1...64).contains(s.utf8.count) && s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        }
        var tx = Set<String>()
        let items = try rows.map { row -> ImportSourceReview.Member in
            guard row.count == 6, PostingDigests.validID(row[0]), PostingDigests.validID(row[1]),
                  tx.insert(row[1]).inserted, validDate(row[2]), account(row[3]), account(row[4]), row[3] != row[4],
                  let price = Int64(row[5]), price > 0, String(price) == row[5] else { throw FinanceError.invalid }
            return .init(operation: row[0], transaction: row[1], day: row[2], expense: row[3], funding: row[4], amount: price)
        }
        guard try ImportSourceReview.resolve(key, members: items).disputed == items,
              choice.isEmpty || items.contains(where: { $0.operation == choice }) else { throw FinanceError.invalid }
        source = key
        members = items
        selected = choice
    }
}

extension ImportSourceReview {
    func reviewedTotal(_ view: EntityStream) throws -> Int64 {
        var amount = total
        guard view.waiting.isEmpty else { return amount }
        for group in groups where !group.disputed.isEmpty {
            let id = try SourceRevision.entity(group.source)
            guard !view.conflicts.contains(id), let cell = view.values[id], cell.kind == "source",
                  view.heads[id] == [cell.operation] else { continue }
            let decision = try SourceRevision(cell.value, id: id)
            guard decision.source == group.source, decision.members == group.disputed,
                  let selected = group.disputed.first(where: { $0.operation == decision.selected }) else { continue }
            try ImportBatchEvent.add(selected.amount, to: &amount)
        }
        return amount
    }
}

extension FrozenEntityEvidence.Audit {
    // Replay stored, authenticated inputs without loading or issuing a device credential.
    func verify(_ journal: Journal) throws { _ = try projection(journal) }

    func projection(_ journal: Journal) throws -> EntityStream {
        let view=try recomputed(journal)
        guard try view.verifiedImports?.reviewedTotal(view)==reviewed else { throw FinanceError.corrupt }
        return view
    }

    // Only newly authenticated portable inputs lack a platform-specific summary.
    func authenticatedSummary(_ journal:Journal) throws -> Int64 {
        let view=try recomputed(journal)
        guard let groups=view.verifiedImports,view.waiting.isEmpty else { throw FinanceError.corrupt }
        for cell in inputs {
            let object=try JSONSerialization.jsonObject(with:cell.body) as? [String:Any]
            if let kind=object?["kind"] as? String,kind.hasPrefix("entity.") {
                for row in try EntityStream.parse(cell.body,book:journal.bookID).body.changes where row[1]=="source" {
                    let choice=try SourceRevision(row[3],id:row[0])
                    guard let group=groups.groups.first(where: { $0.source==choice.source }),
                          choice.members.allSatisfy({ group.disputed.contains($0) }) else { throw FinanceError.corrupt }
                }
            }
        }
        return try groups.reviewedTotal(view)
    }

    private func recomputed(_ journal: Journal) throws -> EntityStream {
        let seed = Journal(currency: journal.ledger.currency, timezone: journal.ledger.timezone,
                           accounts: journal.ledger.accounts, liquid: journal.liquid, bookID: journal.bookID)
        var edits = [Data](), batches = [String:[(ImportBatchEvent,String)]]()
        for item in inputs {
            try Task.checkCancellation()
            guard PostingDigests.validID(item.record),
                  let object = try JSONSerialization.jsonObject(with: item.body) as? [String:Any],
                  let kind = object["kind"] as? String, object["book_id"] as? String == journal.bookID
            else { throw FinanceError.corrupt }
            if kind.hasPrefix("entity.") { edits.append(item.body) }
            else {
                let event = try ImportBatchEvent(item.body)
                batches[event.header.batch, default: []].append((event,item.record))
            }
        }
        if !batches.isEmpty {
            let headers = batches.values.flatMap { $0.map { $0.0.header } }
            let reservedOps = Set(headers.map { $0.operation })
            let reservedCommands = Set(headers.map { $0.command })
            for raw in edits + (localChanges ?? []) {
                let change = try EntityStream.parse(raw, book: journal.bookID)
                guard !reservedOps.contains(change.op_id), !reservedCommands.contains(change.command_id)
                else { throw FinanceError.duplicate }
            }
        }
        var localSources = [SourceRevision]()
        var checkLedger=false
        if let localChanges {
            guard !localChanges.isEmpty, inputs.count + localChanges.count <= 16384 else { throw FinanceError.corrupt }
            let base = try EntityStream.replay(edits, book: journal.bookID)
            guard base.waiting.isEmpty else { throw FinanceError.stale }
            var unresolved = base.conflicts
            var blocked = false
            let hasChart = base.values.values.contains { $0.kind == "preference" }
            var decisionHeads = base.heads
            var sourceValues = base.values.mapValues { $0.value }
            if hasChart && unresolved.isEmpty { blocked = try !EntityLedger(base, isolatedSubtotal: true).excluded.isEmpty }
            var current = base.values.mapValues { $0.operation }
            var revisions = [String]()
            let original = try edits.map { try EntityStream.parse($0, book: journal.bookID) }
            var operations = Set(original.map(\.op_id)), commands = Set(original.map(\.command_id))
            for bytes in localChanges {
                let edit = try EntityStream.parse(bytes, book: journal.bookID)
                let row = edit.body.changes[0]
                if row[1] == "source" {
                    let decision = try SourceRevision(row[3],id:row[0])
                    let heads = decisionHeads[row[0]] ?? []
                    guard edit.dependencies.isEmpty, edit.body.changes.count == 1,
                          edit.kind == (heads.count > 1 ? "entity.resolve" : "entity.write"),
                          heads == EntityStream.parents(row), operations.insert(edit.op_id).inserted,
                          commands.insert(edit.command_id).inserted else { throw FinanceError.corrupt }
                    if decision.selected.isEmpty {
                        guard heads.count == 1, let old = sourceValues[row[0]] else { throw FinanceError.stale }
                        let previous = try SourceRevision(old,id:row[0])
                        guard !previous.selected.isEmpty, previous.members == decision.members else { throw FinanceError.stale }
                    }
                    localSources.append(decision)
                    decisionHeads[row[0]] = [edit.op_id]
                    sourceValues[row[0]] = row[3]
                    unresolved.remove(row[0])
                    revisions.append(edit.op_id)
                    continue
                }
                guard hasChart else { throw FinanceError.corrupt }
                if edit.kind == "entity.resolve" {
                    guard edit.dependencies.isEmpty, !unresolved.isDisjoint(with: edit.affected_ids),
                          Set(edit.affected_ids) == base.linked(row[0]),
                          operations.insert(edit.op_id).inserted, commands.insert(edit.command_id).inserted
                    else { throw FinanceError.corrupt }
                    try base.requireReviewedChoice(edit)
                    for change in edit.body.changes {
                        guard change[1] != "source", EntityStream.parents(change) == base.heads[change[0]],
                              base.options[change[0]]?.values.contains(where: { $0.kind == change[1] && $0.value == change[3] }) == true
                        else { throw FinanceError.corrupt }
                        current[change[0]] = edit.op_id
                    }
                    unresolved.subtract(edit.affected_ids)
                    if unresolved.isEmpty {
                        let decided = try EntityStream.replay(edits + localChanges.prefix(revisions.count+1), book: journal.bookID)
                        blocked = try !EntityLedger(decided, isolatedSubtotal: true).excluded.isEmpty
                    }
                    revisions.append(edit.op_id)
                    continue
                }
                if edit.body.changes.count>1 {
                    let renaming=edit.body.changes.allSatisfy { $0[1]=="account" || $0[1]=="category" }
                    guard !blocked,unresolved.isEmpty,edit.kind=="entity.write",edit.body.changes.count<=64,
                          edit.body.changes.allSatisfy({ (renaming || $0[1]=="posting" || $0[1]=="budget") && !$0[2].isEmpty && $0[2]==current[$0[0]] }),
                          edit.dependencies.allSatisfy(operations.contains),
                          operations.insert(edit.op_id).inserted,commands.insert(edit.command_id).inserted
                    else { throw FinanceError.corrupt }
                    let prefix=edits + localChanges.prefix(revisions.count)
                    let prior=try EntityStream.replay(prefix,book:journal.bookID)
                    let result=try EntityStream.replay(prefix + [bytes],book:journal.bookID)
                    let transactions=try EntityLedger(result).ledger.transactions
                    let expected:EntityStream.Edit
                    if renaming {
                        let names=try edit.body.changes.map { row -> [String] in
                            let fields=try JSONDecoder().decode([String].self,from:Data(row[3].utf8))
                            guard fields.count==4 else { throw FinanceError.invalid }
                            return [fields[0],fields[2]]
                        }
                        expected=try EntityEntry.rename(prior,book:journal.bookID,names:names)
                    } else if edit.body.changes.allSatisfy({ $0[1]=="budget" }) {
                        let plans=try edit.body.changes.map { try JSONDecoder().decode([String].self,from:Data($0[3].utf8)) }
                        expected=try EntityEntry.reviseBudgets(prior,book:journal.bookID,plans:plans)
                    } else if let plan=edit.body.changes.first(where:{ $0[1]=="budget" }) {
                        let removals=edit.body.changes.filter { $0[1]=="posting" && $0[3] == #"["void"]"# }
                        guard removals.count+1==edit.body.changes.count
                        else { throw FinanceError.corrupt }
                        let fields=try JSONDecoder().decode([String].self,from:Data(plan[3].utf8))
                        expected=try EntityEntry.revisedBudget(prior,journal:journal,fields:fields,cancel:removals.map { $0[0] }.joined(separator:","))
                    } else {
                    var updates=[EntityEntry]()
                    for id in edit.affected_ids {
                        if result.values[id]?.value == #"["void"]"#, !transactions.contains(where:{ $0.id==id }) {
                            updates.append(EntityEntry(kind:.void,original:id))
                            continue
                        }
                        guard let item=transactions.first(where:{ $0.id==id }),let funding=item.entries.last,
                              funding.amount<0 else { throw FinanceError.corrupt }
                        let parts=item.entries.dropLast().map { $0.account+"="+String($0.amount) }.joined(separator:",")
                        updates.append(EntityEntry(kind:.amend,other:parts,minor:String(funding.amount.magnitude),original:id))
                    }
                    expected=try EntityEntry.amendTogether(updates,in:prior,journal:journal)
                    }
                    guard expected.dependencies==edit.dependencies,expected.body.changes==edit.body.changes
                    else { throw FinanceError.corrupt }
                    for id in edit.affected_ids { current[id]=edit.op_id }
                    revisions.append(edit.op_id)
                    continue
                }
                guard unresolved.isEmpty, edit.kind == "entity.write", edit.body.changes.count == 1, ["posting","budget","account","category","mapping","rule","claim","due","position","saving","proof","watch","scenario"].contains(row[1]),
                      row[2] == (current[row[0]] ?? ""), edit.dependencies.allSatisfy(operations.contains),
                      operations.insert(edit.op_id).inserted, commands.insert(edit.command_id).inserted
                else { throw FinanceError.corrupt }
                if blocked {
                    let prefix = edits + localChanges.prefix(revisions.count)
                    let prior = try EntityStream.replay(prefix, book: journal.bookID)
                    var amount = "0"
                    if row[3] != #"["void"]"# {
                        guard let value = try JSONSerialization.jsonObject(with: Data(row[3].utf8)) as? [Any],
                              value.count == 4, let lines = value[2] as? [[String]], let first = lines.first,
                              first.count == 2 else { throw FinanceError.corrupt }
                        amount = first[1].hasPrefix("-") ? String(first[1].dropFirst()) : first[1]
                    }
                    let safe = try EntityLedger.correct(prior,book:journal.bookID,id:row[0],parent:row[2],minor:amount)
                    guard edit.dependencies.isEmpty, safe.body.changes == edit.body.changes else { throw FinanceError.corrupt }
                    let after = try EntityStream.replay(prefix + [bytes], book: journal.bookID)
                    blocked = try !EntityLedger(after, isolatedSubtotal: true).excluded.isEmpty
                }
                current[row[0]] = edit.op_id
                revisions.append(edit.op_id)
            }
            for cuts in monthCuts?.values ?? Dictionary<String,[[String]]>().values {
                for cut in cuts {
                    let included = Set(cut)
                    guard !revisions.drop(while: included.contains).contains(where: included.contains)
                    else { throw FinanceError.corrupt }
                }
            }
            edits += localChanges
            checkLedger=hasChart && !blocked && unresolved.isEmpty
        }
        var view = try EntityStream.replay(edits, book: journal.bookID)
        if checkLedger { _ = try EntityLedger(view) }
        for (period, cuts) in monthCuts ?? [:] {
            guard !cuts.isEmpty else { throw FinanceError.corrupt }
            _ = try view.months(period, cuts: cuts, book: journal.bookID)
        }
        if localChanges != nil, !view.waiting.isEmpty { throw FinanceError.corrupt }
        var sources = [String:[ImportSourceReview.Member]]()
        var seen = Set<String>(), operations = Set<String>(), commands = Set<String>()
        var complete = !batches.isEmpty
        for (id, items) in batches {
            var batch = try ImportBatchProjection(seed: seed)
            for (event, record) in items {
                if case .commit(_,nil) = event.payload { throw FinanceError.corrupt }
                _ = try batch.consume(event, recordID: record)
            }
            if batch.status(id) == .cancelled { continue }
            guard batch.status(id) == .committed, let header = items.first?.0.header else { complete = false; continue }
            guard operations.insert(header.operation).inserted, commands.insert(header.command).inserted
            else { throw FinanceError.duplicate }
            for row in batch.journal.ledger.transactions {
                guard let key = row.strong_key, seen.insert(row.id).inserted else { throw FinanceError.duplicate }
                sources[key,default: []].append(.init(operation: header.operation, transaction: row.id,
                    day: row.business_date, expense: row.entries[0].account, funding: row.entries[1].account,
                    amount: row.entries[0].amount))
            }
        }
        let groups = try sources.map { try ImportSourceReview.resolve($0.key, members: $0.value) }
        var base: Int64 = 0
        for group in groups {
            if let row = group.representative { try ImportBatchEvent.add(row.amount, to: &base) }
        }
        if complete && view.waiting.isEmpty {
            view.verifiedImports = ImportSourceReview(groups: groups,total: base)
        }
        for decision in localSources {
            guard view.verifiedImports?.groups.contains(where: {
                $0.source == decision.source && $0.disputed == decision.members
            }) == true else { throw FinanceError.corrupt }
        }
        return view
    }
}
#endif

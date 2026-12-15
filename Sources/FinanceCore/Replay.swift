import Foundation

/// Input is scoped to one authenticated book. digest covers normalized business fields,
/// including reversal semantics but excluding transport and randomly generated IDs.
enum Replay {
    struct Operation: Sendable {
        let opId, txId: String
        let parents: [String]
        let commandId, digest: String
        let strongKey: String?
        let reversed: Bool

        func equivalent(to other: Operation) -> Bool {
            txId == other.txId && commandId == other.commandId &&
                digest == other.digest && strongKey == other.strongKey &&
                reversed == other.reversed && Set(parents) == Set(other.parents)
        }
    }

    struct Projection: Sendable, Equatable {
        let active, conflicts: [String]
        let aliases: [String: String]
    }

    enum Failure: Error { case invalidOperation, missingDependency, cycle }

    static func resolve(_ input: [Operation]) throws -> Projection {
        var index = [String: Operation]()
        for op in input {
            guard [op.opId, op.txId, op.commandId, op.digest].allSatisfy({
                !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }), Set(op.parents).count == op.parents.count,
            index[op.opId]?.equivalent(to: op) != false else { throw Failure.invalidOperation }
            index[op.opId] = op
        }
        let ordered = index.values.sorted { $0.opId < $1.opId }
        var excluded = Set<String>(), conflicts = Set<String>()
        var aliases = [String: String]()

        func deduplicate(_ group: [Operation], equivalent: (Operation, Operation) -> Bool) {
            guard let first = group.first else { return }
            if group.allSatisfy({ equivalent(first, $0) }) {
                for item in group.dropFirst() {
                    aliases[item.opId] = first.opId
                    excluded.insert(item.opId)
                }
            } else {
                let ids = group.map(\.opId)
                conflicts.formUnion(ids)
                excluded.formUnion(ids)
            }
        }
        for group in Dictionary(grouping: ordered, by: \.commandId).values {
            deduplicate(group) { $0.equivalent(to: $1) }
        }
        let distinct = ordered.filter { !excluded.contains($0.opId) }
        var selected = [Operation]()
        for group in Dictionary(grouping: distinct, by: \.txId).values {
            let graph = try Graph(group, aliases: aliases)
            let heads = graph.children.compactMap { $0.value.isEmpty ? $0.key : nil }
            if heads.count > 1 { conflicts.formUnion(heads) }
            if let id = graph.uniqueBase(heads), let op = index[id] { selected.append(op) }
        }
        selected.sort { $0.opId < $1.opId }
        for (key, group) in Dictionary(grouping: selected, by: \.strongKey) where key != nil {
            deduplicate(group) { $0.digest == $1.digest && $0.reversed == $1.reversed }
        }
        return Projection(active: selected.filter { !$0.reversed && !excluded.contains($0.opId) }.map(\.opId),
                          conflicts: conflicts.sorted(), aliases: aliases)
    }

    private struct Graph {
        var parents = [String: Set<String>]()
        var children = [String: Set<String>]()

        init(_ group: [Operation], aliases: [String: String]) throws {
            for node in group {
                parents[node.opId] = Set(node.parents.map { aliases[$0] ?? $0 })
                children[node.opId] = []
            }
            var remaining = parents.mapValues(\.count)
            for (child, edges) in parents {
                for parent in edges {
                    guard children[parent] != nil else { throw Failure.missingDependency }
                    children[parent]?.insert(child)
                }
            }
            var stack = remaining.compactMap { $0.value == 0 ? $0.key : nil }
            var processed = 0
            while let id = stack.popLast() {
                processed += 1
                for child in children[id] ?? [] {
                    remaining[child, default: 0] -= 1
                    if remaining[child] == 0 { stack.append(child) }
                }
            }
            guard processed == group.count else { throw Failure.cycle }
        }

        func uniqueBase(_ heads: [String]) -> String? {
            guard heads.count > 1 else { return heads.first }
            var common = Set(parents.keys)
            for head in heads {
                var ancestors = Set<String>(), stack = [head]
                while let id = stack.popLast() {
                    if ancestors.insert(id).inserted { stack.append(contentsOf: parents[id] ?? []) }
                }
                common.formIntersection(ancestors)
                if common.isEmpty { return nil }
            }
            let latest = common.filter { children[$0]?.isDisjoint(with: common) == true }
            return latest.count == 1 ? latest.first : nil
        }
    }
}

import CryptoKit
import Foundation

// Restricted posting.create profile. Never parse via a dictionary first:
// duplicate keys (including NFC aliases) must fail before Swift merges them.
struct PostingDigests: Sendable {
    let operation, command, source: String

    init(json: Data) throws {
        try self.init(json: json, archive: false)
    }

    static func archiveSource(_ json: Data) throws -> String {
        try Self(json: json, archive: true).source
    }

    // Validate before JSONSerialization can coalesce repeated (including escaped) keys.
    static func checkStringObject(_ bytes: Data, rulePriority:Bool=false,pageLimit:Bool=false) throws {
        guard bytes.count <= 32 * 1024, String(data: bytes, encoding: .utf8) != nil else { throw FinanceError.invalid }
        var reader = Reader(bytes: Array(bytes), rulePriority:rulePriority,pageLimit:pageLimit)
        guard case .object = try reader.value(depth: 0) else { throw FinanceError.invalid }
        reader.space()
        guard reader.index == bytes.count else { throw FinanceError.invalid }
    }

    private init(json: Data, archive: Bool) throws {
        guard json.count <= 1 << 20 else { throw FinanceError.invalid }
        var reader = Reader(bytes: Array(json))
        let root = try reader.value(depth: 0)
        reader.space()
        let business: Set<String> = ["schema_version", "rules_version", "book_id", "kind", "body"]
        let target = business.union(["entity_id", "affected_ids", "parents", "dependencies"])
        guard reader.index == json.count, case let .object(fields) = root,
              Set(fields.keys) == target.union(["op_id", "command_id"]),
              fields["schema_version"]?.text == "1", fields["rules_version"]?.text == "1",
              let kind = fields["kind"]?.text, case let .object(body) = fields["body"],
              ["book_id", "op_id", "command_id", "entity_id"].allSatisfy({ Self.validID(fields[$0]?.text) })
        else { throw FinanceError.invalid }
        if archive {
            guard ["posting.create", "posting.revise", "posting.void"].contains(kind),
                  Set(body.keys) == ["currency", "business_date", "entries", "note", "strong_key"],
                  case let .array(parents) = fields["parents"],
                  parents.count == (kind == "posting.create" ? 0 : 1)
            else { throw FinanceError.invalid }
        } else if kind != "posting.create" { throw FinanceError.invalid }
        for key in ["parents", "dependencies", "affected_ids"] {
            guard case let .array(list) = fields[key] else { throw FinanceError.invalid }
            let ids = list.compactMap(\.text)
            guard ids.count == list.count, ids.allSatisfy(Self.validID), ids == Set(ids).sorted(),
                  key != "affected_ids" || (ids.count == 1 && ids.first == fields["entity_id"]?.text)
            else { throw FinanceError.invalid }
        }
        operation = root.hash
        command = Value.object(fields.filter { target.contains($0.key) }).hash
        source = Value.object(fields.filter { business.contains($0.key) }).hash
    }

    static func entityCanonical(_ data: Data) throws -> String {
        guard data.count <= 1 << 20 else { throw FinanceError.invalid }
        var reader = Reader(bytes: Array(data))
        let root = try reader.value(depth: 0)
        reader.space()
        guard reader.index == data.count else { throw FinanceError.invalid }
        return root.canonical
    }

    static func validID(_ text: String?) -> Bool {
        guard let text, let id = UUID(uuidString: text), id.uuidString.lowercased() == text else { return false }
        return id.uuid.6 >> 4 == 4 && id.uuid.8 >> 6 == 2
    }

    private enum Value {
        case string(String), object([String: Value]), array([Value])

        var text: String? { if case .string(let s) = self { return s }; return nil }

        static func quoted(_ s: String) -> String {
            var out = "\""
            for scalar in s.unicodeScalars {
                switch scalar.value {
                case 8: out += "\\b"
                case 9: out += "\\t"
                case 10: out += "\\n"
                case 12: out += "\\f"
                case 13: out += "\\r"
                case 34: out += "\\\""
                case 92: out += "\\\\"
                case 0..<32: out += String(format: "\\u%04x", scalar.value)
                default: out.unicodeScalars.append(scalar)
                }
            }
            return out + "\""
        }

        var canonical: String {
            switch self {
            case .string(let value): return Self.quoted(value)
            case .array(let values): return "[" + values.map(\.canonical).joined(separator: ",") + "]"
            case .object(let fields):
                let keys = fields.keys.sorted { $0.utf16.lexicographicallyPrecedes($1.utf16) }
                let pairs = keys.map { Self.quoted($0) + ":" + fields[$0]!.canonical }
                return "{" + pairs.joined(separator: ",") + "}"
            }
        }

        var hash: String {
            SHA256.hash(data: Data(canonical.utf8)).map { String(format: "%02x", $0) }.joined()
        }
    }

    private struct Reader {
        let bytes: [UInt8]
        var rulePriority=false
        var pageLimit=false
        var index = 0

        mutating func space() {
            while index < bytes.count && [9, 10, 13, 32].contains(bytes[index]) { index += 1 }
        }

        mutating func take(_ byte: UInt8) -> Bool {
            space()
            guard index < bytes.count, bytes[index] == byte else { return false }
            index += 1
            return true
        }

        mutating func string() throws -> String {
            guard take(34) else { throw FinanceError.invalid }
            let start = index - 1
            while index < bytes.count {
                let byte = bytes[index]
                index += 1
                if byte == 92 { index += 1 }
                if byte == 34 {
                    let data = Data(bytes[start..<index])
                    return try JSONDecoder().decode(String.self, from: data).precomposedStringWithCanonicalMapping
                }
            }
            throw FinanceError.invalid
        }

        mutating func value(depth: Int) throws -> Value {
            guard depth <= 32 else { throw FinanceError.invalid }
            if take(123) {
                var fields: [String: Value] = [:]
                if take(125) { return .object(fields) }
                repeat {
                    let key = try string()
                    guard fields[key] == nil, take(58) else { throw FinanceError.invalid }
                    if (rulePriority && depth==3 && key=="priority") || (pageLimit && depth==1 && key=="limit") {
                        space()
                        let start=index
                        guard index<bytes.count,(49...57).contains(bytes[index]) else { throw FinanceError.invalid }
                        while index<bytes.count,(48...57).contains(bytes[index]) { index+=1 }
                        guard index-start<=4 else { throw FinanceError.invalid }
                        fields[key] = .string(String(decoding:bytes[start..<index],as:UTF8.self))
                    } else {
                        fields[key] = try value(depth: depth + 1)
                    }
                } while take(44)
                guard take(125) else { throw FinanceError.invalid }
                return .object(fields)
            }
            if take(91) {
                var values: [Value] = []
                if take(93) { return .array(values) }
                repeat { values.append(try value(depth: depth + 1)) } while take(44)
                guard take(93) else { throw FinanceError.invalid }
                return .array(values)
            }
            return .string(try string())
        }
    }
}

import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only on this host; no Swift compilation, test or device execution.
@Suite("CSV immutable identity plan")
struct AccountLedgerCSVIdentityPlanTests {
    typealias Record = [String: ConnorJSONValue]
    private func fixture() throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/csv-identity-plan-v1.json"))) }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    private func rows(_ v: Record,_ k: String) throws -> [Record] { guard case let .array(values)? = v[k] else { throw AccountLedgerError.invalid("fixture rows") }; return try values.map { guard case let .object(r) = $0 else { throw AccountLedgerError.invalid("fixture row") }; return r } }
    private func plan(_ f: Record) throws -> AccountLedgerCSVIdentityPlan.Plan { try .init(root: object(f,"expectedRoot"),members: rows(f,"expectedMembers")) }
    @Test func independentManifestAndCleanSelectionPreserveInitialEvidence() throws {
        let f = try fixture(); let built = try AccountLedgerCSVIdentityPlan.build(review: object(f,"inputReview"),preview: object(f,"inputPreview"),request: AccountLedgerContract.text(f,"requestId"),recordedAt: "2026-01-06T00:00:00.000Z"); let expectedRoot = try object(f,"expectedRoot"); #expect(built.root == expectedRoot); #expect(ConnorJSONValue.array(built.members.map { .object($0) }) == f["expectedMembers"]); try AccountLedgerCSVIdentityPlan.verify(built)
        var root = built.root; var members = built.members; root["parentRevisionId"] = root["revisionId"]; root["revisionId"] = .string("clean_plan_selection"); root["recordedAt"] = .string("2026-02-01T00:00:00.000Z"); members[0]["parentRevisionId"] = members[0]["revisionId"]; members[0]["revisionId"] = .string("clean_row_selection"); try AccountLedgerCSVIdentityPlan.verify(.init(root: root,members: members)); #expect(try AccountLedgerCSVIdentityPlan.manifestDigest(root: root,members: members) == AccountLedgerContract.text(built.root,"planDigest"))
    }
    @Test func missingDuplicateBorrowedAndChangedRowsNeverVerify() throws {
        let f = try fixture(); let p = try plan(f); #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.verify(.init(root: p.root,members: Array(p.members.dropFirst()))) }; #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.verify(.init(root: p.root,members: p.members + [p.members[0]])) }
        for field in ["status","reason","businessDate","transactionBusinessDate","currentTargetRevisionId"] { var members = p.members; var row = try object(members[0],"identityRow"); row[field] = .string("changed"); members[0]["identityRow"] = .object(row); #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.verify(.init(root: p.root,members: members)) } }
        var members = p.members; members[0]["identityPlanId"] = .string("identity_plan_" + String(repeating: "a",count: 24)); #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.verify(.init(root: p.root,members: members)) }
        var missing = p.members; var row = try object(missing[0],"identityRow"); row.removeValue(forKey: "transactionBusinessDate"); missing[0]["identityRow"] = .object(row); #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.verify(.init(root: p.root,members: missing)) }
    }
    @Test func invalidTypesUnknownFieldsAndGenericWritesAreRejected() throws {
        let p = try plan(fixture()); for value in [ConnorJSONValue.null,.string("1"),.bool(true),.object([:]),.array([])] { var root = p.root; root["identityPlanVersion"] = value; #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_batches",value: root) } }
        for value in [ConnorJSONValue.null,.string("false"),.number(0),.object([:]),.array([])] { var member = p.members[0]; var row = try object(member,"identityRow"); row["dateVariant"] = value; member["identityRow"] = .object(row); #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_sources",value: member) } }
        for (collection,value) in [("finance_batches",p.root),("finance_sources",p.members[0])] { var unknown = value; unknown["unexpected"] = .string("data"); #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: collection,value: unknown) }; #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.checkWrite(collection: collection,value: value,old: nil) }; var disguised = value; disguised["kind"] = .string("disguised"); #expect(throws: (any Error).self) { try AccountLedgerCSVIdentityPlan.checkWrite(collection: collection,value: disguised,old: value) } }
    }
}

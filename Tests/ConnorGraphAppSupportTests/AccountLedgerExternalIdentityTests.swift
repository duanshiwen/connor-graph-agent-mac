import Foundation
import Testing
import ConnorGraphAgent
@testable import ConnorGraphAppSupport

// Source/static checks only on this host; no Swift compiler, test or device execution.
@Suite("External source literal identity")
struct AccountLedgerExternalIdentityTests {
    typealias Record = [String: ConnorJSONValue]
    private func text(_ v: Record,_ k: String) -> String { AccountLedgerContract.text(v,k) }
    private func fixture() throws -> Record { let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent(); return try JSONDecoder().decode(Record.self,from: Data(contentsOf: root.appendingPathComponent("docs/ledger-fixtures/external-identity-v1.json"))) }
    private func object(_ v: Record,_ k: String) throws -> Record { guard case let .object(r)? = v[k] else { throw AccountLedgerError.invalid("fixture object") }; return r }
    @Test func lookupDistinguishesReservationsAndCurrentFinancialEvidence() throws {
        let f = try fixture(); let identity = try object(f,"identity"); let b = try object(f,"expectedRecord"); let tx: Record = ["id": .string("expense_tx"),"bookId": .string("book"),"revisionId": .string("expense_rev")]
        func read(_ binding: Record?, _ occupied: Bool, _ t: Record?, book: Bool = false, disputed: Bool = false, pending: Bool = false, compensated: Bool = false) throws -> Record { try AccountLedgerExternalIdentity.lookup(book: "book",identity: identity,binding: binding,occupied: occupied,transaction: t,bookConflict: book,identityConflict: disputed,transactionPending: pending,compensated: compensated) }
        func check(_ status: String, _ r: Record) { #expect(r["status"] == .string(status)); #expect(r["availableForBinding"] == .bool(status == "unbound")); #expect(r["currentTransactionValid"] == .bool(status == "bound")); #expect(r["postedTransactionCount"] == .number(0)) }
        check("unbound",try read(nil,false,nil)); check("reserved",try read(nil,true,nil)); check("pending",try read(nil,false,nil,book: true)); check("pending",try read(nil,false,nil,disputed: true)); check("pending",try read(b,true,nil)); check("bound",try read(b,true,tx)); check("pending",try read(b,true,tx,pending: true)); check("compensated",try read(b,true,tx,compensated: true)); var changed = tx; changed["revisionId"] = .string("later"); check("changed",try read(b,true,changed)); changed["voided"] = .bool(true); check("voided",try read(b,true,changed))
    }
    @Test func literalIdentityAndBindingMatchIndependentVector() throws {
        let f = try fixture(); let r = try object(f,"expectedRecord"); let identity = try object(f,"identity")
        #expect(try AccountLedgerExternalIdentity.key(book: "book",identity: identity) == text(r,"identityKey"))
        let actual = try AccountLedgerExternalIdentity.build(book: "book",identity: identity,transaction: "expense_tx",revision: "expense_rev",reason: text(r,"reason"),request: text(f,"requestId")); #expect(actual == r); try AccountLedgerContract.validate(collection: "finance_sources",value: r)
        if case let .array(variants)? = f["variants"] { for value in variants { if case let .object(v) = value { let i = try object(v,"identity"); #expect(try AccountLedgerExternalIdentity.key(book: "book",identity: i) == text(v,"expectedKey")) } } }
        #expect(try AccountLedgerExternalIdentity.key(book: "other",identity: identity) == text(f,"otherBookKey"))
        var clean = r; clean["parentRevisionId"] = r["revisionId"]; clean["revisionId"] = .string("clean_selection"); try AccountLedgerContract.validate(collection: "finance_sources",value: clean)
        for field in ["platform","sourceAccount","externalTransactionId","eventType","identityKey","transactionId","transactionRevisionId","reason","creationKey","requestDigest","kind"] { var bad = r; bad[field] = .string("changed"); #expect(throws: (any Error).self) { try AccountLedgerContract.validate(collection: "finance_sources",value: bad) } }
        #expect(throws: (any Error).self) { try AccountLedgerExternalIdentity.checkWrite(collection: "finance_sources",value: r,old: nil) }
        for field in ["platform","sourceAccount","externalTransactionId","eventType"] { for value in [ConnorJSONValue.string(""),.string(" "),.string("a\nb"),.number(123),.null,.bool(false),.array([]),.object([:])] { var bad = identity; bad[field] = value; #expect(throws: (any Error).self) { try AccountLedgerExternalIdentity.key(book: "book",identity: bad) } } }
    }
}

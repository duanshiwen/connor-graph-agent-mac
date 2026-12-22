import XCTest
import Foundation
@testable import FinanceCore
#if canImport(CryptoKit)
import CryptoKit
#endif

final class SyncTests: XCTestCase {
    #if canImport(CryptoKit)
    func testFrozenEnvelopeFraming() throws {
        let key=SymmetricKey(size:.bits256)
        let record=try FinanceRecord.seal(Data([1]),owner:"42",epoch:"1",version:"1",key:key)
        let book=financeID()
        func verify(_ packets:[FinanceRecord]) throws {
            try FrozenEntityEvidence(book:book,packets:packets).verify(book,owner:"42",epoch:"1")
        }
        try verify([record])
        let duplicate=FinanceRecord(recordId:financeID(),envelope:record.envelope)
        XCTAssertThrowsError(try verify([record,duplicate]))
        let large=FinanceRecord.Envelope(alg:"A256GCM",keyVersion:"1",nonce:record.envelope.nonce,
                                         ciphertext:String(repeating:"A",count:1_048_576))
        XCTAssertThrowsError(try verify([FinanceRecord(recordId:financeID(),envelope:large)]))
    }
    #endif

    func testAAD() throws {
        let id = "11111111-2222-4333-8444-555555555555"
        let bytes = try FinanceRecord.aad(owner: "42", epoch: "1", record: id, version: "2")
        XCTAssertEqual(String(decoding: bytes, as: UTF8.self), "[\"finance_v1\",\"42\",\"1\",\"\(id)\",\"2\"]")
        XCTAssertThrowsError(try FinanceRecord.aad(owner: "42", epoch: "01", record: id, version: "2"))
    }

    func testInterruptedPull() throws {
        var stream = FinanceInbox(owner: "42", epoch: "1")
        let envelope = FinanceRecord.Envelope(alg: "A256GCM", keyVersion: "1", nonce: "synthetic", ciphertext: "synthetic")
        let first = FinanceInbox.Item(cursor: "1", record: FinanceRecord(recordId: financeID(), envelope: envelope))
        let second = FinanceInbox.Item(cursor: "2", record: FinanceRecord(recordId: financeID(), envelope: envelope))
        XCTAssertThrowsError(try stream.receive([second], owner: "42", epoch: "1"))
        XCTAssertThrowsError(try stream.receive([first], owner: "41", epoch: "1"))
        XCTAssertThrowsError(try stream.receive([first], owner: "42", epoch: "2"))
        XCTAssertEqual(stream.received, 0)
        try stream.receive([first, second], owner: "42", epoch: "1")
        try stream.mark(1, as: .missingDependencies)
        try stream.mark(2, as: .applied)
        stream = try JSONDecoder().decode(FinanceInbox.self, from: JSONEncoder().encode(stream))
        try stream.receive([first, second], owner: "42", epoch: "1")
        XCTAssertEqual(stream.received, 2)
        XCTAssertEqual(stream.applied, 0)
        try stream.mark(1, as: .conflict)
        XCTAssertEqual(stream.applied, 2)
    }

    func testRepayment() throws {
        var j = Journal(currency: .CNY, timezone: "Asia/Shanghai",
                        accounts: ["bank": .asset, "card": .liability, "fee": .expense], liquid: ["bank"])
        let form = Booking(kind: .repayment, account: "bank", counterparty: "card",
                           amount: "102", date: "2026-12-14", interest: "2", interestCategory: "fee")
        let operation = try form.command(in: j)
        _ = try j.apply(operation, sync: false)
        XCTAssertEqual(try j.summary().expense, 200)
        XCTAssertEqual(try j.summary().debt, -10000)
        XCTAssertEqual(try j.summary().cashFlow, -10200)
    }

    #if canImport(CryptoKit)
    func testSixClientEnvelopes() throws {
        struct Sample: Decodable {
            let userId, epoch, key, plaintext: String
            let envelope: FinanceRecord.Envelope
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "envelope-v1", withExtension: "json"))
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: url))
        let key = SymmetricKey(data: try XCTUnwrap(Data(base64Encoded: sample.key)))
        var nonces = Set<String>(), ids = Set<String>()
        for sender in ["mac", "ios", "android", "harmony", "windows", "linux"] {
            let file = try XCTUnwrap(Bundle.module.url(forResource: sender, withExtension: "json", subdirectory: "interop"))
            let record = try JSONDecoder().decode(FinanceRecord.self, from: Data(contentsOf: file))
            XCTAssertTrue(nonces.insert(record.envelope.nonce).inserted, sender)
            XCTAssertTrue(ids.insert(record.recordId).inserted, sender)
            XCTAssertEqual(record.envelope.keyVersion, sample.envelope.keyVersion, sender)
            let clear = try record.open(owner: sample.userId, epoch: sample.epoch, key: key)
            XCTAssertEqual(clear, Data(sample.plaintext.utf8), sender)
            XCTAssertThrowsError(try record.open(owner: "98", epoch: sample.epoch, key: key), sender)
            XCTAssertThrowsError(try record.open(owner: sample.userId, epoch: "99", key: key), sender)
            let swapped = FinanceRecord(recordId: financeID(), envelope: record.envelope)
            XCTAssertThrowsError(try swapped.open(owner: sample.userId, epoch: sample.epoch, key: key), sender)
        }
    }

    func testSharedEnvelope() throws {
        struct Vector: Decodable {
            let userId, epoch, key, plaintext: String
        }
        let url = try XCTUnwrap(Bundle.module.url(forResource: "envelope-v1", withExtension: "json"))
        let data = try Data(contentsOf: url)
        let fixture = try JSONDecoder().decode(Vector.self, from: data)
        let record = try JSONDecoder().decode(FinanceRecord.self, from: data)
        let key = SymmetricKey(data: try XCTUnwrap(Data(base64Encoded: fixture.key)))
        let bytes = try record.open(owner: fixture.userId, epoch: fixture.epoch, key: key)
        XCTAssertEqual(bytes, Data(fixture.plaintext.utf8))
        XCTAssertThrowsError(try record.open(owner: fixture.userId, epoch: "9", key: key))
        XCTAssertThrowsError(try record.open(owner: "99", epoch: fixture.epoch, key: key))
    }

    func testAuthenticatedEncryption() throws {
        let key = SymmetricKey(size: .bits256)
        let raw = Data("synthetic".utf8)
        let record = try FinanceRecord.seal(raw, owner: "42", epoch: "1", version: "1", key: key)
        XCTAssertEqual(try record.open(owner: "42", epoch: "1", key: key), raw)
        XCTAssertThrowsError(try record.open(owner: "43", epoch: "1", key: key))
        XCTAssertThrowsError(try record.open(owner: "42", epoch: "2", key: key))
    }
    #endif
}

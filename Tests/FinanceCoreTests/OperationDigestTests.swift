import XCTest
@testable import FinanceCore

final class OperationDigestTests: XCTestCase {
    func testDigestProfile() throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "operation-digests-v1", withExtension: "json"))
        let vectors = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: [String: Any]])
        XCTAssertEqual(vectors.count, 7)
        for (name, vector) in vectors {
            var input = try XCTUnwrap(vector["input"] as? [String: Any])
            let expected = try XCTUnwrap(vector["expected"] as? [String: String])
            let data = try JSONSerialization.data(withJSONObject: input)
            let hashes = try PostingDigests(json: data)
            XCTAssertEqual(hashes.operation, expected["operation"], name)
            XCTAssertEqual(hashes.command, expected["command"], name)
            XCTAssertEqual(hashes.source, expected["source"], name)
            guard name == "original" else { continue }
            let original = String(decoding: data, as: UTF8.self)
            for extra in [#""cursor":"9""#, #""kind":"posting.create""#] {
                XCTAssertThrowsError(try PostingDigests(json: Data(("{"+extra+","+original.dropFirst()).utf8)))
            }
            let key = #""body":{"#
            let duplicate = original.replacingOccurrences(of: key, with: key + #""é":"a","e\u0301":"b","#)
            XCTAssertThrowsError(try PostingDigests(json: Data(duplicate.utf8)))
            let a = try XCTUnwrap(input["book_id"] as? String)
            let b = try XCTUnwrap(input["op_id"] as? String)
            for bad in [[a, a], [b, a], ["bad"]] {
                input["parents"] = bad
                XCTAssertThrowsError(try PostingDigests(json: JSONSerialization.data(withJSONObject: input)))
            }
            input["parents"] = []
            input["body"] = ["amount": 38]
            XCTAssertThrowsError(try PostingDigests(json: JSONSerialization.data(withJSONObject: input)))
        }
    }
}

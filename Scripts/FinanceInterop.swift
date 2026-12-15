import Foundation
import CryptoKit

// Run only with the checked-in synthetic fixture. Does not consult any device or account key.
@main
struct FinanceInterop {
    struct Sample: Decodable {
        let userId, epoch, key, plaintext: String
        let envelope: FinanceRecord.Envelope
    }

    static func main() throws {
        let file = URL(fileURLWithPath: "Tests/FinanceCoreTests/envelope-v1.json")
        let sample = try JSONDecoder().decode(Sample.self, from: Data(contentsOf: file))
        guard let bytes = Data(base64Encoded: sample.key), bytes.count == 32 else {
            throw FinanceError.invalid
        }
        let key = SymmetricKey(data: bytes)
        let body = Data(sample.plaintext.utf8)
        let record = try FinanceRecord.seal(body, owner: sample.userId, epoch: sample.epoch,
                                            version: sample.envelope.keyVersion, key: key)
        guard try record.open(owner: sample.userId, epoch: sample.epoch, key: key) == body else {
            throw FinanceError.corrupt
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        FileHandle.standardOutput.write(try encoder.encode(record))
    }
}

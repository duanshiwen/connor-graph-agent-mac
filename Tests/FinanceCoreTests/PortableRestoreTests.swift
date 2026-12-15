#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class PortableRestoreTests: XCTestCase, @unchecked Sendable {
    private final class Time: @unchecked Sendable {
        private let lock = NSLock()
        private var value = ContinuousClock.now
        func now() -> ContinuousClock.Instant { lock.withLock { value } }
        func expire() { lock.withLock { value = value.advanced(by: .seconds(300)) } }
    }

    func testPortableSlotPublicationAndRollback() async throws {
        struct Ring: Decodable {
            let key, user, epoch, book: String
            let archive, original: Data
            let originals: [String: String]
        }
        struct Replay: Decodable { let archive: Data }
        func sample(_ name: String) throws -> Data {
            try Data(contentsOf: XCTUnwrap(Bundle.module.url(forResource: name, withExtension: "json")))
        }
        let ring = try JSONDecoder().decode(Ring.self, from: sample("keyring-v1"))
        let ledger = try JSONDecoder().decode(Replay.self, from: sample("replay-v4")).archive
        let document = try XCTUnwrap(ring.originals.keys.first)
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("source")
        let file = root.appendingPathComponent("active")
        let sentinel = Data("unchanged".utf8)
        try sentinel.write(to: file)
        try ring.original.write(to: source)
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset], liquid: ["bank"])
        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(journal)) as? [String: Any])
        json["bookID"] = ring.book
        let active = try JSONDecoder().decode(Journal.self, from: JSONSerialization.data(withJSONObject: json))
        let localKey = SymmetricKey(size: .bits256), clock = Time()
        func service(_ epoch: String = "2", writable: Bool = true) throws -> FinanceService {
            let session = try FinanceSession(scope: .init(owner: ring.user, device: "device", session: financeID(),
                                                           epoch: epoch, generation: 1),
                                             foreground: true, unlocked: true, writable: writable)
            return FinanceService(isolated: active, file: file, session: session, testKey: localKey, now: { clock.now() })
        }
        let store = try service()
        func prepare() async throws -> PortableReview {
            try await store.preparePortable(epoch: ring.epoch, ring: ring.archive, ledger: ledger, material: ring.key)
        }
        func publish(_ id: String, missing: Bool = false) async throws -> PortableReview {
            try await store.confirmPortable(id, ring: ring.archive, ledger: ledger, material: ring.key,
                                            originals: missing ? [:] : [document: source])
        }
        let preview = try await prepare()
        XCTAssertTrue(preview.olderEpoch)
        XCTAssertEqual(preview.missing, [document])
        do { _ = try await publish(preview.id, missing: true); XCTFail() } catch {}
        do { _ = try await publish(preview.id); XCTFail() } catch FinanceError.stale {}
        let expired = try await prepare()
        clock.expire()
        do { _ = try await publish(expired.id); XCTFail() } catch FinanceError.stale {}
        let cancelled = try await prepare()
        await store.cancel()
        do { _ = try await publish(cancelled.id); XCTFail() } catch FinanceError.stale {}
        await store.limitRestoreSpace(10)
        let limited = try await prepare()
        do { _ = try await publish(limited.id); XCTFail() } catch {}
        await store.limitRestoreSpace(.max)
        try ring.original.dropLast().write(to: source)
        let damaged = try await prepare()
        do { _ = try await publish(damaged.id); XCTFail() } catch {}
        let folder = file.appendingPathExtension("portable")
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: folder.path).isEmpty)
        try ring.original.write(to: source)
        let ready = try await prepare()
        let published = try await publish(ready.id)
        XCTAssertEqual(published.verified, 1)
        XCTAssertEqual(published.missing, [])
        XCTAssertEqual(published.history, 15)
        XCTAssertEqual(published.pending, 4)
        XCTAssertEqual(published.conflicts, 2)
        do { _ = try await publish(ready.id); XCTFail() } catch FinanceError.stale {}
        let revoked = try await prepare()
        store.session.revoke()
        do { _ = try await publish(revoked.id); XCTFail() } catch FinanceError.locked {}
        let reader = try service(writable: false)
        let ids = try await reader.portableIDs()
        XCTAssertEqual(ids, [ready.id])
        let reopened = try await reader.openPortable(ready.id, epoch: ring.epoch, material: ring.key)
        XCTAssertEqual(reopened, published)
        do { _ = try await reader.openPortable(ready.id, epoch: ring.epoch, material: BackupContainer.newRecoveryMaterial()); XCTFail() } catch {}
        do { _ = try await service("3").openPortable(ready.id, epoch: ring.epoch, material: ring.key); XCTFail() } catch {}
        do { _ = try await reader.preparePortable(epoch: ring.epoch, ring: ring.archive, ledger: ledger, material: ring.key); XCTFail() } catch FinanceError.denied {}
        let slot = folder.appendingPathComponent(ready.id)
        let wrapped = try Data(contentsOf: slot.appendingPathComponent("ring"))
        XCTAssertNotEqual(wrapped, ring.archive)
        let slots = try await reader.portableSlots()
        XCTAssertEqual(slots, [PortableSlot(id: ready.id, epoch: ring.epoch, damaged: false)])
        var corrupted = wrapped
        corrupted[corrupted.count - 1] ^= 1
        try corrupted.write(to: slot.appendingPathComponent("ring"))
        let damagedSlots = try await reader.portableSlots()
        XCTAssertEqual(damagedSlots, [PortableSlot(id: ready.id, epoch: nil, damaged: true)])
        do { _ = try await reader.openPortable(ready.id, epoch: ring.epoch, material: ring.key); XCTFail() } catch {}
        let aad = reader.session.storageBinding + Data("portable_v1/\(ring.book)/\(ring.epoch)/\(ready.id)".utf8)
        let legacy = try XCTUnwrap(AES.GCM.seal(ring.archive, using: localKey, authenticating: aad).combined)
        try legacy.write(to: slot.appendingPathComponent("ring"))
        let oldSlots = try await reader.portableSlots()
        XCTAssertEqual(oldSlots, [PortableSlot(id: ready.id, epoch: nil, damaged: false)])
        let legacyOpened = try await reader.openPortable(ready.id, epoch: ring.epoch, material: ring.key)
        XCTAssertEqual(legacyOpened, published)
        XCTAssertEqual(try Data(contentsOf: slot.appendingPathComponent("ring")), legacy)
        try ring.original.dropLast().write(to: slot.appendingPathComponent(document))
        do { _ = try await reader.openPortable(ready.id, epoch: ring.epoch, material: ring.key); XCTFail() } catch {}
        XCTAssertEqual(try Data(contentsOf: file), sentinel)
        let current = try await reader.snapshot()
        XCTAssertTrue(current.history.isEmpty)
        XCTAssertTrue(current.pendingSeal.isEmpty)
    }
}
#endif

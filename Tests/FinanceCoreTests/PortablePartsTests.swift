#if FINANCE_ISOLATED_TESTS
import CryptoKit
import XCTest
@testable import FinanceCore

final class PortablePartsTests: XCTestCase, @unchecked Sendable {
    struct Replay: Decodable { let user, epoch, book, key: String; let archive: Data }
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent(financeID())
    private let fm = FileManager.default
    private let key = SymmetricKey(size: .bits256)

    override func tearDown() { try? fm.removeItem(at: root) }

    @MainActor
    func testDirectoryBoundOriginalSelectionAndConfirmation() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay-v4", withExtension: "json"))
        let v = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: url))
        let folder = root.appendingPathComponent("selected")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        let document = financeID(), bytes = try packet(v, document, 3)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let archiveKey = SymmetricKey(data: try XCTUnwrap(Data(base64Encoded: v.key)))
        let ring = try RecoveryKeyring.seal(owner: v.user, epoch: v.epoch, book: v.book, archive: v.archive,
                                            originals: [document: hash], archiveKey: archiveKey,
                                            sourceKey: key, contentKeys: [SymmetricKey(size: .bits256)])
        let ringFile = folder.appendingPathComponent("keyring.cnfb")
        let ledger = folder.appendingPathComponent("ledger.cnfb")
        let original = folder.appendingPathComponent(document + ".cnfc")
        try ring.sealed.write(to: ringFile)
        try v.archive.write(to: ledger)
        let scope = FinanceSession.Scope(owner: v.user, device: "device", session: financeID(), epoch: "1", generation: 1)
        let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: true)
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: [:], liquid: [], bookID: v.book)
        let service = FinanceService(isolated: journal, file: root.appendingPathComponent("active"), session: session, testKey: key)
        let selection = PortableFolder(isolated: folder, format: .complete)
        let chunks = PortableFolder(isolated: folder, format: .parts)
        func preview(_ input: PortableFolder) async throws -> PortableInspection {
            try await service.inspectFolder(input, epoch: v.epoch, material: ring.material)
        }
        let pending = try await preview(selection)
        XCTAssertEqual(pending.review.missing, [document])
        XCTAssertFalse(pending.ready)
        let sibling = root.appendingPathComponent("outside")
        try bytes.write(to: sibling)
        try fm.createSymbolicLink(at: original, withDestinationURL: sibling)
        do { _ = try await preview(selection); XCTFail() } catch {}
        try fm.removeItem(at: original)
        try bytes.write(to: original)
        try fm.createSymbolicLink(at: folder.appendingPathComponent("unrelated"), withDestinationURL: sibling)
        let link = root.appendingPathComponent("linked")
        try fm.createSymbolicLink(at: link, withDestinationURL: folder)
        do { _ = try await preview(.init(isolated: link, format: .complete)); XCTFail() } catch {}
        do { _ = try await preview(.init(isolated: folder.appendingPathComponent("../selected"), format: .complete)); XCTFail() } catch {}
        let cancelled = try await preview(selection)
        await service.cancelPortable(cancelled.review.id)
        do { _ = try await service.confirmFolder(cancelled.review.id, folder: selection, material: ring.material); XCTFail() } catch {}
        let changed = try await preview(selection)
        try fm.removeItem(at: ledger)
        do { _ = try await service.confirmFolder(changed.review.id, folder: selection, material: ring.material); XCTFail() } catch {}
        try v.archive.write(to: ledger)
        do { _ = try await service.confirmFolder(changed.review.id, folder: selection, material: ring.material); XCTFail() } catch {}
        try split(bytes, at: folder.appendingPathComponent("parts").appendingPathComponent(hash))
        let mixed = try await preview(selection)
        do { _ = try await service.confirmFolder(mixed.review.id, folder: chunks, material: ring.material); XCTFail() } catch {}
        for source in [selection, chunks] {
            let plan = try await preview(source)
            XCTAssertTrue(plan.ready)
            let result = try await service.confirmFolder(plan.review.id, folder: source, material: ring.material)
            XCTAssertEqual(result, plan.review)
        }
        let slots = try await service.portableSlots()
        XCTAssertEqual(slots.count, 2)
        XCTAssertEqual(try Data(contentsOf: sibling), bytes)
        let model = PortableModel(service: service)
        model.epoch = v.epoch
        model.material = ring.material
        await model.inspect(selection)
        XCTAssertEqual(model.inspection?.ready, true)
        XCTAssertEqual(model.material, "")
        await model.confirm()
        XCTAssertNil(model.opened)
        model.material = ring.material
        await model.confirm()
        let published = try XCTUnwrap(model.opened)
        model.clear()
        XCTAssertNil(model.opened)
        XCTAssertEqual(model.epoch, "")
        await model.refresh()
        let slot = try XCTUnwrap(model.slots.first { $0.id == published.id })
        model.material = ring.material
        await model.reopen(slot)
        XCTAssertEqual(model.opened, published)
        XCTAssertEqual(model.material, "")
        model.clear()
        session.revoke()
        model.epoch = v.epoch
        model.material = ring.material
        await model.inspect(selection)
        XCTAssertNil(model.inspection)
        XCTAssertTrue(model.material.isEmpty)
    }

    private func packet(_ v: Replay, _ id: String, _ byte: UInt8) throws -> Data {
        let plain = root.appendingPathComponent(financeID())
        let sealed = root.appendingPathComponent(financeID())
        try Data(repeating: byte, count: 262147).write(to: plain)
        try Data().write(to: sealed)
        let input = try FileHandle(forReadingFrom: plain), output = try FileHandle(forWritingTo: sealed)
        defer { try? input.close(); try? output.close() }
        let codec = try ChunkArchive(owner: v.user, epoch: v.epoch, book: v.book, document: id)
        _ = try codec.seal(input, to: output, material: v.key)
        return try Data(contentsOf: sealed)
    }

    private func split(_ bytes: Data, at folder: URL) throws {
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        var offset = 8, index = 0
        while offset < bytes.count {
            let length = bytes[offset..<(offset + 4)].reduce(0) { $0 << 8 | Int($1) }
            offset += 4
            if length == 0 { continue }
            let name = offset + length == bytes.count ? "manifest" : String(index)
            try bytes.subdata(in: offset..<(offset + length)).write(to: folder.appendingPathComponent(name))
            offset += length
            index += 1
        }
    }

    func testGroupPreflightRecheckPublicationAndReadOnlyReopen() async throws {
        let url = try XCTUnwrap(Bundle.module.url(forResource: "replay-v4", withExtension: "json"))
        let v = try JSONDecoder().decode(Replay.self, from: Data(contentsOf: url))
        let parts = root.appendingPathComponent("parts")
        try fm.createDirectory(at: parts, withIntermediateDirectories: true)
        let ids = [financeID(), financeID()].sorted()
        var hashes = [String: String](), packets = [Data](), folders = [URL]()
        for (index, id) in ids.enumerated() {
            let bytes = try packet(v, id, UInt8(1 + index))
            let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            hashes[id] = hash
            let folder = parts.appendingPathComponent(hash)
            try split(bytes, at: folder)
            packets.append(bytes)
            folders.append(folder)
        }
        let archiveKey = SymmetricKey(data: try XCTUnwrap(Data(base64Encoded: v.key)))
        let ring = try RecoveryKeyring.seal(owner: v.user, epoch: v.epoch, book: v.book, archive: v.archive,
                                            originals: hashes, archiveKey: archiveKey, sourceKey: SymmetricKey(size: .bits256),
                                            contentKeys: [SymmetricKey(size: .bits256)])
        let file = root.appendingPathComponent("active")
        let destination = file.appendingPathExtension("portable")
        let sentinel = Data("unmodified".utf8)
        try sentinel.write(to: file)
        let journal = Journal(currency: .CNY, timezone: "Asia/Shanghai", accounts: ["bank": .asset], liquid: [], bookID: v.book)
        func open(_ writable: Bool = true, _ owner: String? = nil, _ epoch: String = "2") throws -> FinanceService {
            let scope = FinanceSession.Scope(owner: owner ?? v.user, device: "device", session: financeID(), epoch: epoch, generation: 1)
            let session = try FinanceSession(scope: scope, foreground: true, unlocked: true, writable: writable)
            return FinanceService(isolated: journal, file: file, session: session, testKey: key)
        }
        let store = try open()
        func prepare() async throws -> PortableInspection {
            try await store.preparePortableParts(epoch: v.epoch, ring: ring.sealed, ledger: v.archive,
                                                 material: ring.material, directory: parts)
        }
        func commit(_ id: String, ledger: Data? = nil, keyring: Data? = nil) async throws -> PortableReview {
            try await store.confirmPortableParts(id, ring: keyring ?? ring.sealed, ledger: ledger ?? v.archive,
                                                 material: ring.material, directory: parts)
        }
        let a = folders[0].appendingPathComponent("0"), b = folders[1].appendingPathComponent("1")
        let first = try Data(contentsOf: a), last = try Data(contentsOf: b)
        try fm.removeItem(at: a)
        try first.write(to: b)
        let gaps = try await prepare()
        XCTAssertFalse(gaps.ready)
        XCTAssertEqual(gaps.gaps, [ids[0]: [0], ids[1]: [1]])
        do { _ = try await commit(gaps.review.id); XCTFail() } catch FinanceError.stale {}
        try first.write(to: a)
        try last.write(to: b)
        let complete = try await prepare()
        XCTAssertTrue(complete.ready)
        XCTAssertEqual(complete.review.verified, 2)
        XCTAssertTrue(complete.review.olderEpoch)
        try last.write(to: a)
        do { _ = try await commit(complete.review.id); XCTFail() } catch {}
        try first.write(to: a)
        do { _ = try await commit(complete.review.id); XCTFail() } catch FinanceError.stale {}
        let changed = try await prepare()
        do { _ = try await commit(changed.review.id, ledger: v.archive + Data([1])); XCTFail() } catch {}
        let swapped = try await prepare()
        do { _ = try await commit(swapped.review.id, keyring: ring.sealed + Data([1])); XCTFail() } catch {}
        let mixed = try await prepare()
        do { _ = try await store.confirmPortable(mixed.review.id, ring: ring.sealed, ledger: v.archive,
                                                  material: ring.material, originals: [:]); XCTFail() } catch FinanceError.stale {}
        let revoked = try open()
        let ticket = try await revoked.preparePortableParts(epoch: v.epoch, ring: ring.sealed, ledger: v.archive,
                                                           material: ring.material, directory: parts)
        revoked.session.revoke()
        do { _ = try await revoked.confirmPortableParts(ticket.review.id, ring: ring.sealed, ledger: v.archive,
                                                        material: ring.material, directory: parts); XCTFail() } catch FinanceError.locked {}
        XCTAssertFalse(fm.fileExists(atPath: destination.path))
        let final = try await prepare()
        let published = try await commit(final.review.id)
        XCTAssertEqual(published, final.review)
        await store.lock()
        try fm.removeItem(at: parts)
        let reader = try open(false)
        let result = try await reader.openPortable(published.id, epoch: v.epoch, material: ring.material)
        XCTAssertEqual(result, published)
        for (i, id) in ids.enumerated() {
            let stored = destination.appendingPathComponent(published.id).appendingPathComponent(id)
            XCTAssertEqual(try Data(contentsOf: stored), packets[i])
        }
        for denied in try [open(false, "999"), open(false, nil, "3")] {
            do { _ = try await denied.openPortable(published.id, epoch: v.epoch, material: ring.material); XCTFail() } catch {}
        }
        let active = try await reader.snapshot()
        XCTAssertTrue(active.history.isEmpty && active.pendingSeal.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), sentinel)
    }
}
#endif

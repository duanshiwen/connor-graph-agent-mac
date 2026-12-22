import Foundation
import CryptoKit

// Only ciphertext leaves this type. The local metadata box is not a wire
// format and must not be submitted to ordinary sync or the posting stream.
enum FinanceBlob {
    static let chunkSize = 256 * 1024
    static let maxParts = 65_536

    struct Scope: Sendable {
        let owner, epoch, version: String
        init(owner: String, epoch: String, version: String) throws {
            for text in [owner, epoch, version] {
                guard let value = Int64(text), value > 0, String(value) == text else { throw FinanceError.invalid }
            }
            self.owner = owner
            self.epoch = epoch
            self.version = version
        }

        fileprivate func aad(_ blob: String, index: String? = nil) throws -> Data {
            if let index {
                return try JSONEncoder().encode(["finance_blob_v1", owner, epoch, blob, index])
            }
            return try JSONEncoder().encode(["finance_blob_local_v1", owner, epoch, blob, version])
        }
    }

    struct Part: Codable, Equatable, Sendable {
        let index: String
        let envelope: FinanceRecord.Envelope
    }

    struct Package: Sendable {
        let blobId: String
        let sealedMetadata: Data
        let parts: [Part]
    }

    private struct Metadata: Codable, Sendable {
        let fileKey: Data
        let manifest: Manifest
        var downloadOnly: Bool? = nil
    }

    private struct Manifest: Codable, Sendable {
        struct Entry: Codable, Sendable {
            let index, length, sha256: String
        }
        let blobId, length, sha256: String
        let parts: [Entry]

        func validate() throws {
            guard let id = UUID(uuidString: blobId), id.uuidString.lowercased() == blobId,
                  id.uuid.6 >> 4 == 4, id.uuid.8 >> 6 == 2,
                  (1...maxParts).contains(parts.count), validHash(sha256) else { throw FinanceError.invalid }
            var size = 0
            for (index, item) in parts.enumerated() {
                guard item.index == String(index), let n = Int(item.length), String(n) == item.length,
                      (1...chunkSize).contains(n), validHash(item.sha256) else { throw FinanceError.invalid }
                size += n
            }
            guard String(size) == length else { throw FinanceError.corrupt }
        }

        private func validHash(_ text: String) -> Bool {
            text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    static func seal(_ bytes: Data, scope: Scope, contentKey: SymmetricKey, size: Int = chunkSize, originalID: String? = nil) throws -> Package {
        guard contentKey.bitCount == 256, (1...chunkSize).contains(size),
              !bytes.isEmpty, bytes.count <= maxParts * size else { throw FinanceError.invalid }
        let id = originalID ?? financeID()
        guard UUID(uuidString: id)?.uuidString.lowercased() == id else { throw FinanceError.invalid }
        let fileKey = SymmetricKey(size: .bits256)
        var parts = [Part](), entries = [Manifest.Entry](), seen = Set<String>()
        for offset in stride(from: bytes.startIndex, to: bytes.endIndex, by: size) {
            let index = String(parts.count)
            let chunk = bytes[offset..<min(offset + size, bytes.endIndex)]
            let box = try AES.GCM.seal(chunk, using: fileKey, authenticating: scope.aad(id, index: index))
            let nonce = Data(box.nonce).base64EncodedString()
            guard seen.insert(nonce).inserted else { throw FinanceError.corrupt }
            parts.append(Part(index: index, envelope: .init(alg: "A256GCM", keyVersion: scope.version, nonce: nonce,
                                                            ciphertext: (box.ciphertext + box.tag).base64EncodedString())))
            entries.append(.init(index: index, length: String(chunk.count), sha256: digest(chunk)))
        }
        let manifest = Manifest(blobId: id, length: String(bytes.count), sha256: digest(bytes), parts: entries)
        let metadata = Metadata(fileKey: fileKey.withUnsafeBytes { Data($0) }, manifest: manifest)
        let box = try AES.GCM.seal(JSONEncoder().encode(metadata), using: contentKey, authenticating: scope.aad(id))
        guard let encrypted = box.combined else { throw FinanceError.corrupt }
        return Package(blobId: id, sealedMetadata: encrypted, parts: parts)
    }

    struct Receiver: Sendable {
        private let manifest: Manifest
        private let key: SymmetricKey
        private let scope: Scope
        private var verified = [Int: Part]()
        private var nonces = Set<String>()

        init(blobId: String, sealedMetadata: Data, scope: Scope, contentKey: SymmetricKey) throws {
            guard contentKey.bitCount == 256, sealedMetadata.count <= 16 << 20 else { throw FinanceError.invalid }
            let box = try AES.GCM.SealedBox(combined: sealedMetadata)
            let raw = try AES.GCM.open(box, using: contentKey, authenticating: scope.aad(blobId))
            try self.init(raw: raw, scope: scope)
            guard manifest.blobId == blobId else { throw FinanceError.corrupt }
        }

        #if FINANCE_ISOLATED_TESTS
        init(synthetic: Data, scope: Scope) throws { try self.init(raw: synthetic, scope: scope) }
        #endif

        private init(raw: Data, scope: Scope) throws {
            let decoded = try JSONDecoder().decode(Metadata.self, from: raw)
            guard decoded.fileKey.count == 32 else { throw FinanceError.invalid }
            try decoded.manifest.validate()
            manifest = decoded.manifest
            #if FINANCE_ISOLATED_TESTS
            downloadOnly = decoded.downloadOnly == true
            #endif
            key = SymmetricKey(data: decoded.fileKey)
            self.scope = scope
        }

        func matches(_ bytes: Data, digest: String) -> Bool {
            manifest.length == String(bytes.count) && manifest.sha256 == digest
        }

        #if FINANCE_ISOLATED_TESTS
        private(set) var downloadOnly=false
        private func manifestBytes(_ book:String) throws -> Data {
            guard PostingDigests.validID(book),manifest.parts.count<=64 else { throw FinanceError.invalid }
            let rows=manifest.parts.map { [$0.index,$0.length,$0.sha256] }
            let fields:[Any]=["CNFM0001",scope.owner,scope.epoch,book,scope.version,manifest.blobId,
                              manifest.length,manifest.sha256,key.withUnsafeBytes { Data($0) }.base64EncodedString(),rows]
            return try JSONSerialization.data(withJSONObject:fields,options:.withoutEscapingSlashes)
        }

        // CNFM has no entity op_id. Compare strictly decoded semantic aliases,
        // while the envelope and duplicate RecordId checks retain original bytes.
        func manifestIdentity(book:String) throws -> Data {try manifestBytes(book)}

        func sealManifest(book:String,content:SymmetricKey) throws -> FinanceRecord {
            guard !downloadOnly else { throw FinanceError.denied }
            _=try read()
            var raw=try manifestBytes(book)
            defer { raw.resetBytes(in:raw.indices) }
            return try FinanceRecord.seal(raw,owner:scope.owner,epoch:scope.epoch,version:scope.version,key:content)
        }

        init(remote:FinanceRecord,scope:Scope,book:String,content:SymmetricKey) throws {
            guard remote.envelope.keyVersion==scope.version,remote.envelope.ciphertext.utf8.count<=10944
            else { throw FinanceError.invalid }
            var raw=try remote.open(owner:scope.owner,epoch:scope.epoch,key:content)
            defer { raw.resetBytes(in:raw.indices) }
            guard raw.count<=8192,let f=try JSONSerialization.jsonObject(with:raw) as? [Any],f.count==10,
                  f[0] as? String == "CNFM0001",f[1] as? String == scope.owner,f[2] as? String == scope.epoch,
                  f[3] as? String == book,f[4] as? String == scope.version,PostingDigests.validID(book),
                  let id=f[5] as? String,id != remote.recordId,let length=f[6] as? String,let hash=f[7] as? String,
                  let encoded=f[8] as? String,let secret=Data(base64Encoded:encoded),secret.count==32,secret.base64EncodedString()==encoded,
                  let rows=f[9] as? [[String]],(1...64).contains(rows.count),rows.allSatisfy({ $0.count==3 })
            else { throw FinanceError.invalid }
            let meta=Manifest(blobId:id,length:length,sha256:hash,parts:rows.map { .init(index:$0[0],length:$0[1],sha256:$0[2]) })
            try meta.validate()
            self.manifest=meta
            self.key=SymmetricKey(data:secret)
            self.scope=scope
            self.downloadOnly=true
        }

        func localCopy(_ localKey:SymmetricKey) throws -> Package {
            guard downloadOnly,localKey.bitCount==256 else { throw FinanceError.denied }
            _=try read()
            let meta=Metadata(fileKey:key.withUnsafeBytes { Data($0) },manifest:manifest,downloadOnly:true)
            var bytes=try JSONEncoder().encode(meta)
            defer { bytes.resetBytes(in:bytes.indices) }
            let sealed=try AES.GCM.seal(bytes,using:localKey,authenticating:scope.aad(manifest.blobId))
            guard let data=sealed.combined else { throw FinanceError.corrupt }
            return Package(blobId:manifest.blobId,sealedMetadata:data,parts:try manifest.parts.indices.map(verifiedPart))
        }
        var transferScope: Scope { scope }
        var transferID: String { manifest.blobId }
        var transferCount: Int { manifest.parts.count }
        func verifiedPart(_ index: Int) throws -> Part {
            guard let part=verified[index] else { throw FinanceError.stale }
            return part
        }
        #endif
        var missing: [Int] { manifest.parts.indices.filter { verified[$0] == nil } }

        private func open(_ part: Part, at index: Int) throws -> Data {
            let entry = manifest.parts[index], e = part.envelope
            guard e.alg == "A256GCM", e.keyVersion == scope.version, e.nonce.utf8.count == 16,
                  e.ciphertext.utf8.count <= 1 << 20,
                  let nonce = Data(base64Encoded: e.nonce), nonce.count == 12, nonce.base64EncodedString() == e.nonce,
                  let bytes = Data(base64Encoded: e.ciphertext), bytes.base64EncodedString() == e.ciphertext,
                  String(bytes.count - 16) == entry.length else { throw FinanceError.corrupt }
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: nonce),
                                             ciphertext: bytes.dropLast(16), tag: bytes.suffix(16))
            let raw = try AES.GCM.open(box, using: key, authenticating: scope.aad(manifest.blobId, index: entry.index))
            guard digest(raw) == entry.sha256 else { throw FinanceError.corrupt }
            return raw
        }

        // A failed download never displaces a verified part. Retry the
        // original ciphertext at the same index, in any arrival order.
        mutating func receive(_ part: Part) throws {
            guard let index = Int(part.index), String(index) == part.index, manifest.parts.indices.contains(index)
            else { throw FinanceError.invalid }
            if let previous = verified[index] {
                guard previous == part else { throw FinanceError.corrupt }
                return
            }
            _ = try open(part, at: index)
            guard nonces.insert(part.envelope.nonce).inserted else { throw FinanceError.corrupt }
            verified[index] = part
        }

        func read() throws -> Data {
            guard verified.count == manifest.parts.count else { throw FinanceError.stale }
            var result = Data()
            for i in manifest.parts.indices {
                guard let part = verified[i] else { throw FinanceError.stale }
                result.append(try open(part, at: i))
            }
            guard String(result.count) == manifest.length, digest(result) == manifest.sha256 else {
                throw FinanceError.corrupt
            }
            return result
        }
    }
}

#if canImport(PDFKit) && canImport(Vision)
import PDFKit
import Vision
import CoreML
import ImageIO
import UniformTypeIdentifiers

extension FinanceService {
    // No OCR cache, model request or journal event. Keep extracted text scoped
    // to the original library and check the live session after each page.
    func previewOriginalText(_ id: String) throws -> String {
        let bytes = try readOriginal(id)
        let current = session
        let result = try OriginalText.extract(bytes) {
            try Task.checkCancellation()
            try current.authorized {}
        }
        try current.authorized {}
        return result
    }
}

private enum OriginalText {
    static func extract(_ bytes: Data, authorize: () throws -> Void) throws -> String {
        guard (1...(16 << 20)).contains(bytes.count) else { throw FinanceError.invalid }
        try authorize()
        var result = ""
        if bytes.starts(with:[80,75,3,4]) {
            result = try ReceiptPair.table(bytes)
        } else if bytes.starts(with: "%PDF-".utf8) {
            guard let document = PDFDocument(data: bytes), !document.isEncrypted,
                  document.allowsCopying, (1...8).contains(document.pageCount) else { throw FinanceError.denied }
            for i in 0..<document.pageCount {
                try authorize()
                let text = try autoreleasepool {
                    guard let page = document.page(at: i) else { throw FinanceError.corrupt }
                    let box = page.bounds(for: .mediaBox)
                    guard [box.minX, box.minY, box.maxX, box.maxY].allSatisfy({ $0.isFinite }),
                          (1...4096).contains(box.width), (1...4096).contains(box.height)
                    else { throw FinanceError.invalid }
                    let content = page.string?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    if !content.isEmpty { return content }
                    return try recognize(render(page, box: box))
                }
                if !text.isEmpty {
                    result += "第 " + String(i + 1) + " 页\n" + text + "\n"
                    guard result.utf8.count <= 65536 else { throw FinanceError.invalid }
                }
            }
        } else {
            if bytes.count <= 65536, let text = String(data: bytes, encoding: .utf8),
               !text.utf8.contains(0), !ReceiptFields(text).fields.isEmpty {
                result = text
            } else if bytes.count <= 65536, let table = try? ReceiptPair.table(bytes) {
                result = table
            } else { result = try recognize(image(bytes)) }
        }
        guard !result.isEmpty, result.utf8.count <= 65536 else { throw FinanceError.invalid }
        return result
    }

    private static func render(_ page: PDFPage, box: CGRect) throws -> CGImage {
        guard let source = page.pageRef else { throw FinanceError.corrupt }
        let rotated = page.rotation % 180 != 0
        let scale = min(3, 2048 / max(box.width, box.height))
        let width = Int(ceil((rotated ? box.height : box.width) * scale))
        let height = Int(ceil((rotated ? box.width : box.height) * scale))
        let target = CGRect(x: 0, y: 0, width: width, height: height)
        guard let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8,
                                      bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)
        else { throw FinanceError.corrupt }
        context.setFillColor(gray: 1, alpha: 1)
        context.fill(target)
        context.concatenate(source.getDrawingTransform(.mediaBox, rect: target, rotate: 0, preserveAspectRatio: true))
        context.drawPDFPage(source)
        guard let output = context.makeImage() else { throw FinanceError.corrupt }
        return output
    }

    private static func image(_ bytes: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(bytes as CFData, nil),
              CGImageSourceGetCount(source) == 1, let type = CGImageSourceGetType(source),
              [UTType.jpeg.identifier, UTType.png.identifier, UTType.heic.identifier].contains(type as String),
              let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = meta[kCGImagePropertyPixelWidth] as? Int,
              let height = meta[kCGImagePropertyPixelHeight] as? Int,
              (1...8192).contains(width), (1...8192).contains(height), width * height <= 16_000_000
        else { throw FinanceError.invalid }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                        kCGImageSourceCreateThumbnailWithTransform: true,
                                        kCGImageSourceThumbnailMaxPixelSize: 2048]
        guard let output = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
              output.width <= 2048, output.height <= 2048 else { throw FinanceError.corrupt }
        return output
    }

    private static func recognize(_ image: CGImage) throws -> String {
        do { return try recognize(image, level: .accurate) }
        catch {
            try Task.checkCancellation()
            return try recognize(image, level: .fast)
        }
    }

    private static func recognize(_ image: CGImage, level: VNRequestTextRecognitionLevel) throws -> String {
        let request = VNRecognizeTextRequest()
        request.revision = VNRecognizeTextRequestRevision3
        request.recognitionLevel = level
        // Use the CPU on headless Macs and avoid depending on GPU availability.
        for (stage, devices) in try request.supportedComputeStageDevices {
            for device in devices {
                if case .cpu = device {
                    request.setComputeDevice(device, for: stage)
                    break
                }
            }
        }
        let available = try request.supportedRecognitionLanguages()
        request.recognitionLanguages = ["zh-Hans", "en-US"].filter { available.contains($0) }
        guard !request.recognitionLanguages.isEmpty else { throw FinanceError.unsupported }
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        return (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }.joined(separator: "\n")
    }
}
#endif

// Display-only candidates. Never infer an account, combine lines, or convert
// recognized values into a mutation or a tool request.
struct ReceiptFields: Sendable {
    struct Field: Decodable, Sendable, Equatable {
        let line: Int
        let label, value: String
    }

    let fields: [Field]
    let truncated: Bool

    init(_ text: String) {
        let spaces = CharacterSet(charactersIn: " \t")
        var accepted = [Field]()
        // Split bytes so that a CRLF grapheme counts as one LF boundary.
        for (index, raw) in text.utf8.split(separator: 10, omittingEmptySubsequences: false).enumerated() {
            let line = String(decoding: raw.last == 13 ? raw.dropLast() : raw, as: UTF8.self)
            let parts = line.split(omittingEmptySubsequences: false) { $0 == ":" || $0 == "：" }
            guard parts.count == 2 else { continue }
            let label = parts[0].trimmingCharacters(in: spaces)
            let value = parts[1].trimmingCharacters(in: spaces)
            switch label {
            case "日期": guard value.utf8.count == 10, validDate(value) else { continue }
            case "方向": guard value == "支出" || value == "收入" else { continue }
            case "金额":
                let amount = value.split(separator: ".", omittingEmptySubsequences: false)
                guard amount.count == 2, (1...12).contains(amount[0].utf8.count),
                      amount[0].utf8.count == 1 || amount[0].first != "0",
                      amount[1].utf8.count == 2, value != "0.00",
                      amount.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else { continue }
            default: continue
            }
            accepted.append(Field(line: index + 1, label: label, value: value))
            if accepted.count == 21 { break }
        }
        fields = Array(accepted.prefix(20))
        truncated = accepted.count > 20
    }
}

extension ReceiptFields {
    static func matching(_ text: String, in journal: Journal) -> [Posting] {
        let parsed = ReceiptFields(text)
        guard journal.ledger.currency == .CNY, !parsed.truncated, parsed.fields.count == 3,
              !text.unicodeScalars.contains(where: {
                  $0.properties.generalCategory == .format ||
                  ($0.properties.generalCategory == .control && ![9,10,13].contains($0.value))
              }) else { return [] }
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        // PDF recognition emits a page marker before each page. Never combine fields across a boundary.
        var page=0, pages=Set<Int>()
        for line in lines {
            if line.hasPrefix("第 "),line.hasSuffix(" 页") { page+=1 }
            if ["日期","金额","方向"].contains(where:{ line.hasPrefix($0) }) { pages.insert(page) }
        }
        guard pages.count==1 else { return [] }
        func unique(_ label: String) -> String? {
            guard lines.filter({ $0.hasPrefix(label) }).count == 1 else { return nil }
            return parsed.fields.first { $0.label == label }?.value
        }
        guard let day = unique("日期"), let direction = unique("方向"), let raw = unique("金额"),
              let value = try? Currency.CNY.parse(raw) else { return [] }
        let expense = direction == "支出"
        let accounts = journal.ledger.accounts
        return journal.ledger.transactions.filter { row in
            guard row.entries.count == 2, row.business_date == day, row.original_tx_id == nil,
                  row.entries.contains(where: { accounts[$0.account] == .asset || accounts[$0.account] == .liability })
            else { return false }
            return row.entries.contains { accounts[$0.account] == (expense ? .expense : .income) &&
                $0.amount == (expense ? value : -value) }
        }.sorted { $0.id < $1.id }
    }
}

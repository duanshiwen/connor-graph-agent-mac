import Foundation
import zlib

// This restricted OOXML reader never writes an archive, XML or cell to disk.
// Unsupported ZIP features, including encryption and ZIP64, fail closed.
enum WorkbookZIP {
    static func parts(_ archive: Data) throws -> [String: Data] {
        guard (22...(16 << 20)).contains(archive.count) else { throw FinanceError.invalid }
        let bytes = [UInt8](archive)
        func word(_ i: Int) -> Int { Int(bytes[i]) | Int(bytes[i + 1]) << 8 }
        func long(_ i: Int) -> Int { word(i) | word(i + 2) << 16 }
        let end = bytes.count - 22
        guard long(end) == 0x06054b50, long(end + 4) == 0, word(end + 20) == 0,
              word(end + 8) == word(end + 10), (1...512).contains(word(end + 10)),
              long(end + 16) + long(end + 12) == end else { throw FinanceError.invalid }
        let start = long(end + 16)
        var cursor = start, total = 0, result = [String: Data](), names = Set<String>()
        var spans = [Range<Int>]()
        for _ in 0..<word(end + 10) {
            guard cursor + 46 <= end, long(cursor) == 0x02014b50 else { throw FinanceError.invalid }
            let flags = word(cursor + 8), method = word(cursor + 10), crc = long(cursor + 16)
            let packed = long(cursor + 20), size = long(cursor + 24), length = word(cursor + 28)
            let local = long(cursor + 42), nameStart = cursor + 46
            total += size
            guard flags & ~0x0806 == 0, method == 8 || method == 0, word(cursor + 34) == 0,
                  (long(cursor + 38) >> 16) & 0xf000 != 0xa000,
                  size <= 8 << 20, total <= 64 << 20, (1...256).contains(length),
                  nameStart + length <= end, local + 30 + length <= start,
                  long(local) == 0x04034b50, word(local + 6) == flags, word(local + 8) == method,
                  long(local + 14) == crc, long(local + 18) == packed, long(local + 22) == size,
                  word(local + 26) == length else { throw FinanceError.invalid }
            let nameBytes = bytes[nameStart..<(nameStart + length)]
            guard bytes[(local + 30)..<(local + 30 + length)].elementsEqual(nameBytes),
                  let name = String(bytes: nameBytes, encoding: .utf8),
                  names.insert(name.lowercased()).inserted,
                  name.utf8.allSatisfy({ (48...57).contains($0) || (65...90).contains($0) ||
                      (97...122).contains($0) || [45,46,47,91,93,95].contains($0) }),
                  name.components(separatedBy: "/").allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }),
                  name.hasSuffix(".xml") || name.hasSuffix(".rels"),
                  !["macro", "vba", "externallink", "activex", "embedding"].contains(where: { name.lowercased().contains($0) })
            else { throw FinanceError.unsupported }
            let payload = local + 30 + length + word(local + 28)
            let span = local..<(payload + packed)
            guard span.upperBound <= start, !spans.contains(where: { $0.overlaps(span) }) else { throw FinanceError.invalid }
            spans.append(span)
            let input = Data(bytes[payload..<span.upperBound])
            let raw = method == 0 ? input : try decompress(input, size: size)
            let actual = raw.withUnsafeBytes { crc32(0, $0.bindMemory(to: UInt8.self).baseAddress, uInt(raw.count)) }
            guard raw.count == size, actual == crc else { throw FinanceError.corrupt }
            result[name] = raw
            cursor = nameStart + length + word(cursor + 30) + word(cursor + 32)
        }
        guard cursor == end else { throw FinanceError.invalid }
        return result
    }

    private static func decompress(_ input: Data, size: Int) throws -> Data {
        var stream = z_stream()
        guard inflateInit2_(&stream, -MAX_WBITS, ZLIB_VERSION, Int32(MemoryLayout<z_stream>.size)) == Z_OK
        else { throw FinanceError.unsupported }
        defer { inflateEnd(&stream) }
        var output = Data(count: size + 1)
        try input.withUnsafeBytes { source in
            try output.withUnsafeMutableBytes { destination in
                stream.next_in = UnsafeMutablePointer(mutating: source.bindMemory(to: UInt8.self).baseAddress)
                stream.avail_in = uInt(source.count)
                stream.next_out = destination.bindMemory(to: UInt8.self).baseAddress
                stream.avail_out = uInt(destination.count)
                guard inflate(&stream, Z_FINISH) == Z_STREAM_END,
                      stream.total_in == source.count, stream.total_out == size else { throw FinanceError.corrupt }
            }
        }
        output.removeLast()
        return output
    }
}

import Foundation

// Restrict known finance containers before ordinary extraction and again on the staged copy.
enum FinanceAttachmentBoundary {
    private static let extensions:Set<String> = ["cnfb","cnfc","cnfd","cnfe","cnfk","cnfm","cnft","cnfo","cnfp","cnfr","cnfz"]
    static func reservedName(_ url:URL) -> Bool {
        let path=url.pathComponents.map { $0.lowercased() }
        if path.contains("connorfinance") || path.contains("connorfinanceretirements") || path.contains("finance-local-lab") || path.contains("local-books-v1") { return true }
        var name=url.lastPathComponent.lowercased().trimmingCharacters(in:CharacterSet(charactersIn:" ."))
        if name.hasSuffix(".partial") { name.removeLast(8) }
        return extensions.contains((name as NSString).pathExtension)
    }

    private static func allowsFile(_ url:URL) throws -> Bool {
        if reservedName(url) { return false }
        let values=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey])
        guard values.isRegularFile==true, values.isSymbolicLink != true else { return false }
        let file=try FileHandle(forReadingFrom:url)
        defer { try? file.close() }
        var bytes=try file.read(upToCount:512) ?? Data()
        if bytes.starts(with:[0xef,0xbb,0xbf]) { bytes.removeFirst(3) }
        if bytes.count<8 { return true }
        // The local plaintext manifest is a JSON array, not a binary archive.
        let first=bytes.drop(while:{ [9,10,13,32].contains($0) })
        if first.first==91 {
            let field=first.dropFirst().drop(while:{ [9,10,13,32].contains($0) })
            if field.first==34,let end=field.dropFirst().firstIndex(of:34),
               let tag=try? JSONDecoder().decode(String.self,from:Data(field[...end])),
               ["CNFM0001","CNFT0001"].contains(tag.uppercased()) { return false }
        }
        let prefix=String(decoding:bytes.prefix(4),as:UTF8.self).lowercased()
        return !(extensions.contains(prefix) && bytes.prefix(8).suffix(4).allSatisfy { (48...57).contains($0) })
    }

    static func allows(_ url:URL) -> Bool {
        guard url.isFileURL,!reservedName(url) else { return false }
        do {
            let flags=try url.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard flags.isSymbolicLink != true else { return false }
            if flags.isDirectory != true { return try allowsFile(url) }
            var pending=[url]
            while let folder=pending.popLast() {
                let items=try FileManager.default.contentsOfDirectory(at:folder,includingPropertiesForKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                for child in items {
                    let values=try child.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
                    if values.isSymbolicLink==true || reservedName(child) { return false }
                    if values.isDirectory==true { pending.append(child) }
                    else if try !allowsFile(child) { return false }
                }
            }
            return true
        } catch { return false }
    }
}

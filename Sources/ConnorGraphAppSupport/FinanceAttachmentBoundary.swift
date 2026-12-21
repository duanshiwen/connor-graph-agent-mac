import Foundation

// Restrict known finance containers before ordinary extraction and again on the staged copy.
enum FinanceAttachmentBoundary {
    private static let extensions:Set<String> = ["cnfb","cnfc","cnfd","cnfe","cnfk","cnfo","cnfp","cnfr","cnfz"]
    static func reservedName(_ url:URL) -> Bool {
        let path=url.pathComponents.map { $0.lowercased() }
        if path.contains("finance-local-lab") || path.contains("local-books-v1") { return true }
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
        let bytes=try file.read(upToCount:8) ?? Data()
        if bytes.count != 8 { return true }
        let prefix=String(decoding:bytes.prefix(4),as:UTF8.self).lowercased()
        return !(extensions.contains(prefix) && bytes.suffix(4).allSatisfy { (48...57).contains($0) })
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

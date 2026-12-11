import Foundation
import ConnorGraphAgent

/// Retains user-selected directory access across launches of the sandboxed app.
/// This grants OS access only; session workspace policy still governs tool access.
@MainActor
public final class WorkspaceDirectoryAccessStore {
    public static var isAppStoreBuild: Bool {
        AppDistributionPolicy.isAppStoreBuild
    }

    private let defaults: UserDefaults
    private let key = "WorkspaceDirectoryAccess.SecurityScopedBookmarks"
    private let codec: any NoteImportBookmarkCoding
    private var activeURLs: [String: URL] = [:]

    public init(defaults: UserDefaults = .standard, codec: any NoteImportBookmarkCoding = SystemNoteImportBookmarkCodec()) {
        self.defaults = defaults
        self.codec = codec
        for (_, data) in bookmarks {
            guard let resolved = try? codec.resolveBookmark(data),
                  resolved.url.startAccessingSecurityScopedResource() else { continue }
            let path = resolved.url.standardizedFileURL.path
            if activeURLs[path] != nil {
                resolved.url.stopAccessingSecurityScopedResource()
                continue
            }
            activeURLs[path] = resolved.url
            if resolved.isStale, let refreshed = try? codec.createBookmark(for: resolved.url) {
                var saved = bookmarks
                saved[path] = refreshed
                defaults.set(saved, forKey: key)
            }
        }
    }

    public func hasAccess(to url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        return activeURLs.keys.contains { path == $0 || path.hasPrefix($0.hasSuffix("/") ? $0 : $0 + "/") }
    }

    /// Call with the URL returned by NSOpenPanel while its implicit scope is live.
    public func authorize(_ url: URL) throws {
        if hasAccess(to: url) { return }
        // NSOpenPanel supplies implicit access. Resolve our new bookmark to obtain
        // the explicit scoped URL whose start/stop lifetime we own.
        let data = try codec.createBookmark(for: url)
        let resolved = try codec.resolveBookmark(data)
        guard !resolved.isStale else { throw NoteImportSourceAccessError.staleBookmark }
        guard resolved.url.startAccessingSecurityScopedResource() else {
            throw NoteImportSourceAccessError.accessDenied
        }
        let path = resolved.url.standardizedFileURL.path
        var saved = bookmarks
        saved[path] = data
        defaults.set(saved, forKey: key)
        activeURLs[path] = resolved.url
    }

    private var bookmarks: [String: Data] {
        defaults.dictionary(forKey: key) as? [String: Data] ?? [:]
    }

    deinit {
        for url in activeURLs.values { url.stopAccessingSecurityScopedResource() }
    }
}

import Foundation

/// Persists and resolves macOS security-scoped bookmarks in UserDefaults so Paper Trail
/// retains access to user-chosen library folders (including NAS/SMB shares) and watch folders
/// across launches, moves, and renames.
enum SecurityScopedBookmarkStore {
    private static let lastLibraryBookmarkKey = "PaperTrail.LastLibraryBookmark"
    private static let libraryBookmarksByPathKey = "PaperTrail.LibraryBookmarksByPath"
    private static let watchBookmarksByLibraryKey = "PaperTrail.WatchBookmarksByLibrary"

    static func saveLibraryBookmark(for url: URL) {
        let standardized = url.standardizedFileURL
        guard let data = createBookmark(for: standardized) else { return }

        UserDefaults.standard.set(data, forKey: lastLibraryBookmarkKey)

        var map = bookmarkMap(forKey: libraryBookmarksByPathKey)
        map[standardized.path] = data
        UserDefaults.standard.set(map, forKey: libraryBookmarksByPathKey)
    }

    static func resolveLastLibrary() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: lastLibraryBookmarkKey),
              let resolved = resolveBookmark(data) else {
            return nil
        }
        if let refreshed = resolved.refreshedData {
            UserDefaults.standard.set(refreshed, forKey: lastLibraryBookmarkKey)
            var map = bookmarkMap(forKey: libraryBookmarksByPathKey)
            map[resolved.url.standardizedFileURL.path] = refreshed
            UserDefaults.standard.set(map, forKey: libraryBookmarksByPathKey)
        }
        return resolved.url
    }

    static func resolveSavedLibraryBookmark(for folderURL: URL) -> URL? {
        let key = folderURL.standardizedFileURL.path
        var map = bookmarkMap(forKey: libraryBookmarksByPathKey)
        guard let data = map[key], let resolved = resolveBookmark(data) else {
            return nil
        }
        if let refreshed = resolved.refreshedData {
            map[key] = refreshed
            UserDefaults.standard.set(map, forKey: libraryBookmarksByPathKey)
        }
        return resolved.url
    }

    static func saveWatchBookmark(for watchURL: URL?, libraryRootURL: URL) {
        let libKey = libraryRootURL.standardizedFileURL.path
        var map = bookmarkMap(forKey: watchBookmarksByLibraryKey)
        if let watchURL {
            if let data = createBookmark(for: watchURL.standardizedFileURL) {
                map[libKey] = data
            }
        } else {
            map.removeValue(forKey: libKey)
        }
        UserDefaults.standard.set(map, forKey: watchBookmarksByLibraryKey)
    }

    static func resolveWatchBookmark(for libraryRootURL: URL) -> URL? {
        let libKey = libraryRootURL.standardizedFileURL.path
        var map = bookmarkMap(forKey: watchBookmarksByLibraryKey)
        guard let data = map[libKey], let resolved = resolveBookmark(data) else {
            return nil
        }
        if let refreshed = resolved.refreshedData {
            map[libKey] = refreshed
            UserDefaults.standard.set(map, forKey: watchBookmarksByLibraryKey)
        }
        return resolved.url
    }

    // MARK: - Core Bookmark Helpers

    private static func createBookmark(for url: URL) -> Data? {
        if let scoped = try? url.bookmarkData(
            options: [.withSecurityScope],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        ) {
            return scoped
        }
        return try? url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
    }

    private static func resolveBookmark(_ data: Data) -> (url: URL, refreshedData: Data?)? {
        var isStale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: [.withSecurityScope],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            let refreshed = isStale ? createBookmark(for: url) : nil
            return (url, refreshed)
        }

        var nonScopedStale = false
        if let url = try? URL(
            resolvingBookmarkData: data,
            options: [],
            relativeTo: nil,
            bookmarkDataIsStale: &nonScopedStale
        ) {
            let refreshed = nonScopedStale ? createBookmark(for: url) : nil
            return (url, refreshed)
        }

        return nil
    }

    private static func bookmarkMap(forKey key: String) -> [String: Data] {
        UserDefaults.standard.dictionary(forKey: key) as? [String: Data] ?? [:]
    }
}

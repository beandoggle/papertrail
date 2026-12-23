import Foundation

/// Scans parent and child directories of a candidate library folder for existing Paper Trail databases.
public enum ConflictDetector {
    private static let ignoredDirectoryNames: Set<String> = [
        ".Trash", ".Spotlight-V100", ".fseventsd", ".TemporaryItems",
        "@eaDir", "#recycle", ".git", "node_modules"
    ]

    /// Finds any `.ptdb` database files in strict ancestor or descendant directories.
    public static func detectConflicts(for folderURL: URL) async -> [DatabaseConflict] {
        let standardizedTarget = folderURL.standardizedFileURL.resolvingSymlinksInPath()
        var conflicts: [DatabaseConflict] = []
        let fm = FileManager.default

        // 1. Walk upward through strict parent directories.
        let volumeRoot = volumeRootURL(for: standardizedTarget)
        var currentParent = standardizedTarget.deletingLastPathComponent()
        while currentParent.path != "/" && currentParent.path.count >= volumeRoot.path.count {
            if let dbURL = findDatabaseFile(in: currentParent, fileManager: fm) {
                conflicts.append(
                    DatabaseConflict(
                        relationship: .parentDirectory,
                        libraryFolderURL: currentParent,
                        databaseURL: dbURL
                    )
                )
            }
            let nextParent = currentParent.deletingLastPathComponent()
            if nextParent.path == currentParent.path { break }
            currentParent = nextParent
        }

        // Check volume root itself if not already checked and target wasn't volume root.
        if standardizedTarget.path != "/",
           currentParent.path == "/",
           let dbURL = findDatabaseFile(in: URL(fileURLWithPath: "/"), fileManager: fm) {
            conflicts.append(
                DatabaseConflict(
                    relationship: .parentDirectory,
                    libraryFolderURL: URL(fileURLWithPath: "/"),
                    databaseURL: dbURL
                )
            )
        }

        // 2. Walk downward through strict subdirectories.
        let keys: [URLResourceKey] = [.isDirectoryKey, .isPackageKey, .isHiddenKey]
        if let enumerator = fm.enumerator(
            at: standardizedTarget,
            includingPropertiesForKeys: keys,
            options: [.skipsPackageDescendants]
        ) {
            while let itemURL = enumerator.nextObject() as? URL {
                if Task.isCancelled { break }
                let name = itemURL.lastPathComponent
                if ignoredDirectoryNames.contains(name) || name.hasPrefix(".") {
                    enumerator.skipDescendants()
                    continue
                }

                let values = try? itemURL.resourceValues(forKeys: Set(keys))
                if values?.isDirectory == true {
                    if let dbURL = findDatabaseFile(in: itemURL, fileManager: fm) {
                        conflicts.append(
                            DatabaseConflict(
                                relationship: .childDirectory,
                                libraryFolderURL: itemURL,
                                databaseURL: dbURL
                            )
                        )
                        // No need to descend further under a discovered library root.
                        enumerator.skipDescendants()
                    }
                }
            }
        }

        return conflicts
    }

    private static func findDatabaseFile(in directoryURL: URL, fileManager: FileManager) -> URL? {
        let primary = directoryURL.appendingPathComponent(PaperTrailConstants.databaseFilename)
        if fileManager.fileExists(atPath: primary.path) {
            return primary
        }
        guard let contents = try? fileManager.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }
        return contents.first { $0.pathExtension.lowercased() == PaperTrailConstants.databaseExtension }
    }

    private static func volumeRootURL(for url: URL) -> URL {
        let values = try? url.resourceValues(forKeys: [.volumeURLKey])
        return values?.volume ?? URL(fileURLWithPath: "/")
    }
}

import CryptoKit
import Foundation

/// Handles SHA-256 hashing, collision-safe destination paths, and empty-folder cleanup.
public enum FileOrganizer {
    /// Streams a file in chunks to compute its lowercase hex SHA-256 digest.
    public static func sha256(for url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        var hasher = SHA256()
        while autoreleasepool(invoking: {
            let chunk = handle.readData(ofLength: 1_048_576)
            if chunk.isEmpty { return false }
            hasher.update(data: chunk)
            return true
        }) {}

        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Computes a collision-free destination URL under `<libraryRoot>/<Type>/<Author>/<YYYY-MM-DD>[ <Title>].pdf`.
    public static func uniqueDestinationURL(
        for metadata: DocumentMetadata,
        in libraryRootURL: URL,
        excludingCurrentURL: URL? = nil
    ) throws -> URL {
        let fm = FileManager.default
        let dirURL = libraryRootURL.appendingPathComponent(metadata.relativeDirectoryPath, isDirectory: true)
        try fm.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let baseFilename = metadata.suggestedFilename
        let stem = (baseFilename as NSString).deletingPathExtension
        let ext = (baseFilename as NSString).pathExtension

        let normalizedExcluded = excludingCurrentURL?.standardizedFileURL

        var candidate = dirURL.appendingPathComponent(baseFilename)
        var counter = 2
        while fm.fileExists(atPath: candidate.path) {
            if let normalizedExcluded, candidate.standardizedFileURL == normalizedExcluded {
                return candidate
            }
            candidate = dirURL.appendingPathComponent("\(stem) (\(counter)).\(ext)")
            counter += 1
        }
        return candidate
    }

    /// Computes a path relative to `libraryRootURL` using forward slashes.
    public static func relativePath(of fileURL: URL, under libraryRootURL: URL) -> String {
        let rootPath = libraryRootURL.standardizedFileURL.resolvingSymlinksInPath().path
        let filePath = fileURL.standardizedFileURL.resolvingSymlinksInPath().path
        if filePath.hasPrefix(rootPath + "/") {
            return String(filePath.dropFirst(rootPath.count + 1))
        }
        return fileURL.lastPathComponent
    }

    /// Removes empty `<Author>` / `<DocumentType>` folders left behind after moving a document.
    public static func pruneEmptyParentDirectories(startingAt directoryURL: URL, stoppingAt rootURL: URL) {
        let fm = FileManager.default
        let standardizedRoot = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        var current = directoryURL.standardizedFileURL.resolvingSymlinksInPath()

        while current.path != standardizedRoot.path && current.path.hasPrefix(standardizedRoot.path + "/") {
            guard let contents = try? fm.contentsOfDirectory(atPath: current.path) else { break }
            let visible = contents.filter { $0 != ".DS_Store" }
            if visible.isEmpty {
                for item in contents {
                    try? fm.removeItem(at: current.appendingPathComponent(item))
                }
                try? fm.removeItem(at: current)
                current = current.deletingLastPathComponent()
            } else {
                break
            }
        }
    }

    public static func isSupportedImportFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "pdf" || PaperTrailConstants.supportedImageExtensions.contains(ext)
    }

    /// Returns true if the volume hosting `url` supports moving files to the system Trash.
    public static func supportsTrash(for url: URL) -> Bool {
        (try? FileManager.default.url(
            for: .trashDirectory,
            in: .userDomainMask,
            appropriateFor: url,
            create: false
        )) != nil
    }
}

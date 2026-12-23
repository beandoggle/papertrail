import Foundation

/// Constants shared across Paper Trail's filesystem, XMP, and database layers.
public enum PaperTrailConstants {
    public static let databaseFilename = "Paper Trail Database.ptdb"
    public static let databaseExtension = "ptdb"
    public static let creatorTool = "Paper Trail 1.0"
    public static let supportedImageExtensions: Set<String> = [
        "png", "jpg", "jpeg", "tiff", "tif", "heic", "heif", "webp", "bmp", "gif"
    ]
    public static let defaultDocumentTypes = ["Receipts", "Statements", "Documents"]
}

/// Proofread / review state persisted inside `xmp:Label` and the SQLite cache.
public enum ReviewStatus: String, Codable, Sendable, CaseIterable {
    case needsReview = "Needs Review"
    case reviewed = "Reviewed"
}

/// Authoritative document metadata persisted inside PDF XMP (Dublin Core + XMP Basic).
public struct DocumentMetadata: Codable, Hashable, Sendable {
    public var documentType: String
    public var authorOrSource: String
    public var title: String
    public var dateISO: String
    public var description: String
    public var reviewStatus: ReviewStatus
    public var metadataDateISO: String?
    public var creatorTool: String

    public init(
        documentType: String = "Documents",
        authorOrSource: String = "Unknown",
        title: String = "",
        dateISO: String = DocumentMetadata.todayISO(),
        description: String = "",
        reviewStatus: ReviewStatus = .needsReview,
        metadataDateISO: String? = nil,
        creatorTool: String = PaperTrailConstants.creatorTool
    ) {
        self.documentType = documentType
        self.authorOrSource = authorOrSource
        self.title = title
        self.dateISO = Self.normalizeDateISO(dateISO) ?? Self.todayISO()
        self.description = description
        self.reviewStatus = reviewStatus
        self.metadataDateISO = metadataDateISO
        self.creatorTool = creatorTool
    }

    /// Deterministic filename of the form `YYYY-MM-DD[ Title].pdf`.
    public var suggestedFilename: String {
        let safeDate = Self.normalizeDateISO(dateISO) ?? Self.todayISO()
        let cleanTitle = Self.sanitizePathComponent(title)
        if cleanTitle.isEmpty {
            return "\(safeDate).pdf"
        }
        return "\(safeDate) \(cleanTitle).pdf"
    }

    /// Relative folder directory `<DocumentType>/<AuthorOrSource>`.
    public var relativeDirectoryPath: String {
        let safeType = Self.sanitizePathComponent(documentType, fallback: "Documents")
        let safeAuthor = Self.sanitizePathComponent(authorOrSource, fallback: "Unknown")
        return "\(safeType)/\(safeAuthor)"
    }

    /// Relative file path `<DocumentType>/<AuthorOrSource>/<YYYY-MM-DD>[ <Title>].pdf`.
    public var suggestedRelativePath: String {
        "\(relativeDirectoryPath)/\(suggestedFilename)"
    }

    /// Sanitizes a single path component for macOS and SMB/NAS filesystems.
    public static func sanitizePathComponent(_ raw: String, fallback: String = "") -> String {
        let invalid = CharacterSet(charactersIn: "/:\\\0*?\"<>|")
        let cleaned = raw
            .components(separatedBy: invalid)
            .joined(separator: " ")
            .components(separatedBy: .newlines)
            .joined(separator: " ")
            .split(whereSeparator: { $0.isWhitespace })
            .joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ". "))

        return cleaned.isEmpty ? fallback : cleaned
    }

    /// Normalizes ISO dates (`YYYY-MM-DD` or `YYYY-MM-DDTHH:MM:SS...`) to `YYYY-MM-DD`.
    public static func normalizeDateISO(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 10 else { return nil }
        let prefix = String(trimmed.prefix(10))
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let parsed = formatter.date(from: prefix) else { return nil }
        return formatter.string(from: parsed)
    }

    public static func todayISO() -> String {
        isoString(from: Date())
    }

    public static func isoString(from date: Date) -> String {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    public static func timestampISO(from date: Date = Date()) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}

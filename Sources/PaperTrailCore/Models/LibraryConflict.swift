import Foundation

/// Describes an existing Paper Trail database discovered in a parent or child directory.
public struct DatabaseConflict: Identifiable, Hashable, Sendable {
    public enum Relationship: String, Sendable {
        case parentDirectory = "Parent Directory"
        case childDirectory = "Child Directory"
    }

    public var id: String { databaseURL.path }
    public var relationship: Relationship
    public var libraryFolderURL: URL
    public var databaseURL: URL

    public init(relationship: Relationship, libraryFolderURL: URL, databaseURL: URL) {
        self.relationship = relationship
        self.libraryFolderURL = libraryFolderURL
        self.databaseURL = databaseURL
    }
}

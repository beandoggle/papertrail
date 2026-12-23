import Foundation
@testable import PaperTrailCore
import XCTest

final class DatabaseAndConflictTests: XCTestCase {
    func testDatabaseCRUDOperationsAndFTS5Search() async throws {
        let rootURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: rootURL, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: rootURL) }

        let db = try LibraryDatabase(libraryRootURL: rootURL)
        XCTAssertTrue(FileManager.default.fileExists(atPath: rootURL.appendingPathComponent(PaperTrailConstants.databaseFilename).path))

        let record = DocumentRecord(
            relativePath: "Receipts/Costco/2026-12-23 Costco Sunnyvale.pdf",
            sha256: "abc123",
            fileSize: 1024,
            modifiedAt: 1000,
            importedAt: 1000,
            metadata: DocumentMetadata(
                documentType: "Receipts",
                authorOrSource: "Costco",
                title: "Costco Sunnyvale",
                dateISO: "2026-12-23",
                description: "Warehouse groceries and paper towels.",
                reviewStatus: .needsReview
            ),
            ocrText: "COSTCO WHOLESALE #423 SUNNYVALE KIRKLAND OLIVE OIL 24.99",
            ocrSource: .visionAuto
        )

        try await db.upsertDocument(record)

        let all = try await db.fetchAllDocuments()
        XCTAssertEqual(all.count, 1)

        let hits = try await db.searchDocuments(query: "kirkland")
        XCTAssertEqual(hits.count, 1)
        XCTAssertEqual(hits.first?.metadata.authorOrSource, "Costco")

        let shaHits = try await db.findBySHA256("abc123")
        XCTAssertEqual(shaHits.count, 1)
    }

    func testParentAndChildConflictDetection() async throws {
        let baseURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let parentLibrary = baseURL.appendingPathComponent("FilingCabinet")
        let childFolder = parentLibrary.appendingPathComponent("Receipts/Costco")
        let nestedLibrary = parentLibrary.appendingPathComponent("SubArchive")

        try FileManager.default.createDirectory(at: childFolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: nestedLibrary, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: baseURL) }

        // Create parent DB and nested child DB
        _ = try LibraryDatabase(libraryRootURL: parentLibrary)
        _ = try LibraryDatabase(libraryRootURL: nestedLibrary)

        // Opening childFolder should detect parentLibrary
        let parentConflicts = await ConflictDetector.detectConflicts(for: childFolder)
        XCTAssertEqual(parentConflicts.count, 1)
        XCTAssertEqual(parentConflicts.first?.relationship, .parentDirectory)
        XCTAssertEqual(parentConflicts.first?.libraryFolderURL.standardizedFileURL, parentLibrary.standardizedFileURL)

        // Opening parentLibrary should detect nestedLibrary in child directory, NOT parentLibrary itself
        let childConflicts = await ConflictDetector.detectConflicts(for: parentLibrary)
        XCTAssertEqual(childConflicts.count, 1)
        XCTAssertEqual(childConflicts.first?.relationship, .childDirectory)
        XCTAssertEqual(childConflicts.first?.libraryFolderURL.standardizedFileURL, nestedLibrary.standardizedFileURL)
    }
}

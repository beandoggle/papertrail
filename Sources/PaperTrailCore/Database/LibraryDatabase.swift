import Foundation
import SQLite3

public enum LibraryDatabaseError: Error, LocalizedError {
    case openFailed(String)
    case prepareFailed(String)
    case executionFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let msg): return "Failed to open Paper Trail database: \(msg)"
        case .prepareFailed(let msg): return "Failed to prepare SQLite statement: \(msg)"
        case .executionFailed(let msg): return "SQLite execution error: \(msg)"
        }
    }
}

private final class SQLiteHandle: @unchecked Sendable {
    let raw: OpaquePointer

    init(_ raw: OpaquePointer) {
        self.raw = raw
    }

    deinit {
        sqlite3_close(raw)
    }
}

/// Single-file SQLite + FTS5 cache stored at `<Library Root>/Paper Trail Database.ptdb`.
/// Uses `DELETE` journal mode so the database stays self-contained in one file and avoids
/// SMB/NFS WAL shared-memory locking issues on NAS mounts.
public actor LibraryDatabase {
    private let databaseURL: URL
    private let handle: SQLiteHandle
    private var db: OpaquePointer { handle.raw }

    public init(libraryRootURL: URL) throws {
        let url = libraryRootURL.appendingPathComponent(PaperTrailConstants.databaseFilename)
        self.databaseURL = url
        self.handle = SQLiteHandle(try Self.openAndMigrate(at: url))
    }

    public var fileURL: URL { databaseURL }

    private static func openAndMigrate(at databaseURL: URL) throws -> OpaquePointer {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        if sqlite3_open_v2(databaseURL.path, &handle, flags, nil) != SQLITE_OK {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "Unknown error"
            sqlite3_close(handle)
            throw LibraryDatabaseError.openFailed(message)
        }
        guard let opened = handle else {
            throw LibraryDatabaseError.openFailed("SQLite returned nil handle.")
        }

        try execute("PRAGMA busy_timeout = 5000;", on: opened)
        try execute("PRAGMA journal_mode = DELETE;", on: opened)
        try execute("PRAGMA synchronous = NORMAL;", on: opened)
        try execute("PRAGMA foreign_keys = ON;", on: opened)

        try execute("""
        CREATE TABLE IF NOT EXISTS documents (
            relative_path TEXT PRIMARY KEY,
            sha256 TEXT NOT NULL,
            source_sha256 TEXT NOT NULL DEFAULT '',
            file_size INTEGER NOT NULL,
            modified_at REAL NOT NULL,
            imported_at REAL NOT NULL,
            document_type TEXT NOT NULL,
            author_or_source TEXT NOT NULL,
            title TEXT NOT NULL,
            date_iso TEXT NOT NULL,
            description TEXT NOT NULL,
            review_status TEXT NOT NULL,
            metadata_date_iso TEXT,
            creator_tool TEXT NOT NULL,
            ocr_text TEXT NOT NULL,
            ocr_source TEXT NOT NULL,
            is_signed_container INTEGER NOT NULL DEFAULT 0,
            is_duplicate_flagged INTEGER NOT NULL DEFAULT 0,
            ai_confidence REAL,
            ai_reasoning TEXT
        );
        """, on: opened)

        try execute("CREATE INDEX IF NOT EXISTS idx_documents_sha256 ON documents(sha256);", on: opened)
        try execute("CREATE INDEX IF NOT EXISTS idx_documents_source_sha256 ON documents(source_sha256);", on: opened)
        try execute("CREATE INDEX IF NOT EXISTS idx_documents_type_author ON documents(document_type, author_or_source);", on: opened)

        try execute("""
        CREATE VIRTUAL TABLE IF NOT EXISTS documents_fts USING fts5(
            relative_path UNINDEXED,
            document_type,
            author_or_source,
            title,
            description,
            ocr_text
        );
        """, on: opened)

        try execute("""
        CREATE TABLE IF NOT EXISTS correction_exemplars (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            created_at REAL NOT NULL,
            ocr_snippet TEXT NOT NULL,
            embedding_data BLOB,
            document_type TEXT NOT NULL,
            author_or_source TEXT NOT NULL,
            title TEXT NOT NULL,
            date_iso TEXT NOT NULL,
            description TEXT NOT NULL
        );
        """, on: opened)

        try execute("""
        CREATE TABLE IF NOT EXISTS settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL
        );
        """, on: opened)

        return opened
    }

    // MARK: - Documents CRUD

    public func upsertDocument(_ record: DocumentRecord) throws {
        let sql = """
        INSERT INTO documents (
            relative_path, sha256, source_sha256, file_size, modified_at, imported_at,
            document_type, author_or_source, title, date_iso, description,
            review_status, metadata_date_iso, creator_tool, ocr_text, ocr_source,
            is_signed_container, is_duplicate_flagged, ai_confidence, ai_reasoning
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(relative_path) DO UPDATE SET
            sha256 = excluded.sha256,
            source_sha256 = excluded.source_sha256,
            file_size = excluded.file_size,
            modified_at = excluded.modified_at,
            imported_at = excluded.imported_at,
            document_type = excluded.document_type,
            author_or_source = excluded.author_or_source,
            title = excluded.title,
            date_iso = excluded.date_iso,
            description = excluded.description,
            review_status = excluded.review_status,
            metadata_date_iso = excluded.metadata_date_iso,
            creator_tool = excluded.creator_tool,
            ocr_text = excluded.ocr_text,
            ocr_source = excluded.ocr_source,
            is_signed_container = excluded.is_signed_container,
            is_duplicate_flagged = excluded.is_duplicate_flagged,
            ai_confidence = excluded.ai_confidence,
            ai_reasoning = excluded.ai_reasoning;
        """

        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }

        bindText(stmt, 1, record.relativePath)
        bindText(stmt, 2, record.sha256)
        bindText(stmt, 3, record.sourceSHA256)
        sqlite3_bind_int64(stmt, 4, record.fileSize)
        sqlite3_bind_double(stmt, 5, record.modifiedAt)
        sqlite3_bind_double(stmt, 6, record.importedAt)
        bindText(stmt, 7, record.metadata.documentType)
        bindText(stmt, 8, record.metadata.authorOrSource)
        bindText(stmt, 9, record.metadata.title)
        bindText(stmt, 10, record.metadata.dateISO)
        bindText(stmt, 11, record.metadata.description)
        bindText(stmt, 12, record.metadata.reviewStatus.rawValue)
        if let modDate = record.metadata.metadataDateISO {
            bindText(stmt, 13, modDate)
        } else {
            sqlite3_bind_null(stmt, 13)
        }
        bindText(stmt, 14, record.metadata.creatorTool)
        bindText(stmt, 15, record.ocrText)
        bindText(stmt, 16, record.ocrSource.rawValue)
        sqlite3_bind_int(stmt, 17, record.isSignedContainer ? 1 : 0)
        sqlite3_bind_int(stmt, 18, record.isDuplicateFlagged ? 1 : 0)
        if let conf = record.aiConfidence {
            sqlite3_bind_double(stmt, 19, conf)
        } else {
            sqlite3_bind_null(stmt, 19)
        }
        if let reason = record.aiReasoning {
            bindText(stmt, 20, reason)
        } else {
            sqlite3_bind_null(stmt, 20)
        }

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LibraryDatabaseError.executionFailed(lastErrorMessage())
        }

        try refreshFTS(for: record)
    }

    public func moveDocument(from oldRelativePath: String, to updatedRecord: DocumentRecord) throws {
        try deleteDocument(relativePath: oldRelativePath)
        try upsertDocument(updatedRecord)
    }

    public func deleteDocument(relativePath: String) throws {
        let delDoc = try prepare("DELETE FROM documents WHERE relative_path = ?;")
        defer { sqlite3_finalize(delDoc) }
        bindText(delDoc, 1, relativePath)
        guard sqlite3_step(delDoc) == SQLITE_DONE else {
            throw LibraryDatabaseError.executionFailed(lastErrorMessage())
        }

        let delFTS = try prepare("DELETE FROM documents_fts WHERE relative_path = ?;")
        defer { sqlite3_finalize(delFTS) }
        bindText(delFTS, 1, relativePath)
        guard sqlite3_step(delFTS) == SQLITE_DONE else {
            throw LibraryDatabaseError.executionFailed(lastErrorMessage())
        }
    }

    private func refreshFTS(for record: DocumentRecord) throws {
        let delStmt = try prepare("DELETE FROM documents_fts WHERE relative_path = ?;")
        defer { sqlite3_finalize(delStmt) }
        bindText(delStmt, 1, record.relativePath)
        guard sqlite3_step(delStmt) == SQLITE_DONE else {
            throw LibraryDatabaseError.executionFailed(lastErrorMessage())
        }

        let insStmt = try prepare("""
        INSERT INTO documents_fts (
            relative_path, document_type, author_or_source, title, description, ocr_text
        ) VALUES (?, ?, ?, ?, ?, ?);
        """)
        defer { sqlite3_finalize(insStmt) }
        bindText(insStmt, 1, record.relativePath)
        bindText(insStmt, 2, record.metadata.documentType)
        bindText(insStmt, 3, record.metadata.authorOrSource)
        bindText(insStmt, 4, record.metadata.title)
        bindText(insStmt, 5, record.metadata.description)
        bindText(insStmt, 6, record.ocrText)
        guard sqlite3_step(insStmt) == SQLITE_DONE else {
            throw LibraryDatabaseError.executionFailed(lastErrorMessage())
        }
    }

    public func fetchAllDocuments() throws -> [DocumentRecord] {
        let stmt = try prepare("""
        SELECT relative_path, sha256, source_sha256, file_size, modified_at, imported_at,
               document_type, author_or_source, title, date_iso, description,
               review_status, metadata_date_iso, creator_tool, ocr_text, ocr_source,
               is_signed_container, is_duplicate_flagged, ai_confidence, ai_reasoning
        FROM documents
        ORDER BY imported_at DESC, relative_path ASC;
        """)
        defer { sqlite3_finalize(stmt) }
        return readDocumentRows(stmt)
    }

    public func findBySHA256(_ sha256: String) throws -> [DocumentRecord] {
        let stmt = try prepare("""
        SELECT relative_path, sha256, source_sha256, file_size, modified_at, imported_at,
               document_type, author_or_source, title, date_iso, description,
               review_status, metadata_date_iso, creator_tool, ocr_text, ocr_source,
               is_signed_container, is_duplicate_flagged, ai_confidence, ai_reasoning
        FROM documents
        WHERE sha256 = ? OR source_sha256 = ?;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, sha256)
        bindText(stmt, 2, sha256)
        return readDocumentRows(stmt)
    }

    public func searchDocuments(query: String) throws -> [DocumentRecord] {
        let tokens = query
            .split(whereSeparator: { $0.isWhitespace })
            .map { token -> String in
                let sanitized = String(token).replacingOccurrences(of: "\"", with: "")
                return "\"\(sanitized)\"*"
            }
            .joined(separator: " ")

        guard !tokens.isEmpty else { return try fetchAllDocuments() }

        let stmt = try prepare("""
        SELECT d.relative_path, d.sha256, d.source_sha256, d.file_size, d.modified_at, d.imported_at,
               d.document_type, d.author_or_source, d.title, d.date_iso, d.description,
               d.review_status, d.metadata_date_iso, d.creator_tool, d.ocr_text, d.ocr_source,
               d.is_signed_container, d.is_duplicate_flagged, d.ai_confidence, d.ai_reasoning
        FROM documents d
        JOIN documents_fts f ON d.relative_path = f.relative_path
        WHERE documents_fts MATCH ?
        ORDER BY bm25(documents_fts), d.date_iso DESC;
        """)
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, tokens)
        return readDocumentRows(stmt)
    }

    // MARK: - Canonical Vocabulary & Correction Exemplars

    public func distinctDocumentTypes() throws -> [String] {
        try distinctColumnValues("document_type")
    }

    public func distinctAuthors() throws -> [String] {
        try distinctColumnValues("author_or_source")
    }

    private func distinctColumnValues(_ column: String) throws -> [String] {
        let stmt = try prepare("SELECT DISTINCT \(column) FROM documents ORDER BY \(column) COLLATE NOCASE ASC;")
        defer { sqlite3_finalize(stmt) }
        var results: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let value = columnText(stmt, 0), !value.isEmpty {
                results.append(value)
            }
        }
        return results
    }

    public func saveCorrectionExemplar(_ exemplar: CorrectionExemplar) throws {
        let stmt = try prepare("""
        INSERT INTO correction_exemplars (
            created_at, ocr_snippet, embedding_data,
            document_type, author_or_source, title, date_iso, description
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?);
        """)
        defer { sqlite3_finalize(stmt) }

        sqlite3_bind_double(stmt, 1, exemplar.createdAt)
        bindText(stmt, 2, exemplar.ocrSnippet)
        if let data = exemplar.embeddingData, !data.isEmpty {
            _ = data.withUnsafeBytes { ptr in
                sqlite3_bind_blob(stmt, 3, ptr.baseAddress, Int32(data.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
        } else {
            sqlite3_bind_null(stmt, 3)
        }
        bindText(stmt, 4, exemplar.documentType)
        bindText(stmt, 5, exemplar.authorOrSource)
        bindText(stmt, 6, exemplar.title)
        bindText(stmt, 7, exemplar.dateISO)
        bindText(stmt, 8, exemplar.description)

        guard sqlite3_step(stmt) == SQLITE_DONE else {
            throw LibraryDatabaseError.executionFailed(lastErrorMessage())
        }
    }

    public func fetchRecentExemplars(limit: Int = 200) throws -> [CorrectionExemplar] {
        let stmt = try prepare("""
        SELECT id, created_at, ocr_snippet, embedding_data,
               document_type, author_or_source, title, date_iso, description
        FROM correction_exemplars
        ORDER BY created_at DESC
        LIMIT ?;
        """)
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))

        var items: [CorrectionExemplar] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let id = sqlite3_column_int64(stmt, 0)
            let createdAt = sqlite3_column_double(stmt, 1)
            let snippet = columnText(stmt, 2) ?? ""
            var embData: Data?
            if let bytes = sqlite3_column_blob(stmt, 3) {
                let count = Int(sqlite3_column_bytes(stmt, 3))
                embData = Data(bytes: bytes, count: count)
            }
            items.append(
                CorrectionExemplar(
                    id: id,
                    createdAt: createdAt,
                    ocrSnippet: snippet,
                    embeddingData: embData,
                    documentType: columnText(stmt, 4) ?? "Documents",
                    authorOrSource: columnText(stmt, 5) ?? "Unknown",
                    title: columnText(stmt, 6) ?? "",
                    dateISO: columnText(stmt, 7) ?? DocumentMetadata.todayISO(),
                    description: columnText(stmt, 8) ?? ""
                )
            )
        }
        return items
    }

    // MARK: - Settings

    public func setSetting(_ value: String?, forKey key: String) throws {
        if let value {
            let stmt = try prepare("""
            INSERT INTO settings (key, value) VALUES (?, ?)
            ON CONFLICT(key) DO UPDATE SET value = excluded.value;
            """)
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw LibraryDatabaseError.executionFailed(lastErrorMessage())
            }
        } else {
            let stmt = try prepare("DELETE FROM settings WHERE key = ?;")
            defer { sqlite3_finalize(stmt) }
            bindText(stmt, 1, key)
            guard sqlite3_step(stmt) == SQLITE_DONE else {
                throw LibraryDatabaseError.executionFailed(lastErrorMessage())
            }
        }
    }

    public func setting(forKey key: String) throws -> String? {
        let stmt = try prepare("SELECT value FROM settings WHERE key = ?;")
        defer { sqlite3_finalize(stmt) }
        bindText(stmt, 1, key)
        if sqlite3_step(stmt) == SQLITE_ROW {
            return columnText(stmt, 0)
        }
        return nil
    }

    // MARK: - SQLite Helpers

    private static func execute(_ sql: String, on db: OpaquePointer) throws {
        var errorPtr: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errorPtr) != SQLITE_OK {
            let msg = errorPtr.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            sqlite3_free(errorPtr)
            throw LibraryDatabaseError.executionFailed(msg)
        }
    }

    private func prepare(_ sql: String) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, sql, -1, &stmt, nil) != SQLITE_OK {
            throw LibraryDatabaseError.prepareFailed(lastErrorMessage())
        }
        return stmt
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
    }

    private func columnText(_ stmt: OpaquePointer?, _ index: Int32) -> String? {
        guard let cStr = sqlite3_column_text(stmt, index) else { return nil }
        return String(cString: cStr)
    }

    private func readDocumentRows(_ stmt: OpaquePointer?) -> [DocumentRecord] {
        var records: [DocumentRecord] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let relativePath = columnText(stmt, 0) ?? ""
            let sha256 = columnText(stmt, 1) ?? ""
            let sourceSHA256 = columnText(stmt, 2) ?? sha256
            let fileSize = sqlite3_column_int64(stmt, 3)
            let modifiedAt = sqlite3_column_double(stmt, 4)
            let importedAt = sqlite3_column_double(stmt, 5)

            let meta = DocumentMetadata(
                documentType: columnText(stmt, 6) ?? "Documents",
                authorOrSource: columnText(stmt, 7) ?? "Unknown",
                title: columnText(stmt, 8) ?? "",
                dateISO: columnText(stmt, 9) ?? DocumentMetadata.todayISO(),
                description: columnText(stmt, 10) ?? "",
                reviewStatus: ReviewStatus(rawValue: columnText(stmt, 11) ?? "") ?? .needsReview,
                metadataDateISO: columnText(stmt, 12),
                creatorTool: columnText(stmt, 13) ?? PaperTrailConstants.creatorTool
            )

            let ocrText = columnText(stmt, 14) ?? ""
            let ocrSource = OCRSource(rawValue: columnText(stmt, 15) ?? "") ?? .nativePDF
            let isSigned = sqlite3_column_int(stmt, 16) != 0
            let isDup = sqlite3_column_int(stmt, 17) != 0
            let aiConf = sqlite3_column_type(stmt, 18) != SQLITE_NULL ? sqlite3_column_double(stmt, 18) : nil
            let aiReason = columnText(stmt, 19)

            records.append(
                DocumentRecord(
                    relativePath: relativePath,
                    sha256: sha256,
                    sourceSHA256: sourceSHA256,
                    fileSize: fileSize,
                    modifiedAt: modifiedAt,
                    importedAt: importedAt,
                    metadata: meta,
                    ocrText: ocrText,
                    ocrSource: ocrSource,
                    isSignedContainer: isSigned,
                    isDuplicateFlagged: isDup,
                    aiConfidence: aiConf,
                    aiReasoning: aiReason
                )
            )
        }
        return records
    }

    private func lastErrorMessage() -> String {
        String(cString: sqlite3_errmsg(db))
    }
}

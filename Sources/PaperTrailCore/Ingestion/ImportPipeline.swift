import Foundation
import PDFKit

public struct ImportFailure: Sendable, Hashable, Identifiable {
    public var id: String { sourceURL.path }
    public let sourceURL: URL
    public let reason: String

    public init(sourceURL: URL, reason: String) {
        self.sourceURL = sourceURL
        self.reason = reason
    }
}

public struct ImportBatchSummary: Sendable {
    public var importedRecords: [DocumentRecord] = []
    public var duplicates: [DocumentRecord] = []
    public var failures: [ImportFailure] = []

    public init(
        importedRecords: [DocumentRecord] = [],
        duplicates: [DocumentRecord] = [],
        failures: [ImportFailure] = []
    ) {
        self.importedRecords = importedRecords
        self.duplicates = duplicates
        self.failures = failures
    }
}

public enum LibraryDeletionError: Error, LocalizedError, Sendable {
    case trashUnsupported(filename: String)

    public var errorDescription: String? {
        switch self {
        case .trashUnsupported(let filename):
            return "The volume containing \"\(filename)\" does not support moving files to the system Trash."
        }
    }
}

/// Main Paper Trail library coordinator handling reconciliation, ingestion, OCR, AI classification,
/// metadata updates, and file organization.
public actor PaperTrailLibrary {
    nonisolated public let rootURL: URL
    nonisolated public let database: LibraryDatabase

    public init(rootURL: URL) throws {
        self.rootURL = rootURL.standardizedFileURL.resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: self.rootURL, withIntermediateDirectories: true)
        self.database = try LibraryDatabase(libraryRootURL: self.rootURL)
    }

    // MARK: - Filesystem Reconciliation

    /// Reconciles the SQLite cache against actual PDFs on disk (treating XMP + filesystem as authoritative).
    public func reconcileWithFilesystem() async throws -> [DocumentRecord] {
        let fm = FileManager.default
        let existingRecords = try await database.fetchAllDocuments()
        let existingByPath = Dictionary(uniqueKeysWithValues: existingRecords.map { ($0.relativePath, $0) })

        var seenPaths: Set<String> = []
        let keys: [URLResourceKey] = [.isRegularFileKey, .contentModificationDateKey, .fileSizeKey]

        if let enumerator = fm.enumerator(
            at: rootURL,
            includingPropertiesForKeys: keys,
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        ) {
            while let fileURL = enumerator.nextObject() as? URL {
                if fileURL.pathExtension.lowercased() != "pdf" { continue }
                let relPath = FileOrganizer.relativePath(of: fileURL, under: rootURL)
                seenPaths.insert(relPath)

                let resourceValues = try? fileURL.resourceValues(forKeys: Set(keys))
                let mtime = resourceValues?.contentModificationDate?.timeIntervalSince1970 ?? 0
                let size = Int64(resourceValues?.fileSize ?? 0)

                if let cached = existingByPath[relPath],
                   abs(cached.modifiedAt - mtime) < 0.001,
                   cached.fileSize == size {
                    continue
                }

                // File is new or modified externally: read authoritative XMP & PDF text.
                let folderInferred = inferMetadataFromPath(relPath)
                let xmpMeta = PDFMetadataEngine.readMetadata(from: fileURL)
                var merged = xmpMeta ?? folderInferred
                if xmpMeta == nil {
                    merged.reviewStatus = .needsReview
                }

                let sha = (try? FileOrganizer.sha256(for: fileURL)) ?? ""
                let ocrText = PDFDocument(url: fileURL).map { SearchablePDFBuilder.extractText(from: $0) } ?? ""
                let isSignedContainer = PDFMetadataEngine.hasEmbeddedOriginal(url: fileURL)

                let record = DocumentRecord(
                    relativePath: relPath,
                    sha256: sha,
                    fileSize: size,
                    modifiedAt: mtime,
                    importedAt: existingByPath[relPath]?.importedAt ?? mtime,
                    metadata: merged,
                    ocrText: ocrText,
                    ocrSource: ocrText.isEmpty ? .reset : .nativePDF,
                    isSignedContainer: isSignedContainer,
                    isDuplicateFlagged: existingByPath[relPath]?.isDuplicateFlagged ?? false
                )
                try await database.upsertDocument(record)
            }
        }

        // Remove database entries whose files were deleted outside Paper Trail.
        for record in existingRecords where !seenPaths.contains(record.relativePath) {
            try await database.deleteDocument(relativePath: record.relativePath)
        }

        return try await database.fetchAllDocuments()
    }

    // MARK: - Import Pipeline

    public func importFiles(
        _ urls: [URL],
        moveSource: Bool,
        progressHandler: (@Sendable (Int, Int, String) -> Void)? = nil
    ) async -> ImportBatchSummary {
        var summary = ImportBatchSummary()
        let supportedURLs = urls.filter { FileOrganizer.isSupportedImportFile($0) }
        let total = supportedURLs.count

        for (index, sourceURL) in supportedURLs.enumerated() {
            progressHandler?(index + 1, total, sourceURL.lastPathComponent)
            do {
                let record = try await importSingleFile(sourceURL, moveSource: moveSource)
                summary.importedRecords.append(record)
                if record.isDuplicateFlagged {
                    summary.duplicates.append(record)
                }
            } catch {
                summary.failures.append(ImportFailure(sourceURL: sourceURL, reason: error.localizedDescription))
            }
        }
        return summary
    }

    private func importSingleFile(_ sourceURL: URL, moveSource: Bool) async throws -> DocumentRecord {
        let fm = FileManager.default
        let sourceSHA = try FileOrganizer.sha256(for: sourceURL)
        let existingMatches = try await database.findBySHA256(sourceSHA)
        let isDuplicate = !existingMatches.isEmpty

        let resourceValues = try? sourceURL.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
        let fallbackDate = resourceValues?.creationDate ?? resourceValues?.contentModificationDate ?? Date()

        // Stage into a hidden temporary PDF so we can OCR & classify before deciding final path.
        let stagingDir = rootURL.appendingPathComponent(".papertrail-staging", isDirectory: true)
        try fm.createDirectory(at: stagingDir, withIntermediateDirectories: true)
        let stagedPDFURL = stagingDir.appendingPathComponent("\(UUID().uuidString).pdf")
        defer { try? fm.removeItem(at: stagedPDFURL) }

        let placeholderMeta = DocumentMetadata(
            documentType: "Documents",
            authorOrSource: "Unknown",
            title: "",
            dateISO: DocumentMetadata.isoString(from: fallbackDate),
            description: "",
            reviewStatus: .needsReview
        )

        let ext = sourceURL.pathExtension.lowercased()
        let prepared: PreparedPDFResult
        if ext == "pdf" {
            prepared = try await SearchablePDFBuilder.preparePDF(
                sourceURL: sourceURL,
                destinationURL: stagedPDFURL,
                metadata: placeholderMeta,
                forceOCR: false
            )
        } else {
            prepared = try await SearchablePDFBuilder.convertImageToSearchablePDF(
                sourceURL: sourceURL,
                destinationURL: stagedPDFURL,
                metadata: placeholderMeta
            )
        }

        // Classify via Apple Foundation Models + Correction Memory.
        let knownTypes = try await database.distinctDocumentTypes()
        let knownAuthors = try await database.distinctAuthors()
        let exemplars = try await database.fetchRecentExemplars(limit: 150)

        let classification = await DocumentClassifier.classify(
            ocrText: prepared.ocrText,
            originalFilename: sourceURL.lastPathComponent,
            fallbackDate: fallbackDate,
            knownTypes: knownTypes,
            knownAuthors: knownAuthors,
            exemplars: exemplars
        )

        var finalMeta = classification.metadata
        finalMeta.reviewStatus = .needsReview
        finalMeta.metadataDateISO = DocumentMetadata.timestampISO()

        let embeddedOriginal = PDFMetadataEngine.readEmbeddedOriginalData(from: stagedPDFURL)
        try PDFMetadataEngine.writeMetadata(
            finalMeta,
            to: stagedPDFURL,
            embeddedOriginalPDFData: embeddedOriginal
        )

        // Move staged PDF to final deterministic path.
        let destinationURL = try FileOrganizer.uniqueDestinationURL(for: finalMeta, in: rootURL)
        try fm.moveItem(at: stagedPDFURL, to: destinationURL)

        if moveSource {
            try? fm.removeItem(at: sourceURL)
        }

        let finalSHA = try FileOrganizer.sha256(for: destinationURL)
        let finalMatches = try await database.findBySHA256(finalSHA)
        let dupAfterConversion = isDuplicate || !finalMatches.isEmpty
        let attrs = try fm.attributesOfItem(atPath: destinationURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970
        let now = Date().timeIntervalSince1970

        let record = DocumentRecord(
            relativePath: FileOrganizer.relativePath(of: destinationURL, under: rootURL),
            sha256: finalSHA,
            sourceSHA256: sourceSHA,
            fileSize: fileSize,
            modifiedAt: mtime,
            importedAt: now,
            metadata: finalMeta,
            ocrText: prepared.ocrText,
            ocrSource: prepared.ocrSource,
            isSignedContainer: prepared.isSignedContainer,
            isDuplicateFlagged: dupAfterConversion,
            aiConfidence: classification.confidence,
            aiReasoning: classification.reasoning
        )

        try await database.upsertDocument(record)
        return record
    }

    // MARK: - Metadata Editing, OCR Controls & Export

    public func updateMetadata(
        for relativePath: String,
        updatedMetadata: DocumentMetadata,
        saveCorrectionExemplar: Bool = true
    ) async throws -> DocumentRecord {
        let all = try await database.fetchAllDocuments()
        guard let existing = all.first(where: { $0.relativePath == relativePath }) else {
            throw PDFMetadataError.unreadablePDF(rootURL.appendingPathComponent(relativePath))
        }

        let currentURL = rootURL.appendingPathComponent(relativePath)
        var stamped = updatedMetadata
        stamped.metadataDateISO = DocumentMetadata.timestampISO()

        let embeddedOriginal = PDFMetadataEngine.readEmbeddedOriginalData(from: currentURL)
        try PDFMetadataEngine.writeMetadata(
            stamped,
            to: currentURL,
            embeddedOriginalPDFData: embeddedOriginal
        )

        let targetURL = try FileOrganizer.uniqueDestinationURL(
            for: stamped,
            in: rootURL,
            excludingCurrentURL: currentURL
        )

        let fm = FileManager.default
        if targetURL.standardizedFileURL != currentURL.standardizedFileURL {
            try fm.moveItem(at: currentURL, to: targetURL)
            FileOrganizer.pruneEmptyParentDirectories(
                startingAt: currentURL.deletingLastPathComponent(),
                stoppingAt: rootURL
            )
        }

        let newRelPath = FileOrganizer.relativePath(of: targetURL, under: rootURL)
        let attrs = try fm.attributesOfItem(atPath: targetURL.path)
        let size = (attrs[.size] as? NSNumber)?.int64Value ?? existing.fileSize
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970

        var updatedRecord = existing
        updatedRecord.relativePath = newRelPath
        updatedRecord.sha256 = (try? FileOrganizer.sha256(for: targetURL)) ?? existing.sha256
        updatedRecord.fileSize = size
        updatedRecord.modifiedAt = mtime
        updatedRecord.metadata = stamped
        if stamped.reviewStatus == .reviewed {
            updatedRecord.isDuplicateFlagged = false
        }

        try await database.moveDocument(from: relativePath, to: updatedRecord)

        if saveCorrectionExemplar && !existing.ocrText.isEmpty {
            let snippet = CorrectionMemory.makeSnippet(from: existing.ocrText)
            let exemplar = CorrectionExemplar(
                ocrSnippet: snippet,
                embeddingData: CorrectionMemory.computeEmbedding(for: snippet),
                documentType: stamped.documentType,
                authorOrSource: stamped.authorOrSource,
                title: stamped.title,
                dateISO: stamped.dateISO,
                description: stamped.description
            )
            try await database.saveCorrectionExemplar(exemplar)
        }

        return updatedRecord
    }

    public func forceOCR(for relativePath: String) async throws -> DocumentRecord {
        let all = try await database.fetchAllDocuments()
        guard var existing = all.first(where: { $0.relativePath == relativePath }) else {
            throw PDFMetadataError.unreadablePDF(rootURL.appendingPathComponent(relativePath))
        }

        let fileURL = rootURL.appendingPathComponent(relativePath)
        let result = try await SearchablePDFBuilder.preparePDF(
            sourceURL: fileURL,
            destinationURL: fileURL,
            metadata: existing.metadata,
            forceOCR: true
        )

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        existing.sha256 = (try? FileOrganizer.sha256(for: fileURL)) ?? existing.sha256
        existing.ocrText = result.ocrText
        existing.ocrSource = .visionForced
        existing.isSignedContainer = result.isSignedContainer
        existing.fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? existing.fileSize
        existing.modifiedAt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970

        try await database.upsertDocument(existing)
        return existing
    }

    public func resetOCR(for relativePath: String) async throws -> DocumentRecord {
        let all = try await database.fetchAllDocuments()
        guard var existing = all.first(where: { $0.relativePath == relativePath }) else {
            throw PDFMetadataError.unreadablePDF(rootURL.appendingPathComponent(relativePath))
        }

        let fileURL = rootURL.appendingPathComponent(relativePath)
        let clearedText = try SearchablePDFBuilder.resetOCR(at: fileURL, metadata: existing.metadata)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        existing.sha256 = (try? FileOrganizer.sha256(for: fileURL)) ?? existing.sha256
        existing.ocrText = clearedText
        existing.ocrSource = .reset
        existing.fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? existing.fileSize
        existing.modifiedAt = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? Date().timeIntervalSince1970

        try await database.upsertDocument(existing)
        return existing
    }

    public func exportSignedOriginal(for relativePath: String, to destinationURL: URL) throws {
        let fileURL = rootURL.appendingPathComponent(relativePath)
        try PDFMetadataEngine.extractEmbeddedOriginal(from: fileURL, to: destinationURL)
    }

    /// Moves a filed document to the system Trash (or permanently removes it when
    /// `allowPermanentFallback` is true on volumes that do not support Trash).
    public func deleteDocument(relativePath: String, allowPermanentFallback: Bool = false) async throws {
        let fm = FileManager.default
        let fileURL = rootURL.appendingPathComponent(relativePath)
        if fm.fileExists(atPath: fileURL.path) {
            do {
                try fm.trashItem(at: fileURL, resultingItemURL: nil)
            } catch {
                if allowPermanentFallback {
                    try fm.removeItem(at: fileURL)
                } else if isTrashUnsupportedError(error) {
                    throw LibraryDeletionError.trashUnsupported(filename: fileURL.lastPathComponent)
                } else {
                    throw error
                }
            }
            FileOrganizer.pruneEmptyParentDirectories(
                startingAt: fileURL.deletingLastPathComponent(),
                stoppingAt: rootURL
            )
        }
        try await database.deleteDocument(relativePath: relativePath)
    }

    private func isTrashUnsupportedError(_ error: Error) -> Bool {
        let nsError = error as NSError
        if nsError.domain == NSCocoaErrorDomain && nsError.code == NSFeatureUnsupportedError {
            return true
        }
        if nsError.domain == NSPOSIXErrorDomain && (nsError.code == Int(ENOTSUP) || nsError.code == Int(EXDEV)) {
            return true
        }
        if let underlying = nsError.userInfo[NSUnderlyingErrorKey] as? Error {
            return isTrashUnsupportedError(underlying)
        }
        return false
    }

    private func inferMetadataFromPath(_ relPath: String) -> DocumentMetadata {
        let components = relPath.split(separator: "/").map(String.init)
        let type = components.count >= 3 ? components[0] : "Documents"
        let author = components.count >= 3 ? components[1] : "Unknown"
        let filename = components.last ?? ""
        let stem = (filename as NSString).deletingPathExtension

        let maybeDate = DocumentMetadata.normalizeDateISO(stem)
        let title: String
        if maybeDate != nil && stem.count > 11 {
            title = String(stem.dropFirst(11)).trimmingCharacters(in: .whitespaces)
        } else if maybeDate != nil {
            title = ""
        } else {
            title = stem
        }

        return DocumentMetadata(
            documentType: type,
            authorOrSource: author,
            title: title,
            dateISO: maybeDate ?? DocumentMetadata.todayISO(),
            description: "",
            reviewStatus: .reviewed
        )
    }
}

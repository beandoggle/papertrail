import Foundation

/// Tracks how a document's text layer was produced.
public enum OCRSource: String, Codable, Sendable {
    case nativePDF = "native_pdf"
    case visionAuto = "vision_auto"
    case visionForced = "vision_forced"
    case reset = "reset"
}

/// Cached representation of a filed PDF in the SQLite library database.
public struct DocumentRecord: Identifiable, Hashable, Sendable {
    public var id: String { relativePath }
    public var relativePath: String
    public var sha256: String
    public var sourceSHA256: String
    public var fileSize: Int64
    public var modifiedAt: TimeInterval
    public var importedAt: TimeInterval
    public var metadata: DocumentMetadata
    public var ocrText: String
    public var ocrSource: OCRSource
    public var isSignedContainer: Bool
    public var isDuplicateFlagged: Bool
    public var aiConfidence: Double?
    public var aiReasoning: String?

    public init(
        relativePath: String,
        sha256: String,
        sourceSHA256: String? = nil,
        fileSize: Int64,
        modifiedAt: TimeInterval,
        importedAt: TimeInterval,
        metadata: DocumentMetadata,
        ocrText: String,
        ocrSource: OCRSource = .nativePDF,
        isSignedContainer: Bool = false,
        isDuplicateFlagged: Bool = false,
        aiConfidence: Double? = nil,
        aiReasoning: String? = nil
    ) {
        self.relativePath = relativePath
        self.sha256 = sha256
        self.sourceSHA256 = sourceSHA256 ?? sha256
        self.fileSize = fileSize
        self.modifiedAt = modifiedAt
        self.importedAt = importedAt
        self.metadata = metadata
        self.ocrText = ocrText
        self.ocrSource = ocrSource
        self.isSignedContainer = isSignedContainer
        self.isDuplicateFlagged = isDuplicateFlagged
        self.aiConfidence = aiConfidence
        self.aiReasoning = aiReasoning
    }

    public var filename: String {
        URL(fileURLWithPath: relativePath).lastPathComponent
    }
}

/// Represents a user correction saved for adaptive AI few-shot retrieval.
public struct CorrectionExemplar: Identifiable, Hashable, Sendable {
    public var id: Int64
    public var createdAt: TimeInterval
    public var ocrSnippet: String
    public var embeddingData: Data?
    public var documentType: String
    public var authorOrSource: String
    public var title: String
    public var dateISO: String
    public var description: String

    public init(
        id: Int64 = 0,
        createdAt: TimeInterval = Date().timeIntervalSince1970,
        ocrSnippet: String,
        embeddingData: Data? = nil,
        documentType: String,
        authorOrSource: String,
        title: String,
        dateISO: String,
        description: String
    ) {
        self.id = id
        self.createdAt = createdAt
        self.ocrSnippet = ocrSnippet
        self.embeddingData = embeddingData
        self.documentType = documentType
        self.authorOrSource = authorOrSource
        self.title = title
        self.dateISO = dateISO
        self.description = description
    }
}

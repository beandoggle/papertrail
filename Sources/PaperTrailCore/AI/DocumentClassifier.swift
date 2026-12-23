import Foundation
import FoundationModels
import NaturalLanguage

public struct ClassificationResult: Sendable, Hashable {
    public var metadata: DocumentMetadata
    public var confidence: Double
    public var reasoning: String
    public var usedFoundationModel: Bool

    public init(
        metadata: DocumentMetadata,
        confidence: Double,
        reasoning: String,
        usedFoundationModel: Bool
    ) {
        self.metadata = metadata
        self.confidence = confidence
        self.reasoning = reasoning
        self.usedFoundationModel = usedFoundationModel
    }
}

@Generable(description: "Structured filing metadata extracted from a scanned or downloaded document.")
struct FoundationDocumentClassification {
    @Guide(description: "Top-level folder category such as Receipts, Statements, or Documents. Prefer an existing category when appropriate.")
    var documentType: String

    @Guide(description: "Short canonical company, institution, or sender name, e.g. Costco, Geico, Chase, IRS.")
    var authorOrSource: String

    @Guide(description: "Concise 1 to 4 word distinguishing title used in filename, including for receipts (e.g. 'Costco Sunnyvale', 'Policy', 'Checking Statement').")
    var title: String

    @Guide(description: "Document or transaction date in strict YYYY-MM-DD format.")
    var dateISO: String

    @Guide(description: "One-sentence summary of the document to aid full-text and Spotlight search.")
    var description: String

    @Guide(description: "Confidence from 0.0 to 1.0.")
    var confidence: Double

    @Guide(description: "Brief explanation of why this category, author, and date were chosen.")
    var reasoning: String
}

/// Classifies documents locally using Apple Foundation Models (`SystemLanguageModel`)
/// steered by the library's existing folder vocabulary and RAG correction exemplars,
/// with a deterministic NL/regex fallback when Apple Intelligence is unavailable.
public enum DocumentClassifier {
    public static func classify(
        ocrText: String,
        originalFilename: String,
        fallbackDate: Date,
        knownTypes: [String],
        knownAuthors: [String],
        exemplars: [CorrectionExemplar]
    ) async -> ClassificationResult {
        let candidateDate = detectPrimaryDate(in: ocrText) ?? fallbackDate
        let candidateDateISO = DocumentMetadata.isoString(from: candidateDate)
        let mergedTypes = Array(Set(PaperTrailConstants.defaultDocumentTypes + knownTypes)).sorted()
        let relevantExemplars = CorrectionMemory.topSimilarExemplars(for: ocrText, from: exemplars, limit: 4)

        let model = SystemLanguageModel.default
        if case .available = model.availability {
            do {
                let prompt = buildPrompt(
                    ocrText: ocrText,
                    originalFilename: originalFilename,
                    candidateDateISO: candidateDateISO,
                    knownTypes: mergedTypes,
                    knownAuthors: knownAuthors,
                    exemplars: relevantExemplars
                )
                let session = LanguageModelSession(
                    instructions: """
                    You organize personal filing-cabinet documents into folders: <DocumentType>/<AuthorOrSource>/<YYYY-MM-DD> <Title>.pdf.
                    Prefer canonical Author/Source and DocumentType names from the user's existing library when they match.
                    Always provide a concise distinguishing Title, including for receipts (e.g. 'Costco Sunnyvale').
                    Return dates strictly in YYYY-MM-DD format.
                    """
                )
                let response = try await session.respond(
                    to: prompt,
                    generating: FoundationDocumentClassification.self
                )
                let out = response.content
                let cleanDate = DocumentMetadata.normalizeDateISO(out.dateISO) ?? candidateDateISO
                let meta = DocumentMetadata(
                    documentType: DocumentMetadata.sanitizePathComponent(out.documentType, fallback: "Documents"),
                    authorOrSource: DocumentMetadata.sanitizePathComponent(out.authorOrSource, fallback: "Unknown"),
                    title: DocumentMetadata.sanitizePathComponent(out.title),
                    dateISO: cleanDate,
                    description: out.description.trimmingCharacters(in: .whitespacesAndNewlines),
                    reviewStatus: .needsReview
                )
                return ClassificationResult(
                    metadata: meta,
                    confidence: min(max(out.confidence, 0.0), 1.0),
                    reasoning: out.reasoning,
                    usedFoundationModel: true
                )
            } catch {
                // Fall through cleanly to deterministic heuristic fallback.
            }
        }

        return heuristicClassify(
            ocrText: ocrText,
            originalFilename: originalFilename,
            candidateDateISO: candidateDateISO,
            knownAuthors: knownAuthors,
            exemplars: relevantExemplars
        )
    }

    // MARK: - Prompt Construction

    private static func buildPrompt(
        ocrText: String,
        originalFilename: String,
        candidateDateISO: String,
        knownTypes: [String],
        knownAuthors: [String],
        exemplars: [CorrectionExemplar]
    ) -> String {
        let trimmedText = truncatedTextForPrompt(ocrText, maxChars: 6500)
        let typesList = knownTypes.joined(separator: ", ")
        let authorsList = knownAuthors.prefix(60).joined(separator: ", ")

        var prompt = """
        Existing Document Types: \(typesList)
        Existing Authors/Sources: \(authorsList.isEmpty ? "(none yet)" : authorsList)
        Original Filename: \(originalFilename)
        Detected Date Hint: \(candidateDateISO)
        """

        if !exemplars.isEmpty {
            prompt += "\n\nSimilar Previously Filed Documents (follow user's conventions):"
            for (idx, ex) in exemplars.enumerated() {
                prompt += """
                \nExample \(idx + 1):
                - Snippet: \(ex.ocrSnippet.prefix(240).replacingOccurrences(of: "\n", with: " "))
                - Filed As: Type=\(ex.documentType), Author=\(ex.authorOrSource), Title=\(ex.title), Date=\(ex.dateISO)
                """
            }
        }

        prompt += """
        \n\nNew Document Text:
        ---
        \(trimmedText)
        ---
        """
        return prompt
    }

    private static func truncatedTextForPrompt(_ text: String, maxChars: Int) -> String {
        guard text.count > maxChars else { return text }
        let head = text.prefix(Int(Double(maxChars) * 0.75))
        let tail = text.suffix(Int(Double(maxChars) * 0.25))
        return "\(head)\n\n[... middle truncated ...]\n\n\(tail)"
    }

    // MARK: - Heuristic Fallback (Offline / Pre-Apple-Intelligence)

    public static func heuristicClassify(
        ocrText: String,
        originalFilename: String,
        candidateDateISO: String,
        knownAuthors: [String],
        exemplars: [CorrectionExemplar]
    ) -> ClassificationResult {
        let lower = ocrText.lowercased()

        // 1. If a strong matching exemplar exists, reuse its type/author convention.
        if let best = exemplars.first, !best.authorOrSource.isEmpty {
            let meta = DocumentMetadata(
                documentType: best.documentType,
                authorOrSource: best.authorOrSource,
                title: inferTitle(from: ocrText, author: best.authorOrSource, type: best.documentType, fallbackFilename: originalFilename),
                dateISO: candidateDateISO,
                description: makeFallbackDescription(type: best.documentType, author: best.authorOrSource, dateISO: candidateDateISO),
                reviewStatus: .needsReview
            )
            return ClassificationResult(
                metadata: meta,
                confidence: 0.72,
                reasoning: "Matched prior filing convention for \(best.authorOrSource).",
                usedFoundationModel: false
            )
        }

        // 2. Determine Document Type by keyword cues.
        let docType: String
        if containsAny(lower, ["subtotal", "total", "receipt", "visa", "mastercard", "tax", "qty", "cashier", "member"]) &&
            !containsAny(lower, ["statement period", "ending balance", "account summary", "policy number"]) {
            docType = "Receipts"
        } else if containsAny(lower, ["statement period", "ending balance", "minimum payment", "amount due", "billing cycle", "account number"]) {
            docType = "Statements"
        } else {
            docType = "Documents"
        }

        // 3. Match existing canonical authors or extract organization via NLTagger.
        let matchedKnown = knownAuthors.first { author in
            !author.isEmpty && author != "Unknown" && lower.contains(author.lowercased())
        }
        let author = matchedKnown ?? extractOrganizationName(from: ocrText) ?? "Unknown"
        let title = inferTitle(from: ocrText, author: author, type: docType, fallbackFilename: originalFilename)

        let meta = DocumentMetadata(
            documentType: docType,
            authorOrSource: author,
            title: title,
            dateISO: candidateDateISO,
            description: makeFallbackDescription(type: docType, author: author, dateISO: candidateDateISO),
            reviewStatus: .needsReview
        )
        return ClassificationResult(
            metadata: meta,
            confidence: matchedKnown != nil ? 0.68 : 0.45,
            reasoning: "Heuristic classification (Apple Foundation Model unavailable).",
            usedFoundationModel: false
        )
    }

    public static func detectPrimaryDate(in text: String) -> Date? {
        guard !text.isEmpty,
              let detector = try? NSDataDetector(types: NSTextCheckingResult.CheckingType.date.rawValue) else {
            return nil
        }
        let sample = String(text.prefix(4000))
        let matches = detector.matches(in: sample, range: NSRange(sample.startIndex..., in: sample))
        let now = Date()
        let minDate = Calendar.current.date(byAdding: .year, value: -30, to: now) ?? .distantPast
        let maxDate = Calendar.current.date(byAdding: .year, value: 2, to: now) ?? .distantFuture

        return matches
            .compactMap(\.date)
            .first { $0 >= minDate && $0 <= maxDate }
    }

    private static func extractOrganizationName(from text: String) -> String? {
        let sample = String(text.prefix(1200))
        let tagger = NLTagger(tagSchemes: [.nameType])
        tagger.string = sample
        var found: String?
        tagger.enumerateTags(
            in: sample.startIndex..<sample.endIndex,
            unit: .word,
            scheme: .nameType,
            options: [.omitWhitespace, .omitPunctuation, .joinNames]
        ) { tag, range in
            if tag == .organizationName {
                let candidate = String(sample[range]).trimmingCharacters(in: .whitespacesAndNewlines)
                if candidate.count >= 2 {
                    found = DocumentMetadata.sanitizePathComponent(candidate)
                    return false
                }
            }
            return true
        }
        if let found { return found }

        // Fallback to first clean non-empty header line (e.g. "COSTCO WHOLESALE #423")
        let firstLine = text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.count >= 3 && $0.rangeOfCharacter(from: .letters) != nil }
        if let firstLine {
            let short = firstLine.split(separator: " ").prefix(2).joined(separator: " ")
            return DocumentMetadata.sanitizePathComponent(short.capitalized)
        }
        return nil
    }

    private static func inferTitle(
        from text: String,
        author: String,
        type: String,
        fallbackFilename: String
    ) -> String {
        let lower = text.lowercased()
        if type == "Receipts" {
            return author != "Unknown" ? author : "Receipt"
        }
        if type == "Statements" {
            if lower.contains("checking") { return "Checking Statement" }
            if lower.contains("savings") { return "Savings Statement" }
            if lower.contains("credit") { return "Credit Card Statement" }
            return "Statement"
        }
        if lower.contains("policy") { return "Policy" }
        if lower.contains("w-2") { return "W-2 Form" }
        if lower.contains("1099") { return "1099 Form" }

        let stem = URL(fileURLWithPath: fallbackFilename).deletingPathExtension().lastPathComponent
        return DocumentMetadata.sanitizePathComponent(stem)
    }

    private static func makeFallbackDescription(type: String, author: String, dateISO: String) -> String {
        let singular = type.hasSuffix("s") ? String(type.dropLast()).lowercased() : type.lowercased()
        return "\(author) \(singular) dated \(dateISO)."
    }

    private static func containsAny(_ text: String, _ terms: [String]) -> Bool {
        terms.contains { text.contains($0) }
    }
}

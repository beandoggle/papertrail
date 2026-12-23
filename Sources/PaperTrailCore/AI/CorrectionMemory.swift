import Foundation
import NaturalLanguage

/// Retrieves similar past user corrections using on-device `NLEmbedding` vectors
/// (with token-overlap fallback) so classification adapts immediately after user edits.
public enum CorrectionMemory {
    public static func makeSnippet(from ocrText: String, maxChars: Int = 700) -> String {
        let normalized = ocrText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
        if normalized.count <= maxChars {
            return normalized
        }
        return String(normalized.prefix(maxChars))
    }

    public static func computeEmbedding(for text: String) -> Data? {
        let snippet = makeSnippet(from: text, maxChars: 500)
        guard !snippet.isEmpty,
              let embedding = NLEmbedding.sentenceEmbedding(for: .english),
              let vector = embedding.vector(for: snippet) else {
            return nil
        }
        let floats = vector.map { Float($0) }
        return floats.withUnsafeBufferPointer { Data(buffer: $0) }
    }

    public static func topSimilarExemplars(
        for ocrText: String,
        from exemplars: [CorrectionExemplar],
        limit: Int = 4
    ) -> [CorrectionExemplar] {
        guard !exemplars.isEmpty else { return [] }
        let querySnippet = makeSnippet(from: ocrText, maxChars: 500)
        let queryVector = computeEmbedding(for: querySnippet).map(decodeFloats)
        let queryTokens = tokenSet(querySnippet)

        let scored: [(exemplar: CorrectionExemplar, score: Double)] = exemplars.map { exemplar in
            var score = jaccard(queryTokens, tokenSet(exemplar.ocrSnippet))
            if let qVec = queryVector,
               let eData = exemplar.embeddingData {
                let eVec = decodeFloats(eData)
                if eVec.count == qVec.count && !qVec.isEmpty {
                    let cos = cosineSimilarity(qVec, eVec)
                    score = max(score, (cos + 1.0) * 0.5)
                }
            }
            return (exemplar, score)
        }

        return scored
            .sorted { $0.score > $1.score }
            .prefix(limit)
            .filter { $0.score > 0.12 }
            .map(\.exemplar)
    }

    private static func decodeFloats(_ data: Data) -> [Float] {
        let count = data.count / MemoryLayout<Float>.size
        return data.withUnsafeBytes { ptr in
            Array(ptr.bindMemory(to: Float.self).prefix(count))
        }
    }

    private static func cosineSimilarity(_ a: [Float], _ b: [Float]) -> Double {
        var dot: Double = 0
        var magA: Double = 0
        var magB: Double = 0
        for i in 0..<a.count {
            let va = Double(a[i])
            let vb = Double(b[i])
            dot += va * vb
            magA += va * va
            magB += vb * vb
        }
        let denom = sqrt(magA) * sqrt(magB)
        return denom > 0 ? (dot / denom) : 0
    }

    private static func tokenSet(_ text: String) -> Set<String> {
        Set(
            text.lowercased()
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { $0.count >= 3 }
        )
    }

    private static func jaccard(_ a: Set<String>, _ b: Set<String>) -> Double {
        guard !a.isEmpty, !b.isEmpty else { return 0 }
        let intersection = a.intersection(b).count
        let union = a.union(b).count
        return union > 0 ? Double(intersection) / Double(union) : 0
    }
}

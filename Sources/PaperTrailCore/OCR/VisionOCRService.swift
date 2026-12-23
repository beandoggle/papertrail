import CoreGraphics
import Foundation
import PDFKit
@preconcurrency import Vision

public struct OCRLine: Sendable, Hashable {
    public let text: String
    /// Normalized Vision bounding box (origin at bottom-left, 0...1).
    public let boundingBox: CGRect

    public init(text: String, boundingBox: CGRect) {
        self.text = text
        self.boundingBox = boundingBox
    }
}

public struct OCRPageResult: Sendable {
    public let lines: [OCRLine]
    public let fullText: String

    public init(lines: [OCRLine]) {
        self.lines = lines
        self.fullText = lines.map(\.text).joined(separator: "\n")
    }
}

/// On-device OCR via Apple Vision (`VNRecognizeTextRequest`) plus partial-text PDF detection.
public enum VisionOCRService {
    /// Minimum non-whitespace characters below which a PDF page with raster content is treated as scanned/partial-text.
    public static let partialTextCharThreshold = 80

    /// Performs `.accurate` Vision text recognition on a single CGImage.
    public static func recognizeText(in cgImage: CGImage) async throws -> OCRPageResult {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .accurate
            request.usesLanguageCorrection = true

            let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
            try handler.perform([request])

            let observations = request.results ?? []
            let lines: [OCRLine] = observations.compactMap { obs in
                guard let top = obs.topCandidates(1).first else { return nil }
                return OCRLine(text: top.string, boundingBox: obs.boundingBox)
            }
            return OCRPageResult(lines: lines)
        }.value
    }

    /// Returns true when a PDF page has no text or only sparse partial text (e.g., a scanner watermark/footer)
    /// while containing raster/drawable page content, avoiding Preview.app's partial-text OCR blind spot.
    public static func pageNeedsOCR(_ page: PDFPage) -> Bool {
        let nonWhitespaceCount = (page.string ?? "")
            .unicodeScalars
            .filter { !CharacterSet.whitespacesAndNewlines.contains($0) }
            .count

        if nonWhitespaceCount == 0 {
            return true
        }
        if nonWhitespaceCount < partialTextCharThreshold && pageContainsRasterImage(page) {
            return true
        }
        return false
    }

    /// Inspects the PDF page's content stream for image drawing operators (`Do` or `BI`)
    /// or `/XObject` image resources.
    public static func pageContainsRasterImage(_ page: PDFPage) -> Bool {
        guard let pageRef = page.pageRef,
              let dict = pageRef.dictionary else {
            return true
        }
        var resources: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(dict, "Resources", &resources), let resources else {
            return false
        }
        var xObjects: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(resources, "XObject", &xObjects), let xObjects else {
            return false
        }
        return CGPDFDictionaryGetCount(xObjects) > 0
    }
}

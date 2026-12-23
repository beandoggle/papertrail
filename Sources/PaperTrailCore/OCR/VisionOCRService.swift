import CoreGraphics
import CoreML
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

/// On-device OCR via Apple Vision (`RecognizeTextRequest` / `VNRecognizeTextRequest`) plus partial-text PDF detection.
public enum VisionOCRService {
    /// Minimum non-whitespace characters below which a PDF page with raster content is treated as scanned/partial-text.
    public static let partialTextCharThreshold = 80
    /// Maximum pixel edge length passed to Vision so oversized scanner pages don't trigger CRImageReader errors.
    public static let maxOCRPixelDimension: CGFloat = 3200

    /// Performs Vision text recognition on a single CGImage with automatic sRGB normalization,
    /// downscaling safeguard, and CPU/fast fallbacks if `CRImageReader` fails on ANE/GPU.
    public static func recognizeText(in cgImage: CGImage) async throws -> OCRPageResult {
        let preparedImage = normalizeImageForOCR(cgImage)

        let attempts: [(RecognizeTextRequest.RecognitionLevel, Bool)] = [
            (.accurate, false),
            (.accurate, true),
            (.fast, true)
        ]

        var lastError: Error?
        for (level, forceCPU) in attempts {
            do {
                return try await performSwiftVisionOCR(on: preparedImage, level: level, forceCPU: forceCPU)
            } catch {
                lastError = error
            }
        }

        // Final fallback to legacy VNRecognizeTextRequest (.fast)
        do {
            return try await performLegacyVisionOCR(on: preparedImage)
        } catch {
            throw lastError ?? error
        }
    }

    private static func performSwiftVisionOCR(
        on cgImage: CGImage,
        level: RecognizeTextRequest.RecognitionLevel,
        forceCPU: Bool
    ) async throws -> OCRPageResult {
        var request = RecognizeTextRequest()
        request.recognitionLevel = level
        request.usesLanguageCorrection = true

        if forceCPU {
            for (stage, devices) in request.supportedComputeStageDevices {
                if let cpuDevice = devices.first(where: {
                    if case .cpu = $0 { return true }
                    return false
                }) {
                    request.setComputeDevice(cpuDevice, for: stage)
                }
            }
        }

        let observations = try await request.perform(on: cgImage)
        let lines: [OCRLine] = observations.compactMap { obs in
            guard let top = obs.topCandidates(1).first else { return nil }
            return OCRLine(text: top.string, boundingBox: obs.boundingBox.cgRect)
        }
        return OCRPageResult(lines: lines)
    }

    private static func performLegacyVisionOCR(on cgImage: CGImage) async throws -> OCRPageResult {
        try await Task.detached(priority: .userInitiated) {
            let request = VNRecognizeTextRequest()
            request.recognitionLevel = .fast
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

    /// Ensures the image fed to Vision is a valid 8-bit sRGB bitmap within safe pixel bounds.
    private static func normalizeImageForOCR(_ cgImage: CGImage) -> CGImage {
        let w = cgImage.width
        let h = cgImage.height
        guard w > 0, h > 0 else { return cgImage }

        let maxSide = CGFloat(max(w, h))
        let needsResize = maxSide > maxOCRPixelDimension
        let isStandardRGB = cgImage.bitsPerComponent == 8 && cgImage.colorSpace?.model == .rgb

        if !needsResize && isStandardRGB {
            return cgImage
        }

        let scale = needsResize ? (maxOCRPixelDimension / maxSide) : 1.0
        let targetW = max(Int((CGFloat(w) * scale).rounded()), 1)
        let targetH = max(Int((CGFloat(h) * scale).rounded()), 1)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return cgImage
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: targetW, height: targetH))
        ctx.interpolationQuality = .high
        ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: targetW, height: targetH))
        return ctx.makeImage() ?? cgImage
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

import CoreGraphics
import CoreText
import Foundation
import ImageIO
import PDFKit

public enum SearchablePDFError: Error, LocalizedError {
    case imageDecodeFailed(URL)
    case pdfCreationFailed(URL)
    case pdfRenderFailed(URL)

    public var errorDescription: String? {
        switch self {
        case .imageDecodeFailed(let url):
            return "Unable to decode image file \(url.lastPathComponent)."
        case .pdfCreationFailed(let url):
            return "Unable to create PDF context at \(url.lastPathComponent)."
        case .pdfRenderFailed(let url):
            return "Unable to render PDF pages for \(url.lastPathComponent)."
        }
    }
}

public struct PreparedPDFResult: Sendable {
    public let ocrText: String
    public let ocrSource: OCRSource
    public let isSignedContainer: Bool

    public init(ocrText: String, ocrSource: OCRSource, isSignedContainer: Bool) {
        self.ocrText = ocrText
        self.ocrSource = ocrSource
        self.isSignedContainer = isSignedContainer
    }
}

/// Converts raster images (PNG, JPG, TIFF, HEIC, etc.) and scanned/partial-text/signed PDFs
/// into searchable PDFs with invisible CoreText OCR layers and authoritative XMP metadata.
public enum SearchablePDFBuilder {
    /// Converts a single- or multi-page raster image into a searchable PDF with XMP metadata.
    public static func convertImageToSearchablePDF(
        sourceURL: URL,
        destinationURL: URL,
        metadata: DocumentMetadata
    ) async throws -> PreparedPDFResult {
        guard let imageSource = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw SearchablePDFError.imageDecodeFailed(sourceURL)
        }
        let pageCount = CGImageSourceGetCount(imageSource)
        guard pageCount > 0 else {
            throw SearchablePDFError.imageDecodeFailed(sourceURL)
        }

        let tempURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tmp.pdf")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var initialBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdfContext = CGContext(tempURL as CFURL, mediaBox: &initialBox, nil) else {
            throw SearchablePDFError.pdfCreationFailed(destinationURL)
        }

        var pageTexts: [String] = []

        for index in 0..<pageCount {
            guard let cgImage = createOrientedImage(from: imageSource, index: index) else {
                throw SearchablePDFError.imageDecodeFailed(sourceURL)
            }
            let dpi = imageDPI(from: imageSource, index: index)
            let pointSize = CGSize(
                width: CGFloat(cgImage.width) * 72.0 / dpi.width,
                height: CGFloat(cgImage.height) * 72.0 / dpi.height
            )
            let pageBounds = CGRect(origin: .zero, size: pointSize)

            let ocrResult = try await VisionOCRService.recognizeText(in: cgImage)
            if !ocrResult.fullText.isEmpty {
                pageTexts.append(ocrResult.fullText)
            }

            var mediaBox = pageBounds
            let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size) as CFData
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: boxData]

            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.draw(cgImage, in: pageBounds)
            drawInvisibleOCRText(ocrResult.lines, in: pdfContext, pageBounds: pageBounds)
            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()

        try PDFMetadataEngine.writeMetadata(metadata, to: tempURL)
        try replaceFileAtomically(from: tempURL, to: destinationURL)

        return PreparedPDFResult(
            ocrText: pageTexts.joined(separator: "\n\n"),
            ocrSource: .visionAuto,
            isSignedContainer: false
        )
    }

    /// Processes an input PDF (running Vision OCR when pages lack text or have sparse partial text,
    /// or when `forceOCR` is true, and encapsulating digitally signed PDFs cleanly).
    public static func preparePDF(
        sourceURL: URL,
        destinationURL: URL,
        metadata: DocumentMetadata,
        forceOCR: Bool = false
    ) async throws -> PreparedPDFResult {
        let isSigned = PDFMetadataEngine.isSignedPDF(url: sourceURL)
        let alreadyEncapsulated = PDFMetadataEngine.hasEmbeddedOriginal(url: sourceURL)
        let originalSignedData: Data? = if isSigned && !alreadyEncapsulated {
            try Data(contentsOf: sourceURL)
        } else if alreadyEncapsulated {
            PDFMetadataEngine.readEmbeddedOriginalData(from: sourceURL)
        } else {
            nil
        }

        guard let pdfDoc = PDFDocument(url: sourceURL), pdfDoc.pageCount > 0 else {
            throw SearchablePDFError.pdfRenderFailed(sourceURL)
        }

        let pageNeedsOCRFlags = (0..<pdfDoc.pageCount).map { idx -> Bool in
            guard let page = pdfDoc.page(at: idx) else { return true }
            return forceOCR || VisionOCRService.pageNeedsOCR(page)
        }
        let anyNeedsOCR = pageNeedsOCRFlags.contains(true)

        // Fast lossless path: unsigned digital PDF where all pages already have sufficient text.
        if !anyNeedsOCR && originalSignedData == nil {
            if sourceURL.standardizedFileURL != destinationURL.standardizedFileURL {
                try copyAtomically(from: sourceURL, to: destinationURL)
            }
            try PDFMetadataEngine.writeMetadata(metadata, to: destinationURL)
            let fullText = extractText(from: pdfDoc)
            return PreparedPDFResult(
                ocrText: fullText,
                ocrSource: .nativePDF,
                isSignedContainer: false
            )
        }

        // Rebuild path: either OCR is needed on one or more pages, or we are encapsulating a signed PDF.
        let tempURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).tmp.pdf")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var initialBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdfContext = CGContext(tempURL as CFURL, mediaBox: &initialBox, nil) else {
            throw SearchablePDFError.pdfCreationFailed(destinationURL)
        }

        var pageTexts: [String] = []

        for index in 0..<pdfDoc.pageCount {
            guard let page = pdfDoc.page(at: index),
                  let pageRef = page.pageRef else {
                continue
            }
            let cropBounds = page.bounds(for: .cropBox)
            let rotation = ((page.rotation % 360) + 360) % 360
            let uprightSize = (rotation == 90 || rotation == 270)
                ? CGSize(width: cropBounds.height, height: cropBounds.width)
                : cropBounds.size
            let pageBounds = CGRect(origin: .zero, size: uprightSize)
            let pageTransform = page.transform(for: .cropBox)

            var mediaBox = pageBounds
            let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size) as CFData
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: boxData]

            pdfContext.beginPDFPage(pageInfo as CFDictionary)

            if pageNeedsOCRFlags[index] {
                guard let raster = renderPage(page, uprightSize: uprightSize, dpi: 240.0) else {
                    pdfContext.endPDFPage()
                    throw SearchablePDFError.pdfRenderFailed(sourceURL)
                }
                let ocrResult = try await VisionOCRService.recognizeText(in: raster)
                if !ocrResult.fullText.isEmpty {
                    pageTexts.append(ocrResult.fullText)
                }
                // Draw vector/original PDF page upright, then overlay invisible OCR text at matching coordinates.
                pdfContext.saveGState()
                pdfContext.concatenate(pageTransform)
                pdfContext.drawPDFPage(pageRef)
                pdfContext.restoreGState()

                drawInvisibleOCRText(ocrResult.lines, in: pdfContext, pageBounds: pageBounds)
            } else {
                // Draw original page upright (preserving embedded text when not forcing OCR).
                pdfContext.saveGState()
                pdfContext.concatenate(pageTransform)
                pdfContext.drawPDFPage(pageRef)
                pdfContext.restoreGState()
                if let pageStr = page.string?.trimmingCharacters(in: .whitespacesAndNewlines), !pageStr.isEmpty {
                    pageTexts.append(pageStr)
                }
            }

            pdfContext.endPDFPage()
        }

        pdfContext.closePDF()

        try PDFMetadataEngine.writeMetadata(
            metadata,
            to: tempURL,
            embeddedOriginalPDFData: originalSignedData
        )
        try replaceFileAtomically(from: tempURL, to: destinationURL)

        let sourceKind: OCRSource = forceOCR ? .visionForced : (anyNeedsOCR ? .visionAuto : .nativePDF)
        return PreparedPDFResult(
            ocrText: pageTexts.joined(separator: "\n\n"),
            ocrSource: sourceKind,
            isSignedContainer: originalSignedData != nil
        )
    }

    /// Strips any Paper Trail invisible OCR layer by re-drawing pages from the visual raster/page stream
    /// without invisible OCR text, or clears OCR text for fresh re-OCR.
    public static func resetOCR(at url: URL, metadata: DocumentMetadata) throws -> String {
        guard let pdfDoc = PDFDocument(url: url), pdfDoc.pageCount > 0 else {
            throw SearchablePDFError.pdfRenderFailed(url)
        }
        let embeddedOriginal = PDFMetadataEngine.readEmbeddedOriginalData(from: url)

        let tempURL = url.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).reset.pdf")
        defer { try? FileManager.default.removeItem(at: tempURL) }

        var initialBox = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let pdfContext = CGContext(tempURL as CFURL, mediaBox: &initialBox, nil) else {
            throw SearchablePDFError.pdfCreationFailed(url)
        }

        for index in 0..<pdfDoc.pageCount {
            guard let page = pdfDoc.page(at: index) else { continue }
            let cropBounds = page.bounds(for: .cropBox)
            let rotation = ((page.rotation % 360) + 360) % 360
            let uprightSize = (rotation == 90 || rotation == 270)
                ? CGSize(width: cropBounds.height, height: cropBounds.width)
                : cropBounds.size
            let pageBounds = CGRect(origin: .zero, size: uprightSize)

            guard let raster = renderPage(page, uprightSize: uprightSize, dpi: 200.0) else {
                continue
            }

            var mediaBox = pageBounds
            let boxData = Data(bytes: &mediaBox, count: MemoryLayout<CGRect>.size) as CFData
            let pageInfo: [CFString: Any] = [kCGPDFContextMediaBox: boxData]

            pdfContext.beginPDFPage(pageInfo as CFDictionary)
            pdfContext.draw(raster, in: pageBounds)
            pdfContext.endPDFPage()
        }
        pdfContext.closePDF()

        try PDFMetadataEngine.writeMetadata(
            metadata,
            to: tempURL,
            embeddedOriginalPDFData: embeddedOriginal
        )
        try replaceFileAtomically(from: tempURL, to: url)
        return ""
    }

    public static func extractText(from pdfDocument: PDFDocument) -> String {
        (0..<pdfDocument.pageCount)
            .compactMap { pdfDocument.page(at: $0)?.string?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    // MARK: - CoreGraphics & CoreText Helpers

    private static func drawInvisibleOCRText(
        _ lines: [OCRLine],
        in context: CGContext,
        pageBounds: CGRect
    ) {
        guard !lines.isEmpty else { return }
        context.saveGState()
        context.setTextDrawingMode(.invisible)

        for ocrLine in lines {
            guard !ocrLine.text.isEmpty else { continue }
            let box = ocrLine.boundingBox
            let rect = CGRect(
                x: box.origin.x * pageBounds.width,
                y: box.origin.y * pageBounds.height,
                width: max(box.size.width * pageBounds.width, 1),
                height: max(box.size.height * pageBounds.height, 4)
            )

            let fontSize = max(rect.height * 0.85, 4.0)
            let font = CTFontCreateWithName("Helvetica" as CFString, fontSize, nil)
            let attributes: [CFString: Any] = [
                kCTFontAttributeName: font
            ]
            guard let attrStr = CFAttributedStringCreate(
                kCFAllocatorDefault,
                ocrLine.text as CFString,
                attributes as CFDictionary
            ) else { continue }
            let ctLine = CTLineCreateWithAttributedString(attrStr)

            var ascent: CGFloat = 0
            var descent: CGFloat = 0
            var leading: CGFloat = 0
            let typographicWidth = CTLineGetTypographicBounds(ctLine, &ascent, &descent, &leading)
            let glyphHeight = max(ascent + descent, 1.0)
            let scaleY = rect.height / glyphHeight
            let scaleX = typographicWidth > 0 ? (rect.width / CGFloat(typographicWidth)) : 1.0
            let baselineY = rect.minY + (descent * scaleY)

            context.saveGState()
            // Set translation and scale together in textMatrix (setting textPosition separately
            // gets overwritten when textMatrix is subsequently assigned).
            context.textMatrix = CGAffineTransform(translationX: rect.minX, y: baselineY)
                .scaledBy(x: scaleX, y: scaleY)
            CTLineDraw(ctLine, context)
            context.restoreGState()
        }

        context.restoreGState()
    }

    private static func renderPage(_ page: PDFPage, uprightSize: CGSize, dpi: CGFloat) -> CGImage? {
        let rawScale = dpi / 72.0
        let maxSide = max(uprightSize.width, uprightSize.height)
        let maxAllowedScale = maxSide > 0 ? (VisionOCRService.maxOCRPixelDimension / maxSide) : rawScale
        let scale = min(rawScale, maxAllowedScale)

        let width = max(Int((uprightSize.width * scale).rounded()), 1)
        let height = max(Int((uprightSize.height * scale).rounded()), 1)

        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else {
            return nil
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.scaleBy(x: scale, y: scale)
        ctx.concatenate(page.transform(for: .cropBox))
        if let pageRef = page.pageRef {
            ctx.drawPDFPage(pageRef)
        }
        return ctx.makeImage()
    }

    private static func createOrientedImage(from source: CGImageSource, index: Int) -> CGImage? {
        guard let rawImage = CGImageSourceCreateImageAtIndex(source, index, nil) else {
            return nil
        }
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let rawOrientation = props?[kCGImagePropertyOrientation] as? UInt32 ?? 1
        guard rawOrientation != 1,
              let orientation = CGImagePropertyOrientation(rawValue: rawOrientation) else {
            return rawImage
        }

        let w = rawImage.width
        let h = rawImage.height
        let swapped = [.left, .right, .leftMirrored, .rightMirrored].contains(orientation)
        let targetW = swapped ? h : w
        let targetH = swapped ? w : h

        guard let colorSpace = rawImage.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: targetW,
                height: targetH,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            return rawImage
        }

        var transform = CGAffineTransform.identity
        switch orientation {
        case .down, .downMirrored:
            transform = transform.translatedBy(x: CGFloat(targetW), y: CGFloat(targetH)).rotated(by: .pi)
        case .left, .leftMirrored:
            transform = transform.translatedBy(x: CGFloat(targetW), y: 0).rotated(by: .pi / 2)
        case .right, .rightMirrored:
            transform = transform.translatedBy(x: 0, y: CGFloat(targetH)).rotated(by: -.pi / 2)
        default:
            break
        }
        if [.upMirrored, .downMirrored].contains(orientation) {
            transform = transform.translatedBy(x: CGFloat(targetW), y: 0).scaledBy(x: -1, y: 1)
        } else if [.leftMirrored, .rightMirrored].contains(orientation) {
            transform = transform.translatedBy(x: CGFloat(targetH), y: 0).scaledBy(x: -1, y: 1)
        }

        ctx.concatenate(transform)
        ctx.draw(rawImage, in: CGRect(x: 0, y: 0, width: w, height: h))
        return ctx.makeImage() ?? rawImage
    }

    private static func imageDPI(from source: CGImageSource, index: Int) -> CGSize {
        let props = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any]
        let dpiW = (props?[kCGImagePropertyDPIWidth] as? Double) ?? 72.0
        let dpiH = (props?[kCGImagePropertyDPIHeight] as? Double) ?? 72.0
        return CGSize(
            width: dpiW > 10 ? dpiW : 72.0,
            height: dpiH > 10 ? dpiH : 72.0
        )
    }

    private static func copyAtomically(from src: URL, to dst: URL) throws {
        let dir = dst.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let temp = dir.appendingPathComponent(".\(UUID().uuidString).copy.pdf")
        if FileManager.default.fileExists(atPath: temp.path) {
            try FileManager.default.removeItem(at: temp)
        }
        try FileManager.default.copyItem(at: src, to: temp)
        try replaceFileAtomically(from: temp, to: dst)
    }

    private static func replaceFileAtomically(from tempURL: URL, to destinationURL: URL) throws {
        let dir = destinationURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: destinationURL.path) {
            _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: tempURL)
        } else {
            try FileManager.default.moveItem(at: tempURL, to: destinationURL)
        }
    }
}

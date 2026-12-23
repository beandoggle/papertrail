import CoreGraphics
import CoreText
import Foundation
import ImageIO
@testable import PaperTrailCore
import PDFKit
import UniformTypeIdentifiers
import XCTest

final class OCRAndOrganizerTests: XCTestCase {
    func testImageToSearchablePDFAndEndToEndImportWithDuplicateFlag() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let libraryDir = tempDir.appendingPathComponent("Library")
        let inboxDir = tempDir.appendingPathComponent("Inbox")
        try FileManager.default.createDirectory(at: libraryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: inboxDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let receiptPNG = inboxDir.appendingPathComponent("costco_scan.png")
        try renderTestReceiptPNG(to: receiptPNG)

        let library = try PaperTrailLibrary(rootURL: libraryDir)

        // First import (Copy)
        let summary1 = await library.importFiles([receiptPNG], moveSource: false)
        XCTAssertTrue(summary1.failures.isEmpty, "Failures: \(summary1.failures)")
        XCTAssertEqual(summary1.importedRecords.count, 1)
        XCTAssertTrue(summary1.duplicates.isEmpty)

        let firstRecord = try XCTUnwrap(summary1.importedRecords.first)
        XCTAssertTrue(firstRecord.ocrText.uppercased().contains("COSTCO"))
        XCTAssertEqual(firstRecord.metadata.reviewStatus, .needsReview)

        // Verify searchable text is embedded inside the generated PDF file itself
        let filedURL = libraryDir.appendingPathComponent(firstRecord.relativePath)
        let pdfDoc = try XCTUnwrap(PDFDocument(url: filedURL))
        let page = try XCTUnwrap(pdfDoc.page(at: 0))
        let pdfEmbeddedText = page.string ?? ""
        XCTAssertTrue(pdfEmbeddedText.uppercased().contains("COSTCO"))

        // Verify invisible OCR text is selectable at the actual visual coordinates (not piled at (0, 0))
        let costcoSel = try XCTUnwrap(pdfDoc.findString("COSTCO", withOptions: .caseInsensitive).first)
        let totalSel = try XCTUnwrap(pdfDoc.findString("60.26", withOptions: .caseInsensitive).first)
        let costcoBounds = costcoSel.bounds(for: page)
        let totalBounds = totalSel.bounds(for: page)
        XCTAssertGreaterThan(costcoBounds.minY, 700)
        XCTAssertGreaterThan(costcoBounds.minY, totalBounds.minY + 200)

        // User corrects metadata -> moves file + saves exemplar for AI memory
        let correctedMeta = DocumentMetadata(
            documentType: "Receipts",
            authorOrSource: "Costco",
            title: "Costco Sunnyvale",
            dateISO: "2026-12-23",
            description: "Costco warehouse receipt totaling $60.26",
            reviewStatus: .reviewed
        )
        let movedRecord = try await library.updateMetadata(
            for: firstRecord.relativePath,
            updatedMetadata: correctedMeta,
            saveCorrectionExemplar: true
        )
        XCTAssertEqual(movedRecord.relativePath, "Receipts/Costco/2026-12-23 Costco Sunnyvale.pdf")
        XCTAssertTrue(FileManager.default.fileExists(atPath: libraryDir.appendingPathComponent(movedRecord.relativePath).path))

        // Import an exact PDF duplicate -> should still import, flag duplicate & Needs Review, and report in summary
        let dupSourcePDF = inboxDir.appendingPathComponent("duplicate_copy.pdf")
        try FileManager.default.copyItem(at: libraryDir.appendingPathComponent(movedRecord.relativePath), to: dupSourcePDF)

        let summary2 = await library.importFiles([dupSourcePDF], moveSource: false)
        XCTAssertEqual(summary2.importedRecords.count, 1)
        XCTAssertEqual(summary2.duplicates.count, 1)
        XCTAssertEqual(summary2.duplicates.first?.metadata.reviewStatus, .needsReview)
        XCTAssertEqual(summary2.duplicates.first?.isDuplicateFlagged, true)
    }

    func testPartialTextPDFHeuristicAndForceResetOCR() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        // Create a PDF containing a raster image + tiny watermark text (< 80 chars)
        let partialPDF = tempDir.appendingPathComponent("partial_scan.pdf")
        let pngURL = tempDir.appendingPathComponent("receipt.png")
        try renderTestReceiptPNG(to: pngURL)

        guard let imgSource = CGImageSourceCreateWithURL(pngURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(imgSource, 0, nil) else {
            XCTFail("Failed to load test PNG")
            return
        }

        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(partialPDF as CFURL, mediaBox: &box, nil) else {
            XCTFail("Failed to create PDF context")
            return
        }
        ctx.beginPDFPage(nil)
        ctx.draw(cgImage, in: CGRect(x: 50, y: 120, width: 500, height: 600))
        // Small watermark footer (< 80 chars) that would fool Preview.app into skipping OCR
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        let attr = CFAttributedStringCreate(kCFAllocatorDefault, "Page 1" as CFString, [kCTFontAttributeName: font] as CFDictionary)!
        let line = CTLineCreateWithAttributedString(attr)
        ctx.textPosition = CGPoint(x: 40, y: 30)
        CTLineDraw(line, ctx)
        ctx.endPDFPage()
        ctx.closePDF()

        let doc = try XCTUnwrap(PDFDocument(url: partialPDF))
        let page = try XCTUnwrap(doc.page(at: 0))
        XCTAssertTrue(VisionOCRService.pageNeedsOCR(page))

        let library = try PaperTrailLibrary(rootURL: tempDir.appendingPathComponent("Lib"))
        let summary = await library.importFiles([partialPDF], moveSource: false)
        let imported = try XCTUnwrap(summary.importedRecords.first)
        XCTAssertTrue(imported.ocrText.uppercased().contains("COSTCO"))

        // Reset OCR clears text; Force OCR restores it
        let reset = try await library.resetOCR(for: imported.relativePath)
        XCTAssertTrue(reset.ocrText.isEmpty)
        XCTAssertEqual(reset.ocrSource, .reset)

        let forced = try await library.forceOCR(for: imported.relativePath)
        XCTAssertTrue(forced.ocrText.uppercased().contains("COSTCO"))
        XCTAssertEqual(forced.ocrSource, .visionForced)
    }

    func testOversizedScannerMediaBoxPDFDoesNotFailOCR() async throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pngURL = tempDir.appendingPathComponent("receipt.png")
        try renderTestReceiptPNG(to: pngURL)
        guard let imgSource = CGImageSourceCreateWithURL(pngURL as CFURL, nil),
              let cgImage = CGImageSourceCreateImageAtIndex(imgSource, 0, nil) else {
            XCTFail("Failed to load test PNG")
            return
        }

        // Simulate a 300-DPI scanner PDF that wrote pixel dimensions as PDF points (2550 x 3300).
        let hugePDF = tempDir.appendingPathComponent("scanner_huge_mediabox.pdf")
        var hugeBox = CGRect(x: 0, y: 0, width: 2550, height: 3300)
        guard let ctx = CGContext(hugePDF as CFURL, mediaBox: &hugeBox, nil) else {
            XCTFail("Failed to create PDF context")
            return
        }
        ctx.beginPDFPage(nil)
        ctx.draw(cgImage, in: hugeBox)
        ctx.endPDFPage()
        ctx.closePDF()

        let library = try PaperTrailLibrary(rootURL: tempDir.appendingPathComponent("Lib"))
        let summary = await library.importFiles([hugePDF], moveSource: false)
        XCTAssertTrue(summary.failures.isEmpty, "Failures: \(summary.failures)")
        let imported = try XCTUnwrap(summary.importedRecords.first)
        XCTAssertTrue(imported.ocrText.uppercased().contains("COSTCO"))
    }

    private func renderTestReceiptPNG(to url: URL) throws {
        let width = 800
        let height = 1000
        guard let colorSpace = CGColorSpace(name: CGColorSpace.sRGB),
              let ctx = CGContext(
                data: nil,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: 0,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
              ) else {
            XCTFail("Could not create bitmap context")
            return
        }

        ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))

        let lines = [
            "COSTCO WHOLESALE #423",
            "150 LAWRENCE STATION RD",
            "SUNNYVALE, CA 94086",
            "DATE: 12/23/2026",
            "KS PAPER TOWELS   19.99",
            "KIRKLAND OIL      24.99",
            "TOTAL             60.26"
        ]
        let font = CTFontCreateWithName("Helvetica-Bold" as CFString, 32, nil)
        let attrs: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: CGColor(red: 0, green: 0, blue: 0, alpha: 1)
        ]

        var y: CGFloat = 860
        for text in lines {
            let attrStr = CFAttributedStringCreate(kCFAllocatorDefault, text as CFString, attrs as CFDictionary)!
            let ctLine = CTLineCreateWithAttributedString(attrStr)
            ctx.textPosition = CGPoint(x: 60, y: y)
            CTLineDraw(ctLine, ctx)
            y -= 75
        }

        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            XCTFail("Failed to encode PNG")
            return
        }
        CGImageDestinationAddImage(dest, image, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
    }
}

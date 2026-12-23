import CoreGraphics
import Foundation
@testable import PaperTrailCore
import PDFKit
import XCTest

final class XMPAndPDFTests: XCTestCase {
    func testXMPSerializeAndParseRoundTrip() throws {
        let meta = DocumentMetadata(
            documentType: "Receipts",
            authorOrSource: "AT&T Mobility",
            title: "Costco <Sunnyvale> & Wireless",
            dateISO: "2026-12-23",
            description: "Monthly bill & warehouse receipt summary.",
            reviewStatus: .reviewed
        )

        let data = XMPSerializer.serialize(meta)
        let parsed = try XCTUnwrap(XMPSerializer.parse(data))

        XCTAssertEqual(parsed.documentType, "Receipts")
        XCTAssertEqual(parsed.authorOrSource, "AT&T Mobility")
        XCTAssertEqual(parsed.title, "Costco <Sunnyvale> & Wireless")
        XCTAssertEqual(parsed.dateISO, "2026-12-23")
        XCTAssertEqual(parsed.description, "Monthly bill & warehouse receipt summary.")
        XCTAssertEqual(parsed.reviewStatus, .reviewed)
    }

    func testLosslessIncrementalXMPWriteAndUpdate() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let pdfURL = tempDir.appendingPathComponent("sample.pdf")
        try createSimplePDF(at: pdfURL, text: "GEICO POLICY DECLARATIONS")

        let firstMeta = DocumentMetadata(
            documentType: "Documents",
            authorOrSource: "Geico",
            title: "Policy",
            dateISO: "2026-12-01",
            description: "Auto insurance policy declarations.",
            reviewStatus: .needsReview
        )
        try PDFMetadataEngine.writeMetadata(firstMeta, to: pdfURL)

        let read1 = try XCTUnwrap(PDFMetadataEngine.readMetadata(from: pdfURL))
        XCTAssertEqual(read1.documentType, "Documents")
        XCTAssertEqual(read1.authorOrSource, "Geico")
        XCTAssertEqual(read1.title, "Policy")
        XCTAssertEqual(read1.reviewStatus, .needsReview)

        // Update XMP a second time and verify existing page content remains intact.
        var secondMeta = read1
        secondMeta.reviewStatus = .reviewed
        secondMeta.title = "Auto Policy Renewal"
        try PDFMetadataEngine.writeMetadata(secondMeta, to: pdfURL)

        let read2 = try XCTUnwrap(PDFMetadataEngine.readMetadata(from: pdfURL))
        XCTAssertEqual(read2.title, "Auto Policy Renewal")
        XCTAssertEqual(read2.reviewStatus, .reviewed)

        let pdfDoc = try XCTUnwrap(PDFDocument(url: pdfURL))
        XCTAssertEqual(pdfDoc.pageCount, 1)
    }

    func testEmbeddedSignedOriginalRoundTrip() throws {
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let originalURL = tempDir.appendingPathComponent("signed_original.pdf")
        try createSimplePDF(at: originalURL, text: "IRS FORM W-2")
        let originalBytes = try Data(contentsOf: originalURL)

        let containerURL = tempDir.appendingPathComponent("container.pdf")
        try createSimplePDF(at: containerURL, text: "IRS FORM W-2")

        let meta = DocumentMetadata(
            documentType: "Documents",
            authorOrSource: "IRS",
            title: "W-2 Form",
            dateISO: "2026-02-04",
            description: "2025 W-2 Wage and Tax Statement",
            reviewStatus: .reviewed
        )

        try PDFMetadataEngine.writeMetadata(meta, to: containerURL, embeddedOriginalPDFData: originalBytes)

        XCTAssertTrue(PDFMetadataEngine.hasEmbeddedOriginal(url: containerURL))
        let extractedURL = tempDir.appendingPathComponent("extracted.pdf")
        try PDFMetadataEngine.extractEmbeddedOriginal(from: containerURL, to: extractedURL)
        let extractedBytes = try Data(contentsOf: extractedURL)
        XCTAssertEqual(extractedBytes, originalBytes)
    }

    private func createSimplePDF(at url: URL, text: String) throws {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        guard let ctx = CGContext(url as CFURL, mediaBox: &box, nil) else {
            XCTFail("Failed to create CGContext")
            return
        }
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 0.95, green: 0.95, blue: 0.95, alpha: 1))
        ctx.fill(CGRect(x: 40, y: 700, width: 300, height: 40))
        ctx.endPDFPage()
        ctx.closePDF()
    }
}

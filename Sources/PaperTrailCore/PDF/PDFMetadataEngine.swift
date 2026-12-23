import Compression
import CoreGraphics
import Foundation
import PDFKit

public enum PDFMetadataError: Error, LocalizedError {
    case unreadablePDF(URL)
    case encryptedPDF(URL)
    case malformedPDFStructure(String)
    case embeddedOriginalNotFound(URL)

    public var errorDescription: String? {
        switch self {
        case .unreadablePDF(let url):
            return "Could not open PDF at \(url.lastPathComponent)."
        case .encryptedPDF(let url):
            return "PDF at \(url.lastPathComponent) is password-protected or encrypted."
        case .malformedPDFStructure(let reason):
            return "Unable to update PDF structure: \(reason)"
        case .embeddedOriginalNotFound(let url):
            return "No embedded signed original PDF was found in \(url.lastPathComponent)."
        }
    }
}

/// Reads and writes PDF XMP metadata, Info dictionary mirrors, digital signature detection,
/// and `/EmbeddedFiles` original-PDF encapsulation using CoreGraphics + lossless incremental updates.
public enum PDFMetadataEngine {
    public static let embeddedOriginalFilename = "PaperTrail_Original_Signed.pdf"

    // MARK: - Reading Metadata & Signatures

    /// Reads authoritative XMP metadata from a PDF's `/Metadata` stream, falling back to PDF Info attributes.
    public static func readMetadata(from url: URL) -> DocumentMetadata? {
        if let xmpData = readRawXMPData(from: url),
           let parsed = XMPSerializer.parse(xmpData) {
            return parsed
        }

        // Fallback: legacy PDF Info dictionary via PDFKit.
        guard let doc = PDFDocument(url: url) else { return nil }
        let attrs = doc.documentAttributes ?? [:]
        let title = attrs[PDFDocumentAttribute.titleAttribute] as? String ?? ""
        let author = attrs[PDFDocumentAttribute.authorAttribute] as? String ?? ""
        let subject = attrs[PDFDocumentAttribute.subjectAttribute] as? String ?? ""
        let keywords = (attrs[PDFDocumentAttribute.keywordsAttribute] as? [String])?.first
        let creationDate = attrs[PDFDocumentAttribute.creationDateAttribute] as? Date

        if title.isEmpty && author.isEmpty && subject.isEmpty && keywords == nil && creationDate == nil {
            return nil
        }

        return DocumentMetadata(
            documentType: keywords ?? (subject.isEmpty ? "Documents" : subject),
            authorOrSource: author.isEmpty ? "Unknown" : author,
            title: title,
            dateISO: creationDate.map { DocumentMetadata.isoString(from: $0) } ?? DocumentMetadata.todayISO(),
            description: subject,
            reviewStatus: .needsReview
        )
    }

    public static func readRawXMPData(from url: URL) -> Data? {
        guard let cgPDF = CGPDFDocument(url as CFURL),
              let catalog = cgPDF.catalog else {
            return nil
        }
        var stream: CGPDFStreamRef?
        guard CGPDFDictionaryGetStream(catalog, "Metadata", &stream), let stream else {
            return nil
        }
        var format: CGPDFDataFormat = .raw
        return CGPDFStreamCopyData(stream, &format) as Data?
    }

    /// Detects whether a PDF contains cryptographic signature fields (`/FT /Sig`, `/V` signature dict, or `/Perms`).
    public static func isSignedPDF(url: URL) -> Bool {
        guard let cgPDF = CGPDFDocument(url as CFURL),
              let catalog = cgPDF.catalog else {
            return false
        }

        var perms: CGPDFDictionaryRef?
        if CGPDFDictionaryGetDictionary(catalog, "Perms", &perms), perms != nil {
            return true
        }

        var acroForm: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "AcroForm", &acroForm), let acroForm else {
            return false
        }

        var sigFlags: CGPDFInteger = 0
        if CGPDFDictionaryGetInteger(acroForm, "SigFlags", &sigFlags), (sigFlags & 1) != 0 {
            return true
        }

        var fields: CGPDFArrayRef?
        guard CGPDFDictionaryGetArray(acroForm, "Fields", &fields), let fields else {
            return false
        }
        return containsSignatureField(in: fields)
    }

    private static func containsSignatureField(in array: CGPDFArrayRef) -> Bool {
        let count = CGPDFArrayGetCount(array)
        for index in 0..<count {
            var fieldDict: CGPDFDictionaryRef?
            guard CGPDFArrayGetDictionary(array, index, &fieldDict), let fieldDict else { continue }

            var ftPtr: UnsafePointer<Int8>?
            if CGPDFDictionaryGetName(fieldDict, "FT", &ftPtr), let ftPtr,
               String(cString: ftPtr) == "Sig" {
                return true
            }

            var valueDict: CGPDFDictionaryRef?
            if CGPDFDictionaryGetDictionary(fieldDict, "V", &valueDict), let valueDict {
                var typePtr: UnsafePointer<Int8>?
                if CGPDFDictionaryGetName(valueDict, "Type", &typePtr), let typePtr,
                   String(cString: typePtr) == "Sig" {
                    return true
                }
            }

            var kids: CGPDFArrayRef?
            if CGPDFDictionaryGetArray(fieldDict, "Kids", &kids), let kids,
               containsSignatureField(in: kids) {
                return true
            }
        }
        return false
    }

    // MARK: - Embedded Original Signed PDF

    public static func hasEmbeddedOriginal(url: URL) -> Bool {
        readEmbeddedOriginalData(from: url) != nil
    }

    public static func extractEmbeddedOriginal(from url: URL, to destinationURL: URL) throws {
        guard let data = readEmbeddedOriginalData(from: url) else {
            throw PDFMetadataError.embeddedOriginalNotFound(url)
        }
        try data.write(to: destinationURL, options: .atomic)
    }

    public static func readEmbeddedOriginalData(from url: URL) -> Data? {
        guard let cgPDF = CGPDFDocument(url as CFURL),
              let catalog = cgPDF.catalog else {
            return nil
        }

        var namesDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(catalog, "Names", &namesDict), let namesDict else {
            return nil
        }

        var embeddedFilesDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(namesDict, "EmbeddedFiles", &embeddedFilesDict), let embeddedFilesDict else {
            return nil
        }

        return findEmbeddedFileStream(in: embeddedFilesDict)
    }

    private static func findEmbeddedFileStream(in nameTreeNode: CGPDFDictionaryRef) -> Data? {
        var namesArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(nameTreeNode, "Names", &namesArray), let namesArray {
            let count = CGPDFArrayGetCount(namesArray)
            var fallbackData: Data?
            var i = 0
            while i + 1 < count {
                var nameStr: CGPDFStringRef?
                var fileSpec: CGPDFDictionaryRef?
                _ = CGPDFArrayGetString(namesArray, i, &nameStr)
                _ = CGPDFArrayGetDictionary(namesArray, i + 1, &fileSpec)

                if let fileSpec, let streamData = extractFileSpecStream(fileSpec) {
                    let name = nameStr.flatMap { CGPDFStringCopyTextString($0) as String? } ?? ""
                    if name == embeddedOriginalFilename {
                        return streamData
                    }
                    if fallbackData == nil && name.lowercased().hasSuffix(".pdf") {
                        fallbackData = streamData
                    }
                }
                i += 2
            }
            if let fallbackData { return fallbackData }
        }

        var kidsArray: CGPDFArrayRef?
        if CGPDFDictionaryGetArray(nameTreeNode, "Kids", &kidsArray), let kidsArray {
            let count = CGPDFArrayGetCount(kidsArray)
            for idx in 0..<count {
                var kidNode: CGPDFDictionaryRef?
                if CGPDFArrayGetDictionary(kidsArray, idx, &kidNode), let kidNode,
                   let found = findEmbeddedFileStream(in: kidNode) {
                    return found
                }
            }
        }
        return nil
    }

    private static func extractFileSpecStream(_ fileSpec: CGPDFDictionaryRef) -> Data? {
        var efDict: CGPDFDictionaryRef?
        guard CGPDFDictionaryGetDictionary(fileSpec, "EF", &efDict), let efDict else {
            return nil
        }
        var stream: CGPDFStreamRef?
        if CGPDFDictionaryGetStream(efDict, "F", &stream), let stream {
            var format: CGPDFDataFormat = .raw
            return CGPDFStreamCopyData(stream, &format) as Data?
        }
        if CGPDFDictionaryGetStream(efDict, "UF", &stream), let stream {
            var format: CGPDFDataFormat = .raw
            return CGPDFStreamCopyData(stream, &format) as Data?
        }
        return nil
    }

    // MARK: - Lossless XMP & Info Incremental Writing

    /// Updates `/Metadata` (XMP) and `/Info` on an existing PDF via a lossless incremental PDF update.
    /// Optionally embeds `embeddedOriginalPDFData` inside `/Names /EmbeddedFiles` for signed PDF containers.
    public static func writeMetadata(
        _ metadata: DocumentMetadata,
        to url: URL,
        embeddedOriginalPDFData: Data? = nil
    ) throws {
        var stampedMetadata = metadata
        stampedMetadata.metadataDateISO = DocumentMetadata.timestampISO()

        let originalData = try Data(contentsOf: url)
        guard let cgPDF = CGPDFDocument(url as CFURL) else {
            throw PDFMetadataError.unreadablePDF(url)
        }
        if cgPDF.isEncrypted {
            throw PDFMetadataError.encryptedPDF(url)
        }

        let updatedData = try appendIncrementalUpdate(
            to: originalData,
            metadata: stampedMetadata,
            embeddedOriginalPDFData: embeddedOriginalPDFData
        )
        try updatedData.write(to: url, options: .atomic)
    }

    private struct TrailerInfo {
        let prevStartXref: Int
        let size: Int
        let rootObjNum: Int
        let rootGenNum: Int
        let infoObjNum: Int?
        let usesXRefStream: Bool
    }

    private static func appendIncrementalUpdate(
        to pdfData: Data,
        metadata: DocumentMetadata,
        embeddedOriginalPDFData: Data?
    ) throws -> Data {
        let trailer = try parseLastTrailer(in: pdfData)
        let rootDictText = try extractRootDictionaryText(
            from: pdfData,
            rootObjNum: trailer.rootObjNum,
            rootGenNum: trailer.rootGenNum
        )

        var nextObjNum = trailer.size
        func allocateObjectNumber() -> Int {
            defer { nextObjNum += 1 }
            return nextObjNum
        }

        let xmpObjNum = allocateObjectNumber()
        let infoObjNum = allocateObjectNumber()

        var embeddedFileObjNum: Int?
        var fileSpecObjNum: Int?
        var embeddedFilesTreeObjNum: Int?
        var namesDictObjNum: Int?

        if embeddedOriginalPDFData != nil {
            embeddedFileObjNum = allocateObjectNumber()
            fileSpecObjNum = allocateObjectNumber()
            embeddedFilesTreeObjNum = allocateObjectNumber()
            namesDictObjNum = allocateObjectNumber()
        }

        var output = pdfData
        if output.last != 0x0A {
            output.append(0x0A)
        }

        var writtenObjects: [(objNum: Int, gen: Int, offset: Int)] = []

        func appendObject(objNum: Int, gen: Int = 0, body: Data) {
            let offset = output.count
            writtenObjects.append((objNum, gen, offset))
            output.append(Data("\(objNum) \(gen) obj\n".utf8))
            output.append(body)
            if output.last != 0x0A { output.append(0x0A) }
            output.append(Data("endobj\n".utf8))
        }

        // 1. XMP Metadata stream
        let xmpData = XMPSerializer.serialize(metadata)
        let xmpHeader = "<< /Type /Metadata /Subtype /XML /Length \(xmpData.count) >>\nstream\n"
        var xmpBody = Data(xmpHeader.utf8)
        xmpBody.append(xmpData)
        xmpBody.append(Data("\nendstream".utf8))
        appendObject(objNum: xmpObjNum, body: xmpBody)

        // 2. PDF Info dictionary mirror (for legacy readers)
        let infoDict = buildInfoDictionary(metadata)
        appendObject(objNum: infoObjNum, body: Data(infoDict.utf8))

        // 3. Optional Embedded Original Signed PDF objects
        if let originalBytes = embeddedOriginalPDFData,
           let efObj = embeddedFileObjNum,
           let fsObj = fileSpecObjNum,
           let treeObj = embeddedFilesTreeObjNum,
           let namesObj = namesDictObjNum {
            let efHeader = "<< /Type /EmbeddedFile /Subtype /application#2Fpdf /Length \(originalBytes.count) /Params << /Size \(originalBytes.count) >> >>\nstream\n"
            var efBody = Data(efHeader.utf8)
            efBody.append(originalBytes)
            efBody.append(Data("\nendstream".utf8))
            appendObject(objNum: efObj, body: efBody)

            let escapedName = escapePDFString(embeddedOriginalFilename)
            let fsBody = "<< /Type /Filespec /F (\(escapedName)) /UF (\(escapedName)) /Desc (Original cryptographically signed PDF archived by Paper Trail) /EF << /F \(efObj) 0 R /UF \(efObj) 0 R >> >>"
            appendObject(objNum: fsObj, body: Data(fsBody.utf8))

            let treeBody = "<< /Names [ (\(escapedName)) \(fsObj) 0 R ] >>"
            appendObject(objNum: treeObj, body: Data(treeBody.utf8))

            let namesBody = "<< /EmbeddedFiles \(treeObj) 0 R >>"
            appendObject(objNum: namesObj, body: Data(namesBody.utf8))
        }

        // 4. Updated Root Catalog pointing to new /Metadata (and /Names if embedding original)
        var updatedRoot = replaceOrInsertDictionaryEntry(
            in: rootDictText,
            key: "Metadata",
            value: "\(xmpObjNum) 0 R"
        )
        if let namesObj = namesDictObjNum {
            updatedRoot = replaceOrInsertDictionaryEntry(
                in: updatedRoot,
                key: "Names",
                value: "\(namesObj) 0 R"
            )
        }
        appendObject(objNum: trailer.rootObjNum, gen: trailer.rootGenNum, body: Data(updatedRoot.utf8))

        let newSize = nextObjNum

        // 5. Append matching XRef section (classic xref or PDF 1.5+ /Type /XRef stream)
        if trailer.usesXRefStream {
            let xrefStreamObjNum = newSize
            let finalSize = newSize + 1
            let xrefOffset = output.count
            writtenObjects.append((xrefStreamObjNum, 0, xrefOffset))

            let sorted = writtenObjects.sorted { $0.objNum < $1.objNum }
            var indexPairs: [String] = []
            var binaryRows = Data()

            for item in sorted {
                indexPairs.append("\(item.objNum) 1")
                binaryRows.append(0x01) // in-use entry
                var off = UInt32(item.offset).bigEndian
                withUnsafeBytes(of: &off) { binaryRows.append(contentsOf: $0) }
                var gen = UInt16(item.gen).bigEndian
                withUnsafeBytes(of: &gen) { binaryRows.append(contentsOf: $0) }
            }

            let dict = """
            << /Type /XRef /Size \(finalSize) /Prev \(trailer.prevStartXref) /Root \(trailer.rootObjNum) \(trailer.rootGenNum) R /Info \(infoObjNum) 0 R /W [1 4 2] /Index [\(indexPairs.joined(separator: " "))] /Length \(binaryRows.count) >>
            stream
            """
            output.append(Data("\(xrefStreamObjNum) 0 obj\n\(dict)\n".utf8))
            output.append(binaryRows)
            output.append(Data("\nendstream\nendobj\nstartxref\n\(xrefOffset)\n%%EOF\n".utf8))
        } else {
            let xrefOffset = output.count
            var xrefText = "xref\n"
            let sorted = writtenObjects.sorted { $0.objNum < $1.objNum }
            for item in sorted {
                xrefText += "\(item.objNum) 1\n"
                xrefText += String(format: "%010d %05d n \n", item.offset, item.gen)
            }
            xrefText += """
            trailer
            << /Size \(newSize) /Prev \(trailer.prevStartXref) /Root \(trailer.rootObjNum) \(trailer.rootGenNum) R /Info \(infoObjNum) 0 R >>
            startxref
            \(xrefOffset)
            %%EOF
            """
            output.append(Data(xrefText.utf8))
        }

        return output
    }

    // MARK: - Low-Level PDF Parsing Helpers

    private static func parseLastTrailer(in data: Data) throws -> TrailerInfo {
        let tailWindow = min(data.count, 4096)
        let tailData = data.subdata(in: (data.count - tailWindow)..<data.count)
        let tailStr = String(decoding: tailData, as: UTF8.self)

        guard let startXrefRange = tailStr.range(of: "startxref", options: .backwards) else {
            throw PDFMetadataError.malformedPDFStructure("Missing startxref marker.")
        }
        let afterStartXref = tailStr[startXrefRange.upperBound...]
        let numbers = afterStartXref
            .components(separatedBy: CharacterSet.decimalDigits.inverted)
            .filter { !$0.isEmpty }
        guard let firstNum = numbers.first, let prevStartXref = Int(firstNum), prevStartXref < data.count else {
            throw PDFMetadataError.malformedPDFStructure("Invalid startxref offset.")
        }

        let sectionEnd = min(data.count, prevStartXref + 8192)
        let sectionStr = String(decoding: data.subdata(in: prevStartXref..<sectionEnd), as: ISO88591StringEncoding.self)

        // Classic xref table starts with "xref"
        let trimmedSection = sectionStr.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedSection.hasPrefix("xref") {
            let fullTailRange = prevStartXref..<data.count
            let fullTailStr = String(decoding: data.subdata(in: fullTailRange), as: ISO88591StringEncoding.self)
            guard let trailerRange = fullTailStr.range(of: "trailer") else {
                throw PDFMetadataError.malformedPDFStructure("Missing trailer dictionary.")
            }
            let dictText = String(fullTailStr[trailerRange.upperBound...])
            return try parseTrailerDictFields(dictText, prevStartXref: prevStartXref, usesXRefStream: false)
        } else {
            // PDF 1.5+ /Type /XRef stream object at prevStartXref
            return try parseTrailerDictFields(sectionStr, prevStartXref: prevStartXref, usesXRefStream: true)
        }
    }

    private static func parseTrailerDictFields(
        _ text: String,
        prevStartXref: Int,
        usesXRefStream: Bool
    ) throws -> TrailerInfo {
        guard let sizeStr = firstRegexMatch(#"/Size\s+(\d+)"#, in: text),
              let size = Int(sizeStr) else {
            throw PDFMetadataError.malformedPDFStructure("Missing /Size in trailer.")
        }
        guard let rootMatch = firstRegexGroups(#"/Root\s+(\d+)\s+(\d+)\s+R"#, in: text),
              rootMatch.count == 2,
              let rootObj = Int(rootMatch[0]),
              let rootGen = Int(rootMatch[1]) else {
            throw PDFMetadataError.malformedPDFStructure("Missing /Root reference in trailer.")
        }
        let infoObj = firstRegexMatch(#"/Info\s+(\d+)\s+\d+\s+R"#, in: text).flatMap(Int.init)

        return TrailerInfo(
            prevStartXref: prevStartXref,
            size: size,
            rootObjNum: rootObj,
            rootGenNum: rootGen,
            infoObjNum: infoObj,
            usesXRefStream: usesXRefStream
        )
    }

    private static func extractRootDictionaryText(
        from data: Data,
        rootObjNum: Int,
        rootGenNum: Int
    ) throws -> String {
        let latin = String(decoding: data, as: ISO88591StringEncoding.self)
        let pattern = "(?:^|\\r|\\n)\\s*\(rootObjNum)\\s+\(rootGenNum)\\s+obj\\b"
        let regex = try NSRegularExpression(pattern: pattern)
        let matches = regex.matches(in: latin, range: NSRange(latin.startIndex..., in: latin))

        // Prefer the last occurrence in case previous incremental updates already modified Root.
        if let lastMatch = matches.last,
           let swiftRange = Range(lastMatch.range, in: latin) {
            let slice = String(latin[swiftRange.upperBound...])
            if let dict = extractFirstBalancedDictionary(in: slice) {
                return dict
            }
        }

        // Fallback: check compressed /ObjStm streams for rootObjNum.
        if let dictFromObjStm = extractObjectFromObjectStreams(in: data, latin: latin, targetObjNum: rootObjNum) {
            return dictFromObjStm
        }

        throw PDFMetadataError.malformedPDFStructure("Could not locate Root catalog object \(rootObjNum) \(rootGenNum).")
    }

    private static func extractObjectFromObjectStreams(
        in data: Data,
        latin: String,
        targetObjNum: Int
    ) -> String? {
        let pattern = #"(\d+)\s+0\s+obj\b"#
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return nil }
        let matches = regex.matches(in: latin, range: NSRange(latin.startIndex..., in: latin))

        for match in matches.reversed() {
            guard let range = Range(match.range, in: latin) else { continue }
            let afterObj = latin[range.upperBound...]
            guard let dictText = extractFirstBalancedDictionary(in: String(afterObj.prefix(2048))),
                  dictText.contains("/ObjStm") else {
                continue
            }
            guard let firstOffset = firstRegexMatch(#"/First\s+(\d+)"#, in: dictText).flatMap(Int.init),
                  let nCount = firstRegexMatch(#"/N\s+(\d+)"#, in: dictText).flatMap(Int.init),
                  let length = firstRegexMatch(#"/Length\s+(\d+)"#, in: dictText).flatMap(Int.init) else {
                continue
            }

            guard let streamKeyword = afterObj.range(of: "stream") else { continue }
            var streamStartIdx = streamKeyword.upperBound
            if streamStartIdx < afterObj.endIndex && afterObj[streamStartIdx] == "\r" {
                streamStartIdx = afterObj.index(after: streamStartIdx)
            }
            if streamStartIdx < afterObj.endIndex && afterObj[streamStartIdx] == "\n" {
                streamStartIdx = afterObj.index(after: streamStartIdx)
            }

            let byteStart = latin.distance(from: latin.startIndex, to: streamStartIdx)
            guard byteStart + length <= data.count else { continue }
            let rawStream = data.subdata(in: byteStart..<(byteStart + length))

            let decoded: Data
            if dictText.contains("/FlateDecode") {
                guard let inflated = inflateZlib(rawStream) else { continue }
                decoded = inflated
            } else {
                decoded = rawStream
            }

            guard decoded.count > firstOffset else { continue }
            let headerStr = String(decoding: decoded.subdata(in: 0..<firstOffset), as: ISO88591StringEncoding.self)
            let tokens = headerStr.split(whereSeparator: { $0.isWhitespace }).compactMap { Int($0) }
            guard tokens.count >= nCount * 2 else { continue }

            for idx in stride(from: 0, to: nCount * 2, by: 2) {
                if tokens[idx] == targetObjNum {
                    let objRelOffset = firstOffset + tokens[idx + 1]
                    guard objRelOffset < decoded.count else { continue }
                    let objEnd = (idx + 3 < nCount * 2) ? (firstOffset + tokens[idx + 3]) : decoded.count
                    let objSlice = String(
                        decoding: decoded.subdata(in: objRelOffset..<min(objEnd, decoded.count)),
                        as: ISO88591StringEncoding.self
                    )
                    if let foundDict = extractFirstBalancedDictionary(in: objSlice) {
                        return foundDict
                    }
                }
            }
        }
        return nil
    }

    private static func inflateZlib(_ compressed: Data) -> Data? {
        guard compressed.count > 2 else { return nil }
        // Strip 2-byte zlib header so raw deflate works with Compression framework
        let rawDeflate = compressed.subdata(in: 2..<compressed.count)
        let bufferSize = max(compressed.count * 12, 65536)
        let dstBuffer = UnsafeMutablePointer<UInt8>.allocate(capacity: bufferSize)
        defer { dstBuffer.deallocate() }

        let decompressedSize = rawDeflate.withUnsafeBytes { srcPtr -> Int in
            guard let base = srcPtr.bindMemory(to: UInt8.self).baseAddress else { return 0 }
            return compression_decode_buffer(
                dstBuffer,
                bufferSize,
                base,
                rawDeflate.count,
                nil,
                COMPRESSION_ZLIB
            )
        }
        guard decompressedSize > 0 else { return nil }
        return Data(bytes: dstBuffer, count: decompressedSize)
    }

    private static func extractFirstBalancedDictionary(in text: String) -> String? {
        guard let start = text.range(of: "<<")?.lowerBound else { return nil }
        var depth = 0
        var i = start
        var inLiteralString = false
        var prevBackslash = false

        while i < text.endIndex {
            let ch = text[i]
            if inLiteralString {
                if ch == "\\" && !prevBackslash {
                    prevBackslash = true
                } else {
                    if ch == ")" && !prevBackslash {
                        inLiteralString = false
                    }
                    prevBackslash = false
                }
                i = text.index(after: i)
                continue
            }

            if ch == "(" {
                inLiteralString = true
                i = text.index(after: i)
                continue
            }

            let next = text.index(after: i)
            if ch == "<", next < text.endIndex, text[next] == "<" {
                depth += 1
                i = text.index(after: next)
                continue
            }
            if ch == ">", next < text.endIndex, text[next] == ">" {
                depth -= 1
                i = text.index(after: next)
                if depth == 0 {
                    return String(text[start..<i])
                }
                continue
            }
            i = next
        }
        return nil
    }

    private static func replaceOrInsertDictionaryEntry(
        in dictText: String,
        key: String,
        value: String
    ) -> String {
        let pattern = "/\(NSRegularExpression.escapedPattern(for: key))\\s+\\d+\\s+\\d+\\s+R"
        if let regex = try? NSRegularExpression(pattern: pattern),
           let match = regex.firstMatch(in: dictText, range: NSRange(dictText.startIndex..., in: dictText)),
           let range = Range(match.range, in: dictText) {
            var copy = dictText
            copy.replaceSubrange(range, with: "/\(key) \(value)")
            return copy
        }
        guard let closeIdx = dictText.range(of: ">>", options: .backwards)?.lowerBound else {
            return dictText
        }
        var copy = dictText
        copy.insert(contentsOf: " /\(key) \(value) ", at: closeIdx)
        return copy
    }

    private static func buildInfoDictionary(_ metadata: DocumentMetadata) -> String {
        let dateDigits = metadata.dateISO.replacingOccurrences(of: "-", with: "")
        let pdfDate = "D:\(dateDigits)120000Z"
        let modNow = Date()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyyMMddHHmmss"
        let modPDFDate = "D:\(formatter.string(from: modNow))Z"

        return """
        << /Title (\(escapePDFString(metadata.title))) /Author (\(escapePDFString(metadata.authorOrSource))) /Subject (\(escapePDFString(metadata.description.isEmpty ? metadata.documentType : metadata.description))) /Keywords (\(escapePDFString(metadata.documentType))) /Creator (\(escapePDFString(metadata.creatorTool))) /CreationDate (\(pdfDate)) /ModDate (\(modPDFDate)) >>
        """
    }

    private static func escapePDFString(_ value: String) -> String {
        value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "(", with: "\\(")
            .replacingOccurrences(of: ")", with: "\\)")
            .replacingOccurrences(of: "\r", with: "\\r")
            .replacingOccurrences(of: "\n", with: "\\n")
    }

    private static func firstRegexMatch(_ pattern: String, in text: String) -> String? {
        firstRegexGroups(pattern, in: text)?.first
    }

    private static func firstRegexGroups(_ pattern: String, in text: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        return (1..<match.numberOfRanges).compactMap { idx in
            guard let range = Range(match.range(at: idx), in: text) else { return nil }
            return String(text[range])
        }
    }
}

private enum ISO88591StringEncoding {
    // Wrapper marker for clarity when decoding arbitrary binary PDF slices.
}

private extension String {
    init(decoding data: Data, as _: ISO88591StringEncoding.Type) {
        self = String(data: data, encoding: .isoLatin1) ?? String(decoding: data, as: UTF8.self)
    }
}

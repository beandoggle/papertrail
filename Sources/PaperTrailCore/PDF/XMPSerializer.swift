import Foundation

/// Serializes and parses Paper Trail metadata in standard XMP (Dublin Core + XMP Basic) RDF/XML format.
public enum XMPSerializer {
    public static func serialize(_ metadata: DocumentMetadata) -> Data {
        let nowTimestamp = metadata.metadataDateISO ?? DocumentMetadata.timestampISO()
        let dateOnly = DocumentMetadata.normalizeDateISO(metadata.dateISO) ?? DocumentMetadata.todayISO()

        let xml = """
        <?xpacket begin="\u{FEFF}" id="W5M0MpCehiHzreSzNTczkc9d"?>
        <x:xmpmeta xmlns:x="adobe:ns:meta/" x:xmptk="Paper Trail XMP Core 1.0">
         <rdf:RDF xmlns:rdf="http://www.w3.org/1999/02/22-rdf-syntax-ns#">
          <rdf:Description rdf:about=""
            xmlns:dc="http://purl.org/dc/elements/1.1/"
            xmlns:xmp="http://ns.adobe.com/xap/1.0/">
           <dc:type>\(escapeXML(metadata.documentType))</dc:type>
           <dc:subject>
            <rdf:Bag>
             <rdf:li>\(escapeXML(metadata.documentType))</rdf:li>
            </rdf:Bag>
           </dc:subject>
           <dc:creator>
            <rdf:Seq>
             <rdf:li>\(escapeXML(metadata.authorOrSource))</rdf:li>
            </rdf:Seq>
           </dc:creator>
           <dc:title>
            <rdf:Alt>
             <rdf:li xml:lang="x-default">\(escapeXML(metadata.title))</rdf:li>
            </rdf:Alt>
           </dc:title>
           <dc:description>
            <rdf:Alt>
             <rdf:li xml:lang="x-default">\(escapeXML(metadata.description))</rdf:li>
            </rdf:Alt>
           </dc:description>
           <dc:date>
            <rdf:Seq>
             <rdf:li>\(escapeXML(dateOnly))</rdf:li>
            </rdf:Seq>
           </dc:date>
           <xmp:CreateDate>\(escapeXML(dateOnly))</xmp:CreateDate>
           <xmp:MetadataDate>\(escapeXML(nowTimestamp))</xmp:MetadataDate>
           <xmp:CreatorTool>\(escapeXML(metadata.creatorTool))</xmp:CreatorTool>
           <xmp:Label>\(escapeXML(metadata.reviewStatus.rawValue))</xmp:Label>
          </rdf:Description>
         </rdf:RDF>
        </x:xmpmeta>
        <?xpacket end="w"?>
        """
        return Data(xml.utf8)
    }

    public static func serializeString(_ metadata: DocumentMetadata) -> String {
        String(decoding: serialize(metadata), as: UTF8.self)
    }

    /// Parses an XMP packet into `DocumentMetadata` if any recognized Dublin Core or XMP Basic fields exist.
    public static func parse(_ data: Data) -> DocumentMetadata? {
        let delegate = XMPParserDelegate()
        let parser = XMLParser(data: data)
        parser.shouldProcessNamespaces = true
        parser.delegate = delegate
        guard parser.parse(), delegate.foundAnyField else {
            return nil
        }
        return delegate.buildMetadata()
    }

    private static func escapeXML(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&apos;")
    }
}

private final class XMPParserDelegate: NSObject, XMLParserDelegate {
    private let dcNS = "http://purl.org/dc/elements/1.1/"
    private let xmpNS = "http://ns.adobe.com/xap/1.0/"

    private var elementStack: [(namespace: String?, name: String)] = []
    private var currentText = ""

    private var dcType: String?
    private var dcSubjects: [String] = []
    private var dcCreators: [String] = []
    private var dcTitle: String?
    private var dcDescription: String?
    private var dcDate: String?
    private var xmpCreateDate: String?
    private var xmpMetadataDate: String?
    private var xmpCreatorTool: String?
    private var xmpLabel: String?

    var foundAnyField: Bool {
        dcType != nil || !dcSubjects.isEmpty || !dcCreators.isEmpty ||
        dcTitle != nil || dcDescription != nil || dcDate != nil ||
        xmpCreateDate != nil || xmpLabel != nil
    }

    func parser(
        _ parser: XMLParser,
        didStartElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?,
        attributes attributeDict: [String: String] = [:]
    ) {
        elementStack.append((namespaceURI, elementName))
        currentText = ""

        // Handle RDF attribute shorthand on rdf:Description
        for (key, value) in attributeDict {
            if key == "dc:type" { dcType = value }
            else if key == "dc:title" { dcTitle = value }
            else if key == "dc:description" { dcDescription = value }
            else if key == "dc:date" { dcDate = value }
            else if key == "xmp:CreateDate" { xmpCreateDate = value }
            else if key == "xmp:MetadataDate" { xmpMetadataDate = value }
            else if key == "xmp:CreatorTool" { xmpCreatorTool = value }
            else if key == "xmp:Label" { xmpLabel = value }
        }
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        currentText += string
    }

    func parser(
        _ parser: XMLParser,
        didEndElement elementName: String,
        namespaceURI: String?,
        qualifiedName qName: String?
    ) {
        let trimmed = currentText.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty {
            let parent = elementStack.dropLast().last
            let containerProperty = nearestDCOrXMPProperty()

            if namespaceURI == dcNS && elementName == "type" {
                dcType = trimmed
            } else if namespaceURI == xmpNS && elementName == "CreateDate" {
                xmpCreateDate = trimmed
            } else if namespaceURI == xmpNS && elementName == "MetadataDate" {
                xmpMetadataDate = trimmed
            } else if namespaceURI == xmpNS && elementName == "CreatorTool" {
                xmpCreatorTool = trimmed
            } else if namespaceURI == xmpNS && elementName == "Label" {
                xmpLabel = trimmed
            } else if elementName == "li", let prop = containerProperty {
                switch prop {
                case (dcNS, "subject"): dcSubjects.append(trimmed)
                case (dcNS, "creator"): dcCreators.append(trimmed)
                case (dcNS, "title"): if dcTitle == nil { dcTitle = trimmed }
                case (dcNS, "description"): if dcDescription == nil { dcDescription = trimmed }
                case (dcNS, "date"): if dcDate == nil { dcDate = trimmed }
                default: break
                }
            } else if let p = parent, p.namespace == dcNS, p.name == "title", dcTitle == nil {
                dcTitle = trimmed
            } else if let p = parent, p.namespace == dcNS, p.name == "description", dcDescription == nil {
                dcDescription = trimmed
            } else if namespaceURI == dcNS && elementName == "creator" && dcCreators.isEmpty {
                dcCreators.append(trimmed)
            } else if namespaceURI == dcNS && elementName == "date" && dcDate == nil {
                dcDate = trimmed
            }
        }

        _ = elementStack.popLast()
        currentText = ""
    }

    private func nearestDCOrXMPProperty() -> (String, String)? {
        for item in elementStack.reversed() {
            if item.namespace == dcNS || item.namespace == xmpNS {
                return (item.namespace ?? "", item.name)
            }
        }
        return nil
    }

    func buildMetadata() -> DocumentMetadata {
        let resolvedType = dcType ?? dcSubjects.first ?? "Documents"
        let resolvedAuthor = dcCreators.first ?? "Unknown"
        let resolvedDate = DocumentMetadata.normalizeDateISO(xmpCreateDate)
            ?? DocumentMetadata.normalizeDateISO(dcDate)
            ?? DocumentMetadata.todayISO()
        let resolvedStatus = xmpLabel.flatMap { ReviewStatus(rawValue: $0) } ?? .needsReview

        return DocumentMetadata(
            documentType: resolvedType,
            authorOrSource: resolvedAuthor,
            title: dcTitle ?? "",
            dateISO: resolvedDate,
            description: dcDescription ?? "",
            reviewStatus: resolvedStatus,
            metadataDateISO: xmpMetadataDate,
            creatorTool: xmpCreatorTool ?? PaperTrailConstants.creatorTool
        )
    }
}

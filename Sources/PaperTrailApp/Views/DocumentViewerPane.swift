import PaperTrailCore
import PDFKit
import SwiftUI

enum ViewerTab: String, CaseIterable, Identifiable {
    case pdf = "PDF"
    case ocr = "OCR Text"
    case xmp = "Raw XMP"

    var id: String { rawValue }
}

struct DocumentViewerPane: View {
    @Bindable var state: AppState
    @State private var activeTab: ViewerTab = .pdf

    var body: some View {
        VStack(spacing: 0) {
            // Viewer Toolbar
            HStack(spacing: 8) {
                Picker("View", selection: $activeTab) {
                    ForEach(ViewerTab.allCases) { tab in
                        Text(tab.rawValue).tag(tab)
                    }
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 230)

                Spacer()

                if let record = state.selectedRecord {
                    if record.isSignedContainer {
                        Button {
                            state.exportSignedOriginalForSelected()
                        } label: {
                            Label("Export Signed Original", systemImage: "checkmark.seal")
                        }
                        .controlSize(.small)
                    }

                    Button {
                        Task { await state.forceOCROnSelected() }
                    } label: {
                        Label("Force OCR", systemImage: "text.viewfinder")
                    }
                    .controlSize(.small)
                    .help("Re-run Apple Vision OCR across all pages, ignoring partial embedded text")

                    Button {
                        Task { await state.resetOCROnSelected() }
                    } label: {
                        Label("Reset OCR", systemImage: "arrow.counterclockwise")
                    }
                    .controlSize(.small)
                    .help("Strip Paper Trail's OCR text layer and clear cached OCR text")
                }
            }
            .padding(.horizontal, 12)
            .frame(height: 36)
            .background(.bar)

            Divider()

            if let record = state.selectedRecord,
               let fileURL = state.fileURL(for: record) {
                // Status Strip
                HStack {
                    Text(ocrSourceLabel(record.ocrSource))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    if record.isDuplicateFlagged {
                        Text("Duplicate Detected")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2)
                            .background(Capsule().fill(Color.orange.opacity(0.18)))
                            .foregroundStyle(.orange)
                    }
                    if let conf = record.aiConfidence {
                        Text("AI \(Int(conf * 100))%")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 5)
                .background(Color(nsColor: .controlBackgroundColor))

                Divider()

                switch activeTab {
                case .pdf:
                    PDFKitRepresentable(
                        url: fileURL,
                        modifiedAt: record.modifiedAt,
                        onDropURLs: { urls in
                            state.handleDroppedURLs(urls)
                        },
                        onTargetedChanged: { targeted in
                            state.isDropTargeted = targeted
                        }
                    )
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                case .ocr:
                    ocrTextView(for: record)
                case .xmp:
                    rawXMPView(for: fileURL, fallbackMetadata: record.metadata)
                }
            } else {
                ContentUnavailableView(
                    "No Document Selected",
                    systemImage: "doc.richtext",
                    description: Text("Select a document from the column browser or import new PDFs or scans.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func ocrTextView(for record: DocumentRecord) -> some View {
        VStack(spacing: 0) {
            HStack {
                Text("\(record.ocrText.count) characters indexed")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Copy Text") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(record.ocrText, forType: .string)
                }
                .controlSize(.small)
                .disabled(record.ocrText.isEmpty)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)

            Divider()

            if record.ocrText.isEmpty {
                ContentUnavailableView(
                    "No OCR Text",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("Click Force OCR above to extract text from this document.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    Text(record.ocrText)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(12)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func rawXMPView(for url: URL, fallbackMetadata: DocumentMetadata) -> some View {
        let rawXML: String = {
            if let data = PDFMetadataEngine.readRawXMPData(from: url) {
                return String(decoding: data, as: UTF8.self)
            }
            return XMPSerializer.serializeString(fallbackMetadata)
        }()

        return ScrollView([.vertical, .horizontal]) {
            Text(rawXML)
                .font(.system(.caption, design: .monospaced))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func ocrSourceLabel(_ source: OCRSource) -> String {
        switch source {
        case .nativePDF: return "Source: Native Digital PDF Text"
        case .visionAuto: return "Source: Apple Vision OCR (Auto)"
        case .visionForced: return "Source: Apple Vision OCR (Forced)"
        case .reset: return "Source: OCR Reset"
        }
    }
}

struct PDFKitRepresentable: NSViewRepresentable {
    let url: URL
    let modifiedAt: TimeInterval
    let onDropURLs: ([URL]) -> Void
    let onTargetedChanged: (Bool) -> Void

    func makeNSView(context: Context) -> PaperTrailPDFView {
        let pdfView = PaperTrailPDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displaysPageBreaks = true
        pdfView.onDropURLs = onDropURLs
        pdfView.onTargetedChanged = onTargetedChanged
        pdfView.registerForDraggedTypes([.fileURL])
        return pdfView
    }

    func updateNSView(_ pdfView: PaperTrailPDFView, context: Context) {
        pdfView.onDropURLs = onDropURLs
        pdfView.onTargetedChanged = onTargetedChanged
        if pdfView.document?.documentURL != url || context.coordinator.lastModifiedAt != modifiedAt {
            pdfView.document = PDFDocument(url: url)
            context.coordinator.lastModifiedAt = modifiedAt
        }
        // Prevent internal PDFView subviews (e.g. PDFDocumentView) from swallowing file URL drags.
        pdfView.unregisterDraggedTypesOnSubviews()
        pdfView.registerForDraggedTypes([.fileURL])
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    final class Coordinator {
        var lastModifiedAt: TimeInterval = 0
    }
}

/// Custom PDFView that intercepts external file-URL drag-and-drop so dropping PDFs/images
/// onto an open document triggers Paper Trail import instead of being swallowed by PDFKit.
final class PaperTrailPDFView: PDFView {
    var onDropURLs: (([URL]) -> Void)?
    var onTargetedChanged: ((Bool) -> Void)?

    func unregisterDraggedTypesOnSubviews() {
        for subview in subviews {
            unregisterRecursively(subview)
        }
    }

    private func unregisterRecursively(_ view: NSView) {
        view.unregisterDraggedTypes()
        for child in view.subviews {
            unregisterRecursively(child)
        }
    }

    override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = extractSupportedFileURLs(from: sender)
        if !urls.isEmpty {
            onTargetedChanged?(true)
            return .copy
        }
        return super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
        let urls = extractSupportedFileURLs(from: sender)
        if !urls.isEmpty {
            return .copy
        }
        return super.draggingUpdated(sender)
    }

    override func draggingExited(_ sender: (any NSDraggingInfo)?) {
        onTargetedChanged?(false)
        super.draggingExited(sender)
    }

    override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
        onTargetedChanged?(false)
        let urls = extractSupportedFileURLs(from: sender)
        if !urls.isEmpty {
            onDropURLs?(urls)
            return true
        }
        return super.performDragOperation(sender)
    }

    private func extractSupportedFileURLs(from sender: NSDraggingInfo) -> [URL] {
        let options: [NSPasteboard.ReadingOptionKey: Any] = [.urlReadingFileURLsOnly: true]
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self], options: options) as? [URL]) ?? []
        return urls.filter { url in
            FileOrganizer.isSupportedImportFile(url) ||
            url.pathExtension.lowercased() == PaperTrailConstants.databaseExtension
        }
    }
}

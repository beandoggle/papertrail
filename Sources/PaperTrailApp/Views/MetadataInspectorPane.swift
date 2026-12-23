import PaperTrailCore
import SwiftUI

struct MetadataInspectorPane: View {
    @Bindable var state: AppState

    @State private var draftType: String = "Documents"
    @State private var draftAuthor: String = ""
    @State private var draftTitle: String = ""
    @State private var draftDate: Date = Date()
    @State private var draftDescription: String = ""
    @State private var draftStatus: ReviewStatus = .needsReview
    @State private var showTrashConfirmation: Bool = false
    @State private var trashSupportedForPendingDelete: Bool = true

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Metadata Inspector")
                    .font(.headline)
                Spacer()
                if let record = state.selectedRecord {
                    if record.isSignedContainer {
                        Label("Signed", systemImage: "checkmark.seal.fill")
                            .font(.caption)
                            .foregroundStyle(.blue)
                    }
                }
            }
            .padding(.horizontal, 14)
            .frame(height: 36)
            .background(.bar)

            Divider()

            if let record = state.selectedRecord {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        fieldSection("Document Type (dc:type)") {
                            HStack(spacing: 6) {
                                TextField("Receipts, Statements, Documents…", text: $draftType)
                                    .textFieldStyle(.roundedBorder)
                                Menu {
                                    ForEach(state.allKnownDocumentTypes, id: \.self) { t in
                                        Button(t) { draftType = t }
                                    }
                                } label: {
                                    Image(systemName: "chevron.down.circle")
                                }
                                .menuStyle(.borderlessButton)
                                .fixedSize()
                            }
                        }

                        fieldSection("Author / Source (dc:creator)") {
                            HStack(spacing: 6) {
                                TextField("Costco, Geico, Chase…", text: $draftAuthor)
                                    .textFieldStyle(.roundedBorder)
                                if !state.allKnownAuthors.isEmpty {
                                    Menu {
                                        ForEach(state.allKnownAuthors, id: \.self) { a in
                                            Button(a) { draftAuthor = a }
                                        }
                                    } label: {
                                        Image(systemName: "chevron.down.circle")
                                    }
                                    .menuStyle(.borderlessButton)
                                    .fixedSize()
                                }
                            }
                        }

                        fieldSection("Title (dc:title)") {
                            TextField("e.g. Costco Sunnyvale or Policy", text: $draftTitle)
                                .textFieldStyle(.roundedBorder)
                        }

                        fieldSection("Date (xmp:CreateDate)") {
                            DatePicker("", selection: $draftDate, displayedComponents: .date)
                                .labelsHidden()
                        }

                        fieldSection("Description (dc:description)") {
                            TextEditor(text: $draftDescription)
                                .font(.caption)
                                .frame(minHeight: 68, maxHeight: 96)
                                .padding(4)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 6)
                                        .stroke(Color.secondary.opacity(0.25))
                                )
                        }

                        fieldSection("Review Status (xmp:Label)") {
                            Picker("Review Status", selection: $draftStatus) {
                                ForEach(ReviewStatus.allCases, id: \.self) { status in
                                    Text(status.rawValue).tag(status)
                                }
                            }
                            .labelsHidden()
                            .pickerStyle(.segmented)
                        }

                        if let reason = record.aiReasoning, !reason.isEmpty {
                            VStack(alignment: .leading, spacing: 3) {
                                Text("AI Notes")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(.secondary)
                                Text(reason)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            Text("Target Filesystem Path")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                            Text(previewMetadata.suggestedRelativePath)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundStyle(.primary)
                                .textSelection(.enabled)
                                .padding(8)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .background(
                                    RoundedRectangle(cornerRadius: 6)
                                        .fill(Color(nsColor: .controlBackgroundColor))
                                )
                        }
                    }
                    .padding(14)
                }

                Divider()

                HStack {
                    Button(role: .destructive) {
                        trashSupportedForPendingDelete = state.supportsTrash(for: record)
                        showTrashConfirmation = true
                    } label: {
                        Image(systemName: "trash")
                    }
                    .help("Move Document to Trash or Delete")
                    .confirmationDialog(
                        trashSupportedForPendingDelete
                            ? "Move \"\(record.filename)\" to the Trash?"
                            : "Delete \"\(record.filename)\" immediately?",
                        isPresented: $showTrashConfirmation,
                        titleVisibility: .visible
                    ) {
                        if trashSupportedForPendingDelete {
                            Button("Move to Trash", role: .destructive) {
                                Task { await state.deleteSelectedDocument() }
                            }
                        } else {
                            Button("Delete", role: .destructive) {
                                Task { await state.deleteSelectedDocument(allowPermanentFallback: true) }
                            }
                        }
                        Button("Cancel", role: .cancel) {}
                    } message: {
                        if trashSupportedForPendingDelete {
                            Text("This will move the PDF out of \(record.metadata.documentType)/\(record.metadata.authorOrSource) to the system Trash and remove it from the Paper Trail index.")
                        } else {
                            Text("This document is on a network or volume that doesn't support the Trash. It will be deleted immediately, and you can't undo this action.")
                        }
                    }
                    .alert(
                        "Trash Not Supported on This Volume",
                        isPresented: Binding(
                            get: { state.pendingPermanentDeleteRecord != nil },
                            set: { if !$0 { state.pendingPermanentDeleteRecord = nil } }
                        )
                    ) {
                        Button("Delete Permanently", role: .destructive) {
                            Task { await state.confirmPermanentDelete() }
                        }
                        Button("Cancel", role: .cancel) {
                            state.pendingPermanentDeleteRecord = nil
                        }
                    } message: {
                        if let pending = state.pendingPermanentDeleteRecord {
                            Text("The volume containing \"\(pending.filename)\" does not support moving files to the system Trash. Do you want to permanently delete it instead?")
                        }
                    }

                    Spacer()

                    Button("Revert") {
                        loadDraft(from: record)
                    }

                    Button("Save & Mark Reviewed") {
                        Task {
                            await state.saveMetadata(previewMetadata, markReviewed: true)
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return, modifiers: [.command])
                }
                .padding(12)
                .background(.bar)
                .onAppear { loadDraft(from: record) }
                .onChange(of: record.id) { _, _ in
                    if let updated = state.selectedRecord {
                        loadDraft(from: updated)
                    }
                }
                .onChange(of: record.modifiedAt) { _, _ in
                    if let updated = state.selectedRecord {
                        loadDraft(from: updated)
                    }
                }
            } else {
                ContentUnavailableView(
                    "Inspector Empty",
                    systemImage: "slider.horizontal.3",
                    description: Text("Select a document to edit XMP metadata and file location.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var previewMetadata: DocumentMetadata {
        DocumentMetadata(
            documentType: draftType,
            authorOrSource: draftAuthor,
            title: draftTitle,
            dateISO: DocumentMetadata.isoString(from: draftDate),
            description: draftDescription,
            reviewStatus: draftStatus
        )
    }

    private func loadDraft(from record: DocumentRecord) {
        draftType = record.metadata.documentType
        draftAuthor = record.metadata.authorOrSource
        draftTitle = record.metadata.title
        draftDescription = record.metadata.description
        draftStatus = record.metadata.reviewStatus
        draftDate = Self.parseISODate(record.metadata.dateISO) ?? Date()
    }

    private static func parseISODate(_ iso: String) -> Date? {
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: iso)
    }

    private func fieldSection<Content: View>(_ label: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(label)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            content()
        }
    }
}

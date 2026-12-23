import PaperTrailCore
import SwiftUI

struct ConflictAlertSheet: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top, spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(.orange)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Existing Paper Trail Database Found")
                        .font(.headline)
                    Text("The folder you chose is inside or contains another folder that already has a Paper Trail Database file.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            if let candidate = state.pendingConflictFolderURL {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Selected Folder:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                    Text(candidate.path)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                }
            }

            VStack(alignment: .leading, spacing: 8) {
                Text("Conflicting Database(s):")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                ScrollView {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(state.pendingConflicts) { conflict in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(conflict.relationship.rawValue)
                                        .font(.caption.weight(.semibold))
                                    Text(conflict.databaseURL.path)
                                        .font(.system(.caption, design: .monospaced))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Open Existing") {
                                    Task {
                                        await state.resolveConflictByOpeningExisting(conflict)
                                    }
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }
                            .padding(8)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))
                        }
                    }
                }
                .frame(maxHeight: 160)
            }

            Text("Creating nested libraries can cause duplicate indexing or conflicting file moves across overlapping folders.")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack {
                Button("Cancel") {
                    state.cancelConflictPrompt()
                }
                Spacer()
                Button("Proceed Anyway") {
                    Task {
                        await state.resolveConflictProceedAnyway()
                    }
                }
            }
        }
        .padding(20)
        .frame(width: 540)
    }
}

struct MoveOrCopySheet: View {
    @Bindable var state: AppState

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "doc.badge.plus")
                    .font(.system(size: 28))
                    .foregroundStyle(Color.accentColor)
                VStack(alignment: .leading, spacing: 4) {
                    Text("Import \(state.pendingImportURLs.count) Document\(state.pendingImportURLs.count == 1 ? "" : "s")?")
                        .font(.headline)
                    Text("Images will be converted to searchable PDFs, OCR'd on-device, and tagged with local AI metadata.")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(state.pendingImportURLs, id: \.path) { url in
                        Text("• \(url.lastPathComponent)")
                            .font(.caption)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(8)
            }
            .frame(maxHeight: 120)
            .background(RoundedRectangle(cornerRadius: 8).fill(Color(nsColor: .controlBackgroundColor)))

            HStack {
                Button("Cancel") {
                    state.pendingImportURLs = []
                }
                Spacer()
                Button("Copy Files") {
                    Task { await state.confirmManualImport(moveSource: false) }
                }
                Button("Move to Library") {
                    Task { await state.confirmManualImport(moveSource: true) }
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct ImportSummarySheet: View {
    @Bindable var state: AppState
    let summary: ImportBatchSummary

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                Image(systemName: "exclamationmark.circle.fill")
                    .font(.title2)
                    .foregroundStyle(.orange)
                Text("Import Batch Completed with Notices")
                    .font(.headline)
            }

            Text("Imported \(summary.importedRecords.count) document(s).")
                .font(.subheadline)

            if !summary.duplicates.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Duplicate Files Detected (\(summary.duplicates.count)) — Marked as Needs Review:")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                    ForEach(summary.duplicates) { dup in
                        Button {
                            state.selectRecord(dup)
                            state.batchSummaryAlert = nil
                        } label: {
                            Text("• \(dup.relativePath)")
                                .font(.caption)
                                .lineLimit(1)
                        }
                        .buttonStyle(.link)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.orange.opacity(0.1)))
            }

            if !summary.failures.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Failed Files (\(summary.failures.count)):")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.red)
                    ForEach(summary.failures) { fail in
                        Text("• \(fail.sourceURL.lastPathComponent): \(fail.reason)")
                            .font(.caption)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 8).fill(Color.red.opacity(0.1)))
            }

            HStack {
                Spacer()
                Button("OK") {
                    state.batchSummaryAlert = nil
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

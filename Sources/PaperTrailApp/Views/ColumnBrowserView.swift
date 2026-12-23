import PaperTrailCore
import SwiftUI

struct ColumnBrowserView: View {
    @Bindable var state: AppState

    var body: some View {
        HStack(spacing: 0) {
            // Column 1: Collapsed Views + Document Types
            columnOne
                .frame(minWidth: 165, maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Column 2: Author / Source
            columnTwo
                .frame(minWidth: 155, maxWidth: .infinity, maxHeight: .infinity)

            Divider()

            // Column 3: Documents
            columnThree
                .frame(minWidth: 195, maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var columnOne: some View {
        VStack(alignment: .leading, spacing: 0) {
            columnHeader("Library")
            Divider()
            List {
                Section("Views") {
                    viewRow(.recentlyImported, icon: "clock", count: state.recentlyImportedCount)
                    viewRow(.needsReview, icon: "exclamationmark.circle", count: state.needsReviewCount)
                    viewRow(.allDocuments, icon: "tray.full", count: state.allRecords.count)
                }

                Section("Folders (Type)") {
                    ForEach(state.visibleDocumentTypes, id: \.self) { docType in
                        let isSelected = state.selectedDocumentType == docType
                        Button {
                            state.selectedDocumentType = docType
                            state.normalizeSelection()
                        } label: {
                            HStack {
                                Image(systemName: "folder.fill")
                                    .foregroundStyle(isSelected ? .white : .accentColor)
                                Text(docType)
                                    .lineLimit(1)
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .opacity(0.6)
                            }
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .padding(.vertical, 3)
                        .padding(.horizontal, 6)
                        .background(
                            RoundedRectangle(cornerRadius: 5)
                                .fill(isSelected ? Color.accentColor : Color.clear)
                        )
                        .foregroundStyle(isSelected ? Color.white : Color.primary)
                        .contextMenu {
                            Button {
                                state.openFolderInFinder(documentType: docType)
                            } label: {
                                Label("Open in Finder", systemImage: "folder")
                            }
                            .disabled(!state.folderExistsOnDisk(documentType: docType))
                        }
                    }
                }
            }
            .listStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func viewRow(_ mode: LibraryFilterMode, icon: String, count: Int) -> some View {
        let isSelected = state.filterMode == mode
        return Button {
            state.filterMode = mode
            state.normalizeSelection()
        } label: {
            HStack {
                Label(mode.rawValue, systemImage: icon)
                    .lineLimit(1)
                Spacer()
                Text("\(count)")
                    .font(.caption)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(isSelected ? Color.white.opacity(0.25) : Color.secondary.opacity(0.15)))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 3)
        .padding(.horizontal, 6)
        .background(
            RoundedRectangle(cornerRadius: 5)
                .fill(isSelected ? Color.accentColor.opacity(0.2) : Color.clear)
        )
    }

    private var columnTwo: some View {
        VStack(alignment: .leading, spacing: 0) {
            columnHeader("Author / Source")
            Divider()
            List(state.visibleAuthors, id: \.self) { author in
                let isSelected = state.selectedAuthor == author
                Button {
                    state.selectedAuthor = author
                    state.normalizeSelection()
                } label: {
                    HStack {
                        Image(systemName: "folder.fill")
                            .foregroundStyle(isSelected ? .white : .secondary)
                        Text(author)
                            .lineLimit(1)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .font(.caption2)
                            .opacity(0.6)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isSelected ? Color.accentColor : Color.clear)
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .contextMenu {
                    if let docType = state.selectedDocumentType {
                        Button {
                            state.openFolderInFinder(documentType: docType, author: author)
                        } label: {
                            Label("Open in Finder", systemImage: "folder")
                        }
                        .disabled(!state.folderExistsOnDisk(documentType: docType, author: author))
                    }
                }
            }
            .listStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var columnThree: some View {
        VStack(alignment: .leading, spacing: 0) {
            columnHeader("Documents")
            Divider()
            List(state.visibleDocuments) { record in
                let isSelected = state.selectedRelativePath == record.relativePath
                Button {
                    state.selectedRelativePath = record.relativePath
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "doc.text.fill")
                            .foregroundStyle(isSelected ? .white : .secondary)
                        Text(record.filename)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        if record.isDuplicateFlagged {
                            Image(systemName: "doc.on.doc.fill")
                                .font(.caption)
                                .foregroundStyle(isSelected ? .white : .orange)
                                .help("Duplicate of an existing file")
                        }
                        if record.metadata.reviewStatus == .needsReview {
                            Circle()
                                .fill(Color.orange)
                                .frame(width: 7, height: 7)
                                .help("Needs Review")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, 3)
                .padding(.horizontal, 6)
                .background(
                    RoundedRectangle(cornerRadius: 5)
                        .fill(isSelected ? Color.accentColor : Color.clear)
                )
                .foregroundStyle(isSelected ? Color.white : Color.primary)
                .contextMenu {
                    Button {
                        state.revealInFinder(record)
                    } label: {
                        Label("Reveal in Finder", systemImage: "magnifyingglass")
                    }
                }
            }
            .listStyle(.plain)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func columnHeader(_ title: String) -> some View {
        Text(title)
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .frame(height: 36)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
    }
}

import PaperTrailCore
import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @Bindable var state: AppState

    private var windowTitle: String {
        if let root = state.libraryRootURL {
            return "Paper Trail - \(root.lastPathComponent)"
        }
        return "Paper Trail"
    }

    var body: some View {
        Group {
            if state.library != nil {
                VStack(spacing: 0) {
                    Divider()

                    HSplitView {
                        ColumnBrowserView(state: state)
                            .frame(minWidth: 520, idealWidth: 580, maxHeight: .infinity)

                        DocumentViewerPane(state: state)
                            .frame(minWidth: 360, idealWidth: 440, maxHeight: .infinity)

                        MetadataInspectorPane(state: state)
                            .frame(minWidth: 270, idealWidth: 310, maxWidth: 380, maxHeight: .infinity)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                    Divider()

                    bottomStatusBar
                }
                .frame(minWidth: 1160, maxWidth: .infinity, minHeight: 680, maxHeight: .infinity)
            } else {
                welcomeView
                    .frame(minWidth: 720, maxWidth: .infinity, minHeight: 460, maxHeight: .infinity)
            }
        }
        .navigationTitle(windowTitle)
        .overlay {
            if state.isDropTargeted {
                RoundedRectangle(cornerRadius: 12)
                    .strokeBorder(Color.accentColor, style: StrokeStyle(lineWidth: 3, dash: [8]))
                    .background(Color.accentColor.opacity(0.08))
                    .padding(8)
                    .overlay {
                        Label("Drop PDFs or Scans to Import", systemImage: "arrow.down.doc.fill")
                            .font(.title3.weight(.semibold))
                            .padding(16)
                            .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 12))
                    }
                    .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $state.isDropTargeted) { providers in
            handleDrop(providers: providers)
        }
        .toolbar {
            if state.library != nil {
                ToolbarItem(placement: .primaryAction) {
                    TextField("Search OCR, title, author…", text: $state.searchQuery)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 220)
                }

                ToolbarSpacer(.fixed, placement: .primaryAction)

                ToolbarItemGroup(placement: .primaryAction) {
                    Button {
                        state.presentImportFilesPanel()
                    } label: {
                        Label("Import…", systemImage: "plus")
                    }
                    .help("Import Documents")

                    if let watch = state.watchFolderURL {
                        Menu {
                            Text("Watching: \(watch.path)")
                            Button("Change Watch Folder…") {
                                state.presentSelectWatchFolderPanel()
                            }
                            Button("Stop Watching") {
                                Task { await state.setWatchFolder(nil) }
                            }
                        } label: {
                            Label("Watch: \(watch.lastPathComponent)", systemImage: "eye.fill")
                        }
                        .help("Watch Folder: \(watch.path)")
                    } else {
                        Button {
                            state.presentSelectWatchFolderPanel()
                        } label: {
                            Label("Set Watch Folder", systemImage: "eye")
                        }
                        .help("Set Watch Folder")
                    }

                    Button {
                        state.presentOpenFolderPanel()
                    } label: {
                        Label("Open Folder…", systemImage: "folder")
                    }
                    .help("Open Paper Trail Folder")
                }
            }
        }
        .sheet(isPresented: Binding(
            get: { !state.pendingConflicts.isEmpty },
            set: { if !$0 { state.cancelConflictPrompt() } }
        )) {
            ConflictAlertSheet(state: state)
        }
        .sheet(isPresented: Binding(
            get: { !state.pendingImportURLs.isEmpty },
            set: { if !$0 { state.pendingImportURLs = [] } }
        )) {
            MoveOrCopySheet(state: state)
        }
        .sheet(item: Binding(
            get: { state.batchSummaryAlert.map { SummaryBox(summary: $0) } },
            set: { _ in state.batchSummaryAlert = nil }
        )) { box in
            ImportSummarySheet(state: state, summary: box.summary)
        }
        .alert("Paper Trail", isPresented: Binding(
            get: { state.errorMessage != nil },
            set: { if !$0 { state.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: {
            Text(state.errorMessage ?? "")
        }
    }

    private var bottomStatusBar: some View {
        HStack(spacing: 12) {
            // Left: Path & file size info
            HStack(spacing: 6) {
                Image(systemName: "folder")
                    .foregroundStyle(.secondary)
                if let record = state.selectedRecord {
                    Text(record.relativePath.replacingOccurrences(of: "/", with: " ▸ "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Text("• \(ByteCountFormatter.string(fromByteCount: record.fileSize, countStyle: .file))")
                        .font(.caption)
                        .foregroundStyle(.tertiary)
                } else {
                    Text(state.libraryRootURL?.path ?? "")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }

            Spacer(minLength: 16)

            // Right: Import & Watch Folder status
            HStack(spacing: 8) {
                if state.isBusy {
                    ProgressView()
                        .controlSize(.small)
                    Text(state.busyMessage.isEmpty ? "Working…" : state.busyMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                } else {
                    if let watch = state.watchFolderURL {
                        Label("Watch: \(watch.lastPathComponent)", systemImage: "eye.fill")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text("•")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                    Text(state.importStatusText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(.bar)
    }

    private var welcomeView: some View {
        VStack(spacing: 20) {
            Image(systemName: "tray.2.fill")
                .font(.system(size: 56))
                .foregroundStyle(Color.accentColor)

            Text("Paper Trail")
                .font(.largeTitle.bold())

            Text("Organize scanned and downloaded documents on your Mac or NAS.\nAll labels live inside PDF XMP metadata and real folders.")
                .multilineTextAlignment(.center)
                .foregroundStyle(.secondary)
                .frame(maxWidth: 460)

            Button {
                state.presentOpenFolderPanel()
            } label: {
                Label("Open or Create Paper Trail Folder…", systemImage: "folder.badge.plus")
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
        }
        .padding(40)
    }

    private func handleDrop(providers: [NSItemProvider]) -> Bool {
        let group = DispatchGroup()
        let collector = URLCollector()

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            _ = provider.loadObject(ofClass: URL.self) { url, _ in
                if let url {
                    collector.append(url)
                }
                group.leave()
            }
        }

        group.notify(queue: .main) {
            state.handleDroppedURLs(collector.urls)
        }
        return !providers.isEmpty
    }
}

private struct SummaryBox: Identifiable {
    let id = UUID()
    let summary: ImportBatchSummary
}

private final class URLCollector: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        storage.append(url)
        lock.unlock()
    }

    var urls: [URL] {
        lock.lock()
        defer { lock.unlock() }
        return storage
    }
}

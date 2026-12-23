import AppKit
import Foundation
import Observation
import PaperTrailCore

public enum LibraryFilterMode: String, CaseIterable, Identifiable {
    case recentlyImported = "Recently Imported"
    case needsReview = "Needs Review"
    case allDocuments = "All Documents"

    public var id: String { rawValue }
}

@MainActor
@Observable
public final class AppState {
    public var library: PaperTrailLibrary?
    public var libraryRootURL: URL?
    public var allRecords: [DocumentRecord] = []
    public var searchResults: [DocumentRecord]?

    public var filterMode: LibraryFilterMode = .recentlyImported
    public var searchQuery: String = "" {
        didSet { scheduleSearch() }
    }

    public var selectedDocumentType: String?
    public var selectedAuthor: String?
    public var selectedRelativePath: String?

    public var watchFolderURL: URL?
    private var watchMonitor: WatchFolderMonitor?
    private var activeLibraryScopedURL: URL?
    private var activeWatchScopedURL: URL?

    // UI Modal / Progress State
    public var isBusy: Bool = false
    public var busyMessage: String = ""
    public var importStatusText: String = "Ready"
    public var isDropTargeted: Bool = false
    public var errorMessage: String?

    public var pendingConflicts: [DatabaseConflict] = []
    public var pendingConflictFolderURL: URL?

    public var pendingImportURLs: [URL] = []
    public var batchSummaryAlert: ImportBatchSummary?
    public var pendingPermanentDeleteRecord: DocumentRecord?

    private var searchTask: Task<Void, Never>?

    private static let lastLibraryKey = "PaperTrail.LastLibraryPath"

    public init() {}

    // MARK: - Computed Views & Columns

    /// Pool of records matching active filter (and FTS5 search if non-empty).
    public var filteredRecords: [DocumentRecord] {
        let base = searchResults ?? allRecords
        let sevenDaysAgo = Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970

        switch filterMode {
        case .recentlyImported:
            return base.filter { $0.importedAt >= sevenDaysAgo || $0.metadata.reviewStatus == .needsReview }
        case .needsReview:
            return base.filter { $0.metadata.reviewStatus == .needsReview }
        case .allDocuments:
            return base
        }
    }

    public var recentlyImportedCount: Int {
        let sevenDaysAgo = Date().addingTimeInterval(-7 * 86_400).timeIntervalSince1970
        return allRecords.filter { $0.importedAt >= sevenDaysAgo || $0.metadata.reviewStatus == .needsReview }.count
    }

    public var needsReviewCount: Int {
        allRecords.filter { $0.metadata.reviewStatus == .needsReview }.count
    }

    public var visibleDocumentTypes: [String] {
        let fromRecords = Set(filteredRecords.map { $0.metadata.documentType })
        if filterMode == .allDocuments && searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
            return Array(Set(PaperTrailConstants.defaultDocumentTypes).union(fromRecords))
                .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
        }
        return fromRecords.sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var allKnownDocumentTypes: [String] {
        Array(Set(PaperTrailConstants.defaultDocumentTypes).union(allRecords.map { $0.metadata.documentType }))
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var allKnownAuthors: [String] {
        Array(Set(allRecords.map { $0.metadata.authorOrSource }).filter { !$0.isEmpty })
            .sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var visibleAuthors: [String] {
        guard let selectedDocumentType else { return [] }
        return Array(
            Set(
                filteredRecords
                    .filter { $0.metadata.documentType == selectedDocumentType }
                    .map { $0.metadata.authorOrSource }
            )
        ).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending }
    }

    public var visibleDocuments: [DocumentRecord] {
        guard let selectedDocumentType, let selectedAuthor else { return [] }
        return filteredRecords
            .filter {
                $0.metadata.documentType == selectedDocumentType &&
                $0.metadata.authorOrSource == selectedAuthor
            }
            .sorted {
                if $0.metadata.dateISO != $1.metadata.dateISO {
                    return $0.metadata.dateISO > $1.metadata.dateISO
                }
                return $0.filename.localizedCaseInsensitiveCompare($1.filename) == .orderedAscending
            }
    }

    public var selectedRecord: DocumentRecord? {
        guard let selectedRelativePath else { return nil }
        return allRecords.first(where: { $0.relativePath == selectedRelativePath })
    }

    public func fileURL(for record: DocumentRecord) -> URL? {
        libraryRootURL?.appendingPathComponent(record.relativePath)
    }

    public func folderURL(documentType: String, author: String? = nil) -> URL? {
        guard let root = libraryRootURL else { return nil }
        let safeType = DocumentMetadata.sanitizePathComponent(documentType, fallback: "Documents")
        var url = root.appendingPathComponent(safeType, isDirectory: true)
        if let author {
            let safeAuthor = DocumentMetadata.sanitizePathComponent(author, fallback: "Unknown")
            url = url.appendingPathComponent(safeAuthor, isDirectory: true)
        }
        return url
    }

    public func folderExistsOnDisk(documentType: String, author: String? = nil) -> Bool {
        guard let url = folderURL(documentType: documentType, author: author) else { return false }
        return FileManager.default.fileExists(atPath: url.path)
    }

    public func openFolderInFinder(documentType: String, author: String? = nil) {
        guard let url = folderURL(documentType: documentType, author: author),
              FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.open(url)
    }

    public func revealInFinder(_ record: DocumentRecord) {
        guard let url = fileURL(for: record),
              FileManager.default.fileExists(atPath: url.path) else { return }
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - Library Lifecycle

    public func restoreLastLibraryIfAvailable() {
        guard library == nil else { return }

        if let bookmarkedURL = SecurityScopedBookmarkStore.resolveLastLibrary() {
            Task {
                await openLibraryDirectly(at: bookmarkedURL)
            }
            return
        }

        guard let path = UserDefaults.standard.string(forKey: Self.lastLibraryKey),
              FileManager.default.fileExists(atPath: path) else {
            return
        }
        Task {
            await openLibraryDirectly(at: URL(fileURLWithPath: path))
        }
    }

    public func handleOpenedURL(_ url: URL) {
        if url.pathExtension.lowercased() == PaperTrailConstants.databaseExtension {
            let folderURL = url.deletingLastPathComponent()
            let resolved = SecurityScopedBookmarkStore.resolveSavedLibraryBookmark(for: folderURL) ?? folderURL
            Task {
                await openLibraryDirectly(at: resolved)
            }
        } else if url.hasDirectoryPath {
            Task {
                await requestOpenFolder(folderURL: url)
            }
        } else if FileOrganizer.isSupportedImportFile(url) {
            queueManualImport([url])
        }
    }

    public func presentOpenFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Open Paper Trail Folder"
        panel.message = "Choose a local or NAS folder to organize documents in."

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await requestOpenFolder(folderURL: url)
            }
        }
    }

    public func requestOpenFolder(folderURL: URL) async {
        isBusy = true
        busyMessage = "Checking for existing Paper Trail databases…"
        let conflicts = await ConflictDetector.detectConflicts(for: folderURL)
        isBusy = false
        busyMessage = ""

        if conflicts.isEmpty {
            await openLibraryDirectly(at: folderURL)
        } else {
            pendingConflictFolderURL = folderURL
            pendingConflicts = conflicts
        }
    }

    public func resolveConflictByOpeningExisting(_ conflict: DatabaseConflict) async {
        pendingConflicts = []
        pendingConflictFolderURL = nil
        await openLibraryDirectly(at: conflict.libraryFolderURL)
    }

    public func resolveConflictProceedAnyway() async {
        guard let url = pendingConflictFolderURL else { return }
        pendingConflicts = []
        pendingConflictFolderURL = nil
        await openLibraryDirectly(at: url)
    }

    public func cancelConflictPrompt() {
        pendingConflicts = []
        pendingConflictFolderURL = nil
    }

    public func openLibraryDirectly(at folderURL: URL) async {
        isBusy = true
        busyMessage = "Loading library & reconciling files…"
        defer {
            isBusy = false
            busyMessage = ""
        }

        let targetURL = SecurityScopedBookmarkStore.resolveSavedLibraryBookmark(for: folderURL) ?? folderURL
        let startedLibraryScope = targetURL.startAccessingSecurityScopedResource()

        do {
            watchMonitor?.stop()
            watchMonitor = nil
            stopWatchSecurityScope()
            stopLibrarySecurityScope()
            if startedLibraryScope {
                activeLibraryScopedURL = targetURL
            }

            let lib = try PaperTrailLibrary(rootURL: targetURL)
            let records = try await lib.reconcileWithFilesystem()
            self.library = lib
            self.libraryRootURL = lib.rootURL
            self.allRecords = records
            UserDefaults.standard.set(lib.rootURL.path, forKey: Self.lastLibraryKey)
            SecurityScopedBookmarkStore.saveLibraryBookmark(for: targetURL)

            if let bookmarkedWatch = SecurityScopedBookmarkStore.resolveWatchBookmark(for: lib.rootURL),
               FileManager.default.fileExists(atPath: bookmarkedWatch.path) {
                startWatchFolder(at: bookmarkedWatch)
            } else if let watchPath = try await lib.database.setting(forKey: "watchFolderPath"),
                      FileManager.default.fileExists(atPath: watchPath) {
                startWatchFolder(at: URL(fileURLWithPath: watchPath))
            } else {
                watchFolderURL = nil
            }

            normalizeSelection()
        } catch {
            if startedLibraryScope && activeLibraryScopedURL != targetURL {
                targetURL.stopAccessingSecurityScopedResource()
            }
            errorMessage = error.localizedDescription
        }
    }

    // MARK: - Watch Folder & Import

    public func presentSelectWatchFolderPanel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select Watch Folder"
        panel.message = "New PDFs and scans placed here will be automatically moved and filed."

        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await setWatchFolder(url)
            }
        }
    }

    public func setWatchFolder(_ url: URL?) async {
        guard let library else { return }
        try? await library.database.setSetting(url?.path, forKey: "watchFolderPath")
        SecurityScopedBookmarkStore.saveWatchBookmark(for: url, libraryRootURL: library.rootURL)
        if let url {
            startWatchFolder(at: url)
        } else {
            watchMonitor?.stop()
            watchMonitor = nil
            stopWatchSecurityScope()
            watchFolderURL = nil
        }
    }

    private func startWatchFolder(at url: URL) {
        watchMonitor?.stop()
        stopWatchSecurityScope()
        if url.startAccessingSecurityScopedResource() {
            activeWatchScopedURL = url
        }
        watchFolderURL = url
        let monitor = WatchFolderMonitor(folderURL: url) { [weak self] newFiles in
            await self?.runWatchFolderImport(newFiles)
        }
        monitor.start(scanExistingOnStart: false)
        self.watchMonitor = monitor
    }

    private func stopLibrarySecurityScope() {
        activeLibraryScopedURL?.stopAccessingSecurityScopedResource()
        activeLibraryScopedURL = nil
    }

    private func stopWatchSecurityScope() {
        activeWatchScopedURL?.stopAccessingSecurityScopedResource()
        activeWatchScopedURL = nil
    }

    private func runWatchFolderImport(_ urls: [URL]) async {
        guard let library else { return }
        isBusy = true
        busyMessage = "Auto-importing \(urls.count) file(s) from Watch Folder…"
        let summary = await library.importFiles(urls, moveSource: true)
        await reloadRecords()
        isBusy = false
        busyMessage = ""
        importStatusText = formatImportStatus(summary, source: "Watch Folder")

        if !summary.duplicates.isEmpty || !summary.failures.isEmpty {
            batchSummaryAlert = summary
        }
    }

    public func presentImportFilesPanel() {
        guard library != nil else {
            presentOpenFolderPanel()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.allowsMultipleSelection = true
        panel.prompt = "Import"
        if panel.runModal() == .OK, !panel.urls.isEmpty {
            queueManualImport(panel.urls)
        }
    }

    public func handleDroppedURLs(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        if urls.count == 1, urls[0].pathExtension.lowercased() == PaperTrailConstants.databaseExtension {
            handleOpenedURL(urls[0])
        } else {
            queueManualImport(urls)
        }
    }

    public func queueManualImport(_ urls: [URL]) {
        let supported = urls.filter { FileOrganizer.isSupportedImportFile($0) }
        guard !supported.isEmpty else { return }
        guard library != nil else {
            errorMessage = "Open a Paper Trail library folder first before importing documents."
            return
        }
        pendingImportURLs = supported
    }

    public func confirmManualImport(moveSource: Bool) async {
        let urls = pendingImportURLs
        pendingImportURLs = []
        guard !urls.isEmpty, let library else { return }

        isBusy = true
        let summary = await library.importFiles(urls, moveSource: moveSource) { [weak self] idx, total, name in
            Task { @MainActor in
                self?.busyMessage = "Importing \(idx)/\(total): \(name)…"
            }
        }
        await reloadRecords()
        isBusy = false
        busyMessage = ""
        importStatusText = formatImportStatus(summary, source: moveSource ? "Moved" : "Copied")

        if let first = summary.importedRecords.first {
            selectRecord(first)
        }

        if !summary.duplicates.isEmpty || !summary.failures.isEmpty {
            batchSummaryAlert = summary
        }
    }

    // MARK: - Document Actions

    public func saveMetadata(_ metadata: DocumentMetadata, markReviewed: Bool) async {
        guard let library, let current = selectedRecord else { return }
        var updated = metadata
        if markReviewed {
            updated.reviewStatus = .reviewed
        }

        isBusy = true
        busyMessage = "Writing XMP & updating file…"
        defer {
            isBusy = false
            busyMessage = ""
        }

        do {
            let saved = try await library.updateMetadata(
                for: current.relativePath,
                updatedMetadata: updated,
                saveCorrectionExemplar: true
            )
            await reloadRecords()
            if markReviewed, let nextUnreviewed = allRecords.first(where: { $0.metadata.reviewStatus == .needsReview }) {
                selectRecord(nextUnreviewed)
            } else {
                selectRecord(saved)
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func forceOCROnSelected() async {
        guard let library, let current = selectedRecord else { return }
        isBusy = true
        busyMessage = "Running Apple Vision OCR across all pages…"
        defer {
            isBusy = false
            busyMessage = ""
        }

        do {
            let updated = try await library.forceOCR(for: current.relativePath)
            await reloadRecords()
            selectRecord(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func resetOCROnSelected() async {
        guard let library, let current = selectedRecord else { return }
        isBusy = true
        busyMessage = "Resetting OCR text layer…"
        defer {
            isBusy = false
            busyMessage = ""
        }

        do {
            let updated = try await library.resetOCR(for: current.relativePath)
            await reloadRecords()
            selectRecord(updated)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func exportSignedOriginalForSelected() {
        guard let library, let current = selectedRecord, current.isSignedContainer else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = "\(current.metadata.suggestedFilename.replacingOccurrences(of: ".pdf", with: "")) (Signed Original).pdf"
        if panel.runModal() == .OK, let dst = panel.url {
            Task {
                do {
                    try await library.exportSignedOriginal(for: current.relativePath, to: dst)
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        }
    }

    public func supportsTrash(for record: DocumentRecord) -> Bool {
        guard let url = fileURL(for: record) else { return true }
        return FileOrganizer.supportsTrash(for: url)
    }

    public func deleteSelectedDocument(allowPermanentFallback: Bool = false) async {
        guard let library, let current = selectedRecord else { return }
        do {
            try await library.deleteDocument(
                relativePath: current.relativePath,
                allowPermanentFallback: allowPermanentFallback
            )
            pendingPermanentDeleteRecord = nil
            await reloadRecords()
            normalizeSelection()
        } catch LibraryDeletionError.trashUnsupported {
            pendingPermanentDeleteRecord = current
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    public func confirmPermanentDelete() async {
        guard let library, let record = pendingPermanentDeleteRecord else { return }
        pendingPermanentDeleteRecord = nil
        do {
            try await library.deleteDocument(
                relativePath: record.relativePath,
                allowPermanentFallback: true
            )
            await reloadRecords()
            normalizeSelection()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func formatImportStatus(_ summary: ImportBatchSummary, source: String) -> String {
        let count = summary.importedRecords.count
        var parts = ["\(source): imported \(count) file\(count == 1 ? "" : "s")"]
        if !summary.duplicates.isEmpty {
            parts.append("\(summary.duplicates.count) duplicate\(summary.duplicates.count == 1 ? "" : "s")")
        }
        if !summary.failures.isEmpty {
            parts.append("\(summary.failures.count) failed")
        }
        return parts.joined(separator: " • ")
    }

    // MARK: - Selection & Search Helpers

    public func selectRecord(_ record: DocumentRecord) {
        selectedDocumentType = record.metadata.documentType
        selectedAuthor = record.metadata.authorOrSource
        selectedRelativePath = record.relativePath
    }

    public func normalizeSelection() {
        let types = visibleDocumentTypes
        if let selectedDocumentType, types.contains(selectedDocumentType) {
            // keep
        } else {
            selectedDocumentType = types.first
        }

        let authors = visibleAuthors
        if let selectedAuthor, authors.contains(selectedAuthor) {
            // keep
        } else {
            selectedAuthor = authors.first
        }

        let docs = visibleDocuments
        if let selectedRelativePath, docs.contains(where: { $0.relativePath == selectedRelativePath }) {
            // keep
        } else {
            selectedRelativePath = docs.first?.relativePath
        }
    }

    private func reloadRecords() async {
        guard let library else { return }
        do {
            allRecords = try await library.database.fetchAllDocuments()
            if !searchQuery.trimmingCharacters(in: .whitespaces).isEmpty {
                searchResults = try await library.database.searchDocuments(query: searchQuery)
            } else {
                searchResults = nil
            }
            normalizeSelection()
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func scheduleSearch() {
        searchTask?.cancel()
        let query = searchQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let library else {
            searchResults = nil
            return
        }
        if query.isEmpty {
            searchResults = nil
            normalizeSelection()
            return
        }
        if filterMode != .allDocuments {
            filterMode = .allDocuments
        }
        searchTask = Task {
            try? await Task.sleep(for: .milliseconds(160))
            if Task.isCancelled { return }
            do {
                let hits = try await library.database.searchDocuments(query: query)
                if !Task.isCancelled {
                    searchResults = hits
                    normalizeSelection()
                }
            } catch {
                // Keep previous results if partial FTS syntax is mid-type.
            }
        }
    }
}

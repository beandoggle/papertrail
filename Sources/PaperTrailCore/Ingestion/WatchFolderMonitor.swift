import Foundation

/// Monitors a designated watch folder and emits newly settled PDF/image URLs for auto-import.
public final class WatchFolderMonitor: @unchecked Sendable {
    private let folderURL: URL
    private let onNewFiles: @Sendable ([URL]) async -> Void
    private let queue = DispatchQueue(label: "com.papertrail.watchfolder", qos: .utility)

    private var fileDescriptor: Int32 = -1
    private var source: DispatchSourceFileSystemObject?
    private var inFlightPaths: Set<String> = []
    private var knownInitialFiles: Set<String> = []

    public init(folderURL: URL, onNewFiles: @escaping @Sendable ([URL]) async -> Void) {
        self.folderURL = folderURL
        self.onNewFiles = onNewFiles
    }

    deinit {
        stop()
    }

    public func start(scanExistingOnStart: Bool = false) {
        stop()
        if !scanExistingOnStart {
            knownInitialFiles = currentSupportedPaths()
        }

        let fd = open(folderURL.path, O_EVTONLY)
        guard fd >= 0 else { return }
        self.fileDescriptor = fd

        let dispatchSource = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: fd,
            eventMask: [.write, .extend, .rename],
            queue: queue
        )
        dispatchSource.setEventHandler { [weak self] in
            self?.scheduleScan()
        }
        dispatchSource.setCancelHandler { [fd] in
            close(fd)
        }
        self.source = dispatchSource
        dispatchSource.resume()

        if scanExistingOnStart {
            scheduleScan()
        }
    }

    public func stop() {
        source?.cancel()
        source = nil
        fileDescriptor = -1
    }

    private func currentSupportedPaths() -> Set<String> {
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return Set(items.filter { FileOrganizer.isSupportedImportFile($0) }.map(\.path))
    }

    private func scheduleScan() {
        let candidatePaths = currentSupportedPaths()
            .subtracting(knownInitialFiles)
            .subtracting(inFlightPaths)

        guard !candidatePaths.isEmpty else { return }
        inFlightPaths.formUnion(candidatePaths)

        Task.detached(priority: .utility) { [weak self] in
            guard let self else { return }
            var settled: [URL] = []

            for path in candidatePaths.sorted() {
                let url = URL(fileURLWithPath: path)
                if await self.waitUntilStable(url) {
                    settled.append(url)
                }
            }

            if !settled.isEmpty {
                await self.onNewFiles(settled)
            }

            self.queue.async {
                self.inFlightPaths.subtract(candidatePaths)
            }
        }
    }

    private func waitUntilStable(_ url: URL) async -> Bool {
        let fm = FileManager.default
        var previousSize: Int64 = -1

        for _ in 0..<10 {
            guard fm.fileExists(atPath: url.path),
                  let attrs = try? fm.attributesOfItem(atPath: url.path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                return false
            }
            if size > 0 && size == previousSize {
                return true
            }
            previousSize = size
            try? await Task.sleep(for: .milliseconds(400))
        }
        return fm.fileExists(atPath: url.path)
    }
}

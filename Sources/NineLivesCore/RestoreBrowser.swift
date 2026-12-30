import Foundation
import ResticKit

/// Snapshot reads are independent of the coordinator's single writer. Opening a browser never
/// starts a restore or builds a catalog. Actual restores still use the coordinator's exclusive path.
public final class RestoreBrowser: Sendable {
    private let browser: RepositoryBrowser?
    private let repo: ResticRepo
    private let restic: Restic

    init(engine: Engine?, restic: Restic, repo: ResticRepo, repositoryID: String? = nil) {
        self.repo = repo
        self.restic = restic
        browser = engine.map { RepositoryBrowser(engine: $0, repo: repo, tag: BackupEngine.tag, repositoryID: repositoryID) }
    }

    public func close() { browser?.close() }

    public func archives() async throws -> [ArchiveInfo] {
        if let browser { return try await browser.archives() }
        return try await restic.listArchives(repo: repo, tag: BackupEngine.tag, lock: false)
    }

    public struct Page: Sendable {
        public var entries: [CatalogEntry] = []
        public var scanned = 0
        public var limited = false
        public var missing = false
    }

    public func read(snapshot: String, path: String, query: String = "",
                     progress: @Sendable (Page) async -> Void = { _ in }) async throws -> Page {
        guard path.isEmpty || RestorePlacer.isSafe(path) else { throw CocoaError(.fileReadInvalidFileName) }
        var page = Page()
        if let browser {
            for try await batch in browser.read(snapshot: snapshot, path: path, query: query) {
                try Task.checkCancellation()
                page.missing = batch.missing
                page.limited = batch.limited ?? false
                page.scanned = batch.scanned ?? page.scanned
                for item in batch.entries ?? [] {
                    guard RestorePlacer.isSafe(item.path) else { throw CocoaError(.fileReadInvalidFileName) }
                    page.entries.append(CatalogEntry(path: item.path, name: (item.path as NSString).lastPathComponent,
                        isDirectory: item.directory, isSymlink: item.link, size: item.size,
                        modified: item.modified.map { Date(timeIntervalSince1970: Double($0)) }))
                }
                if !query.isEmpty { await progress(page) }
            }
        } else {
            // Development builds without nl-engine can still browse using a shallow restic ls.
            let collector = Listing(path: path, query: query)
            try await restic.listItems(repo: repo, snapshot: snapshot, folder: query.isEmpty ? path : nil) { collector.add($0) }
            page = collector.page
        }
        try Task.checkCancellation()
        if query.isEmpty {
            page.entries.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
        }
        return page
    }

    /// The stdout handler is serial. Read the result only after the process has finished.
    private final class Listing: @unchecked Sendable {
        let path: String
        let query: String
        var page = Page()
        init(path: String, query: String) {
            self.path = path
            self.query = query
            page.missing = !path.isEmpty && query.isEmpty
        }
        func add(_ item: ArchiveItem) {
            guard RestorePlacer.isSafe(item.path) else { return }
            page.scanned += 1
            let name = (item.path as NSString).lastPathComponent
            if query.isEmpty {
                if item.path == path { page.missing = false; return }
                guard (item.path as NSString).deletingLastPathComponent == path else { return }
                page.missing = false
            } else {
                guard name.localizedCaseInsensitiveContains(query) else { return }
                guard page.entries.count < 300 else { page.limited = true; return }
            }
            page.entries.append(CatalogEntry(path: item.path, name: name, isDirectory: item.type == .directory,
                                             isSymlink: item.type == .symlink, size: item.size, modified: item.modified))
        }
    }
}

extension BackupEngine {
    func openBrowser(disk: KnownDisk, volume: VolumeInfo?) async throws -> RestoreBrowser {
        try await ensureReachable(disk)
        let repository = try repo(for: disk, on: volume)
        if engine == nil { _ = try await checkIdentity(disk: disk, repo: repository, lock: false) }
        return RestoreBrowser(engine: engine, restic: restic, repo: repository, repositoryID: disk.repositoryID)
    }
}

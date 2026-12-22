import Foundation
import ResticKit

/// A period in which an item stayed the same.
public struct ItemVersion: Identifiable, Equatable, Sendable {
    /// The newest backup with this version. A restore uses this one.
    public var newest: ArchiveInfo
    /// The oldest backup with this version.
    public var oldest: ArchiveInfo
    public var backups: Int
    public var item: SnapshotItem
    public var id: String { newest.id }

    /// The item for the normal restore.
    public func entry(at path: String) -> CatalogEntry {
        CatalogEntry(path: path, name: (path as NSString).lastPathComponent, isDirectory: item.kind == .dir,
                     isSymlink: item.kind == .symlink, size: item.kind == .file ? item.size : 0, modified: item.modified)
    }
}

public struct VersionList: Equatable, Sendable {
    /// Newest first.
    public var versions: [ItemVersion]
    /// Backups that could not be read.
    public var unreadable: Int
}

extension BackupEngine {
    /// Groups backups in a row that hold the same content. An item that changed back, or was away for a while,
    /// gives another version. Backups of each Mac are judged apart, and unreadable backups are skipped.
    static func group(_ items: [SnapshotItem], in archives: [ArchiveInfo], unreadable: Set<String> = []) -> [ItemVersion] {
        let found = Dictionary(items.map { ($0.snapshotID, $0) }, uniquingKeysWith: { a, _ in a })
        var out: [ItemVersion] = []
        for own in Dictionary(grouping: archives, by: \.host).values {
            var current: ItemVersion?
            for a in own.sorted(by: { $0.date > $1.date }) where !unreadable.contains(a.id) {
                guard let item = found[a.id] else {
                    current.map { out.append($0) }
                    current = nil
                    continue
                }
                if var c = current, c.item.kind == item.kind, c.item.contentID == item.contentID {
                    c.oldest = a
                    c.backups += 1
                    current = c
                } else {
                    current.map { out.append($0) }
                    current = ItemVersion(newest: a, oldest: a, backups: 1, item: item)
                }
            }
            current.map { out.append($0) }
        }
        return out.sorted { $0.newest.date > $1.newest.date }
    }

    /// Lists the different versions of one item in the given backups.
    public func versions(of entry: CatalogEntry, in archives: [ArchiveInfo], disk: KnownDisk, on volume: VolumeInfo?) async throws -> VersionList {
        guard let engine else { throw EngineError.engineMissing }
        try await ensureReachable(disk)
        let repo = try repo(for: disk, on: volume)
        let found = try await engine.versions(repo: repo, path: entry.originalPath, tag: Self.tag)
        return VersionList(versions: Self.group(found.items, in: archives, unreadable: found.unreadable), unreadable: found.unreadable.count)
    }
}

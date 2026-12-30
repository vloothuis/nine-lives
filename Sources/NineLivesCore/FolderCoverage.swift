import Foundation
import ResticKit

extension KnownDisk {
    /// restic partitions packs by ID, so a changing repository does not shift the boundaries.
    public var nextVerificationPart: Int { (max(0, verificationPart ?? 0) % 100) + 1 }
}

extension BackupSettings {
    func watchedFolders(home: String = NSHomeDirectory()) -> [String] {
        var paths = Set(sources + importantFolders)
        for name in ["Desktop", "Documents", "Downloads", "Movies", "Music", "Pictures", "Work"] {
            let path = home + "/" + name
            if sources.contains(where: { ChangeTracker.isInside(path, $0) }) { paths.insert(path) }
        }
        return paths.sorted()
    }

    public func explain(_ path: String, using engine: Engine) async throws -> String? {
        let available = sources.filter { FileManager.default.fileExists(atPath: $0) }
        guard available.contains(where: { ChangeTracker.isInside(path, $0) }) else {
            return "Outside the available backup folders."
        }
        let options = CreateOptions(sources: available, excludePatterns: excludePatterns(), includePatterns: includePatterns,
                                    excludeIfPresent: [".nobackup"] + excludeMarkers,
                                    excludeGitignored: useResticBackup ? [] : excludeGitignored)
        return try await engine.explain(path: path, options: options)
    }
}

/// Counts refer to entries directly inside each watched folder in the finished snapshot.
public struct FolderCoverage: Codable, Equatable, Sendable {
    var counts: [String: Int] = [:]
    public var lastComparison: Date?
    public var problems: [String] = []

    func comparisonDue(at date: Date) -> Bool {
        guard let lastComparison else { return true }
        return date < lastComparison || date.timeIntervalSince(lastComparison) >= 86400
    }

    mutating func record(_ rows: [Engine.Coverage], settings: BackupSettings, comparedAt date: Date?) -> [String] {
        var next = [String: Int]()
        problems = []
        for row in rows {
            let previous = counts[row.path] ?? 0
            let count = row.count ?? 0
            let name = (row.path as NSString).abbreviatingWithTildeInPath
            if let marker = row.marker {
                problems.append("“\(name)” contains \(marker), which hides other items from the backup.")
            } else if row.count == nil && (settings.importantFolders.contains(row.path) || settings.sources.contains(row.path)) {
                problems.append("Missing backup folder “\(name)”. Check the source and skip rules.")
            } else if (previous > 0 && count == 0) || (previous >= 10 && count <= previous / 10) {
                problems.append("“\(name)” dropped from \(previous) items to \(count) in this backup. Check the folder and skip rules.")
            }
            if let error = row.problem, row.count != nil || FileManager.default.fileExists(atPath: row.path) {
                problems.append("Could not compare “\(name)” with this Mac. \(error)")
            }
            if row.differences > 0 {
                problems.append("Quick backup differs from this Mac for \(row.differences) items in “\(name)”, including \(row.example ?? name). The next backup will scan all folders.")
            }
            if let value = row.count { next[row.path] = value }
        }
        counts = next
        if let date { lastComparison = date }
        return problems
    }
}

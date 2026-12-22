import Foundation
import ResticKit

/// One way to free space on a backup location. It names the exact backups to remove.
public struct CleanUpChoice: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        /// Only data that an interrupted backup or clean-up left behind.
        case leftovers
        /// Backups the history setting no longer keeps.
        case historySetting
        case shorterHistory
        case lastWeek
        case newestOnly
    }

    public var kind: Kind
    /// The backups to remove, newest first.
    public var remove: [ArchiveInfo]
    /// How many backups stay.
    public var keeps: Int
    public var bytesFreed: Int64
    public var id: Kind { kind }
}

public struct CleanUpPlan: Equatable, Sendable {
    /// From keeping the most to keeping the least. Empty when there is nothing to remove.
    public var choices: [CleanUpChoice]
    /// The choice to select first.
    public var recommended: CleanUpChoice.Kind?
}

extension BackupEngine {
    static let shorterHistory = Retention(hourly: 0, daily: 7, weekly: 4, monthly: 6, yearly: 0)
    /// Room that lets the next backups run. The first choice that gives this much is recommended.
    static let comfortableSpace: Int64 = 5_000_000_000
    /// Less leftover data than this is not worth a choice of its own.
    static let minimumLeftovers: Int64 = 1_000_000

    /// The newest backup of each Mac in the repository. These are never removed.
    static func protected(_ archives: [ArchiveInfo]) -> Set<String> {
        Set(Dictionary(grouping: archives, by: \.host).values.compactMap { $0.max { $0.date < $1.date }?.id })
    }

    /// The first choice that leaves `comfortableSpace`, or the mildest one when none does.
    static func recommend(_ choices: [CleanUpChoice], free: Int64?) -> CleanUpChoice.Kind? {
        (choices.first { (free ?? 0) + $0.bytesFreed >= comfortableSpace } ?? choices.first)?.kind
    }

    /// Works out what can be removed to free space. Changes nothing.
    public func cleanUpPlan(disk: KnownDisk, on volume: VolumeInfo?, settings: BackupSettings) async throws -> CleanUpPlan {
        try await ensureReachable(disk)
        let repo = try repo(for: disk, on: volume)
        try await checkIdentity(disk: disk, repo: repo, lock: false)
        let archives = try await restic.listArchives(repo: repo, tag: Self.tag, lock: false)
        let keepAlways = Self.protected(archives)
        var choices: [CleanUpChoice] = []
        let leftovers = try await restic.spaceFreed(repo: repo, forgetting: [])
        if leftovers >= Self.minimumLeftovers {
            choices.append(CleanUpChoice(kind: .leftovers, remove: [], keeps: archives.count, bytesFreed: leftovers))
        }
        let rules: [(CleanUpChoice.Kind, [String])] = [
            (.historySetting, settings.retention.arguments),
            (.shorterHistory, Self.shorterHistory.arguments),
            (.lastWeek, ["--keep-within", "7d"]),
            (.newestOnly, ["--keep-last", "1"]),
        ]
        var fewest = 0
        for (kind, keep) in rules {
            let ids = try await restic.snapshotsToForget(repo: repo, keep: keep, tag: Self.tag).subtracting(keepAlways)
            // Skips a choice that removes the same or fewer backups than a milder one.
            guard ids.count > fewest else { continue }
            fewest = ids.count
            let remove = archives.filter { ids.contains($0.id) }
            let bytes = try await restic.spaceFreed(repo: repo, forgetting: remove.map(\.id))
            choices.append(CleanUpChoice(kind: kind, remove: remove, keeps: archives.count - remove.count, bytesFreed: bytes))
        }
        return CleanUpPlan(choices: choices, recommended: Self.recommend(choices, free: volume.map(freeSpace)))
    }

    /// Removes exactly the backups in the choice, and the data only they use. Returns the size of what is left.
    public func cleanUp(_ choice: CleanUpChoice, disk: KnownDisk, on volume: VolumeInfo?) async throws -> Int64? {
        if let volume, !volume.isWritable { throw EngineError.diskReadOnly(disk.name) }
        try await ensureReachable(disk)
        let repo = try repo(for: disk, on: volume)
        try await checkIdentity(disk: disk, repo: repo, lock: false)
        let now = try await restic.listArchives(repo: repo, tag: Self.tag, lock: false)
        let ids = choice.remove.map(\.id)
        guard Set(ids).isSubset(of: now.map(\.id)), Self.protected(now).isDisjoint(with: ids) else {
            throw EngineError.backupsChanged(disk.name)
        }
        try await remove(ids, disk: disk, repo: repo)
        return await storedSize(repo: repo)
    }

    /// Makes room before a backup: removes what the history setting no longer keeps and data that an
    /// interrupted backup left behind. Touches only the backups of this Mac, and never its newest one.
    func makeRoom(disk: KnownDisk, repo: ResticRepo, retention: Retention) async throws {
        let archives = try await restic.listArchives(repo: repo, tag: Self.tag, lock: false)
        let old = try await restic.snapshotsToForget(repo: repo, keep: retention.arguments, tag: Self.tag)
            .subtracting(Self.protected(archives))
        try await remove(archives.filter { $0.host == Machine.backupHost && old.contains($0.id) }.map(\.id), disk: disk, repo: repo)
    }

    private func remove(_ ids: [String], disk: KnownDisk, repo: ResticRepo) async throws {
        do {
            try await recovering(repo) { try await restic.forgetOnly(repo: repo, snapshots: ids) }
        } catch let e as ResticError where e.isOutOfSpace {
            throw EngineError.noRoomToCleanUp(disk.name)
        }
        if !ids.isEmpty { backupLog.notice("Removed \(ids.count) old backups to free space: \(ids.joined(separator: " "), privacy: .public)") }
        do {
            try await recovering(repo) { try await restic.pruneWithoutRepacking(repo: repo) }
        } catch let e as ResticError where e.isOutOfSpace {
            throw ids.isEmpty ? EngineError.noRoomToCleanUp(disk.name) : EngineError.spaceNotFreed(disk.name)
        }
    }
}

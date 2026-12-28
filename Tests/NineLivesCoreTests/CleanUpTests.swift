import Foundation
import Testing
@testable import ResticKit
@testable import NineLivesCore

@Suite struct CleanUpTests {
    /// A disk with a repository and a helper that adds backups with a chosen date and host.
    struct Fixture {
        let root: URL
        let volume: VolumeInfo
        let disk: KnownDisk
        let engine: BackupEngine
        let repo: ResticRepo

        func add(daysAgo: Double, host: String = Machine.backupHost, bytes: Int = 300_000, tag: String = BackupEngine.tag) async throws {
            let file = root.appendingPathComponent("home/data.bin")
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data((0..<bytes).map { _ in UInt8.random(in: 0...255) }).write(to: file)
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss"
            _ = try await engine.restic.executeChecked(
                ["backup", "--tag", tag, "--host", host, "--time", f.string(from: Date(timeIntervalSinceNow: -daysAgo * 86_400)), file.path],
                repo: repo)
        }

        func ids() async throws -> [ArchiveInfo] { try await engine.archives(disk: disk, on: volume) }
    }

    func fixture(
        at diskURL: URL? = nil, freeSpace: @escaping @Sendable (VolumeInfo) -> Int64 = { $0.availableCapacity },
        wrapper: ((_ root: URL, _ restic: URL) -> URL)? = nil
    ) async throws -> Fixture {
        let root = try tempDir()
        let url = diskURL ?? root.appendingPathComponent("disk")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        let bin = try #require(ResticBinary.locate(bundleResources: nil))
        let engine = BackupEngine(
            restic: Restic(binary: wrapper?(root, bin) ?? bin, cacheDirectory: root.appendingPathComponent("cache")), secrets: MemorySecretStore(),
            catalogs: CatalogStore(directory: root.appendingPathComponent("catalogs")), freeSpace: freeSpace)
        let volume = fakeVolume(at: url, encrypted: false)
        let disk = try await engine.createDisk(on: volume, passphrase: "secret")
        return Fixture(root: root, volume: volume, disk: disk, engine: engine, repo: try engine.repo(for: disk, on: volume))
    }

    @Test func offersChoicesAndRemovesExactlyWhatWasShown() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for d in [200.0, 40, 20, 3, 0] { try await f.add(daysAgo: d) }
        var settings = BackupSettings()
        settings.retention = Retention(hourly: 0, daily: 100, weekly: 0, monthly: 0, yearly: 0)

        let plan = try await f.engine.cleanUpPlan(disk: f.disk, on: f.volume, settings: settings)
        let week = try #require(plan.choices.first { $0.kind == .lastWeek })
        let newest = try #require(plan.choices.first { $0.kind == .newestOnly })
        #expect(!plan.choices.contains { $0.kind == .historySetting }, "the history setting keeps everything")
        #expect(week.remove.count == 3 && week.keeps == 2)
        #expect(newest.remove.count == 4 && newest.keeps == 1)
        #expect(newest.bytesFreed > week.bytesFreed && week.bytesFreed > 800_000)
        #expect(try await f.ids().count == 5, "a preview removes nothing")

        // A backup made after the preview must survive.
        try await f.add(daysAgo: -0.001)
        let before = try await f.engine.restic.storedSize(repo: f.repo)
        let left = try #require(try await f.engine.cleanUp(week, disk: f.disk, on: f.volume))
        #expect(before - left > 800_000)
        let kept = try await f.ids()
        #expect(kept.count == 3)
        #expect(Set(kept.map(\.id)).isDisjoint(with: week.remove.map(\.id)))
        #expect(try await f.engine.restic.check(repo: f.repo).passed)

        // The same list again names backups that are gone.
        await #expect(throws: EngineError.backupsChanged("Test Disk")) {
            try await f.engine.cleanUp(week, disk: f.disk, on: f.volume)
        }
    }

    @Test func keepsTheNewestBackupOfEachMac() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.add(daysAgo: 90, host: "old mac")
        try await f.add(daysAgo: 50, host: "old mac")
        try await f.add(daysAgo: 60)
        try await f.add(daysAgo: 0)
        try await f.add(daysAgo: 70, tag: "other")
        let all = try await f.ids()
        #expect(all.count == 4, "backups with another tag are not listed")
        let plan = try await f.engine.cleanUpPlan(disk: f.disk, on: f.volume, settings: BackupSettings())
        let newest = try #require(plan.choices.last)
        #expect(newest.keeps == 2 && newest.remove.count == 2)

        // Even a list that names the newest backup of the other Mac is refused.
        let bad = CleanUpChoice(kind: .newestOnly, remove: all.filter { $0.host == "old mac" }, keeps: 2, bytesFreed: 0)
        await #expect(throws: EngineError.backupsChanged("Test Disk")) { try await f.engine.cleanUp(bad, disk: f.disk, on: f.volume) }
        #expect(try await f.ids().count == 4)
    }

    @Test func refusesAnotherRepository() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.add(daysAgo: 30)
        try await f.add(daysAgo: 0)
        var other = f.disk
        other.repositoryID = "someone else's"
        let choice = CleanUpChoice(kind: .newestOnly, remove: [try #require(try await f.ids().last)], keeps: 1, bytesFreed: 0)
        await #expect(throws: EngineError.repositoryChanged("Test Disk")) { try await f.engine.cleanUp(choice, disk: other, on: f.volume) }
        await #expect(throws: EngineError.repositoryChanged("Test Disk")) {
            try await f.engine.cleanUpPlan(disk: other, on: f.volume, settings: BackupSettings())
        }
        #expect(try await f.ids().count == 2)
    }

    @Test func offersLeftoverData() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.add(daysAgo: 5, bytes: 3_000_000)
        try await f.add(daysAgo: 0)
        // Forgetting without pruning is what an interrupted clean-up leaves.
        try await f.engine.restic.forgetOnly(repo: f.repo, snapshots: [try #require(try await f.ids().last).id])
        let plan = try await f.engine.cleanUpPlan(disk: f.disk, on: f.volume, settings: BackupSettings())
        let choice = try #require(plan.choices.first)
        #expect(plan.choices.count == 1 && choice.kind == .leftovers && choice.remove.isEmpty)
        #expect(choice.bytesFreed > 2_900_000)
        _ = try await f.engine.cleanUp(choice, disk: f.disk, on: f.volume)
        #expect(try await f.ids().count == 1)
        #expect(try await f.engine.restic.spaceFreed(repo: f.repo, forgetting: []) == 0)
    }

    /// Plays a disk that is low on space until the old backups are gone.
    final class Space: @unchecked Sendable {
        private let lock = NSLock()
        private var values: [Int64]
        init(_ v: [Int64]) { values = v }
        func next() -> Int64 { lock.withLock { values.count > 1 ? values.removeFirst() : values[0] } }
    }

    @Test func weeklyPruning() {
        let now = Date()
        let week: TimeInterval = 7 * 86400
        #expect(BackupEngine.pruneDue(last: nil, now: now))
        #expect(BackupEngine.pruneDue(last: now.addingTimeInterval(1), now: now))
        #expect(!BackupEngine.pruneDue(last: now.addingTimeInterval(1 - week), now: now))
        #expect(BackupEngine.pruneDue(last: now.addingTimeInterval(-week), now: now))
    }

    @Test func retentionRunsBeforeWeeklyPruning() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.add(daysAgo: 20)
        try await f.add(daysAgo: 10)
        var settings = BackupSettings(sources: [f.root.appendingPathComponent("home").path])
        settings.retention = Retention(hourly: 0, daily: 1, weekly: 0, monthly: 0)
        let first = try await f.engine.runBackup(disk: f.disk, on: f.volume, settings: settings) { _ in }
        #expect(first.disk.lastPrune == f.disk.lastPrune)
        #expect(try await f.ids().count == 1)
        #expect(try await f.engine.restic.spaceFreed(repo: f.repo, forgetting: []) > 0)

        // Nothing expires on the next run. Prune must still reclaim the earlier leftovers.
        settings.retention = Retention(hourly: 0, daily: 0, weekly: 0, monthly: 0)
        var due = first.disk
        due.lastPrune = nil
        let next = try await f.engine.runBackup(disk: due, on: f.volume, settings: settings) { _ in }
        #expect(next.disk.lastPrune != nil)
        #expect(try await f.ids().count == 2)
        #expect(next.maintenanceWarnings.isEmpty)
        #expect(try await f.engine.restic.spaceFreed(repo: f.repo, forgetting: []) == 0)
    }

    @Test func backupMakesRoomWithTheHistorySetting() async throws {
        let space = Space([1000, 1_000_000_000])
        let f = try await fixture(freeSpace: { _ in space.next() })
        defer { try? FileManager.default.removeItem(at: f.root) }
        for d in [30.0, 20, 10] { try await f.add(daysAgo: d) }
        var settings = BackupSettings(sources: [f.root.appendingPathComponent("home").path])
        settings.retention = Retention(hourly: 0, daily: 2, weekly: 0, monthly: 0, yearly: 0)
        let r = try await f.engine.runBackup(disk: f.disk, on: f.volume, settings: settings, progress: { _ in })
        let left = try await f.ids()
        #expect(left.count == 2 && left.first?.id == r.create.archiveID)
    }

    @Test func makingRoomLeavesOtherMacsAndTheNewestBackupAlone() async throws {
        let f = try await fixture()
        defer { try? FileManager.default.removeItem(at: f.root) }
        for (d, host) in [(4.0, Machine.backupHost), (3.5, "other"), (3, "other"), (2, Machine.backupHost), (1, "other")] {
            try await f.add(daysAgo: d, host: host)
        }
        let before = try await f.ids()
        try await f.engine.makeRoom(disk: f.disk, repo: f.repo, retention: Retention(hourly: 0, daily: 1, weekly: 0, monthly: 0, yearly: 0))
        let left = try await f.ids()
        #expect(left.filter { $0.host == "other" }.count == 3)
        #expect(left.filter { $0.host == Machine.backupHost }.map(\.id) == [before.first { $0.host == Machine.backupHost }?.id])
    }

    @Test func saysWhenBackupsWentButTheirSpaceDidNot() async throws {
        let f = try await fixture(wrapper: { root, restic in
            let u = root.appendingPathComponent("restic-no-prune")
            let script = """
            #!/bin/bash
            for a in "$@"; do
              if [ "$a" = prune ]; then echo '{"message_type":"exit_error","code":1,"message":"Fatal: no space left on device"}' >&2; exit 1; fi
            done
            exec "\(restic.path)" "$@"
            """
            try? script.write(to: u, atomically: true, encoding: .utf8)
            chmod(u.path, 0o755)
            return u
        })
        defer { try? FileManager.default.removeItem(at: f.root) }
        try await f.add(daysAgo: 30)
        try await f.add(daysAgo: 0)
        let choice = CleanUpChoice(kind: .newestOnly, remove: [try #require(try await f.ids().last)], keeps: 1, bytesFreed: 0)
        await #expect(throws: EngineError.spaceNotFreed("Test Disk")) { try await f.engine.cleanUp(choice, disk: f.disk, on: f.volume) }
        #expect(try await f.ids().count == 1)

        var due = f.disk
        due.lastPrune = nil
        let settings = BackupSettings(sources: [f.root.appendingPathComponent("home").path])
        let result = try await f.engine.runBackup(disk: due, on: f.volume, settings: settings) { _ in }
        #expect(result.disk.lastPrune == nil)
        #expect(!result.maintenanceWarnings.isEmpty)
    }

    @Test func backupStillFailsWhenThatFreesTooLittle() async throws {
        let f = try await fixture(freeSpace: { _ in 1000 })
        defer { try? FileManager.default.removeItem(at: f.root) }
        for d in [30.0, 20] { try await f.add(daysAgo: d) }
        let settings = BackupSettings(sources: [f.root.appendingPathComponent("home").path])
        await #expect(throws: EngineError.diskFull("Test Disk")) {
            _ = try await f.engine.runBackup(disk: f.disk, on: f.volume, settings: settings, progress: { _ in })
        }
        #expect(try await f.ids().count == 2, "the history setting keeps both")
    }

    /// On a disk image: with almost no space the removal works, and with none it says what to do.
    @Test func realFullDisk() async throws {
        let dir = try tempDir()
        let image = dir.appendingPathComponent("i.dmg"), mount = dir.appendingPathComponent("m")
        try FileManager.default.createDirectory(at: mount, withIntermediateDirectories: true)
        func hdiutil(_ args: [String]) throws {
            let p = try Process.run(URL(fileURLWithPath: "/usr/bin/hdiutil"), arguments: args)
            p.waitUntilExit()
            try #require(p.terminationStatus == 0)
        }
        try hdiutil(["create", "-quiet", "-size", "40m", "-fs", "HFS+", "-volname", "NLFull", image.path])
        try hdiutil(["attach", "-quiet", "-nobrowse", "-mountpoint", mount.path, image.path])
        defer {
            try? hdiutil(["detach", "-quiet", "-force", mount.path])
            try? FileManager.default.removeItem(at: dir)
        }
        let f = try await fixture(at: mount, freeSpace: { VolumeInspector.freeSpace(at: $0.url) ?? -1 })
        for d in [30.0, 20, 0] { try await f.add(daysAgo: d, bytes: 5_000_000) }
        let plan = try await f.engine.cleanUpPlan(disk: f.disk, on: f.volume, settings: BackupSettings())
        let choice = try #require(plan.choices.last)

        let f0 = try #require(try await f.ids().first)
        // Fill the disk to the last block.
        let filler = mount.appendingPathComponent("filler")
        let fd = open(filler.path, O_WRONLY | O_CREAT, 0o600)
        for size in [1 << 20, 4096, 512] {
            let block = [UInt8](repeating: 1, count: size)
            while write(fd, block, size) == size {}
        }
        _ = fsync(fd)
        #expect(try #require(VolumeInspector.freeSpace(at: mount)) < 100_000)
        await #expect(throws: EngineError.noRoomToCleanUp("Test Disk")) { try await f.engine.cleanUp(choice, disk: f.disk, on: f.volume) }
        let full = try await f.engine.cleanUpPlan(disk: f.disk, on: f.volume, settings: BackupSettings())
        #expect(full == plan, "the preview works on a completely full disk")
        let settings = BackupSettings(sources: [f.root.appendingPathComponent("home").path])
        await #expect(throws: EngineError.noRoomToCleanUp("Test Disk")) {
            _ = try await f.engine.runBackup(disk: f.disk, on: f.volume, settings: settings, progress: { _ in })
        }

        #expect(ftruncate(fd, lseek(fd, 0, SEEK_END) - 2_000_000) == 0)
        close(fd)
        _ = try await f.engine.cleanUp(choice, disk: f.disk, on: f.volume)
        #expect(try await f.ids().map(\.id) == [f0.id])
        #expect(try #require(VolumeInspector.freeSpace(at: mount)) > 9_000_000)
        #expect(try await f.engine.restic.check(repo: f.repo).passed)
    }

    @Test func recommendsTheMildestChoiceThatHelps() {
        let c = { (k: CleanUpChoice.Kind, b: Int64) in CleanUpChoice(kind: k, remove: [], keeps: 1, bytesFreed: b) }
        let choices = [c(.historySetting, 1_000_000_000), c(.lastWeek, 6_000_000_000), c(.newestOnly, 9_000_000_000)]
        #expect(BackupEngine.recommend(choices, free: 0) == .lastWeek)
        #expect(BackupEngine.recommend(choices, free: 4_500_000_000) == .historySetting)
        #expect(BackupEngine.recommend(choices, free: nil) == .lastWeek)
        #expect(BackupEngine.recommend([choices[0]], free: 0) == .historySetting)
        #expect(BackupEngine.recommend([], free: 0) == nil)
    }

    @Test func fullLocationsAreTriedOnceADay() {
        let now = Date()
        let due = { (hours: Double, full: Bool) in
            Policy.isBackupDue(lastBackup: nil, now: now, intervalMinutes: 60, lastFailure: now.addingTimeInterval(-hours * 3600), outOfSpace: full)
        }
        #expect(due(1, false) && !due(1, true) && !due(23, true) && due(25, true))
        #expect(BackupCoordinator.isOutOfSpace(ResticError(exitCode: 1, rawMessages: ["write: no space left on device"])))
        #expect(!BackupCoordinator.isOutOfSpace(EngineError.busy))
    }
}
